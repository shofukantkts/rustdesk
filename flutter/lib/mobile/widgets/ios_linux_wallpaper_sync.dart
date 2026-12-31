import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import '../../models/file_model.dart';
import '../../models/platform_model.dart';
import 'ios_wallpaper_cache.dart';

const int _maxLinuxWallpaperBytes = 4 * 1024 * 1024;
const int _maxWallpaperManifestBytes = 64 * 1024;
const int _maxWallpaperDimension = 4096;
const String _wallpaperDirectoryName = 'RustDeskWallpapers';
const String _wallpaperManifestName = 'current.json';
const String _pendingRefreshOptionKey = 'ios-linux-wallpaper-refresh-v1';
const Duration _checkInterval = Duration(minutes: 5);
const Duration _transferPollInterval = Duration(milliseconds: 200);
const Duration _transferTimeout = Duration(minutes: 2);
const List<int> _pngSignature = <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
];

typedef IosLinuxWallpaperFileSender = Future<bool> Function({
  required int jobId,
  required String remotePath,
  required String localPath,
  required int maxBytes,
});

class _ActiveWallpaperSession {
  const _ActiveWallpaperSession({
    required this.peerId,
    required this.groupId,
    required this.roundToken,
    required this.rustRound,
    required this.sequence,
    required this.fileFetcher,
    required this.jobController,
    required this.sendFile,
    required this.isCurrent,
    required this.canCheck,
  });

  final String peerId;
  final String groupId;
  final String roundToken;
  final int rustRound;
  final int sequence;
  final FileFetcher fileFetcher;
  final JobController jobController;
  final IosLinuxWallpaperFileSender sendFile;
  final bool Function() isCurrent;
  final bool Function() canCheck;
}

class _PendingWallpaperDispatch implements IosTransferCancelCoordinator {
  _PendingWallpaperDispatch({
    required this.owner,
    required this.session,
    required this.jobId,
    required this.tempDir,
  });

  final IosLinuxWallpaperSync owner;
  final _ActiveWallpaperSession session;
  final int jobId;
  final Directory tempDir;
  void Function(int jobId)? terminalListener;
  bool dispatchPending = true;
  bool bufferedOutcome = false;
  bool settled = false;

  @override
  bool handlesTransferCancel(int jobId) => false;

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
    if (settled || jobId != this.jobId || round != session.rustRound) {
      return false;
    }
    owner._onPendingWallpaperDispatchOutcome(this);
    return true;
  }

  @override
  bool tracksTransferCancelAck(int jobId) => !settled && jobId == this.jobId;
}

class IosLinuxWallpaperSync {
  IosLinuxWallpaperSync._();

  static final IosLinuxWallpaperSync instance = IosLinuxWallpaperSync._();

  final Map<String, _ActiveWallpaperSession> _activeSessions =
      <String, _ActiveWallpaperSession>{};
  final Set<String> _runningGroups = <String>{};
  final Map<String, bool> _queuedGroupForce = <String, bool>{};
  final Map<String, bool> _queuedGroupPeriodic = <String, bool>{};
  final Set<String> _checkedRounds = <String>{};
  final Map<String, DateTime> _lastChecks = <String, DateTime>{};
  final Set<String> _pendingRefresh = <String>{};
  Future<void> _pendingWrite = Future<void>.value();
  final Map<int, _PendingWallpaperDispatch> _pendingDispatches =
      <int, _PendingWallpaperDispatch>{};
  Timer? _timer;
  bool _pendingLoaded = false;
  int _nextSequence = 0;

  void registerSession({
    required String peerId,
    required String groupId,
    required String roundToken,
    required int rustRound,
    required FileFetcher fileFetcher,
    required JobController jobController,
    required IosLinuxWallpaperFileSender sendFile,
    required bool Function() isCurrent,
    required bool Function() canCheck,
  }) {
    _loadPendingRefresh();
    _activeSessions[peerId] = _ActiveWallpaperSession(
      peerId: peerId,
      groupId: groupId,
      roundToken: roundToken,
      rustRound: rustRound,
      sequence: ++_nextSequence,
      fileFetcher: fileFetcher,
      jobController: jobController,
      sendFile: sendFile,
      isCurrent: isCurrent,
      canCheck: canCheck,
    );
    _ensureTimer();
    _scheduleGroup(groupId);
  }

