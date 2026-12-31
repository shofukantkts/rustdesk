import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/mobile/widgets/ios_linux_wallpaper_sync.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

final _sessionId = UuidValue('00000000-0000-0000-0000-000000000000');

Set<String> _wallpaperTempDirs() {
  return Directory.systemTemp
      .listSync()
      .whereType<Directory>()
      .map((dir) => dir.path)
      .where((path) => p.basename(path).startsWith('rustdesk_wallpaper_'))
      .toSet();
}

Future<Directory?> _waitForNewWallpaperTempDir(Set<String> before) async {
  for (var i = 0; i < 300; i++) {
    final created = _wallpaperTempDirs().difference(before);
    if (created.isNotEmpty) {
      return Directory(created.first);
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return null;
}

Future<bool> _waitForDirGone(Directory dir) async {
  for (var i = 0; i < 300 && await dir.exists(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return !await dir.exists();
}

FileFetcher _fakeWallpaperFetcher() {
  late FileFetcher fetcher;
  fetcher = FileFetcher(
    () => _sessionId,
    readRemoteDirectory: (sessionId, path, showHidden) async {
      scheduleMicrotask(() {
        final json = path.isEmpty
            ? {
                'id': 0,
                'path': '/home/u',
                'entries': <Map<String, dynamic>>[],
              }
            : {
                'id': 0,
                'path': path,
                'entries': [
                  {
                    'name': 'current.json',
                    'entry_type': 4,
                    'size': 32,
                    'modified_time': 0,
                  },
                ],
              };
        fetcher.tryCompleteTask(
          jsonEncode(json),
          'false',
          connectionRound: 0,
        );
      });
    },
  );
  return fetcher;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('unknown wallpaper dispatch keeps temp dir until Rust terminal state',
      () async {
    final before = _wallpaperTempDirs();
    final controller = JobController(() => _sessionId, () => null);
    const peerId = 'wallpaper-unknown-terminal';
    const groupId = 'wallpaper-group-unknown-terminal';
    const roundToken = 'wallpaper-token-unknown-terminal';
    IosLinuxWallpaperSync.instance.registerSession(
      peerId: peerId,
      groupId: groupId,
      roundToken: roundToken,
      rustRound: 7,
      fileFetcher: _fakeWallpaperFetcher(),
      jobController: controller,
      sendFile: ({
        required int jobId,
        required String remotePath,
        required String localPath,
        required int maxBytes,
      }) async {
        throw StateError('ffi threw after submission');
      },
      isCurrent: () => true,
      canCheck: () => true,
    );
    try {
      final tempDir = await _waitForNewWallpaperTempDir(before);
      expect(tempDir, isNotNull);
      for (var i = 0; i < 100 && controller.jobTable.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(controller.jobTable, isNotEmpty);
      final jobId = controller.jobTable.last.id;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(await tempDir!.exists(), isTrue);

      controller.jobError({
        'name': 'job_error',
        'id': '$jobId',
        'err': 'corrupt',
        'file_num': '0',
      });

      expect(await _waitForDirGone(tempDir), isTrue);
    } finally {
      IosLinuxWallpaperSync.instance.unregisterSession(
        peerId: peerId,
        roundToken: roundToken,
      );
    }
  });

  test('unknown wallpaper dispatch keeps temp dir until matching cancel ack',
      () async {
    final before = _wallpaperTempDirs();
    final controller = JobController(
      () => _sessionId,
      () => null,
      currentRustRound: () => 9,
    );
    const peerId = 'wallpaper-unknown-ack';
    const groupId = 'wallpaper-group-unknown-ack';
    const roundToken = 'wallpaper-token-unknown-ack';
    IosLinuxWallpaperSync.instance.registerSession(
      peerId: peerId,
      groupId: groupId,
      roundToken: roundToken,
      rustRound: 3,
      fileFetcher: _fakeWallpaperFetcher(),
      jobController: controller,
      sendFile: ({
        required int jobId,
        required String remotePath,
        required String localPath,
        required int maxBytes,
      }) async {
        throw StateError('ffi threw after submission');
      },
      isCurrent: () => true,
      canCheck: () => true,
    );
    try {
      final tempDir = await _waitForNewWallpaperTempDir(before);
      expect(tempDir, isNotNull);
      for (var i = 0; i < 100 && controller.jobTable.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(controller.jobTable, isNotEmpty);
      final jobId = controller.jobTable.last.id;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await tempDir!.exists(), isTrue);

      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '$jobId',
        'round': '2',
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await tempDir.exists(), isTrue);

      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '$jobId',
        'round': '3',
      });
      expect(await _waitForDirGone(tempDir), isTrue);
    } finally {
      IosLinuxWallpaperSync.instance.unregisterSession(
        peerId: peerId,
        roundToken: roundToken,
      );
    }
  });

  test('wrong round ack equal to current round keeps old wallpaper temp dir',
      () async {
    final before = _wallpaperTempDirs();
    const oldRound = 3;
    const currentRound = 9;
    final controller = JobController(
      () => _sessionId,
      () => null,
      currentRustRound: () => currentRound,
    );
    const peerId = 'wallpaper-wrong-round-current-ack';
    const groupId = 'wallpaper-group-wrong-round-current-ack';
    const roundToken = 'wallpaper-token-wrong-round-current-ack';
    IosLinuxWallpaperSync.instance.registerSession(
      peerId: peerId,
      groupId: groupId,
      roundToken: roundToken,
      rustRound: oldRound,
      fileFetcher: _fakeWallpaperFetcher(),
      jobController: controller,
      sendFile: ({
        required int jobId,
        required String remotePath,
        required String localPath,
        required int maxBytes,
      }) async {
        throw StateError('ffi threw after submission');
      },
      isCurrent: () => true,
      canCheck: () => true,
    );
    try {
      final tempDir = await _waitForNewWallpaperTempDir(before);
      expect(tempDir, isNotNull);
      for (var i = 0; i < 100 && controller.jobTable.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(controller.jobTable, isNotEmpty);
      final jobId = controller.jobTable.last.id;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await tempDir!.exists(), isTrue);

      expect(currentRound, isNot(oldRound));
      controller.handleJobCancelAck({
        'name': 'job_cancel_ack',
        'id': '$jobId',
        'round': '$currentRound',
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(await tempDir.exists(), isTrue);
      final job = controller.jobTable.firstWhere((item) => item.id == jobId);
      expect(job.state, isNot(JobState.done));
    } finally {
      IosLinuxWallpaperSync.instance.unregisterSession(
        peerId: peerId,
        roundToken: roundToken,
      );
    }
  });

  test('rejected wallpaper dispatch removes temp dir immediately', () async {
    final before = _wallpaperTempDirs();
    final controller = JobController(() => _sessionId, () => null);
    const peerId = 'wallpaper-rejected';
    const groupId = 'wallpaper-group-rejected';
    const roundToken = 'wallpaper-token-rejected';
    IosLinuxWallpaperSync.instance.registerSession(
      peerId: peerId,
      groupId: groupId,
      roundToken: roundToken,
      rustRound: 4,
      fileFetcher: _fakeWallpaperFetcher(),
      jobController: controller,
      sendFile: ({
        required int jobId,
        required String remotePath,
        required String localPath,
        required int maxBytes,
      }) async =>
          false,
      isCurrent: () => true,
      canCheck: () => true,
    );
    try {
      final tempDir = await _waitForNewWallpaperTempDir(before);
      expect(tempDir, isNotNull);
      expect(await _waitForDirGone(tempDir!), isTrue);
    } finally {
      IosLinuxWallpaperSync.instance.unregisterSession(
        peerId: peerId,
        roundToken: roundToken,
      );
    }
  });

  test('wallpaper outcome arriving before dispatch failure settles immediately',
      () async {
    for (final kind in const ['job_error', 'job_done', 'job_cancel_ack']) {
      final before = _wallpaperTempDirs();
      final controller = JobController(() => _sessionId, () => null);
      final peerId = 'wallpaper-early-$kind';
      final groupId = 'wallpaper-group-early-$kind';
      final roundToken = 'wallpaper-token-early-$kind';
      const rustRound = 5;
      IosLinuxWallpaperSync.instance.registerSession(
        peerId: peerId,
        groupId: groupId,
        roundToken: roundToken,
        rustRound: rustRound,
        fileFetcher: _fakeWallpaperFetcher(),
        jobController: controller,
        sendFile: ({
          required int jobId,
          required String remotePath,
          required String localPath,
          required int maxBytes,
        }) async {
          if (kind == 'job_error') {
            controller.jobError({
              'name': 'job_error',
              'id': '$jobId',
              'err': 'corrupt',
              'file_num': '0',
            });
          } else if (kind == 'job_done') {
            await controller.jobDone({
              'name': 'job_done',
              'id': '$jobId',
              'file_num': '0',
            });
          } else {
            controller.handleJobCancelAck({
              'name': 'job_cancel_ack',
              'id': '$jobId',
              'round': '$rustRound',
            });
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
          throw StateError('ffi threw after the outcome arrived');
        },
        isCurrent: () => true,
        canCheck: () => true,
      );
      try {
        final tempDir = await _waitForNewWallpaperTempDir(before);
        expect(tempDir, isNotNull, reason: kind);
        expect(await _waitForDirGone(tempDir!), isTrue, reason: kind);
      } finally {
        IosLinuxWallpaperSync.instance.unregisterSession(
          peerId: peerId,
          roundToken: roundToken,
        );
      }
    }
  });
}
