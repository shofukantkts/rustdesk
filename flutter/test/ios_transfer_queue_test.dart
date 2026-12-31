import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/mobile/widgets/ios_transfer_queue.dart';
import 'package:flutter_hbb/models/ios_directory_io.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/ios_download_jobs.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

final _sessionId = UuidValue('00000000-0000-0000-0000-000000000000');

class _ClosedSessionFFI implements FFI {
  @override
  bool closed = true;
  @override
  int get sessionGeneration => 1;
  @override
  final UuidValue sessionId = _sessionId;
  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));
  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));
  @override
  late final FileModel fileModel = FileModel(WeakReference(this));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ReusedSessionFFI implements FFI {
  @override
  bool closed = false;
  @override
  int sessionGeneration = 1;
  @override
  final UuidValue sessionId = _sessionId;
  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));
  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));
  @override
  late FileModel fileModel = FileModel(WeakReference(this));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AckTestCoordinator implements IosTransferCancelCoordinator {
  _AckTestCoordinator(this.controller, this.jobId, this.round);

  final JobController controller;
  final int jobId;
  final int round;
  int? acknowledgedRound;
  bool _settled = false;

  @override
  bool handlesTransferCancel(int jobId) => !_settled && jobId == this.jobId;

  @override
  Future<void> cancelTransferJob(int jobId) async {}

  @override
  IosTransferCancelTarget? lockTransferCancel(int jobId) => null;

  @override
  Future<void> cancelTransferTarget(IosTransferCancelTarget target) async {}

  @override
  bool isCancelInFlightForJob(int jobId) => false;

  @override
  bool onTransferCancelAck(int jobId, int round) {
    if (_settled || jobId != this.jobId || round != this.round) return false;
    acknowledgedRound = round;
    _settled = true;
    controller.unregisterIosTransferCancelCoordinator(this);
    return true;
  }

  @override
  bool tracksTransferCancelAck(int jobId) => !_settled && jobId == this.jobId;
}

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

void _emitTransferTerminal(
  JobController controller,
  int id, {
  JobState state = JobState.error,
  String err = 'cancel',
}) {
  final job = controller.jobTable.firstWhere((job) => job.id == id);
  job.state = state;
  job.err = err;
  controller.jobTable.refresh();
}

