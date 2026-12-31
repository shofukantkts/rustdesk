import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/file_model.dart';

enum IosTransferDirection { upload, download }

enum IosTransferStatus { inProgress, done, cancelled, failed }

class IosTransferRecord {
  const IosTransferRecord({
    required this.jobId,
    required this.direction,
    required this.fileName,
    required this.source,
    required this.target,
    required this.batchId,
    required this.status,
    this.destination,
    this.isDirectory = false,
    this.totalBytes = 0,
    this.transferredBytes = 0,
    this.speedBytesPerSecond = 0,
    this.temporaryPath,
    this.readyPath,
    this.error,
    this.finalizing = false,
  });

  final int jobId;
  final IosTransferDirection direction;
  final String fileName;
  final String source;
  final String target;
  final String? destination;
  final bool isDirectory;
  final int batchId;
  final IosTransferStatus status;
  final int totalBytes;
  final int transferredBytes;
  final double speedBytesPerSecond;
  final String? temporaryPath;
  final String? readyPath;
  final String? error;
  final bool finalizing;

  double? get progress {
    if (totalBytes <= 0) return null;
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  double? get etaSeconds {
    if (status != IosTransferStatus.inProgress ||
        finalizing ||
        totalBytes <= 0 ||
        speedBytesPerSecond <= 0 ||
        transferredBytes >= totalBytes) {
      return null;
    }
    return (totalBytes - transferredBytes) / speedBytesPerSecond;
  }

  IosTransferRecord copyWith({
    IosTransferStatus? status,
    int? totalBytes,
    int? transferredBytes,
    double? speedBytesPerSecond,
    String? temporaryPath,
    String? readyPath,
    String? target,
    String? error,
    bool? finalizing,
    bool clearError = false,
  }) {
    return IosTransferRecord(
      jobId: jobId,
      direction: direction,
      fileName: fileName,
      source: source,
      target: target ?? this.target,
      destination: destination,
      isDirectory: isDirectory,
      batchId: batchId,
      status: status ?? this.status,
      totalBytes: totalBytes ?? this.totalBytes,
      transferredBytes: transferredBytes ?? this.transferredBytes,
      speedBytesPerSecond: speedBytesPerSecond ?? this.speedBytesPerSecond,
      temporaryPath: temporaryPath ?? this.temporaryPath,
      readyPath: readyPath ?? this.readyPath,
      error: clearError ? null : (error ?? this.error),
      finalizing: finalizing ?? this.finalizing,
    );
  }
}

typedef IosDownloadCommit = Future<String> Function(
  String temporaryPath,
  String fileName,
);

/// Session-scoped transfer metadata. Job progress still lives in [JobController];
/// this queue adds the paths and lifecycle guarantees needed by the iOS UI.
class IosTransferQueue extends ChangeNotifier {
  IosTransferQueue({
    JobController? jobController,
    Future<void> Function(int jobId)? cancelJob,
    IosDownloadCommit? commitDownload,
  })  : _jobController = jobController,
        _commitDownload =
            commitDownload ?? IosTransferStorage.commitDownloadedFile {
    _cancelJob = cancelJob ??
        (jobController == null ? (_) async {} : jobController.cancelJobById);
    if (jobController != null) {
      _jobSubscription = jobController.jobTable.listen(_applyJobs);
      syncFromJobController();
    }
  }

  final JobController? _jobController;
  final IosDownloadCommit _commitDownload;
  late final Future<void> Function(int jobId) _cancelJob;
  StreamSubscription<List<JobProgress>>? _jobSubscription;
  final Map<int, IosTransferRecord> _records = {};
  final Set<int> _committingJobIds = {};
  int _nextBatchId = 1;
  bool _disposed = false;

  List<IosTransferRecord> get records =>
      List<IosTransferRecord>.unmodifiable(_records.values);

  bool get isEmpty => _records.isEmpty;

  int allocateBatchId() => _nextBatchId++;

  IosTransferRecord? recordFor(int jobId) => _records[jobId];

  bool canDispatch(int jobId) =>
      _records[jobId]?.status == IosTransferStatus.inProgress;

