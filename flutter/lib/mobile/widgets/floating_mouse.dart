// This floating mouse widget simulates a physical mouse when connecting from mobile to desktop in touch mode.

import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/ios_canvas_gesture_recognizer.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/utils/ios_cursor_size.dart';
import 'package:flutter_hbb/utils/ios_canvas_geometry.dart';
import 'package:flutter_hbb/utils/image.dart';
import 'package:provider/provider.dart';

const int _kDotCount = 60;
const double _kDotAngle = 2 * pi / _kDotCount;
final Color _kDefaultColor = Colors.grey.withOpacity(0.7);
final Color _kDefaultHighlightColor = Colors.white24.withOpacity(0.7);
final Color _kTapDownColor = Colors.blue.withOpacity(0.7);
const double _baseMouseWidth = 112.0;
const double _baseMouseHeight = 138.0;
const double _kShowPressedScale = 1.2;
const double kScaleMax = 1.8;
const double kScaleMin = 0.8;

double? _tryParseCoordinateFromEvt(Map<String, dynamic>? evt, String key) {
  if (evt == null) return null;
  final coord = evt[key];
  if (coord == null) return null;
  return double.tryParse(coord);
}

@visibleForTesting
void scheduleFloatingMouseInit({
  required bool Function() isMounted,
  required VoidCallback callback,
}) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (isMounted()) callback();
  });
}

class FloatingMouse extends StatefulWidget {
  final FFI ffi;
  final ValueListenable<double>? iosCursorSize;
  const FloatingMouse({
    super.key,
    required this.ffi,
    this.iosCursorSize,
  });

  @override
  State<FloatingMouse> createState() => _FloatingMouseState();
}

class _IosFloatingPress {
  const _IosFloatingPress({
    required this.button,
    required this.token,
    required this.round,
    required this.epoch,
  });

  final MouseButtons button;
  final int token;
  final IosInputRound round;
  final int epoch;
}

@visibleForTesting
class IosFloatingPointerTracker {
  final Map<int, ({MouseButtons button, int? token})> _presses = {};

  void down(int pointer, MouseButtons button, int? token) {
    _presses[pointer] = (button: button, token: token);
  }

  ({MouseButtons button, int? token})? up(int pointer) =>
      _presses.remove(pointer);

  ({MouseButtons button, int token})? upWithToken(int pointer) {
    final press = _presses.remove(pointer);
    final token = press?.token;
    if (press == null || token == null) return null;
    return (button: press.button, token: token);
  }

  bool holds(MouseButtons button) =>
      _presses.values.any((press) => press.button == button);
}

/// Serializes iOS floating mouse button presses with local interaction epochs.
class IosFloatingButtonController {
  IosFloatingButtonController({
    required IosInputSerialQueue queue,
    required bool Function() canControl,
    required bool Function(IosInputRound round) isRoundAlive,
    required Future<void> Function(IosInputRound round, MouseButtons button)
        sendDown,
    required Future<void> Function(IosInputRound round, MouseButtons button)
        sendUp,
  })  : _queue = queue,
        _canControl = canControl,
        _isRoundAlive = isRoundAlive,
        _sendDown = sendDown,
        _sendUp = sendUp;

  final IosInputSerialQueue _queue;
  final bool Function() _canControl;
  final bool Function(IosInputRound round) _isRoundAlive;
  final Future<void> Function(IosInputRound round, MouseButtons button)
      _sendDown;
  final Future<void> Function(IosInputRound round, MouseButtons button) _sendUp;

  final Map<MouseButtons, _IosFloatingPress> _latestPresses = {};
  final Map<int, _IosFloatingPress> _pressesByToken = {};
  final Map<int, _IosFloatingPress> _activePresses = {};
  int _nextPressToken = 1;
  int _epoch = 0;

  int get epoch => _epoch;

  int down(
    MouseButtons button,
    IosInputRound round, {
    required Future<bool> Function() prepare,
  }) {
    final press = _IosFloatingPress(
      button: button,
      token: _nextPressToken++,
      round: round,
      epoch: _epoch,
    );
    _latestPresses[button] = press;
    _pressesByToken[press.token] = press;
    _queue.enqueue(() async {
      if (!_isPressCurrent(press) || !_canControl()) return;
      if (!await prepare()) return;
      if (!_isPressCurrent(press) || !_canControl()) return;
      _activePresses[press.token] = press;
      await _sendDown(press.round, press.button);
    });
    return press.token;
  }

  void up(MouseButtons button, {int? token, bool strict = false}) {
    if (strict && token == null) return;
    final press = token != null
        ? _pressesByToken.remove(token)
        : _latestPresses.remove(button);
    if (press == null) return;
    if (identical(_latestPresses[press.button], press)) {
      _latestPresses.remove(press.button);
    }
    _enqueueUp(press);
  }

  void _enqueueUp(_IosFloatingPress press) {
    _queue.enqueue(() async {
      if (_activePresses.remove(press.token) == null) return;
      if (!_isRoundAlive(press.round)) return;
      await _sendUp(press.round, press.button);
    });
  }

  /// Invalidates pending presses and releases buttons already sent down.
  void invalidate() {
    _epoch++;
    _latestPresses.clear();
    _pressesByToken.clear();
    for (final press in _activePresses.values.toList(growable: false)) {
      _enqueueUp(press);
    }
  }

  bool _isPressCurrent(_IosFloatingPress press) =>
      press.epoch == _epoch && _isRoundAlive(press.round);
}

class _CanvasScrollState {
  static const double speedPressed = 3.0;
  final CanvasModel canvasModel;
  final Offset? Function({required bool send})? onTick;
  final int _intervalMillis = 30;
  Timer? _timer;
  double _dx = 0;
  double _dy = 0;
  double _speed = 1.0;
  Rect _displayRect = Rect.zero;

  _CanvasScrollState({required this.canvasModel, this.onTick});

  double get step => 5.0 * canvasModel.scale;

  set scrollX(double speed) {
    _dx = step;
    setSpeed(speed);
  }

  set scrollY(double speed) {
    _dy = step;
    setSpeed(speed);
  }

  void tryCancel() {
    _dx = 0;
    _dy = 0;
    if (_timer == null) return;
    _timer?.cancel();
    _timer = null;
  }

  void setPressedSpeed() {
    setSpeed(_speed > 0
        ? _CanvasScrollState.speedPressed
        : -_CanvasScrollState.speedPressed);
  }

  void setReleasedSpeed() {
    setSpeed(_speed > 0 ? 1.0 : -1.0);
  }

