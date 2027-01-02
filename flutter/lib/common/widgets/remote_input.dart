import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';

import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/utils/ios_canvas_geometry.dart';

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

class IosCanvasSnapBackController {
  IosCanvasSnapBackController({
    required this.canvasModel,
    required TickerProvider vsync,
    required this.canRun,
    required this.disableAnimations,
    required this.viewportSignature,
    Duration duration = const Duration(milliseconds: 160),
  }) : _controller = AnimationController(vsync: vsync, duration: duration) {
    _controller.addListener(_onTick);
    _controller.addStatusListener(_onStatus);
  }

  CanvasModel canvasModel;
  final bool Function() canRun;
  final bool Function() disableAnimations;
  final Object Function() viewportSignature;
  final AnimationController _controller;
  bool _active = false;
  bool _paused = false;
  Offset _start = Offset.zero;
  Offset _target = Offset.zero;
  double _pausedValue = 0.0;
  int _tokenSeq = 0;
  final Set<int> _activeWaitTokens = <int>{};
  Object? _viewportSig;

  bool get isActive => _active;
  bool get isAnimating => _controller.isAnimating;
  bool get isPaused => _paused;

  void _onTick() {
    if (!_active) return;
    if (!canRun()) {
      cancel();
      return;
    }
    final t = Curves.easeOutCubic.transform(_controller.value);
    canvasModel.applyIosOverscrollSnapFrame(
      start: _start,
      target: _target,
      t: t,
    );
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      cancel();
    }
  }

  void _begin(Offset from, Offset target, double fromValue) {
    _start = from;
    _target = target;
    _active = true;
    _paused = false;
    _viewportSig = viewportSignature();
    if (disableAnimations()) {
      canvasModel.applyIosOverscrollSnapFrame(
        start: from,
        target: target,
        t: 1.0,
      );
      cancel();
      return;
    }
    _controller.stop();
    _controller.forward(from: fromValue.clamp(0.0, 1.0).toDouble());
  }

  void start() {
    if (!canRun()) {
      cancel();
      return;
    }
    final from = Offset(canvasModel.x, canvasModel.y);
    final target = canvasModel.iosRestingDisplayTranslation;
    if ((from - target).distance <= 0.01) {
      cancel();
      return;
    }
    _begin(from, target, 0.0);
  }

  void pauseForNewTouch() {
    if (!_active) return;
    if (_controller.isAnimating) {
      _controller.stop();
      _pausedValue = _controller.value;
    }
    _paused = true;
  }

  int? noteTapDispatched() {
    if (!_active) return null;
    if (_controller.isAnimating) {
      _controller.stop();
      _pausedValue = _controller.value;
    }
    _paused = true;
    final token = ++_tokenSeq;
    _activeWaitTokens.add(token);
    return token;
  }

  void noteTapDone(int token) {
    if (!_activeWaitTokens.remove(token)) return;
    if (_activeWaitTokens.isNotEmpty) return;
    resume();
  }

  void resume() {
    if (!_active || !_paused) return;
    if (_activeWaitTokens.isNotEmpty) return;
    if (!canRun()) {
      cancel();
      return;
    }
    if ((_start - _target).distance <= 0.01) {
      cancel();
      return;
    }
    if (disableAnimations()) {
      canvasModel.applyIosOverscrollSnapFrame(
        start: _start,
        target: _target,
        t: 1.0,
      );
      cancel();
      return;
    }
    _paused = false;
    _controller.forward(from: _pausedValue.clamp(0.0, 1.0).toDouble());
  }

  void settleAfterInterruption() {
    if (!canRun()) {
      cancel();
      return;
    }
    if (_active) {
      if (_paused) resume();
      return;
    }
    start();
  }

  void settleAfterPointerRelease() {
    if (_activeWaitTokens.isNotEmpty) return;
    settleAfterInterruption();
  }

  void settleImmediate() {
    cancel();
    canvasModel.clampIosCanvasToResting();
  }

  void handleCanvasModelChanged() {
    if (!_active) return;
    if (!canRun() || viewportSignature() != _viewportSig) {
      cancel();
    }
  }

  void cancel() {
    if (_controller.isAnimating) {
      _controller.stop();
    }
    _active = false;
    _paused = false;
    _pausedValue = 0.0;
    _activeWaitTokens.clear();
    _viewportSig = null;
  }

  void rebindCanvasModel(CanvasModel next) {
    cancel();
    canvasModel = next;
  }

  void dispose() {
    cancel();
    _controller.removeListener(_onTick);
    _controller.removeStatusListener(_onStatus);
    _controller.dispose();
  }
}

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

bool iosLegacyTwoFingerViewportChanged(
  Object? captured,
  Object current,
) =>
    captured != null && captured != current;

/// Returns whether a canvas touch pointer must be ignored as a Magic Mouse
/// duplicate. Snap-back is paused only for touches the recognizer actually
/// tracks, so a deduplicated contact can never leave snap-back paused.
bool iosCanvasTouchPointerIgnored({
  required bool duplicate,
  required void Function() pauseSnapBack,
}) {
  if (duplicate) return true;
  pauseSnapBack();
  return false;
}

/// Captured state for the legacy scale-based iOS two-finger gesture.
///
/// The viewport signature detects rotation or display changes mid-gesture.
/// Once aborted, a committed left button is released exactly once on the
/// captured round and the remainder of the sequence is ignored until a fresh
/// two-finger sequence starts or the aborted sequence has fully drained.
class IosLegacyTwoFingerGestureState {
  Object? _viewportSignature;
  IosInputRound? _round;
  IosInputRound? _mouseDownRound;
  bool _hadMouseDown = false;
  bool _aborted = false;