  void registerJob({
    required int jobId,
    required IosTransferDirection direction,
    required String fileName,
    required String source,
    required String target,
    required int batchId,
    String? destination,
    bool isDirectory = false,
    int totalBytes = 0,
    String? temporaryPath,
  }) {
    final current = _records[jobId];
    if (current?.status == IosTransferStatus.cancelled) return;
    _records[jobId] = IosTransferRecord(
      jobId: jobId,
      direction: direction,
      fileName: fileName,
      source: source,
      target: target,
      destination: destination,
      isDirectory: isDirectory,
      batchId: batchId,
      status: IosTransferStatus.inProgress,
      totalBytes: totalBytes,
      temporaryPath: temporaryPath,
    );
    _notify();
    syncFromJobController();
  }

  void replaceFailedWithRetry(int failedJobId, IosTransferRecord retry) {
    final failed = _records[failedJobId];
    if (failed == null || failed.status != IosTransferStatus.failed) return;
    _records.remove(failedJobId);
    _records[retry.jobId] = retry;
    _notify();
    syncFromJobController();
  }

  void removeRecord(int jobId) {
    if (_records.remove(jobId) != null) {
      _notify();
    }
  }

  void syncFromJobController() {
    final jobs = _jobController?.jobTable;
    if (jobs == null) return;
    var changed = false;
    for (final job in jobs) {
      if (job.type != JobType.transfer) continue;
      changed = _applyJob(job, notify: false) || changed;
    }
    if (changed) _notify();
  }

  void _applyJobs(List<JobProgress> jobs) {
    var changed = false;
    for (final job in jobs) {
      if (job.type != JobType.transfer) continue;
      changed = _applyJob(job, notify: false) || changed;
    }
    if (changed) _notify();
  }

  bool _applyJob(JobProgress job, {required bool notify}) {
    final current = _records[job.id];
    if (current == null ||
        current.status == IosTransferStatus.cancelled ||
        current.status == IosTransferStatus.failed) {
      return false;
    }

    final nextStatus = _statusForJob(job);
    final total = job.totalSize > 0 ? job.totalSize : current.totalBytes;
    var transferred =
        job.finishedSize >= 0 ? job.finishedSize : current.transferredBytes;
    if (nextStatus == IosTransferStatus.done && total > 0 && transferred == 0) {
      transferred = total;
    }

    final needsDownloadCommit =
        current.direction == IosTransferDirection.download &&
            (current.finalizing || nextStatus == IosTransferStatus.done) &&
            current.temporaryPath != null &&
            current.readyPath == null &&
            nextStatus != IosTransferStatus.cancelled &&
            nextStatus != IosTransferStatus.failed;
    final updated = current.copyWith(
      status: needsDownloadCommit ? IosTransferStatus.inProgress : nextStatus,
      totalBytes: total,
      transferredBytes: transferred,
      speedBytesPerSecond: job.speed,
      error: nextStatus == IosTransferStatus.failed
          ? (job.err.isEmpty ? '传输失败' : job.err)
          : null,
      clearError: nextStatus != IosTransferStatus.failed,
      finalizing: needsDownloadCommit,
    );
    final changed = !_sameState(current, updated);
    if (changed) {
      _records[job.id] = updated;
      if (notify) _notify();
      if (current.status == IosTransferStatus.inProgress &&
          (nextStatus == IosTransferStatus.done ||
              nextStatus == IosTransferStatus.cancelled) &&
          current.direction == IosTransferDirection.upload) {
        unawaited(
          IosTransferStorage.deleteUploadStagingFile(current.source),
        );
      }
    }
    if (needsDownloadCommit && !_committingJobIds.contains(job.id)) {
      unawaited(_finishDownload(job.id));
    }
    return changed;
  }

  IosTransferStatus _statusForJob(JobProgress job) {
    if (job.err == 'cancel' || job.err == 'skipped') {
      return IosTransferStatus.cancelled;
    }
    switch (job.state) {
      case JobState.done:
        return IosTransferStatus.done;
      case JobState.error:
        return IosTransferStatus.failed;
      case JobState.none:
      case JobState.inProgress:
      case JobState.paused:
        return IosTransferStatus.inProgress;
    }
  }

  bool _sameState(IosTransferRecord a, IosTransferRecord b) {
    return a.status == b.status &&
        a.totalBytes == b.totalBytes &&
        a.transferredBytes == b.transferredBytes &&
        a.speedBytesPerSecond == b.speedBytesPerSecond &&
        a.error == b.error &&
        a.finalizing == b.finalizing &&
        a.readyPath == b.readyPath &&
        a.target == b.target;
  }