  void setSpeed(double newSpeed) {
    _speed = newSpeed;
    if (_speed > 0) {
      _speed = _speed.clamp(0.1, 10.0);
    } else {
      _speed = _speed.clamp(-10.0, -0.1);
    }
    if (_dx != 0) {
      _dx = step * _speed;
    } else if (_dy != 0) {
      _dy = step * _speed;
    }
  }

  void tryStart(Rect displayRect) {
    _displayRect = displayRect;
    if (_timer != null) return;
    _timer = Timer.periodic(Duration(milliseconds: _intervalMillis), (timer) {
      if (_dx == 0 && _dy == 0) {
        tryCancel();
        return;
      }
      final before = onTick?.call(send: false);
      if (before == null) {
        tryCancel();
        return;
      }
      final dx = _clampPanX(_dx, before);
      final dy = _clampPanY(_dy, before);
      if (dx == 0 && dy == 0) {
        tryCancel();
        return;
      }
      if (dx != 0) {
        canvasModel.panX(dx);
      }
      if (dy != 0) {
        canvasModel.panY(dy);
      }
      final after = onTick?.call(send: false);
      if (after == null || after == before) {
        tryCancel();
        return;
      }
      if (isIOS) {
        onTick?.call(send: true);
      }
      if (dx != _dx || dy != _dy) {
        tryCancel();
      }
    });
  }

  double _clampPanX(double dx, Offset remotePosition) {
    if (dx == 0) return 0;
    final s = canvasModel.scale;
    if (!s.isFinite || s <= 0) return 0;
    if (isIOS && canvasModel.iosUnifiedViewportEnabled) {
      final image = canvasModel.parent.target?.imageModel.image;
      if (image == null) return 0;
      final size = canvasModel.getSize();
      if (size.width <= 0 || size.height <= 0) return 0;
      final display = iosLogicalDisplaySize(
        bitmapWidth: image.width.toDouble(),
        bitmapHeight: image.height.toDouble(),
        linuxDisplayScale: canvasModel.iosDisplayScale,
      );
      final scaledWidth = display.width * s;
      if (scaledWidth <= size.width) return 0;
      final isPortrait = (canvasModel.iosWindowOrientation ??
              (size.height >= size.width
                  ? Orientation.portrait
                  : Orientation.landscape)) ==
          Orientation.portrait;
      final bounds = iosRestingAxisBounds(
        viewportAxis: size.width,
        scaledAxis: scaledWidth,
        isVertical: false,
        isPortrait: isPortrait,
      );
      final x = remotePosition.dx.truncateToDouble();
      final edgeDx = dx > 0
          ? (x - _displayRect.left) * s
          : (x - (_displayRect.right - 1)) * s;
      final clamped =
          dx > 0 ? max(0.0, min(dx, edgeDx)) : min(0.0, max(dx, edgeDx));
      if (clamped == 0) return 0;
      final remaining =
          dx > 0 ? bounds.max - canvasModel.x : bounds.min - canvasModel.x;
      return dx > 0
          ? max(0.0, min(clamped, remaining))
          : min(0.0, max(clamped, remaining));
    }
    final x = remotePosition.dx.truncateToDouble();
    final edgeDx = dx > 0
        ? (x - _displayRect.left) * s
        : (x - (_displayRect.right - 1)) * s;
    final clamped =
        dx > 0 ? max(0.0, min(dx, edgeDx)) : min(0.0, max(dx, edgeDx));
    if (clamped == 0 || !isIOS) return clamped;
    final image = canvasModel.parent.target?.imageModel.image;
    if (image == null) return 0;
    final size = canvasModel.getSize();
    final scaledWidth = image.width * s;
    if (scaledWidth <= size.width) return 0;
    final minX = size.width - scaledWidth;
    final remaining = dx > 0 ? -canvasModel.x : minX - canvasModel.x;
    return dx > 0
        ? max(0.0, min(clamped, remaining))
        : min(0.0, max(clamped, remaining));
  }

  double _clampPanY(double dy, Offset remotePosition) {
    if (dy == 0) return 0;
    final s = canvasModel.scale;
    if (!s.isFinite || s <= 0) return 0;
    if (isIOS && canvasModel.iosUnifiedViewportEnabled) {
      final image = canvasModel.parent.target?.imageModel.image;
      if (image == null) return 0;
      final size = canvasModel.getSize();
      if (size.width <= 0 || size.height <= 0) return 0;
      final display = iosLogicalDisplaySize(
        bitmapWidth: image.width.toDouble(),
        bitmapHeight: image.height.toDouble(),
        linuxDisplayScale: canvasModel.iosDisplayScale,
      );
      final scaledHeight = display.height * s;
      if (scaledHeight <= size.height) return 0;
      final isPortrait = (canvasModel.iosWindowOrientation ??
              (size.height >= size.width
                  ? Orientation.portrait
                  : Orientation.landscape)) ==
          Orientation.portrait;
      final bounds = iosRestingAxisBounds(
        viewportAxis: size.height,
        scaledAxis: scaledHeight,
        isVertical: true,
        isPortrait: isPortrait,
      );
      final y = remotePosition.dy.truncateToDouble();
      final edgeDy = dy > 0
          ? (y - _displayRect.top) * s
          : (y - (_displayRect.bottom - 1)) * s;
      final clamped =
          dy > 0 ? max(0.0, min(dy, edgeDy)) : min(0.0, max(dy, edgeDy));
      if (clamped == 0) return 0;
      final remaining =
          dy > 0 ? bounds.max - canvasModel.y : bounds.min - canvasModel.y;
      return dy > 0
          ? max(0.0, min(clamped, remaining))
          : min(0.0, max(clamped, remaining));
    }
    final y = remotePosition.dy.truncateToDouble();
    final edgeDy = dy > 0
        ? (y - _displayRect.top) * s
        : (y - (_displayRect.bottom - 1)) * s;
    final clamped =
        dy > 0 ? max(0.0, min(dy, edgeDy)) : min(0.0, max(dy, edgeDy));
    if (clamped == 0 || !isIOS) return clamped;
    final image = canvasModel.parent.target?.imageModel.image;
    if (image == null) return 0;
    final size = canvasModel.getSize();
    final scaledHeight = image.height * s;
    if (scaledHeight <= size.height) return 0;
    final adjust = canvasModel.getAdjustY();
    final minY = size.height - scaledHeight - adjust;
    final maxY = -adjust;
    final remaining = dy > 0 ? maxY - canvasModel.y : minY - canvasModel.y;
    return dy > 0
        ? max(0.0, min(clamped, remaining))
        : min(0.0, max(clamped, remaining));
  }
}

