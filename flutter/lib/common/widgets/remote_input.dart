import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';

import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/input_model.dart';

import './gestures.dart';

class RawKeyFocusScope extends StatelessWidget {
  final FocusNode? focusNode;
  final ValueChanged<bool>? onFocusChange;
  final InputModel inputModel;
  final Widget child;

  RawKeyFocusScope({
    this.focusNode,
    this.onFocusChange,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // https://github.com/flutter/flutter/issues/154053
    final useRawKeyEvents = isLinux && !isWeb;
    // FIXME: On Windows, `AltGr` will generate `Alt` and `Control` key events,
    // while `Alt` and `Control` are separated key events for en-US input method.
    return FocusScope(
        autofocus: true,
        child: Focus(
            autofocus: true,
            canRequestFocus: true,
            focusNode: focusNode,
            onFocusChange: onFocusChange,
            onKey: useRawKeyEvents
                ? (FocusNode data, RawKeyEvent event) =>
                    inputModel.handleRawKeyEvent(event)
                : null,
            onKeyEvent: useRawKeyEvents
                ? null
                : (FocusNode node, KeyEvent event) =>
                    inputModel.handleKeyEvent(event),
            child: child));
  }
}

// For virtual mouse when using the mouse mode on mobile.
// Special hold-drag mode: one finger holds a button (left/right button), another finger pans.
// This flag is to override the scale gesture to a pan gesture.
bool isSpecialHoldDragActive = false;
// Cache the last focal point to calculate deltas in special hold-drag mode.
Offset _lastSpecialHoldDragFocalPoint = Offset.zero;

enum _IosTwoFingerGesture { pending, pinch, verticalScroll, pan }

enum _IosThreeFingerIntent { pending, scroll, appSwitch }

class IosRemoteInputSensitivity {
  static double scrollMultiplier = 1.0;
  static double cursorMultiplier = 1.0;

  static void update({
    required double scroll,
    required double cursor,
  }) {
    scrollMultiplier = scroll.clamp(0.5, 3.0).toDouble();
    cursorMultiplier = cursor.clamp(0.5, 3.0).toDouble();
  }
}

class _IosLongPressDragState {
  _IosLongPressDragState(this.inputModel);

  final InputModel inputModel;
  bool active = true;
  bool downSent = false;

  Future<void> sendUpUnchecked() async {
    await bind.sessionSendMouse(
        sessionId: inputModel.sessionId,
        msg: json.encode(inputModel
            .modify({'type': 'up', 'buttons': MouseButtons.left.value})));
  }
}

class RawTouchGestureDetectorRegion extends StatefulWidget {
  final Widget child;
  final FFI ffi;
  final bool isCamera;
  late final InputModel inputModel = ffi.inputModel;
  late final FfiModel ffiModel = ffi.ffiModel;

  RawTouchGestureDetectorRegion({
    required this.child,
    required this.ffi,
    this.isCamera = false,
  });

  @override
  State<RawTouchGestureDetectorRegion> createState() =>
      _RawTouchGestureDetectorRegionState();
}

/// touchMode only:
///   LongPress -> right click
///   OneFingerPan -> start/end -> left down start/end
///   onDoubleTapDown -> move to
///   onLongPressDown => move to
///
/// mouseMode only:
///   DoubleFiner -> right click
///   HoldDrag -> left drag
class _RawTouchGestureDetectorRegionState
    extends State<RawTouchGestureDetectorRegion> {
  Offset _cacheLongPressPosition = Offset(0, 0);
  // Timestamp of the last long press event.
  int _cacheLongPressPositionTs = 0;
  double _mouseScrollIntegral = 0; // mouse scroll speed controller
  double _scale = 1;

  // Workaround tap down event when two fingers are used to scale(mobile)
  TapDownDetails? _lastTapDownDetails;

  PointerDeviceKind? lastDeviceKind;

  // For touch mode, onDoubleTap
  // `onDoubleTap()` does not provide the position of the tap event.
  Offset _lastPosOfDoubleTapDown = Offset.zero;
  bool _touchModePanStarted = false;
  Offset _doubleFinerTapPosition = Offset.zero;
  _IosLongPressDragState? _iosLongPressDrag;
  Future<void> _iosLongPressDragChain = Future.value();
  Offset _iosLastLongPressDragPos = Offset.zero;
  final Set<int> _iosActivePointers = <int>{};
  final Set<int> _iosPanConsumedPointers = <int>{};
  int _iosTapCount = 0;
  DateTime? _iosPointerDownAt;
  Offset? _iosPointerDownPos;
  double _iosPointerMaxTravel = 0;
  DateTime? _iosLastTapUpAt;
  Offset _iosLastTapUpPos = Offset.zero;
  DateTime? _iosLastSentClickAt;
  Timer? _iosClickTimer;
  Offset _iosPendingClickPos = Offset.zero;
  SessionID? _iosClickSessionId;
  int? _iosClickEpoch;
  int _iosClickGeneration = 0;
  Future<void> _iosClickChain = Future.value();
  late SessionID _iosSessionId;
  bool _iosHandleSinglePointerTap() =>
      isIOS && !widget.isCamera && !ffiModel.isPeerMobile;
  Offset _iosThreeFingerDelta = Offset.zero;
  _IosThreeFingerIntent _iosThreeFingerIntent = _IosThreeFingerIntent.pending;
  bool _iosScrollHapticSent = false;
  _IosTwoFingerGesture _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
  Offset _iosTwoFingerDelta = Offset.zero;
  double _iosTwoFingerScrollIntegral = 0;
  double _iosThreeFingerScrollIntegral = 0;
  bool _iosTwoFingerHadMouseDown = false;

  // Match Windows' default double-click interval so a buffered chain starts
  // cleanly after the previous one.
  static const _iosMultiTapWindow = Duration(milliseconds: 500);

  // For mouse mode, we need to block the events when the cursor is in a blocked area.
  // So we need to cache the last tap down position.
  Offset? _lastTapDownPositionForMouseMode;
  // Cache global position for onTap (which lacks position info).
  Offset? _lastTapDownGlobalPosition;

  FFI get ffi => widget.ffi;
  FfiModel get ffiModel => widget.ffiModel;
  InputModel get inputModel => widget.inputModel;
  bool get handleTouch => (isDesktop || isWebDesktop) || ffiModel.touchMode;
  SessionID get sessionId => ffi.sessionId;
  bool get canvasLocked => isMobile && ffi.canvasModel.locked;

  Offset _scaleCursorDelta(Offset delta) {
    if (!isIOS) return delta;
    return delta * IosRemoteInputSensitivity.cursorMultiplier;
  }

  @override
  void initState() {
    super.initState();
    _iosSessionId = sessionId;
  }

  @override
  void didUpdateWidget(covariant RawTouchGestureDetectorRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_iosSessionId != widget.ffi.sessionId) {
      _iosSessionId = widget.ffi.sessionId;
      _cancelIosClickChain();
      _endIosLongPressDrag();
      _resetIosMultiFingerGesture();
    }
  }