  Future<void> _finishDownload(int jobId) async {
    final current = _records[jobId];
    final temporaryPath = current?.temporaryPath;
    if (current == null || temporaryPath == null) return;
    if (!_committingJobIds.add(jobId)) return;
    try {
      final readyPath = await _commitDownload(temporaryPath, current.fileName);
      if (_disposed) return;
      final latest = _records[jobId];
      if (latest == null) return;
      if (latest.status != IosTransferStatus.inProgress || !latest.finalizing) {
        await _deleteIfExists(readyPath);
        return;
      }
      _records[jobId] = latest.copyWith(
        status: IosTransferStatus.done,
        target: readyPath,
        readyPath: readyPath,
        finalizing: false,
      );
      _notify();
    } catch (error, stack) {
      debugPrint('Failed to commit iOS download $jobId: $error\n$stack');
      if (_disposed) return;
      final latest = _records[jobId];
      if (latest == null || latest.status == IosTransferStatus.cancelled) {
        return;
      }
      _records[jobId] = latest.copyWith(
        status: IosTransferStatus.failed,
        error: '保存下载文件失败：$error',
        finalizing: false,
      );
      _notify();
    } finally {
      _committingJobIds.remove(jobId);
    }
  }

  Future<void> cancelJobById(int jobId) async {
    final current = _records[jobId];
    if (current == null || current.status != IosTransferStatus.inProgress) {
      return;
    }
    _records[jobId] = current.copyWith(
      status: IosTransferStatus.cancelled,
      finalizing: false,
    );
    _notify();
    final temporaryPath = current.temporaryPath;
    if (temporaryPath != null) {
      unawaited(_deleteIfExists(temporaryPath));
    }
    if (current.direction == IosTransferDirection.upload) {
      unawaited(
        IosTransferStorage.deleteUploadStagingFile(current.source),
      );
    }
    await _cancelJob(jobId);
  }

  Future<void> _deleteIfExists(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (error) {
      debugPrint('Failed to remove transfer temporary file $path: $error');
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_jobSubscription?.cancel());
    super.dispose();
  }
}

class IosDownloadDestination {
  const IosDownloadDestination({
    required this.fileName,
    required this.temporaryPath,
    required this.targetPath,
  });

  final String fileName;
  final String temporaryPath;
  final String targetPath;
}

class IosTransferStorage {
  static int _sequence = 0;
  static Future<void> _commitBarrier = Future<void>.value();

  static Future<Directory> downloadsDirectory() async {
    final documents = await getApplicationDocumentsDirectory();
    final directory = Directory(p.join(documents.path, 'RustDeskDownloads'));
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  static Future<IosDownloadDestination> prepareDownload(
    int jobId,
    String fileName,
  ) async {
    final downloads = await downloadsDirectory();
    final support = await getApplicationSupportDirectory();
    final safeName = sanitizeFileName(fileName);
    final stagingDirectory = Directory(
      p.join(
        support.path,
        'RustDeskTransferStaging',
        'downloads',
        '${jobId}_${DateTime.now().microsecondsSinceEpoch}_${_sequence++}',
      ),
    );
    await stagingDirectory.create(recursive: true);
    return IosDownloadDestination(
      fileName: safeName,
      temporaryPath: p.join(stagingDirectory.path, safeName),
      targetPath: p.join(downloads.path, safeName),
    );
  }

  static Future<String> availableDownloadPath(String fileName) async {
    final downloads = await downloadsDirectory();
    final safeName = sanitizeFileName(fileName);
    final extension = p.extension(safeName);
    final stem = p.basenameWithoutExtension(safeName);
    for (var index = 0;; index++) {
      final candidate = p.join(
        downloads.path,
        index == 0 ? safeName : '$stem ($index)$extension',
      );
      final type = await FileSystemEntity.type(candidate, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return candidate;
      }
    }
  }

  static Future<String> stagePickedFile(
    String sourcePath,
    String fileName,
  ) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw FileSystemException('Source file does not exist', sourcePath);
    }
    final support = await getApplicationSupportDirectory();
    final safeName = sanitizeFileName(fileName);
    final stagingDirectory = Directory(
      p.join(
        support.path,
        'RustDeskTransferStaging',
        'uploads',
        '${DateTime.now().microsecondsSinceEpoch}_${_sequence++}',
      ),
    );
    await stagingDirectory.create(recursive: true);
    final destination = p.join(stagingDirectory.path, safeName);
    await source.copy(destination);
    return destination;
  }

