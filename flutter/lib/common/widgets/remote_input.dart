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
import './ios_canvas_gesture_recognizer.dart';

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

enum _IosTwoFingerGesture {
  pending,
  pinch,
  verticalScroll,
  horizontalScroll,
  pan,
}

enum _IosThreeFingerIntent { pending, scroll, appSwitch }

class IosRemoteInputSensitivity {
  static double scrollMultiplier = 1.0;
  static double cursorMultiplier = 1.0;

  static void update({
    required double scroll,
    required double cursor,
  }) {
    scrollMultiplier = scroll.clamp(0.2, 3.0).toDouble();
    cursorMultiplier = cursor.clamp(0.2, 3.0).toDouble();
  }
}

/// Whether a classified iOS two-finger intent may run while the local canvas
/// is locked. Locking blocks local zoom/pan but keeps remote wheel scrolling.
bool iosTwoFingerIntentAllowedWithCanvasLock({
  required bool canvasLocked,
  required IosTwoFingerIntent intent,
}) {
  if (!canvasLocked) return true;
  return intent == IosTwoFingerIntent.verticalScroll ||
      intent == IosTwoFingerIntent.horizontalScroll;
}

bool iosTwoFingerWheelHitsRemote({
  required bool Function(Offset local) hitsRemote,
  required Offset? firstLocal,
  required Offset? secondLocal,
}) {
  if (firstLocal == null || secondLocal == null) return false;
  return hitsRemote(firstLocal) && hitsRemote(secondLocal);
}

bool iosTwoFingerInitialBlockedScroll({
  required bool hitsRemote,
  required bool canControl,
}) =>
    !hitsRemote || !canControl;

IosTwoFingerIntent resolveIosTwoFingerScrollIntent({
  required IosTwoFingerIntent intent,
  required bool hitsRemote,
  required bool canControl,
  required bool primaryAxisPannable,
  bool supportsHorizontalScroll = true,
}) {
  if (intent != IosTwoFingerIntent.verticalScroll &&
      intent != IosTwoFingerIntent.horizontalScroll) {
    return intent;
  }
  if (intent == IosTwoFingerIntent.horizontalScroll &&
      !supportsHorizontalScroll) {
    return primaryAxisPannable
        ? IosTwoFingerIntent.pan
        : IosTwoFingerIntent.pending;
  }
  if (hitsRemote && canControl) return intent;
  if (primaryAxisPannable) return IosTwoFingerIntent.pan;
  return IosTwoFingerIntent.pending;
}

bool iosTwoFingerPendingHadBlockedScrollUpdate({
  required bool hadBlockedScroll,
  required bool hitsRemote,
  required bool canControl,
  required IosTwoFingerIntent classified,
  required IosTwoFingerIntent resolved,
}) {
  if (hadBlockedScroll) return true;
  if (!hitsRemote || !canControl) return true;
  if (resolved != IosTwoFingerIntent.pending) return false;
  return classified == IosTwoFingerIntent.verticalScroll ||
      classified == IosTwoFingerIntent.horizontalScroll;
}

double iosTwoFingerInitialScrollDelta({
  required bool firstFrame,
  required bool hadBlockedScroll,
  required double accumulatedDelta,
  required double frameDelta,
}) {
  if (firstFrame) {
    return hadBlockedScroll ? 0.0 : accumulatedDelta;
  }
  return frameDelta;
}

({bool suppress, bool nextWasOffRemote, bool resetAccumulator})
    iosTwoFingerScrollFrameDecision({
  required bool hitsRemote,
  required bool wasOffRemote,
}) {
  if (!hitsRemote) {
    return (
      suppress: true,
      nextWasOffRemote: true,
      resetAccumulator: true,
    );
  }
  if (wasOffRemote) {
    return (
      suppress: true,
      nextWasOffRemote: false,
      resetAccumulator: true,
    );
  }
  return (
    suppress: false,
    nextWasOffRemote: false,
    resetAccumulator: false,
  );
}