  Object? get viewportSignature => _viewportSignature;
  bool get hadMouseDown => _hadMouseDown;
  bool get aborted => _aborted;
  IosInputRound? get mouseDownRound => _mouseDownRound;

  void begin({
    required Object? viewportSignature,
    required IosInputRound round,
    bool hadMouseDown = false,
  }) {
    _viewportSignature = viewportSignature;
    _round = round;
    _mouseDownRound = null;
    _hadMouseDown = hadMouseDown;
    _aborted = false;
  }

  /// Records a left-button `down` sent before the two-finger takeover, on the
  /// round that actually sent it, so an abort releases that exact round.
  void adoptMouseDown(IosInputRound round) {
    _mouseDownRound = round;
    _hadMouseDown = true;
  }

  /// Marks the sequence aborted and returns the captured round that must
  /// receive a single left-button `up`, or null for a pure scroll sequence.
  IosInputRound? abortOnViewportChange() {
    if (_aborted) return null;
    _aborted = true;
    final releaseRound = _hadMouseDown ? (_mouseDownRound ?? _round) : null;
    _hadMouseDown = false;
    _mouseDownRound = null;
    _round = null;
    _viewportSignature = null;
    return releaseRound;
  }

  /// Ends the current sequence while preserving [aborted] so trailing updates
  /// and the scale end callback stay ignored.
  void end() {
    _viewportSignature = null;
    _round = null;
    _mouseDownRound = null;
    _hadMouseDown = false;
  }

  /// Clears active state for a fresh view while preserving [aborted] so a
  /// pending scale-end callback cannot release a button on the wrong round.
  void reset() {
    end();
  }

  /// Clears [aborted] only after the aborted sequence has fully drained.
  void clearAborted() {
    _aborted = false;
  }
}

