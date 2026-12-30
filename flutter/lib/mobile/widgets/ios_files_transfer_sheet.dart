import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/file_model.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';

class _PendingExport {
  _PendingExport({
    required this.jobId,
    required this.fileName,
    required this.localPath,
  });

  final int jobId;
  final String fileName;
  final String localPath;
  bool exported = false;
  bool autoExportAttempted = false;
  bool failed = false;
  String error = '';
}

class IosFilesTransferSheet extends StatefulWidget {
  const IosFilesTransferSheet({
    super.key,
    required this.ffi,
    required this.filesChannel,
  });

  final FFI ffi;
  final MethodChannel filesChannel;

  @override
  State<IosFilesTransferSheet> createState() => _IosFilesTransferSheetState();
}

class _IosFilesTransferSheetState extends State<IosFilesTransferSheet> {
  static const Color _bgColor = Color(0xFF1A1A1F);
  static const Color _cardColor = Color(0xFF25252C);
  static const Color _borderColor = Color(0x1FFFFFFF);

  bool _loadingDir = true;
  bool _sending = false;
  bool _pickerBusy = false;
  int _dirRequestGen = 0;
  String? _error;
  String _homeDir = '';
  String _downloadsDir = '';
  String _currentDir = '';
  List<Entry> _entries = const [];
  final Map<int, _PendingExport> _pendingExports = <int, _PendingExport>{};
  final List<int> _trackedJobIds = <int>[];
  Timer? _exportPollTimer;

  bool get _isWindows =>
      widget.ffi.ffiModel.pi.platform == kPeerPlatformWindows;
  FileModel get _fileModel => widget.ffi.fileModel;
  JobController get _jobController => _fileModel.jobController;