  @override
  void dispose() {
    _cancelIosClickChain();
    _endIosLongPressDrag();
    _resetIosMultiFingerGesture();
    super.dispose();
  }

  void _resetIosMultiFingerGesture() {
    _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
    _iosTwoFingerDelta = Offset.zero;
    _iosTwoFingerScrollIntegral = 0;
    _iosTwoFingerHadMouseDown = false;
    _iosThreeFingerDelta = Offset.zero;
    _iosThreeFingerScrollIntegral = 0;
    _iosThreeFingerIntent = _IosThreeFingerIntent.pending;
    _iosScrollHapticSent = false;
    _scale = 1;
  }

  void _resetIosMultiFingerGestureIfIdle() {
    if (_iosActivePointers.isEmpty) {
      _resetIosMultiFingerGesture();
    }
  }

  void _cancelIosClickChain() {
    _iosClickGeneration++;
    _iosClickTimer?.cancel();
    _iosClickTimer = null;
    _iosTapCount = 0;
    _iosPendingClickPos = Offset.zero;
    _iosClickSessionId = null;
    _iosClickEpoch = null;
    _iosLastTapUpAt = null;
    _iosLastTapUpPos = Offset.zero;
    _iosPointerDownAt = null;
    _iosPointerDownPos = null;
    _iosPointerMaxTravel = 0;
  }

  void _flushIosClickChain() {
    _iosClickTimer?.cancel();
    _iosClickTimer = null;
    final count = _iosTapCount;
    final pos = _iosPendingClickPos;
    final sid = _iosClickSessionId;
    final epoch = _iosClickEpoch;
    _iosTapCount = 0;
    _iosPendingClickPos = Offset.zero;
    _iosClickSessionId = null;
    _iosClickEpoch = null;
    _iosLastTapUpAt = null;
    _iosLastTapUpPos = Offset.zero;
    if (count > 0 &&
        sid != null &&
        sid == sessionId &&
        epoch != null &&
        epoch == ffiModel.iosReconnectEpoch) {
      _enqueueIosClicks(pos, count, sid, epoch);
    }
  }

  void _resumeIosClickChainTimer() {
    if (_iosTapCount == 0) return;
    if (_iosClickSessionId != sessionId ||
        _iosClickEpoch != ffiModel.iosReconnectEpoch) {
      _cancelIosClickChain();
      return;
    }
    final lastUp = _iosLastTapUpAt;
    if (lastUp == null) return;
    _iosClickTimer?.cancel();
    _iosClickTimer = null;
    final elapsed = DateTime.now().difference(lastUp).inMilliseconds;
    final remaining = _iosMultiTapWindow.inMilliseconds - elapsed;
    if (remaining <= 0) {
      _flushIosClickChain();
      return;
    }
    _iosClickTimer = Timer(Duration(milliseconds: remaining), () {
      _iosClickTimer = null;
      _flushIosClickChain();
    });
  }