  static Future<String> commitDownloadedFile(
    String temporaryPath,
    String fileName,
  ) async {
    final previous = _commitBarrier;
    final gate = Completer<void>();
    _commitBarrier = gate.future;
    await previous;
    try {
      return await _commitDownloadedFile(temporaryPath, fileName);
    } finally {
      gate.complete();
    }
  }

  static Future<String> _commitDownloadedFile(
    String temporaryPath,
    String fileName,
  ) async {
    final staged = File(temporaryPath);
    if (!await staged.exists()) {
      throw FileSystemException('Downloaded file is missing', temporaryPath);
    }
    final downloads = await downloadsDirectory();
    final safeName = sanitizeFileName(fileName);
    final target = await _createUniqueFile(downloads, safeName);
    try {
      final sink = target.openWrite(mode: FileMode.writeOnly);
      try {
        await sink.addStream(staged.openRead());
        await sink.flush();
      } finally {
        await sink.close();
      }
    } catch (_) {
      try {
        if (await target.exists()) {
          await target.delete();
        }
      } catch (error) {
        debugPrint(
          'Failed to remove incomplete download ${target.path}: $error',
        );
      }
      rethrow;
    }
    try {
      if (await staged.exists()) {
        await staged.delete();
      }
    } catch (error) {
      debugPrint('Failed to remove committed download staging: $error');
    }
    try {
      final parent = staged.parent;
      if (await parent.exists()) {
        await parent.delete(recursive: true);
      }
    } catch (error) {
      debugPrint('Failed to remove empty download staging directory: $error');
    }
    return target.path;
  }

  static String sanitizeFileName(String fileName) {
    var name = fileName.replaceAll('\\', '/').split('/').last.trim();
    name = name.replaceAll(RegExp(r'[\x00-\x1F]'), '_');
    return name.isEmpty || name == '.' || name == '..' ? 'download' : name;
  }

  static Future<File> _createUniqueFile(
    Directory directory,
    String fileName,
  ) async {
    final extension = p.extension(fileName);
    final stem = p.basenameWithoutExtension(fileName);
    for (var index = 0;; index++) {
      final candidate = File(
        p.join(
          directory.path,
          index == 0 ? fileName : '$stem ($index)$extension',
        ),
      );
      try {
        return await candidate.create(exclusive: true);
      } on FileSystemException {
        final type = await FileSystemEntity.type(
          candidate.path,
          followLinks: false,
        );
        if (type == FileSystemEntityType.notFound) {
          rethrow;
        }
      }
    }
  }

  static Future<void> deleteUploadStagingFile(String sourcePath) async {
    try {
      final support = await getApplicationSupportDirectory();
      final uploadRoot = p.normalize(
        p.join(support.path, 'RustDeskTransferStaging', 'uploads'),
      );
      final stagedPath = p.normalize(p.absolute(sourcePath));
      if (!p.isWithin(uploadRoot, stagedPath)) return;
      final staged = File(stagedPath);
      if (await staged.exists()) {
        await staged.delete();
      }
      final parent = staged.parent;
      if (p.isWithin(uploadRoot, parent.path) &&
          await parent.list(followLinks: false).isEmpty) {
        await parent.delete();
      }
    } catch (error) {
      debugPrint('Failed to remove upload staging $sourcePath: $error');
    }
  }
}

class IosFileBridge {
  const IosFileBridge(this.channel);

  final MethodChannel channel;

  Future<bool> exportToFiles(String path) async {
    return await channel.invokeMethod<bool>(
          'exportFileToFiles',
          {'path': path},
        ) ==
        true;
  }

  Future<bool> preview(String path) async {
    return await channel.invokeMethod<bool>(
          'previewFile',
          {'path': path},
        ) ==
        true;
  }

