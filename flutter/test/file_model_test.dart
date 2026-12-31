import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/ios_directory_paths.dart';
import 'package:flutter_hbb/models/ios_download_jobs.dart';
import 'package:flutter_hbb/models/ios_managed_paths.dart';
import 'package:flutter_hbb/models/ios_managed_refresh.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

final _sessionId = UuidValue('00000000-0000-0000-0000-000000000000');

class _FakeFFI implements FFI {
  @override
  String id = 'test-peer';
  @override
  UuidValue get sessionId => _sessionId;
  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FileController _createController(
  FileFetcher fileFetcher, {
  bool iosSorting = false,
}) {
  final ffi = _FakeFFI();
  return FileController(
    isLocal: false,
    getSessionID: () => _sessionId,
    rootState: WeakReference(ffi),
    jobController: JobController(() => _sessionId, () => null),
    fileFetcher: fileFetcher,
    iosSorting: iosSorting,
    getOtherSideDirectoryData: () =>
        DirectoryData(FileDirectory(), DirectoryOptions()),
  );
}

FileDirectory _directory(String path) => FileDirectory()..path = path;

String _directoryJson(String path) => jsonEncode({
      'id': 0,
      'path': path,
      'entries': <Object>[],
    });

String _sortableDirectoryJson(String path) => jsonEncode({
      'id': 0,
      'path': path,
      'entries': [
        {
          'entry_type': 4,
          'modified_time': 10,
          'name': 'old.txt',
          'size': 1,
        },
        {
          'entry_type': 4,
          'modified_time': 30,
          'name': 'new.txt',
          'size': 1,
        },
        {
          'entry_type': 4,
          'modified_time': 0,
          'name': 'missing.txt',
          'size': 1,
        },
        {
          'entry_type': 0,
          'modified_time': 50,
          'name': 'folder',
          'size': 0,
        },
      ],
    });

class _SentRead {
  final String path;
  final bool includeHidden;

  const _SentRead(this.path, this.includeHidden);
}

class _RestoreRecordingJobController extends JobController {
  _RestoreRecordingJobController(
    super.getSessionID,
    super.getDialogManager,
    this.onRestoreAddJob,
  );

  final Future<void> Function(int actId) onRestoreAddJob;
  final added = <int>[];
  final resumed = <int>[];
  final cancelled = <int>[];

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
    await onRestoreAddJob(actId);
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
}

class _RestoreSerialJobController extends JobController {
  _RestoreSerialJobController(
    super.getSessionID,
    super.getDialogManager, {
    super.currentSessionGeneration,
    super.currentRustRound,
  });

  final events = <String>[];
  final added = <int>[];
  final resumed = <int>[];
  Completer<void>? addStarted;
  Completer<void>? addGate;
  Completer<void>? cancelStarted;
  Completer<void>? cancelGate;

  @override
  Future<void> sendRestoreAddJob({
    required bool isRemote,
    required bool includeHidden,
    required int actId,
    required String path,
    required String to,
    required int fileNum,
  }) async {
    added.add(actId);
    events.add('add-start:$actId');
    if (addStarted != null && !addStarted!.isCompleted) {
      addStarted!.complete();
    }
    final gate = addGate;
    if (gate != null) await gate.future;
    events.add('add-end:$actId');
  }

  @override
  Future<void> sendRestoreResumeJob({
    required int actId,
    required bool isRemote,
  }) async {
    resumed.add(actId);
    events.add('resume:$actId');
  }