  void _enqueueIosClicks(
      Offset localPos, int count, SessionID sid, int epoch) {
    final generation = _iosClickGeneration;
    final sessionFfi = widget.ffi;
    final cursorModel = sessionFfi.cursorModel;
    final model = sessionFfi.inputModel;
    final useTouch = handleTouch;
    _iosClickChain = _iosClickChain.then((_) async {
      bool isCurrent() =>
          generation == _iosClickGeneration &&
          sessionFfi.sessionId == sid &&
          ffiModel.iosReconnectEpoch == epoch;
      if (!isCurrent()) {
        return;
      }
      if (_iosLastSentClickAt != null) {
        final elapsed =
            DateTime.now().difference(_iosLastSentClickAt!).inMilliseconds;
        final remaining = _iosMultiTapWindow.inMilliseconds - elapsed;
        if (remaining > 0) {
          await Future.delayed(Duration(milliseconds: remaining));
          if (!isCurrent()) {
            return;
          }
        }
      }
      if (useTouch) {
        if (!cursorModel.isInRemoteRect(localPos)) return;
        await cursorModel.move(localPos.dx, localPos.dy);
        if (!isCurrent()) {
          return;
        }
      } else if (cursorModel.shouldBlock(localPos.dx, localPos.dy)) {
        return;
      }
      for (var i = 0; i < count; i++) {
        if (!isCurrent()) {
          return;
        }
        await model.tapDown(MouseButtons.left);
        await Future.delayed(const Duration(milliseconds: 16));
        await model.tapUp(MouseButtons.left);
        _iosLastSentClickAt = DateTime.now();
        if (!isCurrent()) {
          return;
        }
        if (i + 1 < count) {
          await Future.delayed(const Duration(milliseconds: 28));
        }
      }
    }).catchError((_) {});
  }

  void _onIosPointerDown(PointerDownEvent e) {
    if (!isIOS) return;
    if (sessionId != _iosSessionId) {
      _iosSessionId = sessionId;
      _cancelIosClickChain();
      _endIosLongPressDrag();
      _resetIosMultiFingerGesture();
    }
    _iosActivePointers.add(e.pointer);
    if (_iosActivePointers.length == 1) {
      _resetIosMultiFingerGesture();
    } else {
      _endIosLongPressDrag();
      _flushIosClickChain();
    }
    if (!_iosHandleSinglePointerTap() || _iosActivePointers.length > 1) return;
    if (_iosTapCount > 0 &&
        (_iosClickSessionId != sessionId ||
            _iosClickEpoch != ffiModel.iosReconnectEpoch)) {
      _cancelIosClickChain();
    }
    if (_iosTapCount > 0) {
      final lastUp = _iosLastTapUpAt;
      if (lastUp != null &&
          DateTime.now().difference(lastUp).inMilliseconds <
              _iosMultiTapWindow.inMilliseconds) {
        _iosClickTimer?.cancel();
        _iosClickTimer = null;
      } else {
        _flushIosClickChain();
      }
    }
    _iosPointerDownAt = DateTime.now();
    _iosPointerDownPos = e.localPosition;
    _iosPointerMaxTravel = 0;
  }

  void _onIosPointerMove(PointerMoveEvent e) {
    if (!_iosHandleSinglePointerTap() || _iosActivePointers.length != 1) return;
    final downPos = _iosPointerDownPos;
    if (downPos == null) return;
    final travel = (e.localPosition - downPos).distance;
    if (travel > _iosPointerMaxTravel) {
      _iosPointerMaxTravel = travel;
    }
  }

  void _onIosPointerUp(PointerUpEvent e) {
    if (!isIOS) return;
    _iosActivePointers.remove(e.pointer);
    final wasPanConsumed = _iosPanConsumedPointers.remove(e.pointer);
    if (_iosActivePointers.isEmpty) {
      scheduleMicrotask(_resetIosMultiFingerGesture);
    }
    _endIosLongPressDrag();
    if (!_iosHandleSinglePointerTap()) return;
    if (wasPanConsumed) {
      _iosPointerDownAt = null;
      _iosPointerDownPos = null;
      _iosPointerMaxTravel = 0;
      return;
    }
    final downAt = _iosPointerDownAt;
    final downPos = _iosPointerDownPos;
    final previousMaxTravel = _iosPointerMaxTravel;
    _iosPointerDownAt = null;
    _iosPointerDownPos = null;
    _iosPointerMaxTravel = 0;
    if (_iosActivePointers.isNotEmpty || downAt == null || downPos == null) {
      if (_iosTapCount > 0) {
        _cancelIosClickChain();
      }
      return;
    }
    final maxTravel = max(
        previousMaxTravel, (e.localPosition - downPos).distance);
    if (inputModel.shouldIgnoreTouchTap(e.position)) {
      _resumeIosClickChainTimer();
      return;
    }
    final now = DateTime.now();
    final isQuickTap = now.difference(downAt).inMilliseconds <= 350 &&
        maxTravel <= 30.0;
    if (!isQuickTap) {
      _resumeIosClickChainTimer();
      return;
    }
    if (_iosTapCount > 0 &&
        (_iosClickSessionId != sessionId ||
            _iosClickEpoch != ffiModel.iosReconnectEpoch)) {
      _cancelIosClickChain();
    }
    final lastUp = _iosLastTapUpAt;
    final gapMs =
        lastUp == null ? null : now.difference(lastUp).inMilliseconds;
    final nearLast = lastUp != null &&
        (e.localPosition - _iosLastTapUpPos).distance <= 28.0;
    final continuesChain = _iosTapCount > 0 &&
        gapMs != null &&
        gapMs <= _iosMultiTapWindow.inMilliseconds &&
        nearLast;
    if (_iosTapCount > 0 && !continuesChain) {
      _flushIosClickChain();
    }
    if (_iosTapCount > 0 && continuesChain) {
      _iosTapCount++;
    } else {
      _iosTapCount = 1;
      _iosClickSessionId = sessionId;
      _iosClickEpoch = ffiModel.iosReconnectEpoch;
    }
    _iosPendingClickPos = e.localPosition;
    _iosLastTapUpAt = now;
    _iosLastTapUpPos = e.localPosition;
    if (_iosTapCount >= 3) {
      _flushIosClickChain();
      HapticFeedback.lightImpact();
      return;
    }
    _iosClickTimer?.cancel();
    _iosClickTimer = Timer(_iosMultiTapWindow, () {
      _iosClickTimer = null;
      _flushIosClickChain();
    });
  }

