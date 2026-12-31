import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/file_model.dart';
import '../../models/ios_download_jobs.dart';

enum IosTransferDirection { upload, download }

enum IosTransferStatus { inProgress, done, cancelled, failed }

class IosFileIdentity {
  const IosFileIdentity({
    required this.device,
    required this.inode,
    required this.size,
    required this.mtimeSec,
    required this.mtimeNsec,
  });

  final int device;
  final int inode;
  final int size;
  final int mtimeSec;
  final int mtimeNsec;

  bool matches(IosFileIdentity other) =>
      device == other.device &&
      inode == other.inode &&
      size == other.size &&
      mtimeSec == other.mtimeSec &&
      mtimeNsec == other.mtimeNsec;

  Map<String, Object> toMap() => {
        'dev': device,
        'ino': inode,
        'size': size,
        'mtimeSec': mtimeSec,
        'mtimeNsec': mtimeNsec,
      };

  @override
  bool operator ==(Object other) => other is IosFileIdentity && matches(other);

  @override
  int get hashCode => Object.hash(device, inode, size, mtimeSec, mtimeNsec);

  static IosFileIdentity? tryParse(Object? value) {
    if (value is! Map) return null;
    final device = value['dev'];
    final inode = value['ino'];
    final size = value['size'];
    final mtimeSec = value['mtimeSec'] ?? value['mtime_sec'];
    final mtimeNsec = value['mtimeNsec'] ?? value['mtime_nsec'];
    if (device is! num ||
        inode is! num ||
        size is! num ||
        mtimeSec is! num ||
        mtimeNsec is! num) {
      return null;
    }
    return IosFileIdentity(
      device: device.toInt(),
      inode: inode.toInt(),
      size: size.toInt(),
      mtimeSec: mtimeSec.toInt(),
      mtimeNsec: mtimeNsec.toInt(),
    );
  }
}

class IosPublishedFile {
  const IosPublishedFile({
    required this.path,
    required this.identity,
  });

  final String path;
  final IosFileIdentity? identity;
}

enum IosManagedFileOperationKind { publish, delete, preview, share, export }

class IosFileOperationLease {
  IosFileOperationLease._(this._registry, this._token);

  final IosManagedFileOperations _registry;
  final int _token;
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    _registry._release(_token);
  }
}

class _IosManagedFileOperation {
  const _IosManagedFileOperation({
    required this.token,
    required this.path,
    required this.kind,
  });

  final int token;
  final String path;
  final IosManagedFileOperationKind kind;
}

class IosManagedFileOperations extends ChangeNotifier {
  static final IosManagedFileOperations shared = IosManagedFileOperations();

  final Map<int, _IosManagedFileOperation> _active = {};
  int _nextToken = 1;

  IosFileOperationLease? beginFileOperation(
    String path,
    IosManagedFileOperationKind kind,
  ) {
    switch (kind) {
      case IosManagedFileOperationKind.publish:
        if (_active.values.any(
          (operation) => _operationBlocksPublish(operation, path),
        )) {
          return null;
        }
      case IosManagedFileOperationKind.delete:
        if (_active.values.any(
          (operation) => _operationBlocksDelete(operation, path),
        )) {
          return null;
        }
      case IosManagedFileOperationKind.preview ||
            IosManagedFileOperationKind.share ||
            IosManagedFileOperationKind.export:
        if (_active.values.any(
          (operation) =>
              operation.kind == IosManagedFileOperationKind.delete &&
                  _sameFileSystemPath(operation.path, path) ||
              operation.kind == IosManagedFileOperationKind.publish &&
                  _publishCovers(operation.path, path),
        )) {
          return null;
        }
    }
    return _add(path, kind);
  }

  IosFileOperationLease? beginDelete(String path) {
    if (_active.values.any(
      (operation) => _operationBlocksDelete(operation, path),
    )) {
      return null;
    }
    return _add(path, IosManagedFileOperationKind.delete);
  }

  IosFileOperationLease? beginPublish(String desiredPath) {
    if (_active.values.any(
      (operation) => _operationBlocksPublish(operation, desiredPath),
    )) {
      return null;
    }
    return _add(desiredPath, IosManagedFileOperationKind.publish);
  }

  bool isPublishing(String path) {
    return _active.values.any(
      (operation) =>
          operation.kind == IosManagedFileOperationKind.publish &&
          _publishCovers(operation.path, path),
    );
  }

  IosFileOperationLease _add(
    String path,
    IosManagedFileOperationKind kind,
  ) {
    final token = _nextToken++;
    _active[token] = _IosManagedFileOperation(
      token: token,
      path: p.normalize(path),
      kind: kind,
    );
    notifyListeners();
    return IosFileOperationLease._(this, token);
  }

  void _release(int token) {
    if (_active.remove(token) != null) {
      notifyListeners();
    }
  }

  bool _operationBlocksDelete(
    _IosManagedFileOperation operation,
    String path,
  ) {
    if (operation.kind == IosManagedFileOperationKind.publish) {
      return _publishCovers(operation.path, path);
    }
    return _sameFileSystemPath(operation.path, path);
  }

  bool _operationBlocksPublish(
    _IosManagedFileOperation operation,
    String path,
  ) {
    if (_sameFileSystemPath(operation.path, path)) return true;
    return _publishCovers(operation.path, path) ||
        _publishCovers(path, operation.path);
  }