class _FloatingMouseState extends State<FloatingMouse> {
  Rect? _lastBlockedRect;
  final GlobalKey _scrollWheelUpKey = GlobalKey();
  final GlobalKey _scrollWheelDownKey = GlobalKey();
  final GlobalKey _mouseWidgetKey = GlobalKey();
  late final IosFloatingButtonController _floatingButtons;

  Offset _position = Offset.zero;
  bool _isInitialized = false;
  double _baseMouseScale = 1.0;
  double _mouseScale = 1.0;
  bool _isExpanded = true;
  bool _isScrolling = false;
  Offset? _scrollCenter;
  double _snappedPointerAngle = 0.0;
  double? _lastSnappedAngle;
  late final _CanvasScrollState _canvasScrollState;
  Orientation? _previousOrientation;
  Timer? _collapseTimer;
  late final VirtualMouseMode _virtualMouseMode;

  void _resetCollapseTimer() {
    _collapseTimer?.cancel();
    if (_isExpanded) {
      _collapseTimer = Timer(const Duration(seconds: 7), () {
        if (mounted && _isExpanded) {
          final minMouseScale = (_baseMouseScale * 0.3);
          setState(() {
            _mouseScale = minMouseScale;
            _isExpanded = false;
            _position += _expandOffset;
            _cancelFloatingInteractions();
          });
        }
      });
    }
  }

  double get mouseWidth => _baseMouseWidth * _mouseScale;
  double get mouseHeight => _baseMouseHeight * _mouseScale;

  InputModel get _inputModel => widget.ffi.inputModel;
  CursorModel get _cursorModel => widget.ffi.cursorModel;
  CanvasModel get _canvasModel => widget.ffi.canvasModel;

  Offset get _expandOffset =>
      Offset(84 * _baseMouseScale, 12 * _baseMouseScale);

  @override
  void initState() {
    super.initState();
    _virtualMouseMode = widget.ffi.ffiModel.virtualMouseMode;
    _virtualMouseMode.addListener(_onVirtualMouseModeChanged);
    _floatingButtons = IosFloatingButtonController(
      queue: _inputModel.iosInputQueue,
      canControl: () => _iosCanControlFloating,
      isRoundAlive: _inputModel.isIosInputRoundAlive,
      sendDown: (round, button) => _inputModel.sendIosButton('down', button,
          expectedRound: round.rustConnectionRound),
      sendUp: (round, button) => _inputModel.sendIosButton('up', button,
          expectedRound: round.rustConnectionRound),
    );
    _canvasScrollState =
        _CanvasScrollState(canvasModel: _canvasModel, onTick: _onCanvasScrollTick);
    _cursorModel.blockEvents = false;
    scheduleFloatingMouseInit(
      isMounted: () => mounted,
      callback: () {
        _resetPosition();
        _resetCollapseTimer();
      },
    );
  }

