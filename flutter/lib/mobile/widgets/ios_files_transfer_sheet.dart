import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;

import '../../common.dart';
import '../../consts.dart';
import '../../models/file_model.dart';
import '../../models/ios_directory_io.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../models/ios_file_sort.dart';
import '../../models/ios_file_sort_preferences.dart';
import 'ios_transfer_queue.dart';

typedef _IosTransferSource = ({
  String path,
  String name,
  int size,
  bool isDirectory,
  int entryType,
});

class _DownloadedFile {
  const _DownloadedFile({
    required this.path,
    required this.name,
    required this.size,
    required this.modified,
    this.isDirectory = false,
    this.identity,
  });

  final String path;
  final String name;
  final int size;
  final DateTime modified;
  final bool isDirectory;
  final IosFileIdentity? identity;
}

/// File transfer state owned by one remote-control page. It outlives the
/// bottom sheet so transfer metadata survives closing and reopening the panel.
class IosFilesTransferState {
  IosTransferQueue? _queue;
  bool pickerBusy = false;

  IosTransferQueue queueFor(JobController controller) {
    return _queue ??= IosTransferQueue(jobController: controller);
  }

  void dispose() {
    _queue?.onSessionClosed();
    _queue?.dispose();
    _queue = null;
    pickerBusy = false;
  }
}

class IosFilesTransferSheet extends StatefulWidget {
  const IosFilesTransferSheet({
    super.key,
    required this.ffi,
    required this.filesChannel,
    required this.state,
  });

  final FFI ffi;
  final MethodChannel filesChannel;
  final IosFilesTransferState state;

  @override
  State<IosFilesTransferSheet> createState() => _IosFilesTransferSheetState();
}