int iosTwoFingerWheelSteps({
  required bool hitsRemote,
  required IosWheelAccumulator accumulator,
  required double dy,
  required double sensitivity,
}) {
  if (!hitsRemote) return 0;
  return accumulator.add(dy, sensitivity: sensitivity);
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
  final Set<int> _iosActivePointers = <int>{};
  late SessionID _iosSessionId;
  bool _iosHandleSinglePointerTap() =>
      isIOS && !widget.isCamera && !ffiModel.isPeerMobile;
  bool _iosTouchHandledByRecognizer() =>
      _iosHandleSinglePointerTap() &&
      lastDeviceKind == PointerDeviceKind.touch;
  Offset _iosThreeFingerDelta = Offset.zero;
  _IosThreeFingerIntent _iosThreeFingerIntent = _IosThreeFingerIntent.pending;
  bool _iosScrollHapticSent = false;
  _IosTwoFingerGesture _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
  Offset _iosTwoFingerDelta = Offset.zero;
  bool _iosTwoFingerPendingHadBlockedScroll = false;
  bool _iosTwoFingerScrollWasOffRemote = false;
  final IosWheelAccumulator _iosTwoFingerWheel = IosWheelAccumulator();
  final IosWheelAccumulator _iosThreeFingerWheel = IosWheelAccumulator();
  bool _iosTwoFingerHadMouseDown = false;
  final IosTwoFingerGestureTracker _iosTwoFingerTracker =
      IosTwoFingerGestureTracker();
  Offset? _iosTwoFingerLastPinchFocal;
  double? _iosTwoFingerLastPinchSpan;
  double _iosLastPinchScale = 1.0;
  bool _iosTwoFingerScrollLocked = false;
  final Map<int, Offset> _iosPointerLocal = <int, Offset>{};
  late final IosCanvasGestureExecutor _iosGestureExecutor;
  late final _IosCanvasGestureHandler _iosGestureTarget;
  late final _IosCanvasInputBridgeProxy _iosGestureBridge;
  IosCanvasGestureRecognizer? _iosGestureRecognizer;
  IosInputRound? _iosTwoFingerRound;
  IosInputRound? _iosThreeFingerRound;
  IosInputRound? _iosLegacyPanRound;
  IosInputRound? _iosHoldDragRound;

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
    _iosGestureBridge = _IosCanvasInputBridgeProxy(this);
    _iosGestureExecutor = IosCanvasGestureExecutor(
      bridge: _iosGestureBridge,
      queue: inputModel.iosInputQueue,
    );
    _iosGestureTarget = _IosCanvasGestureHandler(this, _iosGestureExecutor);
    _syncIosGestureValidity();
    ffiModel.addListener(_onIosGestureFfiChanged);
    inputModel.addIosDuplicateTouchListener(_onIosDuplicateTouch);
  }

  @override
  void didUpdateWidget(covariant RawTouchGestureDetectorRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi != widget.ffi) {
      oldWidget.ffi.ffiModel.removeListener(_onIosGestureFfiChanged);
      ffiModel.addListener(_onIosGestureFfiChanged);
      _syncIosGestureValidity();
    }
    if (_iosSessionId != widget.ffi.sessionId) {
      _iosSessionId = widget.ffi.sessionId;
      _resetIosMultiFingerGesture();
      _resetIosCanvasGesture();
    }
  }

  @override
  void dispose() {
    ffiModel.removeListener(_onIosGestureFfiChanged);
    inputModel.removeIosDuplicateTouchListener(_onIosDuplicateTouch);
    _resetIosMultiFingerGesture();
    _iosGestureRecognizer?.machine.dispose();
    _iosGestureExecutor.dispose();
    _iosGestureRecognizer = null;
    super.dispose();
  }

  void _onIosDuplicateTouch(int pointer) {
    _iosGestureRecognizer?.revokePointer(pointer);
    _iosGestureExecutor.cancelQueuedClickForPointer(pointer);
  }

  void _resetIosCanvasGesture() {
    final recognizer = _iosGestureRecognizer;
    if (recognizer != null) {
      recognizer.resetForInvalidation();
    }
    _iosGestureExecutor.invalidate();
  }

  int _iosGestureEpoch = 0;
  int _iosGestureGeneration = 0;
  int _iosGestureRound = 0;
  bool _iosGestureCanControl = true;
  bool _iosGestureTouchMode = false;
  bool _iosGestureRelativeMode = false;

  void _syncIosGestureValidity() {
    _iosGestureEpoch = ffiModel.iosReconnectEpoch;
    _iosGestureGeneration = ffi.sessionGeneration;
    _iosGestureRound = ffiModel.rustConnectionRound;
    _iosGestureCanControl = _iosCanControlNow;
    _iosGestureTouchMode = ffiModel.touchMode;
    _iosGestureRelativeMode = inputModel.relativeMouseMode.value;
  }

  bool get _iosCanControlNow {
    final model = ffiModel;
    return !model.viewOnly && model.keyboard && !inputModel.isViewCamera;
  }

  void _onIosGestureFfiChanged() {
    if (!isIOS) return;
    if (_iosGestureEpoch == ffiModel.iosReconnectEpoch &&
        _iosGestureGeneration == ffi.sessionGeneration &&
        _iosGestureRound == ffiModel.rustConnectionRound &&
        _iosGestureCanControl == _iosCanControlNow &&
        _iosGestureTouchMode == ffiModel.touchMode &&
        _iosGestureRelativeMode == inputModel.relativeMouseMode.value) {
      return;
    }
    _syncIosGestureValidity();
    _resetIosCanvasGesture();
  }

  void _resetIosMultiFingerGesture() {
    _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
    _iosTwoFingerDelta = Offset.zero;
    _iosTwoFingerPendingHadBlockedScroll = false;
    _iosTwoFingerScrollWasOffRemote = false;
    _iosTwoFingerWheel.reset();
    _iosTwoFingerHadMouseDown = false;
    _iosTwoFingerTracker.reset();
    _iosTwoFingerLastPinchFocal = null;
    _iosTwoFingerLastPinchSpan = null;
    _iosLastPinchScale = 1.0;
    _iosTwoFingerScrollLocked = false;
    _iosThreeFingerDelta = Offset.zero;
    _iosThreeFingerWheel.reset();
    _iosThreeFingerIntent = _IosThreeFingerIntent.pending;
    _iosScrollHapticSent = false;
    _scale = 1;
  }

  void _resetIosMultiFingerGestureIfIdle() {
    if (_iosActivePointers.isEmpty) {
      _resetIosMultiFingerGesture();
    }
  }

  void _onIosPointerDown(PointerDownEvent e) {
    if (!isIOS) return;
    if (sessionId != _iosSessionId) {
      _iosSessionId = sessionId;
      _resetIosMultiFingerGesture();
    }
    _iosActivePointers.add(e.pointer);
    _iosPointerLocal[e.pointer] = e.localPosition;
    if (_iosActivePointers.length == 1) {
      _resetIosMultiFingerGesture();
    }
  }

  void _onIosPointerMove(PointerMoveEvent e) {
    if (!isIOS) return;
    if (_iosPointerLocal.containsKey(e.pointer)) {
      _iosPointerLocal[e.pointer] = e.localPosition;
    }
  }

  void _onIosPointerUp(PointerUpEvent e) {
    if (!isIOS) return;
    _iosActivePointers.remove(e.pointer);
    _iosPointerLocal.remove(e.pointer);
    if (_iosActivePointers.isEmpty) {
      scheduleMicrotask(_resetIosMultiFingerGesture);
    }
  }

  void _onIosPointerCancel(PointerCancelEvent e) {
    if (!isIOS) return;
    _iosActivePointers.remove(e.pointer);
    _iosPointerLocal.remove(e.pointer);
    _resetIosMultiFingerGesture();
  }

  ({Offset first, Offset second})? _iosCurrentTwoFingerLocals() {
    if (_iosActivePointers.length < 2) return null;
    final pointers = _iosActivePointers.toList();
    final first = _iosPointerLocal[pointers[0]];
    final second = _iosPointerLocal[pointers[1]];
    if (first == null || second == null) return null;
    return (first: first, second: second);
  }

  @override
  Widget build(BuildContext context) {
    final iosCanvasGesture = _iosHandleSinglePointerTap();
    final gestures = iosCanvasGesture
        ? <Type, GestureRecognizerFactory>{
            ...makeGestures(
              context,
              supportedDevices: const <PointerDeviceKind>{
                PointerDeviceKind.stylus,
                PointerDeviceKind.invertedStylus,
              },
            ),
            ..._makeIosCanvasGestures(),
          }
        : makeGestures(context);
    final detector = RawGestureDetector(
      child: widget.child,
      gestures: gestures,
    );
    if (!isIOS || iosCanvasGesture) return detector;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onIosPointerDown,
      onPointerMove: _onIosPointerMove,
      onPointerUp: _onIosPointerUp,
      onPointerCancel: _onIosPointerCancel,
      child: detector,
    );
  }

  Map<Type, GestureRecognizerFactory> _makeIosCanvasGestures() {
    return <Type, GestureRecognizerFactory>{
      IosCanvasGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<IosCanvasGestureRecognizer>(
        () => IosCanvasGestureRecognizer(
          target: _iosGestureTarget,
          isAllowed: _iosCanStartAt,
          isTwoFingerAllowed: _iosCanStartTwoFingerAt,
          transformSignature: _iosTransformSignature,
          viewportSignature: _iosViewportSignature,
          shouldIgnorePointer: _iosShouldIgnorePointer,
        ),
        (instance) {
          _iosGestureRecognizer = instance;
        },
      ),
    };
  }

  bool _iosCanStartAt(Offset local, Offset global) {
    if (!_iosHandleSinglePointerTap()) return false;
    final ffiModel = this.ffiModel;
    if (ffiModel.viewOnly || !ffiModel.keyboard) return false;
    if (ffi.inputModel.isViewCamera) return false;
    final cursorModel = ffi.cursorModel;
    if (cursorModel.shouldBlockGlobal(global)) return false;
    return cursorModel.getRemotePosInRect(local) != null;
  }

  /// Local canvas zoom/pan only needs a usable, unoccluded canvas.
  /// It deliberately ignores remote control permissions and letterboxing.
  bool _iosCanStartTwoFingerAt(Offset local, Offset global) {
    if (!_iosHandleSinglePointerTap()) return false;
    if (ffi.imageModel.image == null) return false;
    if (ffi.cursorModel.shouldBlockGlobal(global)) return false;
    return true;
  }

  bool _iosShouldIgnorePointer(PointerEvent event) {
    if (event.kind != PointerDeviceKind.touch) return false;
    return inputModel.shouldIgnoreTouchEvent(event);
  }

  Object _iosTransformSignature() {
    if (!mounted) return const <Object?>[];
    final canvas = ffi.canvasModel;
    final media = MediaQueryData.fromView(View.of(context));
    final rect = ffiModel.rect;
    return Object.hash(
      ffiModel.pi.currentDisplay,
      ffiModel.pi.displays.length,
      rect?.left,
      rect?.top,
      rect?.width,
      rect?.height,
      ffi.cursorModel.displayOriginX,
      ffi.cursorModel.displayOriginY,
      canvas.scale,
      canvas.x,
      canvas.y,
      canvas.getAdjustY(),
      media.orientation,
      media.size,
      media.padding,
      media.viewPadding,
    );
  }

  /// Viewport-only signature for multi-finger gestures. Canvas zoom/pan
  /// itself must not invalidate an in-flight two-finger gesture.
  Object _iosViewportSignature() {
    if (!mounted) return const <Object?>[];
    final media = MediaQueryData.fromView(View.of(context));
    final rect = ffiModel.rect;
    return Object.hash(
      sessionId,
      ffi.sessionGeneration,
      ffiModel.iosReconnectEpoch,
      ffiModel.pi.currentDisplay,
      ffiModel.pi.displays.length,
      rect?.left,
      rect?.top,
      rect?.width,
      rect?.height,
      ffi.cursorModel.displayOriginX,
      ffi.cursorModel.displayOriginY,
      ffi.canvasModel.getAdjustY(),
      media.orientation,
      media.size,
      media.padding,
      media.viewPadding,
      media.viewInsets,
    );
  }

  void _handleIosCanvasTwoFingerStart(
      Offset focalLocal, Offset focalGlobal,
      {Offset? firstLocal, Offset? secondLocal}) {
    _iosGestureExecutor.invalidateClickGroup();
    _iosTwoFingerRound = _iosGestureBridge.captureRound();
    _beginIosTwoFingerGesture(focalLocal, firstLocal, secondLocal);
  }

  void _beginIosTwoFingerGesture(
      Offset focalLocal, Offset? firstLocal, Offset? secondLocal) {
    _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
    _iosTwoFingerDelta = Offset.zero;
    _iosTwoFingerPendingHadBlockedScroll = iosTwoFingerInitialBlockedScroll(
      hitsRemote: _iosTwoFingersHitRemote(firstLocal, secondLocal),
      canControl: _iosGestureBridge.canControl,
    );
    _iosTwoFingerScrollWasOffRemote = false;
    _iosTwoFingerWheel.reset();
    _iosScrollHapticSent = false;
    _scale = 1.0;
    _iosTwoFingerScrollLocked = false;
    _iosTwoFingerTracker.begin(
      focalLocal: focalLocal,
      firstLocal: firstLocal,
      secondLocal: secondLocal,
    );
    _iosTwoFingerLastPinchFocal = null;
    _iosTwoFingerLastPinchSpan = null;
    _iosLastPinchScale = 1.0;
  }

  void _handleIosCanvasTwoFingerUpdate(
      Offset focalLocal, Offset focalGlobal, Offset delta, double scale,
      {Offset? firstLocal, Offset? secondLocal}) {
    _updateIosTwoFingerMotion(
      localFocal: focalLocal,
      delta: delta,
      scale: scale,
      firstLocal: firstLocal,
      secondLocal: secondLocal,
    );
  }

  IosTwoFingerIntent _classifyIosTwoFingerIntent({
    required Offset localFocal,
    Offset? firstLocal,
    Offset? secondLocal,
    double? scale,
  }) {
    return _iosTwoFingerTracker.classify(
      focalLocal: localFocal,
      firstLocal: firstLocal,
      secondLocal: secondLocal,
      scale: scale,
      isPrimaryAxisPannable: _iosPrimaryAxisPannable,
      enableHorizontalScroll: !ffiModel.isPeerMobile,
    );
  }

  bool _iosPrimaryAxisPannable(Offset delta) {
    final image = ffi.imageModel.image;
    if (image == null || image.width <= 0 || image.height <= 0) return false;
    final canvas = ffi.canvasModel;
    final size = canvas.getSize();
    final scaledWidth = image.width * canvas.scale;
    final scaledHeight = image.height * canvas.scale;
    const epsilon = 0.5;
    if (delta.dx.abs() >= delta.dy.abs()) {
      return scaledWidth > size.width + epsilon;
    }
    return scaledHeight > size.height + epsilon;
  }

  bool _iosTwoFingersHitRemote(Offset? firstLocal, Offset? secondLocal) {
    final cursorModel = ffi.cursorModel;
    return iosTwoFingerWheelHitsRemote(
      hitsRemote: (local) => cursorModel.getIosRemotePosInRect(local) != null,
      firstLocal: firstLocal,
      secondLocal: secondLocal,
    );
  }

  void _updateIosTwoFingerMotion({
    required Offset localFocal,
    required Offset delta,
    Offset? firstLocal,
    Offset? secondLocal,
    double? scale,
  }) {
    _iosTwoFingerDelta += delta;
    final tracker = _iosTwoFingerTracker;
    var firstFrame = false;
    if (_iosTwoFingerGesture == _IosTwoFingerGesture.pending) {
      final hitsRemote = _iosTwoFingersHitRemote(firstLocal, secondLocal);
      final canControl = _iosGestureBridge.canControl;
      final classified = _classifyIosTwoFingerIntent(
        localFocal: localFocal,
        firstLocal: firstLocal,
        secondLocal: secondLocal,
        scale: scale,
      );
      final intent = resolveIosTwoFingerScrollIntent(
        intent: classified,
        hitsRemote: hitsRemote,
        canControl: canControl,
        primaryAxisPannable: _iosPrimaryAxisPannable(_iosTwoFingerDelta),
        supportsHorizontalScroll: !ffiModel.isPeerMobile,
      );
      _iosTwoFingerPendingHadBlockedScroll =
          iosTwoFingerPendingHadBlockedScrollUpdate(
        hadBlockedScroll: _iosTwoFingerPendingHadBlockedScroll,
        hitsRemote: hitsRemote,
        canControl: canControl,
        classified: classified,
        resolved: intent,
      );
      if (intent == IosTwoFingerIntent.pending) {
        return;
      }
      _iosTwoFingerGesture = switch (intent) {
        IosTwoFingerIntent.pinch => _IosTwoFingerGesture.pinch,
        IosTwoFingerIntent.verticalScroll =>
          _IosTwoFingerGesture.verticalScroll,
        IosTwoFingerIntent.horizontalScroll =>
          _IosTwoFingerGesture.horizontalScroll,
        IosTwoFingerIntent.pan => _IosTwoFingerGesture.pan,
        IosTwoFingerIntent.pending => _IosTwoFingerGesture.pending,
      };
      firstFrame = true;
    } else if ((_iosTwoFingerGesture == _IosTwoFingerGesture.verticalScroll ||
            _iosTwoFingerGesture == _IosTwoFingerGesture.horizontalScroll) &&
        !_iosTwoFingerScrollLocked) {
      if (tracker.isPinchIntent(
        focalLocal: localFocal,
        firstLocal: firstLocal,
        secondLocal: secondLocal,
        scale: scale,
      )) {
        _iosTwoFingerGesture = _IosTwoFingerGesture.pinch;
        _iosTwoFingerWheel.reset();
        firstFrame = true;
      }
    }

    final intent = switch (_iosTwoFingerGesture) {
      _IosTwoFingerGesture.pending => IosTwoFingerIntent.pending,
      _IosTwoFingerGesture.pinch => IosTwoFingerIntent.pinch,
      _IosTwoFingerGesture.verticalScroll => IosTwoFingerIntent.verticalScroll,
      _IosTwoFingerGesture.horizontalScroll =>
        IosTwoFingerIntent.horizontalScroll,
      _IosTwoFingerGesture.pan => IosTwoFingerIntent.pan,
    };
    if (!iosTwoFingerIntentAllowedWithCanvasLock(
      canvasLocked: canvasLocked,
      intent: intent,
    )) {
      return;
    }

    switch (_iosTwoFingerGesture) {
      case _IosTwoFingerGesture.verticalScroll:
        final dy = iosTwoFingerInitialScrollDelta(
          firstFrame: firstFrame,
          hadBlockedScroll: _iosTwoFingerPendingHadBlockedScroll,
          accumulatedDelta: _iosTwoFingerDelta.dy,
          frameDelta: delta.dy,
        );
        _scrollFromIosTwoFingerDrag(
          dy,
          hitsRemote: _iosTwoFingersHitRemote(firstLocal, secondLocal),
        );
        return;
      case _IosTwoFingerGesture.horizontalScroll:
        final dx = iosTwoFingerInitialScrollDelta(
          firstFrame: firstFrame,
          hadBlockedScroll: _iosTwoFingerPendingHadBlockedScroll,
          accumulatedDelta: _iosTwoFingerDelta.dx,
          frameDelta: delta.dx,
        );
        _scrollFromIosTwoFingerDrag(
          dx,
          hitsRemote: _iosTwoFingersHitRemote(firstLocal, secondLocal),
          horizontal: true,
        );
        return;
      case _IosTwoFingerGesture.pan:
        final effectiveDelta = firstFrame ? _iosTwoFingerDelta : delta;
        ffi.canvasModel.panX(effectiveDelta.dx);
        ffi.canvasModel.panY(effectiveDelta.dy);
        return;
      case _IosTwoFingerGesture.pinch:
        _applyIosTwoFingerPinch(
          localFocal: localFocal,
          firstFrame: firstFrame,
          firstLocal: firstLocal,
          secondLocal: secondLocal,
          scale: scale,
        );
        return;
      case _IosTwoFingerGesture.pending:
        return;
    }
  }

  void _applyIosTwoFingerPinch({
    required Offset localFocal,
    required bool firstFrame,
    Offset? firstLocal,
    Offset? secondLocal,
    double? scale,
  }) {
    final tracker = _iosTwoFingerTracker;
    final baseline = tracker.baselineFocal;
    if (baseline == null) return;
    final dNow = tracker.spanNow(firstLocal, secondLocal, scale: scale);
    final d0 = tracker.initialSpan;
    double scaleFactor;
    Offset prevLocalFocal;
    if (firstFrame) {
      if (dNow != null && d0 != null && d0 > 0) {
        scaleFactor = dNow / d0;
      } else if (scale != null && scale.isFinite && scale > 0) {
        scaleFactor = scale;
      } else {
        return;
      }
      prevLocalFocal = baseline;
    } else {
      final prevSpan = _iosTwoFingerLastPinchSpan;
      if (dNow != null && prevSpan != null && prevSpan > 0) {
        scaleFactor = dNow / prevSpan;
      } else if (scale != null &&
          scale.isFinite &&
          scale > 0 &&
          _iosLastPinchScale > 0) {
        scaleFactor = scale / _iosLastPinchScale;
      } else {
        return;
      }
      prevLocalFocal = _iosTwoFingerLastPinchFocal ?? baseline;
    }
    if (!scaleFactor.isFinite || scaleFactor <= 0) return;
    ffi.canvasModel.updateIosTwoFingerPinch(
      scaleFactor: scaleFactor,
      prevLocalFocal: prevLocalFocal,
      localFocal: localFocal,
    );
    if (dNow != null) {
      _iosTwoFingerLastPinchSpan = dNow;
    }
    _iosTwoFingerLastPinchFocal = localFocal;
    if (scale != null && scale.isFinite && scale > 0) {
      _iosLastPinchScale = scale;
    }
  }

  void _handleIosCanvasTwoFingerEnd() {
    _iosTwoFingerRound = null;
    _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
    _iosTwoFingerDelta = Offset.zero;
    _iosTwoFingerWheel.reset();
    _iosTwoFingerTracker.reset();
    _iosTwoFingerLastPinchFocal = null;
    _iosTwoFingerLastPinchSpan = null;
    _iosLastPinchScale = 1.0;
    _iosTwoFingerScrollLocked = false;
    _scale = 1;
  }

  void _handleIosCanvasThreeFingerStart(
      Offset focalLocal, Offset focalGlobal) {
    _iosGestureExecutor.invalidateClickGroup();
    _iosThreeFingerRound = _iosGestureBridge.captureRound();
    _handleIosCanvasTwoFingerEnd();
    _iosThreeFingerDelta = Offset.zero;
    _iosThreeFingerWheel.reset();
    _iosThreeFingerIntent = _IosThreeFingerIntent.pending;
    _iosScrollHapticSent = false;
  }

  void _handleIosCanvasThreeFingerUpdate(Offset delta) {
    final round = _iosThreeFingerRound;
    if (round == null ||
        !_iosGestureBridge.canControl ||
        !_iosGestureBridge.isRoundAlive(round)) {
      return;
    }
    _iosThreeFingerDelta += delta;
    final dx = _iosThreeFingerDelta.dx.abs();
    final dy = _iosThreeFingerDelta.dy.abs();
    if (_iosThreeFingerIntent == _IosThreeFingerIntent.pending) {
      if (dx >= 36.0 && dx > dy * 1.1) {
        _iosThreeFingerIntent = _IosThreeFingerIntent.appSwitch;
        HapticFeedback.lightImpact();
        _sendIosAppSwitch(
          reverse: _iosThreeFingerDelta.dx < 0,
          round: round,
        );
        return;
      }
      if (dy >= 8.0 && dy > dx) {
        _iosThreeFingerIntent = _IosThreeFingerIntent.scroll;
        final steps = _iosThreeFingerWheel.add(
          _iosThreeFingerDelta.dy,
          sensitivity: IosRemoteInputSensitivity.scrollMultiplier,
        );
        if (steps != 0) {
          _enqueueIosScroll(steps, round);
          if (!_iosScrollHapticSent) {
            _iosScrollHapticSent = true;
            HapticFeedback.selectionClick();
          }
        }
      } else {
        return;
      }
      return;
    } else if (_iosThreeFingerIntent == _IosThreeFingerIntent.appSwitch) {
      return;
    }
    final steps = _iosThreeFingerWheel.add(
      delta.dy,
      sensitivity: IosRemoteInputSensitivity.scrollMultiplier,
    );
    if (steps != 0) {
      _enqueueIosScroll(steps, round);
      if (!_iosScrollHapticSent) {
        _iosScrollHapticSent = true;
        HapticFeedback.selectionClick();
      }
    }
  }

  void _enqueueIosScroll(int y, IosInputRound round, {int x = 0}) {
    final bridge = _iosGestureBridge;
    inputModel.iosInputQueue.enqueue(() async {
      if (!bridge.canControl || !bridge.isRoundAlive(round)) return;
      await inputModel.scroll(
        y,
        x: x,
        expectedRound: round.rustConnectionRound,
      );
    });
  }

  void _handleIosCanvasThreeFingerEnd() {
    _iosThreeFingerRound = null;
    _iosThreeFingerIntent = _IosThreeFingerIntent.pending;
    _iosThreeFingerDelta = Offset.zero;
    _iosThreeFingerWheel.reset();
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
    if (_iosTouchHandledByRecognizer()) {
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
    if (_iosTouchHandledByRecognizer()) {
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
    if (_iosTouchHandledByRecognizer()) {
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

  onLongPressCancel() {}

  // for mobiles
  onLongPress() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!ffi.ffiModel.isPeerMobile) {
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
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      final round = isIOS ? _iosGestureBridge.captureRound() : null;
      _iosHoldDragRound = round;
      await inputModel.sendMouse('down', MouseButtons.left,
          expectedRound: round?.rustConnectionRound);
    }
  }

  onHoldDragUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await ffi.cursorModel.updatePan(
          _scaleCursorDelta(d.delta), d.localPosition, handleTouch,
          expectedRound: _iosHoldDragRound?.rustConnectionRound);
    }
  }

  onHoldDragEnd(DragEndDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      final round = _iosHoldDragRound;
      _iosHoldDragRound = null;
      await inputModel.sendMouse('up', MouseButtons.left,
          expectedRound: round?.rustConnectionRound);
    }
  }

  onOneFingerPanStart(BuildContext context, DragStartDetails d) async {
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    lastDeviceKind = d.kind ?? lastDeviceKind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    final round = isIOS ? _iosGestureBridge.captureRound() : null;
    if (isIOS) {
      _iosLegacyPanRound = round;
    }
    if (handleTouch) {
      if (lastTapDownDetails != null) {
        await ffi.cursorModel.move(lastTapDownDetails.localPosition.dx,
            lastTapDownDetails.localPosition.dy,
            expectedRound: round?.rustConnectionRound);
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
        await ffi.cursorModel.move(
            _cacheLongPressPosition.dx, _cacheLongPressPosition.dy,
            expectedRound: round?.rustConnectionRound);
      }
      // In relative mouse mode, skip mouse down - only send movement via sendMobileRelativeMouseMove
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('down', MouseButtons.left,
            expectedRound: round?.rustConnectionRound);
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy,
          expectedRound: round?.rustConnectionRound);
    } else {
      final offset = ffi.cursorModel.offset;
      final cursorX = offset.dx;
      final cursorY = offset.dy;
      final visible =
          ffi.cursorModel.getVisibleRect().inflate(1); // extend edges
      final size = MediaQueryData.fromView(View.of(context)).size;
      if (!visible.contains(Offset(cursorX, cursorY))) {
        await ffi.cursorModel.move(size.width / 2, size.height / 2,
            expectedRound: round?.rustConnectionRound);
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
      await inputModel.sendMobileRelativeMouseMove(delta.dx, delta.dy,
          expectedRound: _iosLegacyPanRound?.rustConnectionRound);
    } else {
      await ffi.cursorModel.updatePan(delta, d.localPosition, handleTouch,
          expectedRound: _iosLegacyPanRound?.rustConnectionRound);
    }
  }

  onOneFingerPanEnd(DragEndDetails d) async {
    _touchModePanStarted = false;
    final round = _iosLegacyPanRound;
    _iosLegacyPanRound = null;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isDesktop || isWebDesktop) {
      ffi.cursorModel.clearRemoteWindowCoords();
    }
    if (handleTouch) {
      // In relative mouse mode, skip mouse up - matches the skipped mouse down in onOneFingerPanStart
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('up', MouseButtons.left,
            expectedRound: round?.rustConnectionRound);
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
    _iosLegacyPanRound = null;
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
      _iosTwoFingerRound = _iosGestureBridge.captureRound();
      _iosTwoFingerHadMouseDown =
          _iosTwoFingerHadMouseDown ||
          (_touchModePanStarted && !inputModel.relativeMouseMode.value);
      final locals = _iosCurrentTwoFingerLocals();
      _beginIosTwoFingerGesture(
          d.localFocalPoint, locals?.first, locals?.second);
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
      final locals = _iosCurrentTwoFingerLocals();
      _updateIosTwoFingerMotion(
        localFocal: d.localFocalPoint,
        delta: d.focalPointDelta,
        scale: d.scale,
        firstLocal: locals?.first,
        secondLocal: locals?.second,
      );
      return;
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

  void _scrollFromIosTwoFingerDrag(
    double delta, {
    required bool hitsRemote,
    bool horizontal = false,
  }) {
    final round = _iosTwoFingerRound;
    if (round == null ||
        !_iosGestureBridge.canControl ||
        !_iosGestureBridge.isRoundAlive(round)) {
      return;
    }
    final decision = iosTwoFingerScrollFrameDecision(
      hitsRemote: hitsRemote,
      wasOffRemote: _iosTwoFingerScrollWasOffRemote,
    );
    _iosTwoFingerScrollWasOffRemote = decision.nextWasOffRemote;
    if (decision.resetAccumulator) {
      _iosTwoFingerWheel.reset();
    }
    if (decision.suppress) {
      return;
    }
    // Linear, high-sensitivity accumulation preserving fractional deltas so
    // small two-finger movements feel immediate and steady without stepping jumps.
    final steps = iosTwoFingerWheelSteps(
      hitsRemote: hitsRemote,
      accumulator: _iosTwoFingerWheel,
      dy: delta,
      sensitivity: IosRemoteInputSensitivity.scrollMultiplier,
    );
    if (steps != 0) {
      _iosTwoFingerScrollLocked = true;
      if (horizontal) {
        _enqueueIosScroll(0, round, x: steps);
      } else {
        _enqueueIosScroll(steps, round);
      }
      if (!_iosScrollHapticSent) {
        _iosScrollHapticSent = true;
        HapticFeedback.selectionClick();
      }
    }
  }

  onTwoFingerScaleEnd(ScaleEndDetails d) async {
    final iosGesture = _iosTwoFingerGesture;
    final iosHadMouseDown = _iosTwoFingerHadMouseDown;
    final iosRound = _iosTwoFingerRound;
    if (isIOS && !widget.isCamera) {
      _iosTwoFingerRound = null;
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
            (iosGesture == _IosTwoFingerGesture.verticalScroll ||
                iosGesture == _IosTwoFingerGesture.horizontalScroll) &&
            !iosHadMouseDown)) {
      await inputModel.sendMouse('up', MouseButtons.left,
          expectedRound: iosRound?.rustConnectionRound);
    }
  }

  get onHoldDragCancel => null;
  void _sendIosAppSwitch({required bool reverse, required IosInputRound round}) {
    if (!_iosGestureBridge.isRoundAlive(round) ||
        !_iosGestureBridge.canControl) {
      return;
    }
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
      inputModel.sendIosShortcutKey(
        'VK_TAB',
        expectedRound: round.rustConnectionRound,
      );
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
          } else {
            _iosThreeFingerRound = _iosGestureBridge.captureRound();
          }
        };

  get onThreeFingerVerticalDragEnd => ffi.ffiModel.isPeerAndroid
      ? null
      : (DragEndDetails d) {
          if (isIOS && !widget.isCamera) {
            _iosThreeFingerRound = null;
            _resetIosMultiFingerGestureIfIdle();
          }
        };

  get onThreeFingerVerticalDragUpdate => ffi.ffiModel.isPeerAndroid
      ? null
      : (DragUpdateDetails d) {
          if (isIOS && !widget.isCamera) {
            if (_iosActivePointers.length != 3) return;
            _handleIosCanvasThreeFingerUpdate(d.delta);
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

  makeGestures(BuildContext context,
      {Set<PointerDeviceKind>? supportedDevices}) {
    return <Type, GestureRecognizerFactory>{
      // Official
      TapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(), (instance) {
        instance.supportedDevices = supportedDevices;
        instance
          ..onTapDown = onTapDown
          ..onTapUp = onTapUp
          ..onTap = onTap;
      }),
      DoubleTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleTapGestureRecognizer>(
              () => DoubleTapGestureRecognizer(), (instance) {
        instance.supportedDevices = supportedDevices;
        instance
          ..onDoubleTapDown = onDoubleTapDown
          ..onDoubleTap = onDoubleTap;
      }),
      LongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(), (instance) {
        instance.supportedDevices = supportedDevices;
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
                ..supportedDevices = supportedDevices
                ..onHoldDragStart = onHoldDragStart
                ..onHoldDragUpdate = onHoldDragUpdate
                ..onHoldDragCancel = onHoldDragCancel
                ..onHoldDragEnd = onHoldDragEnd),
      DoubleFinerTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleFinerTapGestureRecognizer>(
              () => DoubleFinerTapGestureRecognizer(), (instance) {
        instance.supportedDevices = supportedDevices;
        instance
          ..onDoubleFinerTap = onDoubleFinerTap
          ..onDoubleFinerTapDown = onDoubleFinerTapDown;
      }),
      CustomTouchGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<CustomTouchGestureRecognizer>(
              () => CustomTouchGestureRecognizer(), (instance) {
        instance.supportedDevices = supportedDevices;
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

class _IosCanvasGestureHandler implements IosCanvasGestureTarget {
  _IosCanvasGestureHandler(this._state, this._executor);

  final _RawTouchGestureDetectorRegionState _state;
  final IosCanvasGestureExecutor _executor;

  @override
  void onTap(Offset local, Offset global, Duration timeStamp,
          {int? pointer}) =>
      _executor.onTap(local, global, timeStamp, pointer: pointer);

  @override
  void onPanStart(Offset local, Offset global) =>
      _executor.onPanStart(local, global);

  @override
  void onPanUpdate(Offset local, Offset global, Offset delta) =>
      _executor.onPanUpdate(local, global, delta);

  @override
  void onPanEnd(Offset local, Offset global) =>
      _executor.onPanEnd(local, global);

  @override
  void onPanCancel(Offset local, Offset global) =>
      _executor.onPanCancel(local, global);

  @override
  bool onLongPressStart(Offset local, Offset global) =>
      _executor.onLongPressStart(local, global);

  @override
  void onLongPressUpdate(Offset local, Offset global, Offset delta) =>
      _executor.onLongPressUpdate(local, global, delta);

  @override
  void onLongPressEnd(Offset local, Offset global) =>
      _executor.onLongPressEnd(local, global);

  @override
  void onLongPressCancel(Offset local, Offset global) =>
      _executor.onLongPressCancel(local, global);

  @override
  bool onRightClick(Offset local, Offset global) =>
      _executor.onRightClick(local, global);

  @override
  void onMultiFingerDown() => _executor.invalidateClickGroup();

  @override
  void onTwoFingerStart(Offset focalLocal, Offset focalGlobal,
          {Offset? firstLocal, Offset? secondLocal}) =>
      _state._handleIosCanvasTwoFingerStart(
        focalLocal,
        focalGlobal,
        firstLocal: firstLocal,
        secondLocal: secondLocal,
      );

  @override
  void onTwoFingerUpdate(
          Offset focalLocal, Offset focalGlobal, Offset delta, double scale,
          {Offset? firstLocal, Offset? secondLocal}) =>
      _state._handleIosCanvasTwoFingerUpdate(
        focalLocal,
        focalGlobal,
        delta,
        scale,
        firstLocal: firstLocal,
        secondLocal: secondLocal,
      );

  @override
  void onTwoFingerEnd() => _state._handleIosCanvasTwoFingerEnd();

  @override
  void onThreeFingerStart(Offset focalLocal, Offset focalGlobal) =>
      _state._handleIosCanvasThreeFingerStart(focalLocal, focalGlobal);

  @override
  void onThreeFingerUpdate(
          Offset focalLocal, Offset focalGlobal, Offset delta) =>
      _state._handleIosCanvasThreeFingerUpdate(delta);

  @override
  void onThreeFingerEnd() => _state._handleIosCanvasThreeFingerEnd();

  @override
  void onHapticLongPress() {
    HapticFeedback.mediumImpact();
  }

  @override
  void onHapticSelectionClick() {
    HapticFeedback.selectionClick();
  }
}

class _IosCanvasInputBridgeProxy implements IosCanvasInputBridge {
  _IosCanvasInputBridgeProxy(this._state);

  final _RawTouchGestureDetectorRegionState _state;

  FFI get _ffi => _state.ffi;
  FfiModel get _ffiModel => _state.ffiModel;
  CursorModel get _cursorModel => _ffi.cursorModel;
  InputModel get _inputModel => _state.inputModel;

  @override
  IosInputRound captureRound() => IosInputRound(
        sessionId: _ffi.sessionId,
        sessionGeneration: _ffi.sessionGeneration,
        iosReconnectEpoch: _ffiModel.iosReconnectEpoch,
        rustConnectionRound: _ffiModel.rustConnectionRound,
      );

  @override
  bool isRoundAlive(IosInputRound round) {
    final ffi = _ffi;
    if (ffi.closed) return false;
    return ffi.sessionId == round.sessionId &&
        ffi.sessionGeneration == round.sessionGeneration &&
        _ffiModel.iosReconnectEpoch == round.iosReconnectEpoch &&
        _ffiModel.rustConnectionRound == round.rustConnectionRound;
  }

  @override
  bool isSessionReady(IosInputRound round) =>
      !_ffiModel.isIosAwaitingRustReady &&
      _ffiModel.pi.isSet.value &&
      !_ffiModel.waitForFirstImage.value;

  @override
  bool get canControl {
    final ffiModel = _ffiModel;
    return !ffiModel.viewOnly && ffiModel.keyboard && !_inputModel.isViewCamera;
  }

  @override
  bool get touchMode => _ffiModel.touchMode;

  @override
  bool get relativeMouseMode => _inputModel.relativeMouseMode.value;

  @override
  bool get specialHoldDragActive => isSpecialHoldDragActive;

  @override
  Object? get transformSignature => _state._iosTransformSignature();

  @override
  bool isBlockedAt(Offset local, Offset global) {
    if (_cursorModel.shouldBlockGlobal(global)) return true;
    return _cursorModel.getRemotePosInRect(local) == null;
  }

  @override
  bool isOccludedAt(Offset local, Offset global) =>
      _cursorModel.shouldBlockGlobal(global);

  @override
  Offset? remotePixelFor(Offset local) =>
      _cursorModel.getIosTapPixel(local);

  @override
  Offset? localForRemotePixel(Offset pixel) =>
      _cursorModel.localForIosRemotePixel(pixel);

  @override
  Future<void> ensureCursorVisible(IosInputRound round) async {
    if (!isRoundAlive(round)) return;
    await _cursorModel
        .ensureIosCursorVisible(expectedRound: round.rustConnectionRound);
  }

  @override
  Future<bool> moveTo(Offset local, Offset global, IosInputRound round) async {
    if (!isRoundAlive(round)) return false;
    return _cursorModel.moveIosCanvas(local, global,
        expectedRound: round.rustConnectionRound);
  }

  @override
  Future<bool> moveToRemotePixel(Offset pixel, IosInputRound round) async {
    if (!isRoundAlive(round)) return false;
    return _cursorModel.moveToIosRemotePixel(pixel,
        expectedRound: round.rustConnectionRound);
  }

  @override
  Future<void> panUpdate(Offset delta, Offset local, Offset global,
      bool touchMode, IosInputRound round) async {
    if (!isRoundAlive(round) || !canControl) return;
    if (touchMode && _cursorModel.shouldBlockGlobal(global)) return;
    await _cursorModel.updatePan(
        _state._scaleCursorDelta(delta), local, touchMode,
        expectedRound: round.rustConnectionRound);
  }

  @override
  Future<void> relativeMove(Offset delta, IosInputRound round) async {
    if (!isRoundAlive(round) || !canControl) return;
    final scaled = _state._scaleCursorDelta(delta);
    await _inputModel.sendMobileRelativeMouseMove(
      scaled.dx,
      scaled.dy,
      expectedRound: round.rustConnectionRound,
    );
  }

  @override
  Future<void> sendButton(
      String type, IosCanvasButton button, IosInputRound round) async {
    if (!isRoundAlive(round)) return;
    await _inputModel.sendIosButton(
      type,
      button == IosCanvasButton.right ? MouseButtons.right : MouseButtons.left,
      expectedRound: round.rustConnectionRound,
    );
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
  final bool Function(PointerDownEvent event)? shouldForwardPointerDown;
  final bool Function(PointerEvent event)? shouldForwardPointerEvent;

  RawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.cursor,
    this.onPointerDown,
    this.onPointerUp,
    this.shouldForwardPointerDown,
    this.shouldForwardPointerEvent,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (evt) {
        if (shouldForwardPointerEvent?.call(evt) ?? true) {
          inputModel.onPointHoverImage(evt);
        }
      },
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
        if (shouldForwardPointerDown?.call(evt) ?? true) {
          inputModel.registerIosCanvasStartedMousePointer(evt);
          inputModel.onPointDownImage(evt);
        }
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
        inputModel.unregisterIosCanvasStartedMousePointer(evt.pointer);
        inputModel.onPointUpImage(evt);
      },
      onPointerCancel: (evt) {
        inputModel.unregisterIosCanvasStartedMousePointer(evt.pointer);
        inputModel.onPointCancelImage(evt);
      },
      onPointerMove: (evt) {
        final canvasStarted =
            inputModel.isIosCanvasStartedMousePointer(evt.pointer);
        if (!canvasStarted &&
            !(shouldForwardPointerEvent?.call(evt) ?? true)) {
          return;
        }
        inputModel.onPointMoveImage(evt, canvasStarted: canvasStarted);
      },
      onPointerSignal: (evt) {
        if (shouldForwardPointerEvent?.call(evt) ?? true) {
          inputModel.onPointerSignalImage(evt);
        }
      },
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
