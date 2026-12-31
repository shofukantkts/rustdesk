import 'package:flutter/foundation.dart';

/// Logical size (in points) of the long side of the remote cursor on iOS.
const double kIosCursorSizeMin = 12.0;
const double kIosCursorSizeMax = 48.0;
const double kIosCursorSizeDefault = 24.0;
const int kIosCursorSizeDivisions = 36;
const double kIosCursorMaxUpscale = 4.0;

const String kIosCursorSizeGlobalKey = 'ios-cursor-size-global';
const String kIosCursorSizePeerPrefix = 'ios-cursor-size-peer-';

String iosCursorSizePeerKey(String peerId) =>
    '$kIosCursorSizePeerPrefix$peerId';

/// Parses a persisted iOS cursor size.
///
/// Missing, non-numeric and non-finite values return `null` so callers can
/// fall back to the next option source. Finite values are rounded to the
/// nearest point and clamped to the supported range.
double? tryParseIosCursorSize(String? raw) {
  if (raw == null) return null;
  final value = double.tryParse(raw.trim());
  if (value == null || !value.isFinite) return null;
  return normalizeIosCursorSize(value);
}

double normalizeIosCursorSize(double value) {
  if (!value.isFinite) return kIosCursorSizeDefault;
  return value
      .roundToDouble()
      .clamp(kIosCursorSizeMin, kIosCursorSizeMax)
      .toDouble();
}

/// Resolves the cursor size for the current scope.
///
/// Connection scope reads `peer -> global -> default`; global scope reads
/// `global -> default`.
double resolveIosCursorSize({
  required bool perConnection,
  required String peerId,
  required String? Function(String key) readOption,
}) {
  final global = tryParseIosCursorSize(readOption(kIosCursorSizeGlobalKey));
  if (!perConnection) return global ?? kIosCursorSizeDefault;
  final peer = tryParseIosCursorSize(readOption(iosCursorSizePeerKey(peerId)));
  return peer ?? global ?? kIosCursorSizeDefault;
}

typedef IosLocalOptionReader = String? Function(String key);
typedef IosLocalOptionWriter = Future<void> Function(String key, String value);

/// Shared persistence state for iOS cursor sizes.
///
/// Lives outside [IosCursorSizeController] so reopening a connection page
/// immediately sees the latest pending value and writes for the same key stay
/// serialized across controller lifetimes.
class IosCursorSizeStore {
  IosCursorSizeStore._();

  static final IosCursorSizeStore instance = IosCursorSizeStore._();

  final Map<String, Future<void>> _writeChains = <String, Future<void>>{};
  final Map<String, double> _latestValues = <String, double>{};
  final Map<String, int> _latestWriteIds = <String, int>{};
  int _nextWriteId = 0;

  double? latestValue(String key) => _latestValues[key];

  void persist(String key, double value, IosLocalOptionWriter writeOption) {
    final writeId = ++_nextWriteId;
    _latestValues[key] = value;
    _latestWriteIds[key] = writeId;
    final serialized = value.toStringAsFixed(0);
    final previous = _writeChains[key] ?? Future<void>.value();
    late final Future<void> next;
    next = previous.then((_) async {
      try {
        await writeOption(key, serialized);
      } catch (e) {
        if (_latestWriteIds[key] == writeId) {
          _latestValues.remove(key);
        }
        debugPrint('Failed to persist iOS cursor size ($key): $e');
      }
    }).whenComplete(() {
      if (identical(_writeChains[key], next)) {
        _writeChains.remove(key);
        if (_latestWriteIds[key] == writeId) {
          _latestWriteIds.remove(key);
          _latestValues.remove(key);
        }
      }
    });
    _writeChains[key] = next;
  }

  void resetForTest() {
    _nextWriteId = 0;
    _writeChains.clear();
    _latestValues.clear();
    _latestWriteIds.clear();
  }
}

/// Owns the shared cursor size notifier and persists drag results.
///
/// While dragging, the notifier updates in real time; persistence happens on
/// drag end under the key that was active when the drag started (or when the
/// pending value is flushed on scope switch / panel close). Writes for the
/// same key are serialized so a slower earlier write can never overwrite a
/// newer value.
class IosCursorSizeController {
  IosCursorSizeController({
    required this.peerId,
    required this.readOption,
    required this.writeOption,
  });

  final String peerId;
  final IosLocalOptionReader readOption;
  final IosLocalOptionWriter writeOption;

  final ValueNotifier<double> notifier =
      ValueNotifier<double>(kIosCursorSizeDefault);

  bool _perConnection = false;
  bool _disposed = false;
  int _dragGeneration = 0;
  int _activeDragGeneration = 0;
  String? _activeDragKey;
  String? _pendingKey;
  double? _pendingValue;

  bool get perConnection => _perConnection;
  double get value => notifier.value;

  String get currentKey =>
      _perConnection ? iosCursorSizePeerKey(peerId) : kIosCursorSizeGlobalKey;

  void load({required bool perConnection}) {
    _perConnection = perConnection;
    _setNotifier(resolveIosCursorSize(
      perConnection: perConnection,
      peerId: peerId,
      readOption: _readLatest,
    ));
  }

  String? _readLatest(String key) {
    final latest = IosCursorSizeStore.instance.latestValue(key);
    if (latest != null) return latest.toStringAsFixed(0);
    return readOption(key);
  }

  /// Flushes any pending drag value, then switches scope and reloads it.
  void setPerConnection(bool perConnection) {
    flushPending();
    if (_perConnection == perConnection) return;
    load(perConnection: perConnection);
  }

  /// Starts a drag and returns the generation that the matching
  /// [onChanged] / [onChangeEnd] callbacks must carry.
  int onDragStart() {
    flushPending();
    _dragGeneration++;
    _activeDragGeneration = _dragGeneration;
    _activeDragKey = currentKey;
    return _activeDragGeneration;
  }