  @override
  void initState() {
    super.initState();
    // Ensure the file dialog event loop is running for overwrite confirmations
    // inside normal remote-control sessions (ConnType.defaultConn).
    unawaited(_fileModel.evtLoop.onReady());
    _loadInitialDirectory();
    _exportPollTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _checkPendingExports(),
    );
  }

  @override
  void dispose() {
    _exportPollTimer?.cancel();
    _exportPollTimer = null;
    _fileModel.remoteController.options.value.clear();
    _fileModel.remoteController.directory.value.clear();
    super.dispose();
  }

  Future<void> _loadInitialDirectory() async {
    final reqGen = ++_dirRequestGen;
    setState(() {
      _loadingDir = true;
      _error = null;
    });
    try {
      final home = await _fileModel.fileFetcher
          .fetchDirectory('', false, false)
          .timeout(const Duration(seconds: 10));
      if (!mounted || reqGen != _dirRequestGen) return;
      if (home.path.isEmpty) {
        setState(() {
          _loadingDir = false;
          _error = '无法读取被控端目录，请确认被控端已允许文件传输';
        });
        return;
      }
      _homeDir = home.path;
      final hasDownloads =
          home.entries.any((e) => e.isDirectory && e.name == 'Downloads');
      if (hasDownloads) {
        final dlPath = PathUtil.join(home.path, 'Downloads', _isWindows);
        _downloadsDir = dlPath;
        final loadedDl = await _loadDirectory(dlPath, fallbackDir: home);
        // Note: _loadDirectory bumps _dirRequestGen internally, so compare
        // against the current generation captured inside _loadDirectory.
        if (!loadedDl && mounted) {
          _applyDirectory(home);
        }
      } else {
        _downloadsDir = '';
        _applyDirectory(home);
      }
    } catch (e) {
      if (!mounted || reqGen != _dirRequestGen) return;
      setState(() {
        _loadingDir = false;
        _error = '目录读取超时（被控端可能未开放远控内文件传输）';
      });
    }
  }

  Future<bool> _loadDirectory(String path, {FileDirectory? fallbackDir}) async {
    final reqGen = ++_dirRequestGen;
    setState(() {
      _loadingDir = true;
      _error = null;
    });
    try {
      final dir = await _fileModel.fileFetcher
          .fetchDirectory(path, false, false)
          .timeout(const Duration(seconds: 10));
      if (!mounted || reqGen != _dirRequestGen) return false;
      if (dir.path.isEmpty) {
        if (fallbackDir != null) return false;
        setState(() {
          _loadingDir = false;
          _error = '目录为空或无权限访问';
        });
        return false;
      }
      _applyDirectory(dir);
      return true;
    } catch (e) {
      if (!mounted || reqGen != _dirRequestGen) return false;
      if (fallbackDir != null) return false;
      setState(() {
        _loadingDir = false;
        _error = '读取目录失败：$e';
      });
      return false;
    }
  }

  void _applyDirectory(FileDirectory dir) {
    final sorted = dir.entries.toList()
      ..sort((a, b) {
        if (a.isDirectory != b.isDirectory) {
          return a.isDirectory ? -1 : 1;
        }
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    setState(() {
      _currentDir = dir.path;
      _entries = sorted;
      _loadingDir = false;
      _error = null;
    });
  }

  Future<void> _goUp() async {
    if (_currentDir.isEmpty) return;
    final parent = PathUtil.dirname(_currentDir, _isWindows);
    if (parent.isEmpty || parent == _currentDir) return;
    HapticFeedback.selectionClick();
    await _loadDirectory(parent);
  }

  Future<void> _pickAndSendFiles() async {
    if (_sending || _pickerBusy) return;
    HapticFeedback.lightImpact();
    _pickerBusy = true;
    final ffiModel = widget.ffi.ffiModel;
    ffiModel.beginIosDocumentPicker();
    List<dynamic>? picked;
    try {
      picked = await widget.filesChannel
          .invokeMethod<List<dynamic>>('pickFilesToSend');
    } catch (e) {
      debugPrint('Failed to pick files: $e');
      if (mounted) showToast('选择文件失败');
      return;
    } finally {
      _pickerBusy = false;
      ffiModel.endIosDocumentPicker();
    }
    if (!mounted || widget.ffi.closed) return;
    if (picked == null || picked.isEmpty) return;

    var targetDir = _currentDir;
    if (targetDir.isEmpty) {
      targetDir = _downloadsDir.isNotEmpty ? _downloadsDir : _homeDir;
    }
    if (targetDir.isEmpty) {
      await _loadInitialDirectory();
      targetDir = _currentDir.isNotEmpty ? _currentDir : _homeDir;
    }
    if (targetDir.isEmpty) {
      if (mounted) showToast('无法确定目标目录');
      return;
    }

    setState(() => _sending = true);
    var started = 0;
    try {
      final batch = <({String path, String name, int jobId})>[];
      for (final item in picked) {
        if (item is! Map) continue;
        final path = item['path'];
        final name = item['name'];
        if (path is! String || path.isEmpty) continue;
        final fileName =
            name is String && name.isNotEmpty ? name : path.split('/').last;
        if (fileName.isEmpty) continue;
        int size = 0;
        try {
          size = File(path).lengthSync();
        } catch (_) {}
        final entry = Entry()
          ..name = fileName
          ..path = path
          ..size = size
          ..entryType = 4;
        final jobId = _jobController.addTransferJob(entry, false);
        _trackedJobIds.insert(0, jobId);
        batch.add((path: path, name: fileName, jobId: jobId));
      }
      if (batch.isNotEmpty) {
        _jobController.registerTransferConflictBatch(
          batch.map((item) => item.jobId).toList(growable: false),
        );
      }
      for (final item in batch) {
        await bind.sessionSendFiles(
          sessionId: widget.ffi.sessionId,
          actId: item.jobId,
          path: item.path,
          to: PathUtil.join(targetDir, item.name, _isWindows),
          fileNum: 0,
          includeHidden: false,
          isRemote: false,
          isDir: false,
        );
        started++;
      }
      if (mounted) {
        showToast(started > 0 ? '已开始发送 $started 个文件到电脑' : '发送失败');
      }
    } catch (e) {
      debugPrint('Send files failed: $e');
      if (mounted) showToast('发送失败');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _downloadAndExportFile(Entry entry) async {
    if (!entry.isFile) return;
    HapticFeedback.lightImpact();
    try {
      final tmpBase = await getTemporaryDirectory();
      if (!mounted || widget.ffi.closed) return;
      final safeName = entry.name.replaceAll('/', '_').replaceAll('\\', '_');
      final remoteEntry = Entry()
        ..name = entry.name
        ..path = entry.path.isNotEmpty
            ? entry.path
            : PathUtil.join(_currentDir, entry.name, _isWindows)
        ..size = entry.size
        ..entryType = entry.entryType;
      final jobId = _jobController.addTransferJob(remoteEntry, true);
      _jobController.registerTransferConflictBatch([jobId]);
      final exportDir = Directory('${tmpBase.path}/rustdesk_downloads/$jobId');
      if (!exportDir.existsSync()) {
        exportDir.createSync(recursive: true);
      }
      final localPath = '${exportDir.path}/$safeName';
      _trackedJobIds.insert(0, jobId);
      _pendingExports[jobId] = _PendingExport(
        jobId: jobId,
        fileName: safeName,
        localPath: localPath,
      );
      setState(() {});
      await bind.sessionSendFiles(
        sessionId: widget.ffi.sessionId,
        actId: jobId,
        path: remoteEntry.path,
        to: localPath,
        fileNum: 0,
        includeHidden: false,
        isRemote: true,
        isDir: false,
      );
      if (mounted) showToast('正在下载 ${entry.name}');
    } catch (e) {
      debugPrint('Download file failed: $e');
      if (mounted) showToast('下载失败');
    }
  }

  bool _exportInFlight = false;

  void _checkPendingExports() {
    if (!mounted || _pendingExports.isEmpty || _exportInFlight || _pickerBusy) {
      return;
    }
    for (final pending in _pendingExports.values.toList()) {
      if (pending.exported || pending.failed || pending.autoExportAttempted) {
        continue;
      }
      final idx = _jobController.getJob(pending.jobId);
      if (idx == -1) continue;
      final job = _jobController.jobTable[idx];
      if (job.state == JobState.done) {
        pending.autoExportAttempted = true;
        _exportToFiles(pending);
        break;
      } else if (job.state == JobState.error) {
        pending.failed = true;
        pending.error = job.err;
        if (mounted) {
          setState(() {});
          showToast('下载失败：${pending.fileName}');
        }
      }
    }
  }

  Future<void> _exportToFiles(_PendingExport pending) async {
    if (!mounted || widget.ffi.closed || _exportInFlight || _pickerBusy) return;
    _exportInFlight = true;
    _pickerBusy = true;
    final ffiModel = widget.ffi.ffiModel;
    ffiModel.beginIosDocumentPicker();
    try {
      final ok = await widget.filesChannel.invokeMethod<bool>(
        'exportFileToFiles',
        {'path': pending.localPath},
      );
      if (!mounted) return;
      if (ok == true) {
        pending.exported = true;
        showToast('已保存到「文件」：${pending.fileName}');
      }
    } catch (e) {
      debugPrint('exportFileToFiles failed: $e');
      if (mounted) showToast('导出到「文件」失败');
    } finally {
      _exportInFlight = false;
      _pickerBusy = false;
      ffiModel.endIosDocumentPicker();
      if (mounted) setState(() {});
    }
  }

  String _formatSize(int bytes) {
    if (bytes <= 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  Widget _buildJobsStrip() {
    return Obx(() {
      // Unconditionally read jobTable.length so GetX always registers an Rx
      // dependency even when _trackedJobIds is empty on first open.
      final _ = _jobController.jobTable.length;
      final jobs = <JobProgress>[];
      for (final id in _trackedJobIds.take(4)) {
        final idx = _jobController.getJob(id);
        if (idx != -1) {
          jobs.add(_jobController.jobTable[idx]);
        }
      }
      if (jobs.isEmpty) return const SizedBox.shrink();
      return Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: _cardColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _borderColor, width: 0.5),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: jobs.map((job) {
            final pending = _pendingExports[job.id];
            final dirLabel = job.isRemoteToLocal ? '接收' : '发送';
            final statusText = job.state == JobState.done
                ? '完成'
                : job.state == JobState.error
                    ? '失败'
                    : '${(job.percent.clamp(0.0, 1.0) * 100).round()}%';
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                children: [
                  Icon(
                    job.isRemoteToLocal
                        ? Icons.download_rounded
                        : Icons.upload_rounded,
                    size: 16,
                    color: job.state == JobState.error
                        ? Colors.redAccent
                        : job.state == JobState.done
                            ? Colors.greenAccent
                            : Colors.blueAccent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '[$dirLabel] ${job.fileName}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12),
                        ),
                        if (job.state == JobState.inProgress)
                          Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: LinearProgressIndicator(
                              value: job.totalSize > 0
                                  ? job.percent.clamp(0.0, 1.0)
                                  : null,
                              minHeight: 2,
                              backgroundColor: Colors.white12,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    statusText,
                    style: TextStyle(
                      color: job.state == JobState.error
                          ? Colors.redAccent
                          : Colors.white70,
                      fontSize: 11,
                    ),
                  ),
                  if (job.isRemoteToLocal &&
                      job.state == JobState.done &&
                      pending != null) ...[
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: () => _exportToFiles(pending),
                      child: const Padding(
                        padding:
                            EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: Text(
                          '保存',
                          style: TextStyle(
                            color: Colors.blueAccent,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          }).toList(),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.of(context).size.height * 0.72;
    return SafeArea(
      top: false,
      child: Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        decoration: const BoxDecoration(
          color: _bgColor,
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  const Icon(Icons.folder_outlined,
                      color: Colors.white, size: 20),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '双向传文件（文件 App）',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh,
                        color: Colors.white70, size: 20),
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      if (_currentDir.isNotEmpty) {
                        _loadDirectory(_currentDir);
                      } else {
                        _loadInitialDirectory();
                      }
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.close,
                        color: Colors.white70, size: 20),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _sending ? null : _pickAndSendFiles,
                      icon: const Icon(Icons.upload_file_rounded, size: 18),
                      label: Text(
                        _sending ? '正在发起发送...' : '发送文件到当前目录',
                        overflow: TextOverflow.ellipsis,
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.blueAccent,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 11),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                  if (_downloadsDir.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        _loadDirectory(_downloadsDir);
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: _borderColor),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 11),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: const Text('Downloads'),
                    ),
                  ],
                ],
              ),
            ),
            _buildJobsStrip(),
            if (_currentDir.isNotEmpty)
              Container(
                margin: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: _cardColor,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: _borderColor, width: 0.5),
                ),
                child: Row(
                  children: [
                    InkWell(
                      onTap: _goUp,
                      child: const Padding(
                        padding: EdgeInsets.only(right: 8),
                        child: Icon(Icons.arrow_upward_rounded,
                            color: Colors.white70, size: 18),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        _currentDir,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
            Flexible(
              child: _loadingDir
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(28),
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : _error != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _error!,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                TextButton(
                                  onPressed: _loadInitialDirectory,
                                  child: const Text('重试'),
                                ),
                              ],
                            ),
                          ),
                        )
                      : _entries.isEmpty
                          ? const Center(
                              child: Padding(
                                padding: EdgeInsets.all(28),
                                child: Text(
                                  '空目录',
                                  style: TextStyle(
                                      color: Colors.white54, fontSize: 13),
                                ),
                              ),
                            )
                          : ListView.separated(
                              shrinkWrap: true,
                              padding:
                                  const EdgeInsets.fromLTRB(16, 4, 16, 16),
                              itemCount: _entries.length,
                              separatorBuilder: (_, __) => const Divider(
                                height: 1,
                                color: Color(0x14FFFFFF),
                              ),
                              itemBuilder: (context, index) {
                                final entry = _entries[index];
                                return ListTile(
                                  dense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 4, vertical: 0),
                                  leading: Icon(
                                    entry.isDirectory
                                        ? Icons.folder_rounded
                                        : Icons.insert_drive_file_outlined,
                                    color: entry.isDirectory
                                        ? const Color(0xFFFFC857)
                                        : Colors.white70,
                                    size: 22,
                                  ),
                                  title: Text(
                                    entry.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        color: Colors.white, fontSize: 14),
                                  ),
                                  subtitle: entry.isFile
                                      ? Text(
                                          _formatSize(entry.size),
                                          style: const TextStyle(
                                              color: Colors.white54,
                                              fontSize: 11),
                                        )
                                      : null,
                                  trailing: entry.isDirectory
                                      ? const Icon(Icons.chevron_right,
                                          color: Colors.white38, size: 20)
                                      : const Icon(Icons.download_rounded,
                                          color: Colors.blueAccent, size: 20),
                                  onTap: () {
                                    if (entry.isDirectory) {
                                      HapticFeedback.selectionClick();
                                      final next = entry.path.isNotEmpty
                                          ? entry.path
                                          : PathUtil.join(_currentDir,
                                              entry.name, _isWindows);
                                      _loadDirectory(next);
                                    } else {
                                      _downloadAndExportFile(entry);
                                    }
                                  },
                                );
                              },
                            ),
            ),
          ],
        ),
      ),
    );
  }
}
