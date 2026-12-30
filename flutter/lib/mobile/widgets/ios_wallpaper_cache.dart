import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Persists desktop wallpaper images per host group so the iOS connection
/// list renders clean UU-style host cards (never cluttered app screenshots).
class IosWallpaperCache {
  IosWallpaperCache._();

  static final IosWallpaperCache instance = IosWallpaperCache._();

  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  final Map<String, File> _cache = <String, File>{};
  Directory? _dir;
  bool _initialized = false;

  String _sanitizeKey(String key) {
    final cleaned = key.trim().toLowerCase().replaceAll(
          RegExp(r'[^a-z0-9._-]+'),
          '_',
        );
    return cleaned.isEmpty ? 'default' : cleaned;
  }

  Future<Directory?> _ensureDir() async {
    if (_dir != null) return _dir;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/ios_wallpapers_v2');
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      _dir = dir;
      if (!_initialized) {
        _initialized = true;
        for (final entity in dir.listSync()) {
          if (entity is File &&
              (entity.path.endsWith('.jpg') ||
                  entity.path.endsWith('.jpeg') ||
                  entity.path.endsWith('.png'))) {
            final name = entity.uri.pathSegments.last;
            final dot = name.lastIndexOf('.');
            if (dot > 0) {
              _cache[name.substring(0, dot)] = entity;
            }
          }
        }
        revision.value++;
      }
      return dir;
    } catch (e) {
      debugPrint('IosWallpaperCache init failed: $e');
      return null;
    }
  }

  Future<void> ensureLoaded() async {
    await _ensureDir();
  }

  File? fileForKeys(Iterable<String> keys) {
    if (!_initialized) {
      _ensureDir();
      return null;
    }
    for (final raw in keys) {
      if (raw.trim().isEmpty) continue;
      final file = _cache[_sanitizeKey(raw)];
      if (file != null && file.existsSync()) {
        return file;
      }
    }
    return null;
  }

  Future<String?> targetPathForKey(String key, {String ext = 'jpg'}) async {
    final dir = await _ensureDir();
    if (dir == null) return null;
    return '${dir.path}/${_sanitizeKey(key)}.$ext';
  }

  Future<void> saveCustomFile({
    required Iterable<String> keys,
    required File sourceFile,
  }) async {
    if (!sourceFile.existsSync()) return;
    final bytes = await sourceFile.readAsBytes();
    await saveCustomBytes(
      keys: keys,
      bytes: bytes,
      name: sourceFile.path,
    );
  }

  Future<void> saveCustomBytes({
    required Iterable<String> keys,
    required List<int> bytes,
    String name = '',
  }) async {
    final dir = await _ensureDir();
    if (dir == null) return;
    if (bytes.isEmpty) return;
    final ext = name.toLowerCase().endsWith('.png') ? 'png' : 'jpg';
    for (final raw in keys) {
      if (raw.trim().isEmpty) continue;
      final key = _sanitizeKey(raw);
      final target = File('${dir.path}/$key.$ext');
      await target.writeAsBytes(bytes, flush: false);
      _cache[key] = target;
    }
    revision.value++;
  }

  Future<void> captureFromImage({
    required Iterable<String> keys,
    required ui.Image image,
    bool force = false,
  }) async {
    // Intentionally kept as a no-op: cards should show the desktop wallpaper,
    // not random open-window app screenshots.
  }
}