  @override
  Future<void> sendSessionCancelJob({required int actId}) async {
    events.add('cancel-start:$actId');
    if (cancelStarted != null && !cancelStarted!.isCompleted) {
      cancelStarted!.complete();
    }
    final gate = cancelGate;
    if (gate != null) await gate.future;
    events.add('cancel:$actId');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a fast remote response is matched after registration', () async {
    late final FileFetcher fileFetcher;
    fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, path, __) {
        fileFetcher.tryCompleteTask(_directoryJson(path), 'false');
        return Future<void>.value();
      },
    );
    final directory = await fileFetcher.fetchDirectory('/fast', false, false);
    expect(directory.path, '/fast');
  });

  test('a send failure fails and removes its registered task', () async {
    final failure = StateError('send failed');
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, __, ___) => Future<void>.error(failure),
    );
    await expectLater(
      fileFetcher.fetchDirectory('/failed', false, false),
      throwsA(same(failure)),
    );
    expect(fileFetcher.hasPendingRemoteRead('/failed'), isFalse);
  });

  test('a resolved Home path completes the sole empty-path request', () async {
    final sent = <_SentRead>[];
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, path, includeHidden) async {
        sent.add(_SentRead(path, includeHidden));
      },
    );
    final controller = _createController(fileFetcher);
    controller.directory.value = _directory('/initial');

    final home = controller.openDirectory('');
    await Future<void>.delayed(Duration.zero);
    final response = _directoryJson('/home/user');
    controller.initDirAndHome({'value': response});
    expect(controller.homePath, '/home/user');
    expect(controller.directory.value.path, '/initial');
    fileFetcher.tryCompleteTask(response, 'false');
    expect(await home, isTrue);
    expect(controller.directory.value.path, '/home/user');
    expect(sent.single.path, isEmpty);
  });

  test('an automatic response initializes Home without a pending request', () {
    final controller = _createController(FileFetcher(() => _sessionId));

    controller.initDirAndHome({'value': _directoryJson('/home/user')});

    expect(controller.homePath, '/home/user');
    expect(controller.directory.value.path, '/home/user');
  });

  test('an exact path response is not taken by a pending Home request',
      () async {
    final sent = <_SentRead>[];
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, path, includeHidden) async {
        sent.add(_SentRead(path, includeHidden));
      },
    );
    final home = fileFetcher.fetchDirectory('', false, false);
    final regular = fileFetcher.fetchDirectory('/regular', false, false);
    await Future<void>.delayed(Duration.zero);
    var homeCompleted = false;
    home.then<void>((_) => homeCompleted = true);

    fileFetcher.tryCompleteTask(_directoryJson('/unmatched'), 'false');
    await Future<void>.delayed(Duration.zero);
    expect(homeCompleted, isFalse);

    fileFetcher.tryCompleteTask(_directoryJson('/regular'), 'false');
    expect((await regular).path, '/regular');
    await Future<void>.delayed(Duration.zero);
    expect(homeCompleted, isFalse);

    fileFetcher.tryCompleteTask(_directoryJson('/home/user'), 'false');
    expect((await home).path, '/home/user');
    expect(sent.map((request) => request.path), ['', '/regular']);
  });

  test('a read error completes the sole pending request', () async {
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, __, ___) async {},
    );
    final request = fileFetcher.fetchDirectory('/denied', false, false);
    await Future<void>.delayed(Duration.zero);
    final expectation = expectLater(request, throwsA('permission denied'));

    fileFetcher.tryCompleteRemoteTaskWithError('permission denied');

    await expectation;
    expect(fileFetcher.hasPendingRemoteRead('/denied'), isFalse);
  });

  test('same-path requests share the pending read', () async {
    final sent = <_SentRead>[];
    late final FileFetcher fileFetcher;
    fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, path, includeHidden) async {
        sent.add(_SentRead(path, includeHidden));
      },
    );
    final controller = _createController(fileFetcher);
    controller.directory.value = _directory('/initial');

    final first = controller.openDirectory('/same');
    final waiting = controller.openDirectory('/same');

    await Future<void>.delayed(Duration.zero);
    expect(sent.map((request) => request.path), ['/same']);
    fileFetcher.tryCompleteTask(_directoryJson('/same'), 'false');
    expect(await first, isTrue);
    await Future<void>.delayed(Duration.zero);

    expect(sent.map((request) => request.path), ['/same']);
    expect(await waiting, isTrue);
    expect(controller.directory.value.path, '/same');
  });

  test('same-path requests with different hidden options are serialized',
      () async {
    final sent = <_SentRead>[];
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, path, includeHidden) async {
        sent.add(_SentRead(path, includeHidden));
      },
    );

    final first = fileFetcher.fetchDirectory('/same', false, false);
    final second = fileFetcher.fetchDirectory('/same', false, true);

    await Future<void>.delayed(Duration.zero);
    expect(sent.map((request) => request.includeHidden), [false]);

    fileFetcher.tryCompleteTask(_directoryJson('/same'), 'false');
    expect((await first).path, '/same');
    await Future<void>.delayed(Duration.zero);
    expect(sent.map((request) => request.includeHidden), [false, true]);

    fileFetcher.tryCompleteTask(_directoryJson('/same'), 'false');
    expect((await second).path, '/same');
  });

  test('session invalidation cancels active and waiting reads', () async {
    final sent = <_SentRead>[];
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, path, includeHidden) async {
        sent.add(_SentRead(path, includeHidden));
      },
    );
    final first = fileFetcher.fetchDirectory('/same', false, false);
    final waiting = fileFetcher.fetchDirectory('/same', false, true);
    await Future<void>.delayed(Duration.zero);
    final firstError = expectLater(first, throwsA(isA<StateError>()));
    final waitingError = expectLater(waiting, throwsA(isA<StateError>()));

    fileFetcher.beginRemoteSession();

    await firstError;
    await Future<void>.delayed(Duration.zero);
    expect(sent.map((request) => request.includeHidden), [false]);
    await waitingError;
    expect(fileFetcher.hasPendingRemoteRead('/same'), isFalse);
    final replacement = fileFetcher.fetchDirectory('/same', false, true);
    await Future<void>.delayed(Duration.zero);
    expect(sent.map((request) => request.includeHidden), [false, true]);
    fileFetcher.tryCompleteTask(_directoryJson('/same'), 'false');
    expect((await replacement).path, '/same');
  });

  test('a late dispatch failure cannot remove a replacement task', () async {
    final dispatches = <Completer<void>>[];
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, __, ___) {
        final dispatch = Completer<void>();
        dispatches.add(dispatch);
        return dispatch.future;
      },
    );
    final first = fileFetcher.fetchDirectory('/same', false, false);
    await Future<void>.delayed(Duration.zero);
    final firstError = expectLater(first, throwsA(isA<StateError>()));
    fileFetcher.beginRemoteSession();
    await firstError;

    final replacement = fileFetcher.fetchDirectory('/same', false, false);
    await Future<void>.delayed(Duration.zero);
    expect(dispatches, hasLength(2));
    dispatches.first.completeError(StateError('late dispatch failure'));
    await Future<void>.delayed(Duration.zero);

    expect(fileFetcher.hasPendingRemoteRead('/same'), isTrue);
    fileFetcher.tryCompleteTask(_directoryJson('/same'), 'false');
    expect((await replacement).path, '/same');
    dispatches.last.complete();
    await Future<void>.delayed(Duration.zero);
  });

  test('navigation ignores stale directory responses', () async {
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, __, ___) async {},
    );
    final controller = _createController(fileFetcher);
    controller.directory.value = _directory('/initial');

    final stale = controller.openDirectory('/stale');
    final latest = controller.openDirectory('/latest');
    await Future<void>.delayed(Duration.zero);

    fileFetcher.tryCompleteTask(_directoryJson('/latest'), 'false');
    expect(await latest, isTrue);
    fileFetcher.tryCompleteTask(_directoryJson('/stale'), 'false');
    expect(await stale, isTrue);

    expect(controller.directory.value.path, '/latest');
  });

  test('iOS navigation and refresh retain descending sort direction', () async {
    final sentPaths = <String>[];
    final fileFetcher = FileFetcher(
      () => _sessionId,
      readRemoteDirectory: (_, path, __) async {
        sentPaths.add(path);
      },
    );
    final controller = _createController(fileFetcher, iosSorting: true);
    controller.directory.value = _directory('/initial');
    controller.changeSortStyle(SortBy.modified, ascending: false);

    final navigation = controller.openDirectory('/next');
    await Future<void>.delayed(Duration.zero);
    fileFetcher.tryCompleteTask(_sortableDirectoryJson('/next'), 'false');
    expect(await navigation, isTrue);
    expect(
      controller.directory.value.entries.map((entry) => entry.name),
      ['folder', 'new.txt', 'old.txt', 'missing.txt'],
    );
    expect(controller.sortAscending, isFalse);

    final refresh = controller.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(sentPaths.last, '/next');
    fileFetcher.tryCompleteTask(_sortableDirectoryJson('/next'), 'false');
    expect(await refresh, isTrue);
    expect(
      controller.directory.value.entries.map((entry) => entry.name),
      ['folder', 'new.txt', 'old.txt', 'missing.txt'],
    );
    expect(controller.sortBy.value, SortBy.modified);
    expect(controller.sortAscending, isFalse);
  });

  test('iOS automatic home response retains descending sort direction', () {
    final controller = _createController(
      FileFetcher(() => _sessionId),
      iosSorting: true,
    );
    controller.changeSortStyle(SortBy.modified, ascending: false);

    controller.initDirAndHome({
      'value': _sortableDirectoryJson('/home/user'),
    });

    expect(controller.directory.value.path, '/home/user');
    expect(
      controller.directory.value.entries.map((entry) => entry.name),
      ['folder', 'new.txt', 'old.txt', 'missing.txt'],
    );
    expect(controller.sortAscending, isFalse);
  });

  test('loadLastJob rejects iOS downloads outside the controlled publish queue',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_restore_guard_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final documents = Directory(p.join(root.path, 'documents'));
    await support.create(recursive: true);
    await documents.create(recursive: true);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationSupportDirectory':
          return support.path;
        case 'getApplicationDocumentsDirectory':
          return documents.path;
      }
      return null;
    });
    JobController.debugForceIosRestoreGuard = true;
    addTearDown(() async {
      JobController.debugForceIosRestoreGuard = false;
      IosDownloadJobRegistry.resetForTesting();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });
    final controller = JobController(() => _sessionId, () => null);
    final publicTarget = p.join(
      documents.path,
      'RustDeskDownloads',
      'old.bin',
    );
    await controller.loadLastJob({
      'value': jsonEncode({
        'id': 7,
        'remote': '/remote/old.bin',
        'to': publicTarget,
        'show_hidden': false,
        'file_num': 0,
        'is_remote': true,
        'auto_start': true,
      }),
    });
    expect(controller.jobTable, isEmpty);
    expect(controller.hasTransferConflictJob(7), isFalse);

    final stagingRoot = p.join(
      support.path,
      'RustDeskTransferStaging',
      'downloads',
    );
    final unregisteredStaging = p.join(
      stagingRoot,
      '8_1_0',
      'old.bin',
    );
    await controller.loadLastJob({
      'value': jsonEncode({
        'id': 8,
        'remote': '/remote/old.bin',
        'to': unregisteredStaging,
        'show_hidden': false,
        'file_num': 0,
        'is_remote': true,
        'auto_start': true,
      }),
    });
    expect(controller.jobTable, isEmpty);
    expect(controller.hasTransferConflictJob(8), isFalse);

    final registeredStaging = p.join(
      stagingRoot,
      '9_1_0',
      'queued.bin',
    );
    final ownerToken = Object();
    IosDownloadJobRegistry.register(
      IosDownloadJobRegistration(
        jobId: 9,
        fileName: 'queued.bin',
        temporaryPath: registeredStaging,
        targetPath: publicTarget,
        isDirectory: false,
        ownerToken: ownerToken,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
    );
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 9,
        destinationPath: registeredStaging,
        stagingRootPath: stagingRoot,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
      isTrue,
    );
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 9,
        destinationPath: publicTarget,
        stagingRootPath: stagingRoot,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
      isFalse,
    );
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 9,
        destinationPath: registeredStaging,
        stagingRootPath: stagingRoot,
        sessionId: UuidValue('11111111-1111-4111-8111-111111111111'),
        sessionToken: controller,
      ),
      isFalse,
    );
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 9,
        destinationPath: registeredStaging,
        stagingRootPath: stagingRoot,
        sessionId: _sessionId,
        sessionToken: Object(),
      ),
      isFalse,
    );
    IosDownloadJobRegistry.register(
      IosDownloadJobRegistration(
        jobId: 10,
        fileName: 'folder',
        temporaryPath: registeredStaging,
        targetPath: publicTarget,
        isDirectory: true,
        ownerToken: ownerToken,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
    );
    expect(
      IosDownloadJobRegistry.canRestore(
        jobId: 10,
        destinationPath: registeredStaging,
        stagingRootPath: stagingRoot,
        sessionId: _sessionId,
        sessionToken: controller,
      ),
      isFalse,
    );
  });

  test('removeAction consumes the validated snapshot instead of selection',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_delete_snapshot_');
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(
      p.join(documents.path, 'RustDeskDownloads'),
    );
    await downloads.create(recursive: true);
    final managed = File(p.join(downloads.path, 'managed.bin'));
    await managed.writeAsString('managed');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationSupportDirectory':
        case 'getApplicationDocumentsDirectory':
          return call.method == 'getApplicationDocumentsDirectory'
              ? documents.path
              : root.path;
      }
      return null;
    });
    FileController.debugForceIosManagedDeleteGuard = true;
    addTearDown(() async {
      FileController.debugForceIosManagedDeleteGuard = false;
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });
    final jobController = JobController(() => _sessionId, () => null);
    final controller = FileController(
      isLocal: true,
      getSessionID: () => _sessionId,
      rootState: WeakReference(_FakeFFI()),
      jobController: jobController,
      fileFetcher: FileFetcher(() => _sessionId),
      getOtherSideDirectoryData: () =>
          DirectoryData(FileDirectory(), DirectoryOptions()),
    );
    final managedEntry = Entry()
      ..name = 'managed.bin'
      ..path = managed.path
      ..entryType = 4;
    final outsideEntry = Entry()
      ..name = 'outside.bin'
      ..path = p.join(root.path, 'outside.bin')
      ..entryType = 4;
    final selected = SelectedItems(isLocal: true)..add(outsideEntry);

    await controller.removeAction(
      selected,
      entriesSnapshot: [managedEntry],
    );

    expect(jobController.jobTable, isEmpty);
    expect(await managed.exists(), isTrue);

    final alias = Link(p.join(root.path, 'downloads-alias'));
    await alias.create(downloads.path);
    expect(
      IosManagedDownloadsPathGuard.resolveCanonicalPath(
        p.join(alias.path, 'managed.bin'),
      ),
      IosManagedDownloadsPathGuard.resolveCanonicalPath(managed.path),
    );
    final aliasCanonical =
        IosManagedDownloadsPathGuard.resolveCanonicalPath(alias.path);
    expect(aliasCanonical, isNotNull);
    expect(
      IosManagedDownloadsPathGuard.touchesResolvedRoot(
        rootCanonical:
            IosManagedDownloadsPathGuard.resolveCanonicalPath(downloads.path)!,
        candidateCanonical: aliasCanonical!,
      ),
      isTrue,
    );
  });

  test('managed delete guard rejects links inside downloads pointing outside',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_guard_symlink_');
    addTearDown(() => root.delete(recursive: true));
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(p.join(documents.path, 'RustDeskDownloads'));
    final outside = Directory(p.join(root.path, 'outside'));
    await downloads.create(recursive: true);
    await outside.create(recursive: true);
    final userFile = File(p.join(outside.path, 'user.bin'));
    await userFile.writeAsString('user');
    final fileLink = Link(p.join(downloads.path, 'evil_symlink'));
    await fileLink.create(userFile.path);
    final directoryLink = Link(p.join(downloads.path, 'evil_dir'));
    await directoryLink.create(outside.path);
    final unrelated = File(p.join(outside.path, 'other.bin'));
    await unrelated.writeAsString('other');

    expect(
      await IosManagedDownloadsPathGuard.managedDeleteBlockReason(
        [fileLink.path],
        documentsPath: documents.path,
      ),
      isNotNull,
    );
    expect(
      await IosManagedDownloadsPathGuard.managedDeleteBlockReason(
        [p.join(directoryLink.path, 'user.bin')],
        documentsPath: documents.path,
      ),
      isNotNull,
    );
    expect(
      await IosManagedDownloadsPathGuard.managedDeleteBlockReason(
        [unrelated.path],
        documentsPath: documents.path,
      ),
      isNull,
    );
  });

  test('managed delete guard resolves every raw ancestor through aliases',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_guard_alias_');
    addTearDown(() => root.delete(recursive: true));
    final documents = Directory(p.join(root.path, 'documents'));
    final downloads = Directory(p.join(documents.path, 'RustDeskDownloads'));
    final outside = Directory(p.join(root.path, 'outside'));
    await downloads.create(recursive: true);
    await outside.create(recursive: true);
    final outsideFile = File(p.join(outside.path, 'user.bin'));
    await outsideFile.writeAsString('user');
    final managed = File(p.join(downloads.path, 'managed.bin'));
    await managed.writeAsString('managed');
    final linkToOutside = Link(p.join(downloads.path, 'link_to_outside'));
    await linkToOutside.create(outsideFile.path);
    final aliasToDownloads = Link(p.join(documents.path, 'alias_to_downloads'));
    await aliasToDownloads.create(downloads.path);

    expect(
      await IosManagedDownloadsPathGuard.managedDeleteBlockReason(
        [p.join(aliasToDownloads.path, 'link_to_outside')],
        documentsPath: documents.path,
      ),
      isNotNull,
    );
    expect(
      await IosManagedDownloadsPathGuard.managedDeleteBlockReason(
        [p.join(aliasToDownloads.path, 'managed.bin')],
        documentsPath: documents.path,
      ),
      isNotNull,
    );
    expect(
      await IosManagedDownloadsPathGuard.managedDeleteBlockReason(
        [outsideFile.path],
        documentsPath: documents.path,
      ),
      isNull,
    );

    final rootCanonical =
        IosManagedDownloadsPathGuard.resolveCanonicalPath(downloads.path)!;
    expect(
      IosManagedDownloadsPathGuard.isDirectManagedRegularEntry(
        rootCanonical: rootCanonical,
        entryPath: managed.path,
      ),
      isTrue,
    );
    expect(
      IosManagedDownloadsPathGuard.isDirectManagedRegularEntry(
        rootCanonical: rootCanonical,
        entryPath: p.join(aliasToDownloads.path, 'managed.bin'),
      ),
      isTrue,
    );
    final reverseLink = Link(p.join(outside.path, 'managed.bin'));
    await reverseLink.create(managed.path);
    expect(
      IosManagedDownloadsPathGuard.isDirectManagedRegularEntry(
        rootCanonical: rootCanonical,
        entryPath: reverseLink.path,
      ),
      isFalse,
    );
    final insideLink = Link(p.join(downloads.path, 'managed_alias.bin'));
    await insideLink.create(managed.path);
    expect(
      IosManagedDownloadsPathGuard.isDirectManagedRegularEntry(
        rootCanonical: rootCanonical,
        entryPath: insideLink.path,
      ),
      isFalse,
    );
    expect(
      IosManagedDownloadsPathGuard.isDirectManagedRegularEntry(
        rootCanonical: rootCanonical,
        entryPath: downloads.path,
      ),
      isFalse,
    );
  });

  test('loadLastJob re-checks the registry after sessionAddJob before resume',
      () async {
    final root = await Directory.systemTemp.createTemp('ios_restore_race_');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final support = Directory(p.join(root.path, 'support'));
    final documents = Directory(p.join(root.path, 'documents'));
    await support.create(recursive: true);
    await documents.create(recursive: true);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getApplicationSupportDirectory':
          return support.path;
        case 'getApplicationDocumentsDirectory':
          return documents.path;
      }
      return null;
    });
    JobController.debugForceIosRestoreGuard = true;
    addTearDown(() async {
      JobController.debugForceIosRestoreGuard = false;
      IosDownloadJobRegistry.resetForTesting();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });
    final stagingRoot = p.join(
      support.path,
      'RustDeskTransferStaging',
      'downloads',
    );
    final staging = p.join(stagingRoot, '11_1_0', 'race.bin');
    final target = p.join(documents.path, 'RustDeskDownloads', 'race.bin');
    final controller = _RestoreRecordingJobController(
      () => _sessionId,
      () => null,
      (jobId) async {
        await Future<void>.delayed(Duration.zero);
        IosDownloadJobRegistry.unregister(jobId);
      },
    );
    IosDownloadJobRegistry.register(
      IosDownloadJobRegistration(
        jobId: 11,
        fileName: 'race.bin',
        temporaryPath: staging,
        targetPath: target,
        isDirectory: false,
        ownerToken: Object(),
        sessionId: _sessionId,
        sessionToken: controller,
      ),
    );

    await controller.loadLastJob({
      'value': jsonEncode({
        'id': 11,
        'remote': '/remote/race.bin',
        'to': staging,
        'show_hidden': false,
        'file_num': 0,
        'is_remote': true,
        'auto_start': true,
      }),
    });

    expect(controller.added, [11]);
    expect(controller.cancelled, [11]);
    expect(controller.resumed, isEmpty);
    expect(controller.hasTransferConflictJob(11), isFalse);
  });

  test('cancel waits for an in-flight restoreAddJob before submitting',
      () async {
    final controller = _RestoreSerialJobController(
      () => _sessionId,
      () => null,
    );
    controller.addStarted = Completer<void>();
    controller.addGate = Completer<void>();
    final loadFuture = controller.loadLastJob({
      'value': jsonEncode({
        'id': 77,
        'remote': '/remote/serial.bin',
        'to': '/local/serial.bin',
        'show_hidden': false,
        'file_num': 0,
        'is_remote': true,
        'auto_start': true,
      }),
    });
    await controller.addStarted!.future;
    expect(controller.events, ['add-start:77']);

    final cancelFuture = controller.cancelJob(77);
    await pumpEventQueue();
    expect(controller.events, ['add-start:77']);

    controller.addGate!.complete();
    await loadFuture;
    await cancelFuture;
    expect(
      controller.events,
      ['add-start:77', 'add-end:77', 'cancel-start:77', 'cancel:77'],
    );
    expect(controller.added, [77]);
    expect(controller.resumed, isEmpty);
  });

  test('queued restoreAddJob skips when the live session round changes',
      () async {
    var generation = 1;
    var round = 1;
    final controller = _RestoreSerialJobController(
      () => _sessionId,
      () => null,
      currentSessionGeneration: () => generation,
      currentRustRound: () => round,
    );
    controller.addStarted = Completer<void>();
    controller.addGate = Completer<void>();
    final first = controller.restoreAddJob(
      isRemote: true,
      includeHidden: false,
      actId: 88,
      path: '/remote/a.bin',
      to: '/local/a.bin',
      fileNum: 0,
    );
    await controller.addStarted!.future;
    final second = controller.restoreAddJob(
      isRemote: true,
      includeHidden: false,
      actId: 88,
      path: '/remote/a.bin',
      to: '/local/a.bin',
      fileNum: 0,
    );
    await pumpEventQueue();
    generation = 2;
    round = 2;
    controller.addGate!.complete();
    await first;
    await second;
    expect(controller.added, [88]);
  });

  test('a cancel submitted first prevents a queued restoreAddJob', () async {
    final controller = _RestoreSerialJobController(
      () => _sessionId,
      () => null,
    );
    controller.cancelStarted = Completer<void>();
    controller.cancelGate = Completer<void>();
    final cancelFuture = controller.cancelJob(99);
    await controller.cancelStarted!.future;
    final addFuture = controller.restoreAddJob(
      isRemote: true,
      includeHidden: false,
      actId: 99,
      path: '/remote/b.bin',
      to: '/local/b.bin',
      fileNum: 0,
    );
    controller.cancelGate!.complete();
    await cancelFuture;
    await addFuture;
    expect(controller.added, isEmpty);
    expect(controller.events, ['cancel-start:99', 'cancel:99']);
  });

  test('deferred managed refresh runs after navigation settles even on failure',
      () async {
    var pending = true;
    var managed = true;
    final idle = Completer<void>();
    var refreshes = 0;
    final gate = IosManagedDirectoryRefreshGate(
      hasPendingRequest: () => pending,
      waitForIdle: () => idle.future,
      isManagedDirectory: () => managed,
      refresh: () async {
        refreshes++;
        return true;
      },
    );
    expect(gate.schedule(), isTrue);
    expect(gate.schedule(), isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(refreshes, 0);
    expect(gate.needsRefresh, isTrue);
    expect(gate.isWaiting, isTrue);

    pending = false;
    idle.complete();
    await pumpEventQueue();
    expect(refreshes, 1);
    expect(gate.needsRefresh, isFalse);
    expect(gate.isWaiting, isFalse);

    var secondIdle = Completer<void>();
    pending = true;
    managed = true;
    final gate2 = IosManagedDirectoryRefreshGate(
      hasPendingRequest: () => pending,
      waitForIdle: () => secondIdle.future,
      isManagedDirectory: () => managed,
      refresh: () async {
        refreshes++;
        return true;
      },
    );
    expect(gate2.schedule(), isTrue);
    await Future<void>.delayed(Duration.zero);
    pending = false;
    managed = false;
    secondIdle.complete();
    await pumpEventQueue();
    expect(refreshes, 1);
    expect(gate2.needsRefresh, isFalse);

    secondIdle = Completer<void>();
    pending = true;
    managed = true;
    expect(gate2.schedule(), isTrue);
    await Future<void>.delayed(Duration.zero);
    // A second navigation request starts before the first one settles.
    pending = false;
    managed = true;
    secondIdle.complete();
    secondIdle = Completer<void>();
    pending = true;
    await pumpEventQueue();
    expect(refreshes, 1);
    expect(gate2.isWaiting, isTrue);
    pending = false;
    secondIdle.complete();
    await pumpEventQueue();
    expect(refreshes, 2);
    expect(gate2.isWaiting, isFalse);
  });

  test('deferred managed refresh re-arms when navigation interrupts it',
      () async {
    var pending = false;
    var managed = true;
    final idle = Completer<void>();
    var refreshes = 0;
    final gate = IosManagedDirectoryRefreshGate(
      hasPendingRequest: () => pending,
      waitForIdle: () => idle.future,
      isManagedDirectory: () => managed,
      refresh: () async {
        refreshes++;
        if (refreshes == 1) {
          pending = true;
          return false;
        }
        return true;
      },
    );
    expect(gate.schedule(), isTrue);
    await pumpEventQueue();
    expect(refreshes, 1);
    expect(gate.needsRefresh, isTrue);
    expect(gate.isWaiting, isTrue);

    pending = false;
    idle.complete();
    await pumpEventQueue();
    expect(refreshes, 2);
    expect(gate.needsRefresh, isFalse);
    expect(gate.isWaiting, isFalse);
  });

  test(
      'managed refresh retries after a navigation fails during directory lookup',
      () async {
    var pending = false;
    var managed = true;
    var generation = 0;
    var entries = <String>['stale'];
    var refreshes = 0;
    final downloads = Completer<void>();
    Completer<void>? idle;
    final gate = IosManagedDirectoryRefreshGate(
      hasPendingRequest: () => pending,
      waitForIdle: () => idle!.future,
      isManagedDirectory: () => managed,
      refresh: () async {
        refreshes++;
        final startGeneration = generation;
        await downloads.future;
        if (pending || generation != startGeneration) {
          return false;
        }
        entries = <String>['fresh'];
        return true;
      },
    );

    expect(gate.schedule(), isTrue);
    await pumpEventQueue();
    expect(refreshes, 1);
    expect(pending, isFalse);

    pending = true;
    generation++;
    idle = Completer<void>();
    downloads.complete();
    await pumpEventQueue();
    expect(refreshes, 1);
    expect(gate.needsRefresh, isTrue);
    expect(gate.isWaiting, isTrue);

    pending = false;
    idle.complete();
    await pumpEventQueue();
    expect(refreshes, 2);
    expect(entries, <String>['fresh']);
    expect(gate.needsRefresh, isFalse);
    expect(gate.isWaiting, isFalse);
  });

  test('directory refresh guard rejects a stale generation or pending read',
      () async {
    final fileFetcher = FileFetcher(() => _sessionId);
    final controller = _createController(fileFetcher);
    controller.directory.value.path = '/downloads';
    final generation = controller.directoryRequestGeneration;
    expect(
      controller.isDirectoryRequestCurrent(
        generation: generation,
        path: '/downloads',
        mounted: true,
      ),
      isTrue,
    );
    expect(
      controller.isDirectoryRequestCurrent(
        generation: generation,
        path: '/downloads',
        mounted: false,
      ),
      isFalse,
    );

    final pending = controller.refresh();
    expect(
      controller.isDirectoryRequestCurrent(
        generation: generation,
        path: '/downloads',
        mounted: true,
      ),
      isFalse,
    );
    fileFetcher.tryCompleteTask(_directoryJson('/downloads'), 'false');
    await pending;
  });

  group('readEmptyDirs request tracking', () {
    test('reuses same-path same-option waiter and registers before send',
        () async {
      final sendGate = Completer<void>();
      var sends = 0;
      final fileFetcher = FileFetcher(
        () => _sessionId,
        sendRemoteReadEmptyDirs: (path, includeHidden) async {
          sends++;
          await sendGate.future;
        },
        remoteEmptyDirsTimeout: const Duration(seconds: 5),
      );
      fileFetcher.setConnectionRound(1);
      final first = fileFetcher.readEmptyDirs('/remote/photos', false, true);
      final second = fileFetcher.readEmptyDirs('/remote/photos', false, true);
      await pumpEventQueue();
      expect(sends, 1);
      sendGate.complete();
      await pumpEventQueue();
      fileFetcher.tryCompleteEmptyDirsTask(
        jsonEncode({'path': '/remote/photos', 'empty_dirs': <Object>[]}),
        'false',
        connectionRound: 1,
      );
      final results = await Future.wait([first, second]);
      expect(results[0], isEmpty);
      expect(identical(results[0], results[1]), isTrue);
    });

    test('old timer cannot remove a newer waiter for the same path', () async {
      var sends = 0;
      final fileFetcher = FileFetcher(
        () => _sessionId,
        sendRemoteReadEmptyDirs: (path, includeHidden) async {
          sends++;
        },
        remoteEmptyDirsTimeout: const Duration(milliseconds: 400),
      );
      fileFetcher.setConnectionRound(1);
      final response =
          jsonEncode({'path': '/remote/photos', 'empty_dirs': <Object>[]});
      final first = fileFetcher.readEmptyDirs('/remote/photos', false, true);
      await pumpEventQueue();
      fileFetcher.tryCompleteEmptyDirsTask(response, 'false',
          connectionRound: 1);
      await first;
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final second = fileFetcher.readEmptyDirs('/remote/photos', false, true);
      await pumpEventQueue();
      expect(sends, 2);
      var settled = false;
      second.then((_) {
        settled = true;
      }, onError: (_) {
        settled = true;
      });
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(settled, isFalse);
      fileFetcher.tryCompleteEmptyDirsTask(response, 'false',
          connectionRound: 1);
      expect(
        await second.timeout(const Duration(milliseconds: 100)),
        isEmpty,
      );
    });

    test('timed out request keeps a late-response placeholder', () async {
      var sends = 0;
      final lateHiddenResponse = jsonEncode({
        'path': '/remote/photos',
        'empty_dirs': [
          {'id': 0, 'path': '/remote/photos/.hidden', 'entries': <Object>[]},
        ],
      });
      final fileFetcher = FileFetcher(
        () => _sessionId,
        sendRemoteReadEmptyDirs: (path, includeHidden) async {
          sends++;
        },
        remoteEmptyDirsTimeout: const Duration(milliseconds: 20),
      );
      fileFetcher.setConnectionRound(1);
      final first = fileFetcher.readEmptyDirs('/remote/photos', false, true);
      await expectLater(
        first,
        throwsA(predicate((error) => error.toString().contains('timeout'))),
      );

      await expectLater(
        fileFetcher.readEmptyDirs('/remote/photos', false, false),
        throwsA(isA<StateError>()),
      );
      expect(sends, 1);

      fileFetcher.tryCompleteEmptyDirsTask(lateHiddenResponse, 'false',
          connectionRound: 1);
      await pumpEventQueue();

      final second = fileFetcher.readEmptyDirs('/remote/photos', false, false);
      await pumpEventQueue();
      expect(sends, 2);
      fileFetcher.tryCompleteEmptyDirsTask(
        jsonEncode({'path': '/remote/photos', 'empty_dirs': <Object>[]}),
        'false',
        connectionRound: 1,
      );
      expect(await second, isEmpty);
    });

    test('late send failure keeps timeout placeholder and blocks hidden leak',
        () async {
      final firstSend = Completer<void>();
      var sends = 0;
      final fileFetcher = FileFetcher(
        () => _sessionId,
        sendRemoteReadEmptyDirs: (path, includeHidden) async {
          sends++;
          if (sends == 1) await firstSend.future;
        },
        remoteEmptyDirsTimeout: const Duration(milliseconds: 20),
      );
      fileFetcher.setConnectionRound(1);
      final first = fileFetcher.readEmptyDirs('/remote/photos', false, true);
      await expectLater(
        first,
        throwsA(predicate((error) => error.toString().contains('timeout'))),
      );

      firstSend.completeError(StateError('late send failed'));
      await pumpEventQueue();
      await expectLater(
        fileFetcher.readEmptyDirs('/remote/photos', false, false),
        throwsA(isA<StateError>()),
      );
      expect(sends, 1);

      fileFetcher.tryCompleteEmptyDirsTask(
        jsonEncode({
          'path': '/remote/photos',
          'empty_dirs': [
            {'id': 0, 'path': '/remote/photos/.hidden', 'entries': <Object>[]},
          ],
        }),
        'false',
        connectionRound: 1,
      );
      await pumpEventQueue();

      final second = fileFetcher.readEmptyDirs('/remote/photos', false, false);
      await pumpEventQueue();
      expect(sends, 2);
      fileFetcher.tryCompleteEmptyDirsTask(
        jsonEncode({'path': '/remote/photos', 'empty_dirs': <Object>[]}),
        'false',
        connectionRound: 1,
      );
      expect(await second, isEmpty);
    });

    test('stale round cannot settle a replacement empty dirs request',
        () async {
      var sends = 0;
      final fileFetcher = FileFetcher(
        () => _sessionId,
        sendRemoteReadEmptyDirs: (path, includeHidden) async {
          sends++;
        },
        remoteEmptyDirsTimeout: const Duration(seconds: 5),
      );
      fileFetcher.setConnectionRound(1);
      final old = fileFetcher.readEmptyDirs('/remote/photos', false, false);
      await pumpEventQueue();
      final oldError = expectLater(old, throwsA(isA<StateError>()));
      fileFetcher.beginRemoteSession();
      await oldError;

      final replacement =
          fileFetcher.readEmptyDirs('/remote/photos', false, false);
      await pumpEventQueue();
      expect(sends, 2);
      var settled = false;
      replacement.then((_) {
        settled = true;
      }, onError: (_) {
        settled = true;
      });
      final staleResponse = jsonEncode({
        'path': '/remote/photos',
        'empty_dirs': [
          {'id': 0, 'path': '/remote/photos/.hidden', 'entries': <Object>[]},
        ],
      });

      fileFetcher.tryCompleteEmptyDirsTask(
        staleResponse,
        'false',
        connectionRound: 1,
      );
      await pumpEventQueue();
      expect(settled, isFalse);

      fileFetcher.setConnectionRound(2);
      fileFetcher.tryCompleteEmptyDirsTask(
        staleResponse,
        'false',
        connectionRound: 1,
      );
      await pumpEventQueue();
      expect(settled, isFalse);

      fileFetcher.tryCompleteEmptyDirsTask(
        jsonEncode({'path': '/remote/photos', 'empty_dirs': <Object>[]}),
        'false',
        connectionRound: 2,
      );
      expect(await replacement, isEmpty);
    });

    test('send failure settles shared future without unhandled errors',
        () async {
      var sends = 0;
      final fileFetcher = FileFetcher(
        () => _sessionId,
        sendRemoteReadEmptyDirs: (path, includeHidden) async {
          sends++;
          throw StateError('send failed');
        },
        remoteEmptyDirsTimeout: const Duration(seconds: 5),
      );
      final first = fileFetcher.readEmptyDirs('/remote/photos', false, false);
      final second = fileFetcher.readEmptyDirs('/remote/photos', false, false);
      await expectLater(first, throwsA(isA<StateError>()));
      await expectLater(second, throwsA(isA<StateError>()));
      expect(sends, 1);
      await pumpEventQueue();
    });
  });

  group('iOS directory descendant validation', () {
    test('accepts root itself, nested descendants and relative descendants',
        () {
      final root = validateIosDirectoryDescendantPath(
        sourceRoot: '/remote/photos',
        candidatePath: '/remote/photos',
        sourceIsWindows: false,
      );
      expect(root.isValid, isTrue);
      expect(root.path!.isSourceRoot, isTrue);

      final single = validateIosDirectoryDescendantPath(
        sourceRoot: '/remote/photos',
        candidatePath: '/remote/photos/empty',
        sourceIsWindows: false,
      );
      expect(single.isValid, isTrue);
      expect(single.path!.segments, <String>['empty']);

      final nested = validateIosDirectoryDescendantPath(
        sourceRoot: '/remote/photos',
        candidatePath: '/remote/photos/2026/空目录',
        sourceIsWindows: false,
      );
      expect(nested.isValid, isTrue);
      expect(nested.path!.segments, <String>['2026', '空目录']);

      final relative = validateIosDirectoryDescendantPath(
        sourceRoot: '/remote/photos',
        candidatePath: '2026/空目录',
        sourceIsWindows: false,
      );
      expect(relative.isValid, isTrue);
      expect(relative.path!.segments, <String>['2026', '空目录']);

      final colonName = validateIosDirectoryDescendantPath(
        sourceRoot: '/remote/photos',
        candidatePath: 'C:archive',
        sourceIsWindows: false,
      );
      expect(colonName.isValid, isTrue);
      expect(colonName.path!.segments, <String>['C:archive']);

      final absoluteColonName = validateIosDirectoryDescendantPath(
        sourceRoot: '/remote/photos',
        candidatePath: '/remote/photos/C:archive',
        sourceIsWindows: false,
      );
      expect(absoluteColonName.isValid, isTrue);
      expect(absoluteColonName.path!.segments, <String>['C:archive']);
    });

    test('rejects empty, absolute outside, traversal, drive and NUL paths', () {
      final invalid = <String>[
        '',
        '   ',
        '/etc/passwd',
        '/remote/photos2/empty',
        '/remote/photos/../escape',
        '/remote/photos/a//b',
        'a//b',
        r'\\server\share',
        r'/remote/photos/a\b',
        '../escape',
        'nested/../../escape',
        r'C:\windows\system32',
        '/remote/photos/empty\x00tail',
      ];
      for (final candidate in invalid) {
        final result = validateIosDirectoryDescendantPath(
          sourceRoot: '/remote/photos',
          candidatePath: candidate,
          sourceIsWindows: false,
        );
        expect(result.isValid, isFalse, reason: 'candidate: $candidate');
      }
    });

    test('parses Windows descendants and rejects cross-drive or UNC paths', () {
      for (final candidate in <String>[
        r'C:\Users\me\photos\empty',
        r'c:\Users\me\photos\empty',
        r'C:\Users\me\photos\2026\空目录',
        r'2026\空目录',
      ]) {
        final result = validateIosDirectoryDescendantPath(
          sourceRoot: r'C:\Users\me\photos',
          candidatePath: candidate,
          sourceIsWindows: true,
        );
        expect(result.isValid, isTrue, reason: 'candidate: $candidate');
      }
      final nested = validateIosDirectoryDescendantPath(
        sourceRoot: r'C:\Users\me\photos',
        candidatePath: r'2026\空目录',
        sourceIsWindows: true,
      );
      expect(nested.path!.segments, <String>['2026', '空目录']);

      for (final candidate in <String>[
        r'D:\Users\me\photos\empty',
        r'C:\Users\me\photos2\empty',
        r'C:relative',
        r'\\server\share\photos\empty',
        'C:/Users/me/photos/empty',
        r'C:\Users\me\photos\..\escape',
        r'\root\escape',
        '',
        'C:\\Users\\me\\photos\\bad\x00name',
      ]) {
        final result = validateIosDirectoryDescendantPath(
          sourceRoot: r'C:\Users\me\photos',
          candidatePath: candidate,
          sourceIsWindows: true,
        );
        expect(result.isValid, isFalse, reason: 'candidate: $candidate');
      }
    });
  });
}