  bool _publishCovers(String desiredPath, String candidatePath) {
    if (_sameFileSystemPath(desiredPath, candidatePath)) return true;
    final normalizedDesired = p.normalize(desiredPath);
    final normalizedCandidate = p.normalize(candidatePath);
    if (!_sameFileSystemPath(
      p.dirname(normalizedDesired),
      p.dirname(normalizedCandidate),
    )) {
      return false;
    }
    final desiredName = p.basename(normalizedDesired);
    final extension = p.extension(desiredName);
    final stem = p.basenameWithoutExtension(desiredName);
    final candidateName = p.basename(normalizedCandidate);
    final prefix = '$stem (';
    final suffix = ')$extension';
    if (candidateName.length < prefix.length + suffix.length ||
        !candidateName.startsWith(prefix) ||
        !candidateName.endsWith(suffix)) {
      return false;
    }
    final number = candidateName.substring(
      prefix.length,
      candidateName.length - suffix.length,
    );
    return RegExp(r'^\d+$').hasMatch(number);
  }

  bool _sameFileSystemPath(String left, String right) {
    final normalizedLeft = p.normalize(left).toLowerCase();
    final normalizedRight = p.normalize(right).toLowerCase();
    return normalizedLeft == normalizedRight;
  }

  @visibleForTesting
  void resetForTesting() {
    _active.clear();
    _nextToken = 1;
    notifyListeners();
  }
}

enum IosManagedFileChangeKind { deleted, missing }

class IosManagedFileChange {
  const IosManagedFileChange({
    required this.path,
    required this.kind,
    this.identity,
  });

  final String path;
  final IosManagedFileChangeKind kind;
  final IosFileIdentity? identity;
}

class IosManagedFileCoordinator {
  static final IosManagedFileCoordinator shared = IosManagedFileCoordinator._();

  IosManagedFileCoordinator._();

  final StreamController<IosManagedFileChange> _changes =
      StreamController<IosManagedFileChange>.broadcast(sync: true);
  int enumerationGeneration = 0;

  Stream<IosManagedFileChange> get changes => _changes.stream;

  void reportRemoved(
    String path, {
    required IosManagedFileChangeKind kind,
    IosFileIdentity? identity,
  }) {
    enumerationGeneration++;
    _changes.add(
      IosManagedFileChange(
        path: path,
        kind: kind,
        identity: identity,
      ),
    );
  }

  @visibleForTesting
  void resetForTesting() {
    enumerationGeneration = 0;
  }
}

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
    this.fileIdentity,
    this.error,
    this.finalizing = false,
    this.publishCompleted = false,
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
  final IosFileIdentity? fileIdentity;
  final String? error;
  final bool finalizing;
  final bool publishCompleted;

  bool get downloadRemoved =>
      direction == IosTransferDirection.download &&
      status == IosTransferStatus.done &&
      publishCompleted &&
      readyPath == null;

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
    IosFileIdentity? fileIdentity,
    String? target,
    String? error,
    bool? finalizing,
    bool? publishCompleted,
    bool clearError = false,
    bool clearReadyPath = false,
    bool clearFileIdentity = false,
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
      readyPath: clearReadyPath ? null : (readyPath ?? this.readyPath),
      fileIdentity:
          clearFileIdentity ? null : (fileIdentity ?? this.fileIdentity),
      error: clearError ? null : (error ?? this.error),
      finalizing: finalizing ?? this.finalizing,
      publishCompleted: publishCompleted ?? this.publishCompleted,
    );
  }
}

typedef IosDownloadCommit = Future<String> Function(
  String temporaryPath,
  String fileName,
);

typedef IosDownloadPublish = Future<IosPublishedFile> Function(
  String temporaryPath,
  String fileName,
  int expectedBytes,
);

/// Session-scoped transfer metadata. Job progress still lives in [JobController];
/// this queue adds the paths and lifecycle guarantees needed by the iOS UI.
class IosTransferQueue extends ChangeNotifier {
  IosTransferQueue({
    JobController? jobController,
    Future<void> Function(int jobId)? cancelJob,
    IosDownloadCommit? commitDownload,
    IosDownloadPublish? publishDownload,
  })  : _jobController = jobController,
        _publishDownload = publishDownload ??
            (commitDownload != null
                ? ((temporaryPath, fileName, expectedBytes) async {
                    return IosPublishedFile(
                      path: await commitDownload(temporaryPath, fileName),
                      identity: null,
                    );
                  })
                : IosTransferStorage.publishDownloadedFile) {
    _cancelJob = cancelJob ??
        (jobController == null ? (_) async {} : jobController.cancelJobById);
    _managedChanges =
        IosManagedFileCoordinator.shared.changes.listen(_onManagedFileChange);
    if (jobController != null) {
      _jobSubscription = jobController.jobTable.listen(_applyJobs);
      syncFromJobController();
    }
  }

  final JobController? _jobController;
  final IosDownloadPublish _publishDownload;
  late final Future<void> Function(int jobId) _cancelJob;
  StreamSubscription<List<JobProgress>>? _jobSubscription;
  late final StreamSubscription<IosManagedFileChange> _managedChanges;
  final Map<int, IosTransferRecord> _records = {};
  final Set<int> _queuedDownloadCommits = {};
  final Map<int, Future<void>> _jobBoundaries = {};
  final Completer<void> _disposeSignal = Completer<void>();
  int _nextBatchId = 1;
  bool _disposed = false;

  List<IosTransferRecord> get records =>
      List<IosTransferRecord>.unmodifiable(_records.values);

  bool get isEmpty => _records.isEmpty;

  int allocateBatchId() => _nextBatchId++;

  IosTransferRecord? recordFor(int jobId) => _records[jobId];

  bool get isDisposed => _disposed;

  bool canDispatch(int jobId) =>
      !_disposed && _records[jobId]?.status == IosTransferStatus.inProgress;

