import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/mobile/widgets/ios_transfer_queue.dart';
import 'package:flutter_hbb/models/file_model.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

    try {
      final committed = await IosTransferStorage.commitDownloadedFile(
        staged.path,
        'wallpaper.png',
      );

      expect(p.basename(committed), 'wallpaper (1).png');
      expect(await existing.readAsString(), 'user-data');
      expect(await File(committed).readAsString(), 'downloaded-data');
      expect(await staged.exists(), isFalse);
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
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
}