Future<void> _waitForFileGone(String path) async {
  for (var i = 0; i < 100 && await File(path).exists(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _RestoreRecordingJobController extends JobController {
  _RestoreRecordingJobController(
    GetSessionID getSessionID,
    GetDialogManager getDialogManager, {
    int Function()? currentSessionGeneration,
    int Function()? currentRustRound,
  }) : super(
          getSessionID,
          getDialogManager,
          currentSessionGeneration: currentSessionGeneration,
          currentRustRound: currentRustRound,
        );

  final added = <int>[];
  final resumed = <int>[];
  final cancelled = <int>[];
  final cancelRequests = <int>[];
  Future<void> Function(int actId)? onAdd;
  Future<void> Function(int actId)? onCancelRequest;

  @override
  Future<void> restoreAddJob({
    required bool isRemote,
    required bool includeHidden,
    required int actId,
    required String path,
    required String to,
    required int fileNum,
  }) async {
    added.add(actId);
    final hook = onAdd;
    if (hook != null) await hook(actId);
  }

  @override
  Future<void> restoreResumeJob({
    required int actId,
    required bool isRemote,
  }) async {
    resumed.add(actId);
  }

  @override
  Future<void> restoreCancelJob({required int actId}) async {
    cancelled.add(actId);
  }

  @override
  Future<void> requestCancelJob(int id) async {
    cancelRequests.add(id);
    final hook = onCancelRequest;
    if (hook != null) await hook(id);
  }
}

class _RestoreSerialJobController extends JobController {
  _RestoreSerialJobController(
    super.getSessionID,
    super.getDialogManager,
  );

  final events = <String>[];
  final addStarted = Completer<void>();
  final addGate = Completer<void>();

  @override
  Future<void> sendRestoreAddJob({
    required bool isRemote,
    required bool includeHidden,
    required int actId,
    required String path,
    required String to,
    required int fileNum,
  }) async {
    events.add('add:$actId');
    if (!addStarted.isCompleted) addStarted.complete();
    await addGate.future;
    events.add('add-return:$actId');
  }

  @override
  Future<void> sendSessionCancelJob({required int actId}) async {
    events.add('cancel:$actId');
  }
}

Future<({Directory root, Directory support, Directory documents})>
    _enableStagingDirectories() async {
  final root = await Directory.systemTemp.createTemp('ios_staging_fixture_');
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
  return (root: root, support: support, documents: documents);
}

const _identity = IosFileIdentity(
  device: 1,
  inode: 42,
  size: 10,
  mtimeSec: 1700000000,
  mtimeNsec: 123456789,
);

Future<String> _stageUploadFixture(String name) async {
  final externalDir = await Directory.systemTemp.createTemp('ios_external_');
  addTearDown(() async {
    if (await externalDir.exists()) {
      await externalDir.delete(recursive: true);
    }
  });
  final external = File(p.join(externalDir.path, name));
  await external.writeAsString('data');
  return IosTransferStorage.stagePickedFile(external.path, name);
}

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
    IosTransferStorage.setExclusiveDirectoryPublisherForTesting(null);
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
      final quarantined = await IosTransferStorage.listQuarantinedDownloads();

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
      IosTransferStatus.inProgress,
    );
    expect(queue.recordFor(1)?.cancelRequested, isTrue);
    expect(
      queue.recordFor(2)?.status,
      IosTransferStatus.inProgress,
    );

    _emitTransferTerminal(controller, 1);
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

  test('queue dispose unregisters only its own download recovery entries', () {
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
      for (var i = 0; i < 100 && queue.recordFor(31)?.readyPath == null; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(publishCalls, 1);
      expect(queue.recordFor(31)?.status, IosTransferStatus.done);
      expect(queue.recordFor(31)?.readyPath, '/downloads/locked (1).bin');
      for (var i = 0; i < 20 && await stagingDirectory.exists(); i++) {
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
        controller.jobTable.firstWhere((item) => item.id == jobId).state,
        JobState.inProgress,
      );
      expect(queue.recordFor(jobId)?.status, IosTransferStatus.inProgress);

      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '$jobId',
        'round': '0',
      });
      expect(queue.recordFor(jobId)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(destination.temporaryPath);
      expect(await staged.exists(), isFalse);
      expect(IosDownloadJobRegistry.lookup(jobId), isNull);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('batch download false settles JobProgress and conflict batch', () async {
    final root = await Directory.systemTemp.createTemp('ios_batch_false_');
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
      const jobId = 302;
      controller.jobTable.add(
        _transferJob(id: jobId, totalSize: 10, finishedSize: 0),
      );
      controller.registerTransferConflictBatch([jobId]);
      final destination = await IosTransferStorage.prepareDownload(
        jobId,
        'rejected.bin',
      );
      final staged = File(destination.temporaryPath);
      await staged.writeAsString('pending');
      expect(
        queue.registerJob(
          jobId: jobId,
          direction: IosTransferDirection.download,
          fileName: destination.fileName,
          source: '/remote/rejected.bin',
          target: destination.targetPath,
          batchId: 12,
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
        sendAccepted: (job, markSubmitted) async => false,
        onError: (_, __) => fail('rejected dispatch must not report unknown'),
      );

      expect(started, 0);
      final job = controller.jobTable.firstWhere((item) => item.id == jobId);
      expect(job.state, JobState.done);
      expect(job.err, 'cancel');
      expect(controller.transferConflictBatchId(jobId), isNull);
      expect(queue.recordFor(jobId)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(destination.temporaryPath);
      expect(await staged.exists(), isFalse);
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  group('iOS transfer dispatch and cancel coordination', () {
    test('cancel before dispatch blocks FFI dispatch and cleans staging',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final sent = <int>[];
      final events = <String>[];
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          sent.add(jobId);
          events.add('cancel:$jobId');
        },
      );
      final external = File(p.join(
        (await Directory.systemTemp.createTemp('ios_external_')).path,
        'external.bin',
      ));
      addTearDown(() async {
        if (await external.parent.exists()) {
          await external.parent.delete(recursive: true);
        }
      });
      await external.writeAsString('data');
      final staged =
          await IosTransferStorage.stagePickedFile(external.path, 'first.bin');
      expect(await File(staged).exists(), isTrue);

      controller.jobTable.add(_transferJob(id: 401, totalSize: 4));
      expect(
        queue.registerJob(
          jobId: 401,
          direction: IosTransferDirection.upload,
          fileName: 'first.bin',
          source: staged,
          target: '/remote/first.bin',
          destination: '/remote',
          batchId: 1,
          totalBytes: 4,
          sessionGeneration: 3,
          rustRound: 2,
        ),
        isTrue,
      );

      await queue.cancelJobById(401);
      expect(queue.recordFor(401)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(401)?.cancelRequested, isTrue);
      expect(sent, [401]);
      expect(events, ['cancel:401']);
      expect(await File(staged).exists(), isTrue);

      var dispatchCalls = 0;
      final dispatched = await queue.dispatchJob(
        sessionGeneration: 3,
        rustRound: 2,
        jobId: 401,
        send: () async {
          dispatchCalls++;
        },
      );
      expect(dispatched, isFalse);
      expect(dispatchCalls, 0);

      _emitTransferTerminal(controller, 401);
      expect(queue.recordFor(401)?.status, IosTransferStatus.cancelled);
      expect(queue.recordFor(401)?.cancelRequested, isFalse);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });

    test('cancel during in-flight dispatch waits before sessionCancelJob',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final events = <String>[];
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final externalDir =
          await Directory.systemTemp.createTemp('ios_external_');
      addTearDown(() => externalDir.delete(recursive: true));
      final external = File(p.join(externalDir.path, 'second.bin'));
      await external.writeAsString('data');
      final staged =
          await IosTransferStorage.stagePickedFile(external.path, 'second.bin');

      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
          events.add('staging-exists:${await File(staged).exists()}');
        },
      );
      controller.jobTable.add(_transferJob(id: 402, totalSize: 4));
      expect(
        queue.registerJob(
          jobId: 402,
          direction: IosTransferDirection.upload,
          fileName: 'second.bin',
          source: staged,
          target: '/remote/second.bin',
          destination: '/remote',
          batchId: 1,
          totalBytes: 4,
          sessionGeneration: 7,
          rustRound: 5,
        ),
        isTrue,
      );

      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 7,
        rustRound: 5,
        jobId: 402,
        send: () async {
          events.add('dispatch-enter');
          dispatchStarted.complete();
          await dispatchGate.future;
          events.add('dispatch-return');
        },
      );
      await dispatchStarted.future;

      final cancelFuture = queue.cancelJobById(402);
      expect(queue.recordFor(402)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(402)?.cancelRequested, isTrue);
      await pumpEventQueue();
      expect(events, ['dispatch-enter']);
      expect(await File(staged).exists(), isTrue);

      dispatchGate.complete();
      expect(await dispatchFuture, isTrue);
      await cancelFuture;
      expect(
        events,
        [
          'dispatch-enter',
          'dispatch-return',
          'cancel:402',
          'staging-exists:true',
        ],
      );
      // Submitting the cancel request is not a terminal state.
      expect(await File(staged).exists(), isTrue);
      expect(queue.recordFor(402)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(402)?.cancelRequested, isTrue);

      _emitTransferTerminal(controller, 402);
      expect(queue.recordFor(402)?.status, IosTransferStatus.cancelled);
      expect(queue.recordFor(402)?.cancelRequested, isFalse);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });

    test('cancel after dispatch returns submits cancel immediately', () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final events = <String>[];
      final externalDir =
          await Directory.systemTemp.createTemp('ios_external_');
      addTearDown(() => externalDir.delete(recursive: true));
      final external = File(p.join(externalDir.path, 'third.bin'));
      await external.writeAsString('data');
      final staged =
          await IosTransferStorage.stagePickedFile(external.path, 'third.bin');

      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
        },
      );
      controller.jobTable.add(_transferJob(id: 403, totalSize: 4));
      queue.registerJob(
        jobId: 403,
        direction: IosTransferDirection.upload,
        fileName: 'third.bin',
        source: staged,
        target: '/remote/third.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 8,
        rustRound: 6,
      );

      final dispatched = await queue.dispatchJob(
        sessionGeneration: 8,
        rustRound: 6,
        jobId: 403,
        send: () async {
          events.add('dispatch');
        },
      );
      expect(dispatched, isTrue);
      await queue.cancelJobById(403);
      expect(events, ['dispatch', 'cancel:403']);
      expect(queue.recordFor(403)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(403)?.cancelRequested, isTrue);
      expect(await File(staged).exists(), isTrue);

      _emitTransferTerminal(controller, 403);
      expect(queue.recordFor(403)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });

    test('cancel during download dispatch cleans staging after dispatch',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final events = <String>[];
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
        },
      );
      controller.jobTable.add(_transferJob(id: 404, totalSize: 4));
      final destination =
          await IosTransferStorage.prepareDownload(404, 'download.bin');
      final stagingFile = File(destination.temporaryPath);
      await stagingFile.writeAsString('data');
      expect(
        queue.registerJob(
          jobId: 404,
          direction: IosTransferDirection.download,
          fileName: destination.fileName,
          source: '/remote/download.bin',
          target: destination.targetPath,
          batchId: 1,
          totalBytes: 4,
          temporaryPath: destination.temporaryPath,
          sessionGeneration: 9,
          rustRound: 3,
        ),
        isTrue,
      );

      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 9,
        rustRound: 3,
        jobId: 404,
        send: () async {
          events.add('dispatch-enter');
          dispatchStarted.complete();
          await dispatchGate.future;
          events.add('dispatch-return');
        },
      );
      await dispatchStarted.future;
      final cancelFuture = queue.cancelJobById(404);
      expect(queue.recordFor(404)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(404)?.cancelRequested, isTrue);
      await pumpEventQueue();
      expect(events, ['dispatch-enter']);
      expect(await stagingFile.exists(), isTrue);

      dispatchGate.complete();
      expect(await dispatchFuture, isTrue);
      await cancelFuture;
      expect(events, ['dispatch-enter', 'dispatch-return', 'cancel:404']);
      expect(await stagingFile.exists(), isTrue);
      expect(queue.recordFor(404)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(404)?.cancelRequested, isTrue);

      _emitTransferTerminal(controller, 404);
      expect(queue.recordFor(404)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(destination.temporaryPath);
      expect(await stagingFile.exists(), isFalse);
      queue.dispose();
    });

    test('batch download dispatch skips a cancelled queued job', () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) async {},
      );
      final jobs = <({int jobId, String temporaryPath})>[];
      for (final jobId in [601, 602]) {
        controller.jobTable.add(_transferJob(id: jobId, totalSize: 4));
        final destination =
            await IosTransferStorage.prepareDownload(jobId, 'file-$jobId.bin');
        await File(destination.temporaryPath).writeAsString('pending');
        expect(
          queue.registerJob(
            jobId: jobId,
            direction: IosTransferDirection.download,
            fileName: destination.fileName,
            source: '/remote/file-$jobId.bin',
            target: destination.targetPath,
            batchId: 20,
            totalBytes: 4,
            temporaryPath: destination.temporaryPath,
            sessionGeneration: 4,
            rustRound: 2,
          ),
          isTrue,
        );
        jobs.add((jobId: jobId, temporaryPath: destination.temporaryPath));
      }
      await queue.cancelJobById(601);
      expect(queue.recordFor(601)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(601)?.cancelRequested, isTrue);
      expect(await File(jobs.first.temporaryPath).exists(), isTrue);
      _emitTransferTerminal(controller, 601);
      expect(queue.recordFor(601)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(jobs.first.temporaryPath);
      expect(await File(jobs.first.temporaryPath).exists(), isFalse);

      final sent = <int>[];
      final started = await dispatchIosDownloadBatch(
        queue,
        jobController: controller,
        jobs: jobs,
        jobIdOf: (job) => job.jobId,
        temporaryPathOf: (job) => job.temporaryPath,
        sessionGenerationOf: (_) => 4,
        rustRoundOf: (_) => 2,
        send: (job, markSubmitted) async {
          markSubmitted();
          sent.add(job.jobId);
        },
        onError: (_, __) {},
      );
      expect(started, 1);
      expect(sent, [602]);
      queue.dispose();
    });

    test('retry allocates a new job id and keeps the original destination',
        () async {
      final controller = _controller();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) async {},
      );
      final failedJob =
          _transferJob(id: 410, state: JobState.error, totalSize: 4)
            ..err = 'network';
      controller.jobTable.add(failedJob);
      queue.registerJob(
        jobId: 410,
        direction: IosTransferDirection.upload,
        fileName: 'retry.bin',
        source: '/staged/retry.bin',
        target: '/remote/original/retry.bin',
        destination: '/remote/original',
        batchId: 12,
        totalBytes: 4,
        sessionGeneration: 2,
        rustRound: 1,
      );
      queue.syncFromJobController();
      expect(queue.recordFor(410)?.status, IosTransferStatus.failed);

      final retryId = controller.addTransferJob(
        Entry()
          ..name = 'retry.bin'
          ..path = '/staged/retry.bin'
          ..size = 4
          ..entryType = 4,
        false,
      );
      expect(retryId, isNot(410));
      final failed = queue.recordFor(410)!;
      queue.removeRecord(410);
      expect(
        queue.registerJob(
          jobId: retryId,
          direction: IosTransferDirection.upload,
          fileName: 'retry.bin',
          source: '/staged/retry.bin',
          target: failed.target,
          destination: failed.destination,
          batchId: failed.batchId,
          totalBytes: 4,
          sessionGeneration: 2,
          rustRound: 1,
        ),
        isTrue,
      );
      expect(queue.recordFor(retryId)?.destination, '/remote/original');
      expect(queue.recordFor(410), isNull);
      var sent = false;
      final dispatched = await queue.dispatchJob(
        sessionGeneration: 2,
        rustRound: 1,
        jobId: retryId,
        send: () async {
          sent = true;
        },
      );
      expect(dispatched, isTrue);
      expect(sent, isTrue);
      queue.dispose();
    });

    test('new round cannot reuse an actId while an old cancel is in flight',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final events = <String>[];
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final stagedA = await _stageUploadFixture('round-a.bin');
      final stagedB = await _stageUploadFixture('round-b.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
        },
      );
      controller.jobTable.add(_transferJob(id: 501, totalSize: 4));
      expect(
        queue.registerJob(
          jobId: 501,
          direction: IosTransferDirection.upload,
          fileName: 'round-a.bin',
          source: stagedA,
          target: '/remote/round-a.bin',
          destination: '/remote',
          batchId: 1,
          totalBytes: 4,
          sessionGeneration: 1,
          rustRound: 1,
        ),
        isTrue,
      );
      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 501,
        send: () async {
          events.add('dispatch@1');
          dispatchStarted.complete();
          await dispatchGate.future;
          events.add('dispatch@1:return');
        },
      );
      await dispatchStarted.future;

      final cancelFuture = queue.cancelJobById(501);
      expect(queue.recordFor(501)?.rustRound, 1);
      expect(queue.recordFor(501)?.cancelRequested, isTrue);
      expect(
        queue.registerJob(
          jobId: 501,
          direction: IosTransferDirection.upload,
          fileName: 'round-b.bin',
          source: stagedB,
          target: '/remote/round-b.bin',
          destination: '/remote',
          batchId: 2,
          totalBytes: 4,
          sessionGeneration: 2,
          rustRound: 2,
        ),
        isFalse,
      );
      expect(queue.recordFor(501)?.rustRound, 1);

      dispatchGate.complete();
      expect(await dispatchFuture, isTrue);
      await cancelFuture;
      expect(events, ['dispatch@1', 'dispatch@1:return', 'cancel:501']);
      expect(queue.recordFor(501)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(501)?.cancelRequested, isTrue);
      expect(await File(stagedA).exists(), isTrue);

      _emitTransferTerminal(controller, 501);
      expect(queue.recordFor(501)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(stagedA);
      expect(await File(stagedA).exists(), isFalse);
      final previousJob =
          controller.jobTable.firstWhere((job) => job.id == 501);
      previousJob.state = JobState.inProgress;
      previousJob.err = '';
      controller.jobTable.refresh();

      expect(
        queue.registerJob(
          jobId: 501,
          direction: IosTransferDirection.upload,
          fileName: 'round-b.bin',
          source: stagedB,
          target: '/remote/round-b.bin',
          destination: '/remote',
          batchId: 2,
          totalBytes: 4,
          sessionGeneration: 2,
          rustRound: 2,
        ),
        isTrue,
      );
      var newRoundDispatched = false;
      expect(
        await queue.dispatchJob(
          sessionGeneration: 2,
          rustRound: 2,
          jobId: 501,
          send: () async {
            newRoundDispatched = true;
          },
        ),
        isTrue,
      );
      expect(newRoundDispatched, isTrue);
      expect(events, ['dispatch@1', 'dispatch@1:return', 'cancel:501']);
      expect(queue.recordFor(501)?.rustRound, 2);
      expect(queue.recordFor(501)?.status, IosTransferStatus.inProgress);
      expect(await File(stagedA).exists(), isFalse);
      expect(await File(stagedB).exists(), isTrue);
      queue.dispose();
    });

    test('cancel re-check skips an actId no longer owned by its round',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final events = <String>[];
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final staged = await _stageUploadFixture('stale-cancel.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
        },
      );
      controller.jobTable.add(_transferJob(id: 502, totalSize: 4));
      queue.registerJob(
        jobId: 502,
        direction: IosTransferDirection.upload,
        fileName: 'stale-cancel.bin',
        source: staged,
        target: '/remote/stale-cancel.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 502,
        send: () async {
          dispatchStarted.complete();
          await dispatchGate.future;
        },
      );
      await dispatchStarted.future;
      final cancelFuture = queue.cancelJobById(502);
      queue.removeRecord(502);

      dispatchGate.complete();
      await dispatchFuture;
      await cancelFuture;
      expect(events, isEmpty);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);

      final replacement = await _stageUploadFixture('replacement.bin');
      expect(
        queue.registerJob(
          jobId: 502,
          direction: IosTransferDirection.upload,
          fileName: 'replacement.bin',
          source: replacement,
          target: '/remote/replacement.bin',
          destination: '/remote',
          batchId: 2,
          totalBytes: 4,
          sessionGeneration: 2,
          rustRound: 2,
        ),
        isTrue,
      );
      queue.dispose();
    });

    test('conflict batch cancel waits for the in-flight dispatch first',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final events = <String>[];
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final stagedA = await _stageUploadFixture('conflict-a.bin');
      final stagedB = await _stageUploadFixture('conflict-b.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
        },
      );
      controller.jobTable.add(_transferJob(id: 601, totalSize: 4));
      controller.jobTable.add(_transferJob(id: 602, totalSize: 4));
      queue.registerJob(
        jobId: 601,
        direction: IosTransferDirection.upload,
        fileName: 'conflict-a.bin',
        source: stagedA,
        target: '/remote/conflict-a.bin',
        destination: '/remote',
        batchId: 9,
        totalBytes: 4,
        sessionGeneration: 3,
        rustRound: 1,
      );
      queue.registerJob(
        jobId: 602,
        direction: IosTransferDirection.upload,
        fileName: 'conflict-b.bin',
        source: stagedB,
        target: '/remote/conflict-b.bin',
        destination: '/remote',
        batchId: 9,
        totalBytes: 4,
        sessionGeneration: 3,
        rustRound: 1,
      );
      controller.registerTransferConflictBatch([601, 602]);

      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 3,
        rustRound: 1,
        jobId: 601,
        send: () async {
          events.add('dispatch:601');
          dispatchStarted.complete();
          await dispatchGate.future;
          events.add('dispatch:601:return');
        },
      );
      await dispatchStarted.future;

      final batchCancelFuture = controller.cancelTransferConflictBatch(601);
      await pumpEventQueue();
      expect(events, ['dispatch:601']);
      expect(queue.recordFor(601)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(601)?.cancelRequested, isTrue);
      expect(
        controller.jobTable.firstWhere((job) => job.id == 601).state,
        JobState.inProgress,
      );
      expect(await File(stagedA).exists(), isTrue);

      dispatchGate.complete();
      expect(await dispatchFuture, isTrue);
      await batchCancelFuture;
      expect(
        events,
        ['dispatch:601', 'dispatch:601:return', 'cancel:601', 'cancel:602'],
      );
      expect(queue.recordFor(601)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(602)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(601)?.cancelRequested, isTrue);
      expect(queue.recordFor(602)?.cancelRequested, isTrue);
      expect(await File(stagedA).exists(), isTrue);
      expect(await File(stagedB).exists(), isTrue);

      _emitTransferTerminal(controller, 601);
      _emitTransferTerminal(controller, 602);
      expect(queue.recordFor(601)?.status, IosTransferStatus.cancelled);
      expect(queue.recordFor(602)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(stagedA);
      await _waitForFileGone(stagedB);
      expect(await File(stagedA).exists(), isFalse);
      expect(await File(stagedB).exists(), isFalse);
      queue.dispose();
    });

    test('failed cancel stays retryable and keeps upload staging', () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('retry-cancel.bin');
      var attempts = 0;
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          attempts++;
          if (attempts == 1) {
            throw StateError('cancel failed');
          }
        },
      );
      controller.jobTable.add(_transferJob(id: 701, totalSize: 4));
      queue.registerJob(
        jobId: 701,
        direction: IosTransferDirection.upload,
        fileName: 'retry-cancel.bin',
        source: staged,
        target: '/remote/retry-cancel.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      expect(
        await queue.dispatchJob(
          sessionGeneration: 1,
          rustRound: 1,
          jobId: 701,
          send: () async {},
        ),
        isTrue,
      );

      await expectLater(queue.cancelJobById(701), throwsStateError);
      expect(attempts, 1);
      expect(queue.recordFor(701)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(701)?.cancelRequested, isTrue);
      expect(queue.canDispatch(701), isFalse);
      expect(await File(staged).exists(), isTrue);
      expect(await IosTransferQueue.isUploadStagingProtected(staged), isTrue);

      await queue.cancelJobById(701);
      expect(attempts, 2);
      expect(queue.recordFor(701)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(701)?.cancelRequested, isTrue);
      expect(await File(staged).exists(), isTrue);

      _emitTransferTerminal(controller, 701);
      expect(queue.recordFor(701)?.status, IosTransferStatus.cancelled);
      expect(queue.recordFor(701)?.cancelRequested, isFalse);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });

    test('failed cancel still settles when a terminal job state arrives',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('terminal-cancel.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          throw StateError('cancel failed');
        },
      );
      controller.jobTable.add(_transferJob(id: 702, totalSize: 4));
      queue.registerJob(
        jobId: 702,
        direction: IosTransferDirection.upload,
        fileName: 'terminal-cancel.bin',
        source: staged,
        target: '/remote/terminal-cancel.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      await queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 702,
        send: () async {},
      );
      await expectLater(queue.cancelJobById(702), throwsStateError);
      expect(await File(staged).exists(), isTrue);

      controller.jobTable.firstWhere((job) => job.id == 702)
        ..state = JobState.error
        ..err = 'cancel';
      controller.jobTable.refresh();
      for (var i = 0; i < 100 && await File(staged).exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(queue.recordFor(702)?.status, IosTransferStatus.cancelled);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });
  });

  group('iOS upload staging ownership', () {
    test('picker early exit removes copied staging without touching sources',
        () async {
      await _enableStagingDirectories();
      final externalDir =
          await Directory.systemTemp.createTemp('ios_external_');
      addTearDown(() => externalDir.delete(recursive: true));
      final source = File(p.join(externalDir.path, 'photo.jpg'));
      await source.writeAsString('photo');
      final staged =
          await IosTransferStorage.stagePickedFile(source.path, 'photo.jpg');
      expect(await File(staged).exists(), isTrue);

      await IosTransferStorage.discardUploadStagingFiles(
        [staged, source.path],
      );

      expect(await File(staged).exists(), isFalse);
      expect(await Directory(p.dirname(staged)).exists(), isFalse);
      expect(await source.exists(), isTrue);
    });

    test('queue dispose removes upload staging owned by its records', () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final externalDir =
          await Directory.systemTemp.createTemp('ios_external_');
      addTearDown(() => externalDir.delete(recursive: true));
      final source = File(p.join(externalDir.path, 'owned.bin'));
      await source.writeAsString('data');
      final staged =
          await IosTransferStorage.stagePickedFile(source.path, 'owned.bin');

      final queue = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 420, totalSize: 4));
      queue.registerJob(
        jobId: 420,
        direction: IosTransferDirection.upload,
        fileName: 'owned.bin',
        source: staged,
        target: '/remote/owned.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
      );

      queue.dispose();
      for (var i = 0; i < 100 && await File(staged).exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(await File(staged).exists(), isFalse);
      expect(await source.exists(), isTrue);
    });

    test('24h cleanup skips active and valid retry references', () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final externalDir =
          await Directory.systemTemp.createTemp('ios_external_');
      addTearDown(() => externalDir.delete(recursive: true));
      final source = File(p.join(externalDir.path, 'source.bin'));
      await source.writeAsString('data');

      final oldOrphan = await IosTransferStorage.stagePickedFile(
          source.path, 'old-orphan.bin');
      final oldActive = await IosTransferStorage.stagePickedFile(
          source.path, 'old-active.bin');
      final oldRetry = await IosTransferStorage.stagePickedFile(
          source.path, 'old-retry.bin');
      final oldInvalidRetry = await IosTransferStorage.stagePickedFile(
          source.path, 'old-invalid-retry.bin');
      final fresh =
          await IosTransferStorage.stagePickedFile(source.path, 'fresh.bin');

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final expired = DateTime.fromMillisecondsSinceEpoch(
          nowMs - Duration(hours: 25).inMilliseconds);
      for (final path in [oldOrphan, oldActive, oldRetry, oldInvalidRetry]) {
        await File(path).setLastModified(expired);
      }
      await File(fresh).setLastModified(DateTime.fromMillisecondsSinceEpoch(
          nowMs - Duration(hours: 1).inMilliseconds));

      final queue = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 501, totalSize: 4));
      queue.registerJob(
        jobId: 501,
        direction: IosTransferDirection.upload,
        fileName: 'old-active.bin',
        source: oldActive,
        target: '/remote/a.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
      );
      final failedJob =
          _transferJob(id: 502, state: JobState.error, totalSize: 4)
            ..err = 'network';
      controller.jobTable.add(failedJob);
      queue.registerJob(
        jobId: 502,
        direction: IosTransferDirection.upload,
        fileName: 'old-retry.bin',
        source: oldRetry,
        target: '/remote/b.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
      );
      final invalidRetryJob =
          _transferJob(id: 503, state: JobState.error, totalSize: 4)
            ..err = 'network';
      controller.jobTable.add(invalidRetryJob);
      queue.registerJob(
        jobId: 503,
        direction: IosTransferDirection.upload,
        fileName: 'old-invalid-retry.bin',
        source: oldInvalidRetry,
        target: '/remote/c.bin',
        batchId: 1,
        totalBytes: 4,
      );
      queue.syncFromJobController();
      expect(queue.recordFor(502)?.status, IosTransferStatus.failed);
      expect(queue.recordFor(503)?.status, IosTransferStatus.failed);
      await _waitForFileGone(oldInvalidRetry);
      expect(await File(oldInvalidRetry).exists(), isFalse);

      final removed =
          await IosTransferQueue.cleanupExpiredUploadStaging(nowMs: nowMs);
      expect(removed, 1);
      expect(await File(oldOrphan).exists(), isFalse);
      expect(await File(oldInvalidRetry).exists(), isFalse);
      expect(await File(oldActive).exists(), isTrue);
      expect(await File(oldRetry).exists(), isTrue);
      expect(await File(fresh).exists(), isTrue);
      queue.dispose();
    });

    test('dispose and 24h cleanup keep staging while dispatch is in flight',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('dispatching.bin');
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final queue = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 801, totalSize: 4));
      queue.registerJob(
        jobId: 801,
        direction: IosTransferDirection.upload,
        fileName: 'dispatching.bin',
        source: staged,
        target: '/remote/dispatching.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 801,
        send: () async {
          dispatchStarted.complete();
          await dispatchGate.future;
        },
      );
      await dispatchStarted.future;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await File(staged).setLastModified(
        DateTime.fromMillisecondsSinceEpoch(
          nowMs - const Duration(hours: 25).inMilliseconds,
        ),
      );

      queue.dispose();
      await pumpEventQueue();
      expect(await File(staged).exists(), isTrue);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isTrue);
      final removed =
          await IosTransferQueue.cleanupExpiredUploadStaging(nowMs: nowMs);
      expect(removed, 0);
      expect(await File(staged).exists(), isTrue);

      dispatchGate.complete();
      await dispatchFuture;
      await pumpEventQueue();
      expect(await File(staged).exists(), isTrue);

      controller.jobTable.firstWhere((job) => job.id == 801).state =
          JobState.done;
      controller.jobTable.refresh();
      for (var i = 0; i < 100 && await File(staged).exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await File(staged).exists(), isFalse);
    });

    test('dispose and 24h cleanup keep staging while cancel is pending',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('cancelling.bin');
      final cancelStarted = Completer<void>();
      final cancelGate = Completer<void>();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          cancelStarted.complete();
          await cancelGate.future;
        },
      );
      controller.jobTable.add(_transferJob(id: 802, totalSize: 4));
      queue.registerJob(
        jobId: 802,
        direction: IosTransferDirection.upload,
        fileName: 'cancelling.bin',
        source: staged,
        target: '/remote/cancelling.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      await queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 802,
        send: () async {},
      );

      final cancelFuture = queue.cancelJobById(802);
      await cancelStarted.future;
      expect(queue.recordFor(802)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(802)?.cancelRequested, isTrue);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await File(staged).setLastModified(
        DateTime.fromMillisecondsSinceEpoch(
          nowMs - const Duration(hours: 25).inMilliseconds,
        ),
      );

      queue.dispose();
      await pumpEventQueue();
      expect(await File(staged).exists(), isTrue);
      final removed =
          await IosTransferQueue.cleanupExpiredUploadStaging(nowMs: nowMs);
      expect(removed, 0);
      expect(await File(staged).exists(), isTrue);

      cancelGate.complete();
      await cancelFuture;
      expect(queue.recordFor(802)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(802)?.cancelRequested, isTrue);
      expect(await File(staged).exists(), isTrue);

      queue.onSessionClosed();
      expect(queue.recordFor(802)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(802)?.cancelRequested, isTrue);
      expect(await File(staged).exists(), isTrue);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isTrue);

      _emitTransferTerminal(controller, 802);
      expect(queue.recordFor(802)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
    });
  });

  group('iOS transfer second review regressions', () {
    test('live round switch blocks a stale cancellation before FFI', () async {
      await _enableStagingDirectories();
      var liveGeneration = 1;
      var liveRound = 1;
      final controller = _RestoreRecordingJobController(
        () => _sessionId,
        () => null,
        currentSessionGeneration: () => liveGeneration,
        currentRustRound: () => liveRound,
      );
      final staged = await _stageUploadFixture('stale-round.bin');
      final events = <String>[];
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
        },
      );
      controller.jobTable.add(_transferJob(id: 901, totalSize: 4));
      queue.registerJob(
        jobId: 901,
        direction: IosTransferDirection.upload,
        fileName: 'stale-round.bin',
        source: staged,
        target: '/remote/stale-round.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 901,
        send: () async {
          dispatchStarted.complete();
          await dispatchGate.future;
        },
      );
      await dispatchStarted.future;

      final cancelFuture = queue.cancelJobById(901);
      expect(queue.recordFor(901)?.cancelRequested, isTrue);
      liveGeneration = 2;
      liveRound = 2;
      dispatchGate.complete();
      expect(await dispatchFuture, isTrue);
      await cancelFuture;
      expect(events, isEmpty);
      queue.dispose();
    });

    test('loadLastJob skips Add while the same actId cancel is pending',
        () async {
      final controller = _RestoreRecordingJobController(
        () => _sessionId,
        () => null,
      );
      final cancelGate = Completer<void>();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) => cancelGate.future,
      );
      controller.jobTable.add(_transferJob(id: 902, totalSize: 4));
      queue.registerJob(
        jobId: 902,
        direction: IosTransferDirection.upload,
        fileName: 'restore-add.bin',
        source: '/staged/restore-add.bin',
        target: '/remote/restore-add.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      final cancelFuture = queue.cancelJobById(902);
      await pumpEventQueue();

      await controller.loadLastJob({
        'value': jsonEncode({
          'id': 902,
          'remote': '/remote/restore-add.bin',
          'to': '/local/restore-add.bin',
          'show_hidden': false,
          'file_num': 0,
          'is_remote': true,
          'auto_start': true,
        }),
      });
      expect(controller.added, isEmpty);
      expect(controller.resumed, isEmpty);
      expect(controller.hasTransferConflictJob(902), isFalse);

      cancelGate.complete();
      await cancelFuture;
      queue.dispose();
    });

    test('loadLastJob skips Resume when a cancel starts during Add', () async {
      final controller = _RestoreRecordingJobController(
        () => _sessionId,
        () => null,
      );
      final cancelGate = Completer<void>();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) => cancelGate.future,
      );
      controller.jobTable.add(_transferJob(id: 903, totalSize: 4));
      queue.registerJob(
        jobId: 903,
        direction: IosTransferDirection.upload,
        fileName: 'restore-resume.bin',
        source: '/staged/restore-resume.bin',
        target: '/remote/restore-resume.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      late Future<void> cancelFuture;
      controller.onAdd = (actId) async {
        cancelFuture = queue.cancelJobById(actId);
        await pumpEventQueue();
      };

      await controller.loadLastJob({
        'value': jsonEncode({
          'id': 903,
          'remote': '/remote/restore-resume.bin',
          'to': '/local/restore-resume.bin',
          'show_hidden': false,
          'file_num': 0,
          'is_remote': true,
          'auto_start': true,
        }),
      });
      expect(controller.added, [903]);
      expect(controller.resumed, isEmpty);
      expect(controller.hasTransferConflictJob(903), isFalse);

      cancelGate.complete();
      await cancelFuture;
      queue.dispose();
    });

    test('conflict batch locks every triplet before the first await', () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final events = <String>[];
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final stagedA = await _stageUploadFixture('batch-a.bin');
      final stagedB = await _stageUploadFixture('batch-b.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (jobId) async {
          events.add('cancel:$jobId');
        },
      );
      controller.jobTable.add(_transferJob(id: 911, totalSize: 4));
      controller.jobTable.add(_transferJob(id: 912, totalSize: 4));
      for (final entry in [(911, stagedA), (912, stagedB)]) {
        queue.registerJob(
          jobId: entry.$1,
          direction: IosTransferDirection.upload,
          fileName: 'batch-${entry.$1}.bin',
          source: entry.$2,
          target: '/remote/batch-${entry.$1}.bin',
          destination: '/remote',
          batchId: 7,
          totalBytes: 4,
          sessionGeneration: 3,
          rustRound: 1,
        );
      }
      controller.registerTransferConflictBatch([911, 912]);

      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 3,
        rustRound: 1,
        jobId: 911,
        send: () async {
          dispatchStarted.complete();
          await dispatchGate.future;
        },
      );
      await dispatchStarted.future;

      final batchFuture = controller.cancelTransferConflictBatch(911);
      expect(queue.recordFor(911)?.cancelRequested, isTrue);
      expect(queue.recordFor(912)?.cancelRequested, isTrue);
      await pumpEventQueue();
      var sentB = false;
      final dispatchedB = await queue.dispatchJob(
        sessionGeneration: 3,
        rustRound: 1,
        jobId: 912,
        send: () async {
          sentB = true;
        },
      );
      expect(dispatchedB, isFalse);
      expect(sentB, isFalse);

      dispatchGate.complete();
      expect(await dispatchFuture, isTrue);
      await batchFuture;
      expect(events, ['cancel:911', 'cancel:912']);
      queue.dispose();
    });

    test(
        'request-only cancel keeps cancelRequested and staging until terminal event',
        () async {
      await _enableStagingDirectories();
      final controller = _RestoreRecordingJobController(
        () => _sessionId,
        () => null,
      );
      final job = _transferJob(id: 921, totalSize: 4);
      controller.jobTable.add(job);
      final staged = await _stageUploadFixture('request-only.bin');
      final queue = IosTransferQueue(jobController: controller);
      queue.registerJob(
        jobId: 921,
        direction: IosTransferDirection.upload,
        fileName: 'request-only.bin',
        source: staged,
        target: '/remote/request-only.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      expect(
        await queue.dispatchJob(
          sessionGeneration: 1,
          rustRound: 1,
          jobId: 921,
          send: () async {},
        ),
        isTrue,
      );

      await queue.cancelJobById(921);
      expect(controller.cancelRequests, [921]);
      expect(job.state, JobState.inProgress);
      expect(job.err, isEmpty);
      expect(queue.recordFor(921)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(921)?.cancelRequested, isTrue);
      expect(await File(staged).exists(), isTrue);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isTrue);

      _emitTransferTerminal(controller, 921);
      expect(queue.recordFor(921)?.status, IosTransferStatus.cancelled);
      expect(queue.recordFor(921)?.cancelRequested, isFalse);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });

    test('terminal before dispatch returns cleans staging after dispatch',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('terminal-early.bin');
      final dispatchStarted = Completer<void>();
      final dispatchGate = Completer<void>();
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) async {},
      );
      controller.jobTable.add(_transferJob(id: 931, totalSize: 4));
      queue.registerJob(
        jobId: 931,
        direction: IosTransferDirection.upload,
        fileName: 'terminal-early.bin',
        source: staged,
        target: '/remote/terminal-early.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      final dispatchFuture = queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 931,
        send: () async {
          dispatchStarted.complete();
          await dispatchGate.future;
        },
      );
      await dispatchStarted.future;

      final job = controller.jobTable.firstWhere((item) => item.id == 931);
      job.state = JobState.done;
      controller.jobTable.refresh();
      expect(queue.recordFor(931)?.status, IosTransferStatus.done);
      expect(await File(staged).exists(), isTrue);

      dispatchGate.complete();
      expect(await dispatchFuture, isTrue);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });

    test('onSessionClosed settles records and respects other live sessions',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('shared-session.bin');
      final first = IosTransferQueue(jobController: controller);
      final second = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 941, totalSize: 4));
      controller.jobTable.add(_transferJob(id: 942, totalSize: 4));
      first.registerJob(
        jobId: 941,
        direction: IosTransferDirection.upload,
        fileName: 'shared-session.bin',
        source: staged,
        target: '/remote/first.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      second.registerJob(
        jobId: 942,
        direction: IosTransferDirection.upload,
        fileName: 'shared-session.bin',
        source: staged,
        target: '/remote/second.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      await first.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 941,
        send: () async {},
      );
      await second.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 942,
        send: () async {},
      );

      first.dispose();
      first.onSessionClosed();
      expect(first.recordFor(941)?.status, IosTransferStatus.inProgress);
      await pumpEventQueue();
      expect(await File(staged).exists(), isTrue);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isTrue);

      second.dispose();
      second.onSessionClosed();
      expect(second.recordFor(942)?.status, IosTransferStatus.inProgress);

      _emitTransferTerminal(controller, 941);
      await pumpEventQueue();
      expect(first.recordFor(941)?.status, IosTransferStatus.cancelled);
      expect(await File(staged).exists(), isTrue);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isTrue);

      _emitTransferTerminal(controller, 942);
      expect(second.recordFor(942)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isFalse);
    });

    test('queue cancel waits for an in-flight restoreAddJob before FFI',
        () async {
      final controller = _RestoreSerialJobController(
        () => _sessionId,
        () => null,
      );
      final queue = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 904, totalSize: 4));
      queue.registerJob(
        jobId: 904,
        direction: IosTransferDirection.upload,
        fileName: 'restore-serial.bin',
        source: '/staged/restore-serial.bin',
        target: '/remote/restore-serial.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );

      final loadFuture = controller.loadLastJob({
        'value': jsonEncode({
          'id': 904,
          'remote': '/remote/restore-serial.bin',
          'to': '/local/restore-serial.bin',
          'show_hidden': false,
          'file_num': 0,
          'is_remote': true,
          'auto_start': true,
        }),
      });
      await controller.addStarted.future;

      final cancelFuture = queue.cancelJobById(904);
      await pumpEventQueue();
      expect(controller.events, ['add:904']);

      controller.addGate.complete();
      await loadFuture;
      await cancelFuture;
      expect(
        controller.events,
        ['add:904', 'add-return:904', 'cancel:904'],
      );
      queue.dispose();
    });

    test('conflict batch cancel waits for in-flight publish and keeps result',
        () async {
      final controller = _controller();
      final job = _transferJob(id: 611, totalSize: 10, finishedSize: 10);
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
        jobId: 611,
        direction: IosTransferDirection.download,
        fileName: 'batch-publish.bin',
        source: '/remote/batch-publish.bin',
        target: '/downloads/batch-publish.bin',
        batchId: 4,
        totalBytes: 10,
        temporaryPath: '/nonexistent/private/batch-publish.bin',
        sessionGeneration: 1,
        rustRound: 1,
      );
      controller.registerTransferConflictBatch([611]);
      job.state = JobState.done;
      controller.jobTable.refresh();
      await publishStarted.future;

      final batchFuture = controller.cancelTransferConflictBatch(611);
      await pumpEventQueue();
      expect(queue.recordFor(611)?.status, IosTransferStatus.inProgress);
      expect(queue.recordFor(611)?.finalizing, isTrue);
      expect(queue.recordFor(611)?.cancelRequested, isTrue);
      expect(cancelled, isEmpty);

      publishResult.complete(
        const IosPublishedFile(
          path: '/downloads/batch-publish.bin',
          identity: _identity,
        ),
      );
      await batchFuture;
      expect(queue.recordFor(611)?.status, IosTransferStatus.done);
      expect(queue.recordFor(611)?.readyPath, '/downloads/batch-publish.bin');
      expect(queue.recordFor(611)?.cancelRequested, isFalse);
      expect(cancelled, isEmpty);
      queue.dispose();
    });

    test(
        'onSessionClosed keeps dispatched staging until the real terminal event',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('closing-dispatched.bin');
      final queue = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 951, totalSize: 4));
      queue.registerJob(
        jobId: 951,
        direction: IosTransferDirection.upload,
        fileName: 'closing-dispatched.bin',
        source: staged,
        target: '/remote/closing-dispatched.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      await queue.dispatchJob(
        sessionGeneration: 1,
        rustRound: 1,
        jobId: 951,
        send: () async {},
      );

      queue.onSessionClosed();
      expect(queue.recordFor(951)?.status, IosTransferStatus.inProgress);
      expect(await File(staged).exists(), isTrue);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isTrue);

      queue.dispose();
      await pumpEventQueue();
      expect(queue.recordFor(951)?.status, IosTransferStatus.inProgress);
      expect(await File(staged).exists(), isTrue);

      _emitTransferTerminal(controller, 951);
      expect(queue.recordFor(951)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isFalse);
    });

    test('onSessionClosed settles a queued task that never entered FFI',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('closing-queued.bin');
      final queue = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 952, totalSize: 4));
      queue.registerJob(
        jobId: 952,
        direction: IosTransferDirection.upload,
        fileName: 'closing-queued.bin',
        source: staged,
        target: '/remote/closing-queued.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );

      queue.onSessionClosed();
      expect(queue.recordFor(952)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isFalse);
      queue.dispose();
    });
  });

  group('Wave 3A round-gated dispatch and cancel ack', () {
    test('rejected dispatch settles immediately and removes upload staging',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('dispatch-rejected.bin');
      final queue = IosTransferQueue(jobController: controller);
      controller.jobTable.add(_transferJob(id: 981, totalSize: 4));
      queue.registerJob(
        jobId: 981,
        direction: IosTransferDirection.upload,
        fileName: 'dispatch-rejected.bin',
        source: staged,
        target: '/remote/dispatch-rejected.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 3,
      );

      final dispatched = await queue.dispatchJobAccepted(
        sessionGeneration: 1,
        rustRound: 3,
        jobId: 981,
        send: () async => false,
      );

      expect(dispatched, isFalse);
      expect(queue.recordFor(981)?.status, IosTransferStatus.cancelled);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isFalse);
      queue.dispose();
    });

    test('job_cancel_ack with matching id and round releases staging',
        () async {
      await _enableStagingDirectories();
      final controller = _controller();
      final staged = await _stageUploadFixture('cancel-ack.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) async {},
      );
      controller.jobTable.add(_transferJob(id: 982, totalSize: 4));
      controller.registerTransferConflictBatch([982]);
      queue.registerJob(
        jobId: 982,
        direction: IosTransferDirection.upload,
        fileName: 'cancel-ack.bin',
        source: staged,
        target: '/remote/cancel-ack.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 4,
      );
      expect(
        await queue.dispatchJob(
          sessionGeneration: 1,
          rustRound: 4,
          jobId: 982,
          send: () async {},
        ),
        isTrue,
      );

      await queue.cancelJobById(982);
      expect(queue.recordFor(982)?.cancelRequested, isTrue);
      expect(await File(staged).exists(), isTrue);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isTrue);

      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '982',
        'round': '3',
      });
      expect(queue.recordFor(982)?.status, IosTransferStatus.inProgress);
      expect(await File(staged).exists(), isTrue);

      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '982',
        'round': '4',
      });
      expect(queue.recordFor(982)?.status, IosTransferStatus.cancelled);
      expect(queue.recordFor(982)?.cancelRequested, isFalse);
      final job = controller.jobTable.firstWhere((item) => item.id == 982);
      expect(job.state, JobState.done);
      expect(job.err, 'cancel');
      expect(controller.transferConflictBatchId(982), isNull);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      expect(IosTransferQueue.isUploadStagingProtected(staged), isFalse);
      queue.dispose();
    });

    test('old-round cancel ack settles job progress after reconnect', () async {
      await _enableStagingDirectories();
      final controller = JobController(
        () => _sessionId,
        () => null,
        currentSessionGeneration: () => 1,
        currentRustRound: () => 5,
      );
      final staged = await _stageUploadFixture('old-round-ack.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) async {},
      );
      controller.jobTable.add(_transferJob(id: 983, totalSize: 4));
      controller.registerTransferConflictBatch([983]);
      queue.registerJob(
        jobId: 983,
        direction: IosTransferDirection.upload,
        fileName: 'old-round-ack.bin',
        source: staged,
        target: '/remote/old-round-ack.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 4,
      );
      expect(
        await queue.dispatchJob(
          sessionGeneration: 1,
          rustRound: 4,
          jobId: 983,
          send: () async {},
        ),
        isTrue,
      );
      await queue.cancelJobById(983);

      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '983',
        'round': '4',
      });

      expect(queue.recordFor(983)?.status, IosTransferStatus.cancelled);
      final job = controller.jobTable.firstWhere((item) => item.id == 983);
      expect(job.state, JobState.done);
      expect(job.err, 'cancel');
      expect(controller.transferConflictBatchId(983), isNull);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      queue.dispose();
    });

    test('closed page keeps ack receiver for protected in-flight jobs',
        () async {
      await _enableStagingDirectories();
      var liveRound = 1;
      final controller = JobController(
        () => _sessionId,
        () => null,
        currentSessionGeneration: () => 1,
        currentRustRound: () => liveRound,
      );
      final staged = await _stageUploadFixture('closed-ack.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) async {},
      );
      controller.jobTable.add(_transferJob(id: 984, totalSize: 4));
      controller.registerTransferConflictBatch([984]);
      queue.registerJob(
        jobId: 984,
        direction: IosTransferDirection.upload,
        fileName: 'closed-ack.bin',
        source: staged,
        target: '/remote/closed-ack.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      expect(
        await queue.dispatchJob(
          sessionGeneration: 1,
          rustRound: 1,
          jobId: 984,
          send: () async {},
        ),
        isTrue,
      );
      await queue.cancelJobById(984);
      expect(queue.recordFor(984)?.cancelRequested, isTrue);

      queue.dispose();
      queue.onSessionClosed();
      expect(queue.recordFor(984)?.status, IosTransferStatus.inProgress);
      expect(await File(staged).exists(), isTrue);
      expect(controller.hasIosTransferCancelInFlight(984), isTrue);

      liveRound = 2;
      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '984',
        'round': '1',
      });

      expect(queue.recordFor(984)?.status, IosTransferStatus.cancelled);
      final job = controller.jobTable.firstWhere((item) => item.id == 984);
      expect(job.state, JobState.done);
      expect(job.err, 'cancel');
      expect(controller.transferConflictBatchId(984), isNull);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      expect(controller.hasIosTransferCancelInFlight(984), isFalse);
    });

    test('closed page defers jobTable clear until the cancel ack settles',
        () async {
      await _enableStagingDirectories();
      var liveRound = 1;
      final controller = JobController(
        () => _sessionId,
        () => null,
        currentSessionGeneration: () => 1,
        currentRustRound: () => liveRound,
      );
      final staged = await _stageUploadFixture('deferred-clear.bin');
      final queue = IosTransferQueue(
        jobController: controller,
        cancelJob: (_) async {},
      );
      controller.jobTable.add(_transferJob(id: 985, totalSize: 4));
      controller.registerTransferConflictBatch([985]);
      queue.registerJob(
        jobId: 985,
        direction: IosTransferDirection.upload,
        fileName: 'deferred-clear.bin',
        source: staged,
        target: '/remote/deferred-clear.bin',
        destination: '/remote',
        batchId: 1,
        totalBytes: 4,
        sessionGeneration: 1,
        rustRound: 1,
      );
      expect(
        await queue.dispatchJob(
          sessionGeneration: 1,
          rustRound: 1,
          jobId: 985,
          send: () async {},
        ),
        isTrue,
      );
      await queue.cancelJobById(985);

      queue.dispose();
      queue.onSessionClosed();
      controller.clearAfterIosTransferSettlement();
      expect(controller.jobTable.any((job) => job.id == 985), isTrue);
      expect(await File(staged).exists(), isTrue);

      liveRound = 2;
      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '985',
        'round': '1',
      });

      expect(queue.recordFor(985)?.status, IosTransferStatus.cancelled);
      expect(controller.jobTable, isEmpty);
      expect(controller.transferConflictBatchId(985), isNull);
      await _waitForFileGone(staged);
      expect(await File(staged).exists(), isFalse);
      expect(controller.hasIosTransferCancelInFlight(985), isFalse);
    });

    test('closed session listener settles unstarted job on exit ack', () async {
      final ffi = _ClosedSessionFFI();
      final controller = ffi.fileModel.jobController;
      final jobId = controller.addTransferJob(
        Entry()
          ..name = 'queued.bin'
          ..path = '/remote/queued.bin'
          ..entryType = 4
          ..size = 4,
        true,
      );
      final coordinator = _AckTestCoordinator(controller, jobId, 4);
      controller.registerIosTransferCancelCoordinator(coordinator);

      // The page has closed and the FFI model is marked closed while the
      // exiting Rust round still emits the ack for the never-started job.
      controller.clearAfterIosTransferSettlement();
      expect(controller.jobTable.any((job) => job.id == jobId), isTrue);
      expect(ffi.closed, isTrue);

      final listener =
          ffi.ffiModel.startEventListener(_sessionId, 'peer', generation: 1);
      await listener({
        'name': 'job_cancel_ack',
        'id': '$jobId',
        'round': '4',
      });

      expect(coordinator.acknowledgedRound, 4);
      expect(controller.hasIosTransferCancelInFlight(jobId), isFalse);
      expect(controller.jobTable, isEmpty);
    });

    test('closed session listener keeps applying job terminal events',
        () async {
      final ffi = _ClosedSessionFFI();
      final controller = ffi.fileModel.jobController;
      final doneId = controller.addTransferJob(
        Entry()
          ..name = 'done.bin'
          ..path = '/remote/done.bin'
          ..entryType = 4
          ..size = 4,
        true,
      );
      final errorId = controller.addTransferJob(
        Entry()
          ..name = 'error.bin'
          ..path = '/remote/error.bin'
          ..entryType = 4
          ..size = 4,
        true,
      );
      final listener =
          ffi.ffiModel.startEventListener(_sessionId, 'peer', generation: 1);

      await listener({
        'name': 'job_done',
        'id': '$doneId',
        'file_num': '0',
      });
      await listener({
        'name': 'job_error',
        'id': '$errorId',
        'err': 'corrupt',
        'file_num': '0',
      });

      expect(
        controller.jobTable.firstWhere((job) => job.id == doneId).state,
        JobState.done,
      );
      expect(
        controller.jobTable.firstWhere((job) => job.id == errorId).state,
        JobState.error,
      );
    });

    test(
        'old session stream settles its coordinator after a new generation starts',
        () async {
      final ffi = _ReusedSessionFFI();
      final fileModel = ffi.fileModel;
      final oldController = fileModel.jobController;
      final oldJobId = oldController.addTransferJob(
        Entry()
          ..name = 'old.bin'
          ..path = '/remote/old.bin'
          ..entryType = 4
          ..size = 4,
        true,
      );
      final oldCoordinator = _AckTestCoordinator(oldController, oldJobId, 4);
      oldController.registerIosTransferCancelCoordinator(oldCoordinator);
      oldController.clearAfterIosTransferSettlement();
      final oldListener = ffi.ffiModel.startEventListener(
        _sessionId,
        'peer',
        generation: 1,
        jobController: oldController,
      );

      // A new session starts on the same FFI and FileModel: the production
      // new-session path binds a fresh JobController for the new generation.
      ffi.sessionGeneration = 2;
      fileModel.beginNewSession();
      expect(identical(ffi.fileModel, fileModel), isTrue);
      expect(identical(fileModel.jobController, oldController), isFalse);
      expect(identical(fileModel.localController.jobController, oldController),
          isFalse);
      expect(identical(fileModel.remoteController.jobController, oldController),
          isFalse);
      final newController = fileModel.jobController;
      expect(identical(fileModel.localController.jobController, newController),
          isTrue);
      expect(identical(fileModel.remoteController.jobController, newController),
          isTrue);
      final newJobId = newController.addTransferJob(
        Entry()
          ..name = 'new.bin'
          ..path = '/remote/new.bin'
          ..entryType = 4
          ..size = 4,
        true,
      );

      // The old stream delivers the exit ACK after the new generation exists.
      await oldListener({
        'name': 'job_cancel_ack',
        'id': '$oldJobId',
        'round': '4',
      });

      expect(oldCoordinator.acknowledgedRound, 4);
      expect(oldController.jobTable, isEmpty);
      expect(newController.jobTable.map((job) => job.id), [newJobId]);
      expect(
        newController.jobTable.first.state,
        JobState.inProgress,
        reason: 'the old stream must not settle the new session JobController',
      );
    });
  });

  test('download directory staging validates empty dir paths and degrades',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_staging_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final staging = Directory(p.join(root.path, 'staging'));
    await staging.create(recursive: true);

    final prepared = await prepareIosDownloadStagingDirectories(
      sourceRoot: '/remote/photos',
      sourceIsWindows: false,
      stagingRoot: staging.path,
      emptyDirectoryPaths: const <String>[
        '/remote/photos/empty',
        '/remote/photos/2026/空目录',
        '/remote/photos',
        '/etc/passwd',
        '/remote/photos/../escape',
        '',
        r'D:\photos\empty',
      ],
    );
    expect(prepared.createdCount, 2);
    expect(
      await Directory(p.join(staging.path, 'empty')).exists(),
      isTrue,
    );
    expect(
      await Directory(p.join(staging.path, '2026', '空目录')).exists(),
      isTrue,
    );
    expect(prepared.rejected.length, 4);
    expect(prepared.warning, contains('已拒收'));
    expect(
      await Directory(p.join(root.path, 'escape')).exists(),
      isFalse,
    );

    final degraded = await readAndPrepareIosDownloadDirectories(
      sourceRoot: '/remote/photos',
      sourceIsWindows: false,
      stagingRoot: staging.path,
      readEmptyDirs: () async =>
          throw StateError('remote does not support empty dirs'),
    );
    expect(degraded.degraded, isTrue);
    expect(degraded.createdCount, 0);
    expect(degraded.warning, contains('空目录可能缺失'));
    expect(degraded.warning, contains('remote does not support empty dirs'));
  });

  test('same-name directory publication is exclusive and preserves existing',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_publish_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(
      p.join(documents.path, 'RustDeskDownloads'),
    );
    final existing = Directory(p.join(downloads.path, 'Photos'));
    await existing.create(recursive: true);
    final existingMarker = File(p.join(existing.path, 'marker.txt'));
    await existingMarker.writeAsString('keep');
    final firstStage = Directory(
      p.join(root.path, 'staging', 'job1', 'Photos'),
    );
    final secondStage = Directory(
      p.join(root.path, 'staging', 'job2', 'Photos'),
    );
    await firstStage.create(recursive: true);
    await secondStage.create(recursive: true);
    await File(p.join(firstStage.path, 'first.txt')).writeAsString('first');
    await File(p.join(secondStage.path, 'second.txt')).writeAsString('second');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return documents.path;
      }
      return null;
    });
    final publishedNames = <String>[];
    IosTransferStorage.setExclusiveDirectoryPublisherForTesting(
      (
        stagedPath,
        baseName, {
        required int expectedFileCount,
        required int expectedTotalSize,
      }) async {
        for (var index = 0; index < 1000; index++) {
          final candidate = index == 0 ? baseName : '$baseName ($index)';
          final destination = Directory(p.join(downloads.path, candidate));
          if (await destination.exists()) continue;
          await Directory(stagedPath).rename(destination.path);
          publishedNames.add(candidate);
          return IosPublishedFile(
            path: destination.path,
            identity: _identity,
          );
        }
        throw const IosExclusivePublishException(
          'too_many_conflicts',
          'too many conflicts',
        );
      },
    );
    try {
      final results = await Future.wait([
        IosTransferStorage.publishDownloadedDirectory(
          firstStage.path,
          'Photos',
          expectedFileCount: 1,
          expectedTotalSize: 5,
        ),
        IosTransferStorage.publishDownloadedDirectory(
          secondStage.path,
          'Photos',
          expectedFileCount: 1,
          expectedTotalSize: 6,
        ),
      ]);

      expect(results.map((result) => result.path).toSet().length, 2);
      expect(publishedNames.toSet(), <String>{'Photos (1)', 'Photos (2)'});
      expect(await existingMarker.readAsString(), 'keep');
      expect(
        results.any(
          (result) => p.basename(result.path) == 'Photos (1)',
        ),
        isTrue,
      );
      expect(
        results.any(
          (result) => p.basename(result.path) == 'Photos (2)',
        ),
        isTrue,
      );
      final firstPublished = results
          .firstWhere((result) => p.basename(result.path) == 'Photos (1)');
      final secondPublished = results
          .firstWhere((result) => p.basename(result.path) == 'Photos (2)');
      expect(
        await File(p.join(firstPublished.path, 'first.txt')).readAsString(),
        'first',
      );
      expect(
        await File(p.join(secondPublished.path, 'second.txt')).readAsString(),
        'second',
      );
    } finally {
      IosTransferStorage.setExclusiveDirectoryPublisherForTesting(null);
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('directory failure and cancellation leave public directories untouched',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_no_delete_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final documents = Directory(p.join(root.path, 'documents'));
    final support = Directory(p.join(root.path, 'support'));
    final downloads = Directory(
      p.join(documents.path, 'RustDeskDownloads'),
    );
    final existing = Directory(p.join(downloads.path, 'Photos'));
    await existing.create(recursive: true);
    final marker = File(p.join(existing.path, 'marker.txt'));
    await marker.writeAsString('keep');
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
    final job = _transferJob(id: 32, totalSize: 1, finishedSize: 1)
      ..fileCount = 1
      ..hasTransferEstimate = true;
    controller.jobTable.add(job);
    final queue = IosTransferQueue(
      jobController: controller,
      publishDirectoryDownload: (
        _,
        __, {
        required int expectedFileCount,
        required int expectedTotalSize,
      }) async {
        throw const IosExclusivePublishException(
          'post_publish_identity_mismatch',
          'public directory changed',
          details: {'published': true, 'recoverable': true},
        );
      },
    );
    final staged = await IosTransferStorage.prepareDownload(
      32,
      'Photos',
      isDirectory: true,
    );
    await File(p.join(staged.temporaryPath, 'partial.txt')).writeAsString('x');
    queue.registerJob(
      jobId: 32,
      direction: IosTransferDirection.download,
      fileName: 'Photos',
      source: '/remote/Photos',
      target: staged.targetPath,
      batchId: 1,
      temporaryPath: staged.temporaryPath,
      isDirectory: true,
    );
    try {
      job.state = JobState.done;
      controller.jobTable.refresh();
      for (var i = 0;
          i < 20 && queue.recordFor(32)?.status != IosTransferStatus.failed;
          i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(queue.recordFor(32)?.status, IosTransferStatus.failed);
      expect(queue.recordFor(32)?.readyPath, isNull);
      expect(await marker.readAsString(), 'keep');

      final cancelQueue = IosTransferQueue(
        jobController: _controller(),
        cancelJob: (_) async {},
      );
      cancelQueue.registerJob(
        jobId: 33,
        direction: IosTransferDirection.download,
        fileName: 'Photos',
        source: '/remote/Photos',
        target: p.join(downloads.path, 'Photos'),
        batchId: 2,
        temporaryPath: staged.temporaryPath,
        isDirectory: true,
      );
      await cancelQueue.cancelJobById(33);
      expect(await marker.readAsString(), 'keep');
      cancelQueue.dispose();
    } finally {
      queue.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    }
  });

  test('directory upload preparation reports partial creation and skips links',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_upload_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final mixed = Directory(p.join(root.path, 'mixed'));
    final nestedEmpty = Directory(p.join(mixed.path, 'nested', 'empty'));
    final directEmpty = Directory(p.join(mixed.path, 'empty'));
    await nestedEmpty.create(recursive: true);
    await directEmpty.create(recursive: true);
    await File(p.join(mixed.path, 'nested', 'file.txt')).writeAsString('data');
    await Link(p.join(mixed.path, 'linked')).create(directEmpty.path);

    final requested = <String>[];
    final preparation = await prepareIosUploadEmptyDirectories(
      localRootPath: mixed.path,
      destinationDirectoryPath: '/remote/destination',
      directoryName: 'mixed',
      remoteIsWindows: false,
      includeHidden: true,
      createDirectory: (remotePath) async {
        requested.add(remotePath);
        if (remotePath == '/remote/destination/mixed') {
          throw StateError('empty dir create failed');
        }
      },
      canContinue: () => true,
    );
    expect(preparation.skippedSymlinks, contains('linked'));
    expect(
      requested,
      isNot(contains('/remote/destination/mixed/linked')),
    );
    expect(requested.first, '/remote/destination/mixed');
    expect(requested, hasLength(1));
    expect(preparation.partial, isTrue);
    expect(preparation.confirmedCount, 0);
    expect(preparation.failedCount, 1);
    expect(preparation.stoppedAfterFailure, isTrue);
    expect(
      preparation.notSubmittedCount,
      preparation.totalCount - 1,
    );
    expect(preparation.errorSummary, contains('部分目录未能创建'));
    expect(preparation.errorSummary, contains('已确认创建 0/'));
    expect(preparation.errorSummary, contains('已停止后续目录创建'));
    expect(preparation.errorSummary, contains('empty dir create failed'));

    var checks = 0;
    final revoked = await prepareIosUploadEmptyDirectories(
      localRootPath: mixed.path,
      destinationDirectoryPath: '/remote/destination',
      directoryName: 'mixed',
      remoteIsWindows: false,
      includeHidden: true,
      createDirectory: (_) async {},
      canContinue: () => ++checks <= 2,
    );
    expect(revoked.stoppedEarly, isTrue);
    expect(revoked.canProceed, isFalse);
    expect(revoked.errorSummary, contains('权限已撤销或会话已变更'));
    expect(revoked.warning, isNot(contains('成功')));
  });

  test('directory publish locks cover numbered duplicate directory names', () {
    final operations = IosManagedFileOperations.shared;
    for (final desired in <String>[
      '/downloads/Photos',
      '/downloads/trip.2026',
    ]) {
      final publish = operations.beginPublish(desired, isDirectory: true);
      expect(publish, isNotNull);
      expect(operations.beginDelete('$desired (1)'), isNull);
      expect(operations.beginDelete('$desired (12)'), isNull);
      publish!.release();

      final deleteCandidate = operations.beginDelete('$desired (1)');
      expect(deleteCandidate, isNotNull);
      expect(operations.beginPublish(desired, isDirectory: true), isNull);
      deleteCandidate!.release();
      final republish = operations.beginPublish(desired, isDirectory: true);
      expect(republish, isNotNull);
      republish!.release();
    }
  });

  test('file publish locks do not cover directory-style numbered names', () {
    final operations = IosManagedFileOperations.shared;
    final publish = operations.beginPublish('/downloads/report.txt');
    expect(publish, isNotNull);
    try {
      expect(operations.beginDelete('/downloads/report.txt'), isNull);
      expect(operations.beginDelete('/downloads/report (1).txt'), isNull);
      expect(operations.beginPublish('/downloads/report (2).txt'), isNull);

      final numberedDirectoryStyle =
          operations.beginDelete('/downloads/report.txt (1)');
      expect(numberedDirectoryStyle, isNotNull);
      numberedDirectoryStyle!.release();

      final preview = operations.beginFileOperation(
        '/downloads/report.txt (1)',
        IosManagedFileOperationKind.preview,
      );
      expect(preview, isNotNull);
      preview!.release();
    } finally {
      publish!.release();
    }
  });

  test('directory publish does not cover file-style numbered names', () {
    final operations = IosManagedFileOperations.shared;
    final publish = operations.beginPublish(
      '/downloads/trip.2026',
      isDirectory: true,
    );
    expect(publish, isNotNull);
    try {
      final fileStyle = operations.beginDelete('/downloads/trip (1).2026');
      expect(fileStyle, isNotNull);
      fileStyle!.release();

      expect(operations.beginDelete('/downloads/trip.2026 (1)'), isNull);
    } finally {
      publish!.release();
    }
  });

  test('iOS directory download entry types reject DirLink', () {
    expect(isIosDownloadableEntryType(iosFileEntryTypeDirectory), isTrue);
    expect(isIosDownloadableEntryType(iosFileEntryTypeFile), isTrue);
    expect(isIosDownloadableEntryType(iosFileEntryTypeDirectoryLink), isFalse);
    expect(
      isIosFileDirectoryLinkEntryType(iosFileEntryTypeDirectoryLink),
      isTrue,
    );
  });

  test('download staging uses injectable safe directory operations', () async {
    await _enableStagingDirectories();
    final prepared = <String>[];
    final discarded = <String>[];
    IosTransferStorage.setDownloadStagingOperationsForTesting(
      prepare: (path) async => prepared.add(path),
      discard: (path) async => discarded.add(path),
    );
    addTearDown(
      () => IosTransferStorage.setDownloadStagingOperationsForTesting(),
    );

    final destination = await IosTransferStorage.prepareDownload(
      600,
      'Photos',
      isDirectory: true,
    );
    expect(prepared, hasLength(2));
    expect(prepared.last, endsWith('${p.separator}Photos'));
    await IosTransferStorage.discardDownloadStaging(
      destination.temporaryPath,
    );
    expect(discarded, <String>[p.normalize(destination.temporaryPath)]);
  });

  test('sessionCreateDir waits for job_done, job_error and timeout', () async {
    final controller = _controller();
    final confirmed = controller.createIosRemoteDirectory(
      '/remote/confirmed',
      send: (actId) async {
        scheduleMicrotask(() {
          controller.jobDone({'name': 'job_done', 'id': '$actId'});
        });
      },
    );
    await expectLater(confirmed, completes);

    final failed = controller.createIosRemoteDirectory(
      '/remote/denied',
      send: (actId) async {
        scheduleMicrotask(() {
          controller.jobError({
            'name': 'job_error',
            'id': '$actId',
            'err': 'Permission denied',
          });
        });
      },
    );
    await expectLater(
      failed,
      throwsA(
        isA<IosDirectoryCreateException>().having(
          (error) => error.message,
          'message',
          contains('Permission denied'),
        ),
      ),
    );

    final timedOut = controller.createIosRemoteDirectory(
      '/remote/unconfirmed',
      timeout: const Duration(milliseconds: 20),
      send: (_) async {},
    );
    await expectLater(
      timedOut,
      throwsA(
        isA<IosDirectoryCreateException>()
            .having((error) => error.timedOut, 'timedOut', isTrue)
            .having(
              (error) => error.message,
              'message',
              contains('未确认'),
            ),
      ),
    );
  });

  test('sessionCreateDir timeout is not blocked by a hanging submission',
      () async {
    final controller = _controller();
    final submission = Completer<void>();
    final watch = Stopwatch()..start();
    await expectLater(
      controller.createIosRemoteDirectory(
        '/remote/hanging',
        timeout: const Duration(milliseconds: 20),
        send: (_) => submission.future,
      ),
      throwsA(
        isA<IosDirectoryCreateException>()
            .having((error) => error.timedOut, 'timedOut', isTrue),
      ),
    );
    expect(watch.elapsedMilliseconds, lessThan(1000));
    submission.completeError(StateError('late submission failure'));
    await pumpEventQueue();
    expect(controller.jobTable, isEmpty);
  });

  test('directory creation stops on revocation and reports every count',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_revoke_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    await Directory(p.join(root.path, 'empty-a')).create(recursive: true);
    await Directory(p.join(root.path, 'empty-b')).create(recursive: true);
    var canContinue = true;
    final requested = <String>[];
    final preparation = await prepareIosUploadEmptyDirectories(
      localRootPath: root.path,
      destinationDirectoryPath: '/remote/photos',
      directoryName: 'root',
      remoteIsWindows: false,
      includeHidden: true,
      createDirectory: (remotePath) async {
        requested.add(remotePath);
        canContinue = false;
        throw StateError('in-flight request failed after revocation');
      },
      canContinue: () => canContinue,
    );
    expect(requested, hasLength(1));
    expect(preparation.totalCount, 3);
    expect(preparation.confirmedCount, 0);
    expect(preparation.failedCount, 1);
    expect(preparation.timeoutCount, 0);
    expect(preparation.notSubmittedCount, 2);
    expect(preparation.stoppedEarly, isTrue);
    expect(preparation.stoppedAfterFailure, isTrue);
    expect(preparation.canProceed, isFalse);
    final summary = preparation.errorSummary;
    expect(summary, contains('权限已撤销或会话已变更'));
    expect(summary, contains('已确认创建 0/3 个目录'));
    expect(summary, contains('1 个失败'));
    expect(summary, contains('0 个超时未确认'));
    expect(summary, contains('2 个未提交'));
  });

  test('directory creation job_error reports partial results and stops',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_error_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    await Directory(p.join(root.path, 'empty-a')).create(recursive: true);
    await Directory(p.join(root.path, 'empty-b')).create(recursive: true);
    final controller = _controller();
    final requested = <String>[];
    final preparation = await prepareIosUploadEmptyDirectories(
      localRootPath: root.path,
      destinationDirectoryPath: '/remote/photos',
      directoryName: 'root',
      remoteIsWindows: false,
      includeHidden: true,
      createDirectory: (remotePath) async {
        requested.add(remotePath);
        await controller.createIosRemoteDirectory(
          remotePath,
          send: (actId) async {
            scheduleMicrotask(() {
              controller.jobError({
                'name': 'job_error',
                'id': '$actId',
                'err': 'Permission denied',
              });
            });
          },
        );
      },
      canContinue: () => true,
    );
    expect(requested, hasLength(1));
    expect(preparation.confirmedCount, 0);
    expect(preparation.failedCount, 1);
    expect(preparation.stoppedAfterFailure, isTrue);
    expect(preparation.notSubmittedCount, preparation.totalCount - 1);
    expect(preparation.errorSummary, contains('已确认创建 0/'));
    expect(preparation.errorSummary, contains('已停止后续目录创建'));
    expect(preparation.errorSummary, contains('Permission denied'));
  });

  test('upload empty directory enumeration uses includeHidden consistently',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_hidden_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final visible = Directory(p.join(root.path, 'visible'));
    await visible.create(recursive: true);
    await File(p.join(visible.path, '.keep')).writeAsString('');
    await Directory(p.join(root.path, '.hidden')).create(recursive: true);

    final withoutHidden = <String>[];
    await prepareIosUploadEmptyDirectories(
      localRootPath: root.path,
      destinationDirectoryPath: '/remote/destination',
      directoryName: 'root',
      remoteIsWindows: false,
      includeHidden: false,
      createDirectory: (remotePath) async => withoutHidden.add(remotePath),
      canContinue: () => true,
    );
    expect(withoutHidden, contains('/remote/destination/root/visible'));
    expect(withoutHidden, isNot(contains('/remote/destination/root/.hidden')));

    final withHidden = <String>[];
    await prepareIosUploadEmptyDirectories(
      localRootPath: root.path,
      destinationDirectoryPath: '/remote/destination',
      directoryName: 'root',
      remoteIsWindows: false,
      includeHidden: true,
      createDirectory: (remotePath) async => withHidden.add(remotePath),
      canContinue: () => true,
    );
    expect(withHidden, isNot(contains('/remote/destination/root/visible')));
    expect(withHidden, contains('/remote/destination/root/.hidden'));
  });

  test('directory publication rejects mismatched file count and size',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_count_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final staged = Directory(p.join(root.path, 'Photos'));
    await staged.create(recursive: true);
    await File(p.join(staged.path, 'one.txt')).writeAsString('x');
    final controller = _controller();
    final job = _transferJob(id: 501, totalSize: 1, finishedSize: 1)
      ..fileCount = 2
      ..hasTransferEstimate = true;
    controller.jobTable.add(job);
    var published = false;
    final queue = IosTransferQueue(
      jobController: controller,
      publishDirectoryDownload: (
        temporaryPath,
        name, {
        required int expectedFileCount,
        required int expectedTotalSize,
      }) async {
        published = true;
        return IosPublishedFile(
          path: p.join(root.path, name),
          identity: _identity,
        );
      },
    );
    queue.registerJob(
      jobId: 501,
      direction: IosTransferDirection.download,
      fileName: 'Photos',
      source: '/remote/Photos',
      target: p.join(root.path, 'out', 'Photos'),
      batchId: 1,
      temporaryPath: staged.path,
      isDirectory: true,
    );
    job.state = JobState.done;
    controller.jobTable.refresh();
    for (var i = 0;
        i < 50 && queue.recordFor(501)?.status == IosTransferStatus.inProgress;
        i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(queue.recordFor(501)?.status, IosTransferStatus.failed);
    expect(queue.recordFor(501)?.error, contains('file count'));
    expect(published, isFalse);

    final sizeController = _controller();
    final sizeJob = _transferJob(id: 502, totalSize: 1, finishedSize: 1)
      ..fileCount = 1
      ..hasTransferEstimate = true;
    sizeController.jobTable.add(sizeJob);
    final sizeQueue = IosTransferQueue(
      jobController: sizeController,
      publishDirectoryDownload: (
        temporaryPath,
        name, {
        required int expectedFileCount,
        required int expectedTotalSize,
      }) async {
        published = true;
        return IosPublishedFile(
          path: p.join(root.path, name),
          identity: _identity,
        );
      },
    );
    sizeJob.totalSize = 99;
    sizeQueue.registerJob(
      jobId: 502,
      direction: IosTransferDirection.download,
      fileName: 'Photos',
      source: '/remote/Photos',
      target: p.join(root.path, 'out', 'Photos'),
      batchId: 2,
      temporaryPath: staged.path,
      isDirectory: true,
    );
    sizeJob.state = JobState.done;
    sizeController.jobTable.refresh();
    for (var i = 0;
        i < 50 &&
            sizeQueue.recordFor(502)?.status == IosTransferStatus.inProgress;
        i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(sizeQueue.recordFor(502)?.status, IosTransferStatus.failed);
    expect(sizeQueue.recordFor(502)?.error, contains('size'));
    expect(published, isFalse);
    queue.dispose();
    sizeQueue.dispose();
  });

  test('directory publication rejects missing file count or total size',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_missing_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final staged = Directory(p.join(root.path, 'Photos'));
    await staged.create(recursive: true);
    await File(p.join(staged.path, 'one.txt')).writeAsString('x');

    Future<void> publishAndExpectFailure({
      required int jobId,
      required int? expectedFileCount,
      required int? expectedTotalBytes,
    }) async {
      final controller = _controller();
      final job = _transferJob(id: jobId, totalSize: 1, finishedSize: 1);
      controller.jobTable.add(job);
      var published = false;
      final queue = IosTransferQueue(
        jobController: controller,
        publishDirectoryDownload: (
          temporaryPath,
          name, {
          required int expectedFileCount,
          required int expectedTotalSize,
        }) async {
          published = true;
          return IosPublishedFile(
            path: p.join(root.path, name),
            identity: _identity,
          );
        },
      );
      queue.registerJob(
        jobId: jobId,
        direction: IosTransferDirection.download,
        fileName: 'Photos',
        source: '/remote/Photos',
        target: p.join(root.path, 'out', '$jobId'),
        batchId: jobId,
        temporaryPath: staged.path,
        isDirectory: true,
        expectedFileCount: expectedFileCount,
        expectedTotalBytes: expectedTotalBytes,
      );
      job.state = JobState.done;
      controller.jobTable.refresh();
      for (var i = 0;
          i < 50 &&
              queue.recordFor(jobId)?.status == IosTransferStatus.inProgress;
          i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(queue.recordFor(jobId)?.status, IosTransferStatus.failed);
      expect(queue.recordFor(jobId)?.error, contains('statistics'));
      expect(published, isFalse);
      queue.dispose();
    }

    await publishAndExpectFailure(
      jobId: 511,
      expectedFileCount: null,
      expectedTotalBytes: 1,
    );
    await publishAndExpectFailure(
      jobId: 512,
      expectedFileCount: 1,
      expectedTotalBytes: null,
    );
  });

  test('directory publication accepts zero-byte files and empty directories',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_dir_zero_');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final zeroDir = Directory(p.join(root.path, 'zero'));
    await zeroDir.create(recursive: true);
    await File(p.join(zeroDir.path, 'empty.bin')).writeAsString('');
    final emptyDir = Directory(p.join(root.path, 'empty'));
    await emptyDir.create(recursive: true);

    Future<void> publishAndExpectDone({
      required int jobId,
      required Directory staged,
      required int fileCount,
      required int totalBytes,
    }) async {
      final controller = _controller();
      final job = _transferJob(
        id: jobId,
        totalSize: totalBytes,
        finishedSize: totalBytes,
      )
        ..fileCount = fileCount
        ..hasTransferEstimate = true;
      controller.jobTable.add(job);
      var published = false;
      var receivedFileCount = -1;
      var receivedTotalSize = -1;
      final queue = IosTransferQueue(
        jobController: controller,
        publishDirectoryDownload: (
          temporaryPath,
          name, {
          required int expectedFileCount,
          required int expectedTotalSize,
        }) async {
          published = true;
          receivedFileCount = expectedFileCount;
          receivedTotalSize = expectedTotalSize;
          return IosPublishedFile(
            path: p.join(root.path, 'published-$jobId', name),
            identity: _identity,
          );
        },
      );
      queue.registerJob(
        jobId: jobId,
        direction: IosTransferDirection.download,
        fileName: staged.path.split(p.separator).last,
        source: '/remote/${staged.path}',
        target: p.join(root.path, 'out', '$jobId'),
        batchId: jobId,
        temporaryPath: staged.path,
        isDirectory: true,
      );
      job.state = JobState.done;
      controller.jobTable.refresh();
      for (var i = 0;
          i < 50 &&
              queue.recordFor(jobId)?.status == IosTransferStatus.inProgress;
          i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(queue.recordFor(jobId)?.status, IosTransferStatus.done);
      expect(published, isTrue);
      expect(receivedFileCount, fileCount);
      expect(receivedTotalSize, totalBytes);
      queue.dispose();
    }

    await publishAndExpectDone(
      jobId: 503,
      staged: zeroDir,
      fileCount: 1,
      totalBytes: 0,
    );
    await publishAndExpectDone(
      jobId: 504,
      staged: emptyDir,
      fileCount: 0,
      totalBytes: 0,
    );
  });
}