  void unregisterSession({
    required String peerId,
    required String roundToken,
  }) {
    final current = _activeSessions[peerId];
    if (current == null || current.roundToken != roundToken) return;
    _activeSessions.remove(peerId);
    _checkedRounds.remove('${current.groupId}|$roundToken');
    if (!_activeSessions.values
            .any((session) => session.groupId == current.groupId) &&
        !_runningGroups.contains(current.groupId)) {
      _queuedGroupForce.remove(current.groupId);
      _queuedGroupPeriodic.remove(current.groupId);
    }
    if (_activeSessions.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }

  void notifyGroupAvailable(String groupId) {
    _scheduleGroup(groupId);
  }

  void requestRefreshForGroup(String groupId) {
    _loadPendingRefresh();
    final hasReadySession = _activeSessions.values.any(
      (session) => session.groupId == groupId && session.canCheck(),
    );
    if (hasReadySession) {
      _scheduleGroup(groupId, forceDownload: true);
      return;
    }
    if (_pendingRefresh.add(groupId)) {
      unawaited(_persistPendingRefresh());
    }
  }

  void onAppResumed() {
    final now = DateTime.now();
    for (final groupId in _activeGroups()) {
      final last = _lastChecks[groupId];
      if (last == null || now.difference(last) >= _checkInterval) {
        _scheduleGroup(groupId, periodic: true);
      }
    }
  }

  void _ensureTimer() {
    if (_timer != null) return;
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!_isAppForeground()) return;
      final now = DateTime.now();
      for (final groupId in _activeGroups()) {
        final last = _lastChecks[groupId];
        if (last == null || now.difference(last) >= _checkInterval) {
          _scheduleGroup(groupId, periodic: true);
        }
      }
    });
  }

  bool _isAppForeground() {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  Iterable<String> _activeGroups() =>
      _activeSessions.values.map((session) => session.groupId).toSet();

  _ActiveWallpaperSession? _readySessionForGroup(String groupId) {
    _ActiveWallpaperSession? selected;
    for (final session in _activeSessions.values) {
      if (session.groupId != groupId || !session.canCheck()) continue;
      if (selected == null || session.sequence > selected.sequence) {
        selected = session;
      }
    }
    return selected;
  }

  void _scheduleGroup(
    String groupId, {
    bool forceDownload = false,
    bool periodic = false,
  }) {
    if (_runningGroups.contains(groupId)) {
      if (forceDownload) _queuedGroupForce[groupId] = true;
      _queuedGroupPeriodic[groupId] = true;
      return;
    }

    final session = _readySessionForGroup(groupId);
    if (session == null) {
      if (forceDownload && _pendingRefresh.add(groupId)) {
        unawaited(_persistPendingRefresh());
      }
      return;
    }

    final hadPendingRefresh = _pendingRefresh.remove(groupId);
    if (hadPendingRefresh) {
      unawaited(_persistPendingRefresh());
    }
    final shouldForceDownload = forceDownload || hadPendingRefresh;
    final checkKey = '$groupId|${session.roundToken}';
    if (!shouldForceDownload &&
        !periodic &&
        _checkedRounds.contains(checkKey)) {
      return;
    }
    _checkedRounds.add(checkKey);
    _runningGroups.add(groupId);
    _lastChecks[groupId] = DateTime.now();

    unawaited(
        _runGroup(session, forceDownload: shouldForceDownload).whenComplete(() {
      _runningGroups.remove(groupId);
      final queuedForce = _queuedGroupForce.remove(groupId) ?? false;
      final queuedPeriodic = _queuedGroupPeriodic.remove(groupId) ?? false;
      if (queuedForce || queuedPeriodic) {
        _scheduleGroup(
          groupId,
          forceDownload: queuedForce,
          periodic: queuedPeriodic,
        );
      }
    }));
  }

  Future<void> _runGroup(
    _ActiveWallpaperSession session, {
    required bool forceDownload,
  }) async {
    if (!session.isCurrent() || !session.canCheck()) return;
    Directory? tempDir;
    try {
      tempDir = await Directory.systemTemp.createTemp(
        'rustdesk_wallpaper_',
      );
      if (!session.isCurrent()) return;

      final home = await session.fileFetcher.fetchDirectory('', false, false);
      if (!session.isCurrent()) return;
      final homePath = p.posix.normalize(home.path.trim());
      if (homePath.isEmpty ||
          homePath == '.' ||
          !p.posix.isAbsolute(homePath)) {
        return;
      }

      final wallpaperDirectoryPath =
          p.posix.join(homePath, _wallpaperDirectoryName);
      final wallpaperDirectory = await session.fileFetcher.fetchDirectory(
        wallpaperDirectoryPath,
        false,
        false,
      );
      if (!session.isCurrent()) return;
      if (p.posix.normalize(wallpaperDirectory.path.trim()) !=
          wallpaperDirectoryPath) {
        return;
      }

      final manifestEntry = _findFile(
        wallpaperDirectory.entries,
        _wallpaperManifestName,
      );
      if (manifestEntry == null ||
          manifestEntry.size < 0 ||
          manifestEntry.size > _maxWallpaperManifestBytes) {
        return;
      }
      final manifestBytes = await _downloadFile(
        session,
        remotePath: p.posix.join(
          wallpaperDirectoryPath,
          _wallpaperManifestName,
        ),
        localPath: '${tempDir.path}/current.json',
        entry: manifestEntry,
        maxBytes: _maxWallpaperManifestBytes,
      );
      if (manifestBytes == null || !session.isCurrent()) return;

      final manifest = _parseManifest(manifestBytes);
      if (manifest == null) return;
      final version = manifest.$1;
      final fileName = manifest.$2;
      if (!forceDownload &&
          IosWallpaperCache.instance.linuxVersionForGroup(session.groupId) ==
              version) {
        return;
      }
      if (IosWallpaperCache.instance.hasCustomForGroup(session.groupId)) {
        return;
      }

      final imageEntry = _findFile(wallpaperDirectory.entries, fileName);
      if (imageEntry == null ||
          imageEntry.size < 0 ||
          imageEntry.size > _maxLinuxWallpaperBytes) {
        return;
      }
      final bytes = await _downloadFile(
        session,
        remotePath: p.posix.join(wallpaperDirectoryPath, fileName),
        localPath: '${tempDir.path}/wallpaper.png',
        entry: imageEntry,
        maxBytes: _maxLinuxWallpaperBytes,
      );
      if (bytes == null ||
          !_hasPngSignature(bytes) ||
          !session.isCurrent() ||
          !session.canCheck()) {
        return;
      }
      if (!await _isDecodableWallpaper(bytes) ||
          !session.isCurrent() ||
          !session.canCheck()) {
        return;
      }
      await IosWallpaperCache.instance.saveLinuxBytes(
        groupId: session.groupId,
        version: version,
        bytes: bytes,
        canCommit: () => session.isCurrent() && session.canCheck(),
      );
    } catch (error) {
      debugPrint('Sync Linux wallpaper skipped: $error');
    } finally {
      if (tempDir != null) {
        await _deleteTempDirIfUnreferenced(tempDir);
      }
    }
  }

  Future<void> _deleteTempDirIfUnreferenced(Directory tempDir) async {
    if (_pendingDispatches.values
        .any((pending) => pending.tempDir.path == tempDir.path)) {
      return;
    }
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {}
  }

  void _onPendingWallpaperDispatchOutcome(_PendingWallpaperDispatch pending) {
    if (pending.settled) return;
    if (pending.dispatchPending) {
      pending.bufferedOutcome = true;
      return;
    }
    _settlePendingWallpaperDispatch(pending);
  }

  _PendingWallpaperDispatch _registerPendingWallpaperDispatch(
    _ActiveWallpaperSession session,
    int jobId,
    Directory tempDir,
  ) {
    final pending = _PendingWallpaperDispatch(
      owner: this,
      session: session,
      jobId: jobId,
      tempDir: tempDir,
    );
    _pendingDispatches[jobId] = pending;
    session.jobController.registerIosTransferCancelCoordinator(pending);
    pending.terminalListener = (int terminalJobId) {
      if (terminalJobId == pending.jobId) {
        _onPendingWallpaperDispatchOutcome(pending);
      }
    };
    session.jobController
        .registerIosTransferTerminalListener(pending.terminalListener!);
    return pending;
  }

  void _releasePendingWallpaperDispatch(_PendingWallpaperDispatch pending) {
    if (pending.settled) return;
    pending.settled = true;
    if (identical(_pendingDispatches[pending.jobId], pending)) {
      _pendingDispatches.remove(pending.jobId);
    }
    final terminalListener = pending.terminalListener;
    if (terminalListener != null) {
      pending.session.jobController
          .unregisterIosTransferTerminalListener(terminalListener);
    }
    pending.terminalListener = null;
    pending.session.jobController
        .unregisterIosTransferCancelCoordinator(pending);
  }

  void _settlePendingWallpaperDispatch(_PendingWallpaperDispatch pending) {
    if (pending.settled) return;
    _releasePendingWallpaperDispatch(pending);
    unawaited(_deleteTempDirIfUnreferenced(pending.tempDir));
  }

  Entry? _findFile(List<Entry> entries, String name) {
    for (final entry in entries) {
      if (entry.isFile && entry.name == name) return entry;
    }
    return null;
  }

  (String, String)? _parseManifest(List<int> bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) return null;
      final rawVersion = decoded['version'];
      final rawFile = decoded['file'];
      final String version;
      if (rawVersion is String) {
        version = rawVersion.trim();
      } else if (rawVersion is num) {
        version = rawVersion.toString();
      } else {
        return null;
      }
      if (version.isEmpty ||
          version.length > 128 ||
          RegExp(r'[\x00-\x1f]').hasMatch(version) ||
          rawFile is! String ||
          !_isSafePngName(rawFile)) {
        return null;
      }
      return (version, rawFile);
    } catch (_) {
      return null;
    }
  }

  bool _isSafePngName(String name) {
    if (name.isEmpty ||
        name.length > 255 ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains(r'\') ||
        name.contains('\x00') ||
        !name.toLowerCase().endsWith('.png')) {
      return false;
    }
    return RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(name);
  }

  bool _hasPngSignature(List<int> bytes) {
    if (bytes.length < _pngSignature.length) return false;
    for (var index = 0; index < _pngSignature.length; index++) {
      if (bytes[index] != _pngSignature[index]) return false;
    }
    return true;
  }

  Future<bool> _isDecodableWallpaper(List<int> bytes) async {
    if (bytes.length < 24 ||
        bytes[12] != 0x49 ||
        bytes[13] != 0x48 ||
        bytes[14] != 0x44 ||
        bytes[15] != 0x52) {
      return false;
    }
    final width = (bytes[16] << 24) |
        (bytes[17] << 16) |
        (bytes[18] << 8) |
        bytes[19];
    final height = (bytes[20] << 24) |
        (bytes[21] << 16) |
        (bytes[22] << 8) |
        bytes[23];
    if (width <= 0 ||
        height <= 0 ||
        width > _maxWallpaperDimension ||
        height > _maxWallpaperDimension) {
      return false;
    }
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(Uint8List.fromList(bytes));
      final frame = await codec.getNextFrame();
      image = frame.image;
      final decodedWidth = image.width;
      final decodedHeight = image.height;
      return decodedWidth == width &&
          decodedHeight == height &&
          decodedWidth > 0 &&
          decodedHeight > 0 &&
          decodedWidth <= _maxWallpaperDimension &&
          decodedHeight <= _maxWallpaperDimension;
    } catch (_) {
      return false;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  Future<List<int>?> _downloadFile(
    _ActiveWallpaperSession session, {
    required String remotePath,
    required String localPath,
    required Entry entry,
    required int maxBytes,
  }) async {
    if (!session.isCurrent() || !session.canCheck()) return null;
    final remoteEntry = Entry()
      ..name = entry.name
      ..path = remotePath
      ..entryType = 4
      ..size = entry.size;
    final jobId = session.jobController.addTransferJob(remoteEntry, true);
    final pending = _registerPendingWallpaperDispatch(
      session,
      jobId,
      Directory(p.dirname(localPath)),
    );
    final bool accepted;
    try {
      accepted = await session.sendFile(
        jobId: jobId,
        remotePath: remotePath,
        localPath: localPath,
        maxBytes: maxBytes,
      );
    } catch (error) {
      pending.dispatchPending = false;
      if (pending.bufferedOutcome) {
        _settlePendingWallpaperDispatch(pending);
      }
      debugPrint(
        'Download Linux wallpaper dispatch outcome unknown: $error',
      );
      return null;
    }
    pending.dispatchPending = false;
    if (!accepted) {
      _settlePendingWallpaperDispatch(pending);
      _markTransferFailed(session, jobId);
      return null;
    }
    _releasePendingWallpaperDispatch(pending);
    try {
      final completed =
          await _waitForTransfer(session, jobId, maxBytes: maxBytes);
      if (!completed || !session.isCurrent()) {
        _markTransferFailed(session, jobId);
        return null;
      }
      final file = File(localPath);
      if (!await file.exists()) return null;
      final length = await file.length();
      if (length <= 0 || length > maxBytes) return null;
      return file.readAsBytes();
    } catch (error) {
      _markTransferFailed(session, jobId);
      debugPrint('Download Linux wallpaper file failed: $error');
      return null;
    }
  }

  Future<bool> _waitForTransfer(
    _ActiveWallpaperSession session,
    int jobId, {
    required int maxBytes,
  }) {
    final completer = Completer<bool>();
    StreamSubscription<List<JobProgress>>? subscription;
    Timer? pollTimer;
    Timer? timeoutTimer;

    void finish(bool completed, {bool cancel = false}) {
      if (completer.isCompleted) return;
      timeoutTimer?.cancel();
      pollTimer?.cancel();
      unawaited(subscription?.cancel());
      completer.complete(completed);
      if (cancel) {
        unawaited(_cancelTransfer(session, jobId));
      }
    }

    void inspect() {
      if (completer.isCompleted) return;
      if (!session.isCurrent() || !session.canCheck()) {
        finish(false, cancel: true);
        return;
      }
      final index = session.jobController.getJob(jobId);
      if (index != -1) {
        final job = session.jobController.jobTable[index];
        if (job.finishedSize > maxBytes) {
          finish(false, cancel: true);
          return;
        }
        if (job.state == JobState.done) {
          finish(true);
          return;
        }
        if (job.state == JobState.error) {
          finish(false);
          return;
        }
      }
    }

    subscription = session.jobController.jobTable.listen((_) => inspect());
    pollTimer = Timer.periodic(
      _transferPollInterval,
      (_) => inspect(),
    );
    timeoutTimer = Timer(
      _transferTimeout,
      () => finish(false, cancel: true),
    );
    inspect();
    return completer.future;
  }

  Future<void> _cancelTransfer(
    _ActiveWallpaperSession session,
    int jobId,
  ) async {
    try {
      await session.jobController.cancelJobById(jobId);
    } catch (error) {
      debugPrint('Cancel Linux wallpaper transfer $jobId failed: $error');
    }
  }

  void _markTransferFailed(
    _ActiveWallpaperSession session,
    int jobId,
  ) {
    try {
      session.jobController.updateJobStatus(
        jobId,
        error: 'wallpaper_sync_failed',
      );
    } catch (_) {}
  }

  void _loadPendingRefresh() {
    if (_pendingLoaded) return;
    _pendingLoaded = true;
    try {
      final raw = bind.mainGetLocalOption(key: _pendingRefreshOptionKey);
      if (raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      for (final value in decoded) {
        final groupId = value.toString().trim();
        if (groupId.isNotEmpty) _pendingRefresh.add(groupId);
      }
    } catch (error) {
      debugPrint('Load pending Linux wallpaper refresh failed: $error');
    }
  }

  Future<void> _persistPendingRefresh() {
    final values = _pendingRefresh.toList(growable: false)..sort();
    final encoded = jsonEncode(values);
    _pendingWrite = _pendingWrite.then((_) async {
      try {
        await bind.mainSetLocalOption(
          key: _pendingRefreshOptionKey,
          value: encoded,
        );
      } catch (error) {
        debugPrint('Save pending Linux wallpaper refresh failed: $error');
      }
    });
    return _pendingWrite;
  }
}
