import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/mobile/widgets/ios_transfer_queue.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/ios_download_jobs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

final _sessionId = UuidValue('00000000-0000-0000-0000-000000000000');

JobController _controller() {
  return JobController(() => _sessionId, () => null);
}

JobProgress _transferJob({
  required int id,
  JobState state = JobState.inProgress,
  int totalSize = 0,
  int finishedSize = 0,
  double speed = 0,
}) {
  return JobProgress()
    ..id = id
    ..type = JobType.transfer
    ..state = state
    ..totalSize = totalSize
    ..finishedSize = finishedSize
    ..speed = speed
    ..isRemoteToLocal = true
    ..fileName = 'file-$id.bin';
}

const _identity = IosFileIdentity(
  device: 1,
  inode: 42,
  size: 10,
  mtimeSec: 1700000000,
  mtimeNsec: 123456789,
);

Future<IosTransferQueue> _queueWithPublishedDownload({
  required String readyPath,
  IosFileIdentity identity = _identity,
}) async {
  final controller = _controller();
  final job = _transferJob(
    id: 80,
    totalSize: 10,
    finishedSize: 10,
  );
  controller.jobTable.add(job);
  final queue = IosTransferQueue(
    jobController: controller,
    publishDownload: (_, __, ___) async => IosPublishedFile(
      path: readyPath,
      identity: identity,
    ),
  );
  queue.registerJob(
    jobId: 80,
    direction: IosTransferDirection.download,
    fileName: 'managed.bin',
    source: '/remote/managed.bin',
    target: readyPath,
    batchId: 8,
    totalBytes: 10,
    temporaryPath: '/nonexistent/private/staging/managed.bin',
  );
  job.state = JobState.done;
  controller.jobTable.refresh();
  for (var i = 0; i < 20 && queue.recordFor(80)?.readyPath == null; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(queue.recordFor(80)?.readyPath, readyPath);
  return queue;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    IosManagedFileOperations.shared.resetForTesting();
    IosManagedFileCoordinator.shared.resetForTesting();
    IosDownloadJobRegistry.resetForTesting();
    IosTransferStorage.setExclusivePublisherForTesting(null);
    IosTransferStorage.setDownloadedFileOperationsForTesting();
    IosTransferStorage.debugForceIosStoragePlatform = false;
  });

  test('file capabilities are reported independently', () {
    final capabilities = IosFileCapabilities.fromMap({
      'filesImportAvailable': false,
      'filesExportAvailable': false,
      'previewAvailable': true,
      'shareAvailable': true,
    });

    expect(capabilities.filesImportAvailable, isFalse);
    expect(capabilities.filesExportAvailable, isFalse);
    expect(capabilities.previewAvailable, isTrue);
    expect(capabilities.shareAvailable, isTrue);
  });

  test('managed root and quarantine lookups send an empty argument map',
      () async {
    const channel = MethodChannel('rustdesk/ios_files');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'statManagedDownloadsRoot':
          return const <String, dynamic>{'status': 'ok', 'dev': 1, 'ino': 2};
        case 'listQuarantinedDownloads':
          return const <dynamic>[];
      }
      return null;
    });
    IosTransferStorage.debugForceIosStoragePlatform = true;
    try {
      final root = await IosTransferStorage.statManagedDownloadsRoot();
      final quarantined =
          await IosTransferStorage.listQuarantinedDownloads();

      expect(root, isNotNull);
      expect(quarantined, isEmpty);
      expect(
        calls.map((call) => call.method),
        ['statManagedDownloadsRoot', 'listQuarantinedDownloads'],
      );
      for (final call in calls) {
        expect(call.arguments, isA<Map<Object?, Object?>>());
        expect((call.arguments as Map).isEmpty, isTrue);
      }
    } finally {
      IosTransferStorage.debugForceIosStoragePlatform = false;
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('cancelling one job keeps other jobs and locks the cancelled state',
      () async {
    final controller = _controller();
    final first = _transferJob(id: 1, totalSize: 100);
    final second = _transferJob(id: 2, totalSize: 200);
    controller.jobTable.addAll([first, second]);
    final cancelled = <int>[];
    final queue = IosTransferQueue(
      jobController: controller,
      cancelJob: (jobId) async {
        cancelled.add(jobId);
      },
    );
    queue.registerJob(
      jobId: 1,
      direction: IosTransferDirection.download,
      fileName: first.fileName,
      source: '/remote/one',
      target: '/local/one',
      batchId: 7,
      totalBytes: 100,
      temporaryPath: '/tmp/one',
    );
    queue.registerJob(
      jobId: 2,
      direction: IosTransferDirection.upload,
      fileName: second.fileName,
      source: '/local/two',
      target: '/remote/two',
      batchId: 7,
      totalBytes: 200,
    );

    expect(queue.canDispatch(1), isTrue);
    expect(queue.canDispatch(2), isTrue);
    await queue.cancelJobById(1);

    expect(queue.canDispatch(1), isFalse);
    expect(queue.canDispatch(2), isTrue);
    expect(cancelled, [1]);
    expect(queue.records.map((record) => record.jobId), [1, 2]);
    expect(
      queue.recordFor(1)?.status,
      IosTransferStatus.cancelled,
    );
    expect(
      queue.recordFor(2)?.status,
      IosTransferStatus.inProgress,
    );

    first
      ..state = JobState.done
      ..finishedSize = 100;
    controller.jobTable.refresh();
    queue.syncFromJobController();

    expect(
      queue.recordFor(1)?.status,
      IosTransferStatus.cancelled,
    );
    expect(
      queue.recordFor(2)?.status,
      IosTransferStatus.inProgress,
    );
    queue.dispose();
  });

  test('failed transfer supports retry and formats speed and ETA', () async {
    final controller = _controller();
    final job = _transferJob(
      id: 3,
      totalSize: 1000,
      finishedSize: 250,
      speed: 250,
    );
    controller.jobTable.add(job);
    final queue = IosTransferQueue(jobController: controller);
    queue.registerJob(
      jobId: 3,
      direction: IosTransferDirection.upload,
      fileName: job.fileName,
      source: '/staged/three',
      target: '/remote/three',
      batchId: 4,
      destination: '/remote',
      totalBytes: 1000,
    );

    final active = queue.recordFor(3)!;
    expect(active.progress, 0.25);
    expect(active.etaSeconds, 3);
    expect(formatIosTransferEta(active.etaSeconds), '3 秒');
    expect(formatIosTransferSpeed(1536), '1.5 KB/s');
    expect(formatIosTransferSpeed(2 * 1024 * 1024), '2.0 MB/s');
    expect(formatIosTransferEta(null), isNull);
    expect(formatIosTransferEta(0), isNull);

    job
      ..state = JobState.error
      ..err = 'network lost';
    controller.jobTable.refresh();
    queue.syncFromJobController();
    expect(
      queue.recordFor(3)?.status,
      IosTransferStatus.failed,
    );
    expect(queue.recordFor(3)?.destination, '/remote');
    job
      ..state = JobState.done
      ..err = '';
    controller.jobTable.refresh();
    expect(
      queue.recordFor(3)?.status,
      IosTransferStatus.failed,
    );

    final retry = IosTransferRecord(
      jobId: 4,
      direction: IosTransferDirection.upload,
      fileName: job.fileName,
      source: '/staged/three',
      target: '/remote/three',
      batchId: 4,
      destination: '/remote',
      status: IosTransferStatus.inProgress,
      totalBytes: 1000,
    );
    queue.replaceFailedWithRetry(3, retry);
    expect(queue.recordFor(3), isNull);
    expect(
      queue.recordFor(4)?.status,
      IosTransferStatus.inProgress,
    );
    queue.dispose();
  });

  test('download is complete only after the final file commit succeeds',
      () async {
    final controller = _controller();
    final job = _transferJob(
      id: 5,
      state: JobState.done,
      totalSize: 10,
      finishedSize: 10,
    );
    controller.jobTable.add(job);
    final commit = Completer<String>();
    final queue = IosTransferQueue(
      jobController: controller,
      commitDownload: (_, __) => commit.future,
    );
    queue.registerJob(
      jobId: 5,
      direction: IosTransferDirection.download,
      fileName: 'five.bin',
      source: '/remote/five.bin',
      target: '/downloads/five.bin',
      batchId: 2,
      totalBytes: 10,
      temporaryPath: '/staging/five.bin',
    );

    expect(
      queue.recordFor(5)?.status,
      IosTransferStatus.inProgress,
    );
    expect(queue.recordFor(5)?.finalizing, isTrue);
    expect(queue.recordFor(5)?.readyPath, isNull);

    job.state = JobState.inProgress;
    controller.jobTable.refresh();
    expect(queue.recordFor(5)?.status, IosTransferStatus.inProgress);
    expect(queue.recordFor(5)?.finalizing, isTrue);

    commit.complete('/downloads/five (1).bin');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(queue.recordFor(5)?.status, IosTransferStatus.done);
    expect(queue.recordFor(5)?.finalizing, isFalse);
    expect(queue.recordFor(5)?.readyPath, '/downloads/five (1).bin');
    queue.dispose();
  });

  test('download commit never overwrites an existing file', () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_transfer_queue_commit_',
    );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(
      p.join(documents.path, 'RustDeskDownloads'),
    );
    await downloads.create(recursive: true);
    final existing = File(p.join(downloads.path, 'wallpaper.png'));
    await existing.writeAsString('user-data');
    final staged = File(p.join(root.path, 'staging', 'wallpaper.png'));
    await staged.create(recursive: true);
    await staged.writeAsString('downloaded-data');
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return documents.path;
        case 'getApplicationSupportDirectory':
          return p.join(root.path, 'support');
      }
      return null;
    });
    final candidates = <String>[];
    IosTransferStorage.setExclusivePublisherForTesting(
      (stagedPath, candidateName, expectedBytes) async {
        candidates.add(candidateName);
        final destination = File(p.join(downloads.path, candidateName));
        if (await destination.exists()) {
          throw const IosExclusivePublishException(
            'eexist',
            'destination exists',
          );
        }
        await File(stagedPath).rename(destination.path);
        return IosPublishedFile(
          path: destination.path,
          identity: _identity,
        );
      },
    );

    try {
      final committed = await IosTransferStorage.commitDownloadedFile(
        staged.path,
        'wallpaper.png',
      );

      expect(p.basename(committed), 'wallpaper (1).png');
      expect(await existing.readAsString(), 'user-data');
      expect(await File(committed).readAsString(), 'downloaded-data');
      expect(await staged.exists(), isFalse);
      expect(candidates, ['wallpaper.png', 'wallpaper (1).png']);
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('downloads are staged privately without creating the public target',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_transfer_queue_staging_',
    );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final documents = Directory(p.join(root.path, 'documents'));
    final support = Directory(p.join(root.path, 'support'));
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return documents.path;
        case 'getApplicationSupportDirectory':
          return support.path;
      }
      return null;
    });
    try {
      final destination =
          await IosTransferStorage.prepareDownload(11, 'zero.bin');

      final privateRoot = p.join(
        support.path,
        'RustDeskTransferStaging',
        'downloads',
      );
      expect(p.isWithin(privateRoot, destination.temporaryPath), isTrue);
      expect(p.isWithin(documents.path, destination.temporaryPath), isFalse);
      expect(await File(destination.temporaryPath).exists(), isFalse);
      expect(await File(destination.targetPath).exists(), isFalse);
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('publish retries only EEXIST and propagates other failures', () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_transfer_queue_publish_error_',
    );
    final staged = File(p.join(root.path, 'private', 'same.bin'));
    await staged.create(recursive: true);
    await staged.writeAsString('0123456789');
    final candidates = <String>[];
    IosTransferStorage.setExclusivePublisherForTesting(
      (stagedPath, candidateName, expectedBytes) async {
        candidates.add(candidateName);
        if (candidates.length == 1) {
          throw const IosExclusivePublishException(
            'eexist',
            'destination exists',
          );
        }
        throw const IosExclusivePublishException(
          'exdev',
          'cross-volume rename',
        );
      },
    );
    try {
      await expectLater(
        IosTransferStorage.publishDownloadedFile(
          staged.path,
          'same.bin',
          10,
        ),
        throwsA(
          isA<IosExclusivePublishException>()
              .having((error) => error.code, 'code', 'exdev'),
        ),
      );
      expect(candidates, ['same.bin', 'same (1).bin']);
      expect(await staged.exists(), isTrue);
    } finally {
      await root.delete(recursive: true);
    }
  });

  test('publish and cancel share one per-job commit boundary', () async {
    final controller = _controller();
    final job = _transferJob(id: 21, totalSize: 10, finishedSize: 10);
    controller.jobTable.add(job);
    final publishStarted = Completer<void>();
    final publishResult = Completer<IosPublishedFile>();
    final cancelled = <int>[];
    final queue = IosTransferQueue(
      jobController: controller,
      cancelJob: (jobId) async {
        cancelled.add(jobId);
      },
      publishDownload: (_, __, ___) {
        publishStarted.complete();
        return publishResult.future;
      },
    );
    queue.registerJob(
      jobId: 21,
      direction: IosTransferDirection.download,
      fileName: 'boundary.bin',
      source: '/remote/boundary.bin',
      target: '/downloads/boundary.bin',
      batchId: 2,
      totalBytes: 10,
      temporaryPath: '/nonexistent/private/boundary.bin',
    );
    job.state = JobState.done;
    controller.jobTable.refresh();
    await publishStarted.future;

    job
      ..state = JobState.error
      ..err = 'late transfer error';
    controller.jobTable.refresh();
    expect(queue.recordFor(21)?.status, IosTransferStatus.inProgress);
    expect(queue.recordFor(21)?.finalizing, isTrue);

    var cancelFinished = false;
    final cancellation = queue.cancelJobById(21).then((_) {
      cancelFinished = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(cancelFinished, isFalse);

    publishResult.complete(
      const IosPublishedFile(
        path: '/downloads/boundary.bin',
        identity: _identity,
      ),
    );
    await cancellation;

    expect(queue.recordFor(21)?.status, IosTransferStatus.done);
    expect(queue.recordFor(21)?.readyPath, '/downloads/boundary.bin');
    expect(cancelled, isEmpty);
    queue.dispose();
  });

  test('safe delete clears only the matching completed download record',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_transfer_queue_delete_',
    );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(
      p.join(documents.path, 'RustDeskDownloads'),
    );
    await downloads.create(recursive: true);
    final readyPath = p.join(downloads.path, 'managed.bin');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return documents.path;
      }
      return null;
    });
    final queue = await _queueWithPublishedDownload(readyPath: readyPath);
    final deleted = <String>[];
    IosTransferStorage.setDownloadedFileOperationsForTesting(
      delete: (name, identity) async {
        deleted.add('$name:${identity.inode}');
        return const IosFileDeleteOutcome(deleted: true, missing: false);
      },
    );
    try {
      final outcome = await IosManagedFileDeleteService.delete(
        name: 'managed.bin',
        identity: _identity,
      );

      expect(outcome.deleted, isTrue);
      expect(deleted, ['managed.bin:42']);
      expect(queue.recordFor(80)?.status, IosTransferStatus.done);
      expect(queue.recordFor(80)?.readyPath, isNull);
      expect(queue.recordFor(80)?.fileIdentity, isNull);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('external deletion clears the completed record and reports missing',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_transfer_queue_missing_',
    );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(
      p.join(documents.path, 'RustDeskDownloads'),
    );
    await downloads.create(recursive: true);
    final readyPath = p.join(downloads.path, 'missing.bin');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return documents.path;
      }
      return null;
    });
    final queue = await _queueWithPublishedDownload(readyPath: readyPath);
    IosTransferStorage.setDownloadedFileOperationsForTesting(
      delete: (_, __) async =>
          const IosFileDeleteOutcome(deleted: false, missing: true),
    );
    try {
      final outcome = await IosManagedFileDeleteService.delete(
        name: 'missing.bin',
        identity: _identity,
      );

      expect(outcome.missing, isTrue);
      expect(queue.recordFor(80)?.readyPath, isNull);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('changed identity and active operations preserve the record', () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_transfer_queue_delete_guard_',
    );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(
      p.join(documents.path, 'RustDeskDownloads'),
    );
    await downloads.create(recursive: true);
    final readyPath = p.join(downloads.path, 'guarded.bin');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return documents.path;
      }
      return null;
    });
    final queue = await _queueWithPublishedDownload(readyPath: readyPath);
    var deleteCalls = 0;
    IosTransferStorage.setDownloadedFileOperationsForTesting(
      delete: (_, __) async {
        deleteCalls++;
        throw const IosFileDeleteException(
          'identity_changed',
          'identity changed',
        );
      },
    );
    try {
      await expectLater(
        IosManagedFileDeleteService.delete(
          name: 'guarded.bin',
          identity: _identity,
        ),
        throwsA(
          isA<IosFileDeleteException>().having(
            (error) => error.code,
            'code',
            'identity_changed',
          ),
        ),
      );
      expect(queue.recordFor(80)?.readyPath, readyPath);

      final publishLease =
          IosManagedFileOperations.shared.beginPublish(readyPath);
      expect(publishLease, isNotNull);
      await expectLater(
        IosManagedFileDeleteService.delete(
          name: 'guarded.bin',
          identity: _identity,
        ),
        throwsA(isA<IosFileOperationBusyException>()),
      );
      publishLease!.release();
      expect(deleteCalls, 1);
      expect(queue.recordFor(80)?.readyPath, readyPath);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('preview, share, and export leases block deletion on the same path', () {
    const managedPath = '/downloads/shared.bin';
    for (final kind in [
      IosManagedFileOperationKind.preview,
      IosManagedFileOperationKind.share,
      IosManagedFileOperationKind.export,
    ]) {
      final operation =
          IosManagedFileOperations.shared.beginFileOperation(managedPath, kind);
      expect(operation, isNotNull);
      expect(
        IosManagedFileOperations.shared.beginDelete(managedPath),
        isNull,
      );
      final unrelated =
          IosManagedFileOperations.shared.beginDelete('/downloads/other.bin');
      expect(unrelated, isNotNull);
      unrelated!.release();
      operation!.release();
      final deleteLease =
          IosManagedFileOperations.shared.beginDelete(managedPath);
      expect(deleteLease, isNotNull);
      deleteLease!.release();
    }
  });

  test('same-path notification with a new identity does not clear a new record',
      () async {
    const path = '/downloads/replaced.bin';
    final queue = await _queueWithPublishedDownload(readyPath: path);
    const replacementIdentity = IosFileIdentity(
      device: 1,
      inode: 43,
      size: 10,
      mtimeSec: 1700000000,
      mtimeNsec: 987654321,
    );
    try {
      IosManagedFileCoordinator.shared.reportRemoved(
        path,
        kind: IosManagedFileChangeKind.deleted,
        identity: replacementIdentity,
      );
      expect(queue.recordFor(80)?.readyPath, path);

      IosManagedFileCoordinator.shared.reportRemoved(
        path,
        kind: IosManagedFileChangeKind.deleted,
        identity: _identity,
      );
      expect(queue.recordFor(80)?.readyPath, isNull);
    } finally {
      queue.dispose();
    }
  });

  test('completed upload staging is removed without touching app files',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_transfer_queue_cleanup_',
    );
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final staged = File(
      p.join(
        support.path,
        'RustDeskTransferStaging',
        'uploads',
        'job',
        'upload.bin',
      ),
    );
    await staged.create(recursive: true);
    final appFile = File(p.join(support.path, 'app-file.bin'));
    await appFile.writeAsString('keep');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') {
        return support.path;
      }
      return null;
    });

    try {
      await IosTransferStorage.deleteUploadStagingFile(staged.path);
      await IosTransferStorage.deleteUploadStagingFile(appFile.path);

      expect(await staged.exists(), isFalse);
      expect(await staged.parent.exists(), isFalse);
      expect(await appFile.exists(), isTrue);
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('clearing readyPath after publication never republishes', () async {
    final controller = _controller();
    final job = _transferJob(
      id: 90,
      state: JobState.done,
      totalSize: 10,
      finishedSize: 10,
    );
    controller.jobTable.add(job);
    var publishCalls = 0;
    final queue = IosTransferQueue(
      jobController: controller,
      publishDownload: (_, __, ___) async {
        publishCalls++;
        return const IosPublishedFile(
          path: '/downloads/terminal.bin',
          identity: _identity,
        );
      },
    );
    queue.registerJob(
      jobId: 90,
      direction: IosTransferDirection.download,
      fileName: 'terminal.bin',
      source: '/remote/terminal.bin',
      target: '/downloads/terminal.bin',
      batchId: 9,
      totalBytes: 10,
      temporaryPath: '/private/staging/terminal.bin',
    );
    for (var i = 0; i < 40 && queue.recordFor(90)?.readyPath == null; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(queue.recordFor(90)?.readyPath, '/downloads/terminal.bin');
    expect(publishCalls, 1);

    IosManagedFileCoordinator.shared.reportRemoved(
      '/downloads/terminal.bin',
      kind: IosManagedFileChangeKind.deleted,
      identity: _identity,
    );
    final cleared = queue.recordFor(90)!;
    expect(cleared.readyPath, isNull);
    expect(cleared.fileIdentity, isNull);
    expect(cleared.status, IosTransferStatus.done);
    expect(cleared.publishCompleted, isTrue);
    expect(cleared.downloadRemoved, isTrue);

    job.state = JobState.inProgress;
    controller.jobTable.refresh();
    job.state = JobState.done;
    controller.jobTable.refresh();
    queue.syncFromJobController();
    await queue.reconcileCompletedDownloads(
      statFile: (_) async => null,
    );
    await Future<void>.delayed(Duration.zero);

    expect(publishCalls, 1);
    expect(queue.recordFor(90)?.status, IosTransferStatus.done);
    expect(queue.recordFor(90)?.publishCompleted, isTrue);
    expect(queue.recordFor(90)?.readyPath, isNull);
    queue.dispose();
  });

  test('record based reconciliation keeps hidden and unreadable files',
      () async {
    final controller = _controller();
    final names = <int, String>{
      91: '.hidden.bin',
      92: 'gone.bin',
      93: 'unreadable.bin',
    };
    for (final entry in names.entries) {
      controller.jobTable.add(
        _transferJob(
          id: entry.key,
          state: JobState.inProgress,
          totalSize: 10,
          finishedSize: 10,
        ),
      );
    }
    final queue = IosTransferQueue(
      jobController: controller,
      publishDownload: (_, fileName, ___) async => IosPublishedFile(
        path: '/downloads/$fileName',
        identity: _identity,
      ),
    );
    for (final entry in names.entries) {
      queue.registerJob(
        jobId: entry.key,
        direction: IosTransferDirection.download,
        fileName: entry.value,
        source: '/remote/${entry.value}',
        target: '/downloads/${entry.value}',
        batchId: 10,
        totalBytes: 10,
        temporaryPath: '/private/staging/${entry.value}',
      );
    }
    for (final job in controller.jobTable) {
      job.state = JobState.done;
    }
    controller.jobTable.refresh();
    for (var i = 0;
        i < 60 && queue.records.any((r) => r.readyPath == null);
        i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(queue.records.every((record) => record.readyPath != null), isTrue);

    await queue.reconcileCompletedDownloads(
      statFile: (name) async {
        if (name == '.hidden.bin') return _identity;
        if (name == 'unreadable.bin') {
          throw const FileSystemException('permission denied');
        }
        return null;
      },
    );

    expect(queue.recordFor(91)?.readyPath, '/downloads/.hidden.bin');
    expect(queue.recordFor(92)?.readyPath, isNull);
    expect(queue.recordFor(93)?.readyPath, '/downloads/unreadable.bin');
    for (final id in names.keys) {
      expect(queue.recordFor(id)?.status, IosTransferStatus.done);
      expect(queue.recordFor(id)?.publishCompleted, isTrue);
    }
    queue.dispose();
  });

  test('publish locks are checked bidirectionally against active operations',
      () {
    final operations = IosManagedFileOperations.shared;
    const path = '/downloads/locked.bin';
    final preview = operations.beginFileOperation(
      path,
      IosManagedFileOperationKind.preview,
    );
    expect(preview, isNotNull);
    expect(operations.beginPublish(path), isNull);
    preview!.release();

    final publish = operations.beginPublish(path);
    expect(publish, isNotNull);
    expect(operations.beginDelete(path), isNull);
    expect(
      operations.beginFileOperation(path, IosManagedFileOperationKind.delete),
      isNull,
    );
    expect(
      operations.beginFileOperation(path, IosManagedFileOperationKind.preview),
      isNull,
    );
    expect(
      operations.beginFileOperation(path, IosManagedFileOperationKind.share),
      isNull,
    );
    expect(
      operations.beginFileOperation(path, IosManagedFileOperationKind.export),
      isNull,
    );
    expect(operations.beginPublish(path), isNull);
    final unrelated = operations.beginDelete('/downloads/other.bin');
    expect(unrelated, isNotNull);
    unrelated!.release();
    publish!.release();

    final publishBase = operations.beginPublish('/downloads/a.bin');
    expect(publishBase, isNotNull);
    expect(operations.beginDelete('/downloads/a (1).bin'), isNull);
    publishBase!.release();

    final candidatePreview = operations.beginFileOperation(
      '/downloads/a (1).bin',
      IosManagedFileOperationKind.preview,
    );
    expect(candidatePreview, isNotNull);
    expect(operations.beginPublish('/downloads/a.bin'), isNull);
    candidatePreview!.release();

    final deletion = operations.beginDelete(path);
    expect(deletion, isNotNull);
    expect(operations.beginPublish(path), isNull);
    deletion!.release();
  });

  test('file identity keeps mtime seconds and nanoseconds separate', () {
    const identity = IosFileIdentity(
      device: 7,
      inode: 99,
      size: 123,
      mtimeSec: 9000000000,
      mtimeNsec: 999999999,
    );
    final parsed = IosFileIdentity.tryParse(identity.toMap());
    expect(parsed, isNotNull);
    expect(parsed, identity);
    expect(parsed!.mtimeSec, 9000000000);
    expect(parsed.mtimeNsec, 999999999);
    const otherNsec = IosFileIdentity(
      device: 7,
      inode: 99,
      size: 123,
      mtimeSec: 9000000000,
      mtimeNsec: 999999998,
    );
    expect(parsed.matches(otherNsec), isFalse);
    expect(IosFileIdentity.tryParse(identity.toMap())!.mtimeNsec, 999999999);
  });

  test('queue dispose unregisters only its own download recovery entries',
      () {
    final controller = _controller();
    final first = IosTransferQueue(jobController: controller);
    final second = IosTransferQueue(jobController: controller);
    const stagingRoot = '/support/RustDeskTransferStaging/downloads';
    final firstStaging = p.join(stagingRoot, '20_1_0', 'first.bin');
    final secondStaging = p.join(stagingRoot, '21_1_0', 'second.bin');
    first.registerJob(
      jobId: 20,
      direction: IosTransferDirection.download,
      fileName: 'first.bin',
      source: '/remote/first.bin',
      target: '/downloads/first.bin',
      batchId: 1,
      totalBytes: 10,
      temporaryPath: firstStaging,
    );
    second.registerJob(
      jobId: 21,
      direction: IosTransferDirection.download,
      fileName: 'second.bin',
      source: '/remote/second.bin',
      target: '/downloads/second.bin',
      batchId: 1,
      totalBytes: 10,
      temporaryPath: secondStaging,
    );
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 20,
        destinationPath: firstStaging,
        stagingRootPath: stagingRoot,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
      isTrue,
    );
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 21,
        destinationPath: secondStaging,
        stagingRootPath: stagingRoot,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
      isTrue,
    );

    first.dispose();
    expect(IosDownloadJobRegistry.lookup(20), isNull);
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 20,
        destinationPath: firstStaging,
        stagingRootPath: stagingRoot,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
      isFalse,
    );
    expect(IosDownloadJobRegistry.lookup(21), isNotNull);
    second.dispose();
    expect(IosDownloadJobRegistry.lookup(21), isNull);
  });

  test('reconciliation clears a completed download reported as non-regular',
      () async {
    final queue = await _queueWithPublishedDownload(
      readyPath: '/downloads/managed.bin',
    );
    try {
      final changed = await queue.reconcileCompletedDownloads(
        statFile: (_) async {
          throw const IosFileDeleteException(
            'non_regular',
            'not a regular file',
          );
        },
      );

      expect(changed, isTrue);
      expect(queue.recordFor(80)?.readyPath, isNull);
      expect(queue.recordFor(80)?.fileIdentity, isNull);
      expect(queue.recordFor(80)?.publishCompleted, isTrue);
    } finally {
      queue.dispose();
    }
  });

  test('reconciliation clears ready paths when the download root is invalid',
      () async {
    final queue = await _queueWithPublishedDownload(
      readyPath: '/downloads/managed.bin',
    );
    try {
      final changed = await queue.reconcileCompletedDownloads(
        statFile: (_) async {
          throw const IosFileDeleteException(
            'invalid_root',
            'download root is no longer a directory',
          );
        },
      );

      expect(changed, isTrue);
      final record = queue.recordFor(80)!;
      expect(record.readyPath, isNull);
      expect(record.fileIdentity, isNull);
      expect(record.status, IosTransferStatus.done);
      expect(record.publishCompleted, isTrue);
      expect(record.downloadRemoved, isTrue);
    } finally {
      queue.dispose();
    }
  });

  test('registerJob rejects jobs once the queue is disposed', () async {
    final controller = _controller();
    final queue = IosTransferQueue(jobController: controller);
    queue.dispose();
    final accepted = queue.registerJob(
      jobId: 77,
      direction: IosTransferDirection.download,
      fileName: 'late.bin',
      source: '/remote/late.bin',
      target: '/downloads/late.bin',
      batchId: 7,
      totalBytes: 1,
      temporaryPath: '/private/staging/77/late.bin',
    );

    expect(accepted, isFalse);
    expect(queue.recordFor(77), isNull);
    expect(queue.canDispatch(77), isFalse);
    expect(IosDownloadJobRegistry.lookup(77), isNull);
  });

  test('discarding a prepared download removes only its private staging',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_discard_staging_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final documents = Directory(p.join(root.path, 'documents'));
    await support.create(recursive: true);
    await documents.create(recursive: true);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return documents.path;
        case 'getApplicationSupportDirectory':
          return support.path;
      }
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });

    final destination =
        await IosTransferStorage.prepareDownload(77, 'late.bin');
    final staged = File(destination.temporaryPath);
    await staged.writeAsString('pending');
    await IosTransferStorage.discardDownloadStaging(destination.temporaryPath);

    expect(await staged.exists(), isFalse);
    expect(await staged.parent.exists(), isFalse);
    expect(
      await Directory(p.join(documents.path, 'RustDeskDownloads')).exists(),
      isTrue,
    );
  });

  test('publish lock handles overlapping prefix and suffix without RangeError',
      () {
    final operations = IosManagedFileOperations.shared;
    final preview = operations.beginFileOperation(
      '/downloads/a).x (',
      IosManagedFileOperationKind.preview,
    );
    expect(preview, isNotNull);
    try {
      IosFileOperationLease? publish;
      expect(
        () => publish = operations.beginPublish('/downloads/a).x.x ('),
        returnsNormally,
      );
      expect(publish, isNotNull);
      publish!.release();
    } finally {
      preview!.release();
    }
  });

  test('publish lock contention waits and preserves completed staging',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_publish_wait_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final documents = Directory(p.join(root.path, 'documents'));
    final stagingDirectory = Directory(
      p.join(
        support.path,
        'RustDeskTransferStaging',
        'downloads',
        '31_1_0',
      ),
    );
    final staged = File(p.join(stagingDirectory.path, 'locked.bin'));
    await stagingDirectory.create(recursive: true);
    await documents.create(recursive: true);
    await staged.writeAsString('0123456789');
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return documents.path;
        case 'getApplicationSupportDirectory':
          return support.path;
      }
      return null;
    });
    final controller = _controller();
    final job = _transferJob(id: 31, totalSize: 10, finishedSize: 10);
    controller.jobTable.add(job);
    var publishCalls = 0;
    final queue = IosTransferQueue(
      jobController: controller,
      publishDownload: (_, fileName, __) async {
        publishCalls++;
        return IosPublishedFile(
          path: '/downloads/${p.basenameWithoutExtension(fileName)} (1)'
              '${p.extension(fileName)}',
          identity: _identity,
        );
      },
    );
    queue.registerJob(
      jobId: 31,
      direction: IosTransferDirection.download,
      fileName: 'locked.bin',
      source: '/remote/locked.bin',
      target: '/downloads/locked.bin',
      batchId: 3,
      totalBytes: 10,
      temporaryPath: staged.path,
    );
    final blocker =
        IosManagedFileOperations.shared.beginPublish('/downloads/locked.bin');
    expect(blocker, isNotNull);
    job.state = JobState.done;
    controller.jobTable.refresh();
    try {
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(publishCalls, 0);
      expect(queue.recordFor(31)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(31)?.finalizing, isTrue);
      expect(await staged.exists(), isTrue);

      blocker!.release();
      for (var i = 0;
          i < 100 && queue.recordFor(31)?.readyPath == null;
          i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(publishCalls, 1);
      expect(queue.recordFor(31)?.status, IosTransferStatus.done);
      expect(queue.recordFor(31)?.readyPath, '/downloads/locked (1).bin');
      for (var i = 0;
          i < 20 && await stagingDirectory.exists();
          i++) {
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      blocker?.release();
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('post-publish identity mismatch does not delete staging', () async {
    final root = await Directory.systemTemp.createTemp('ios_publish_conflict_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final stagingDirectory = Directory(
      p.join(
        support.path,
        'RustDeskTransferStaging',
        'downloads',
        '32_1_0',
      ),
    );
    final staged = File(p.join(stagingDirectory.path, 'conflict.bin'));
    await stagingDirectory.create(recursive: true);
    await staged.writeAsString('0123456789');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') {
        return support.path;
      }
      return null;
    });
    final controller = _controller();
    final job = _transferJob(id: 32, totalSize: 10, finishedSize: 10);
    controller.jobTable.add(job);
    final queue = IosTransferQueue(
      jobController: controller,
      publishDownload: (_, __, ___) async {
        throw const IosExclusivePublishException(
          'post_publish_identity_mismatch',
          'the public entry was replaced',
          details: {'recoverable': true, 'rollbackAttempted': false},
        );
      },
    );
    queue.registerJob(
      jobId: 32,
      direction: IosTransferDirection.download,
      fileName: 'conflict.bin',
      source: '/remote/conflict.bin',
      target: '/downloads/conflict.bin',
      batchId: 3,
      totalBytes: 10,
      temporaryPath: staged.path,
    );
    job.state = JobState.done;
    controller.jobTable.refresh();
    try {
      for (var i = 0;
          i < 60 && queue.recordFor(32)?.status != IosTransferStatus.failed;
          i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(queue.recordFor(32)?.status, IosTransferStatus.failed);
      expect(await staged.exists(), isTrue);
      expect(IosDownloadJobRegistry.lookup(32), isNull);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('managed preview, share and export pass identity in one native call',
      () async {
    const channel = MethodChannel('rustdesk/ios_files');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    Object? nextError;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (nextError != null) {
        throw nextError;
      }
      return true;
    });
    final queue = await _queueWithPublishedDownload(
      readyPath: '/documents/RustDeskDownloads/managed (1).bin',
    );
    try {
      final record = queue.recordFor(80)!;
      final bridge = const IosFileBridge(channel);
      final operations = <IosManagedFileOperationKind, String>{
        IosManagedFileOperationKind.export: 'exportFileToFiles',
        IosManagedFileOperationKind.preview: 'previewFile',
        IosManagedFileOperationKind.share: 'shareFile',
      };
      for (final entry in operations.entries) {
        calls.clear();
        final opened = await openIosManagedDownloadFile(
          bridge: bridge,
          path: record.readyPath!,
          kind: entry.key,
          actionName: '操作',
          expectedIdentity: record.fileIdentity,
          anchor: const Rect.fromLTWH(1, 2, 3, 4),
          queue: queue,
          onError: (_) {},
        );
        expect(opened, isTrue);
        expect(calls, hasLength(1));
        expect(calls.single.method, entry.value);
        final arguments = calls.single.arguments as Map<Object?, Object?>;
        expect(arguments['path'], record.readyPath);
        expect(arguments['managedFileName'], 'managed (1).bin');
        expect(
          arguments['expectedIdentity'],
          equals(_identity.toMap()),
        );
      }

      calls.clear();
      nextError = PlatformException(
        code: 'identity_mismatch',
        message: 'the managed download changed',
      );
      var errorText = '';
      final opened = await openIosManagedDownloadFile(
        bridge: bridge,
        path: record.readyPath!,
        kind: IosManagedFileOperationKind.preview,
        actionName: '预览',
        expectedIdentity: record.fileIdentity,
        queue: queue,
        onError: (message) => errorText = message,
      );
      expect(opened, isFalse);
      expect(errorText, '文件已被替换，已取消预览');
      expect(calls, hasLength(1));
      expect(calls.single.method, 'previewFile');
      final updated = queue.recordFor(80)!;
      expect(updated.readyPath, isNull);
      expect(updated.fileIdentity, isNull);
      expect(updated.publishCompleted, isTrue);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('batch download dispatch discards undispatched staging on dispose',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_batch_dispose_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final documents = Directory(p.join(root.path, 'documents'));
    await support.create(recursive: true);
    await documents.create(recursive: true);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return documents.path;
        case 'getApplicationSupportDirectory':
          return support.path;
      }
      return null;
    });
    final controller = _controller();
    final queue = IosTransferQueue(jobController: controller);
    try {
      final jobs = <({int jobId, String temporaryPath})>[];
      for (final jobId in [101, 102, 103]) {
        controller.jobTable.add(
          _transferJob(id: jobId, totalSize: 10, finishedSize: 0),
        );
        final destination = await IosTransferStorage.prepareDownload(
          jobId,
          'file-$jobId.bin',
        );
        final staged = File(destination.temporaryPath);
        await staged.writeAsString('pending');
        final registered = queue.registerJob(
          jobId: jobId,
          direction: IosTransferDirection.download,
          fileName: destination.fileName,
          source: '/remote/file-$jobId.bin',
          target: destination.targetPath,
          batchId: 9,
          totalBytes: 10,
          temporaryPath: destination.temporaryPath,
        );
        expect(registered, isTrue);
        jobs.add((jobId: jobId, temporaryPath: destination.temporaryPath));
      }

      var sends = 0;
      var errors = 0;
      final started = await dispatchIosDownloadBatch(
        queue,
        jobController: controller,
        jobs: jobs,
        jobIdOf: (job) => job.jobId,
        temporaryPathOf: (job) => job.temporaryPath,
        send: (job, markSubmitted) async {
          sends++;
          expect(job.jobId, 101);
          markSubmitted();
          queue.dispose();
        },
        onError: (_, __) => errors++,
      );

      expect(started, 1);
      expect(sends, 1);
      expect(errors, 0);
      expect(await File(jobs.first.temporaryPath).exists(), isTrue);
      for (final pending in jobs.skip(1)) {
        expect(await File(pending.temporaryPath).exists(), isFalse);
        expect(
          await Directory(p.dirname(pending.temporaryPath)).exists(),
          isFalse,
        );
        expect(IosDownloadJobRegistry.lookup(pending.jobId), isNull);
        final job = controller.jobTable.firstWhere(
          (job) => job.id == pending.jobId,
        );
        expect(job.err, '下载队列已关闭；已取消本次下载');
      }
    } finally {
      if (!queue.isDisposed) queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('batch download dispatch cleans pre-dispatch rejection', () async {
    final root = await Directory.systemTemp.createTemp('ios_batch_reject_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final documents = Directory(p.join(root.path, 'documents'));
    await support.create(recursive: true);
    await documents.create(recursive: true);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return documents.path;
        case 'getApplicationSupportDirectory':
          return support.path;
      }
      return null;
    });
    final controller = _controller();
    final queue = IosTransferQueue(jobController: controller);
    try {
      final jobs = <({int jobId, String temporaryPath})>[];
      for (final jobId in [201, 202]) {
        controller.jobTable.add(
          _transferJob(id: jobId, totalSize: 10, finishedSize: 0),
        );
        final destination = await IosTransferStorage.prepareDownload(
          jobId,
          'rejected-$jobId.bin',
        );
        await File(destination.temporaryPath).writeAsString('pending');
        expect(
          queue.registerJob(
            jobId: jobId,
            direction: IosTransferDirection.download,
            fileName: destination.fileName,
            source: '/remote/rejected-$jobId.bin',
            target: destination.targetPath,
            batchId: 10,
            totalBytes: 10,
            temporaryPath: destination.temporaryPath,
          ),
          isTrue,
        );
        jobs.add((jobId: jobId, temporaryPath: destination.temporaryPath));
      }

      final started = await dispatchIosDownloadBatch(
        queue,
        jobController: controller,
        jobs: jobs,
        jobIdOf: (job) => job.jobId,
        temporaryPathOf: (job) => job.temporaryPath,
        send: (job, markSubmitted) async {
          throw StateError('会话或连接已变更');
        },
        onError: (job, error) {
          controller.updateJobStatus(
            job.jobId,
            error: '下载失败：$error',
          );
        },
      );

      expect(started, 0);
      for (final job in jobs) {
        expect(await File(job.temporaryPath).exists(), isFalse);
        expect(
          await Directory(p.dirname(job.temporaryPath)).exists(),
          isFalse,
        );
        expect(IosDownloadJobRegistry.lookup(job.jobId), isNull);
        expect(
          controller.jobTable.firstWhere((item) => item.id == job.jobId).err,
          '下载失败：Bad state: 会话或连接已变更',
        );
        expect(queue.recordFor(job.jobId)?.status, IosTransferStatus.failed);
      }
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('batch download dispatch preserves staging after submission', () async {
    final root = await Directory.systemTemp.createTemp('ios_batch_submit_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final documents = Directory(p.join(root.path, 'documents'));
    await support.create(recursive: true);
    await documents.create(recursive: true);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return documents.path;
        case 'getApplicationSupportDirectory':
          return support.path;
      }
      return null;
    });
    final controller = _controller();
    final queue = IosTransferQueue(jobController: controller);
    try {
      const jobId = 301;
      controller.jobTable.add(
        _transferJob(id: jobId, totalSize: 10, finishedSize: 0),
      );
      final destination = await IosTransferStorage.prepareDownload(
        jobId,
        'accepted.bin',
      );
      final staged = File(destination.temporaryPath);
      await staged.writeAsString('pending');
      expect(
        queue.registerJob(
          jobId: jobId,
          direction: IosTransferDirection.download,
          fileName: destination.fileName,
          source: '/remote/accepted.bin',
          target: destination.targetPath,
          batchId: 11,
          totalBytes: 10,
          temporaryPath: destination.temporaryPath,
        ),
        isTrue,
      );

      final started = await dispatchIosDownloadBatch(
        queue,
        jobController: controller,
        jobs: [(jobId: jobId, temporaryPath: destination.temporaryPath)],
        jobIdOf: (job) => job.jobId,
        temporaryPathOf: (job) => job.temporaryPath,
        send: (job, markSubmitted) async {
          markSubmitted();
          throw StateError('transfer start failed');
        },
        onError: (job, error) {
          controller.updateJobStatus(
            job.jobId,
            error: '下载失败：$error',
          );
        },
      );

      expect(started, 0);
      expect(await staged.exists(), isTrue);
      expect(IosDownloadJobRegistry.lookup(jobId), isNotNull);
      expect(
        controller.jobTable.firstWhere((item) => item.id == jobId).err,
        '下载失败：Bad state: transfer start failed',
      );
      expect(queue.recordFor(jobId)?.status, IosTransferStatus.failed);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });
}