  void onChanged(double value, {required int dragGeneration}) {
    if (_disposed ||
        dragGeneration == 0 ||
        dragGeneration != _activeDragGeneration) {
      return;
    }
    final next = normalizeIosCursorSize(value);
    final key = _activeDragKey ?? currentKey;
    _pendingKey = key;
    _pendingValue = next;
    _setNotifier(next);
  }

  void onChangeEnd(double value, {required int dragGeneration}) {
    if (_disposed ||
        dragGeneration == 0 ||
        dragGeneration != _activeDragGeneration) {
      return;
    }
    final next = normalizeIosCursorSize(value);
    final key = _activeDragKey ?? currentKey;
    _activeDragGeneration = 0;
    _activeDragKey = null;
    _pendingKey = null;
    _pendingValue = null;
    _setNotifier(next);
    _persist(key, next);
  }

  void flushPending() {
    final key = _pendingKey;
    final value = _pendingValue;
    _pendingKey = null;
    _pendingValue = null;
    if (_activeDragGeneration != 0) {
      _dragGeneration++;
      _activeDragGeneration = 0;
      _activeDragKey = null;
    }
    if (key == null || value == null) return;
    _persist(key, value);
  }

  /// Resets only the current scope to 24 pt.
  void reset() {
    flushPending();
    _dragGeneration++;
    _activeDragGeneration = 0;
    _activeDragKey = null;
    _pendingKey = null;
    _pendingValue = null;
    _setNotifier(kIosCursorSizeDefault);
    _persist(currentKey, kIosCursorSizeDefault);
  }

  void dispose() {
    if (_disposed) return;
    flushPending();
    _disposed = true;
    notifier.dispose();
  }

  void _setNotifier(double value) {
    if (_disposed) return;
    if (notifier.value == value) return;
    notifier.value = value;
  }

  void _persist(String key, double value) {
    if (_disposed) return;
    IosCursorSizeStore.instance.persist(key, value, writeOption);
  }
}

class IosCursorGeometry {
  const IosCursorGeometry({
    required this.scale,
    required this.x,
    required this.y,
  });

  final double scale;
  final double x;
  final double y;

  /// Top-left corner of the drawn (scaled) bitmap in canvas coordinates.
  double get left => x * scale;
  double get top => y * scale;
}

/// Longest side of the non-transparent pixel bounding box in [rgba].
///
/// Returns `null` when the dimensions or buffer length are invalid or the
/// bitmap is fully transparent.
int? computeCursorVisibleMaxDim(
  Uint8List rgba,
  int width,
  int height, {
  int alphaThreshold = 8,
}) {
  if (width <= 0 || height <= 0 || rgba.length != width * height * 4) {
    return null;
  }
  var minX = width;
  var minY = height;
  var maxX = -1;
  var maxY = -1;
  for (var y = 0; y < height; y++) {
    final rowOffset = y * width * 4;
    for (var x = 0; x < width; x++) {
      final alpha = rgba[rowOffset + x * 4 + 3];
      if (alpha > alphaThreshold) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
    }
  }
  if (maxX < 0) return null;
  final visibleWidth = maxX - minX + 1;
  final visibleHeight = maxY - minY + 1;
  return visibleWidth > visibleHeight ? visibleWidth : visibleHeight;
}

/// Geometry for the cursor drawn on the remote canvas (iOS).
///
/// The long side of the bitmap is [sizePt] logical points. The hotspot stays
/// at `(remoteX * canvasScale + canvasX, remoteY * canvasScale + canvasY +
/// adjustY)`.
IosCursorGeometry computeIosCanvasCursorGeometry({
  required int imageWidth,
  required int imageHeight,
  required double hotx,
  required double hoty,
  required double sizePt,
  required double remoteX,
  required double remoteY,
  required double canvasScale,
  required double canvasX,
  required double canvasY,
  required double adjustY,
  int? visibleMaxDim,
}) {
  final maxDim = imageWidth > imageHeight ? imageWidth : imageHeight;
  final effectiveMaxDim =
      (visibleMaxDim != null && visibleMaxDim > 0 && visibleMaxDim <= maxDim)
          ? visibleMaxDim
          : maxDim;
  final rawScale = effectiveMaxDim > 0 ? sizePt / effectiveMaxDim : 1.0;
  final scale = rawScale > kIosCursorMaxUpscale ? kIosCursorMaxUpscale : rawScale;
  return IosCursorGeometry(
    scale: scale,
    x: (remoteX * canvasScale + canvasX) / scale - hotx,
    y: (remoteY * canvasScale + canvasY + adjustY) / scale - hoty,
  );
}

/// Geometry for the cursor preview inside the floating mouse (iOS).
///
/// The hotspot is the widget origin, so the bitmap's top-left is `(-hotx,
/// -hoty)`.
IosCursorGeometry computeIosFloatingCursorGeometry({
  required int imageWidth,
  required int imageHeight,
  required double hotx,
  required double hoty,
  required double sizePt,
  int? visibleMaxDim,
}) {
  final maxDim = imageWidth > imageHeight ? imageWidth : imageHeight;
  final effectiveMaxDim =
      (visibleMaxDim != null && visibleMaxDim > 0 && visibleMaxDim <= maxDim)
          ? visibleMaxDim
          : maxDim;
  final rawScale = effectiveMaxDim > 0 ? sizePt / effectiveMaxDim : 1.0;
  final scale = rawScale > kIosCursorMaxUpscale ? kIosCursorMaxUpscale : rawScale;
  return IosCursorGeometry(scale: scale, x: -hotx, y: -hoty);
}