  void _onIosPointerCancel(PointerCancelEvent e) {
    if (!isIOS) return;
    _iosActivePointers.remove(e.pointer);
    _iosPanConsumedPointers.remove(e.pointer);
    _endIosLongPressDrag();
    _resetIosMultiFingerGesture();
    if (_iosHandleSinglePointerTap()) {
      _cancelIosClickChain();
    }
  }

  @override
  Widget build(BuildContext context) {
    final detector = RawGestureDetector(
      child: widget.child,
      gestures: makeGestures(context),
    );
    if (!isIOS) return detector;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onIosPointerDown,
      onPointerMove: _onIosPointerMove,
      onPointerUp: _onIosPointerUp,
      onPointerCancel: _onIosPointerCancel,
      child: detector,
    );
  }

  bool isNotTouchBasedDevice() {
    return !kTouchBasedDeviceKinds.contains(lastDeviceKind);
  }

  // Mobile, mouse mode.
  // Check if should block the mouse tap event (`_lastTapDownPositionForMouseMode`).
  bool shouldBlockMouseModeEvent() {
    return _lastTapDownPositionForMouseMode != null &&
        ffi.cursorModel.shouldBlock(_lastTapDownPositionForMouseMode!.dx,
            _lastTapDownPositionForMouseMode!.dy);
  }

  onTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    _lastTapDownGlobalPosition = d.globalPosition;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      // Desktop or mobile "Touch mode"
      _lastTapDownDetails = d;
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onTapUp(TapUpDetails d) async {
    if (_iosHandleSinglePointerTap()) {
      _lastTapDownDetails = null;
      return;
    }
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    if (inputModel.shouldIgnoreTouchTap(d.globalPosition)) {
      return;
    }
    if (handleTouch) {
      final isMoved =
          await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
      if (isMoved) {
        // If pan already handled 'down', don't send it again.
        if (lastTapDownDetails != null && !_touchModePanStarted) {
          await inputModel.tapDown(MouseButtons.left);
        }
        await inputModel.tapUp(MouseButtons.left);
      }
    }
  }

  onTap() async {
    if (_iosHandleSinglePointerTap()) {
      return;
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    final lastPos = _lastTapDownGlobalPosition;
    if (lastPos != null && inputModel.shouldIgnoreTouchTap(lastPos)) {
      return;
    }
    if (!handleTouch) {
      // Cannot use `_lastTapDownDetails` because Flutter calls `onTapUp` before `onTap`, clearing the cached details.
      // Using `_lastTapDownPositionForMouseMode` instead.
      if (shouldBlockMouseModeEvent()) {
        return;
      }
      // Mobile, "Mouse mode"
      await inputModel.tap(MouseButtons.left);
    }
  }

  onDoubleTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onDoubleTap() async {
    if (_iosHandleSinglePointerTap()) {
      return;
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffiModel.touchMode && ffi.cursorModel.lastIsBlocked) {
      return;
    }
    if (handleTouch &&
        !ffi.cursorModel.isInRemoteRect(_lastPosOfDoubleTapDown)) {
      return;
    }
    // Check if the position is in a blocked area when using the mouse mode.
    if (!handleTouch) {
      if (shouldBlockMouseModeEvent()) {
        return;
      }
    }
    await inputModel.tap(MouseButtons.left);
    await inputModel.tap(MouseButtons.left);
  }

  onLongPressDown(LongPressDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      _cacheLongPressPosition = d.localPosition;
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      _cacheLongPressPositionTs = DateTime.now().millisecondsSinceEpoch;
      if (ffiModel.isPeerMobile) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        await inputModel.tapDown(MouseButtons.left);
      }
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
      _cacheLongPressPosition = d.localPosition;
    }
  }

  onLongPressUp() async {
    if (_iosLongPressDrag != null) {
      _endIosLongPressDrag();
      return;
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isIOS && !widget.isCamera && !ffiModel.isPeerMobile) {
      return;
    }
    if (handleTouch) {
      await inputModel.tapUp(MouseButtons.left);
    }
  }

  onLongPressCancel() {
    _endIosLongPressDrag();
  }

  void _endIosLongPressDrag() {
    final drag = _iosLongPressDrag;
    if (drag == null) return;
    drag.active = false;
    _iosLongPressDrag = null;
    _iosLongPressDragChain = _iosLongPressDragChain.then((_) async {
      if (!drag.downSent) return;
      drag.downSent = false;
      await drag.sendUpUnchecked();
    }).catchError((_) {});
  }

  void _startIosLongPressDrag() {
    _flushIosClickChain();
    _endIosLongPressDrag();
    final drag = _IosLongPressDragState(inputModel);
    final position = _cacheLongPressPosition;
    final cursorModel = ffi.cursorModel;
    final useTouch = handleTouch;
    _iosLongPressDrag = drag;
    _iosLastLongPressDragPos = position;
    unawaited(HapticFeedback.mediumImpact());
    _iosLongPressDragChain = _iosLongPressDragChain.then((_) async {
      if (!identical(_iosLongPressDrag, drag) || !drag.active) return;
      await _iosClickChain;
      if (!identical(_iosLongPressDrag, drag) || !drag.active) return;
      if (useTouch) {
        final isMoved = await cursorModel.move(position.dx, position.dy);
        if (!isMoved) {
          drag.active = false;
          if (identical(_iosLongPressDrag, drag)) {
            _iosLongPressDrag = null;
          }
          return;
        }
      }
      if (!identical(_iosLongPressDrag, drag) || !drag.active) return;
      if (!drag.inputModel.keyboardPerm || drag.inputModel.isViewCamera) {
        drag.active = false;
        if (identical(_iosLongPressDrag, drag)) {
          _iosLongPressDrag = null;
        }
        return;
      }
      await drag.inputModel.sendMouse('down', MouseButtons.left);
      drag.downSent = true;
    }).catchError((_) {});
  }

  bool _canStartIosLongPressDrag() {
    if (handleTouch) {
      return ffi.cursorModel.isInRemoteRect(_cacheLongPressPosition);
    }
    return !shouldBlockMouseModeEvent();
  }

  // for mobiles
  onLongPress() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!ffi.ffiModel.isPeerMobile) {
      // On iOS, long-press starts a left-button drag with haptic feedback
      // (instead of right-click; two-finger tap triggers right-click).
      if (isIOS && !widget.isCamera) {
        if (!_canStartIosLongPressDrag()) return;
        _startIosLongPressDrag();
        return;
      }
      if (handleTouch) {
        final isMoved = await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        if (!isMoved) {
          return;
        }
      } else {
        if (shouldBlockMouseModeEvent()) {
          return;
        }
      }
      await inputModel.tap(MouseButtons.right);
    } else {
      // It's better to send a message to tell the controlled device that the long press event is triggered.
      // We're now using a `TimerTask` in `InputService.kt` to decide whether to trigger the long press event.
      // It's not accurate and it's better to use the same detection logic in the controlling side.
    }
  }

  onLongPressMoveUpdate(LongPressMoveUpdateDetails d) async {
    final drag = _iosLongPressDrag;
    if (drag != null && drag.active) {
      if (!drag.downSent) return;
      final delta = d.localPosition - _iosLastLongPressDragPos;
      _iosLastLongPressDragPos = d.localPosition;
      final scaledDelta = _scaleCursorDelta(delta);
      if (inputModel.relativeMouseMode.value) {
        await inputModel.sendMobileRelativeMouseMove(
            scaledDelta.dx, scaledDelta.dy);
      } else {
        await ffi.cursorModel.updatePan(
            scaledDelta, d.localPosition, handleTouch);
      }
      return;
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!ffiModel.isPeerMobile) {
      return;
    }
    if (handleTouch) {
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    }
  }

  onDoubleFinerTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    _doubleFinerTapPosition = d.localPosition;
    // ignore for desktop and mobile
  }

  onDoubleFinerTap(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }

    // mobile mouse mode or desktop touch screen
    final isMobileMouseMode = isMobile && !ffiModel.touchMode;
    // We can't use `d.localPosition` here because it's always (0, 0) on desktop.
    final isDesktopInRemoteRect = (isDesktop || isWebDesktop) &&
        ffi.cursorModel.isInRemoteRect(_doubleFinerTapPosition);
    final isIosTouchMode = _iosHandleSinglePointerTap() &&
        handleTouch &&
        ffi.cursorModel.isInRemoteRect(_doubleFinerTapPosition);
    if (isIosTouchMode) {
      final isMoved = await ffi.cursorModel.move(
          _doubleFinerTapPosition.dx, _doubleFinerTapPosition.dy);
      if (!isMoved) return;
    }
    if (isMobileMouseMode || isDesktopInRemoteRect || isIosTouchMode) {
      await inputModel.tap(MouseButtons.right);
    }
  }

  onHoldDragStart(DragStartDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isIOS) {
      _iosPanConsumedPointers.addAll(_iosActivePointers);
      _flushIosClickChain();
      await _iosClickChain;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await inputModel.sendMouse('down', MouseButtons.left);
    }
  }

  onHoldDragUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await ffi.cursorModel.updatePan(
          _scaleCursorDelta(d.delta), d.localPosition, handleTouch);
    }
  }

  onHoldDragEnd(DragEndDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  onOneFingerPanStart(BuildContext context, DragStartDetails d) async {
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    lastDeviceKind = d.kind ?? lastDeviceKind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isIOS) {
      _iosPanConsumedPointers.addAll(_iosActivePointers);
      _flushIosClickChain();
      await _iosClickChain;
    }
    if (handleTouch) {
      if (lastTapDownDetails != null) {
        await ffi.cursorModel.move(lastTapDownDetails.localPosition.dx,
            lastTapDownDetails.localPosition.dy);
      }
      if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
        return;
      }
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }

      _touchModePanStarted = true;
      if (isDesktop || isWebDesktop) {
        ffi.cursorModel.trySetRemoteWindowCoords();
      }

      // Workaround for the issue that the first pan event is sent a long time after the start event.
      // If the time interval between the start event and the first pan event is less than 500ms,
      // we consider to use the long press position as the start position.
      //
      // TODO: We should find a better way to send the first pan event as soon as possible.
      if (DateTime.now().millisecondsSinceEpoch - _cacheLongPressPositionTs <
          500) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
      }
      // In relative mouse mode, skip mouse down - only send movement via sendMobileRelativeMouseMove
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('down', MouseButtons.left);
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      final offset = ffi.cursorModel.offset;
      final cursorX = offset.dx;
      final cursorY = offset.dy;
      final visible =
          ffi.cursorModel.getVisibleRect().inflate(1); // extend edges
      final size = MediaQueryData.fromView(View.of(context)).size;
      if (!visible.contains(Offset(cursorX, cursorY))) {
        await ffi.cursorModel.move(size.width / 2, size.height / 2);
      }
    }
  }

  onOneFingerPanUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
      return;
    }
    if (handleTouch && !_touchModePanStarted) {
      return;
    }
    // In relative mouse mode, send delta directly without position tracking.
    final delta = _scaleCursorDelta(d.delta);
    if (inputModel.relativeMouseMode.value) {
      await inputModel.sendMobileRelativeMouseMove(delta.dx, delta.dy);
    } else {
      await ffi.cursorModel.updatePan(delta, d.localPosition, handleTouch);
    }
  }

  onOneFingerPanEnd(DragEndDetails d) async {
    _touchModePanStarted = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isDesktop || isWebDesktop) {
      ffi.cursorModel.clearRemoteWindowCoords();
    }
    if (handleTouch) {
      // In relative mouse mode, skip mouse up - matches the skipped mouse down in onOneFingerPanStart
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('up', MouseButtons.left);
      }
    }
    if (isIOS && !widget.isCamera) {
      _resetIosMultiFingerGestureIfIdle();
    }
  }

  // Reset `_touchModePanStarted` if the one-finger pan gesture is cancelled
  // or rejected by the gesture arena. Without this, the flag can remain
  // stuck in the "started" state and cause issues such as the Magic Mouse
  // double-click problem on iPad with magic mouse.
  onOneFingerPanCancel() {
    _touchModePanStarted = false;
    if (isIOS) {
      _resetIosMultiFingerGestureIfIdle();
    }
  }

  // Two-finger pinch, pan, and scroll event.
  onTwoFingerScaleStart(ScaleStartDetails d) {
    _lastTapDownDetails = null;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isIOS && !widget.isCamera && !isSpecialHoldDragActive) {
      _flushIosClickChain();
      _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
      _iosTwoFingerDelta = Offset.zero;
      _iosTwoFingerHadMouseDown =
          _iosTwoFingerHadMouseDown ||
          (_touchModePanStarted && !inputModel.relativeMouseMode.value);
      _scale = 1;
    }
    if (isSpecialHoldDragActive) {
      // Initialize the last focal point to calculate deltas manually.
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
    }
  }

  onTwoFingerScaleUpdate(ScaleUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }

    // If in special drag mode, perform a pan instead of a scale.
    if (isSpecialHoldDragActive) {
      // Calculate delta manually to avoid the jumpy behavior.
      final delta = d.focalPoint - _lastSpecialHoldDragFocalPoint;
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
      await ffi.cursorModel.updatePan(
          _scaleCursorDelta(delta * 2.0), d.focalPoint, handleTouch);
      return;
    }

    if (isIOS && !widget.isCamera) {
      final isFirstClassifiedUpdate =
          _iosTwoFingerGesture == _IosTwoFingerGesture.pending;
      _iosTwoFingerDelta += d.focalPointDelta;
      if (isFirstClassifiedUpdate) {
        _iosTwoFingerGesture = _classifyIosTwoFingerGesture(d);
        if (_iosTwoFingerGesture == _IosTwoFingerGesture.pending) {
          return;
        }
      }

      final delta = isFirstClassifiedUpdate &&
              _iosTwoFingerGesture == _IosTwoFingerGesture.verticalScroll
          ? _iosTwoFingerDelta
          : d.focalPointDelta;
      switch (_iosTwoFingerGesture) {
        case _IosTwoFingerGesture.verticalScroll:
          _scrollFromIosTwoFingerDrag(delta.dy);
          return;
        case _IosTwoFingerGesture.pan:
          if (canvasLocked) return;
          ffi.canvasModel.panX(delta.dx);
          ffi.canvasModel.panY(delta.dy);
          return;
        case _IosTwoFingerGesture.pinch:
          if (canvasLocked) return;
          ffi.canvasModel.updateScale(d.scale / _scale, d.focalPoint);
          _scale = d.scale;
          ffi.canvasModel.panX(delta.dx);
          ffi.canvasModel.panY(delta.dy);
          return;
        case _IosTwoFingerGesture.pending:
          return;
      }
    }

    if (canvasLocked) return;

    if ((isDesktop || isWebDesktop)) {
      final scale = ((d.scale - _scale) * 1000).toInt();
      _scale = d.scale;

      if (scale != 0) {
        if (widget.isCamera) return;
        await bind.sessionSendPointer(
            sessionId: sessionId,
            msg: json.encode(
                PointerEventToRust(kPointerEventKindTouch, 'scale', scale)
                    .toJson()));
      }
    } else {
      // mobile
      ffi.canvasModel.updateScale(d.scale / _scale, d.focalPoint);
      _scale = d.scale;
      ffi.canvasModel.panX(d.focalPointDelta.dx);
      ffi.canvasModel.panY(d.focalPointDelta.dy);
    }
  }

  _IosTwoFingerGesture _classifyIosTwoFingerGesture(ScaleUpdateDetails d) {
    const movementSlop = 5.0;
    const directionRatio = 1.0;
    const scrollScaleSlop = 0.08;
    const pinchScaleSlop = 0.12;

    final dx = _iosTwoFingerDelta.dx.abs();
    final dy = _iosTwoFingerDelta.dy.abs();
    final scaleChange = (d.scale - 1).abs();
    final verticalIntent = dy >= movementSlop && dy >= dx * directionRatio;
    final atFitScale =
        ffi.canvasModel.scale <= (ffi.imageModel.minScale + 0.02);

    // Prefer intentional pinch only once span changes noticeably.
    if (scaleChange >= pinchScaleSlop) {
      return _IosTwoFingerGesture.pinch;
    }
    // Lock natural two-finger vertical swipes to remote wheel scrolling,
    // allowing modest span jitter from finger movement.
    if (verticalIntent && scaleChange <= scrollScaleSlop) {
      return _IosTwoFingerGesture.verticalScroll;
    }
    // When not zoomed in, there is nothing to pan; treat two-finger movement
    // as wheel scrolling unless it becomes a clear pinch.
    if (atFitScale && _iosTwoFingerDelta.distance >= movementSlop) {
      return _IosTwoFingerGesture.verticalScroll;
    }
    if (_iosTwoFingerDelta.distance >= movementSlop &&
        scaleChange <= scrollScaleSlop) {
      return _IosTwoFingerGesture.pan;
    }
    return _IosTwoFingerGesture.pending;
  }

  void _scrollFromIosTwoFingerDrag(double dy) {
    // Linear, high-sensitivity accumulation preserving fractional deltas so
    // small two-finger movements feel immediate and steady without stepping jumps.
    _iosTwoFingerScrollIntegral +=
        dy / 5.0 * IosRemoteInputSensitivity.scrollMultiplier;
    final steps = _iosTwoFingerScrollIntegral.truncate();
    if (steps != 0) {
      _iosTwoFingerScrollIntegral -= steps;
      inputModel.scroll(steps);
      if (!_iosScrollHapticSent) {
        _iosScrollHapticSent = true;
        HapticFeedback.selectionClick();
      }
    }
  }

  onTwoFingerScaleEnd(ScaleEndDetails d) async {
    final iosGesture = _iosTwoFingerGesture;
    final iosHadMouseDown = _iosTwoFingerHadMouseDown;
    if (isIOS && !widget.isCamera) {
      _resetIosMultiFingerGestureIfIdle();
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if ((isDesktop || isWebDesktop)) {
      if (widget.isCamera) return;
      await bind.sessionSendPointer(
          sessionId: sessionId,
          msg: json.encode(
              PointerEventToRust(kPointerEventKindTouch, 'scale', 0).toJson()));
    } else {
      // mobile
      _scale = 1;
      // No idea why we need to set the view style to "" here.
      // bind.sessionSetViewStyle(sessionId: sessionId, value: "");
    }
    if (!isSpecialHoldDragActive &&
        !(isIOS &&
            !widget.isCamera &&
            iosGesture == _IosTwoFingerGesture.verticalScroll &&
            !iosHadMouseDown)) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  get onHoldDragCancel => null;
  void _sendIosAppSwitch({required bool reverse}) {
    final isMac = ffiModel.pi.platform == kPeerPlatformMacOS;
    final saved = (
      inputModel.ctrl,
      inputModel.shift,
      inputModel.alt,
      inputModel.command,
    );
    inputModel.ctrl = false;
    inputModel.shift = reverse;
    inputModel.alt = !isMac;
    inputModel.command = isMac;
    try {
      inputModel.inputKey('VK_TAB');
    } finally {
      inputModel.ctrl = saved.$1;
      inputModel.shift = saved.$2;
      inputModel.alt = saved.$3;
      inputModel.command = saved.$4;
    }
  }

  get onThreeFingerVerticalDragStart => ffi.ffiModel.isPeerAndroid
      ? null
      : (DragStartDetails d) {
          _iosThreeFingerDelta = Offset.zero;
          if (!isIOS || widget.isCamera) {
            _iosScrollHapticSent = false;
          }
        };

  get onThreeFingerVerticalDragEnd => ffi.ffiModel.isPeerAndroid
      ? null
      : (DragEndDetails d) {
          if (isIOS && !widget.isCamera) {
            _resetIosMultiFingerGestureIfIdle();
          }
        };

  get onThreeFingerVerticalDragUpdate => ffi.ffiModel.isPeerAndroid
      ? null
      : (DragUpdateDetails d) {
          if (isIOS && !widget.isCamera) {
            if (_iosActivePointers.length != 3) return;
            _iosThreeFingerDelta += d.delta;
            final dx = _iosThreeFingerDelta.dx.abs();
            final dy = _iosThreeFingerDelta.dy.abs();
            if (_iosThreeFingerIntent == _IosThreeFingerIntent.pending) {
              if (dx >= 36.0 && dx > dy * 1.1) {
                _iosThreeFingerIntent = _IosThreeFingerIntent.appSwitch;
                HapticFeedback.lightImpact();
                _sendIosAppSwitch(reverse: _iosThreeFingerDelta.dx < 0);
                return;
              }
              if (dy >= 8.0 && dy > dx) {
                _iosThreeFingerIntent = _IosThreeFingerIntent.scroll;
                _iosThreeFingerScrollIntegral +=
                    _iosThreeFingerDelta.dy /
                        5.0 *
                        IosRemoteInputSensitivity.scrollMultiplier;
              } else {
                return;
              }
            } else if (_iosThreeFingerIntent ==
                _IosThreeFingerIntent.appSwitch) {
              return;
            } else {
              _iosThreeFingerScrollIntegral +=
                  d.delta.dy /
                      5.0 *
                      IosRemoteInputSensitivity.scrollMultiplier;
            }
            final steps = _iosThreeFingerScrollIntegral.truncate();
            if (steps != 0) {
              _iosThreeFingerScrollIntegral -= steps;
              inputModel.scroll(steps);
              if (!_iosScrollHapticSent) {
                _iosScrollHapticSent = true;
                HapticFeedback.selectionClick();
              }
            }
            return;
          }
          _mouseScrollIntegral += d.delta.dy / 5.0;
          final rawSteps = _mouseScrollIntegral.truncate();
          if (rawSteps != 0) {
            final steps = rawSteps.clamp(-2, 2);
            _mouseScrollIntegral -= steps;
            inputModel.scroll(steps);
            if (isIOS && !_iosScrollHapticSent) {
              _iosScrollHapticSent = true;
              HapticFeedback.selectionClick();
            }
          }
        };

  makeGestures(BuildContext context) {
    return <Type, GestureRecognizerFactory>{
      // Official
      TapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(), (instance) {
        instance
          ..onTapDown = onTapDown
          ..onTapUp = onTapUp
          ..onTap = onTap;
      }),
      DoubleTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleTapGestureRecognizer>(
              () => DoubleTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleTapDown = onDoubleTapDown
          ..onDoubleTap = onDoubleTap;
      }),
      LongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(), (instance) {
        instance
          ..onLongPressDown = onLongPressDown
          ..onLongPressUp = onLongPressUp
          ..onLongPressCancel = onLongPressCancel
          ..onLongPress = onLongPress
          ..onLongPressMoveUpdate = onLongPressMoveUpdate;
      }),
      // Customized
      HoldTapMoveGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<HoldTapMoveGestureRecognizer>(
              () => HoldTapMoveGestureRecognizer(),
              (instance) => instance
                ..onHoldDragStart = onHoldDragStart
                ..onHoldDragUpdate = onHoldDragUpdate
                ..onHoldDragCancel = onHoldDragCancel
                ..onHoldDragEnd = onHoldDragEnd),
      DoubleFinerTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleFinerTapGestureRecognizer>(
              () => DoubleFinerTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleFinerTap = onDoubleFinerTap
          ..onDoubleFinerTapDown = onDoubleFinerTapDown;
      }),
      CustomTouchGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<CustomTouchGestureRecognizer>(
              () => CustomTouchGestureRecognizer(), (instance) {
        instance.onOneFingerPanStart =
            (DragStartDetails d) => onOneFingerPanStart(context, d);
        instance
          ..onOneFingerPanUpdate = onOneFingerPanUpdate
          ..onOneFingerPanEnd = onOneFingerPanEnd
          ..onOneFingerPanCancel = onOneFingerPanCancel
          ..onTwoFingerScaleStart = onTwoFingerScaleStart
          ..onTwoFingerScaleUpdate = onTwoFingerScaleUpdate
          ..onTwoFingerScaleEnd = onTwoFingerScaleEnd
          ..onThreeFingerVerticalDragStart = onThreeFingerVerticalDragStart
          ..onThreeFingerVerticalDragUpdate = onThreeFingerVerticalDragUpdate
          ..onThreeFingerVerticalDragEnd = onThreeFingerVerticalDragEnd;
      }),
    };
  }
}

class RawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final MouseCursor? cursor;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  RawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.cursor,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: inputModel.onPointHoverImage,
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
        inputModel.onPointDownImage(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
        inputModel.onPointUpImage(evt);
      },
      onPointerMove: inputModel.onPointMoveImage,
      onPointerSignal: inputModel.onPointerSignalImage,
      onPointerPanZoomStart: inputModel.onPointerPanZoomStart,
      onPointerPanZoomUpdate: inputModel.onPointerPanZoomUpdate,
      onPointerPanZoomEnd: inputModel.onPointerPanZoomEnd,
      child: MouseRegion(
        cursor: inputModel.isViewOnly
            ? MouseCursor.defer
            : (cursor ?? MouseCursor.defer),
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}

class CameraRawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  CameraRawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (evt) {
        final offset = evt.position;
        double x = offset.dx;
        double y = max(0.0, offset.dy);
        inputModel.handlePointerDevicePos(
            kPointerEventKindMouse, x, y, true, kMouseEventTypeDefault);
      },
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
      },
      child: MouseRegion(
        cursor: MouseCursor.defer,
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}