  void _onVirtualMouseModeChanged() {
    if (mounted) {
      setState(() {
        if (_virtualMouseMode.showVirtualMouse) {
          _isExpanded = true;
          _resetCollapseTimer();
        } else {
          _cancelFloatingInteractions(clearBlockedRect: true);
        }
      });
      if (_virtualMouseMode.showVirtualMouse) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _updateBlockedRect();
        });
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final currentOrientation = MediaQuery.of(context).orientation;
    if (_previousOrientation != null &&
        _previousOrientation != currentOrientation) {
      _resetPosition();
    }
    _previousOrientation = currentOrientation;
  }

  void _resetPosition() {
    setState(() {
      final size = MediaQuery.of(context).size;
      _position = Offset(
        (size.width - _baseMouseWidth * _mouseScale) / 2,
        (size.height - _baseMouseHeight * _mouseScale) / 2,
      );
      _isInitialized = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateBlockedRect();
    });
  }

  @override
  void dispose() {
    _cancelFloatingInteractions(clearBlockedRect: true);
    _virtualMouseMode.removeListener(_onVirtualMouseModeChanged);
    _collapseTimer?.cancel();
    super.dispose();
  }

  void _cancelFloatingInteractions({bool clearBlockedRect = false}) {
    _invalidateFloatingButtons();
    _canvasScrollState.tryCancel();
    _isScrolling = false;
    _scrollCenter = null;
    _lastSnappedAngle = null;
    _cursorModel.blockEvents = false;
    if (clearBlockedRect) {
      _clearBlockedRect();
    }
  }

  void _invalidateFloatingButtons() {
    _floatingButtons.invalidate();
  }

  void _updateBlockedRect() {
    final context = _mouseWidgetKey.currentContext;
    if (context == null) return;
    final renderBox = context.findRenderObject() as RenderBox?;
    if (renderBox == null || !renderBox.attached) return;

    final newRect = renderBox.localToGlobal(Offset.zero) & renderBox.size;

    if (_lastBlockedRect != null) {
      _cursorModel.removeBlockedRect(_lastBlockedRect!);
    }
    _cursorModel.addBlockedRect(newRect);
    _lastBlockedRect = newRect;
  }

  void _clearBlockedRect() {
    final rect = _lastBlockedRect;
    if (rect == null) return;
    _cursorModel.removeBlockedRect(rect);
    _lastBlockedRect = null;
  }

  /// Converts a position in the floating mouse's Stack coordinates into the
  /// parent canvas Stack's local coordinates using the actual render boxes.
  Offset _hotspotLocalFor(Offset position) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.attached) return position;
    final global = renderObject.localToGlobal(position);
    final parent = renderObject.parent;
    if (parent is RenderBox && parent.attached) {
      return parent.globalToLocal(global);
    }
    return global;
  }

  Offset _hotspotGlobalFor(Offset position) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.attached) return position;
    return renderObject.localToGlobal(position);
  }

  static Offset? _getPositionFromMouseRetEvt(Map<String, dynamic>? evt) {
    final x = _tryParseCoordinateFromEvt(evt, 'x');
    final y = _tryParseCoordinateFromEvt(evt, 'y');
    if (x == null || y == null) {
      return null;
    }
    return Offset(x, y);
  }

  // Returns true if [value] is within 2.01 pixels of [edge].
  // We need this near check because it can make the auto scroll easier to trigger and control.
  bool _isValueNearEdge(double edge, double value) {
    return (value - edge).abs() < 2.01;
  }

  bool _isValueAtEdge(double edge, double value) {
    return (value - edge).abs() < 0.01;
  }

  bool _isValueAtOrOutsideEdge(double edge, double? value) {
    // If value is null, then consider it outside the edge.
    return value == null || isDoubleEqual(value, edge);
  }

  // If the mouse is very close to the edge of the display,
  // we can only start auto scroll when the mouse is at the edge of the screen.
  bool _shouldAutoScrollIfCursorNearRemoteEdge(double remoteEdge,
      double remoteValue, double localEdge, double localValue) {
    if ((remoteEdge - remoteValue).abs() < 100.0) {
      if (!_isValueAtEdge(localEdge, localValue)) {
        return false;
      }
    }
    return true;
  }

  bool get _iosCanControlFloating {
    final ffiModel = widget.ffi.ffiModel;
    return !ffiModel.viewOnly && ffiModel.keyboard && !_inputModel.isViewCamera;
  }

  Offset? _mapAndMaybeSendHotspot(Offset position, {required bool send}) {
    if (!isIOS) {
      final global = _hotspotGlobalFor(position);
      final evt = send
          ? _inputModel.handleMouse(
              InputModel.getMouseEventMove(), global,
              moveCanvas: false)
          : _inputModel.processEventToPeer(
              InputModel.getMouseEventMove(), global,
              moveCanvas: false);
      return _getPositionFromMouseRetEvt(evt);
    }
    final local = _hotspotLocalFor(position);
    final remote = _cursorModel.getIosTapPixel(local);
    if (send && remote != null) {
      final round = _inputModel.captureIosInputRound();
      final remoteX = remote.dx.truncateToDouble();
      final remoteY = remote.dy.truncateToDouble();
      if (_iosCanControlFloating) {
        _cursorModel.moveLocalToRemote(remoteX, remoteY);
      }
      _inputModel.iosInputQueue.enqueue(() async {
        if (!_inputModel.isIosInputRoundAlive(round)) return;
        await _inputModel.moveMouse(remoteX, remoteY,
            expectedRound: round.rustConnectionRound);
      });
    }
    return remote;
  }

  Offset? _onCanvasScrollTick({required bool send}) {
    if (!mounted) return null;
    return _mapAndMaybeSendHotspot(_position, send: send);
  }

  int? _floatingButtonDown(MouseButtons button) {
    if (!isIOS) {
      _inputModel.tapDown(button);
      return null;
    }
    if (!_iosCanControlFloating) return null;
    final round = _inputModel.captureIosInputRound();
    final local = _hotspotLocalFor(_position);
    final global = _hotspotGlobalFor(_position);
    return _floatingButtons.down(button, round, prepare: () async {
      final pixel = _cursorModel.getIosTapPixel(local);
      if (pixel == null || _cursorModel.shouldBlockGlobal(global)) {
        return false;
      }
      return _cursorModel.moveToIosRemotePixel(pixel,
          expectedRound: round.rustConnectionRound);
    });
  }

  void _floatingButtonUp(MouseButtons button, int? token) {
    if (!isIOS) {
      _inputModel.tapUp(button);
      return;
    }
    _floatingButtons.up(button, token: token, strict: true);
  }

  void _onMoveUpdateDelta(Offset delta) {
    _resetCollapseTimer();
    final size = MediaQuery.of(context).size;
    Offset newPosition = _position + delta;
    double minX = 0;
    double minY = 0;
    double maxX = size.width - mouseWidth;
    double maxY = size.height - mouseHeight;
    newPosition = Offset(
      newPosition.dx.clamp(minX, maxX),
      newPosition.dy.clamp(minY, maxY),
    );
    final isPositionChanged = !(isDoubleEqual(newPosition.dx, _position.dx) &&
        isDoubleEqual(newPosition.dy, _position.dy));
    if (isPositionChanged) {
      setState(() {
        _position = newPosition;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _updateBlockedRect();
      });
    }
    if (!_isExpanded) {
      return;
    }

    final displayRect = widget.ffi.ffiModel.displaysRect();
    if (displayRect == null) {
      _canvasScrollState.tryCancel();
      return;
    }

    // Map the new position directly; the render box still reflects the
    // previous layout frame until the next build.
    final positionInRemoteDisplay = _mapAndMaybeSendHotspot(
      newPosition,
      send: isPositionChanged,
    );

    // Check if need to start auto canvas scroll
    // If:
    // 1. The mouse is near the edge of the screen.
    // 2. The position in remote display is in the rect of the display.
    // 3. If the remote cursor is near the edge of the remote display,
    //    then the local mouse must be at the edge of the screen.
    // Then start auto canvas scroll.
    if (_isValueNearEdge(minX, _position.dx)) {
      bool shouldStartScroll = true;
      if (_isValueAtOrOutsideEdge(
          displayRect.left, positionInRemoteDisplay?.dx)) {
        shouldStartScroll = false;
      }
      if (positionInRemoteDisplay != null) {
        if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.left,
            positionInRemoteDisplay.dx, minX, _position.dx)) {
          shouldStartScroll = false;
        }
      }
      if (!shouldStartScroll) {
        _canvasScrollState.tryCancel();
        return;
      }
      _canvasScrollState.scrollX = 1.0 * _CanvasScrollState.speedPressed;
    } else if (_isValueNearEdge(minY, _position.dy)) {
      bool shouldStartScroll = true;
      if (_isValueAtOrOutsideEdge(
          displayRect.top, positionInRemoteDisplay?.dy)) {
        shouldStartScroll = false;
      }
      if (positionInRemoteDisplay != null) {
        if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.top,
            positionInRemoteDisplay.dy, minY, _position.dy)) {
          shouldStartScroll = false;
        }
      }
      if (!shouldStartScroll) {
        _canvasScrollState.tryCancel();
        return;
      }
      _canvasScrollState.scrollY = 1.0 * _CanvasScrollState.speedPressed;
    } else if (_isValueNearEdge(maxX, _position.dx)) {
      bool shouldStartScroll = true;
      if (_isValueAtOrOutsideEdge(
          displayRect.right - 1, positionInRemoteDisplay?.dx)) {
        shouldStartScroll = false;
      }
      if (positionInRemoteDisplay != null) {
        if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.right - 1,
            positionInRemoteDisplay.dx, maxX, _position.dx)) {
          shouldStartScroll = false;
        }
      }
      if (!shouldStartScroll) {
        _canvasScrollState.tryCancel();
        return;
      }
      _canvasScrollState.scrollX = -1.0 * _CanvasScrollState.speedPressed;
    } else if (_isValueNearEdge(maxY, _position.dy)) {
      bool shouldStartScroll = true;
      if (_isValueAtOrOutsideEdge(
          displayRect.bottom - 1, positionInRemoteDisplay?.dy)) {
        shouldStartScroll = false;
      }
      if (positionInRemoteDisplay != null) {
        if (!_shouldAutoScrollIfCursorNearRemoteEdge(displayRect.bottom - 1,
            positionInRemoteDisplay.dy, maxY, _position.dy)) {
          shouldStartScroll = false;
        }
      }
      if (!shouldStartScroll) {
        _canvasScrollState.tryCancel();
        return;
      }
      _canvasScrollState.scrollY = -1.0 * _CanvasScrollState.speedPressed;
    } else {
      _canvasScrollState.tryCancel();
      return;
    }
    _canvasScrollState.tryStart(displayRect);
  }

  void _onDragHandleUpdate(DragUpdateDetails details) =>
      _onMoveUpdateDelta(details.delta);

  void _onBodyPointerMoveUpdate(PointerMoveEvent event) =>
      _onMoveUpdateDelta(event.delta);

  bool _containsPosition(GlobalKey key, Offset pos) {
    final contextScroll = key.currentContext;
    if (contextScroll == null) return false;
    final RenderBox? scrollWheelBox =
        contextScroll.findRenderObject() as RenderBox?;
    if (scrollWheelBox == null || !scrollWheelBox.attached) return false;
    Rect rect = scrollWheelBox.localToGlobal(Offset.zero) & scrollWheelBox.size;
    return rect.contains(pos);
  }

  void _handlePointerDown(PointerDownEvent event) {
    _resetCollapseTimer();
    if (_isScrolling) return;
    if (_containsPosition(_scrollWheelUpKey, event.position) ||
        _containsPosition(_scrollWheelDownKey, event.position)) {
      final contextMouse = _mouseWidgetKey.currentContext;
      if (contextMouse == null) return;
      final RenderBox? mouseBox = contextMouse.findRenderObject() as RenderBox?;
      if (mouseBox == null || !mouseBox.attached) return;

      // Only enter scroll mode when all RenderObjects are available.
      final Offset mouseTopLeft = mouseBox.localToGlobal(Offset.zero);
      final Size mouseSize = mouseBox.size;
      final Offset center =
          mouseTopLeft + Offset(mouseSize.width / 2, mouseSize.height / 2);

      final vector = event.position - center;
      final rawAngle = atan2(vector.dy, vector.dx);

      final closestDotIndex = (rawAngle / _kDotAngle).round();
      _lastSnappedAngle = closestDotIndex * _kDotAngle;

      setState(() {
        _isScrolling = true;
        _cursorModel.blockEvents = true;
        _scrollCenter = center;
        _snappedPointerAngle = _lastSnappedAngle!;
      });
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    _resetCollapseTimer();
    if (!_isScrolling || _scrollCenter == null || _lastSnappedAngle == null) {
      return;
    }

    final touchPosition = event.position;
    final vector = touchPosition - _scrollCenter!;
    final rawCurrentAngle = atan2(vector.dy, vector.dx);

    final closestDotIndex = (rawCurrentAngle / _kDotAngle).round();
    final snappedCurrentAngle = closestDotIndex * _kDotAngle;

    if (snappedCurrentAngle == _lastSnappedAngle) return;

    double deltaAngle = snappedCurrentAngle - _lastSnappedAngle!;

    if (deltaAngle.abs() > pi) {
      deltaAngle = (deltaAngle > 0) ? deltaAngle - 2 * pi : deltaAngle + 2 * pi;
    }

    _lastSnappedAngle = snappedCurrentAngle;

    setState(() {
      _snappedPointerAngle = snappedCurrentAngle;
      _inputModel.scroll(deltaAngle > 0 ? -1 : 1);
    });
  }

  void _tryCancelScrolling() {
    _resetCollapseTimer();
    _canvasScrollState.tryCancel();
    if (!_isScrolling) {
      _cursorModel.blockEvents = false;
      return;
    }
    setState(() {
      _cancelFloatingInteractions();
    });
  }

  void _handlePointerUp(PointerUpEvent event) => _tryCancelScrolling();
  void _handlePointerCancel(PointerCancelEvent event) => _tryCancelScrolling();

  @override
  Widget build(BuildContext context) {
    if (!_isInitialized) {
      _cancelFloatingInteractions(clearBlockedRect: true);
      return const Offstage();
    }
    final virtualMouseMode = _virtualMouseMode;
    if (!virtualMouseMode.showVirtualMouse) {
      _cancelFloatingInteractions(clearBlockedRect: true);
      return const Offstage();
    }
    _baseMouseScale = virtualMouseMode.virtualMouseScale;
    if (_isExpanded) {
      _mouseScale = _baseMouseScale;
    } else {
      final minMouseScale = (_baseMouseScale * 0.3);
      _mouseScale = minMouseScale;
    }
    return Listener(
      onPointerDown: _isExpanded ? _handlePointerDown : null,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerUp,
      onPointerCancel: _handlePointerCancel,
      behavior: HitTestBehavior.translucent,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (!_isScrolling)
            Positioned(
              left: _position.dx,
              top: _position.dy,
              child: _buildMouseWithHide(),
            ),
          if (isIOS && _isExpanded && !_isScrolling)
            _FloatingCursorPreview(
              anchor: _position,
              cursorSize: widget.iosCursorSize,
            ),
          if (_isScrolling && _scrollCenter != null)
            Positioned.fill(
              child: Builder(
                builder: (context) {
                  final RenderBox? customPaintBox =
                      context.findRenderObject() as RenderBox?;
                  if (customPaintBox == null || !customPaintBox.attached) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && _isScrolling) setState(() {});
                    });
                    return const SizedBox.expand();
                  }
                  final Offset customPaintTopLeft =
                      customPaintBox.localToGlobal(Offset.zero);
                  final Offset localCenter =
                      _scrollCenter! - customPaintTopLeft;
                  return CustomPaint(
                    painter: DottedCirclePainter(
                      center: localCenter,
                      pointerAngle: _snappedPointerAngle,
                      scale: _mouseScale,
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMouseWithHide() {
    double minMouseScale = (_baseMouseScale * 0.3);
    if (!_isExpanded) {
      return SizedBox(
          width: mouseWidth,
          height: mouseHeight,
          child: GestureDetector(
            onPanUpdate: _onDragHandleUpdate,
            onTap: () {
              setState(() {
                _mouseScale = _baseMouseScale;
                _isExpanded = true;
                _position -= _expandOffset;
              });
              _resetCollapseTimer();
            },
            child: MouseBody(
              scrollWheelUpKey: _scrollWheelUpKey,
              scrollWheelDownKey: _scrollWheelDownKey,
              mouseWidgetKey: _mouseWidgetKey,
              inputModel: _isExpanded ? _inputModel : null,
              onButtonDown: isIOS ? _floatingButtonDown : null,
              onButtonUp: isIOS ? _floatingButtonUp : null,
              scale: _mouseScale,
              resetCollapseTimer: _resetCollapseTimer,
            ),
          ));
    } else {
      return SizedBox(
        width: mouseWidth,
        height: mouseHeight,
        child: Column(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!isIOS)
                  CursorPaint(
                    scale: _mouseScale,
                    cursorSize: widget.iosCursorSize,
                  ),
                const Spacer(),
                GestureDetector(
                  onTap: () {
                    _collapseTimer?.cancel();
                    setState(() {
                      _cancelFloatingInteractions();
                      _mouseScale = minMouseScale;
                      _isExpanded = false;
                      _position += _expandOffset;
                    });
                  },
                  child: Container(
                    width: 18 * _mouseScale,
                    height: 18 * _mouseScale,
                    child: Center(
                      child: Container(
                        width: 14 * _mouseScale,
                        height: 14 * _mouseScale,
                        decoration: const BoxDecoration(
                          color: Colors.grey,
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: Icon(Icons.close,
                            color: Colors.white, size: 12 * _mouseScale),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Padding(
                padding: EdgeInsets.only(left: 14 * _mouseScale),
                child: MouseBody(
                  scrollWheelUpKey: _scrollWheelUpKey,
                  scrollWheelDownKey: _scrollWheelDownKey,
                  mouseWidgetKey: _mouseWidgetKey,
                  onPointerMoveUpdate: _onBodyPointerMoveUpdate,
                  cancelCanvasScroll: _canvasScrollState.tryCancel,
                  setCanvasScrollPressed: _canvasScrollState.setPressedSpeed,
                  setCanvasScrollReleased: _canvasScrollState.setReleasedSpeed,
                  inputModel: _isExpanded ? _inputModel : null,
                  onButtonDown: isIOS ? _floatingButtonDown : null,
                  onButtonUp: isIOS ? _floatingButtonUp : null,
                  scale: _mouseScale,
                  resetCollapseTimer: _resetCollapseTimer,
                )),
          ],
        ),
      );
    }
  }
}

class MouseBody extends StatefulWidget {
  final GlobalKey scrollWheelUpKey;
  final GlobalKey scrollWheelDownKey;
  final GlobalKey mouseWidgetKey;
  final Function(PointerMoveEvent)? onPointerMoveUpdate;
  final Function()? cancelCanvasScroll;
  final Function()? setCanvasScrollPressed;
  final Function()? setCanvasScrollReleased;
  final InputModel? inputModel;
  final int? Function(MouseButtons button)? onButtonDown;
  final void Function(MouseButtons button, int? token)? onButtonUp;
  final double scale;
  final Function()? resetCollapseTimer;
  const MouseBody({
    super.key,
    required this.scrollWheelUpKey,
    required this.scrollWheelDownKey,
    required this.mouseWidgetKey,
    required this.scale,
    this.inputModel,
    this.onPointerMoveUpdate,
    this.cancelCanvasScroll,
    this.setCanvasScrollPressed,
    this.setCanvasScrollReleased,
    this.onButtonDown,
    this.onButtonUp,
    this.resetCollapseTimer,
  });

  @override
  State<MouseBody> createState() => _MouseBodyState();
}

class WidgetScale {
  final double scale;
  final double translateScale;

  const WidgetScale({required this.scale, required this.translateScale});

  static WidgetScale getScale(bool down, double s) {
    if (down) {
      return WidgetScale(
          scale: s * _kShowPressedScale,
          translateScale: s * (_kShowPressedScale - 1.0) * 0.5);
    } else {
      return WidgetScale(scale: s, translateScale: 0.0);
    }
  }
}

class _MouseBodyState extends State<MouseBody> {
  bool _leftDown = false;
  bool _rightDown = false;
  bool _midDown = false;
  bool _dragDown = false;
  final IosFloatingPointerTracker _pointerTracker = IosFloatingPointerTracker();

  void _tapDown(int pointer, MouseButtons button) {
    final onButtonDown = widget.onButtonDown;
    int? token;
    if (onButtonDown != null) {
      token = onButtonDown(button);
    } else {
      widget.inputModel?.tapDown(button);
    }
    _pointerTracker.down(pointer, button, token);
  }

  void _tapUp(int pointer, MouseButtons button) {
    final press = _pointerTracker.upWithToken(pointer);
    final onButtonUp = widget.onButtonUp;
    if (onButtonUp != null) {
      if (press == null) return;
      onButtonUp(button, press.token);
    } else {
      widget.inputModel?.tapUp(button);
    }
  }

  Widget _buildScrollUpDown(GlobalKey key, IconData iconData, double s) {
    return Container(
      key: key,
      height: 17 * s,
      child: Icon(
        iconData,
        color: _kDefaultHighlightColor,
        size: 14 * s,
      ),
    );
  }

  Widget _buildScrollMidButton(double s) {
    return Listener(
      onPointerDown: widget.inputModel != null
          ? (event) {
              widget.resetCollapseTimer?.call();
              setState(() {
                _midDown = true;
                _tapDown(event.pointer, MouseButtons.wheel);
              });
            }
          : null,
      onPointerUp: widget.inputModel != null
          ? (event) {
              setState(() {
                _tapUp(event.pointer, MouseButtons.wheel);
                _midDown = _pointerTracker.holds(MouseButtons.wheel);
                widget.cancelCanvasScroll?.call();
              });
            }
          : null,
      onPointerCancel: widget.inputModel != null
          ? (event) {
              setState(() {
                _tapUp(event.pointer, MouseButtons.wheel);
                _midDown = _pointerTracker.holds(MouseButtons.wheel);
                widget.cancelCanvasScroll?.call();
              });
            }
          : null,
      onPointerMove: widget.onPointerMoveUpdate,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 28 * s,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6 * s,
                height: 2 * s,
                color: _kDefaultHighlightColor,
              ),
              SizedBox(height: 3 * s),
              Container(
                width: 8 * s,
                height: 2 * s,
                color: _kDefaultHighlightColor,
              ),
              SizedBox(height: 3 * s),
              Container(
                width: 6 * s,
                height: 2 * s,
                color: _kDefaultHighlightColor,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.scale;
    final leftScale = WidgetScale.getScale(_leftDown, s);
    final rightScale = WidgetScale.getScale(_rightDown, s);
    final midScale = WidgetScale.getScale(_midDown, s);
    return Row(
      children: [
        SizedBox(
          key: widget.mouseWidgetKey,
          width: 80 * s,
          height: 120 * s,
          child: Column(
            children: [
              SizedBox(
                height: 55 * s,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        // Left button
                        Transform.translate(
                          offset: Offset(
                              -(80 - 24) * 0.5 * leftScale.translateScale,
                              -32 * leftScale.translateScale),
                          child: SizedBox(
                            width: (80 - 24) * 0.5 * leftScale.scale,
                            child: Listener(
                              onPointerMove: widget.onPointerMoveUpdate,
                              onPointerDown: widget.inputModel != null
                                  ? (event) {
                                      widget.resetCollapseTimer?.call();
                                      setState(() {
                                        _leftDown = true;
                                        _tapDown(
                                            event.pointer, MouseButtons.left);
                                      });
                                    }
                                  : null,
                              onPointerUp: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _tapUp(
                                            event.pointer, MouseButtons.left);
                                        _leftDown = _pointerTracker
                                            .holds(MouseButtons.left);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              onPointerCancel: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _tapUp(
                                            event.pointer, MouseButtons.left);
                                        _leftDown = _pointerTracker
                                            .holds(MouseButtons.left);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: _leftDown
                                      ? _kTapDownColor
                                      : _kDefaultColor,
                                  borderRadius: BorderRadius.only(
                                      topLeft: Radius.circular(22 * s)),
                                ),
                                margin: EdgeInsets.only(right: 0.5 * s),
                              ),
                            ),
                          ),
                        ),
                        const Spacer(),
                        Transform.translate(
                          offset: Offset(
                              (80 - 24) * 0.5 * rightScale.translateScale,
                              -32 * rightScale.translateScale),
                          child: SizedBox(
                            width: (80 - 24) * 0.5 * rightScale.scale,
                            child: Listener(
                              onPointerMove: widget.onPointerMoveUpdate,
                              onPointerDown: widget.inputModel != null
                                  ? (event) {
                                      widget.resetCollapseTimer?.call();
                                      setState(() {
                                        _rightDown = true;
                                        _tapDown(
                                            event.pointer, MouseButtons.right);
                                      });
                                    }
                                  : null,
                              onPointerUp: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _tapUp(event.pointer,
                                            MouseButtons.right);
                                        _rightDown = _pointerTracker
                                            .holds(MouseButtons.right);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              onPointerCancel: widget.inputModel != null
                                  ? (event) => setState(() {
                                        _tapUp(event.pointer,
                                            MouseButtons.right);
                                        _rightDown = _pointerTracker
                                            .holds(MouseButtons.right);
                                        widget.cancelCanvasScroll?.call();
                                      })
                                  : null,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: _rightDown
                                      ? _kTapDownColor
                                      : _kDefaultColor,
                                  borderRadius: BorderRadius.only(
                                      topRight: Radius.circular(22 * s)),
                                ),
                                margin: EdgeInsets.only(left: 0.5 * s),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    // Middle function area overflows Row bottom
                    Positioned(
                      left: (80 * s - 22 * s) / 2,
                      top: 0,
                      child: Transform.translate(
                        offset: Offset(0, -2 * s),
                        child: Container(
                          width: 22 * s,
                          height: 67 * s,
                          decoration: BoxDecoration(
                            color: Colors.grey.withOpacity(0.7),
                            borderRadius: BorderRadius.vertical(
                              top: Radius.circular(12 * s),
                              bottom: Radius.circular(16 * s),
                            ),
                          ),
                          padding: EdgeInsets.symmetric(vertical: 2 * s),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              _buildScrollUpDown(widget.scrollWheelUpKey,
                                  Icons.keyboard_arrow_up, midScale.scale),
                              _buildScrollMidButton(midScale.scale),
                              _buildScrollUpDown(widget.scrollWheelDownKey,
                                  Icons.keyboard_arrow_down, midScale.scale),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Thin gap separates upper and lower parts
              SizedBox(height: 1 * s),
              // Bottom part: drag area (top middle indentation)
              Expanded(
                child: Listener(
                  onPointerMove: widget.onPointerMoveUpdate,
                  onPointerDown: widget.inputModel != null
                      ? (event) {
                          widget.resetCollapseTimer?.call();
                          setState(() {
                            _dragDown = true;
                          });
                          widget.setCanvasScrollPressed?.call();
                        }
                      : null,
                  onPointerUp: widget.inputModel != null
                      ? (event) {
                          setState(() {
                            _dragDown = false;
                          });
                          widget.setCanvasScrollReleased?.call();
                        }
                      : null,
                  onPointerCancel: widget.inputModel != null
                      ? (event) {
                          setState(() {
                            _dragDown = false;
                          });
                          widget.setCanvasScrollReleased?.call();
                        }
                      : null,
                  behavior: HitTestBehavior.opaque,
                  child: CustomPaint(
                    painter: DragAreaTopIndentPainter(
                        color: _dragDown ? _kTapDownColor : _kDefaultColor,
                        scale: widget.scale),
                    child: Container(
                      width: 80 * s,
                      alignment: Alignment.center,
                      child: Transform.rotate(
                        angle: pi / 2,
                        child: Icon(Icons.drag_indicator,
                            color: _kDefaultHighlightColor, size: 18 * s),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const Spacer()
      ],
    );
  }
}

class DottedCirclePainter extends CustomPainter {
  final Offset center;
  final double pointerAngle;
  final double scale;
  final Offset? scrollWheelCenter;

  DottedCirclePainter(
      {required this.center,
      required this.pointerAngle,
      required this.scale,
      this.scrollWheelCenter});

  @override
  void paint(Canvas canvas, Size size) {
    final radius = 48.0 * scale;
    final circlePaint = Paint()
      ..color = Colors.grey.shade400
      ..style = PaintingStyle.fill;
    final pointerPaint = Paint()
      ..color = Colors.blue
      ..style = PaintingStyle.fill;

    const dotRadius = 2.5;
    for (int i = 0; i < _kDotCount; i += 3) {
      final angle = i * _kDotAngle;
      final dotX = center.dx + radius * cos(angle);
      final dotY = center.dy + radius * sin(angle);
      canvas.drawCircle(Offset(dotX, dotY), dotRadius, circlePaint);
    }

    final pointerX = center.dx + radius * cos(pointerAngle);
    final pointerY = center.dy + radius * sin(pointerAngle);
    final pointerPosition = Offset(pointerX, pointerY);
    canvas.drawCircle(pointerPosition, 8.0, pointerPaint);
  }

  @override
  bool shouldRepaint(covariant DottedCirclePainter oldDelegate) {
    return oldDelegate.pointerAngle != pointerAngle ||
        oldDelegate.center != center ||
        oldDelegate.scrollWheelCenter != scrollWheelCenter;
  }
}

// Painter for the bottom center indentation of the drag area
class BottomIndentPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.grey.withOpacity(0.7)
      ..style = PaintingStyle.fill;
    // Draw bottom semicircle
    final center = Offset(size.width / 2, size.height);
    canvas.drawArc(
      Rect.fromCenter(center: center, width: size.width, height: size.height),
      pi,
      pi,
      false,
      paint,
    );
    // Use background color to carve a circular notch in the middle
    final clearPaint = Paint()..blendMode = BlendMode.clear;
    canvas.drawCircle(Offset(size.width / 2, size.height - 10), 10, clearPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// Painter for the top center indentation of the drag area
class DragAreaTopIndentPainter extends CustomPainter {
  final double scale;
  final Color color;
  DragAreaTopIndentPainter({required this.color, required this.scale});

  @override
  void paint(Canvas canvas, Size size) {
    // Use saveLayer to make the hollow part transparent
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    canvas.saveLayer(Offset.zero & size, Paint());
    // Draw drag area main body (rectangle + bottom rounded corners)
    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    final rrect = RRect.fromRectAndCorners(
      rect,
      bottomLeft: Radius.circular(40 * scale),
      bottomRight: Radius.circular(40 * scale),
    );
    canvas.drawRRect(rrect, paint);
    // Use BlendMode.dstOut to carve a smaller semicircular notch at the top center
    final clearPaint = Paint()..blendMode = BlendMode.dstOut;
    canvas.drawArc(
      Rect.fromCenter(
          center: Offset(size.width / 2, 0),
          width: 25 * scale,
          height: 20 * scale),
      0,
      pi,
      false,
      clearPaint,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant DragAreaTopIndentPainter oldDelegate) {
    return oldDelegate.color != color || oldDelegate.scale != scale;
  }
}

class CursorPaint extends StatelessWidget {
  final double scale;
  final ValueListenable<double>? cursorSize;
  CursorPaint({super.key, required this.scale, this.cursorSize});

  @override
  Widget build(BuildContext context) {
    final cursorModel = Provider.of<CursorModel>(context);
    double hotx = cursorModel.hotx;
    double hoty = cursorModel.hoty;
    var image = cursorModel.image;
    int? visibleMaxDim = cursorModel.visibleMaxDim;
    if (image == null) {
      if (preDefaultCursor.image != null) {
        image = preDefaultCursor.image;
        hotx = preDefaultCursor.image!.width / 2;
        hoty = preDefaultCursor.image!.height / 2;
        visibleMaxDim = preDefaultCursor.visibleMaxDim;
      }
    }
    if (image == null) {
      return const Offstage();
    }
    assert(scale > 0, 'scale should always be positive');
    if (scale <= 0) {
      return const Offstage();
    }
    final maxDim = image.width > image.height ? image.width : image.height;
    if (isIOS && maxDim > 0) {
      final img = image;
      final listenable = cursorSize ??
          const AlwaysStoppedAnimation<double>(kIosCursorSizeDefault);
      return ValueListenableBuilder<double>(
        valueListenable: listenable,
        builder: (context, sizePt, _) {
          final geometry = computeIosFloatingCursorGeometry(
            imageWidth: img.width,
            imageHeight: img.height,
            hotx: hotx,
            hoty: hoty,
            sizePt: sizePt,
            visibleMaxDim: visibleMaxDim,
          );
          return CustomPaint(
            painter: ImagePainter(
              image: img,
              x: geometry.x,
              y: geometry.y,
              scale: geometry.scale,
              subpixel: true,
            ),
          );
        },
      );
    }
    return CustomPaint(
      painter: ImagePainter(
          image: image, x: -hotx, y: -hoty, scale: scale),
    );
  }
}

/// Draws the iOS cursor preview with an explicit non-zero layout box and
/// places it so the bitmap hotspot sits exactly on [anchor].
class _FloatingCursorPreview extends StatelessWidget {
  const _FloatingCursorPreview({
    required this.anchor,
    required this.cursorSize,
  });

  final Offset anchor;
  final ValueListenable<double>? cursorSize;

  @override
  Widget build(BuildContext context) {
    final cursorModel = Provider.of<CursorModel>(context);
    var image = cursorModel.image;
    double hotx = cursorModel.hotx;
    double hoty = cursorModel.hoty;
    int? visibleMaxDim = cursorModel.visibleMaxDim;
    final fallback = preDefaultCursor.image;
    if (image == null && fallback != null) {
      image = fallback;
      hotx = fallback.width / 2;
      hoty = fallback.height / 2;
      visibleMaxDim = preDefaultCursor.visibleMaxDim;
    }
    if (image == null) {
      return const Positioned(
        left: 0,
        top: 0,
        width: 0,
        height: 0,
        child: SizedBox.shrink(),
      );
    }
    final img = image;
    final listenable = cursorSize ??
        const AlwaysStoppedAnimation<double>(kIosCursorSizeDefault);
    return ValueListenableBuilder<double>(
      valueListenable: listenable,
      builder: (context, sizePt, _) {
        final geometry = computeIosFloatingCursorGeometry(
          imageWidth: img.width,
          imageHeight: img.height,
          hotx: hotx,
          hoty: hoty,
          sizePt: sizePt,
          visibleMaxDim: visibleMaxDim,
        );
        final width = img.width * geometry.scale;
        final height = img.height * geometry.scale;
        return Positioned(
          left: anchor.dx + geometry.x * geometry.scale,
          top: anchor.dy + geometry.y * geometry.scale,
          width: width,
          height: height,
          child: IgnorePointer(
            child: CustomPaint(
              painter: ImagePainter(
                image: img,
                x: 0,
                y: 0,
                scale: geometry.scale,
                subpixel: true,
              ),
            ),
          ),
        );
      },
    );
  }
}