({double scaleFactor, Offset prevFocal})? iosPanToPinchTransition({
  required Offset baselineFocal,
  required Offset? lastFrameFocal,
  required double? lastFrameSpan,
  required double? lastFrameScale,
  required double? currentSpan,
  required double? scale,
  required double? initialSpan,
}) {
  final prevFocal = lastFrameFocal ?? baselineFocal;
  double? scaleFactor;
  if (currentSpan != null &&
      lastFrameSpan != null &&
      lastFrameSpan.isFinite &&
      lastFrameSpan > 0) {
    scaleFactor = currentSpan / lastFrameSpan;
  } else if (scale != null &&
      scale.isFinite &&
      scale > 0 &&
      lastFrameScale != null &&
      lastFrameScale.isFinite &&
      lastFrameScale > 0) {
    scaleFactor = scale / lastFrameScale;
  } else if (currentSpan != null &&
      initialSpan != null &&
      initialSpan.isFinite &&
      initialSpan > 0) {
    scaleFactor = currentSpan / initialSpan;
  }
  if (scaleFactor == null ||
      !scaleFactor.isFinite ||
      scaleFactor <= 0) {
    return null;
  }
  return (scaleFactor: scaleFactor, prevFocal: prevFocal);
}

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
  @visibleForTesting
  final bool debugForceIosCanvasGestures;
  late final InputModel inputModel = ffi.inputModel;
  late final FfiModel ffiModel = ffi.ffiModel;

  RawTouchGestureDetectorRegion({
    required this.child,
    required this.ffi,
    this.isCamera = false,
    this.debugForceIosCanvasGestures = false,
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
    extends State<RawTouchGestureDetectorRegion>
    with SingleTickerProviderStateMixin {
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
  Offset _doubleFinerTapGlobalPosition = Offset.zero;
  final Set<int> _iosActivePointers = <int>{};
  late SessionID _iosSessionId;
  bool _iosHandleSinglePointerTap() =>
      _isIosCanvasEnv && !widget.isCamera && !ffiModel.isPeerMobile;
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
  final IosTwoFingerGestureTracker _iosTwoFingerTracker =
      IosTwoFingerGestureTracker();
  Offset? _iosTwoFingerLastPinchFocal;
  double? _iosTwoFingerLastPinchSpan;
  double _iosLastPinchScale = 1.0;
  bool _iosTwoFingerScrollLocked = false;
  Object? _iosHandoffViewportSig;
  final Map<int, Offset> _iosPointerLocal = <int, Offset>{};
  late final IosCanvasGestureExecutor _iosGestureExecutor;
  late final _IosCanvasGestureHandler _iosGestureTarget;
  late final _IosCanvasInputBridgeProxy _iosGestureBridge;
  IosCanvasGestureRecognizer? _iosGestureRecognizer;
  IosInputRound? _iosTwoFingerRound;
  IosInputRound? _iosThreeFingerRound;
  IosInputRound? _iosLegacyPanRound;
  IosInputRound? _iosHoldDragRound;
  final IosLegacyTwoFingerGestureState _iosLegacyTwoFinger =
      IosLegacyTwoFingerGestureState();
  IosInputRound? _iosLegacyLongPressDownRound;
  bool _iosLegacyLongPressDownSent = false;
  int _iosLegacyLongPressPendingSeq = 0;
  int _iosLegacyPanPendingSeq = 0;
  late final IosCanvasSnapBackController _iosSnapBack;
  StreamSubscription<bool>? _iosRelativeModeSub;
  double? _iosTwoFingerGestureStartScale;
  Offset? _iosTwoFingerLastFrameFocal;
  double? _iosTwoFingerLastFrameSpan;
  double _iosTwoFingerLastFrameScale = 1.0;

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
  bool get _isIosCanvasEnv => isIOS || widget.debugForceIosCanvasGestures;
  bool get _isIosTwoFingerPinchActive =>
      _isIosCanvasEnv &&
      _iosTwoFingerGesture == _IosTwoFingerGesture.pinch &&
      (_iosTwoFingerLastPinchFocal != null ||
          _iosTwoFingerLastPinchSpan != null);
  bool get canvasLocked =>
      (isMobile || _isIosCanvasEnv) && ffi.canvasModel.locked;

  Offset _scaleCursorDelta(Offset delta) {
    if (!_isIosCanvasEnv) return delta;
    return delta * IosRemoteInputSensitivity.cursorMultiplier;
  }

  @override
  void initState() {
    super.initState();
    _iosSnapBack = IosCanvasSnapBackController(
      canvasModel: ffi.canvasModel,
      vsync: this,
      canRun: _canRunIosSnapBack,
      disableAnimations: () =>
          mounted && MediaQuery.disableAnimationsOf(context),
      viewportSignature: _iosViewportIdentitySignature,
    );
    _iosSessionId = sessionId;
    _iosGestureBridge = _IosCanvasInputBridgeProxy(this);
    _iosGestureExecutor = IosCanvasGestureExecutor(
      bridge: _iosGestureBridge,
      queue: inputModel.iosInputQueue,
      onHapticLongPress: () => _iosGestureTarget.onHapticLongPress(),
    );
    _iosGestureTarget = _IosCanvasGestureHandler(this, _iosGestureExecutor);
    _syncIosGestureValidity();
    ffiModel.addListener(_onIosGestureFfiChanged);
    ffi.canvasModel.addListener(_onIosCanvasModelChanged);
    _iosRelativeModeSub =
        inputModel.relativeMouseMode.listen((_) => _onIosGestureFfiChanged());
    inputModel.addIosDuplicateTouchListener(_onIosDuplicateTouch);
  }

  @override
  void didUpdateWidget(covariant RawTouchGestureDetectorRegion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi != widget.ffi) {
      _cancelIosSnapBack();
      _iosSnapBack.rebindCanvasModel(ffi.canvasModel);
      oldWidget.ffi.ffiModel.removeListener(_onIosGestureFfiChanged);
      oldWidget.ffi.canvasModel.removeListener(_onIosCanvasModelChanged);
      ffiModel.addListener(_onIosGestureFfiChanged);
      ffi.canvasModel.addListener(_onIosCanvasModelChanged);
      _syncIosGestureValidity();
      _iosRelativeModeSub?.cancel();
      _iosRelativeModeSub =
          inputModel.relativeMouseMode.listen((_) => _onIosGestureFfiChanged());
    }
    if (_iosSessionId != widget.ffi.sessionId) {
      _iosSessionId = widget.ffi.sessionId;
      _resetIosMultiFingerGesture();
      _resetIosCanvasGesture();
    }
  }

  @override
  void dispose() {
    _invalidatePendingLegacyLongPressDown();
    _invalidatePendingLegacyPanDown();
    _iosRelativeModeSub?.cancel();
    _iosRelativeModeSub = null;
    ffiModel.removeListener(_onIosGestureFfiChanged);
    ffi.canvasModel.removeListener(_onIosCanvasModelChanged);
    inputModel.removeIosDuplicateTouchListener(_onIosDuplicateTouch);
    _iosSnapBack.dispose();
    _resetIosMultiFingerGesture();
    _iosGestureRecognizer?.machine.dispose();
    _iosGestureExecutor.dispose();
    _iosGestureRecognizer = null;
    super.dispose();
  }

  void _onIosDuplicateTouch(int pointer) {
    final recognizer = _iosGestureRecognizer;
    final holdSettle = recognizer != null &&
        (recognizer.machine.isPinchHandoffSequence ||
            recognizer.machine.isPinchHandoffDraining);
    recognizer?.revokePointer(pointer);
    _iosGestureExecutor.cancelQueuedClickForPointer(pointer);
    _iosGestureExecutor.cancelPendingLongPressRightClicks();
    if (!_isIosCanvasEnv) return;
    if (holdSettle && recognizer.machine.contactCount > 0) {
      return;
    }
    _iosSnapBack.settleAfterPointerRelease();
  }

  void _resetIosCanvasGesture({bool settleSameCanvas = false}) {
    _cancelIosSnapBack();
    _invalidatePendingLegacyLongPressDown();
    _invalidatePendingLegacyPanDown();
    _iosHandoffViewportSig = null;
    final recognizer = _iosGestureRecognizer;
    if (recognizer != null) {
      recognizer.resetForInvalidation();
    }
    _iosGestureExecutor.invalidate();
    if (settleSameCanvas) {
      ffi.canvasModel.clampIosCanvasToResting();
    }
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
    if (!_isIosCanvasEnv) return;
    final canControl = _iosCanControlNow;
    final sameSession =
        _iosGestureEpoch == ffiModel.iosReconnectEpoch &&
            _iosGestureGeneration == ffi.sessionGeneration &&
            _iosGestureRound == ffiModel.rustConnectionRound;
    final sameMode = _iosGestureTouchMode == ffiModel.touchMode &&
        _iosGestureRelativeMode == inputModel.relativeMouseMode.value;
    if (sameSession && sameMode && _iosGestureCanControl == canControl) {
      return;
    }
    _syncIosGestureValidity();
    if (sameSession && !sameMode) {
      _resetIosCanvasGesture(settleSameCanvas: true);
      return;
    }
    if (sameSession && sameMode) {
      final recognizer = _iosGestureRecognizer;
      if (recognizer != null &&
          (recognizer.machine.isPinchHandoffSequence ||
              recognizer.machine.isPinchHandoffDraining)) {
        _iosGestureExecutor.invalidate();
        return;
      }
    }
    _resetIosCanvasGesture();
  }

  void _onIosCanvasModelChanged() {
    if (!_isIosCanvasEnv) return;
    final recognizer = _iosGestureRecognizer;
    if (canvasLocked) {
      recognizer?.abortTwoFingerForCanvasChange();
      _iosSnapBack.settleImmediate();
      return;
    }
    final handoffViewportSig = _iosHandoffViewportSig;
    if (recognizer != null &&
        recognizer.machine.isPinchHandoffSequence &&
        handoffViewportSig != null &&
        handoffViewportSig != _iosViewportSignature()) {
      recognizer.abortTwoFingerForCanvasChange();
      _iosSnapBack.settleImmediate();
      return;
    }
    _iosSnapBack.handleCanvasModelChanged();
  }

  void _invalidatePendingLegacyLongPressDown() {
    _iosLegacyLongPressPendingSeq++;
  }

  void _invalidatePendingLegacyPanDown() {
    _iosLegacyPanPendingSeq++;
  }

  bool _isPendingLegacyPanAlive({
    required int pendingSeq,
    required InputModel capturedInput,
    required IosInputRound capturedRound,
    required bool requireTouchMode,
    required bool capturedRelativeMode,
  }) {
    return mounted &&
        pendingSeq == _iosLegacyPanPendingSeq &&
        inputModel == capturedInput &&
        _iosGestureBridge.isRoundAlive(capturedRound) &&
        _iosGestureBridge.canControl &&
        (!requireTouchMode || handleTouch) &&
        inputModel.relativeMouseMode.value == capturedRelativeMode;
  }

  void _resetIosMultiFingerGesture() {
    _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
    _iosTwoFingerDelta = Offset.zero;
    _iosTwoFingerPendingHadBlockedScroll = false;
    _iosTwoFingerScrollWasOffRemote = false;
    _iosTwoFingerWheel.reset();
    _iosLegacyTwoFinger.reset();
    _iosLegacyLongPressDownSent = false;
    _iosLegacyLongPressDownRound = null;
    _invalidatePendingLegacyLongPressDown();
    _invalidatePendingLegacyPanDown();
    _iosTwoFingerTracker.reset();
    _iosTwoFingerLastPinchFocal = null;
    _iosTwoFingerLastPinchSpan = null;
    _iosLastPinchScale = 1.0;
    _iosTwoFingerScrollLocked = false;
    _iosHandoffViewportSig = null;
    _iosTwoFingerGestureStartScale = null;
    _iosTwoFingerLastFrameFocal = null;
    _iosTwoFingerLastFrameSpan = null;
    _iosTwoFingerLastFrameScale = 1.0;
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

  bool _canRunIosSnapBack() {
    if (!_isIosCanvasEnv || widget.isCamera || ffi.closed || canvasLocked) {
      return false;
    }
    final canvas = ffi.canvasModel;
    if (!canvas.iosUnifiedViewportEnabled) return false;
    final viewport = canvas.iosViewportSize;
    return viewport != null && viewport.width > 0 && viewport.height > 0;
  }

  void _startIosSnapBack() {
    if (!_isIosCanvasEnv || widget.isCamera) return;
    _iosSnapBack.start();
  }

  void _pauseIosSnapBackForNewTouch() => _iosSnapBack.pauseForNewTouch();

  void _cancelIosSnapBack() => _iosSnapBack.cancel();

  int? _onIosCanvasTapDispatched() => _iosSnapBack.noteTapDispatched();

  void _onIosCanvasTapActionDone(int token) =>
      _iosSnapBack.noteTapDone(token);

  int? _onIosCanvasStandaloneRightClickDispatched() =>
      _iosSnapBack.noteTapDispatched();

  void _onIosCanvasStandaloneRightClickDone(int token) =>
      _iosSnapBack.noteTapDone(token);

  void _onIosCanvasNonTapStarted() {
    if (_isIosCanvasEnv) _iosSnapBack.cancel();
  }

  void _onIosCanvasPointerReleased() {
    if (_isIosCanvasEnv) _iosSnapBack.settleAfterPointerRelease();
  }

  void _onIosCanvasCancelOrReject() {
    if (_isIosCanvasEnv) _iosSnapBack.settleAfterPointerRelease();
  }

  void _onIosPointerDown(PointerDownEvent e) {
    if (!_isIosCanvasEnv) return;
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
    if (!_isIosCanvasEnv) return;
    if (_iosPointerLocal.containsKey(e.pointer)) {
      _iosPointerLocal[e.pointer] = e.localPosition;
    }
  }

  void _onIosPointerUp(PointerUpEvent e) {
    if (!_isIosCanvasEnv) return;
    _iosActivePointers.remove(e.pointer);
    _iosPointerLocal.remove(e.pointer);
    if (_iosActivePointers.isEmpty) {
      scheduleMicrotask(_resetIosMultiFingerGesture);
    }
  }

  void _onIosPointerCancel(PointerCancelEvent e) {
    if (!_isIosCanvasEnv) return;
    _iosActivePointers.remove(e.pointer);
    _iosPointerLocal.remove(e.pointer);
    _resetIosMultiFingerGesture();
    if (_iosActivePointers.isEmpty) {
      _onIosCanvasCancelOrReject();
    }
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
    if (!_isIosCanvasEnv || iosCanvasGesture) return detector;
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
          isTouchMode: () =>
              ffiModel.touchMode && !inputModel.relativeMouseMode.value,
          onPointerCancel: _onIosCanvasCancelOrReject,
          onArenaRejected: _onIosCanvasCancelOrReject,
          onLongPressRightClickCancel:
              _iosGestureExecutor.cancelPendingLongPressRightClickForPointer,
          onPointerReleased: _onIosCanvasPointerReleased,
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
    final duplicate = inputModel.shouldIgnoreTouchEvent(event);
    if (event is! PointerDownEvent) return duplicate;
    return iosCanvasTouchPointerIgnored(
      duplicate: duplicate,
      pauseSnapBack: _pauseIosSnapBackForNewTouch,
    );
  }

  Object _iosTransformSignature() {
    if (!mounted) return const <Object?>[];
    final canvas = ffi.canvasModel;
    return Object.hash(
      _iosViewportIdentitySignature(),
      canvas.scale,
      canvas.x,
      canvas.y,
    );
  }

  /// Viewport-only signature for multi-finger gestures. Canvas zoom/pan
  /// itself must not invalidate an in-flight two-finger gesture.
  Object _iosViewportSignature() {
    if (!mounted) return const <Object?>[];
    return _iosViewportIdentitySignature();
  }

  Object _iosViewportIdentitySignature() {
    if (!mounted) return const <Object?>[];
    final media = MediaQueryData.fromView(View.of(context));
    final rect = ffiModel.rect;
    final canvas = ffi.canvasModel;
    final image = ffi.imageModel.image;
    final displays = ffiModel.pi.getCurDisplays();
    final linuxDisplayScale = displays.isNotEmpty ? displays.first.scale : 1.0;
    return Object.hashAll([
      sessionId,
      ffi.sessionGeneration,
      ffiModel.iosReconnectEpoch,
      ffiModel.rustConnectionRound,
      ffiModel.pi.currentDisplay,
      ffiModel.pi.displays.length,
      ffiModel.isPeerLinux,
      linuxDisplayScale,
      rect?.left,
      rect?.top,
      rect?.width,
      rect?.height,
      ffi.cursorModel.displayOriginX,
      ffi.cursorModel.displayOriginY,
      image?.width,
      image?.height,
      canvas.getSize(),
      canvas.iosCanvasViewportOrigin,
      canvas.iosBaseViewportSize,
      canvas.iosWindowOrientation,
      canvas.getAdjustY(),
      media.orientation,
      media.size,
      media.padding,
      media.viewPadding,
      media.viewInsets,
    ]);
  }

  void _handleIosCanvasTwoFingerStart(
      Offset focalLocal, Offset focalGlobal,
      {Offset? firstLocal, Offset? secondLocal}) {
    _cancelIosSnapBack();
    _iosGestureExecutor.invalidateClickGroup();
    _iosTwoFingerRound = _iosGestureBridge.captureRound();
    _iosHandoffViewportSig = _iosViewportSignature();
    _beginIosTwoFingerGesture(focalLocal, firstLocal, secondLocal);
  }

  void _handleIosCanvasTwoFingerResume(
      Offset focalLocal,
      {required Offset firstLocal, required Offset secondLocal}) {
    _iosTwoFingerRound ??= _iosGestureBridge.captureRound();
    _iosHandoffViewportSig = _iosViewportSignature();
    _iosTwoFingerGesture = _IosTwoFingerGesture.pinch;
    _iosTwoFingerDelta = Offset.zero;
    _iosTwoFingerWheel.reset();
    _iosTwoFingerPendingHadBlockedScroll = false;
    _iosTwoFingerScrollWasOffRemote = false;
    _iosTwoFingerScrollLocked = false;
    _iosScrollHapticSent = false;
    _scale = 1.0;
    _iosTwoFingerTracker.begin(
      focalLocal: focalLocal,
      firstLocal: firstLocal,
      secondLocal: secondLocal,
    );
    _iosTwoFingerLastPinchFocal = null;
    _iosTwoFingerLastPinchSpan = null;
    _iosLastPinchScale = 1.0;
    _iosTwoFingerLastFrameFocal = null;
    _iosTwoFingerLastFrameSpan = null;
    _iosTwoFingerLastFrameScale = 1.0;
  }

  void _handleIosCanvasPinchHandoffPanUpdate(Offset delta) {
    if (canvasLocked ||
        (_iosHandoffViewportSig != null &&
            _iosHandoffViewportSig != _iosViewportSignature())) {
      _iosSnapBack.settleImmediate();
      return;
    }
    final round = _iosTwoFingerRound;
    if (round == null || !_iosGestureBridge.isRoundAlive(round)) return;
    ffi.canvasModel.panIos(delta.dx, delta.dy, allowOverscroll: true);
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
    _iosTwoFingerGestureStartScale = ffi.canvasModel.scale;
    _iosTwoFingerLastFrameFocal = null;
    _iosTwoFingerLastFrameSpan = null;
    _iosTwoFingerLastFrameScale = 1.0;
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
    if (size.width <= 0 || size.height <= 0) return false;
    final display = iosLogicalDisplaySize(
      bitmapWidth: image.width.toDouble(),
      bitmapHeight: image.height.toDouble(),
      linuxDisplayScale: canvas.iosDisplayScale,
    );
    final scaledWidth = display.width * canvas.scale;
    final scaledHeight = display.height * canvas.scale;
    const epsilon = 0.5;
    final horizontal = delta.dx.abs() >= delta.dy.abs();
    final isPortrait = (canvas.iosWindowOrientation ??
            MediaQuery.orientationOf(context)) ==
        Orientation.portrait;
    final bounds = iosAxisBounds(
      viewportAxis: horizontal ? size.width : size.height,
      scaledAxis: horizontal ? scaledWidth : scaledHeight,
      isVertical: !horizontal,
      isPortrait: isPortrait,
      allowOverscroll: true,
    );
    return bounds.max - bounds.min > epsilon;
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
    final spanNow = tracker.spanNow(firstLocal, secondLocal, scale: scale);
    final previousFrameFocal = _iosTwoFingerLastFrameFocal;
    final previousFrameSpan = _iosTwoFingerLastFrameSpan;
    final previousFrameScale = _iosTwoFingerLastFrameScale;
    final frameScale =
        (scale != null && scale.isFinite && scale > 0)
            ? scale
            : previousFrameScale;
    _iosTwoFingerLastFrameFocal = localFocal;
    _iosTwoFingerLastFrameSpan = spanNow;
    _iosTwoFingerLastFrameScale = frameScale;
    var firstFrame = false;
    var pinchFromLastFrame = false;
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
    } else if (_iosTwoFingerGesture == _IosTwoFingerGesture.pan) {
      if (tracker.isPinchIntent(
        focalLocal: localFocal,
        firstLocal: firstLocal,
        secondLocal: secondLocal,
        scale: scale,
      )) {
        _iosTwoFingerGesture = _IosTwoFingerGesture.pinch;
        _iosTwoFingerWheel.reset();
        firstFrame = true;
        pinchFromLastFrame = previousFrameFocal != null;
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
      _iosSnapBack.settleImmediate();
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
        ffi.canvasModel.panIos(
          effectiveDelta.dx,
          effectiveDelta.dy,
          allowOverscroll: true,
        );
        return;
      case _IosTwoFingerGesture.pinch:
        _applyIosTwoFingerPinch(
          localFocal: localFocal,
          firstFrame: firstFrame,
          firstLocal: firstLocal,
          secondLocal: secondLocal,
          scale: scale,
          fromLastFrame: pinchFromLastFrame,
          lastFrameFocal: previousFrameFocal,
          lastFrameSpan: previousFrameSpan,
          lastFrameScale: previousFrameScale,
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
    bool fromLastFrame = false,
    Offset? lastFrameFocal,
    double? lastFrameSpan,
    double? lastFrameScale,
  }) {
    final tracker = _iosTwoFingerTracker;
    final baseline = tracker.baselineFocal;
    if (baseline == null) return;
    final dNow = tracker.spanNow(firstLocal, secondLocal, scale: scale);
    final d0 = tracker.initialSpan;
    var scaleFactor = 1.0;
    var prevLocalFocal = _iosTwoFingerLastPinchFocal ?? baseline;
    if (firstFrame) {
      if (fromLastFrame) {
        final transition = iosPanToPinchTransition(
          baselineFocal: baseline,
          lastFrameFocal: lastFrameFocal,
          lastFrameSpan: lastFrameSpan,
          lastFrameScale: lastFrameScale,
          currentSpan: dNow,
          scale: scale,
          initialSpan: d0,
        );
        if (transition != null) {
          prevLocalFocal = transition.prevFocal;
          scaleFactor = transition.scaleFactor;
        } else {
          prevLocalFocal = lastFrameFocal ?? baseline;
          scaleFactor = 1.0;
        }
      } else {
        prevLocalFocal = baseline;
        if (dNow != null && dNow > 0 && d0 != null && d0 > 0) {
          scaleFactor = dNow / d0;
        } else if (d0 != null && d0 == 0) {
          scaleFactor = 1.0;
        } else if (scale != null && scale.isFinite && scale > 0) {
          scaleFactor = scale;
        } else {
          scaleFactor = 1.0;
        }
      }
    } else {
      final prevSpan = _iosTwoFingerLastPinchSpan;
      if (dNow != null && dNow > 0 && prevSpan != null && prevSpan > 0) {
        scaleFactor = dNow / prevSpan;
      } else if (dNow != null && (d0 == 0 || prevSpan == 0)) {
        scaleFactor = 1.0;
      } else if (scale != null &&
          scale.isFinite &&
          scale > 0 &&
          _iosLastPinchScale > 0) {
        scaleFactor = scale / _iosLastPinchScale;
      } else {
        scaleFactor = 1.0;
      }
      prevLocalFocal = _iosTwoFingerLastPinchFocal ?? baseline;
    }
    if (!scaleFactor.isFinite || scaleFactor <= 0) {
      scaleFactor = 1.0;
    }
    ffi.canvasModel.updateIosTwoFingerPinch(
      scaleFactor: scaleFactor,
      prevLocalFocal: prevLocalFocal,
      localFocal: localFocal,
      allowOverscroll: true,
      gestureStartScale: _iosTwoFingerGestureStartScale,
    );
    if (dNow != null) {
      _iosTwoFingerLastPinchSpan = dNow;
    }
    _iosTwoFingerLastPinchFocal = localFocal;
    if (scale != null && scale.isFinite && scale > 0) {
      _iosLastPinchScale = scale;
    }
  }

  void _handleIosCanvasTwoFingerEnd({bool allowSnapBack = true}) {
    _iosTwoFingerRound = null;
    _iosLegacyTwoFinger.end();
    _iosTwoFingerGesture = _IosTwoFingerGesture.pending;
    _iosTwoFingerDelta = Offset.zero;
    _iosTwoFingerWheel.reset();
    _iosTwoFingerTracker.reset();
    _iosTwoFingerLastPinchFocal = null;
    _iosTwoFingerLastPinchSpan = null;
    _iosLastPinchScale = 1.0;
    _iosTwoFingerScrollLocked = false;
    _iosHandoffViewportSig = null;
    _iosTwoFingerGestureStartScale = null;
    _iosTwoFingerLastFrameFocal = null;
    _iosTwoFingerLastFrameSpan = null;
    _iosTwoFingerLastFrameScale = 1.0;
    _scale = 1;
    if (allowSnapBack) {
      _startIosSnapBack();
    }
  }

  void _abortIosLegacyTwoFingerGesture() {
    final releaseRound = _iosLegacyTwoFinger.abortOnViewportChange();
    _handleIosCanvasTwoFingerEnd(allowSnapBack: false);
    if (_isIosCanvasEnv) _iosSnapBack.settleAfterInterruption();
    if (releaseRound != null) {
      inputModel.sendMouse('up', MouseButtons.left,
          expectedRound: releaseRound.rustConnectionRound);
    }
  }

  void _handleIosCanvasThreeFingerStart(
      Offset focalLocal, Offset focalGlobal) {
    _iosSnapBack.settleImmediate();
    _iosGestureExecutor.invalidateClickGroup();
    _iosThreeFingerRound = _iosGestureBridge.captureRound();
    _handleIosCanvasTwoFingerEnd(allowSnapBack: false);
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
    final capturedInput = inputModel;
    var pendingSeq = 0;
    IosInputRound? capturedRound;
    if (_isIosCanvasEnv && !widget.isCamera) {
      _iosLegacyLongPressDownSent = false;
      _iosLegacyLongPressDownRound = null;
      pendingSeq = ++_iosLegacyLongPressPendingSeq;
      capturedRound = _iosGestureBridge.captureRound();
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
        if (_isIosCanvasEnv && !widget.isCamera) {
          final round = capturedRound;
          if (round == null ||
              !mounted ||
              pendingSeq != _iosLegacyLongPressPendingSeq ||
              inputModel != capturedInput ||
              !_iosGestureBridge.isRoundAlive(round) ||
              !_iosGestureBridge.canControl ||
              !ffiModel.touchMode ||
              !ffiModel.isPeerMobile) {
            return;
          }
          _iosLegacyLongPressDownRound = round;
          _iosLegacyLongPressDownSent = true;
          await capturedInput.sendMouse(
            'down',
            MouseButtons.left,
            expectedRound: round.rustConnectionRound,
          );
          return;
        }
        await inputModel.tapDown(MouseButtons.left);
      }
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
      _cacheLongPressPosition = d.localPosition;
    }
  }

  onLongPressUp() async {
    _invalidatePendingLegacyLongPressDown();
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (_isIosCanvasEnv && !widget.isCamera && !ffiModel.isPeerMobile) {
      return;
    }
    if (handleTouch) {
      _iosLegacyLongPressDownSent = false;
      _iosLegacyLongPressDownRound = null;
      await inputModel.tapUp(MouseButtons.left);
    }
  }

  onLongPressCancel() {
    _invalidatePendingLegacyLongPressDown();
    // A two-finger takeover on an Android peer can adopt the sent down after
    // the first finger moves past long-press slop.
  }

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
    _doubleFinerTapGlobalPosition = d.globalPosition;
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
    if (isIosTouchMode && !inputModel.relativeMouseMode.value) {
      _iosGestureTarget.onRightClick(
        _doubleFinerTapPosition,
        _doubleFinerTapGlobalPosition,
      );
      return;
    }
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
      final round =
          _isIosCanvasEnv ? _iosGestureBridge.captureRound() : null;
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
    final round = _isIosCanvasEnv ? _iosGestureBridge.captureRound() : null;
    final pendingSeq = _isIosCanvasEnv ? ++_iosLegacyPanPendingSeq : 0;
    final capturedInput = inputModel;
    final capturedRelativeMode = inputModel.relativeMouseMode.value;
    if (_isIosCanvasEnv) {
      _iosLegacyPanRound = round;
    }
    if (handleTouch) {
      if (lastTapDownDetails != null) {
        await ffi.cursorModel.move(lastTapDownDetails.localPosition.dx,
            lastTapDownDetails.localPosition.dy,
            expectedRound: round?.rustConnectionRound);
        if (_isIosCanvasEnv &&
            !widget.isCamera &&
            !_isPendingLegacyPanAlive(
              pendingSeq: pendingSeq,
              capturedInput: capturedInput,
              capturedRound: round!,
              requireTouchMode: true,
              capturedRelativeMode: capturedRelativeMode,
            )) {
          return;
        }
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
        if (_isIosCanvasEnv &&
            !widget.isCamera &&
            !_isPendingLegacyPanAlive(
              pendingSeq: pendingSeq,
              capturedInput: capturedInput,
              capturedRound: round!,
              requireTouchMode: true,
              capturedRelativeMode: capturedRelativeMode,
            )) {
          _touchModePanStarted = false;
          if (_iosLegacyPanRound == round) _iosLegacyPanRound = null;
          return;
        }
      }
      // In relative mouse mode, skip mouse down - only send movement via sendMobileRelativeMouseMove
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('down', MouseButtons.left,
            expectedRound: round?.rustConnectionRound);
        if (_isIosCanvasEnv &&
            !widget.isCamera &&
            !_isPendingLegacyPanAlive(
              pendingSeq: pendingSeq,
              capturedInput: capturedInput,
              capturedRound: round!,
              requireTouchMode: true,
              capturedRelativeMode: capturedRelativeMode,
            )) {
          return;
        }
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
    _invalidatePendingLegacyPanDown();
    _iosLegacyLongPressDownSent = false;
    _iosLegacyLongPressDownRound = null;
    _invalidatePendingLegacyLongPressDown();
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
    if (_isIosCanvasEnv && !widget.isCamera) {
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
    _invalidatePendingLegacyPanDown();
    if (_isIosCanvasEnv) {
      _resetIosMultiFingerGestureIfIdle();
    }
  }

  // Two-finger pinch, pan, and scroll event.
  onTwoFingerScaleStart(ScaleStartDetails d) {
    _lastTapDownDetails = null;
    if (_isIosCanvasEnv && !widget.isCamera) {
      _invalidatePendingLegacyPanDown();
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (_isIosCanvasEnv && !widget.isCamera && !isSpecialHoldDragActive) {
      _cancelIosSnapBack();
      final round = _iosGestureBridge.captureRound();
      _iosTwoFingerRound = round;
      final longPressDownSent = _iosLegacyLongPressDownSent;
      final longPressDownRound = _iosLegacyLongPressDownRound;
      _iosLegacyLongPressDownSent = false;
      _iosLegacyLongPressDownRound = null;
      _invalidatePendingLegacyLongPressDown();
      _iosLegacyTwoFinger.begin(
        viewportSignature: _iosViewportSignature(),
        round: round,
        hadMouseDown: _iosLegacyTwoFinger.hadMouseDown ||
            longPressDownSent ||
            (_touchModePanStarted && !inputModel.relativeMouseMode.value),
      );
      if (longPressDownSent) {
        _iosLegacyTwoFinger.adoptMouseDown(longPressDownRound ?? round);
      }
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

    if (_isIosCanvasEnv && !widget.isCamera) {
      if (_iosLegacyTwoFinger.aborted) return;
      final viewportSig = _iosLegacyTwoFinger.viewportSignature;
      if (iosLegacyTwoFingerViewportChanged(
          viewportSig, _iosViewportSignature())) {
        _abortIosLegacyTwoFingerGesture();
        return;
      }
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

    if ((isDesktop || isWebDesktop) && !_isIosCanvasEnv) {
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
    if (_isIosCanvasEnv && !widget.isCamera && _iosLegacyTwoFinger.aborted) {
      _iosTwoFingerRound = null;
      _iosLegacyTwoFinger.end();
      _resetIosMultiFingerGestureIfIdle();
      if (_iosActivePointers.isEmpty) {
        _iosLegacyTwoFinger.clearAborted();
      }
      return;
    }
    final iosGesture = _iosTwoFingerGesture;
    final iosHadMouseDown = _iosLegacyTwoFinger.hadMouseDown;
    final iosReleaseRound =
        _iosLegacyTwoFinger.mouseDownRound ?? _iosTwoFingerRound;
    if (_isIosCanvasEnv && !widget.isCamera) {
      _iosTwoFingerRound = null;
      _iosLegacyTwoFinger.end();
      _resetIosMultiFingerGestureIfIdle();
      _startIosSnapBack();
    }
    if (isNotTouchBasedDevice()) {
      return;
    }
    if ((isDesktop || isWebDesktop) && !_isIosCanvasEnv) {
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
        !(_isIosCanvasEnv &&
            !widget.isCamera &&
            (iosGesture == _IosTwoFingerGesture.verticalScroll ||
                iosGesture == _IosTwoFingerGesture.horizontalScroll) &&
            !iosHadMouseDown)) {
      await inputModel.sendMouse('up', MouseButtons.left,
          expectedRound: iosReleaseRound?.rustConnectionRound);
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
          if (!_isIosCanvasEnv || widget.isCamera) {
            _iosScrollHapticSent = false;
          } else {
            _iosThreeFingerRound = _iosGestureBridge.captureRound();
          }
        };

  get onThreeFingerVerticalDragEnd => ffi.ffiModel.isPeerAndroid
      ? null
      : (DragEndDetails d) {
          if (_isIosCanvasEnv && !widget.isCamera) {
            _iosThreeFingerRound = null;
            _resetIosMultiFingerGestureIfIdle();
          }
        };

  get onThreeFingerVerticalDragUpdate => ffi.ffiModel.isPeerAndroid
      ? null
      : (DragUpdateDetails d) {
          if (_isIosCanvasEnv && !widget.isCamera) {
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
            if (_isIosCanvasEnv && !_iosScrollHapticSent) {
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
  bool get isTwoFingerPinchActive => _state._isIosTwoFingerPinchActive;

  @override
  void onTap(Offset local, Offset global, Duration timeStamp,
      {int? pointer}) {
    final token = _state._onIosCanvasTapDispatched();
    _executor.onTap(
      local,
      global,
      timeStamp,
      pointer: pointer,
      onActionDone: token == null
          ? null
          : () => _state._onIosCanvasTapActionDone(token),
    );
  }

  @override
  void onPanStart(Offset local, Offset global) {
    _state._onIosCanvasNonTapStarted();
    _executor.onPanStart(local, global);
  }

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
  bool onLongPressStart(Offset local, Offset global) {
    _state._onIosCanvasNonTapStarted();
    return _executor.onLongPressStart(local, global);
  }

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
  bool onRightClick(Offset local, Offset global) {
    final token = _state._onIosCanvasStandaloneRightClickDispatched();
    return _executor.onRightClick(
      local,
      global,
      onActionDone: token == null
          ? null
          : () => _state._onIosCanvasStandaloneRightClickDone(token),
    );
  }

  @override
  bool onLongPressRightClick(Offset local, Offset global, {int? pointer}) {
    final token = _state._onIosCanvasStandaloneRightClickDispatched();
    return _executor.onLongPressRightClick(
      local,
      global,
      pointer: pointer,
      onActionDone: token == null
          ? null
          : () => _state._onIosCanvasStandaloneRightClickDone(token),
    );
  }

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
  void onTwoFingerResume(Offset focalLocal,
          {required Offset firstLocal, required Offset secondLocal}) =>
      _state._handleIosCanvasTwoFingerResume(
        focalLocal,
        firstLocal: firstLocal,
        secondLocal: secondLocal,
      );

  @override
  void onPinchHandoffPanUpdate(Offset delta) =>
      _state._handleIosCanvasPinchHandoffPanUpdate(delta);

  @override
  void onTwoFingerEnd({bool allowSnapBack = true}) =>
      _state._handleIosCanvasTwoFingerEnd(allowSnapBack: allowSnapBack);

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
