import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

const _customWallpaperPrefix = 'custom__';
const _linuxWallpaperPrefix = 'linux__';
const _wallpaperExtensions = <String>{'jpg', 'jpeg', 'png'};
const _pngSignature = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

class _WallpaperEntry {
  const _WallpaperEntry({
    required this.file,
    required this.revision,
    this.version,
  });

  final File file;
  final int revision;
  final String? version;
}

class _ParsedWallpaperName {
  const _ParsedWallpaperName({
    required this.source,
    required this.key,
    required this.revision,
    this.ext = '',
    this.version,
  });

  final String source;
  final String key;
  final int revision;
  final String ext;
  final String? version;
}

/// Persists desktop wallpaper images per host group so the iOS connection
/// list renders clean UU-style host cards (never cluttered app screenshots).
class IosWallpaperCache {
  IosWallpaperCache._();

  IosWallpaperCache.forTesting(Directory directory) : _dir = directory;

  static final IosWallpaperCache instance = IosWallpaperCache._();

  static final RegExp _customNamePattern =
      RegExp(r'^custom__(.+)__r(\d+)\.(png|jpe?g)$');
  static final RegExp _linuxNamePattern =
      RegExp(r'^linux__(.+)__v([A-Za-z0-9_-]+)__r(\d+)\.png$');

  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  final Map<String, _WallpaperEntry> _custom = <String, _WallpaperEntry>{};
  final Map<String, _WallpaperEntry> _linux = <String, _WallpaperEntry>{};
  final Map<String, List<_WallpaperEntry>> _legacy =
      <String, List<_WallpaperEntry>>{};
  final Map<String, int> _customWriteEpoch = <String, int>{};
  Directory? _dir;
  Future<Directory?>? _initializing;
  bool _initialized = false;
  int _lastRevision = 0;
  Future<void> _writeTail = Future<void>.value();

  String _sanitizeKey(String key) {
    final cleaned = key.trim().toLowerCase().replaceAll(
          RegExp(r'[^a-z0-9._-]+'),
          '_',
        );
    return cleaned.isEmpty ? 'default' : cleaned;
  }

  Future<Directory?> _ensureDir() {
    final current = _dir;
    if (current != null) {
      if (!_initialized) _scan(current);
      return Future<Directory?>.value(current);
    }
    final inFlight = _initializing;
    if (inFlight != null) return inFlight;
    final future = _initDir();
    _initializing = future;
    return future.whenComplete(() {
      if (identical(_initializing, future)) _initializing = null;
    });
  }