  Future<bool> share(String path, {Rect? anchor}) async {
    final arguments = <String, dynamic>{'path': path};
    if (anchor != null) {
      arguments['anchorX'] = anchor.left;
      arguments['anchorY'] = anchor.top;
      arguments['anchorWidth'] = anchor.width;
      arguments['anchorHeight'] = anchor.height;
    }
    return await channel.invokeMethod<bool>('shareFile', arguments) == true;
  }
}

String iosFilesBridgeErrorText(Object error, {required String action}) {
  if (error is PlatformException) {
    switch (error.code) {
      case 'unavailable':
        return '当前系统版本不支持$action';
      case 'busy':
        return '另一个系统面板正在使用中，请稍后重试';
      case 'file_missing':
        return '文件不存在，无法$action';
      case 'present_failed':
      case 'unavailable_presenter':
        return '$action失败：当前界面无法展示系统面板';
      case 'cancelled':
        return '$action已取消';
    }
  }
  return '$action失败';
}

String formatIosTransferBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatIosTransferSpeed(double bytesPerSecond) {
  final speed =
      bytesPerSecond.isFinite && bytesPerSecond > 0 ? bytesPerSecond : 0.0;
  if (speed < 1024) return '${speed.round()} B/s';
  if (speed < 1024 * 1024) {
    return '${(speed / 1024).toStringAsFixed(1)} KB/s';
  }
  return '${(speed / (1024 * 1024)).toStringAsFixed(1)} MB/s';
}

String? formatIosTransferEta(double? seconds) {
  if (seconds == null || !seconds.isFinite || seconds <= 0) {
    return null;
  }
  final total = seconds.ceil();
  if (total < 60) return '$total 秒';
  final minutes = total ~/ 60;
  final remainingSeconds = total % 60;
  if (minutes < 60) return '$minutes 分 $remainingSeconds 秒';
  final hours = minutes ~/ 60;
  return '$hours 小时 ${minutes % 60} 分';
}

class IosTransferQueueView extends StatelessWidget {
  const IosTransferQueueView({
    super.key,
    required this.queue,
    this.maxHeight = 220,
    this.onRetry,
    this.onSave,
    this.onPreview,
    this.onShare,
  });

  final IosTransferQueue queue;
  final double maxHeight;
  final Future<void> Function(IosTransferRecord record)? onRetry;
  final Future<void> Function(
    IosTransferRecord record,
    Rect? anchor,
  )? onSave;
  final Future<void> Function(
    IosTransferRecord record,
    Rect? anchor,
  )? onPreview;
  final Future<void> Function(
    IosTransferRecord record,
    Rect? anchor,
  )? onShare;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: queue,
      builder: (context, _) {
        final records = queue.records.reversed.toList(growable: false);
        if (records.isEmpty) return const SizedBox.shrink();
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: records
                  .map(
                    (record) => _IosTransferRow(
                      record: record,
                      queue: queue,
                      onRetry: onRetry,
                      onSave: onSave,
                      onPreview: onPreview,
                      onShare: onShare,
                    ),
                  )
                  .toList(growable: false),
            ),
          ),
        );
      },
    );
  }
}

class _IosTransferRow extends StatelessWidget {
  const _IosTransferRow({
    required this.record,
    required this.queue,
    this.onRetry,
    this.onSave,
    this.onPreview,
    this.onShare,
  });

  final IosTransferRecord record;
  final IosTransferQueue queue;
  final Future<void> Function(IosTransferRecord record)? onRetry;
  final Future<void> Function(
    IosTransferRecord record,
    Rect? anchor,
  )? onSave;
  final Future<void> Function(
    IosTransferRecord record,
    Rect? anchor,
  )? onPreview;
  final Future<void> Function(
    IosTransferRecord record,
    Rect? anchor,
  )? onShare;