  bool registerJob({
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
    if (_disposed) return false;
    final current = _records[jobId];
    if (current?.status == IosTransferStatus.cancelled) return false;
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
    final controller = _jobController;
    final sessionId = controller?.sessionId;
    if (direction == IosTransferDirection.download &&
        temporaryPath != null &&
        controller != null &&
        sessionId != null) {
      IosDownloadJobRegistry.register(
        IosDownloadJobRegistration(
          jobId: jobId,
          fileName: fileName,
          temporaryPath: temporaryPath,
          targetPath: target,
          isDirectory: isDirectory,
          ownerToken: this,
          sessionId: sessionId,
          sessionToken: controller,
        ),
      );
    }
    _notify();
    syncFromJobController();
    return true;
  }

  void replaceFailedWithRetry(int failedJobId, IosTransferRecord retry) {
    final failed = _records[failedJobId];
    if (failed == null || failed.status != IosTransferStatus.failed) return;
    _records.remove(failedJobId);
    IosDownloadJobRegistry.unregister(failedJobId, ownerToken: this);
    _records[retry.jobId] = retry;
    _notify();
    syncFromJobController();
  }

  void removeRecord(int jobId) {
    if (_records.remove(jobId) != null) {
      IosDownloadJobRegistry.unregister(jobId, ownerToken: this);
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
        current.status == IosTransferStatus.failed ||
        _queuedDownloadCommits.contains(job.id) ||
        current.direction == IosTransferDirection.download &&
            (current.publishCompleted || current.readyPath != null)) {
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
            !current.publishCompleted &&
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
    if (needsDownloadCommit && !_queuedDownloadCommits.contains(job.id)) {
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
        a.fileIdentity == b.fileIdentity &&
        a.target == b.target &&
        a.publishCompleted == b.publishCompleted;
  }

  Future<void> _finishDownload(int jobId) async {
    if (!_queuedDownloadCommits.add(jobId)) return;
    try {
      await _runInJobBoundary(jobId, () async {
        final current = _records[jobId];
        final temporaryPath = current?.temporaryPath;
        if (_disposed ||
            current == null ||
            temporaryPath == null ||
            current.status != IosTransferStatus.inProgress ||
            !current.finalizing ||
            current.publishCompleted) {
          return;
        }
        final publishLease = await _acquirePublishLease(current.target);
        if (publishLease == null) {
          return;
        }
        final latestBeforePublish = _records[jobId];
        if (_disposed ||
            latestBeforePublish == null ||
            latestBeforePublish.status != IosTransferStatus.inProgress ||
            !latestBeforePublish.finalizing) {
          publishLease.release();
          return;
        }
        IosPublishedFile? published;
        var preserveStaging = false;
        try {
          published = await _publishDownload(
            temporaryPath,
            latestBeforePublish.fileName,
            latestBeforePublish.totalBytes,
          );
        } catch (error, stack) {
          debugPrint('Failed to publish iOS download $jobId: $error\n$stack');
          preserveStaging =
              error is IosExclusivePublishException &&
              error.isRecoverableConflict;
          if (!_disposed) {
            final latest = _records[jobId];
            if (latest != null &&
                latest.status == IosTransferStatus.inProgress &&
                latest.finalizing) {
              _records[jobId] = latest.copyWith(
                status: IosTransferStatus.failed,
                error: '保存下载文件失败：$error',
                finalizing: false,
              );
              _notify();
            }
          }
          IosDownloadJobRegistry.unregister(jobId, ownerToken: this);
          if (!preserveStaging) {
            await _deleteDownloadStaging(temporaryPath);
          }
          return;
        } finally {
          publishLease.release();
        }

        if (_disposed) return;
        final latest = _records[jobId];
        if (latest == null ||
            latest.status != IosTransferStatus.inProgress ||
            !latest.finalizing) {
          return;
        }
        _records[jobId] = latest.copyWith(
          status: IosTransferStatus.done,
          target: published.path,
          readyPath: published.path,
          fileIdentity: published.identity,
          finalizing: false,
          publishCompleted: true,
        );
        IosDownloadJobRegistry.unregister(jobId, ownerToken: this);
        _notify();
        await _deleteDownloadStaging(temporaryPath);
      });
    } finally {
      _queuedDownloadCommits.remove(jobId);
    }
  }

  Future<void> cancelJobById(int jobId) async {
    await _runInJobBoundary(jobId, () async {
      final current = _records[jobId];
      if (current == null || current.status != IosTransferStatus.inProgress) {
        return;
      }
      _records[jobId] = current.copyWith(
        status: IosTransferStatus.cancelled,
        finalizing: false,
      );
      IosDownloadJobRegistry.unregister(jobId, ownerToken: this);
      _notify();
      final temporaryPath = current.temporaryPath;
      if (temporaryPath != null) {
        await _deleteDownloadStaging(temporaryPath);
      }
      if (current.direction == IosTransferDirection.upload) {
        await IosTransferStorage.deleteUploadStagingFile(current.source);
      }
      await _cancelJob(jobId);
    });
  }

  Future<void> _runInJobBoundary(
    int jobId,
    Future<void> Function() action,
  ) async {
    final previous = _jobBoundaries[jobId] ?? Future<void>.value();
    final gate = Completer<void>();
    final gateFuture = gate.future;
    _jobBoundaries[jobId] = gateFuture;
    await previous;
    try {
      await action();
    } finally {
      gate.complete();
      if (identical(_jobBoundaries[jobId], gateFuture)) {
        _jobBoundaries.remove(jobId);
      }
    }
  }

  Future<IosFileOperationLease?> _acquirePublishLease(
    String desiredPath,
  ) async {
    final operations = IosManagedFileOperations.shared;
    while (!_disposed) {
      final lease = operations.beginPublish(desiredPath);
      if (lease != null) return lease;
      final retry = Completer<void>();
      void onChanged() {
        if (!retry.isCompleted) retry.complete();
      }

      operations.addListener(onChanged);
      try {
        final second = operations.beginPublish(desiredPath);
        if (second != null) return second;
        await Future.any<void>([
          retry.future,
          _disposeSignal.future,
        ]);
      } finally {
        operations.removeListener(onChanged);
      }
    }
    return null;
  }

  Future<void> _deleteDownloadStaging(String temporaryPath) async {
    await IosTransferStorage.discardDownloadStaging(temporaryPath);
  }

  /// Clears the published state of a completed download after the native
  /// bridge rejected it during the atomic open verification.
  void discardStaleReadyPath(String path, {IosFileIdentity? identity}) {
    final normalized = p.normalize(path);
    var changed = false;
    for (final record in _records.values.toList(growable: false)) {
      if (record.direction != IosTransferDirection.download ||
          record.status != IosTransferStatus.done ||
          record.readyPath == null ||
          !p.equals(p.normalize(record.readyPath!), normalized)) {
        continue;
      }
      if (record.fileIdentity != null &&
          identity != null &&
          !record.fileIdentity!.matches(identity)) {
        continue;
      }
      _records[record.jobId] = record.copyWith(
        clearReadyPath: true,
        clearFileIdentity: true,
        publishCompleted: true,
      );
      changed = true;
    }
    if (changed) _notify();
    IosManagedFileCoordinator.shared.reportRemoved(
      normalized,
      kind: IosManagedFileChangeKind.missing,
      identity: identity,
    );
  }

  /// Reconciles completed downloads one record at a time against the native
  /// file identity lookup. Directory listings are not authoritative because
  /// they may hide dot files or skip stat failures.
  Future<bool> reconcileCompletedDownloads({
    Future<IosFileIdentity?> Function(String name)? statFile,
  }) async {
    final lookup = statFile ?? IosTransferStorage.statDownloadedFile;
    final candidates = _records.values
        .where(
          (record) =>
              record.direction == IosTransferDirection.download &&
              record.status == IosTransferStatus.done &&
              record.readyPath != null,
        )
        .toList(growable: false);
    var changed = false;
    final removed = <({String path, IosFileIdentity? identity})>[];
    for (final record in candidates) {
      final readyPath = record.readyPath!;
      final name = p.basename(readyPath);
      if (!IosTransferStorage.isValidDownloadBaseName(name)) continue;
      IosFileIdentity? current;
      var invalidRoot = false;
      try {
        current = await lookup(name);
      } on IosFileDeleteException catch (error) {
        if (error.code == 'invalid_root') {
          invalidRoot = true;
        } else if (error.code != 'non_regular') {
          debugPrint(
            'Failed to reconcile managed download ${record.fileName}: $error',
          );
          continue;
        } else {
          current = null;
        }
      } catch (error) {
        debugPrint(
          'Failed to reconcile managed download ${record.fileName}: $error',
        );
        continue;
      }
      final latest = _records[record.jobId];
      if (latest == null ||
          latest.status != IosTransferStatus.done ||
          latest.readyPath != readyPath ||
          latest.fileIdentity != record.fileIdentity) {
        continue;
      }
      final matches = !invalidRoot &&
          (record.fileIdentity == null
              ? current != null
              : current != null && record.fileIdentity!.matches(current));
      if (matches) continue;
      removed.add(
        (path: readyPath, identity: record.fileIdentity),
      );
      _records[record.jobId] = latest.copyWith(
        clearReadyPath: true,
        clearFileIdentity: true,
        publishCompleted: true,
      );
      changed = true;
    }
    if (changed) _notify();
    for (final entry in removed) {
      IosManagedFileCoordinator.shared.reportRemoved(
        entry.path,
        kind: IosManagedFileChangeKind.missing,
        identity: entry.identity,
      );
    }
    return changed;
  }

  void _onManagedFileChange(IosManagedFileChange change) {
    var changed = false;
    for (final record in _records.values.toList(growable: false)) {
      if (record.direction != IosTransferDirection.download ||
          record.status != IosTransferStatus.done ||
          record.readyPath == null ||
          !p.equals(p.normalize(record.readyPath!), p.normalize(change.path))) {
        continue;
      }
      final identity = change.identity;
      if (record.fileIdentity != null && identity != null) {
        if (!record.fileIdentity!.matches(identity)) continue;
      } else if (record.fileIdentity != null &&
          IosManagedFileOperations.shared.isPublishing(record.readyPath!)) {
        continue;
      }
      _records[record.jobId] = record.copyWith(
        clearReadyPath: true,
        clearFileIdentity: true,
        publishCompleted: true,
      );
      changed = true;
    }
    if (changed) {
      _notify();
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    IosDownloadJobRegistry.unregisterOwnedBy(this);
    if (!_disposeSignal.isCompleted) {
      _disposeSignal.complete();
    }
    unawaited(_jobSubscription?.cancel());
    unawaited(_managedChanges.cancel());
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

class IosExclusivePublishException implements Exception {
  const IosExclusivePublishException(
    this.code,
    this.message, {
    this.details,
  });

  final String code;
  final String message;
  final Object? details;

  bool get isRecoverableConflict {
    if (code == 'post_publish_identity_mismatch' ||
        code == 'published_identity_changed' ||
        code == 'post_restore_identity_mismatch' ||
        code == 'download_root_changed' ||
        code == 'too_many_conflicts' ||
        code == 'eexist' ||
        code == 'identity_changed' ||
        code == 'restore_conflict' ||
        code == 'recoverable_quarantine' ||
        code.contains('conflict') ||
        code.contains('mismatch')) {
      return true;
    }
    final details = this.details;
    if (details is Map) {
      if (details['recoverable'] == true) return true;
      if (details['rollbackAttempted'] == false) return true;
    }
    return false;
  }

  @override
  String toString() => '$code: $message';
}

class IosFileDeleteOutcome {
  const IosFileDeleteOutcome({required this.deleted, required this.missing});

  final bool deleted;
  final bool missing;
}

class IosManagedDirectoryIdentity {
  const IosManagedDirectoryIdentity({
    required this.device,
    required this.inode,
  });

  final int device;
  final int inode;

  bool matches(IosManagedDirectoryIdentity other) =>
      device == other.device && inode == other.inode;

  static IosManagedDirectoryIdentity? tryParse(Object? value) {
    if (value is! Map) return null;
    final device = value['dev'];
    final inode = value['ino'];
    if (device is! num || inode is! num) return null;
    return IosManagedDirectoryIdentity(
      device: device.toInt(),
      inode: inode.toInt(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is IosManagedDirectoryIdentity && matches(other);

  @override
  int get hashCode => Object.hash(device, inode);
}

class IosQuarantinedDownload {
  const IosQuarantinedDownload({
    required this.quarantineName,
    required this.originalName,
    required this.identity,
    required this.timestamp,
    required this.originalExists,
  });

  final String quarantineName;
  final String originalName;
  final IosFileIdentity? identity;
  final double timestamp;
  final bool originalExists;

  static IosQuarantinedDownload? tryParse(Object? value) {
    if (value is! Map) return null;
    final quarantineName = value['quarantineName'];
    final originalName = value['originalName'];
    if (quarantineName is! String ||
        quarantineName.isEmpty ||
        originalName is! String ||
        originalName.isEmpty) {
      return null;
    }
    final timestamp = value['timestamp'];
    return IosQuarantinedDownload(
      quarantineName: quarantineName,
      originalName: originalName,
      identity: IosFileIdentity.tryParse(value),
      timestamp: timestamp is num ? timestamp.toDouble() : 0,
      originalExists: value['originalExists'] == true,
    );
  }
}

class IosFileDeleteException implements Exception {
  const IosFileDeleteException(
    this.code,
    this.message, {
    this.details,
  });

  final String code;
  final String message;
  final Object? details;

  @override
  String toString() => '$code: $message';
}

typedef IosExclusivePublisher = Future<IosPublishedFile> Function(
  String temporaryPath,
  String candidateName,
  int expectedBytes,
);

class IosTransferStorage {
  static int _sequence = 0;
  static Future<void> _commitBarrier = Future<void>.value();
  static const MethodChannel _filesChannel =
      MethodChannel('rustdesk/ios_files');
  static const int _maxPublishAttempts = 1000;
  static IosExclusivePublisher? _debugExclusivePublisher;
  static Future<IosFileIdentity?> Function(String name)?
      _debugStatDownloadedFile;
  static Future<IosFileDeleteOutcome> Function(
    String name,
    IosFileIdentity identity,
  )? _debugDeleteDownloadedFile;
  @visibleForTesting
  static bool debugForceIosStoragePlatform = false;

  @visibleForTesting
  static void setExclusivePublisherForTesting(
    IosExclusivePublisher? publisher,
  ) {
    _debugExclusivePublisher = publisher;
  }

  @visibleForTesting
  static void setDownloadedFileOperationsForTesting({
    Future<IosFileIdentity?> Function(String name)? stat,
    Future<IosFileDeleteOutcome> Function(
      String name,
      IosFileIdentity identity,
    )? delete,
  }) {
    _debugStatDownloadedFile = stat;
    _debugDeleteDownloadedFile = delete;
  }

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

  static Future<void> discardDownloadStaging(String temporaryPath) async {
    try {
      final normalized = p.normalize(p.absolute(temporaryPath));
      final segments = p.split(normalized);
      final hasStagingMarker = [
        for (var index = 1; index < segments.length - 1; index++)
          segments[index - 1] == 'RustDeskTransferStaging' &&
              segments[index] == 'downloads',
      ].any((value) => value);
      if (!hasStagingMarker) return;
      final support = await getApplicationSupportDirectory();
      final stagingRoot = p.normalize(
        p.join(
          support.path,
          'RustDeskTransferStaging',
          'downloads',
        ),
      );
      if (!p.isWithin(stagingRoot, normalized)) return;
      final file = File(normalized);
      if (await file.exists()) {
        await file.delete();
      }
      final parent = file.parent;
      if (p.isWithin(stagingRoot, parent.path) &&
          await parent.exists() &&
          await parent.list(followLinks: false).isEmpty) {
        await parent.delete();
      }
    } catch (error) {
      debugPrint(
        'Failed to remove private download staging $temporaryPath: $error',
      );
    }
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
    final expectedBytes = await File(temporaryPath).length();
    return (await publishDownloadedFile(
      temporaryPath,
      fileName,
      expectedBytes,
    ))
        .path;
  }

  static Future<IosPublishedFile> publishDownloadedFile(
    String temporaryPath,
    String fileName,
    int expectedBytes,
  ) async {
    final previous = _commitBarrier;
    final gate = Completer<void>();
    _commitBarrier = gate.future;
    await previous;
    try {
      await _validateDownloadStaging(temporaryPath, expectedBytes);
      final baseName = sanitizeFileName(fileName);
      for (var index = 0; index < _maxPublishAttempts; index++) {
        final candidate =
            index == 0 ? baseName : _numberedCandidateName(baseName, index);
        try {
          return await _publishExclusive(
            temporaryPath,
            candidate,
            expectedBytes,
          );
        } on IosExclusivePublishException catch (error) {
          if (error.code != 'eexist') rethrow;
        }
      }
      throw const IosExclusivePublishException(
        'too_many_conflicts',
        'Too many files with the same name in RustDeskDownloads',
      );
    } finally {
      gate.complete();
    }
  }

  static Future<void> _validateDownloadStaging(
    String temporaryPath,
    int expectedBytes,
  ) async {
    final type = await FileSystemEntity.type(
      temporaryPath,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Downloaded staging entry is missing or not a regular file',
        temporaryPath,
      );
    }
    final stat = await File(temporaryPath).stat();
    if (stat.size != expectedBytes) {
      throw FileSystemException(
        'Downloaded staging size does not match completed transfer '
        '(${stat.size} != $expectedBytes)',
        temporaryPath,
      );
    }
    if (_debugExclusivePublisher != null) return;
    if (!Platform.isIOS) {
      throw UnsupportedError(
        'Atomic download publication requires the iOS native handler',
      );
    }
    final support = await getApplicationSupportDirectory();
    final stagingRoot = p.normalize(
      p.join(
        support.path,
        'RustDeskTransferStaging',
        'downloads',
      ),
    );
    final normalized = p.normalize(p.absolute(temporaryPath));
    if (!p.isWithin(stagingRoot, normalized)) {
      throw FileSystemException(
        'Downloaded staging path is outside the private staging directory',
        temporaryPath,
      );
    }
  }

  static Future<IosPublishedFile> _publishExclusive(
    String temporaryPath,
    String candidateName,
    int expectedBytes,
  ) async {
    final debugPublisher = _debugExclusivePublisher;
    if (debugPublisher != null) {
      return debugPublisher(temporaryPath, candidateName, expectedBytes);
    }
    if (!Platform.isIOS) {
      throw UnsupportedError(
        'Atomic download publication requires the iOS native handler',
      );
    }
    try {
      final result = await _filesChannel.invokeMapMethod<String, dynamic>(
        'publishDownloadedFile',
        {
          'path': temporaryPath,
          'name': candidateName,
          'expectedSize': expectedBytes,
        },
      );
      final readyPath = result?['path'];
      if (readyPath is! String || readyPath.isEmpty) {
        throw const IosExclusivePublishException(
          'publish_failed',
          'The iOS native publisher returned no destination path',
        );
      }
      return IosPublishedFile(
        path: readyPath,
        identity: IosFileIdentity.tryParse(result),
      );
    } on PlatformException catch (error) {
      throw IosExclusivePublishException(
        error.code,
        error.message ?? 'Atomic download publication failed',
        details: error.details,
      );
    } on MissingPluginException {
      throw const IosExclusivePublishException(
        'unavailable',
        'The iOS native publisher is unavailable',
      );
    }
  }

  static String _numberedCandidateName(String fileName, int index) {
    final extension = p.extension(fileName);
    final stem = p.basenameWithoutExtension(fileName);
    return '$stem ($index)$extension';
  }

  static Future<IosFileIdentity?> statDownloadedFile(String name) async {
    final debugStat = _debugStatDownloadedFile;
    if (debugStat != null) return debugStat(name);
    if (!Platform.isIOS) return null;
    try {
      final result = await _filesChannel.invokeMapMethod<String, dynamic>(
        'statDownloadedFile',
        {'name': name},
      );
      if (result?['status'] == 'missing') return null;
      if (result?['status'] == 'non_regular') {
        throw const IosFileDeleteException(
          'non_regular',
          'Only regular files can be deleted',
        );
      }
      return IosFileIdentity.tryParse(result);
    } on PlatformException catch (error) {
      throw IosFileDeleteException(
        error.code,
        error.message ?? 'Unable to inspect downloaded file',
        details: error.details,
      );
    } on MissingPluginException {
      throw const IosFileDeleteException(
        'unavailable',
        'The iOS managed download service is unavailable',
      );
    }
  }

  static Future<IosFileDeleteOutcome> deleteDownloadedFile({
    required String name,
    required IosFileIdentity identity,
  }) async {
    if (!isValidDownloadBaseName(name)) {
      throw const IosFileDeleteException(
        'invalid_name',
        'Only a single downloaded file name is allowed',
      );
    }
    final debugDelete = _debugDeleteDownloadedFile;
    if (debugDelete != null) return debugDelete(name, identity);
    if (!Platform.isIOS) {
      throw const IosFileDeleteException(
        'unavailable',
        'The iOS managed download service is unavailable',
      );
    }
    try {
      final result = await _filesChannel.invokeMapMethod<String, dynamic>(
        'deleteDownloadedFile',
        {
          'name': name,
          ...identity.toMap(),
        },
      );
      final status = result?['status'];
      if (status == 'deleted') {
        return const IosFileDeleteOutcome(deleted: true, missing: false);
      }
      if (status == 'missing') {
        return const IosFileDeleteOutcome(deleted: false, missing: true);
      }
      throw IosFileDeleteException(
        'delete_failed',
        'The iOS native service returned an unknown delete status',
      );
    } on PlatformException catch (error) {
      throw IosFileDeleteException(
        error.code,
        error.message ?? 'Unable to delete downloaded file',
        details: error.details,
      );
    } on MissingPluginException {
      throw const IosFileDeleteException(
        'unavailable',
        'The iOS managed download service is unavailable',
      );
    }
  }

  static Future<IosManagedDirectoryIdentity?> statManagedDownloadsRoot() async {
    if (!Platform.isIOS && !debugForceIosStoragePlatform) return null;
    try {
      final result = await _filesChannel.invokeMapMethod<String, dynamic>(
        'statManagedDownloadsRoot',
        const <String, dynamic>{},
      );
      if (result?['status'] != 'ok') return null;
      return IosManagedDirectoryIdentity.tryParse(result);
    } on PlatformException catch (error) {
      throw IosFileDeleteException(
        error.code,
        error.message ?? 'Unable to inspect the managed downloads directory',
        details: error.details,
      );
    } on MissingPluginException {
      throw const IosFileDeleteException(
        'unavailable',
        'The iOS managed download service is unavailable',
      );
    }
  }

  static Future<List<IosQuarantinedDownload>> listQuarantinedDownloads() async {
    if (!Platform.isIOS && !debugForceIosStoragePlatform) return const [];
    try {
      final result = await _filesChannel.invokeListMethod<dynamic>(
        'listQuarantinedDownloads',
        const <String, dynamic>{},
      );
      if (result == null) return const [];
      return [
        for (final item in result)
          if (IosQuarantinedDownload.tryParse(item) case final parsed?) parsed,
      ];
    } on PlatformException catch (error) {
      debugPrint('Failed to list quarantined downloads: $error');
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  static Future<String> restoreQuarantinedDownload(
      String quarantineName) async {
    if (!isValidDownloadBaseName(quarantineName)) {
      throw const IosFileDeleteException(
        'invalid_name',
        'A single quarantined file name is required',
      );
    }
    if (!Platform.isIOS) {
      throw const IosFileDeleteException(
        'unavailable',
        'The iOS managed download service is unavailable',
      );
    }
    try {
      final result = await _filesChannel.invokeMapMethod<String, dynamic>(
        'restoreQuarantinedDownload',
        {'quarantineName': quarantineName},
      );
      final path = result?['path'];
      if (path is! String || path.isEmpty) {
        throw const IosFileDeleteException(
          'restore_failed',
          'The iOS native service returned no restored path',
        );
      }
      return path;
    } on PlatformException catch (error) {
      throw IosFileDeleteException(
        error.code,
        error.message ?? 'Unable to restore the quarantined file',
        details: error.details,
      );
    } on MissingPluginException {
      throw const IosFileDeleteException(
        'unavailable',
        'The iOS managed download service is unavailable',
      );
    }
  }

  static String sanitizeFileName(String fileName) {
    var name = fileName.replaceAll('\\', '/').split('/').last.trim();
    name = name.replaceAll(RegExp(r'[\x00-\x1F]'), '_');
    return name.isEmpty || name == '.' || name == '..' ? 'download' : name;
  }

  static bool isValidDownloadBaseName(String name) =>
      name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains('\x00');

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

class IosFileOperationBusyException implements Exception {
  const IosFileOperationBusyException(this.message);

  final String message;

  @override
  String toString() => message;
}

class IosManagedFileDeleteService {
  static Future<IosFileDeleteOutcome> delete({
    required String name,
    required IosFileIdentity identity,
  }) async {
    if (!IosTransferStorage.isValidDownloadBaseName(name)) {
      throw const IosFileDeleteException(
        'invalid_name',
        'Only a single downloaded file name is allowed',
      );
    }
    final downloads = await IosTransferStorage.downloadsDirectory();
    final path = p.join(downloads.path, name);
    final lease = IosManagedFileOperations.shared.beginDelete(path);
    if (lease == null) {
      throw const IosFileOperationBusyException(
        '文件正在预览、分享、导出或发布，请稍后再试',
      );
    }
    try {
      final outcome = await IosTransferStorage.deleteDownloadedFile(
        name: name,
        identity: identity,
      );
      if (outcome.deleted || outcome.missing) {
        IosManagedFileCoordinator.shared.reportRemoved(
          path,
          kind: outcome.missing
              ? IosManagedFileChangeKind.missing
              : IosManagedFileChangeKind.deleted,
          identity: identity,
        );
      }
      return outcome;
    } finally {
      lease.release();
    }
  }
}

class IosFileCapabilities {
  const IosFileCapabilities({
    required this.filesImportAvailable,
    required this.filesExportAvailable,
    required this.previewAvailable,
    required this.shareAvailable,
  });

  static const unavailable = IosFileCapabilities(
    filesImportAvailable: false,
    filesExportAvailable: false,
    previewAvailable: false,
    shareAvailable: false,
  );

  final bool filesImportAvailable;
  final bool filesExportAvailable;
  final bool previewAvailable;
  final bool shareAvailable;

  factory IosFileCapabilities.fromMap(Map<Object?, Object?>? values) {
    bool read(String key) => values?[key] == true;
    return IosFileCapabilities(
      filesImportAvailable: read('filesImportAvailable'),
      filesExportAvailable: read('filesExportAvailable'),
      previewAvailable: read('previewAvailable'),
      shareAvailable: read('shareAvailable'),
    );
  }
}

class IosFileBridge {
  const IosFileBridge(this.channel);

  final MethodChannel channel;

  Future<IosFileCapabilities> capabilities() async {
    try {
      final values = await channel.invokeMapMethod<Object?, Object?>(
        'fileCapabilities',
      );
      return IosFileCapabilities.fromMap(values);
    } on MissingPluginException {
      return IosFileCapabilities.unavailable;
    } on PlatformException {
      return IosFileCapabilities.unavailable;
    } catch (_) {
      return IosFileCapabilities.unavailable;
    }
  }

  Future<bool> exportToFiles(
    String path, {
    String? managedFileName,
    IosFileIdentity? expectedIdentity,
  }) async {
    return await channel.invokeMethod<bool>(
          'exportFileToFiles',
          _openArguments(
            path,
            managedFileName: managedFileName,
            expectedIdentity: expectedIdentity,
          ),
        ) ==
        true;
  }

  Future<bool> preview(
    String path, {
    String? managedFileName,
    IosFileIdentity? expectedIdentity,
  }) async {
    return await channel.invokeMethod<bool>(
          'previewFile',
          _openArguments(
            path,
            managedFileName: managedFileName,
            expectedIdentity: expectedIdentity,
          ),
        ) ==
        true;
  }

  Future<bool> share(
    String path, {
    Rect? anchor,
    String? managedFileName,
    IosFileIdentity? expectedIdentity,
  }) async {
    final arguments = _openArguments(
      path,
      managedFileName: managedFileName,
      expectedIdentity: expectedIdentity,
    );
    if (anchor != null) {
      arguments['anchorX'] = anchor.left;
      arguments['anchorY'] = anchor.top;
      arguments['anchorWidth'] = anchor.width;
      arguments['anchorHeight'] = anchor.height;
    }
    return await channel.invokeMethod<bool>('shareFile', arguments) == true;
  }

  Map<String, Object> _openArguments(
    String path, {
    String? managedFileName,
    IosFileIdentity? expectedIdentity,
  }) {
    final arguments = <String, Object>{'path': path};
    if (managedFileName != null) {
      arguments['managedFileName'] = managedFileName;
    }
    if (expectedIdentity != null) {
      arguments['expectedIdentity'] = expectedIdentity.toMap();
    }
    return arguments;
  }
}

String? iosManagedDownloadFileName(String path) {
  final normalized = p.normalize(path);
  final name = p.basename(normalized);
  if (p.basename(p.dirname(normalized)) != 'RustDeskDownloads') return null;
  if (!IosTransferStorage.isValidDownloadBaseName(name)) return null;
  return name;
}

bool iosFilesBridgeRejectionInvalidatesRecord(String code) {
  return code == 'invalid_root' ||
      code == 'identity_mismatch' ||
      code == 'not_found' ||
      code == 'non_regular';
}

Future<bool> openIosManagedDownloadFile({
  required IosFileBridge bridge,
  required String path,
  required IosManagedFileOperationKind kind,
  required String actionName,
  required void Function(String message) onError,
  IosFileIdentity? expectedIdentity,
  Rect? anchor,
  IosTransferQueue? queue,
}) async {
  final managedFileName = iosManagedDownloadFileName(path);
  try {
    if (kind == IosManagedFileOperationKind.export) {
      return await bridge.exportToFiles(
        path,
        managedFileName: managedFileName,
        expectedIdentity: expectedIdentity,
      );
    }
    if (kind == IosManagedFileOperationKind.preview) {
      return await bridge.preview(
        path,
        managedFileName: managedFileName,
        expectedIdentity: expectedIdentity,
      );
    }
    if (kind == IosManagedFileOperationKind.share) {
      return await bridge.share(
        path,
        anchor: anchor,
        managedFileName: managedFileName,
        expectedIdentity: expectedIdentity,
      );
    }
    throw UnsupportedError('Unsupported managed file open operation');
  } on PlatformException catch (error) {
    debugPrint('$actionName failed: $error');
    if (iosFilesBridgeRejectionInvalidatesRecord(error.code)) {
      queue?.discardStaleReadyPath(path, identity: expectedIdentity);
    }
    onError(iosFilesBridgeErrorText(error, action: actionName));
    return false;
  }
}

class IosDownloadConnectionChangedException implements Exception {
  const IosDownloadConnectionChangedException();
}

Future<int> dispatchIosDownloadBatch<T>(
  IosTransferQueue queue, {
  required JobController jobController,
  required List<T> jobs,
  required int Function(T job) jobIdOf,
  required String Function(T job) temporaryPathOf,
  required Future<void> Function(
    T job,
    void Function() markSubmitted,
  ) send,
  required void Function(T job, Object error) onError,
}) async {
  var started = 0;
  for (var index = 0; index < jobs.length; index++) {
    final job = jobs[index];
    if (!queue.canDispatch(jobIdOf(job))) {
      for (final pending in jobs.skip(index)) {
        IosDownloadJobRegistry.unregister(
          jobIdOf(pending),
          ownerToken: queue,
        );
        jobController.updateJobStatus(
          jobIdOf(pending),
          error: '下载队列已关闭；已取消本次下载',
        );
        await IosTransferStorage.discardDownloadStaging(
          temporaryPathOf(pending),
        );
      }
      break;
    }
    var submitted = false;
    try {
      await send(job, () {
        submitted = true;
      });
      started++;
    } catch (error) {
      onError(job, error);
      if (!submitted) {
        IosDownloadJobRegistry.unregister(
          jobIdOf(job),
          ownerToken: queue,
        );
        await IosTransferStorage.discardDownloadStaging(
          temporaryPathOf(job),
        );
      }
    }
  }
  return started;
}

String iosFilesBridgeErrorText(Object error, {required String action}) {
  if (error is PlatformException) {
    switch (error.code) {
      case 'unavailable':
        return '当前系统版本不支持$action';
      case 'busy':
        return '另一个系统面板正在使用中，请稍后重试';
      case 'file_missing':
      case 'not_found':
        return '文件不存在，无法$action';
      case 'invalid_root':
        return '下载目录状态异常，已拒绝$action';
      case 'identity_mismatch':
        return '文件已被替换，已取消$action';
      case 'non_regular':
        return '文件类型异常，已取消$action';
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
    this.saveEnabled = true,
    this.previewEnabled = true,
    this.shareEnabled = true,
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
  final bool saveEnabled;
  final bool previewEnabled;
  final bool shareEnabled;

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
                      saveEnabled: saveEnabled,
                      previewEnabled: previewEnabled,
                      shareEnabled: shareEnabled,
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
    this.saveEnabled = true,
    this.previewEnabled = true,
    this.shareEnabled = true,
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
  final bool saveEnabled;
  final bool previewEnabled;
  final bool shareEnabled;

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
                    onTap: onSave == null || !saveEnabled
                        ? null
                        : (anchor) => onSave!(record, anchor),
                  ),
                  _CompletedAction(
                    label: '预览',
                    onTap: onPreview == null || !previewEnabled
                        ? null
                        : (anchor) => onPreview!(record, anchor),
                  ),
                  _CompletedAction(
                    label: '分享',
                    onTap: onShare == null || !shareEnabled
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