  Future<Directory?> _initDir() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/ios_wallpapers_v2');
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      _dir = dir;
      _scan(dir);
      return dir;
    } catch (error) {
      debugPrint('IosWallpaperCache init failed: $error');
      return null;
    }
  }

  void _scan(Directory dir) {
    if (_initialized) return;
    _initialized = true;
    _custom.clear();
    _linux.clear();
    _legacy.clear();
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final parsed = _parseName(entity.uri.pathSegments.last);
        if (parsed == null) continue;
        if (parsed.source == 'custom') {
          _putNewest(
            _custom,
            parsed.key,
            _WallpaperEntry(file: entity, revision: parsed.revision),
          );
        } else if (parsed.source == 'linux') {
          _putNewest(
            _linux,
            parsed.key,
            _WallpaperEntry(
              file: entity,
              revision: parsed.revision,
              version: parsed.version,
            ),
          );
        } else {
          final entries = _legacy.putIfAbsent(parsed.key, () => []);
          entries.add(_WallpaperEntry(file: entity, revision: 0));
        }
        if (parsed.revision > _lastRevision) {
          _lastRevision = parsed.revision;
        }
      }
      for (final entries in _legacy.values) {
        entries.sort(_compareLegacy);
      }
    } catch (error) {
      debugPrint('IosWallpaperCache scan failed: $error');
    }
    revision.value++;
  }

  void _putNewest(
    Map<String, _WallpaperEntry> entries,
    String key,
    _WallpaperEntry candidate,
  ) {
    final existing = entries[key];
    if (existing == null ||
        candidate.revision > existing.revision ||
        (candidate.revision == existing.revision &&
            candidate.file.path.compareTo(existing.file.path) < 0)) {
      entries[key] = candidate;
    }
  }

  _ParsedWallpaperName? _parseName(String name) {
    final custom = _customNamePattern.firstMatch(name);
    if (custom != null) {
      return _ParsedWallpaperName(
        source: 'custom',
        key: custom.group(1)!,
        revision: int.tryParse(custom.group(2)!) ?? 0,
        ext: custom.group(3)!.toLowerCase(),
      );
    }
    final linux = _linuxNamePattern.firstMatch(name);
    if (linux != null) {
      String? version;
      try {
        version = utf8.decode(base64Url.decode(
          base64Url.normalize(linux.group(2)!),
        ));
      } catch (_) {
        return null;
      }
      return _ParsedWallpaperName(
        source: 'linux',
        key: linux.group(1)!,
        revision: int.tryParse(linux.group(3)!) ?? 0,
        ext: 'png',
        version: version,
      );
    }
    if (name.startsWith(_customWallpaperPrefix) ||
        name.startsWith(_linuxWallpaperPrefix)) {
      return null;
    }
    final dot = name.lastIndexOf('.');
    if (dot <= 0) return null;
    final ext = name.substring(dot + 1).toLowerCase();
    if (!_wallpaperExtensions.contains(ext)) return null;
    return _ParsedWallpaperName(
      source: 'legacy',
      key: _sanitizeKey(name.substring(0, dot)),
      revision: 0,
      ext: ext,
    );
  }

  int _compareLegacy(_WallpaperEntry left, _WallpaperEntry right) {
    var leftModified = 0;
    var rightModified = 0;
    try {
      leftModified = left.file.lastModifiedSync().millisecondsSinceEpoch;
    } catch (_) {}
    try {
      rightModified = right.file.lastModifiedSync().millisecondsSinceEpoch;
    } catch (_) {}
    final modifiedCompare = rightModified.compareTo(leftModified);
    if (modifiedCompare != 0) return modifiedCompare;
    return left.file.uri.pathSegments.last
        .compareTo(right.file.uri.pathSegments.last);
  }

  Future<void> ensureLoaded() async {
    await _ensureDir();
  }

  File? fileForGroup(
    String groupId, {
    Iterable<String> legacyKeys = const <String>[],
  }) {
    final currentDir = _dir;
    if (!_initialized) {
      if (currentDir != null) {
        _scan(currentDir);
      } else {
        unawaited(_ensureDir());
        return null;
      }
    }
    final key = _sanitizeKey(groupId);
    final custom = _custom[key];
    if (custom != null && custom.file.existsSync()) return custom.file;
    final linux = _linux[key];
    if (linux != null && linux.file.existsSync()) return linux.file;

    final candidates = <_WallpaperEntry>[];
    final seenKeys = <String>{};
    for (final candidate in <String>[groupId, ...legacyKeys]) {
      if (candidate.trim().isEmpty) continue;
      final candidateKey = _sanitizeKey(candidate);
      if (!seenKeys.add(candidateKey)) continue;
      candidates.addAll(_legacy[candidateKey] ?? const <_WallpaperEntry>[]);
    }
    candidates.removeWhere((entry) => !entry.file.existsSync());
    if (candidates.isEmpty) return null;
    candidates.sort(_compareLegacy);
    return candidates.first.file;
  }

  bool hasCustomForGroup(String groupId) {
    final custom = _custom[_sanitizeKey(groupId)];
    return custom != null && custom.file.existsSync();
  }

  String? linuxVersionForGroup(String groupId) {
    final linux = _linux[_sanitizeKey(groupId)];
    if (linux == null ||
        linux.version == null ||
        !linux.file.existsSync() ||
        linux.file.lengthSync() <= 0) {
      return null;
    }
    return linux.version;
  }

  Future<bool> saveCustomFile({
    required String groupId,
    required File sourceFile,
  }) async {
    if (!sourceFile.existsSync()) return false;
    final bytes = await sourceFile.readAsBytes();
    return saveCustomBytes(
      groupId: groupId,
      bytes: bytes,
      name: sourceFile.path,
    );
  }

  Future<bool> saveCustomBytes({
    required String groupId,
    required List<int> bytes,
    String name = '',
  }) {
    if (bytes.isEmpty) return Future<bool>.value(false);
    final key = _sanitizeKey(groupId);
    final writeEpoch = (_customWriteEpoch[key] ?? 0) + 1;
    _customWriteEpoch[key] = writeEpoch;
    return _serialize(() async {
      if (bytes.isEmpty) return false;
      final dir = await _ensureDir();
      if (dir == null) return false;
      final ext = name.toLowerCase().endsWith('.png') ? 'png' : 'jpg';
      final wallpaperRevision = _nextRevision();
      final target = File(
        '${dir.path}/$_customWallpaperPrefix$key'
        '__r$wallpaperRevision.$ext',
      );
      if (!await _writeAtomically(dir, target, bytes)) return false;

      final previous = fileForGroup(groupId);
      _custom[key] = _WallpaperEntry(
        file: target,
        revision: wallpaperRevision,
      );
      await _evict(previous);
      revision.value++;
      await _cleanupSource(dir, key, 'custom', target.path);
      return true;
    });
  }

  Future<bool> saveLinuxBytes({
    required String groupId,
    required String version,
    required List<int> bytes,
    bool Function()? canCommit,
  }) {
    final cleanVersion = version.trim();
    final key = _sanitizeKey(groupId);
    final customWriteEpoch = _customWriteEpoch[key] ?? 0;
    if (cleanVersion.isEmpty ||
        !_hasPngSignature(bytes) ||
        bytes.length > 4 * 1024 * 1024) {
      return Future<bool>.value(false);
    }
    return _serialize(() async {
      final dir = await _ensureDir();
      if (dir == null) return false;
      final wallpaperRevision = _nextRevision();
      final encodedVersion =
          base64Url.encode(utf8.encode(cleanVersion)).replaceAll('=', '');
      final target = File(
        '${dir.path}/$_linuxWallpaperPrefix$key'
        '__v${encodedVersion}__r$wallpaperRevision.png',
      );
      if (!await _writeAtomically(
        dir,
        target,
        bytes,
        canCommit: () =>
            (canCommit == null || canCommit()) &&
            (_customWriteEpoch[key] ?? 0) == customWriteEpoch &&
            _custom[key]?.file.existsSync() != true,
      )) {
        return false;
      }

      final previous = fileForGroup(groupId);
      _linux[key] = _WallpaperEntry(
        file: target,
        revision: wallpaperRevision,
        version: cleanVersion,
      );
      await _evict(previous);
      revision.value++;
      await _cleanupSource(dir, key, 'linux', target.path);
      return true;
    });
  }

  Future<bool> clearCustom(String groupId) {
    return _serialize(() async {
      final dir = await _ensureDir();
      if (dir == null) return false;
      final key = _sanitizeKey(groupId);
      final previous = fileForGroup(groupId);
      _custom.remove(key);
      await _evict(previous);
      revision.value++;
      await _cleanupSource(dir, key, 'custom', null);
      return true;
    });
  }

  Future<bool> _serialize(Future<bool> Function() action) {
    final completer = Completer<bool>();
    _writeTail = _writeTail.then<void>((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  int _nextRevision() {
    final now = DateTime.now().microsecondsSinceEpoch;
    _lastRevision = now > _lastRevision ? now : _lastRevision + 1;
    return _lastRevision;
  }

  Future<bool> _writeAtomically(
    Directory dir,
    File target,
    List<int> bytes, {
    bool Function()? canCommit,
  }) async {
    final temp = File(
      '${dir.path}/.wallpaper_${pid}_${_nextRevision()}.tmp',
    );
    try {
      await temp.writeAsBytes(bytes, flush: true);
      if (await temp.length() != bytes.length) {
        await _deleteIfExists(temp);
        return false;
      }
      if (canCommit != null && !canCommit()) {
        await _deleteIfExists(temp);
        return false;
      }
      if (target.existsSync()) {
        await _deleteIfExists(temp);
        return false;
      }
      await temp.rename(target.path);
      return true;
    } catch (error) {
      await _deleteIfExists(temp);
      debugPrint('IosWallpaperCache write failed: $error');
      return false;
    }
  }

  Future<void> _cleanupSource(
    Directory dir,
    String key,
    String source,
    String? keepPath,
  ) async {
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File || entity.path == keepPath) continue;
        final parsed = _parseName(entity.uri.pathSegments.last);
        if (parsed == null || parsed.source != source || parsed.key != key) {
          continue;
        }
        await _deleteIfExists(entity);
      }
    } catch (error) {
      debugPrint('IosWallpaperCache cleanup failed: $error');
    }
  }

  Future<void> _evict(File? file) async {
    if (file == null) return;
    try {
      await FileImage(file).evict();
    } catch (error) {
      debugPrint('IosWallpaperCache eviction failed: $error');
    }
  }

  Future<void> _deleteIfExists(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (error) {
      debugPrint('IosWallpaperCache delete failed: $error');
    }
  }

  bool _hasPngSignature(List<int> bytes) {
    if (bytes.length < _pngSignature.length) return false;
    for (var index = 0; index < _pngSignature.length; index++) {
      if (bytes[index] != _pngSignature[index]) return false;
    }
    return true;
  }
}