class _IosFilesTransferSheetState extends State<IosFilesTransferSheet>
    with WidgetsBindingObserver {
  static const Color _bgColor = Color(0xFF1A1A1F);
  static const Color _cardColor = Color(0xFF25252C);
  static const Color _borderColor = Color(0x1FFFFFFF);

  bool _loadingDir = true;
  bool _sending = false;
  bool _uploadLocked = true;
  bool _multiSelect = false;
  bool _loadingDownloads = false;
  int _tabIndex = 0;
  int _dirRequestGen = 0;
  int _downloadListGen = 0;
  String? _error;
  String? _downloadsError;
  String _downloadedDirPath = '';
  String _currentDir = '';
  List<Entry> _entries = const [];
  final Map<String, Entry> _selectedEntries = <String, Entry>{};
  List<_DownloadedFile> _downloadedFiles = const [];
  List<IosQuarantinedDownload> _quarantinedDownloads = const [];
  int _lastEpoch = 0;
  int _lastRustRound = 0;
  int _reconnectRoundFloor = 0;
  bool _awaitingReconnect = false;
  String _readyDownloadSignature = '';
  late final IosTransferQueue _queue;
  late final JobController _jobController;
  IosFileSortPreference _computerSort = IosFileSortPreferences.defaultFor(
    IosFileSortView.panelComputer,
  );
  IosFileSortPreference _downloadedSort = IosFileSortPreferences.defaultFor(
    IosFileSortView.panelDownloaded,
  );
  bool _computerSortDirty = false;
  bool _downloadedSortDirty = false;
  IosFileCapabilities _fileCapabilities = IosFileCapabilities.unavailable;
  StreamSubscription<IosManagedFileChange>? _managedFileChanges;

  bool get _isWindows =>
      widget.ffi.ffiModel.pi.platform == kPeerPlatformWindows;
  FileModel get _fileModel => widget.ffi.fileModel;

  bool _isConnectionCurrent(int sessionGeneration, int epoch) =>
      !widget.ffi.closed &&
      widget.ffi.sessionGeneration == sessionGeneration &&
      widget.ffi.ffiModel.iosReconnectEpoch == epoch;

  bool _isSessionCurrent(int sessionGeneration, int epoch) =>
      mounted && _isConnectionCurrent(sessionGeneration, epoch);

  bool get _hasFilePermission =>
      widget.ffi.ffiModel.permissions['file'] == true;

  bool get _isCurrentRoundReady {
    final ffiModel = widget.ffi.ffiModel;
    return ffiModel.isPeerInfoReadyForCurrentRound &&
        ffiModel.permissions.containsKey('file');
  }

  bool get _canSubmit =>
      mounted &&
      !widget.ffi.closed &&
      _hasFilePermission &&
      !_uploadLocked &&
      _currentDir.isNotEmpty;

  Future<void> _loadSortPreferences() async {
    final preferences = await Future.wait([
      IosFileSortPreferences.shared.load(IosFileSortView.panelComputer),
      IosFileSortPreferences.shared.load(IosFileSortView.panelDownloaded),
    ]);
    if (!mounted) return;
    setState(() {
      if (!_computerSortDirty) _computerSort = preferences[0];
      if (!_downloadedSortDirty) _downloadedSort = preferences[1];
      _entries = _sortComputerEntries(_entries);
      _downloadedFiles = _sortDownloadedFiles(_downloadedFiles);
    });
  }

  Future<void> _loadFileCapabilities() async {
    final capabilities =
        await IosFileBridge(widget.filesChannel).capabilities();
    if (mounted) {
      setState(() => _fileCapabilities = capabilities);
    }
  }

  List<Entry> _sortComputerEntries(Iterable<Entry> entries) {
    return sortIosFileItems(
      entries,
      field: _computerSort.field,
      ascending: _computerSort.ascending,
      keyOf: (entry) => IosFileSortKey(
        name: entry.name,
        path: entry.path,
        size: entry.size,
        modifiedTime: entry.modifiedTime > 0 ? entry.modifiedTime : null,
        isDirectory: entry.isDirectory,
        isDrive: entry.isDrive,
      ),
    );
  }

  List<_DownloadedFile> _sortDownloadedFiles(
    Iterable<_DownloadedFile> files,
  ) {
    return sortIosFileItems(
      files,
      field: _downloadedSort.field,
      ascending: _downloadedSort.ascending,
      directoriesFirst: false,
      keyOf: (file) => IosFileSortKey(
        name: file.name,
        path: file.path,
        size: file.size,
        modifiedTime: file.modified.millisecondsSinceEpoch,
        isDirectory: file.isDirectory,
      ),
    );
  }

  void _changeComputerSortField(IosFileSortField field) {
    if (_computerSort.field == field) return;
    HapticFeedback.selectionClick();
    setState(() {
      _computerSortDirty = true;
      _computerSort = _computerSort.copyWith(field: field);
      _entries = _sortComputerEntries(_entries);
    });
    _persistSort(
      IosFileSortView.panelComputer,
      _computerSort,
    );
  }

  void _changeComputerSortDirection() {
    HapticFeedback.selectionClick();
    setState(() {
      _computerSortDirty = true;
      _computerSort = _computerSort.copyWith(
        ascending: !_computerSort.ascending,
      );
      _entries = _sortComputerEntries(_entries);
    });
    _persistSort(
      IosFileSortView.panelComputer,
      _computerSort,
    );
  }

  void _changeDownloadedSortField(IosFileSortField field) {
    if (_downloadedSort.field == field) return;
    HapticFeedback.selectionClick();
    setState(() {
      _downloadedSortDirty = true;
      _downloadedSort = _downloadedSort.copyWith(field: field);
      _downloadedFiles = _sortDownloadedFiles(_downloadedFiles);
    });
    _persistSort(
      IosFileSortView.panelDownloaded,
      _downloadedSort,
    );
  }

  void _changeDownloadedSortDirection() {
    HapticFeedback.selectionClick();
    setState(() {
      _downloadedSortDirty = true;
      _downloadedSort = _downloadedSort.copyWith(
        ascending: !_downloadedSort.ascending,
      );
      _downloadedFiles = _sortDownloadedFiles(_downloadedFiles);
    });
    _persistSort(
      IosFileSortView.panelDownloaded,
      _downloadedSort,
    );
  }

  void _persistSort(
    IosFileSortView view,
    IosFileSortPreference preference,
  ) {
    IosFileSortPreferences.shared.save(view, preference).catchError(
      (Object error) {
        debugPrint('Failed to persist iOS transfer sort preference: $error');
      },
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _jobController = _fileModel.jobController;
    _queue = widget.state.queueFor(_jobController);
    _queue.addListener(_onQueueChanged);
    _managedFileChanges = IosManagedFileCoordinator.shared.changes.listen((_) {
      _downloadListGen++;
      unawaited(_reconcileCompletedDownloads());
      unawaited(_loadDownloadedFiles());
    });
    unawaited(_loadSortPreferences());
    unawaited(_loadFileCapabilities());
    _lastEpoch = widget.ffi.ffiModel.iosReconnectEpoch;
    _lastRustRound = widget.ffi.ffiModel.rustConnectionRound;
    widget.ffi.ffiModel.addListener(_onSessionStateChanged);
    // Ensure the file dialog event loop is running for overwrite confirmations
    // inside normal remote-control sessions (ConnType.defaultConn).
    unawaited(_fileModel.evtLoop.onReady());
    if (_isCurrentRoundReady) {
      _loadInitialDirectory();
    } else {
      _awaitingReconnect = true;
      _reconnectRoundFloor = 0;
      _loadingDir = false;
      _uploadLocked = true;
      _error = '等待连接就绪…';
    }
    unawaited(_reconcileCompletedDownloads());
    unawaited(_loadDownloadedFiles());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _queue.removeListener(_onQueueChanged);
    unawaited(_managedFileChanges?.cancel());
    widget.ffi.ffiModel.removeListener(_onSessionStateChanged);
    if (widget.state.pickerBusy) {
      unawaited(
          widget.filesChannel.invokeMethod('cancelPicker').catchError((_) {}));
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(IosTransferQueue.cleanupExpiredUploadStaging());
      unawaited(_reconcileCompletedDownloads());
      unawaited(_loadDownloadedFiles());
    }
  }

  Future<void> _reconcileCompletedDownloads() async {
    try {
      await _queue.reconcileCompletedDownloads();
    } catch (error) {
      debugPrint('Failed to reconcile completed iOS downloads: $error');
    }
  }

  void _onSessionStateChanged() {
    if (!mounted) return;
    final epoch = widget.ffi.ffiModel.iosReconnectEpoch;
    final rustRound = widget.ffi.ffiModel.rustConnectionRound;
    if (epoch != _lastEpoch) {
      _lastEpoch = epoch;
      _reconnectRoundFloor = rustRound;
      _dirRequestGen++;
      _awaitingReconnect = true;
      setState(() {
        _currentDir = '';
        _entries = const [];
        _multiSelect = false;
        _selectedEntries.clear();
        _uploadLocked = true;
        _loadingDir = false;
        _error = '连接已重连，等待重新连接…';
      });
    }
    if (rustRound != _lastRustRound) {
      _lastRustRound = rustRound;
      _reconnectRoundFloor = rustRound - 1;
      _dirRequestGen++;
      _awaitingReconnect = true;
      setState(() {
        _currentDir = '';
        _entries = const [];
        _multiSelect = false;
        _selectedEntries.clear();
        _uploadLocked = true;
        _loadingDir = false;
        _error = '连接已重连，等待重新连接…';
      });
    }
    if (_awaitingReconnect &&
        rustRound > _reconnectRoundFloor &&
        _isCurrentRoundReady) {
      _awaitingReconnect = false;
      _loadInitialDirectory();
    }
  }

  Future<void> _loadInitialDirectory() async {
    final reqGen = ++_dirRequestGen;
    final sessionGen = widget.ffi.sessionGeneration;
    final epoch = widget.ffi.ffiModel.iosReconnectEpoch;
    setState(() {
      _loadingDir = true;
      _uploadLocked = true;
      _multiSelect = false;
      _selectedEntries.clear();
      _error = null;
    });
    try {
      final read =
          await _fileModel.fileFetcher.fetchRemoteHome(isWindows: _isWindows);
      if (!mounted || reqGen != _dirRequestGen) return;
      if (!_isSessionCurrent(sessionGen, epoch)) {
        _failDirectory('会话已变更，请重新打开文件面板');
        return;
      }
      if (read.home.path.isEmpty) {
        _failDirectory('无法读取被控端目录，请确认被控端已允许文件传输');
        return;
      }
      _applyDirectory(read.current);
    } catch (e) {
      if (!mounted || reqGen != _dirRequestGen) return;
      if (e.toString().contains('session changed')) {
        _failDirectory('会话已变更，请重新打开文件面板');
      } else if (e.toString().contains('timeout')) {
        _failDirectory('目录读取超时（被控端可能未开放远控内文件传输）');
      } else {
        _failDirectory('目录读取失败：$e');
      }
    }
  }

  void _failDirectory(String message) {
    if (!mounted) return;
    setState(() {
      _loadingDir = false;
      _uploadLocked = true;
      _error = message;
    });
  }

  Future<bool> _loadDirectory(String path) async {
    final reqGen = ++_dirRequestGen;
    final sessionGen = widget.ffi.sessionGeneration;
    final epoch = widget.ffi.ffiModel.iosReconnectEpoch;
    setState(() {
      _loadingDir = true;
      _uploadLocked = true;
      _multiSelect = false;
      _selectedEntries.clear();
      _error = null;
    });
    try {
      final dir =
          await _fileModel.fileFetcher.fetchDirectory(path, false, false);
      if (!mounted || reqGen != _dirRequestGen) return false;
      if (!_isSessionCurrent(sessionGen, epoch)) {
        _failDirectory('会话已变更，请重新打开文件面板');
        return false;
      }
      if (dir.path.isEmpty) {
        _failDirectory('目录为空或无权限访问');
        return false;
      }
      _applyDirectory(dir);
      return true;
    } catch (e) {
      if (!mounted || reqGen != _dirRequestGen) return false;
      if (e.toString().contains('session changed')) {
        _failDirectory('会话已变更，请重新打开文件面板');
      } else {
        _failDirectory('读取目录失败：$e');
      }
      return false;
    }
  }

  void _applyDirectory(FileDirectory dir) {
    dir.format(_isWindows);
    final sorted = _sortComputerEntries(dir.entries);
    setState(() {
      _currentDir = dir.path;
      _entries = sorted;
      _loadingDir = false;
      _uploadLocked = false;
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

  void _onQueueChanged() {
    final signature = _queue.records
        .where(
          (record) =>
              record.direction == IosTransferDirection.download &&
              record.status == IosTransferStatus.done &&
              record.readyPath != null,
        )
        .map((record) => '${record.jobId}:${record.readyPath}')
        .join('|');
    if (signature == _readyDownloadSignature) return;
    _readyDownloadSignature = signature;
    if (mounted) {
      unawaited(_loadDownloadedFiles());
    }
  }

  Future<void> _loadDownloadedFiles({bool showLoading = false}) async {
    final generation = ++_downloadListGen;
    final enumerationGeneration =
        IosManagedFileCoordinator.shared.enumerationGeneration;
    if (showLoading && mounted) {
      setState(() {
        _loadingDownloads = true;
        _downloadsError = null;
      });
    }
    try {
      final directory = await IosTransferStorage.downloadsDirectory();
      final files = <_DownloadedFile>[];
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is Link || p.basename(entity.path).startsWith('.')) {
          continue;
        }
        final isDirectory = entity is Directory;
        if (!isDirectory && entity is! File) continue;
        try {
          final name = p.basename(entity.path);
          final stat = await entity.stat();
          final identity = isDirectory
              ? await IosTransferStorage.statDownloadedDirectory(name)
              : await IosTransferStorage.statDownloadedFile(name);
          if (identity == null && Platform.isIOS) continue;
          files.add(
            _DownloadedFile(
              path: entity.path,
              name: name,
              size: stat.size,
              modified: stat.modified,
              isDirectory: isDirectory,
              identity: identity,
            ),
          );
        } catch (error) {
          debugPrint(
              'Failed to inspect downloaded file ${entity.path}: $error');
        }
      }
      final sorted = _sortDownloadedFiles(files);
      final quarantined = await IosTransferStorage.listQuarantinedDownloads();
      if (!mounted ||
          generation != _downloadListGen ||
          enumerationGeneration !=
              IosManagedFileCoordinator.shared.enumerationGeneration) {
        return;
      }
      setState(() {
        _downloadedDirPath = directory.path;
        _downloadedFiles = sorted;
        _quarantinedDownloads = quarantined;
        _loadingDownloads = false;
        _downloadsError = null;
      });
    } catch (error) {
      debugPrint('Failed to list downloaded files: $error');
      if (!mounted || generation != _downloadListGen) return;
      setState(() {
        _loadingDownloads = false;
        _downloadsError = '读取下载目录失败：$error';
      });
    }
  }

  Future<void> _pickAndSendFiles() async {
    if (!_fileCapabilities.filesImportAvailable) {
      if (mounted) showToast('当前系统版本不支持从「文件」选择要发送的项目');
      return;
    }
    if (_sending || widget.state.pickerBusy || !_canSubmit) {
      if (!_canSubmit) showToast('目录不可用，无法发送');
      return;
    }
    final sessionGen = widget.ffi.sessionGeneration;
    final epoch = widget.ffi.ffiModel.iosReconnectEpoch;
    final startRustRound = widget.ffi.ffiModel.rustConnectionRound;
    final targetDir = _currentDir;
    widget.state.pickerBusy = true;
    widget.ffi.ffiModel.beginIosDocumentPicker();
    List<dynamic>? picked;
    try {
      picked = await widget.filesChannel
          .invokeMethod<List<dynamic>>('pickFilesToSend');
    } on PlatformException catch (error) {
      debugPrint('Failed to pick files: $error');
      if (mounted) {
        showToast(iosFilesBridgeErrorText(error, action: '选择文件'));
      }
      return;
    } catch (error) {
      debugPrint('Failed to pick files: $error');
      if (mounted) showToast('选择文件失败');
      return;
    } finally {
      widget.state.pickerBusy = false;
      widget.ffi.ffiModel.endIosDocumentPicker();
    }
    if (picked == null || picked.isEmpty) return;
    final sources = <_IosTransferSource>[];
    final stagedPaths = <String>[];
    for (final item in picked) {
      if (item is! Map) continue;
      final path = item['path'];
      final itemName = item['name'];
      if (path is! String || path.isEmpty) continue;
      stagedPaths.add(path);
      final name = itemName is String && itemName.isNotEmpty
          ? itemName
          : path.split('/').last;
      if (name.isEmpty) continue;
      int size = 0;
      try {
        size = await File(path).length();
      } catch (error) {
        debugPrint('Failed to inspect staged file $path: $error');
      }
      sources.add((
        path: path,
        name: name,
        size: size,
        isDirectory: false,
        entryType: iosFileEntryTypeFile,
      ));
    }
    final sourcePaths = sources.map((source) => source.path).toSet();
    final rejectedPaths =
        stagedPaths.where((path) => !sourcePaths.contains(path)).toList();
    if (rejectedPaths.isNotEmpty) {
      await IosTransferStorage.discardUploadStagingFiles(rejectedPaths);
    }
    if (!_isSessionCurrent(sessionGen, epoch) ||
        widget.ffi.ffiModel.rustConnectionRound != startRustRound) {
      await IosTransferStorage.discardUploadStagingFiles(stagedPaths);
      if (mounted) showToast('连接已重连，请重新操作');
      return;
    }
    if (sources.isEmpty) {
      await IosTransferStorage.discardUploadStagingFiles(stagedPaths);
      if (mounted) showToast('没有可发送的文件');
      return;
    }
    setState(() => _sending = true);
    try {
      final result = await _startUploads(
        sources,
        targetDir: targetDir,
        sessionGeneration: sessionGen,
        reconnectEpoch: epoch,
        rustRound: startRustRound,
        discardUnqueuedStaging: true,
      );
      if (mounted) {
        showToast(
          result.started > 0
              ? (result.warning ?? '已开始发送 ${result.started} 个文件')
              : (result.warning ?? '发送失败'),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _pickAndSendPhotos() async {
    if (_sending || widget.state.pickerBusy || !_canSubmit) {
      if (!_canSubmit) showToast('目录不可用，无法发送');
      return;
    }
    final sessionGen = widget.ffi.sessionGeneration;
    final epoch = widget.ffi.ffiModel.iosReconnectEpoch;
    final startRustRound = widget.ffi.ffiModel.rustConnectionRound;
    final targetDir = _currentDir;
    widget.state.pickerBusy = true;
    widget.ffi.ffiModel.beginIosDocumentPicker();
    final sources = <_IosTransferSource>[];
    try {
      final images = await ImagePicker().pickMultiImage();
      for (final image in images) {
        final rawName =
            image.name.isNotEmpty ? image.name : p.basename(image.path);
        final name = IosTransferStorage.sanitizeFileName(rawName);
        try {
          final staged = await IosTransferStorage.stagePickedFile(
            image.path,
            name,
          );
          var size = 0;
          try {
            size = await File(staged).length();
          } catch (error) {
            debugPrint('Failed to inspect staged photo $name: $error');
          }
          sources.add(
            (
              path: staged,
              name: name,
              size: size,
              isDirectory: false,
              entryType: iosFileEntryTypeFile,
            ),
          );
        } catch (error) {
          debugPrint('Failed to stage picked photo $name: $error');
        }
      }
    } on PlatformException catch (error) {
      debugPrint('Failed to pick photos: $error');
      await IosTransferStorage.discardUploadStagingFiles(
          sources.map((source) => source.path));
      if (mounted) showToast('选择照片失败');
      return;
    } catch (error) {
      debugPrint('Failed to pick photos: $error');
      await IosTransferStorage.discardUploadStagingFiles(
          sources.map((source) => source.path));
      if (mounted) showToast('选择照片失败');
      return;
    } finally {
      widget.state.pickerBusy = false;
      widget.ffi.ffiModel.endIosDocumentPicker();
    }
    if (!_isSessionCurrent(sessionGen, epoch) ||
        widget.ffi.ffiModel.rustConnectionRound != startRustRound) {
      await IosTransferStorage.discardUploadStagingFiles(
          sources.map((source) => source.path));
      if (mounted) showToast('连接已重连，请重新操作');
      return;
    }
    if (sources.isEmpty) {
      if (mounted) showToast('没有可上传的照片');
      return;
    }
    setState(() => _sending = true);
    try {
      final result = await _startUploads(
        sources,
        targetDir: targetDir,
        sessionGeneration: sessionGen,
        reconnectEpoch: epoch,
        rustRound: startRustRound,
        discardUnqueuedStaging: true,
      );
      if (mounted) {
        showToast(
          result.started > 0
              ? '已开始上传 ${result.started} 张照片'
              : (result.warning ?? '上传失败'),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<({int started, String? warning})> _startUploads(
    List<_IosTransferSource> sources, {
    required String targetDir,
    int? batchId,
    int? replaceJobId,
    int? sessionGeneration,
    int? reconnectEpoch,
    int? rustRound,
    bool discardUnqueuedStaging = false,
  }) async {
    final sessionGen = sessionGeneration ?? widget.ffi.sessionGeneration;
    final epoch = reconnectEpoch ?? widget.ffi.ffiModel.iosReconnectEpoch;
    final startRustRound = rustRound ?? widget.ffi.ffiModel.rustConnectionRound;
    if (!_isConnectionCurrent(sessionGen, epoch) ||
        widget.ffi.ffiModel.rustConnectionRound != startRustRound ||
        !_hasFilePermission ||
        targetDir.isEmpty) {
      if (discardUnqueuedStaging) {
        await IosTransferStorage.discardUploadStagingFiles(
            sources.map((source) => source.path));
      }
      if (mounted) showToast('连接已重连，请重新操作');
      return (started: 0, warning: '连接已重连，请重新操作');
    }
    bool canContinue() =>
        _isConnectionCurrent(sessionGen, epoch) &&
        widget.ffi.ffiModel.rustConnectionRound == startRustRound &&
        _hasFilePermission;
    const includeHidden = false;
    final resolvedBatchId = batchId ?? _queue.allocateBatchId();
    final jobs = <({_IosTransferSource source, int jobId, String target})>[];
    String? firstWarning;
    var prepareFailed = 0;
    for (var index = 0; index < sources.length; index++) {
      final source = sources[index];
      final exists = source.isDirectory
          ? Directory(source.path).existsSync()
          : File(source.path).existsSync();
      if (source.path.isEmpty || !exists) {
        if (discardUnqueuedStaging && source.path.isNotEmpty) {
          await IosTransferStorage.deleteUploadStagingFile(source.path);
        }
        prepareFailed++;
        continue;
      }
      final entry = Entry()
        ..name = source.name
        ..path = source.path
        ..size = source.size
        ..entryType = source.entryType;
      final target = PathUtil.join(targetDir, source.name, _isWindows);
      final jobId = _jobController.addTransferJob(entry, false);
      String? warning;
      var blocked = false;
      if (source.isDirectory) {
        final preparation = await prepareIosUploadEmptyDirectories(
          localRootPath: source.path,
          destinationDirectoryPath: targetDir,
          directoryName: source.name,
          remoteIsWindows: _isWindows,
          includeHidden: includeHidden,
          createDirectory: (remotePath) =>
              _jobController.createIosRemoteDirectory(remotePath),
          canContinue: canContinue,
        );
        warning = preparation.errorSummary;
        blocked = !preparation.canProceed;
        if (warning != null) {
          firstWarning ??= warning;
        }
      }
      if (replaceJobId != null && index == 0) {
        _queue.removeRecord(replaceJobId);
      }
      final registered = _queue.registerJob(
        jobId: jobId,
        direction: IosTransferDirection.upload,
        fileName: source.name,
        source: source.path,
        target: target,
        batchId: resolvedBatchId,
        destination: targetDir,
        isDirectory: source.isDirectory,
        entryType: entry.entryType,
        totalBytes: source.size,
        warning: warning,
        sessionGeneration: sessionGen,
        rustRound: startRustRound,
      );
      if (!registered) {
        await IosTransferStorage.deleteUploadStagingFile(source.path);
        _jobController.updateJobStatus(
            jobId, error: '上传队列已关闭；已取消本次上传');
        continue;
      }
      if (blocked) {
        prepareFailed++;
        _jobController.updateJobStatus(
          jobId,
          error: warning ?? '准备上传目录失败',
        );
        continue;
      }
      jobs.add((source: source, jobId: jobId, target: target));
    }
    if (jobs.isEmpty) {
      return (started: 0, warning: firstWarning);
    }
    _jobController
        .registerTransferConflictBatch(jobs.map((item) => item.jobId));
    var started = 0;
    for (final job in jobs) {
      if (!_isConnectionCurrent(sessionGen, epoch) ||
          widget.ffi.ffiModel.rustConnectionRound != startRustRound ||
          !_hasFilePermission) {
        _jobController.unregisterTransferConflictJob(job.jobId);
        _jobController.updateJobStatus(job.jobId, error: '会话或连接已变更');
        continue;
      }
      try {
        final dispatched = await _queue.dispatchJobAccepted(
          sessionGeneration: sessionGen,
          rustRound: startRustRound,
          jobId: job.jobId,
          send: () => bind.sessionSendFilesForRound(
            sessionId: widget.ffi.sessionId,
            actId: job.jobId,
            path: job.source.path,
            to: job.target,
            fileNum: 0,
            includeHidden: includeHidden,
            isRemote: false,
            expectedRound: startRustRound,
            maxBytes: -1,
          ),
        );
        if (dispatched) started++;
      } on IosTransferDispatchUnknownException catch (error) {
        debugPrint(
          'Upload dispatch outcome unknown for ${job.jobId}; keeping staging: $error',
        );
      } catch (error) {
        debugPrint('Failed to send ${job.source.name}: $error');
        _jobController.unregisterTransferConflictJob(job.jobId);
        _jobController.updateJobStatus(
          job.jobId,
          error: '发送失败：$error',
        );
      }
    }
    if (started == 0 && prepareFailed == 0 && firstWarning == null) {
      return (started: 0, warning: null);
    }
    return (started: started, warning: firstWarning);
  }

  Future<({int started, String? warning})> _startDownloads(
    Iterable<Entry> entries, {
    int? batchId,
    int? replaceJobId,
  }) async {
    final sessionGen = widget.ffi.sessionGeneration;
    final epoch = widget.ffi.ffiModel.iosReconnectEpoch;
    final startRustRound = widget.ffi.ffiModel.rustConnectionRound;
    final resolvedBatchId = batchId ?? _queue.allocateBatchId();
    final jobs = <({Entry entry, int jobId, String temporaryPath})>[];
    String? firstWarning;
    for (final entry in entries) {
      if (entry.path.isEmpty) continue;
      if (isIosFileDirectoryLinkEntryType(entry.entryType)) {
        firstWarning ??= '不支持下载符号链接目录';
        continue;
      }
      if ((!entry.isFile && !entry.isDirectory) || entry.path.isEmpty) continue;
      final jobId = _jobController.addTransferJob(entry, true);
      IosDownloadDestination? prepared;
      try {
        prepared = await IosTransferStorage.prepareDownload(
          jobId,
          entry.name,
          isDirectory: entry.isDirectory,
        );
        final destination = prepared;
        String? warning;
        if (entry.isDirectory) {
          final preparation = await readAndPrepareIosDownloadDirectories(
            sourceRoot: entry.path,
            sourceIsWindows: _isWindows,
            stagingRoot: destination.temporaryPath,
            readEmptyDirs: () async {
              final dirs = await _fileModel.fileFetcher
                  .readEmptyDirs(entry.path, false, false);
              return dirs.map((dir) => dir.path).toList(growable: false);
            },
            createDirectory:
                IosTransferStorage.prepareDownloadStagingSubdirectory,
          );
          warning = preparation.warning;
          if (warning != null) firstWarning ??= warning;
        }
        if (replaceJobId != null && jobs.isEmpty) {
          _queue.removeRecord(replaceJobId);
        }
        final registered = _queue.registerJob(
          jobId: jobId,
          direction: IosTransferDirection.download,
          fileName: destination.fileName,
          source: entry.path,
          target: destination.targetPath,
          batchId: resolvedBatchId,
          totalBytes: entry.size,
          temporaryPath: destination.temporaryPath,
          isDirectory: entry.isDirectory,
          entryType: entry.entryType,
          warning: warning,
          sessionGeneration: sessionGen,
          rustRound: startRustRound,
        );
        if (!registered) {
          await IosTransferStorage.discardDownloadStaging(
            destination.temporaryPath,
          );
          _jobController.updateJobStatus(
            jobId,
            error: '下载队列已关闭；已取消本次下载',
          );
          if (_queue.isClosing) {
            for (final pending in jobs) {
              await IosTransferStorage.discardDownloadStaging(
                pending.temporaryPath,
              );
              _jobController.updateJobStatus(
                pending.jobId,
                error: '下载队列已关闭；已取消本次下载',
              );
            }
            jobs.clear();
          }
          break;
        }
        jobs.add(
          (
            entry: entry,
            jobId: jobId,
            temporaryPath: destination.temporaryPath,
          ),
        );
      } catch (error) {
        if (prepared != null) {
          await IosTransferStorage.discardDownloadStaging(
            prepared.temporaryPath,
          );
        }
        debugPrint('Failed to prepare download ${entry.name}: $error');
        _jobController.updateJobStatus(
          jobId,
          error: entry.isDirectory
              ? '准备下载目录失败：$error'
              : '准备下载文件失败：$error',
        );
      }
    }
    if (jobs.isEmpty) return (started: 0, warning: firstWarning);
    _jobController
        .registerTransferConflictBatch(jobs.map((item) => item.jobId));
    final started = await dispatchIosDownloadBatch(
      _queue,
      jobController: _jobController,
      jobs: jobs,
      jobIdOf: (job) => job.jobId,
      temporaryPathOf: (job) => job.temporaryPath,
      sessionGenerationOf: (_) => sessionGen,
      rustRoundOf: (_) => startRustRound,
      sendAccepted: (job, markSubmitted) async {
        if (!_isConnectionCurrent(sessionGen, epoch) ||
            widget.ffi.ffiModel.rustConnectionRound != startRustRound ||
            !_hasFilePermission) {
          throw const IosDownloadConnectionChangedException();
        }
        markSubmitted();
        return await bind.sessionSendFilesForRound(
          sessionId: widget.ffi.sessionId,
          actId: job.jobId,
          path: job.entry.path,
          to: job.temporaryPath,
          fileNum: 0,
          includeHidden: false,
          isRemote: true,
          expectedRound: startRustRound,
          maxBytes: -1,
        );
      },
      onError: (job, error) {
        if (error is IosDownloadConnectionChangedException) {
          _jobController.updateJobStatus(job.jobId, error: '会话或连接已变更');
          return;
        }
        debugPrint('Failed to download ${job.entry.name}: $error');
        _jobController.updateJobStatus(
          job.jobId,
          error: '下载失败：$error',
        );
      },
    );
    return (started: started, warning: firstWarning);
  }

  Future<void> _downloadEntry(Entry entry) async {
    if (isIosFileDirectoryLinkEntryType(entry.entryType)) {
      showToast('不支持下载符号链接目录');
      return;
    }
    if (!entry.isFile && entry.entryType != iosFileEntryTypeDirectory) return;
    HapticFeedback.lightImpact();
    final result = await _startDownloads([entry]);
    if (mounted) {
      showToast(
        result.started > 0
            ? (result.warning ?? '已开始下载 ${entry.name}')
            : (result.warning ?? '下载失败'),
      );
    }
  }

  Future<void> _downloadSelected() async {
    final selected = _selectedEntries.values.toList(growable: false);
    if (selected.any(
      (entry) => isIosFileDirectoryLinkEntryType(entry.entryType),
    )) {
      showToast('不支持下载符号链接目录');
      return;
    }
    final entries = selected
        .where(
          (entry) =>
              entry.isFile || entry.entryType == iosFileEntryTypeDirectory,
        )
        .toList();
    if (entries.isEmpty) return;
    HapticFeedback.lightImpact();
    setState(() {
      _selectedEntries.clear();
      _multiSelect = false;
    });
    final result = await _startDownloads(entries);
    if (mounted) {
      showToast(
        result.started > 0
            ? (result.warning ?? '已开始下载 ${result.started} 个项目')
            : (result.warning ?? '下载失败'),
      );
    }
  }

  Future<void> _retryRecord(IosTransferRecord record) async {
    if (record.status != IosTransferStatus.failed) return;
    final source = (
      path: record.source,
      name: record.fileName,
      size: record.totalBytes,
      isDirectory: record.isDirectory,
      entryType: record.entryType,
    );
    if (record.direction == IosTransferDirection.upload) {
      final destination = record.destination;
      if (destination == null || destination.isEmpty) {
        showToast('原目标目录不可用，无法重试');
        return;
      }
      final result = await _startUploads(
        [source],
        targetDir: destination,
        batchId: record.batchId,
        replaceJobId: record.jobId,
      );
      if (mounted) {
        showToast(
          result.started > 0
              ? (result.warning ?? '已重试发送 ${record.fileName}')
              : (result.warning ?? '重试失败'),
        );
      }
      return;
    }
    final entry = Entry()
      ..name = record.fileName
      ..path = record.source
      ..size = record.totalBytes
      ..entryType = record.entryType;
    final result = await _startDownloads(
      [entry],
      batchId: record.batchId,
      replaceJobId: record.jobId,
    );
    if (mounted) {
      showToast(
        result.started > 0
            ? (result.warning ?? '已重试下载 ${record.fileName}')
            : (result.warning ?? '重试失败'),
      );
    }
  }

  Future<void> _runFileBridgeAction({
    required String path,
    required IosManagedFileOperationKind kind,
    required String actionName,
    String? successMessage,
    IosFileIdentity? expectedIdentity,
    Rect? anchor,
  }) async {
    final available = switch (kind) {
      IosManagedFileOperationKind.export =>
        _fileCapabilities.filesExportAvailable,
      IosManagedFileOperationKind.preview => _fileCapabilities.previewAvailable,
      IosManagedFileOperationKind.share => _fileCapabilities.shareAvailable,
      IosManagedFileOperationKind.delete ||
      IosManagedFileOperationKind.publish =>
        true,
    };
    if (!available) {
      if (mounted) showToast('当前系统版本不支持$actionName');
      return;
    }
    final lease =
        IosManagedFileOperations.shared.beginFileOperation(path, kind);
    if (lease == null) {
      if (mounted) showToast('文件正在删除或发布，请稍后再试');
      return;
    }
    widget.ffi.ffiModel.beginIosDocumentPicker();
    try {
      final completed = await openIosManagedDownloadFile(
        bridge: IosFileBridge(widget.filesChannel),
        path: path,
        kind: kind,
        actionName: actionName,
        expectedIdentity: expectedIdentity,
        anchor: anchor,
        queue: _queue,
        onError: (message) {
          if (mounted) showToast(message);
        },
      );
      if (completed && successMessage != null && mounted) {
        showToast(successMessage);
      }
    } catch (error) {
      debugPrint('$actionName failed: $error');
      if (mounted) showToast('$actionName失败');
    } finally {
      widget.ffi.ffiModel.endIosDocumentPicker();
      lease.release();
    }
  }

  Future<void> _savePath(
    String path,
    String name,
    Rect? anchor, {
    IosFileIdentity? identity,
  }) async {
    await _runFileBridgeAction(
      path: path,
      kind: IosManagedFileOperationKind.export,
      actionName: '保存到「文件」',
      successMessage: '已保存到「文件」：$name',
      expectedIdentity: identity,
    );
  }

  Future<void> _previewPath(
    String path,
    Rect? anchor, {
    IosFileIdentity? identity,
  }) async {
    await _runFileBridgeAction(
      path: path,
      kind: IosManagedFileOperationKind.preview,
      actionName: '预览',
      expectedIdentity: identity,
    );
  }

  Future<void> _sharePath(
    String path,
    Rect? anchor, {
    IosFileIdentity? identity,
  }) async {
    await _runFileBridgeAction(
      path: path,
      kind: IosManagedFileOperationKind.share,
      actionName: '分享',
      expectedIdentity: identity,
      anchor: anchor,
    );
  }

  Future<void> _saveRecord(
    IosTransferRecord record,
    Rect? anchor,
  ) async {
    final path = record.readyPath;
    if (path == null) return;
    await _savePath(path, record.fileName, anchor,
        identity: record.fileIdentity);
  }

  Future<void> _previewRecord(
    IosTransferRecord record,
    Rect? anchor,
  ) async {
    final path = record.readyPath;
    if (path == null) return;
    await _previewPath(path, anchor, identity: record.fileIdentity);
  }

  Future<void> _shareRecord(
    IosTransferRecord record,
    Rect? anchor,
  ) async {
    final path = record.readyPath;
    if (path == null) return;
    await _sharePath(path, anchor, identity: record.fileIdentity);
  }

  Future<void> _deleteDownloadedFile(_DownloadedFile file) async {
    if (file.isDirectory) {
      if (mounted) {
        showToast('暂不支持在 App 内单独删除整个下载目录，请在「文件」App 中管理');
      }
      return;
    }
    var identity = file.identity;
    if (identity == null) {
      try {
        identity = await IosTransferStorage.statDownloadedFile(file.name);
      } catch (error) {
        debugPrint('Failed to inspect downloaded file ${file.name}: $error');
        if (mounted) showToast('无法安全确认该文件，已取消删除');
        return;
      }
    }
    if (identity == null) {
      IosManagedFileCoordinator.shared.reportRemoved(
        file.path,
        kind: IosManagedFileChangeKind.missing,
      );
      if (mounted) showToast('文件已在外部删除');
      return;
    }
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('删除已下载文件'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  file.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                const Text('仅删除 App 下载目录中的本地副本，不会影响电脑上的原文件'),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(dialogContext).colorScheme.error,
                  foregroundColor: Theme.of(dialogContext).colorScheme.onError,
                ),
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('删除'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    try {
      final outcome = await IosManagedFileDeleteService.delete(
        name: file.name,
        identity: identity,
      );
      if (mounted) {
        showToast(outcome.missing ? '文件已在外部删除' : '已删除本地副本');
      }
    } on IosFileOperationBusyException catch (error) {
      if (mounted) showToast(error.message);
    } on IosFileDeleteException catch (error) {
      debugPrint('Failed to delete downloaded file: $error');
      if (mounted) {
        showToast(
          error.code == 'recoverable_quarantine'
              ? '文件已移入隔离区且未删除，可点击「恢复隔离文件」处理'
              : '删除失败：$error',
        );
        if (error.code == 'recoverable_quarantine') {
          unawaited(_loadDownloadedFiles());
        }
      }
    } catch (error) {
      debugPrint('Failed to delete downloaded file: $error');
      if (mounted) showToast('删除失败，请稍后重试');
    }
  }

  Future<void> _restoreQuarantined(IosQuarantinedDownload item) async {
    try {
      await IosTransferStorage.restoreQuarantinedDownload(
        item.quarantineName,
      );
      if (mounted) showToast('已恢复 ${item.originalName}');
    } on IosFileDeleteException catch (error) {
      debugPrint('Failed to restore quarantined file: $error');
      if (mounted) {
        final message = switch (error.code) {
          'restore_conflict' => '下载目录中仍有同名文件，已保留隔离副本：${item.originalName}',
          'not_found' || 'missing' => '隔离文件已不存在，列表已刷新',
          _ => '恢复失败：$error',
        };
        showToast(message);
      }
    } catch (error) {
      debugPrint('Failed to restore quarantined file: $error');
      if (mounted) showToast('恢复失败，请稍后重试');
    }
    if (mounted) {
      await _loadDownloadedFiles(showLoading: true);
    }
  }

  Future<void> _showQuarantineRecovery() async {
    if (_quarantinedDownloads.isEmpty) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final items = _quarantinedDownloads;
            return AlertDialog(
              title: const Text('恢复隔离文件'),
              content: SizedBox(
                width: double.maxFinite,
                child: items.isEmpty
                    ? const Text('没有待恢复的隔离文件')
                    : ListView.separated(
                        shrinkWrap: true,
                        itemCount: items.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final item = items[index];
                          return Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.originalName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      item.originalExists
                                          ? '下载目录中已有同名文件，恢复会保留隔离副本'
                                          : '将以独占重命名恢复到下载目录',
                                      style:
                                          Theme.of(context).textTheme.bodySmall,
                                    ),
                                  ],
                                ),
                              ),
                              TextButton(
                                onPressed: () async {
                                  await _restoreQuarantined(item);
                                  if (dialogContext.mounted) {
                                    setDialogState(() {});
                                  }
                                },
                                child: const Text('恢复'),
                              ),
                            ],
                          );
                        },
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('关闭'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _toggleMultiSelect() {
    setState(() {
      _multiSelect = !_multiSelect;
      if (!_multiSelect) {
        _selectedEntries.clear();
      }
    });
  }

  void _toggleSelected(Entry entry) {
    if (isIosFileDirectoryLinkEntryType(entry.entryType)) {
      showToast('不支持下载符号链接目录');
      return;
    }
    if (!entry.isFile && entry.entryType != iosFileEntryTypeDirectory) return;
    setState(() {
      if (_selectedEntries.containsKey(entry.path)) {
        _selectedEntries.remove(entry.path);
      } else {
        _selectedEntries[entry.path] = entry;
      }
    });
  }

  void _selectAllFiles() {
    setState(() {
      _selectedEntries.clear();
      for (final entry in _entries) {
        if (entry.isFile || entry.entryType == iosFileEntryTypeDirectory) {
          _selectedEntries[entry.path] = entry;
        }
      }
    });
  }

  void _switchTab(int index) {
    if (_tabIndex == index) return;
    HapticFeedback.selectionClick();
    setState(() {
      _tabIndex = index;
      _multiSelect = false;
      _selectedEntries.clear();
    });
    if (index == 1) {
      unawaited(_loadDownloadedFiles(showLoading: true));
    }
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
      child: Row(
        children: [
          const Icon(Icons.folder_outlined, color: Colors.white, size: 20),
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
            icon: const Icon(Icons.refresh, color: Colors.white70, size: 20),
            onPressed: () {
              HapticFeedback.selectionClick();
              if (_tabIndex == 1) {
                unawaited(_loadDownloadedFiles(showLoading: true));
              } else if (_currentDir.isNotEmpty) {
                _loadDirectory(_currentDir);
              } else {
                _loadInitialDirectory();
              }
            },
          ),
          IconButton(
            icon: const Icon(Icons.close, color: Colors.white70, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  String _sortFieldLabel(IosFileSortField field) {
    switch (field) {
      case IosFileSortField.name:
        return '名称';
      case IosFileSortField.type:
        return '类型';
      case IosFileSortField.modified:
        return '日期';
      case IosFileSortField.size:
        return '大小';
    }
  }

  IconData _sortFieldIcon(IosFileSortField field) {
    switch (field) {
      case IosFileSortField.name:
        return Icons.sort_by_alpha;
      case IosFileSortField.type:
        return Icons.category_outlined;
      case IosFileSortField.modified:
        return Icons.schedule;
      case IosFileSortField.size:
        return Icons.straighten;
    }
  }

  Widget _buildSortToolbar({
    required String keyPrefix,
    required IosFileSortPreference preference,
    required ValueChanged<IosFileSortField> onFieldChanged,
    required VoidCallback onDirectionChanged,
  }) {
    const panelFields = [
      IosFileSortField.name,
      IosFileSortField.modified,
      IosFileSortField.size,
    ];
    final directionLabel = preference.ascending ? '升序' : '降序';
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.fromLTRB(10, 2, 4, 2),
      decoration: BoxDecoration(
        color: _cardColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _borderColor, width: 0.5),
      ),
      child: Row(
        children: [
          const Icon(Icons.sort_rounded, color: Colors.white54, size: 16),
          const SizedBox(width: 6),
          const Text(
            '排序',
            style: TextStyle(color: Colors.white54, fontSize: 11),
          ),
          const Spacer(),
          PopupMenuButton<IosFileSortField>(
            key: ValueKey('$keyPrefix-field'),
            tooltip:
                '当前按${_sortFieldLabel(preference.field)}$directionLabel，点击更改字段',
            initialValue: preference.field,
            onSelected: onFieldChanged,
            itemBuilder: (context) => panelFields
                .map(
                  (field) => CheckedPopupMenuItem<IosFileSortField>(
                    value: field,
                    checked: field == preference.field,
                    child: Text(_sortFieldLabel(field)),
                  ),
                )
                .toList(),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _sortFieldIcon(preference.field),
                    color: Colors.white70,
                    size: 16,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    _sortFieldLabel(preference.field),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 2),
                  const Icon(
                    Icons.arrow_drop_down,
                    color: Colors.white54,
                    size: 18,
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            key: ValueKey('$keyPrefix-direction'),
            tooltip: '当前$directionLabel，点击切换',
            onPressed: onDirectionChanged,
            visualDensity: VisualDensity.compact,
            icon: Icon(
              preference.ascending
                  ? Icons.arrow_upward_rounded
                  : Icons.arrow_downward_rounded,
              color: Colors.blueAccent,
              size: 18,
            ),
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
            padding: EdgeInsets.zero,
          ),
        ],
      ),
    );
  }

  Widget _buildTabBar() {
    final downloadedCount = _downloadedFiles.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Container(
        height: 38,
        decoration: BoxDecoration(
          color: _cardColor,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: _borderColor, width: 0.5),
        ),
        child: Row(
          children: [
            Expanded(
              child: _buildTabButton('电脑', 0, Icons.computer_rounded),
            ),
            Expanded(
              child: _buildTabButton(
                downloadedCount > 0 ? '已下载 ($downloadedCount)' : '已下载',
                1,
                Icons.download_done_rounded,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTabButton(String label, int index, IconData icon) {
    final selected = _tabIndex == index;
    return InkWell(
      key: ValueKey('ios-files-tab-$index'),
      onTap: () => _switchTab(index),
      borderRadius: BorderRadius.circular(10),
      child: Container(
        decoration: BoxDecoration(
          color: selected
              ? Colors.blueAccent.withOpacity(0.2)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 16,
              color: selected ? Colors.blueAccent : Colors.white54,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: selected ? Colors.white : Colors.white54,
                fontSize: 12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQueueSection() {
    return AnimatedBuilder(
      animation: _queue,
      builder: (context, _) {
        if (_queue.isEmpty) return const SizedBox.shrink();
        return Container(
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          decoration: BoxDecoration(
            color: _cardColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: _borderColor, width: 0.5),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(12, 8, 12, 2),
                child: Row(
                  children: [
                    Icon(Icons.swap_vert_rounded,
                        color: Colors.white70, size: 17),
                    SizedBox(width: 7),
                    Text(
                      '传输队列',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              IosTransferQueueView(
                queue: _queue,
                maxHeight: 170,
                onRetry: _retryRecord,
                onSave: _saveRecord,
                onPreview: _previewRecord,
                onShare: _shareRecord,
                saveEnabled: _fileCapabilities.filesExportAvailable,
                previewEnabled: _fileCapabilities.previewAvailable,
                shareEnabled: _fileCapabilities.shareAvailable,
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildComputerTab() {
    final uploadBaseEnabled =
        !_sending && !widget.state.pickerBusy && _canSubmit;
    final fileUploadEnabled =
        uploadBaseEnabled && _fileCapabilities.filesImportAvailable;
    final photoUploadEnabled = uploadBaseEnabled;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: fileUploadEnabled ? _pickAndSendFiles : null,
                  icon: const Icon(Icons.upload_file_rounded, size: 18),
                  label: Text(
                    _sending ? '正在发起...' : '发送文件到当前目录',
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
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: photoUploadEnabled ? _pickAndSendPhotos : null,
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: const Text(
                    '相册多选上传',
                    overflow: TextOverflow.ellipsis,
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: _borderColor),
                    padding: const EdgeInsets.symmetric(vertical: 11),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        _buildSortToolbar(
          keyPrefix: 'ios-computer-sort',
          preference: _computerSort,
          onFieldChanged: _changeComputerSortField,
          onDirectionChanged: _changeComputerSortDirection,
        ),
        if (_currentDir.isNotEmpty)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            padding: const EdgeInsets.fromLTRB(8, 5, 6, 5),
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
                    padding: EdgeInsets.all(4),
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
                      color: Colors.white70,
                      fontSize: 12,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: _entries.any(
                    (entry) =>
                        entry.isFile ||
                        entry.entryType == iosFileEntryTypeDirectory,
                  )
                      ? _toggleMultiSelect
                      : null,
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.blueAccent,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                  ),
                  child: Text(_multiSelect ? '完成' : '多选'),
                ),
              ],
            ),
          ),
        if (_multiSelect)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                Text(
                  '已选 ${_selectedEntries.length} 个项目',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const Spacer(),
                TextButton(
                  onPressed: _selectAllFiles,
                  child: const Text('全选'),
                ),
                const SizedBox(width: 4),
                FilledButton.icon(
                  onPressed:
                      _selectedEntries.isEmpty ? null : _downloadSelected,
                  icon: const Icon(Icons.download_rounded, size: 16),
                  label: const Text('下载所选'),
                  style: FilledButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    minimumSize: const Size(0, 34),
                  ),
                ),
              ],
            ),
          ),
        if (_loadingDir)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(28),
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        else if (_error != null)
          Center(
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
        else if (_entries.isEmpty)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(28),
              child: Text(
                '空目录',
                style: TextStyle(color: Colors.white54, fontSize: 13),
              ),
            ),
          )
        else
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            itemCount: _entries.length,
            separatorBuilder: (_, __) => const Divider(
              height: 1,
              color: Color(0x14FFFFFF),
            ),
            itemBuilder: (context, index) {
              final entry = _entries[index];
              final selectable = entry.isFile ||
                  entry.entryType == iosFileEntryTypeDirectory;
              final selected = _selectedEntries.containsKey(entry.path);
              return ListTile(
                dense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
                leading: _multiSelect && selectable
                    ? Checkbox(
                        value: selected,
                        onChanged: (_) => _toggleSelected(entry),
                      )
                    : Icon(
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
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                subtitle: entry.isFile || entry.isDirectory
                    ? Text(
                        entry.isDirectory ? '目录' : formatIosTransferBytes(entry.size),
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 11),
                      )
                    : null,
                trailing: entry.isDirectory
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (!_multiSelect)
                            IconButton(
                              tooltip: '下载目录',
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 34,
                                minHeight: 34,
                              ),
                              onPressed: () => _downloadEntry(entry),
                              icon: const Icon(
                                Icons.download_rounded,
                                color: Colors.blueAccent,
                                size: 20,
                              ),
                            ),
                          const Icon(Icons.chevron_right,
                              color: Colors.white38, size: 20),
                        ],
                      )
                    : (_multiSelect
                        ? null
                        : const Icon(Icons.download_rounded,
                            color: Colors.blueAccent, size: 20)),
                onTap: () {
                  if (_multiSelect && selectable) {
                    _toggleSelected(entry);
                    return;
                  }
                  if (entry.isDirectory) {
                    HapticFeedback.selectionClick();
                    final next = entry.path.isNotEmpty
                        ? entry.path
                        : PathUtil.join(_currentDir, entry.name, _isWindows);
                    _loadDirectory(next);
                  } else {
                    _downloadEntry(entry);
                  }
                },
                onLongPress: selectable
                    ? () {
                        if (!_multiSelect) {
                          setState(() => _multiSelect = true);
                        }
                        _toggleSelected(entry);
                      }
                    : null,
              );
            },
          ),
      ],
    );
  }

  Widget _buildDownloadsTab() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: _cardColor,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: _borderColor, width: 0.5),
          ),
          child: Row(
            children: [
              const Icon(Icons.folder_special_outlined,
                  color: Colors.blueAccent, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _downloadedDirPath.isEmpty
                      ? 'App 独立下载目录'
                      : _downloadedDirPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        _buildSortToolbar(
          keyPrefix: 'ios-downloaded-sort',
          preference: _downloadedSort,
          onFieldChanged: _changeDownloadedSortField,
          onDirectionChanged: _changeDownloadedSortDirection,
        ),
        if (_quarantinedDownloads.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Material(
              color: const Color(0x29FF9800),
              borderRadius: BorderRadius.circular(10),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: _showQuarantineRecovery,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.restore,
                        color: Colors.orangeAccent,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '发现 ${_quarantinedDownloads.length} 个隔离文件尚未删除',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const Text(
                        '恢复隔离文件',
                        style: TextStyle(
                          color: Colors.orangeAccent,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        if (_loadingDownloads)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(28),
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        else if (_downloadsError != null)
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _downloadsError!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextButton(
                    onPressed: () => _loadDownloadedFiles(showLoading: true),
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          )
        else if (_downloadedFiles.isEmpty)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(28),
              child: Text(
                '还没有已完成的下载文件',
                style: TextStyle(color: Colors.white54, fontSize: 13),
              ),
            ),
          )
        else
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            itemCount: _downloadedFiles.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final file = _downloadedFiles[index];
              return Container(
                padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
                decoration: BoxDecoration(
                  color: _cardColor,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: _borderColor, width: 0.5),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          file.isDirectory
                              ? Icons.folder_rounded
                              : Icons.insert_drive_file_outlined,
                          color: Colors.greenAccent,
                          size: 21,
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                file.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              Text(
                                file.isDirectory
                                    ? '目录'
                                    : formatIosTransferBytes(file.size),
                                style: const TextStyle(
                                  color: Colors.white54,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 2,
                      runSpacing: 2,
                      children: [
                        _buildDownloadedAction(
                          '保存到文件',
                          (anchor) => _savePath(
                            file.path,
                            file.name,
                            anchor,
                            identity: file.identity,
                          ),
                          enabled: !file.isDirectory &&
                              _fileCapabilities.filesExportAvailable,
                        ),
                        _buildDownloadedAction(
                          '预览',
                          (anchor) => _previewPath(
                            file.path,
                            anchor,
                            identity: file.identity,
                          ),
                          enabled: !file.isDirectory &&
                              _fileCapabilities.previewAvailable,
                        ),
                        _buildDownloadedAction(
                          '分享',
                          (anchor) => _sharePath(
                            file.path,
                            anchor,
                            identity: file.identity,
                          ),
                          enabled: !file.isDirectory &&
                              _fileCapabilities.shareAvailable,
                        ),
                        _buildDownloadedAction(
                          '删除',
                          (_) => _deleteDownloadedFile(file),
                          color: Colors.redAccent.withOpacity(0.82),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _buildDownloadedAction(
    String label,
    Future<void> Function(Rect? anchor) onTap, {
    bool enabled = true,
    Color? color,
  }) {
    return Builder(
      builder: (buttonContext) => TextButton(
        onPressed: enabled ? () => onTap(_anchorRect(buttonContext)) : null,
        style: TextButton.styleFrom(
          foregroundColor: color ?? Colors.blueAccent,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          minimumSize: const Size(0, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: Text(
          label,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.of(context).size.height * 0.82;
    return SafeArea(
      top: false,
      child: Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        decoration: const BoxDecoration(
          color: _bgColor,
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        child: SingleChildScrollView(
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
              _buildHeader(),
              _buildTabBar(),
              _buildQueueSection(),
              if (_tabIndex == 0) _buildComputerTab() else _buildDownloadsTab(),
            ],
          ),
        ),
      ),
    );
  }
}

Rect? _anchorRect(BuildContext context) {
  final renderObject = context.findRenderObject();
  if (renderObject is! RenderBox || !renderObject.hasSize) return null;
  final origin = renderObject.localToGlobal(Offset.zero);
  return Rect.fromLTWH(
    origin.dx,
    origin.dy,
    renderObject.size.width,
    renderObject.size.height,
  );
}
