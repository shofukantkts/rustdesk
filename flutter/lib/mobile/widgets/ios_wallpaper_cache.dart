import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Persists small desktop wallpaper/frame thumbnails per host so the iOS
/// connection list can render UU-style host cards with live desktop previews.
class IosWallpaperCache {
  IosWallpaperCache._();

  static final IosWallpaperCache instance = IosWallpaperCache._();

  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  final Map<String, File> _cache = <String, File>{};
  final Map<String, DateTime> _lastSaved = <String, DateTime>{};
  Directory? _dir;
  bool _initialized = false;

  static const Duration _minSaveInterval = Duration(seconds: 30);
  static const int _maxWidth = 480;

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
      final dir = Directory('${docs.path}/ios_wallpapers');
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      _dir = dir;
      if (!_initialized) {
        _initialized = true;
        for (final entity in dir.listSync()) {
          if (entity is File && entity.path.endsWith('.png')) {
            final name = entity.uri.pathSegments.last;
            final key = name.substring(0, name.length - 4);
            _cache[key] = entity;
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

  Future<void> captureFromImage({
    required Iterable<String> keys,
    required ui.Image image,
    bool force = false,
  }) async {
    final safeKeys = keys
        .where((k) => k.trim().isNotEmpty)
        .map(_sanitizeKey)
        .toSet()
        .toList();
    if (safeKeys.isEmpty) return;

    final now = DateTime.now();
    if (!force) {
      final primary = safeKeys.first;
      final last = _lastSaved[primary];
      if (last != null && now.difference(last) < _minSaveInterval) {
        return;
      }
    }
    _lastSaved[safeKeys.first] = now;

    final dir = await _ensureDir();
    if (dir == null) return;

    ui.Image? resized;
    try {
      final srcW = image.width.toDouble();
      final srcH = image.height.toDouble();
      if (srcW <= 0 || srcH <= 0) return;
      final targetW = srcW > _maxWidth ? _maxWidth.toDouble() : srcW;
      final targetH = (srcH * targetW / srcW).round().clamp(1, 360);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final paint = ui.Paint()..filterQuality = ui.FilterQuality.medium;
      canvas.drawImageRect(
        image,
        ui.Rect.fromLTWH(0, 0, srcW, srcH),
        ui.Rect.fromLTWH(0, 0, targetW, targetH.toDouble()),
        paint,
      );
      final picture = recorder.endRecording();
      resized = await picture.toImage(targetW.round(), targetH);
      picture.dispose();
      final byteData =
          await resized.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return;
      final bytes = byteData.buffer.asUint8List();
      for (final key in safeKeys) {
        final file = File('${dir.path}/$key.png');
        await file.writeAsBytes(bytes, flush: false);
        _cache[key] = file;
      }
      revision.value++;
    } catch (e) {
      debugPrint('IosWallpaperCache capture failed: $e');
    } finally {
      resized?.dispose();
    }
  }
}