  @override
  Widget build(BuildContext context) {
    final isUpload = record.direction == IosTransferDirection.upload;
    final color = switch (record.status) {
      IosTransferStatus.inProgress => Colors.blueAccent,
      IosTransferStatus.done => Colors.greenAccent,
      IosTransferStatus.cancelled => Colors.white54,
      IosTransferStatus.failed => Colors.redAccent,
    };
    final totalText = record.totalBytes > 0
        ? formatIosTransferBytes(record.totalBytes)
        : '未知';
    final eta = formatIosTransferEta(record.etaSeconds);
    final showCompletedActions = record.status == IosTransferStatus.done &&
        !isUpload &&
        record.readyPath != null;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: Color(0x14FFFFFF))),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isUpload ? Icons.upload_rounded : Icons.download_rounded,
                size: 17,
                color: color,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  record.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${isUpload ? '上传' : '下载'} · 批次 ${record.batchId}',
                style: const TextStyle(color: Colors.white54, fontSize: 10),
              ),
              if (record.status == IosTransferStatus.inProgress &&
                  !record.finalizing) ...[
                const SizedBox(width: 4),
                SizedBox(
                  width: 38,
                  child: TextButton(
                    onPressed: () => _cancel(context),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white70,
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(38, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('取消', style: TextStyle(fontSize: 11)),
                  ),
                ),
              ] else if (record.status == IosTransferStatus.failed &&
                  onRetry != null) ...[
                const SizedBox(width: 4),
                TextButton(
                  onPressed: () => _runAction(() => onRetry!(record), context),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.blueAccent,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(38, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text('重试', style: TextStyle(fontSize: 11)),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Tooltip(
            message: '${record.source}\n→ ${record.target}',
            child: Text(
              '${record.source}  →  ${record.target}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white38, fontSize: 10),
            ),
          ),
          const SizedBox(height: 5),
          if (record.status == IosTransferStatus.inProgress)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: LinearProgressIndicator(
                value: record.progress,
                minHeight: 2,
                backgroundColor: Colors.white12,
                color: color,
              ),
            ),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '${formatIosTransferBytes(record.transferredBytes)} / $totalText',
                style: const TextStyle(color: Colors.white70, fontSize: 11),
              ),
              if (record.status == IosTransferStatus.inProgress)
                Text(
                  formatIosTransferSpeed(record.speedBytesPerSecond),
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
              if (eta != null)
                Text(
                  '剩余 $eta',
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
              if (record.finalizing)
                const Text(
                  '正在保存到下载目录…',
                  style: TextStyle(color: Colors.blueAccent, fontSize: 11),
                ),
              if (record.status == IosTransferStatus.done)
                const Text(
                  '完成',
                  style: TextStyle(color: Colors.greenAccent, fontSize: 11),
                ),
              if (record.status == IosTransferStatus.cancelled)
                const Text(
                  '已取消',
                  style: TextStyle(color: Colors.white54, fontSize: 11),
                ),
              if (record.status == IosTransferStatus.failed)
                Text(
                  '失败${record.error == null ? '' : '：${record.error}'}',
                  style: const TextStyle(
                    color: Colors.redAccent,
                    fontSize: 11,
                  ),
                ),
            ],
          ),
          if (showCompletedActions)
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                spacing: 2,
                children: [
                  _CompletedAction(
                    label: '保存',
                    onTap: onSave == null
                        ? null
                        : (anchor) => onSave!(record, anchor),
                  ),
                  _CompletedAction(
                    label: '预览',
                    onTap: onPreview == null
                        ? null
                        : (anchor) => onPreview!(record, anchor),
                  ),
                  _CompletedAction(
                    label: '分享',
                    onTap: onShare == null
                        ? null
                        : (anchor) => onShare!(record, anchor),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _cancel(BuildContext context) async {
    try {
      await queue.cancelJobById(record.jobId);
    } catch (error) {
      debugPrint('Failed to cancel iOS transfer ${record.jobId}: $error');
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text('取消任务失败：$error')),
        );
      }
    }
  }

  Future<void> _runAction(
    Future<void> Function() action,
    BuildContext context,
  ) async {
    try {
      await action();
    } catch (error) {
      debugPrint('iOS transfer action failed: $error');
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text('操作失败：$error')),
        );
      }
    }
  }
}

class _CompletedAction extends StatelessWidget {
  const _CompletedAction({required this.label, required this.onTap});

  final String label;
  final Future<void> Function(Rect? anchor)? onTap;

  @override
  Widget build(BuildContext context) {
    return Builder(
      builder: (buttonContext) => TextButton(
        onPressed:
            onTap == null ? null : () => onTap!(_anchorRect(buttonContext)),
        style: TextButton.styleFrom(
          foregroundColor: Colors.blueAccent,
          padding: const EdgeInsets.symmetric(horizontal: 7),
          minimumSize: const Size(0, 30),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: Text(
          label,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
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
