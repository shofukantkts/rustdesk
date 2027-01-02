import 'dart:async';
import 'dart:ui' show VoidCallback;

import 'package:flutter/gestures.dart';

/// Tuning constants for the iOS canvas gesture path.
class IosCanvasGestureConfig {
  const IosCanvasGestureConfig._();

  static const Duration tapMaxDuration = Duration(milliseconds: 350);
  static const double tapMaxTravel = 12.0;
  static const Duration longPressDelay = Duration(milliseconds: 500);
  static const Duration holdDragDelay = Duration(milliseconds: 300);
  static const Duration rightClickMaxSecondDownDelay =
      Duration(milliseconds: 100);
  static const Duration rightClickMaxTotalDuration =
      Duration(milliseconds: 250);
  static const Duration touchTapDedupWindow = Duration(milliseconds: 40);
  static const double rightClickMaxFingerTravel = 10.0;
  static const double rightClickMaxCentroidDrift = 6.0;
  static const double rightClickMaxSpanDelta = 8.0;
  static const Duration clickGroupMaxGap = Duration(milliseconds: 300);
  static const double clickGroupMaxDistance = 16.0;
}

enum IosCanvasGestureState {
  idle,
  singlePending,
  singlePan,
  longPressDrag,
  twoPending,
  twoMotion,
  pinchHandoffPan,
  threeMotion,
  drain,
}

enum IosCanvasButton { left, right }

enum IosTwoFingerIntent {
  pending,
  pinch,
  verticalScroll,
  horizontalScroll,
  pan,
}

/// Converts vertical drag distance (points) into integer wheel steps while
/// preserving the fractional remainder between calls.
class IosWheelAccumulator {
  static const double defaultPointsPerStep = 16.0;

  double _integral = 0.0;

  double get integral => _integral;

  void reset() {
    _integral = 0.0;
  }

  int add(double dy, {double sensitivity = 1.0}) {
    _integral += dy / defaultPointsPerStep * sensitivity;
    final steps = _integral.truncate();
    if (steps != 0) {
      _integral -= steps;
    }
    return steps;
  }
}

/// Tracks a two-finger gesture from the moment the second finger lands so
/// that right-click expiry and intent classification share one baseline.
class IosTwoFingerGestureTracker {
  Offset? _baselineFocal;
  Offset? _initialFirstLocal;
  Offset? _initialSecondLocal;
  double? _initialSpan;

  Offset? get baselineFocal => _baselineFocal;
  Offset? get initialFirstLocal => _initialFirstLocal;
  Offset? get initialSecondLocal => _initialSecondLocal;
  double? get initialSpan => _initialSpan;

  void begin({
    required Offset focalLocal,
    Offset? firstLocal,
    Offset? secondLocal,
  }) {
    _baselineFocal = focalLocal;
    _initialFirstLocal = firstLocal;
    _initialSecondLocal = secondLocal;
    _initialSpan = (firstLocal != null && secondLocal != null)
        ? (firstLocal - secondLocal).distance
        : null;
  }

  void reset() {
    _baselineFocal = null;
    _initialFirstLocal = null;
    _initialSecondLocal = null;
    _initialSpan = null;
  }

  double? spanNow(
    Offset? firstLocal,
    Offset? secondLocal, {
    double? scale,
  }) {
    if (firstLocal != null && secondLocal != null) {
      return (firstLocal - secondLocal).distance;
    }
    final base = _initialSpan;
    if (base != null && base > 0 && scale != null && scale.isFinite) {
      return base * scale;
    }
    return null;
  }

  /// True once the fingers clearly spread/pinch or move in opposite
  /// directions along the line connecting the initial contact points.
  bool isPinchIntent({
    required Offset focalLocal,
    Offset? firstLocal,
    Offset? secondLocal,
    double? scale,
  }) {
    final baseline = _baselineFocal;
    if (baseline == null) return false;
    final centroid = focalLocal - baseline;
    final d0 = _initialSpan;
    final dNow = spanNow(firstLocal, secondLocal, scale: scale);
    if (d0 != null && d0 > 0 && dNow != null) {
      final deltaD = dNow - d0;
      final threshold = (0.045 * d0).clamp(4.0, 8.0).toDouble();
      if (deltaD.abs() >= threshold &&
          deltaD.abs() >= 1.25 * centroid.distance) {
        return true;
      }
      return _fingersMoveOppositeAlongLine(firstLocal, secondLocal);
    }
    // Legacy path without finger positions: fall back to relative scale.
    if (scale != null && scale.isFinite && scale > 0) {
      final change = (scale - 1.0).abs();
      return change >= 0.06 && change * 100.0 >= 1.25 * centroid.distance;
    }
    return false;
  }

  IosTwoFingerIntent classify({
    required Offset focalLocal,
    Offset? firstLocal,
    Offset? secondLocal,
    double? scale,
    bool Function(Offset centroid)? isPrimaryAxisPannable,
    bool enableHorizontalScroll = true,
  }) {
    final baseline = _baselineFocal;
    if (baseline == null) return IosTwoFingerIntent.pending;
    final centroid = focalLocal - baseline;
    final d0 = _initialSpan;
    final dNow = spanNow(firstLocal, secondLocal, scale: scale);
    final deltaD = (d0 != null && dNow != null) ? dNow - d0 : null;

    if (isPinchIntent(
      focalLocal: focalLocal,
      firstLocal: firstLocal,
      secondLocal: secondLocal,
      scale: scale,
    )) {
      return IosTwoFingerIntent.pinch;
    }

    final cy = centroid.dy;
    final cx = centroid.dx;
    if (cy.abs() >= 6.0 &&
        cy.abs() >= 1.35 * cx.abs() &&
        (deltaD == null || deltaD.abs() <= 0.55 * cy.abs()) &&
        _fingersMoveVerticalSameDirection(firstLocal, secondLocal, cy)) {
      return IosTwoFingerIntent.verticalScroll;
    }

    if (enableHorizontalScroll &&
        cx.abs() >= 6.0 &&
        cx.abs() >= 1.35 * cy.abs() &&
        (deltaD == null || deltaD.abs() <= 0.55 * cx.abs()) &&
        _fingersMoveHorizontalSameDirection(firstLocal, secondLocal, cx)) {
      return IosTwoFingerIntent.horizontalScroll;
    }

    if (centroid.distance >= 7.0 &&
        (deltaD == null || deltaD.abs() <= 0.55 * centroid.distance) &&
        (isPrimaryAxisPannable?.call(centroid) ?? true)) {
      return IosTwoFingerIntent.pan;
    }

    return IosTwoFingerIntent.pending;
  }

  bool _fingersMoveOppositeAlongLine(Offset? firstLocal, Offset? secondLocal) {
    final first0 = _initialFirstLocal;
    final second0 = _initialSecondLocal;
    if (firstLocal == null ||
        secondLocal == null ||
        first0 == null ||
        second0 == null) {
      return false;
    }
    final line = second0 - first0;
    final length = line.distance;
    if (length < 1.0) return false;
    final dirX = line.dx / length;
    final dirY = line.dy / length;
    final firstMove = firstLocal - first0;
    final secondMove = secondLocal - second0;
    final d1 = firstMove.dx * dirX + firstMove.dy * dirY;
    final d2 = secondMove.dx * dirX + secondMove.dy * dirY;
    return d1.abs() >= 2.0 && d2.abs() >= 2.0 && d1 * d2 < 0;
  }

  bool _fingersMoveVerticalSameDirection(
      Offset? firstLocal, Offset? secondLocal, double cy) {
    if (cy == 0) return false;
    final first0 = _initialFirstLocal;
    final second0 = _initialSecondLocal;
    if (firstLocal == null ||
        secondLocal == null ||
        first0 == null ||
        second0 == null) {
      return true;
    }
    final sign = cy > 0 ? 1.0 : -1.0;
    return (firstLocal.dy - first0.dy) * sign >= 2.0 &&
        (secondLocal.dy - second0.dy) * sign >= 2.0;
  }

  bool _fingersMoveHorizontalSameDirection(
      Offset? firstLocal, Offset? secondLocal, double cx) {
    if (cx == 0) return false;
    final first0 = _initialFirstLocal;
    final second0 = _initialSecondLocal;
    if (firstLocal == null ||
        secondLocal == null ||
        first0 == null ||
        second0 == null) {
      return true;
    }
    final sign = cx > 0 ? 1.0 : -1.0;
    return (firstLocal.dx - first0.dx) * sign >= 2.0 &&
        (secondLocal.dx - second0.dx) * sign >= 2.0;
  }
}

/// Identity of the FFI connection round that an input action belongs to.
class IosInputRound {
  const IosInputRound({
    required this.sessionId,
    required this.sessionGeneration,
    required this.iosReconnectEpoch,
    required this.rustConnectionRound,
  });

  final Object sessionId;
  final int sessionGeneration;
  final int iosReconnectEpoch;
  final int rustConnectionRound;

  @override
  bool operator ==(Object other) =>
      other is IosInputRound &&
      other.sessionId == sessionId &&
      other.sessionGeneration == sessionGeneration &&
      other.iosReconnectEpoch == iosReconnectEpoch &&
      other.rustConnectionRound == rustConnectionRound;

  @override
  int get hashCode => Object.hash(
      sessionId, sessionGeneration, iosReconnectEpoch, rustConnectionRound);
}

/// Strict FIFO serializer shared by the iOS canvas touch actions and the
/// physical mouse path so a mouse click can never interleave with a touch
/// `move -> down -> up` sequence.
class IosInputSerialQueue {
  Future<void> _tail = Future<void>.value();

  Future<void> enqueue(Future<void> Function() action) {
    final next = _tail.then((_) => action()).catchError((Object _) {});
    _tail = next;
    return next;
  }

  Future<void> get idle => _tail;
}

/// Bridge to the FFI models used by [IosCanvasGestureExecutor].
///
/// Kept abstract so the ordered sender can be exercised with a fake in tests.
abstract class IosCanvasInputBridge {
  IosInputRound captureRound();

  bool isRoundAlive(IosInputRound round);

  bool isSessionReady(IosInputRound round);

  /// False when `viewOnly`, the keyboard permission is revoked or the session
  /// is a camera session.
  bool get canControl;

  bool get touchMode;

  bool get relativeMouseMode;

  /// True while a floating mouse button is held down and owns the real button
  /// state; canvas drags must only move the cursor in that case.
  bool get specialHoldDragActive;

  /// Changes whenever zoom, canvas offset, rotation/size, safe-area, display
  /// identity/origin or keyboard adjustment change.
  Object? get transformSignature;

  /// True when a gesture at [local]/[global] must not reach the remote host.
  bool isBlockedAt(Offset local, Offset global);

  /// True when a floating control or blocked region covers the event,
  /// regardless of remote-canvas letterboxing.
  bool isOccludedAt(Offset local, Offset global);

  /// Maps a local canvas position to the remote display pixel, or null when
  /// the point is outside the remote canvas (letterboxing / black bars).
  Offset? remotePixelFor(Offset local);

  /// Inverse of [remotePixelFor] for a clamped remote pixel anchor.
  Offset? localForRemotePixel(Offset pixel);

  Future<void> ensureCursorVisible(IosInputRound round);

  Future<bool> moveTo(Offset local, Offset global, IosInputRound round);

  Future<bool> moveToRemotePixel(Offset pixel, IosInputRound round);

  Future<void> panUpdate(Offset delta, Offset local, Offset global,
      bool touchMode, IosInputRound round);

  Future<void> relativeMove(Offset delta, IosInputRound round);

  Future<void> sendButton(
      String type, IosCanvasButton button, IosInputRound round);
}

/// A single button down that must be released exactly once.
class IosButtonLease {
  IosButtonLease({
    required this.round,
    required this.owner,
    required this.button,
  });

  final IosInputRound round;
  final int owner;
  final IosCanvasButton button;
  bool downSent = false;
  bool _released = false;

  bool get released => _released;

  /// Releases the button whenever the original round is still alive, even if
  /// viewOnly/permission/occlusion changed after the down was committed.
  Future<bool> release(IosCanvasInputBridge bridge) async {
    if (_released) return false;
    _released = true;
    if (!downSent) return false;
    if (!bridge.isRoundAlive(round)) return false;
    await bridge.sendButton('up', button, round);
    return true;
  }
}

enum IosCanvasClickMode { touch, mouse, relative }

/// Anchor for a run of closely spaced single-finger taps.
class IosClickGroup {
  IosClickGroup({
    required this.round,
    required this.firstLocal,
    required this.firstRemotePixel,
    required this.mode,
    required this.transform,
    required this.inputEpoch,
    required this.lastUp,
  });

  final IosInputRound round;
  final Offset firstLocal;
  final Offset? firstRemotePixel;
  final IosCanvasClickMode mode;
  final Object? transform;
  final int inputEpoch;
  Duration lastUp;
  int count = 0;
}

/// Global epoch bumped by physical mouse input so touch click groups cannot
/// keep extending across real mouse events.
class IosCanvasClickEpoch {
  IosCanvasClickEpoch._();

  static int _epoch = 0;

  static int get current => _epoch;

  static void invalidate() {
    _epoch++;
  }

  static void resetForTest() {
    _epoch = 0;
  }
}

enum _IosDragKind { pan, longPress }

class _IosPendingClick {
  _IosPendingClick(this.pointer, this.group);

  final int? pointer;
  final IosClickGroup group;
  bool cancelled = false;
  bool downSent = false;
  bool committed = false;
  Timer? timer;
  Completer<void>? timerDone;
  void Function()? commit;
  VoidCallback? onActionDone;
}

/// Runs FFI input work in strict order so move/down/up of one gesture can
/// never interleave with another gesture's events.
class _IosDragRound {
  _IosDragRound({
    required this.id,
    required this.round,
    required this.mode,
    required this.touchMode,
    required this.kind,
    required this.holdActive,
  });

  final int id;
  final IosInputRound round;
  final IosCanvasClickMode mode;
  final bool touchMode;
  final _IosDragKind kind;
  final bool holdActive;
  IosButtonLease? lease;
  bool ended = false;
  bool cancelled = false;
}

/// Serialized executor for taps, panel drags, long-press drags and right
/// clicks on the iOS canvas.
class IosCanvasGestureExecutor {
  IosCanvasGestureExecutor({
    required this.bridge,
    IosInputSerialQueue? queue,
    Duration touchTapDedupWindow =
        IosCanvasGestureConfig.touchTapDedupWindow,
    this.onHapticLongPress,
  })  : _queue = queue ?? IosInputSerialQueue(),
        _touchTapDedupWindow = touchTapDedupWindow;

  final IosCanvasInputBridge bridge;
  final IosInputSerialQueue _queue;
  final Duration _touchTapDedupWindow;
  final VoidCallback? onHapticLongPress;

  IosClickGroup? _clickGroup;
  _IosDragRound? _drag;
  final List<_IosPendingClick> _pendingClicks = <_IosPendingClick>[];
  int _nextDragId = 0;
  int _cancelGeneration = 0;
  int _longPressRightClickGeneration = 0;
  int _nextLongPressRightClickToken = 0;
  int? _pointerlessLongPressRightClickToken;
  final Map<int, int> _longPressRightClickTokens = <int, int>{};
  bool _disposed = false;

  Future<void> get idle async {
    while (true) {
      final delays = _pendingClicks
          .map((pending) => pending.timerDone?.future)
          .whereType<Future<void>>()
          .toList(growable: false);
      if (delays.isNotEmpty) {
        await Future.wait(delays);
        continue;
      }
      await _queue.idle;
      if (_pendingClicks.every((pending) => pending.timerDone == null)) {
        return;
      }
    }
  }
  IosClickGroup? get clickGroup => _clickGroup;
  bool get hasActiveDrag => _drag != null && !_drag!.ended;

  IosCanvasClickMode get _mode {
    if (bridge.relativeMouseMode) return IosCanvasClickMode.relative;
    return bridge.touchMode
        ? IosCanvasClickMode.touch
        : IosCanvasClickMode.mouse;
  }

  bool _aliveAndControllable(IosInputRound round) =>
      bridge.isRoundAlive(round) &&
      bridge.isSessionReady(round) &&
      bridge.canControl;

  bool _isCurrent(int generation) =>
      !_disposed && generation == _cancelGeneration;

  Future<void> _enqueue(Future<void> Function() action) =>
      _queue.enqueue(action);

  void onTap(Offset local, Offset global, Duration timeStamp,
      {int? pointer, VoidCallback? onActionDone}) {
    if (_disposed) {
      onActionDone?.call();
      return;
    }
    final round = bridge.captureRound();
    if (!_aliveAndControllable(round) || bridge.isBlockedAt(local, global)) {
      _clickGroup = null;
      onActionDone?.call();
      return;
    }
    final mode = _mode;
    final remotePixel = bridge.remotePixelFor(local);
    if (mode == IosCanvasClickMode.touch && remotePixel == null) {
      _clickGroup = null;
      onActionDone?.call();
      return;
    }
    final transform = bridge.transformSignature;
    final epoch = IosCanvasClickEpoch.current;
    var group = _clickGroup;
    final continues = group != null &&
        group.round == round &&
        group.mode == mode &&
        group.transform == transform &&
        group.inputEpoch == epoch &&
        !timeStamp.isNegative &&
        timeStamp >= group.lastUp &&
        timeStamp - group.lastUp <= IosCanvasGestureConfig.clickGroupMaxGap &&
        (local - group.firstLocal).distance <=
            IosCanvasGestureConfig.clickGroupMaxDistance;
    if (!continues) {
      group = IosClickGroup(
        round: round,
        firstLocal: local,
        firstRemotePixel: mode == IosCanvasClickMode.touch ? remotePixel : null,
        mode: mode,
        transform: transform,
        inputEpoch: epoch,
        lastUp: timeStamp,
      );
      _clickGroup = group;
    }
    group.count++;
    group.lastUp = timeStamp;
    final clickGroup = group;
    final generation = _cancelGeneration;
    final pending = _IosPendingClick(pointer, clickGroup);
    pending.onActionDone = onActionDone;
    pending.commit = () => _enqueueClick(
          pending,
          clickGroup,
          local,
          global,
          mode,
          round,
          generation,
        );
    _pendingClicks.add(pending);
    if (clickGroup.count == 1 && _touchTapDedupWindow > Duration.zero) {
      _delayPendingClick(pending);
      return;
    }
    if (clickGroup.count == 2) {
      _flushDelayedClicksForGroup(clickGroup);
    }
    _commitPendingClick(pending);
  }

  void _delayPendingClick(_IosPendingClick pending) {
    pending.timerDone = Completer<void>();
    pending.timer = Timer(_touchTapDedupWindow, () {
      pending.timer = null;
      _completePendingDelay(pending);
      _commitPendingClick(pending);
    });
  }

  void _commitPendingClick(_IosPendingClick pending) {
    if (pending.cancelled || pending.committed) return;
    pending.committed = true;
    final commit = pending.commit;
    pending.commit = null;
    commit?.call();
  }

  void _completePendingDelay(_IosPendingClick pending) {
    final done = pending.timerDone;
    pending.timerDone = null;
    if (done != null && !done.isCompleted) {
      done.complete();
    }
  }

  void _flushDelayedClicksForGroup(IosClickGroup group) {
    for (final pending in List<_IosPendingClick>.of(_pendingClicks)) {
      if (!identical(pending.group, group) ||
          pending.committed ||
          pending.cancelled ||
          pending.timer == null) {
        continue;
      }
      pending.timer!.cancel();
      pending.timer = null;
      _completePendingDelay(pending);
      _commitPendingClick(pending);
    }
  }

  void _enqueueClick(
    _IosPendingClick pending,
    IosClickGroup clickGroup,
    Offset local,
    Offset global,
    IosCanvasClickMode mode,
    IosInputRound round,
    int generation,
  ) {
    _enqueue(() async {
      try {
        if (!_isCurrent(generation) || pending.cancelled) return;
        if (!_aliveAndControllable(round) || _mode != mode) return;
        if (bridge.isBlockedAt(local, global)) return;
        if (bridge.transformSignature != clickGroup.transform) return;
        if (mode == IosCanvasClickMode.touch) {
          if (pending.cancelled) return;
          final anchor = clickGroup.firstRemotePixel;
          if (anchor == null) return;
          final anchorLocal = bridge.localForRemotePixel(anchor);
          if (anchorLocal == null) {
            _clickGroup = null;
            return;
          }
          final globalDelta = global - local;
          final anchorGlobal = anchorLocal + globalDelta;
          if (bridge.isBlockedAt(anchorLocal, anchorGlobal)) {
            _clickGroup = null;
            return;
          }
          final moved = await bridge.moveToRemotePixel(anchor, round);
          if (!moved || !_isCurrent(generation) || pending.cancelled) return;
          if (!_aliveAndControllable(round) || _mode != mode) {
            return;
          }
          if (bridge.transformSignature != clickGroup.transform) return;
          if (bridge.isBlockedAt(local, global)) return;
          if (bridge.isBlockedAt(anchorLocal, anchorGlobal)) return;
        }
        if (!_isCurrent(generation) || pending.cancelled) return;
        await bridge.sendButton('down', IosCanvasButton.left, round);
        pending.downSent = true;
        final lease = IosButtonLease(
          round: round,
          owner: 0,
          button: IosCanvasButton.left,
        )..downSent = true;
        await lease.release(bridge);
      } finally {
        _pendingClicks.remove(pending);
        pending.onActionDone?.call();
        pending.onActionDone = null;
      }
    });
  }

  /// Cancels a queued touch tap whose `down` was not sent yet because a
  /// physical mouse down confirmed the touch was its synthesized duplicate.
  void cancelQueuedClickForPointer(int pointer) {
    for (final pending in List<_IosPendingClick>.of(_pendingClicks)) {
      if (pending.pointer == pointer && !pending.downSent) {
        pending.cancelled = true;
        pending.timer?.cancel();
        pending.timer = null;
        _completePendingDelay(pending);
        if (!pending.committed) {
          pending.committed = true;
          pending.commit = null;
          _pendingClicks.remove(pending);
          pending.onActionDone?.call();
          pending.onActionDone = null;
        }
        if (identical(_clickGroup, pending.group)) {
          _clickGroup = null;
        }
      }
    }
  }

  bool onLongPressStart(Offset local, Offset global) =>
      _startDrag(local, global, _IosDragKind.longPress);

  void onLongPressUpdate(Offset local, Offset global, Offset delta) =>
      _updateDrag(local, global, delta);

  void onLongPressEnd(Offset local, Offset global) => _endDrag();

  void onLongPressCancel(Offset local, Offset global) => _cancelDrag();

  void onPanStart(Offset local, Offset global) {
    _startDrag(local, global, _IosDragKind.pan);
  }

  void onPanUpdate(Offset local, Offset global, Offset delta) =>
      _updateDrag(local, global, delta);

  void onPanEnd(Offset local, Offset global) => _endDrag();

  void onPanCancel(Offset local, Offset global) => _cancelDrag();

  bool onRightClick(Offset local, Offset global, {VoidCallback? onActionDone}) {
    if (_disposed) {
      onActionDone?.call();
      return false;
    }
    final round = bridge.captureRound();
    if (!_aliveAndControllable(round) || bridge.isBlockedAt(local, global)) {
      onActionDone?.call();
      return false;
    }
    final mode = _mode;
    final transform = bridge.transformSignature;
    _clickGroup = null;
    final generation = _cancelGeneration;
    _enqueue(() async {
      try {
        if (!_isCurrent(generation)) return;
        if (!_aliveAndControllable(round) || _mode != mode) return;
        if (bridge.transformSignature != transform) return;
        if (bridge.isBlockedAt(local, global)) return;
        if (!_isCurrent(generation)) return;
        await bridge.sendButton('down', IosCanvasButton.right, round);
        final lease = IosButtonLease(
          round: round,
          owner: 0,
          button: IosCanvasButton.right,
        )..downSent = true;
        await lease.release(bridge);
      } finally {
        onActionDone?.call();
      }
    });
    return true;
  }

  bool onLongPressRightClick(Offset local, Offset global,
      {int? pointer, VoidCallback? onActionDone}) {
    if (_disposed) {
      onActionDone?.call();
      return false;
    }
    final round = bridge.captureRound();
    if (!_aliveAndControllable(round) ||
        !bridge.touchMode ||
        bridge.relativeMouseMode ||
        bridge.specialHoldDragActive ||
        bridge.isBlockedAt(local, global)) {
      onActionDone?.call();
      return false;
    }
    final mode = _mode;
    if (mode != IosCanvasClickMode.touch) {
      onActionDone?.call();
      return false;
    }
    final remotePixel = bridge.remotePixelFor(local);
    if (remotePixel == null) {
      onActionDone?.call();
      return false;
    }
    final transform = bridge.transformSignature;
    _clickGroup = null;
    final generation = _cancelGeneration;
    final rightClickGeneration = _longPressRightClickGeneration;
    final token = ++_nextLongPressRightClickToken;
    if (pointer == null) {
      _pointerlessLongPressRightClickToken = token;
    } else {
      _longPressRightClickTokens[pointer] = token;
    }
    _enqueue(() async {
      try {
        if (!_isLongPressRightClickCurrent(
            pointer, token, generation, rightClickGeneration)) {
          return;
        }
        if (!_aliveAndControllable(round) || _mode != mode) return;
        if (!bridge.touchMode ||
            bridge.relativeMouseMode ||
            bridge.specialHoldDragActive) {
          return;
        }
        if (bridge.transformSignature != transform) return;
        if (bridge.isBlockedAt(local, global)) return;
        final anchor = remotePixel;
        final anchorLocal = bridge.localForRemotePixel(anchor);
        if (anchorLocal == null) return;
        final anchorGlobal = anchorLocal + (global - local);
        if (bridge.isBlockedAt(anchorLocal, anchorGlobal)) return;
        final moved = await bridge.moveToRemotePixel(anchor, round);
        if (!moved ||
            !_isLongPressRightClickCurrent(
                pointer, token, generation, rightClickGeneration)) {
          return;
        }
        if (!_aliveAndControllable(round) || _mode != mode) return;
        if (!bridge.touchMode ||
            bridge.relativeMouseMode ||
            bridge.specialHoldDragActive) {
          return;
        }
        if (bridge.transformSignature != transform) return;
        if (bridge.isBlockedAt(local, global) ||
            bridge.isBlockedAt(anchorLocal, anchorGlobal)) {
          return;
        }
        if (!_isLongPressRightClickCurrent(
            pointer, token, generation, rightClickGeneration)) {
          return;
        }
        await bridge.sendButton('down', IosCanvasButton.right, round);
        final lease = IosButtonLease(
          round: round,
          owner: 0,
          button: IosCanvasButton.right,
        )..downSent = true;
        final released = await lease.release(bridge);
        if (released && _isCurrent(generation)) {
          onHapticLongPress?.call();
        }
      } finally {
        if (pointer == null) {
          if (_pointerlessLongPressRightClickToken == token) {
            _pointerlessLongPressRightClickToken = null;
          }
        } else if (_longPressRightClickTokens[pointer] == token) {
          _longPressRightClickTokens.remove(pointer);
        }
        onActionDone?.call();
      }
    });
    return true;
  }

  bool _isLongPressRightClickCurrent(int? pointer, int token, int generation,
      int rightClickGeneration) {
    if (!_isCurrent(generation) ||
        rightClickGeneration != _longPressRightClickGeneration) {
      return false;
    }
    return pointer == null
        ? _pointerlessLongPressRightClickToken == token
        : _longPressRightClickTokens[pointer] == token;
  }

  void cancelPendingLongPressRightClickForPointer(int pointer) {
    _longPressRightClickTokens.remove(pointer);
  }

  void cancelPendingLongPressRightClicks() {
    _longPressRightClickGeneration++;
    _pointerlessLongPressRightClickToken = null;
    _longPressRightClickTokens.clear();
  }

  bool _startDrag(Offset local, Offset global, _IosDragKind kind) {
    if (_disposed) return false;
    _clickGroup = null;
    final round = bridge.captureRound();
    final mode = _mode;
    if (!_aliveAndControllable(round) || bridge.isBlockedAt(local, global)) {
      return false;
    }
    if (mode == IosCanvasClickMode.touch &&
        bridge.remotePixelFor(local) == null) {
      return false;
    }
    final transform = bridge.transformSignature;
    final holdActive = bridge.specialHoldDragActive;
    final previous = _drag;
    if (previous != null) {
      previous.cancelled = true;
      _enqueueRelease(previous);
    }
    final drag = _IosDragRound(
      id: ++_nextDragId,
      round: round,
      mode: mode,
      touchMode: bridge.touchMode,
      kind: kind,
      holdActive: holdActive,
    );
    _drag = drag;
    final generation = _cancelGeneration;
    _enqueue(() async {
      if (!_isCurrent(generation) || drag.cancelled || drag.ended) return;
      if (!_aliveAndControllable(round)) return;
      if (bridge.transformSignature != transform) return;
      if (bridge.isBlockedAt(local, global)) return;
      if (mode == IosCanvasClickMode.touch) {
        final moved = await bridge.moveTo(local, global, round);
        if (!moved || !_isCurrent(generation)) return;
        if (drag.cancelled || drag.ended) return;
        if (!_aliveAndControllable(round) ||
            _mode != IosCanvasClickMode.touch) {
          return;
        }
        if (bridge.transformSignature != transform) return;
        if (bridge.isBlockedAt(local, global)) return;
      }
      if (drag.holdActive) return;
      if (mode == IosCanvasClickMode.mouse && kind == _IosDragKind.pan) {
        await bridge.ensureCursorVisible(round);
        return;
      }
      if (mode == IosCanvasClickMode.relative && kind == _IosDragKind.pan) {
        return;
      }
      if (!_isCurrent(generation)) return;
      final lease = IosButtonLease(
        round: round,
        owner: drag.id,
        button: IosCanvasButton.left,
      );
      drag.lease = lease;
      await bridge.sendButton('down', IosCanvasButton.left, round);
      lease.downSent = true;
    });
    return true;
  }

  void _updateDrag(Offset local, Offset global, Offset delta) {
    final drag = _drag;
    if (_disposed || drag == null || drag.ended) return;
    final round = drag.round;
    _enqueue(() async {
      if (_disposed || drag.cancelled || drag.ended) return;
      if (!bridge.isRoundAlive(round)) {
        drag.ended = true;
        if (identical(_drag, drag)) _drag = null;
        return;
      }
      if (!bridge.canControl || !bridge.isSessionReady(round)) {
        await _releaseWithinChain(drag);
        return;
      }
      if (drag.mode == IosCanvasClickMode.relative) {
        if (drag.holdActive) return;
        if (bridge.isOccludedAt(local, global)) return;
        await bridge.relativeMove(delta, round);
        return;
      }
      if (bridge.isBlockedAt(local, global)) {
        return;
      }
      if (drag.mode == IosCanvasClickMode.mouse) {
        await bridge.panUpdate(delta, local, global, false, round);
        return;
      }
      await bridge.panUpdate(delta, local, global, drag.touchMode, round);
    });
  }

  void _endDrag() {
    final drag = _drag;
    if (drag == null) return;
    _drag = null;
    _enqueueRelease(drag);
  }

  void _cancelDrag() {
    final drag = _drag;
    if (drag == null) return;
    _drag = null;
    drag.cancelled = true;
    _enqueueRelease(drag);
  }

  void _enqueueRelease(_IosDragRound drag) {
    _enqueue(() async {
      if (drag.ended) return;
      await _releaseWithinChain(drag);
    });
  }

  Future<void> _releaseWithinChain(_IosDragRound drag) async {
    if (drag.ended) return;
    drag.ended = true;
    if (identical(_drag, drag)) _drag = null;
    final lease = drag.lease;
    if (lease != null && lease.downSent) {
      await lease.release(bridge);
    }
  }

  /// Ends the current multi-tap group so the next tap starts a new anchor.
  void invalidateClickGroup() {
    final group = _clickGroup;
    _clickGroup = null;
    if (group == null) return;
    for (final pending in List<_IosPendingClick>.of(_pendingClicks)) {
      if (!identical(pending.group, group) ||
          pending.committed ||
          pending.downSent ||
          pending.timer == null) {
        continue;
      }
      pending.cancelled = true;
      pending.timer!.cancel();
      pending.timer = null;
      pending.committed = true;
      pending.commit = null;
      _completePendingDelay(pending);
      _pendingClicks.remove(pending);
      pending.onActionDone?.call();
      pending.onActionDone = null;
    }
  }

  /// Ends the click group and releases any active drag exactly once.
  void invalidate() {
    _cancelGeneration++;
    _longPressRightClickGeneration++;
    _pointerlessLongPressRightClickToken = null;
    _longPressRightClickTokens.clear();
    invalidateClickGroup();
    for (final pending in List<_IosPendingClick>.of(_pendingClicks)) {
      pending.timer?.cancel();
      pending.timer = null;
      _completePendingDelay(pending);
      if (!pending.committed) {
        pending.cancelled = true;
        pending.committed = true;
        pending.commit = null;
        _pendingClicks.remove(pending);
        pending.onActionDone?.call();
        pending.onActionDone = null;
      }
    }
    final drag = _drag;
    _drag = null;
    if (drag != null) {
      drag.cancelled = true;
      _enqueueRelease(drag);
    }
  }

  void dispose() {
    if (_disposed) return;
    invalidate();
    _disposed = true;
  }
}

/// Pure state machine for the iOS canvas touch gestures.
///
/// Feed it raw pointer events (in local canvas and global coordinates) plus
/// event timestamps. Timer callbacks are exposed as methods so tests can
/// advance time deterministically.
class IosCanvasGestureStateMachine {
  IosCanvasGestureStateMachine({
    required this.target,
    IosGestureAllowed? isAllowed,
    IosGestureAllowed? isTwoFingerAllowed,
    Object? Function()? transformSignature,
    Object? Function()? viewportSignature,
    bool Function()? isTouchMode,
    this.onLongPressTimer,
    this.onRightClickTimer,
  })  : _isAllowed = isAllowed ?? ((_, __) => true),
        _isTwoFingerAllowed =
            isTwoFingerAllowed ?? isAllowed ?? ((_, __) => true),
        _transformSignature = transformSignature,
        _viewportSignature = viewportSignature,
        _isTouchMode = isTouchMode;

  final IosCanvasGestureTarget target;
  final IosGestureAllowed _isAllowed;
  final IosGestureAllowed _isTwoFingerAllowed;
  final Object? Function()? _transformSignature;
  final Object? Function()? _viewportSignature;
  final bool Function()? _isTouchMode;

  /// Receives the delay for the long-press timer, or null to cancel it.
  final void Function(Duration? delay)? onLongPressTimer;

  /// Receives the delay for the two-finger right-click expiry timer, or null
  /// to cancel it.
  final void Function(Duration? delay)? onRightClickTimer;

  final Map<int, IosPointerContact> _contacts = <int, IosPointerContact>{};
  IosCanvasGestureState _state = IosCanvasGestureState.idle;
  bool _tapEligible = false;
  bool _tapConsumed = false;
  bool _singleFollowsTap = false;
  Object? _roundTransform;
  Object? _roundViewport;
  int _sequenceId = 0;

  Duration? _twoFirstDownTime;
  Duration? _lastTapUpTime;
  Offset? _lastTapLocal;
  Offset? _twoBaselineCentroid;
  Offset? _twoBaselineCentroidGlobal;
  Offset? _twoBaselineFirstLocal;
  Offset? _twoBaselineSecondLocal;
  double? _twoBaselineSpan;
  bool _rightClickCommitted = false;
  Offset? _frozenMidLocal;
  Offset? _frozenMidGlobal;
  double? _twoMotionStartSpan;
  Offset? _lastTwoFocal;
  Offset? _lastThreeFocal;
  int? _handoffPointerId;
  bool _twoFingerPinchEverActive = false;
  bool _pinchHandoffDraining = false;

  IosCanvasGestureState get state => _state;
  int get sequenceId => _sequenceId;
  bool get tapEligible => _tapEligible;
  bool get rightClickCommitted => _rightClickCommitted;
  Offset? get frozenRightClickMidpoint => _frozenMidLocal;
  int get contactCount => _contacts.length;
  int? get handoffPointerId => _handoffPointerId;

  bool hasContact(int pointer) => _contacts.containsKey(pointer);

  bool get isPinchHandoffSequence =>
      _state == IosCanvasGestureState.pinchHandoffPan ||
      (_state == IosCanvasGestureState.twoMotion && _isTwoFingerPinchActive);
  bool get isPinchHandoffDraining => _pinchHandoffDraining;

  bool get isPinchHandoffValid {
    if (!isPinchHandoffSequence) return true;
    if (!_viewportUnchanged) return false;
    if (_state == IosCanvasGestureState.pinchHandoffPan) {
      final survivor = _contacts[_handoffPointerId];
      return survivor != null &&
          survivor.isDown &&
          _isTwoFingerAllowed(survivor.lastLocal, survivor.lastGlobal);
    }
    final active = _activeContacts;
    if (active.length != 2) return false;
    for (final contact in active) {
      if (!_isTwoFingerAllowed(contact.lastLocal, contact.lastGlobal)) {
        return false;
      }
    }
    return true;
  }

  bool get _isTwoFingerPinchActive =>
      _twoFingerPinchEverActive || target.isTwoFingerPinchActive;

  /// Whether this recognizer wants to win the gesture arena now.
  bool get wantsArena =>
      _state == IosCanvasGestureState.singlePan ||
      _state == IosCanvasGestureState.longPressDrag ||
      _state == IosCanvasGestureState.twoMotion ||
      _state == IosCanvasGestureState.pinchHandoffPan ||
      _state == IosCanvasGestureState.threeMotion;

  bool get canStartLongPress {
    if (_state != IosCanvasGestureState.singlePending) return false;
    if (_contacts.length != 1) return false;
    final contact = _contacts.values.first;
    return contact.isDown &&
        _tapEligible &&
        contact.maxTravel <= IosCanvasGestureConfig.tapMaxTravel &&
        _transformUnchanged &&
        _isAllowed(contact.downLocal, contact.downGlobal);
  }

  bool get _transformUnchanged =>
      _roundTransform == _transformSignature?.call();

  bool get _viewportUnchanged => _viewportSignature != null
      ? _roundViewport == _viewportSignature!.call()
      : _transformUnchanged;

  List<IosPointerContact> get _activeContacts =>
      _contacts.values.where((contact) => contact.isDown).toList();

  void pointerDown(
      int pointer, Offset local, Offset global, Duration timeStamp) {
    if (_contacts.containsKey(pointer)) return;
    final contact = IosPointerContact(
      pointer: pointer,
      downLocal: local,
      downGlobal: global,
      downTime: timeStamp,
    );
    if (_contacts.isEmpty && _state == IosCanvasGestureState.idle) {
      final followsTap = _isHoldDragFollowUp(local, timeStamp);
      _beginSequence();
      _singleFollowsTap = followsTap;
      _roundTransform = _transformSignature?.call();
      _roundViewport = _viewportSignature?.call();
      _tapEligible = _isAllowed(local, global);
      _contacts[pointer] = contact;
      _state = IosCanvasGestureState.singlePending;
      if (_tapEligible) {
        onLongPressTimer?.call(followsTap
            ? IosCanvasGestureConfig.holdDragDelay
            : IosCanvasGestureConfig.longPressDelay);
      }
      return;
    }
    _contacts[pointer] = contact;
    if (_downContactCount >= 2) {
      _singleFollowsTap = false;
      target.onMultiFingerDown();
    }
    switch (_state) {
      case IosCanvasGestureState.singlePending:
      case IosCanvasGestureState.singlePan:
      case IosCanvasGestureState.longPressDrag:
        if (_state == IosCanvasGestureState.singlePan) {
          final first = _contacts.values.firstWhere(
              (c) => c.pointer != pointer && c.isDown,
              orElse: () => contact);
          target.onPanCancel(first.lastLocal, first.lastGlobal);
        } else if (_state == IosCanvasGestureState.longPressDrag) {
          final first = _contacts.values.firstWhere(
              (c) => c.pointer != pointer && c.isDown,
              orElse: () => contact);
          target.onLongPressCancel(first.lastLocal, first.lastGlobal);
        }
        onLongPressTimer?.call(null);
        _tapEligible = false;
        _maybeStartTwoFinger(timeStamp);
      case IosCanvasGestureState.twoPending:
      case IosCanvasGestureState.twoMotion:
        _revokeRightClick();
        if (_downContactCount >= 3) {
          _startThreeFingerMotion();
        } else {
          _startTwoFingerMotion();
        }
      case IosCanvasGestureState.pinchHandoffPan:
        if (_downContactCount >= 3) {
          _startThreeFingerMotion();
        } else {
          _resumeTwoFingerFromHandoff();
        }
      case IosCanvasGestureState.threeMotion:
        break;
      case IosCanvasGestureState.drain:
        break;
      case IosCanvasGestureState.idle:
        break;
    }
  }

  void pointerMove(
      int pointer, Offset local, Offset global, Duration timeStamp) {
    final contact = _contacts[pointer];
    if (contact == null || !contact.isDown) return;
    final previousLocal = contact.lastLocal;
    contact.update(local, global);
    final delta = local - previousLocal;
    switch (_state) {
      case IosCanvasGestureState.singlePending:
        if (contact.maxTravel > IosCanvasGestureConfig.tapMaxTravel) {
          _tapEligible = false;
          onLongPressTimer?.call(null);
          _state = IosCanvasGestureState.singlePan;
          target.onPanStart(contact.downLocal, contact.downGlobal);
          target.onPanUpdate(local, global, local - contact.downLocal);
        }
      case IosCanvasGestureState.singlePan:
        target.onPanUpdate(local, global, delta);
      case IosCanvasGestureState.longPressDrag:
        target.onLongPressUpdate(local, global, delta);
      case IosCanvasGestureState.twoPending:
        if (_rightClickWithinLimits()) break;
        final baselineLocal = _twoBaselineCentroid;
        final baselineGlobal = _twoBaselineCentroidGlobal;
        final baselineFirst = _twoBaselineFirstLocal;
        final baselineSecond = _twoBaselineSecondLocal;
        final baselineSpan = _twoBaselineSpan;
        _revokeRightClick();
        if (_downContactCount < 2) {
          _state = IosCanvasGestureState.drain;
          break;
        }
        if (_downContactCount >= 3) {
          _startThreeFingerMotion();
          break;
        }
        if (!_canEnterTwoFingerMotion()) {
          _state = IosCanvasGestureState.drain;
          break;
        }
        final active = _activeContacts;
        _enterTwoFingerMotion(
          startLocal: baselineLocal ?? _centroidLocal(active),
          startGlobal: baselineGlobal ?? _centroidGlobal(active),
          startSpan: baselineSpan ?? _span(active),
          firstLocal: baselineFirst,
          secondLocal: baselineSecond,
        );
        _emitTwoFingerUpdate();
      case IosCanvasGestureState.twoMotion:
        if (!_viewportUnchanged) {
          final wasPinch = isPinchHandoffSequence;
          target.onTwoFingerEnd(allowSnapBack: !_twoFingerPinchEverActive);
          _clearTwoMotion();
          _clearHandoff();
          _twoFingerPinchEverActive = false;
          _settleAfterRelease();
          if (wasPinch) {
            _pinchHandoffDraining = _contacts.isNotEmpty;
          }
          break;
        }
        if (_twoFingerPinchEverActive && !isPinchHandoffValid) {
          target.onTwoFingerEnd(allowSnapBack: false);
          _clearTwoMotion();
          _clearHandoff();
          _twoFingerPinchEverActive = false;
          _settleAfterRelease();
          _pinchHandoffDraining = _contacts.isNotEmpty;
          break;
        }
        _emitTwoFingerUpdate();
      case IosCanvasGestureState.pinchHandoffPan:
        if (pointer != _handoffPointerId) break;
        if (!_viewportUnchanged ||
            !_isTwoFingerAllowed(local, global)) {
          target.onTwoFingerEnd(allowSnapBack: false);
          _clearTwoMotion();
          _clearHandoff();
          _twoFingerPinchEverActive = false;
          _settleAfterRelease();
          _pinchHandoffDraining = _contacts.isNotEmpty;
          break;
        }
        target.onPinchHandoffPanUpdate(delta);
      case IosCanvasGestureState.threeMotion:
        if (!_viewportUnchanged) {
          target.onThreeFingerEnd();
          _lastThreeFocal = null;
          _settleAfterRelease();
          break;
        }
        _emitThreeFingerUpdate();
      case IosCanvasGestureState.drain:
      case IosCanvasGestureState.idle:
        break;
    }
  }

  void pointerUp(int pointer, Offset local, Offset global, Duration timeStamp) {
    final contact = _contacts[pointer];
    if (contact == null) return;
    contact.update(local, global);
    contact.isDown = false;
    contact.upTime = timeStamp;
    switch (_state) {
      case IosCanvasGestureState.singlePending:
        onLongPressTimer?.call(null);
        final valid = _tapEligible &&
            !_tapConsumed &&
            (timeStamp - contact.downTime) <=
                IosCanvasGestureConfig.tapMaxDuration &&
            contact.maxTravel <= IosCanvasGestureConfig.tapMaxTravel &&
            _transformUnchanged &&
            _isAllowed(local, global);
        _contacts.remove(pointer);
        _state = IosCanvasGestureState.idle;
        _tapEligible = false;
        if (valid) {
          _tapConsumed = true;
          _lastTapUpTime = timeStamp;
          _lastTapLocal = local;
          target.onTap(local, global, timeStamp, pointer: pointer);
        }
        _roundTransform = null;
        _roundViewport = null;
      case IosCanvasGestureState.singlePan:
        _contacts.remove(pointer);
        _state = IosCanvasGestureState.idle;
        target.onPanEnd(local, global);
      case IosCanvasGestureState.longPressDrag:
        _contacts.remove(pointer);
        _state = IosCanvasGestureState.idle;
        target.onLongPressEnd(local, global);
      case IosCanvasGestureState.twoPending:
        _handleTwoPendingUp(contact, timeStamp);
      case IosCanvasGestureState.twoMotion:
        final wasPinch = isPinchHandoffSequence;
        _contacts.remove(pointer);
        if (_downContactCount < 2) {
          if (_downContactCount == 1 && _canHandoffPinchToPan()) {
            final survivor = _activeContacts.single;
            _state = IosCanvasGestureState.pinchHandoffPan;
            _handoffPointerId = survivor.pointer;
            _twoFingerPinchEverActive = true;
            _clearTwoMotion();
            _revokeRightClick();
          } else {
            target.onTwoFingerEnd(allowSnapBack: !_twoFingerPinchEverActive);
            _clearTwoMotion();
            _clearHandoff();
            _twoFingerPinchEverActive = false;
            _settleAfterRelease();
            if (wasPinch) {
              _pinchHandoffDraining = _contacts.isNotEmpty;
            }
          }
        }
      case IosCanvasGestureState.pinchHandoffPan:
        if (pointer != _handoffPointerId) break;
        _contacts.remove(pointer);
        _clearTwoMotion();
        _clearHandoff();
        _twoFingerPinchEverActive = false;
        target.onTwoFingerEnd();
        _settleAfterRelease();
        _pinchHandoffDraining = _contacts.isNotEmpty;
      case IosCanvasGestureState.threeMotion:
        _contacts.remove(pointer);
        if (_downContactCount < 3) {
          target.onThreeFingerEnd();
          _lastThreeFocal = null;
          _settleAfterRelease();
        }
      case IosCanvasGestureState.drain:
        _contacts.remove(pointer);
        _settleAfterRelease();
      case IosCanvasGestureState.idle:
        _contacts.remove(pointer);
    }
  }

  void pointerCancel(
      int pointer, Offset local, Offset global, Duration timeStamp) {
    final contact = _contacts[pointer];
    if (contact == null) return;
    contact.isDown = false;
    switch (_state) {
      case IosCanvasGestureState.singlePending:
        onLongPressTimer?.call(null);
        _tapEligible = false;
        _contacts.remove(pointer);
        _state = IosCanvasGestureState.idle;
        _roundTransform = null;
        _roundViewport = null;
      case IosCanvasGestureState.singlePan:
        _contacts.remove(pointer);
        _state = IosCanvasGestureState.idle;
        target.onPanCancel(local, global);
      case IosCanvasGestureState.longPressDrag:
        _contacts.remove(pointer);
        _state = IosCanvasGestureState.idle;
        target.onLongPressCancel(local, global);
      case IosCanvasGestureState.twoPending:
        _revokeRightClick();
        _contacts.remove(pointer);
        _settleAfterRelease();
      case IosCanvasGestureState.twoMotion:
        final wasPinch = isPinchHandoffSequence;
        _contacts.remove(pointer);
        if (_downContactCount < 2) {
          if (_twoFingerPinchEverActive) {
            target.onTwoFingerEnd(allowSnapBack: false);
            _clearTwoMotion();
            _clearHandoff();
            _twoFingerPinchEverActive = false;
            _settleAfterRelease();
          } else {
            target.onTwoFingerEnd();
            _clearTwoMotion();
            _settleAfterRelease();
          }
          if (wasPinch) {
            _pinchHandoffDraining = _contacts.isNotEmpty;
          }
        }
      case IosCanvasGestureState.pinchHandoffPan:
        if (pointer != _handoffPointerId) break;
        _contacts.remove(pointer);
        target.onTwoFingerEnd(allowSnapBack: false);
        _clearTwoMotion();
        _clearHandoff();
        _twoFingerPinchEverActive = false;
        _settleAfterRelease();
        _pinchHandoffDraining = _contacts.isNotEmpty;
      case IosCanvasGestureState.threeMotion:
        _contacts.remove(pointer);
        if (_downContactCount < 3) {
          target.onThreeFingerEnd();
          _lastThreeFocal = null;
          _settleAfterRelease();
        }
      case IosCanvasGestureState.drain:
        _contacts.remove(pointer);
        _settleAfterRelease();
      case IosCanvasGestureState.idle:
        _contacts.remove(pointer);
    }
  }

  /// Cancels a contact whose events will no longer be delivered (dedup revoke).
  void revokeContact(int pointer) {
    final contact = _contacts[pointer];
    if (contact == null) return;
    pointerCancel(
        pointer, contact.lastLocal, contact.lastGlobal, Duration.zero);
  }

  /// Called when the arena has rejected a pointer: remove its contact and end
  /// any active gesture so remaining pointers can drain and the next sequence
  /// starts cleanly.
  void onArenaRejected(int pointer) {
    final contact = _contacts[pointer];
    if (contact == null) return;
    final wasPinch = isPinchHandoffSequence;
    _contacts.remove(pointer);
    onLongPressTimer?.call(null);
    _revokeRightClick();
    final local = contact.lastLocal;
    final global = contact.lastGlobal;
    switch (_state) {
      case IosCanvasGestureState.singlePan:
        target.onPanCancel(local, global);
      case IosCanvasGestureState.longPressDrag:
        target.onLongPressCancel(local, global);
      case IosCanvasGestureState.twoMotion:
        target.onTwoFingerEnd(allowSnapBack: !wasPinch);
        _clearTwoMotion();
        _clearHandoff();
        _twoFingerPinchEverActive = false;
      case IosCanvasGestureState.pinchHandoffPan:
        target.onTwoFingerEnd(allowSnapBack: false);
        _clearTwoMotion();
        _clearHandoff();
        _twoFingerPinchEverActive = false;
      case IosCanvasGestureState.threeMotion:
        target.onThreeFingerEnd();
        _lastThreeFocal = null;
      case IosCanvasGestureState.singlePending:
      case IosCanvasGestureState.twoPending:
      case IosCanvasGestureState.drain:
      case IosCanvasGestureState.idle:
        break;
    }
    _tapEligible = false;
    _settleAfterRelease();
    if (wasPinch) {
      _pinchHandoffDraining = _contacts.isNotEmpty;
    }
  }

  void handleLongPressTimeout() {
    if (!canStartLongPress) return;
    final contact = _contacts.values.first;
    _tapEligible = false;
    if ((_isTouchMode?.call() ?? false) && !_singleFollowsTap) {
      _singleFollowsTap = false;
      _state = IosCanvasGestureState.drain;
      target.onLongPressRightClick(
        contact.downLocal,
        contact.downGlobal,
        pointer: contact.pointer,
      );
      return;
    }
    _singleFollowsTap = false;
    _state = IosCanvasGestureState.longPressDrag;
    final accepted =
        target.onLongPressStart(contact.downLocal, contact.downGlobal);
    if (accepted) {
      target.onHapticLongPress();
    } else {
      _state = IosCanvasGestureState.drain;
    }
  }

  void handleRightClickTimeout() {
    if (_state != IosCanvasGestureState.twoPending) return;
    onRightClickTimer?.call(null);
    if (_rightClickCommitted) {
      _revokeRightClick();
      _settleAfterRelease();
      return;
    }
    // Expiring the right click only revokes click eligibility. The motion
    // baseline stays anchored at the moment the second finger landed and any
    // displacement produced while pending is delivered by the first update.
    final active = _activeContacts;
    final startLocal = _twoBaselineCentroid ?? _centroidLocal(active);
    final startGlobal = _twoBaselineCentroidGlobal ?? _centroidGlobal(active);
    final startSpan = _twoBaselineSpan ?? _span(active);
    final baselineFirst = _twoBaselineFirstLocal;
    final baselineSecond = _twoBaselineSecondLocal;
    _revokeRightClick();
    if (_downContactCount < 2) {
      _settleAfterRelease();
      return;
    }
    if (_downContactCount >= 3) {
      _startThreeFingerMotion();
      return;
    }
    if (!_canEnterTwoFingerMotion()) {
      _settleAfterRelease();
      return;
    }
    _enterTwoFingerMotion(
      startLocal: startLocal,
      startGlobal: startGlobal,
      startSpan: startSpan,
      firstLocal: baselineFirst,
      secondLocal: baselineSecond,
    );
    _emitTwoFingerUpdate();
  }

  /// Clears all state without emitting gesture ends.
  void reset() {
    onLongPressTimer?.call(null);
    onRightClickTimer?.call(null);
    _contacts.clear();
    _state = IosCanvasGestureState.idle;
    _tapEligible = false;
    _tapConsumed = false;
    _singleFollowsTap = false;
    _lastTapUpTime = null;
    _lastTapLocal = null;
    _roundTransform = null;
    _roundViewport = null;
    _clearRightClickState();
    _clearTwoMotion();
    _clearHandoff();
    _twoFingerPinchEverActive = false;
    _pinchHandoffDraining = false;
    _lastThreeFocal = null;
  }

  /// Ends any active gesture (releasing drags) and clears state.
  void dispose() {
    final contact = _contacts.values.isEmpty ? null : _contacts.values.first;
    final local = contact?.lastLocal ?? Offset.zero;
    final global = contact?.lastGlobal ?? Offset.zero;
    if (_state == IosCanvasGestureState.singlePan) {
      target.onPanCancel(local, global);
    } else if (_state == IosCanvasGestureState.longPressDrag) {
      target.onLongPressCancel(local, global);
    } else if (_state == IosCanvasGestureState.pinchHandoffPan ||
        (_state == IosCanvasGestureState.twoMotion &&
            _twoFingerPinchEverActive)) {
      target.onTwoFingerEnd(allowSnapBack: false);
    } else if (_state == IosCanvasGestureState.twoMotion) {
      target.onTwoFingerEnd();
    } else if (_state == IosCanvasGestureState.threeMotion) {
      target.onThreeFingerEnd();
    }
    reset();
  }

  /// Aborts an in-flight pinch handoff when the canvas viewport or lock
  /// changes. Remaining contacts drain until release starts a normal settle.
  void abortTwoFingerForCanvasChange() {
    if (!isPinchHandoffSequence) return;
    target.onTwoFingerEnd(allowSnapBack: false);
    _clearTwoMotion();
    _clearHandoff();
    _twoFingerPinchEverActive = false;
    _settleAfterRelease();
    _pinchHandoffDraining = _contacts.isNotEmpty;
  }

  void _beginSequence() {
    _sequenceId++;
    _tapConsumed = false;
    _singleFollowsTap = false;
    _clearRightClickState();
    _clearTwoMotion();
    _clearHandoff();
    _twoFingerPinchEverActive = false;
    _pinchHandoffDraining = false;
  }

  void _removeLiftedContacts() {
    _contacts.removeWhere((_, contact) => !contact.isDown);
  }

  void _settleAfterRelease() {
    _removeLiftedContacts();
    _clearHandoff();
    _twoFingerPinchEverActive = false;
    if (_contacts.isEmpty) {
      _pinchHandoffDraining = false;
      _state = IosCanvasGestureState.idle;
      _singleFollowsTap = false;
      _roundTransform = null;
      _roundViewport = null;
    } else {
      _state = IosCanvasGestureState.drain;
    }
  }

  void _clearHandoff() {
    _handoffPointerId = null;
  }

  bool _isHoldDragFollowUp(Offset local, Duration timeStamp) {
    final lastUp = _lastTapUpTime;
    final lastLocal = _lastTapLocal;
    if (lastUp == null || lastLocal == null) return false;
    if (timeStamp < lastUp ||
        timeStamp - lastUp > IosCanvasGestureConfig.clickGroupMaxGap) {
      return false;
    }
    return (local - lastLocal).distance <=
        IosCanvasGestureConfig.clickGroupMaxDistance;
  }

  void _maybeStartTwoFinger(Duration now) {
    final contacts = _activeContacts;
    if (contacts.length >= 3) {
      _startThreeFingerMotion();
      return;
    }
    if (contacts.length != 2) return;
    final first = contacts[0];
    final second = contacts[1];
    final delay = second.downTime - first.downTime;
    final eligible = !delay.isNegative &&
        delay <= IosCanvasGestureConfig.rightClickMaxSecondDownDelay &&
        first.maxTravel <= IosCanvasGestureConfig.rightClickMaxFingerTravel &&
        second.maxTravel <= IosCanvasGestureConfig.rightClickMaxFingerTravel &&
        _transformUnchanged &&
        _isAllowed(first.lastLocal, first.lastGlobal) &&
        _isAllowed(second.lastLocal, second.lastGlobal);
    if (!eligible) {
      _startTwoFingerMotion();
      return;
    }
    _state = IosCanvasGestureState.twoPending;
    _twoFirstDownTime = first.downTime;
    _twoBaselineCentroid = _centroidLocal(contacts);
    _twoBaselineCentroidGlobal = _centroidGlobal(contacts);
    _twoBaselineFirstLocal = first.lastLocal;
    _twoBaselineSecondLocal = second.lastLocal;
    _twoBaselineSpan = _span(contacts);
    _rightClickCommitted = false;
    _frozenMidLocal = null;
    _frozenMidGlobal = null;
    final elapsed = now - first.downTime;
    final remaining =
        IosCanvasGestureConfig.rightClickMaxTotalDuration - elapsed;
    onRightClickTimer
        ?.call(remaining > Duration.zero ? remaining : Duration.zero);
  }

  bool _rightClickWithinLimits() {
    final contacts = _contacts.values.toList();
    if (contacts.length != 2) return false;
    for (final contact in contacts) {
      if (contact.maxTravel >
          IosCanvasGestureConfig.rightClickMaxFingerTravel) {
        return false;
      }
    }
    final baseline = _twoBaselineCentroid;
    final baselineSpan = _twoBaselineSpan;
    if (baseline == null || baselineSpan == null) return false;
    if ((_centroidLocal(contacts) - baseline).distance >
        IosCanvasGestureConfig.rightClickMaxCentroidDrift) {
      return false;
    }
    if ((_span(contacts) - baselineSpan).abs() >
        IosCanvasGestureConfig.rightClickMaxSpanDelta) {
      return false;
    }
    if (!_transformUnchanged) return false;
    for (final contact in contacts) {
      if (!_isAllowed(contact.lastLocal, contact.lastGlobal)) return false;
    }
    return true;
  }

  void _handleTwoPendingUp(IosPointerContact contact, Duration timeStamp) {
    final firstDown = _twoFirstDownTime;
    final elapsed = firstDown == null ? null : timeStamp - firstDown;
    final totalOk = elapsed != null &&
        !elapsed.isNegative &&
        elapsed <= IosCanvasGestureConfig.rightClickMaxTotalDuration;
    if (_rightClickCommitted) {
      final valid = totalOk && _rightClickWithinLimits();
      final midLocal = _frozenMidLocal;
      final midGlobal = _frozenMidGlobal;
      _contacts.clear();
      onRightClickTimer?.call(null);
      _revokeRightClick();
      _state = IosCanvasGestureState.idle;
      _roundTransform = null;
      _roundViewport = null;
      if (valid && midLocal != null && midGlobal != null) {
        final accepted = target.onRightClick(midLocal, midGlobal);
        if (accepted) {
          target.onHapticSelectionClick();
        }
      }
      return;
    }
    final valid = totalOk && _rightClickWithinLimits();
    if (!valid) {
      _revokeRightClick();
      _contacts.remove(contact.pointer);
      _removeLiftedContacts();
      _state = _contacts.isEmpty
          ? IosCanvasGestureState.idle
          : IosCanvasGestureState.drain;
      if (_contacts.isEmpty) {
        _roundTransform = null;
        _roundViewport = null;
      }
      return;
    }
    final latest = _contacts.values.toList();
    _frozenMidLocal = _midpointLocal(latest);
    _frozenMidGlobal = _midpointGlobal(latest);
    _rightClickCommitted = true;
  }

  bool _canEnterTwoFingerMotion() {
    final active = _activeContacts;
    if (active.length < 2) return false;
    if (!_viewportUnchanged) return false;
    for (final contact in active) {
      if (!_isTwoFingerAllowed(contact.lastLocal, contact.lastGlobal)) {
        return false;
      }
    }
    return true;
  }

  bool _canEnterThreeFingerMotion() {
    final active = _activeContacts;
    if (active.length < 3) return false;
    if (!_viewportUnchanged) return false;
    for (final contact in active) {
      if (!_isAllowed(contact.lastLocal, contact.lastGlobal)) {
        return false;
      }
    }
    return true;
  }

  void _startTwoFingerMotion() {
    final contacts = _activeContacts;
    if (contacts.length >= 3) {
      _startThreeFingerMotion();
      return;
    }
    if (contacts.length < 2) {
      _revokeRightClick();
      _settleAfterRelease();
      return;
    }
    _revokeRightClick();
    if (!_canEnterTwoFingerMotion()) {
      _settleAfterRelease();
      return;
    }
    if (_state != IosCanvasGestureState.twoMotion) {
      _twoBaselineFirstLocal = contacts[0].lastLocal;
      _twoBaselineSecondLocal = contacts[1].lastLocal;
      _enterTwoFingerMotion(
        startLocal: _centroidLocal(contacts),
        startGlobal: _centroidGlobal(contacts),
        startSpan: _span(contacts),
        firstLocal: _twoBaselineFirstLocal,
        secondLocal: _twoBaselineSecondLocal,
      );
    }
  }

  void _enterTwoFingerMotion({
    required Offset startLocal,
    required Offset startGlobal,
    required double? startSpan,
    Offset? firstLocal,
    Offset? secondLocal,
  }) {
    final contacts = _activeContacts;
    _twoMotionStartSpan = startSpan ?? _span(contacts);
    _lastTwoFocal = startLocal;
    _state = IosCanvasGestureState.twoMotion;
    target.onTwoFingerStart(startLocal, startGlobal,
        firstLocal: firstLocal, secondLocal: secondLocal);
  }

  void _emitTwoFingerUpdate() {
    final contacts = _activeContacts;
    if (contacts.length < 2) return;
    final focalLocal = _centroidLocal(contacts);
    final focalGlobal = _centroidGlobal(contacts);
    final span = _span(contacts);
    final last = _lastTwoFocal ?? focalLocal;
    final startSpan = _twoMotionStartSpan ?? span;
    final scale = startSpan > 0 ? span / startSpan : 1.0;
    _lastTwoFocal = focalLocal;
    target.onTwoFingerUpdate(
      focalLocal,
      focalGlobal,
      focalLocal - last,
      scale,
      firstLocal: contacts[0].lastLocal,
      secondLocal: contacts[1].lastLocal,
    );
  }

  void _clearTwoMotion() {
    _twoMotionStartSpan = null;
    _lastTwoFocal = null;
  }

  bool _canHandoffPinchToPan() {
    if (_state != IosCanvasGestureState.twoMotion) return false;
    if (!_isTwoFingerPinchActive) return false;
    final active = _activeContacts;
    if (active.length != 1) return false;
    if (!_viewportUnchanged) return false;
    final survivor = active.single;
    return _isTwoFingerAllowed(survivor.lastLocal, survivor.lastGlobal);
  }

  void _resumeTwoFingerFromHandoff() {
    final contacts = _activeContacts;
    if (contacts.length != 2) {
      if (contacts.isNotEmpty) {
        target.onTwoFingerEnd(allowSnapBack: false);
      }
      _clearTwoMotion();
      _clearHandoff();
      _twoFingerPinchEverActive = false;
      _settleAfterRelease();
      _pinchHandoffDraining = _contacts.isNotEmpty;
      return;
    }
    final first = contacts[0];
    final second = contacts[1];
    final valid = _viewportUnchanged &&
        _isTwoFingerAllowed(first.lastLocal, first.lastGlobal) &&
        _isTwoFingerAllowed(second.lastLocal, second.lastGlobal);
    if (!valid) {
      target.onTwoFingerEnd(allowSnapBack: false);
      _clearTwoMotion();
      _clearHandoff();
      _twoFingerPinchEverActive = false;
      _settleAfterRelease();
      _pinchHandoffDraining = _contacts.isNotEmpty;
      return;
    }
    final focalLocal = _centroidLocal(contacts);
    _clearHandoff();
    _revokeRightClick();
    _twoBaselineFirstLocal = first.lastLocal;
    _twoBaselineSecondLocal = second.lastLocal;
    _twoMotionStartSpan = _span(contacts);
    _lastTwoFocal = focalLocal;
    _state = IosCanvasGestureState.twoMotion;
    target.onTwoFingerResume(
      focalLocal,
      firstLocal: first.lastLocal,
      secondLocal: second.lastLocal,
    );
  }

  void _startThreeFingerMotion() {
    final contacts = _activeContacts;
    if (contacts.length < 3) {
      if (_state == IosCanvasGestureState.pinchHandoffPan) {
        _resumeTwoFingerFromHandoff();
      } else {
        _startTwoFingerMotion();
      }
      return;
    }
    final wasTwoMotion = _state == IosCanvasGestureState.twoMotion;
    final wasPinchHandoff = _state == IosCanvasGestureState.pinchHandoffPan;
    final wasPinch = wasPinchHandoff || _isTwoFingerPinchActive;
    final canEnterThree = _canEnterThreeFingerMotion();
    if (wasTwoMotion || wasPinchHandoff) {
      target.onTwoFingerEnd(allowSnapBack: !wasPinch);
      _clearTwoMotion();
      _clearHandoff();
      _twoFingerPinchEverActive = false;
    }
    if (!canEnterThree) {
      _revokeRightClick();
      _settleAfterRelease();
      if ((wasTwoMotion || wasPinchHandoff) && wasPinch) {
        _pinchHandoffDraining = _contacts.isNotEmpty;
      }
      return;
    }
    _clearRightClickState();
    onRightClickTimer?.call(null);
    _lastThreeFocal = _centroidLocal(contacts);
    _state = IosCanvasGestureState.threeMotion;
    target.onThreeFingerStart(_lastThreeFocal!, _centroidGlobal(contacts));
  }

  void _emitThreeFingerUpdate() {
    final contacts = _activeContacts;
    if (contacts.length < 3) return;
    final focalLocal = _centroidLocal(contacts);
    final focalGlobal = _centroidGlobal(contacts);
    final last = _lastThreeFocal ?? focalLocal;
    _lastThreeFocal = focalLocal;
    target.onThreeFingerUpdate(focalLocal, focalGlobal, focalLocal - last);
  }

  void _revokeRightClick() {
    onRightClickTimer?.call(null);
    _clearRightClickState();
  }

  void _clearRightClickState() {
    _rightClickCommitted = false;
    _frozenMidLocal = null;
    _frozenMidGlobal = null;
    _twoFirstDownTime = null;
    _twoBaselineCentroid = null;
    _twoBaselineCentroidGlobal = null;
    _twoBaselineFirstLocal = null;
    _twoBaselineSecondLocal = null;
    _twoBaselineSpan = null;
  }

  int get _downContactCount => _activeContacts.length;

  static Offset _centroidLocal(List<IosPointerContact> contacts) {
    if (contacts.isEmpty) return Offset.zero;
    var sum = Offset.zero;
    for (final contact in contacts) {
      sum += contact.lastLocal;
    }
    return sum / contacts.length.toDouble();
  }

  static Offset _centroidGlobal(List<IosPointerContact> contacts) {
    if (contacts.isEmpty) return Offset.zero;
    var sum = Offset.zero;
    for (final contact in contacts) {
      sum += contact.lastGlobal;
    }
    return sum / contacts.length.toDouble();
  }

  static double _span(List<IosPointerContact> contacts) {
    if (contacts.length < 2) return 0.0;
    return (contacts[0].lastLocal - contacts[1].lastLocal).distance;
  }

  static Offset _midpointLocal(List<IosPointerContact> contacts) {
    if (contacts.length < 2) return Offset.zero;
    return (contacts[0].lastLocal + contacts[1].lastLocal) / 2.0;
  }

  static Offset _midpointGlobal(List<IosPointerContact> contacts) {
    if (contacts.length < 2) return Offset.zero;
    return (contacts[0].lastGlobal + contacts[1].lastGlobal) / 2.0;
  }
}

class IosPointerContact {
  IosPointerContact({
    required this.pointer,
    required this.downLocal,
    required this.downGlobal,
    required this.downTime,
  })  : lastLocal = downLocal,
        lastGlobal = downGlobal;

  final int pointer;
  final Offset downLocal;
  final Offset downGlobal;
  final Duration downTime;
  Offset lastLocal;
  Offset lastGlobal;
  double maxTravel = 0.0;
  bool isDown = true;
  Duration? upTime;

  void update(Offset local, Offset global) {
    lastLocal = local;
    lastGlobal = global;
    final travel = (local - downLocal).distance;
    if (travel > maxTravel) maxTravel = travel;
  }
}

typedef IosGestureAllowed = bool Function(Offset local, Offset global);

/// Consumer of high level canvas gestures.
abstract class IosCanvasGestureTarget {
  bool get isTwoFingerPinchActive => false;

  void onTap(Offset local, Offset global, Duration timeStamp, {int? pointer});

  void onPanStart(Offset local, Offset global);

  void onPanUpdate(Offset local, Offset global, Offset delta);

  void onPanEnd(Offset local, Offset global);

  void onPanCancel(Offset local, Offset global);

  bool onLongPressStart(Offset local, Offset global);

  void onLongPressUpdate(Offset local, Offset global, Offset delta);

  void onLongPressEnd(Offset local, Offset global);

  void onLongPressCancel(Offset local, Offset global);

  bool onRightClick(Offset local, Offset global);

  bool onLongPressRightClick(Offset local, Offset global, {int? pointer});

  void onMultiFingerDown();

  void onTwoFingerStart(Offset focalLocal, Offset focalGlobal,
      {Offset? firstLocal, Offset? secondLocal});

  void onTwoFingerUpdate(
      Offset focalLocal, Offset focalGlobal, Offset delta, double scale,
      {Offset? firstLocal, Offset? secondLocal});

  void onTwoFingerResume(Offset focalLocal,
      {required Offset firstLocal, required Offset secondLocal});

  void onPinchHandoffPanUpdate(Offset delta);

  void onTwoFingerEnd({bool allowSnapBack = true});

  void onThreeFingerStart(Offset focalLocal, Offset focalGlobal);

  void onThreeFingerUpdate(Offset focalLocal, Offset focalGlobal, Offset delta);

  void onThreeFingerEnd();

  void onHapticLongPress();

  void onHapticSelectionClick();
}

/// Single touchscreen recognizer for the iOS canvas.
///
/// Side effects are buffered until the gesture arena calls [acceptGesture] so
/// a losing recognizer never emits pan/long-press/multi-finger/tap/right-click
/// actions. End/cancel callbacks are only delivered for starts that were
/// actually dispatched.
class IosCanvasGestureRecognizer extends OneSequenceGestureRecognizer {
  IosCanvasGestureRecognizer({
    required IosCanvasGestureTarget target,
    IosGestureAllowed? isAllowed,
    IosGestureAllowed? isTwoFingerAllowed,
    Object? Function()? transformSignature,
    Object? Function()? viewportSignature,
    bool Function()? isTouchMode,
    bool Function(PointerEvent event)? shouldIgnorePointer,
    VoidCallback? onPointerCancel,
    VoidCallback? onArenaRejected,
    void Function(int pointer)? onLongPressRightClickCancel,
    VoidCallback? onPointerReleased,
    super.debugOwner,
  })  : _target = target,
        _onPointerCancel = onPointerCancel,
        _onArenaRejected = onArenaRejected,
        _onLongPressRightClickCancel = onLongPressRightClickCancel,
        _onPointerReleased = onPointerReleased,
        super(
          supportedDevices: const <PointerDeviceKind>{PointerDeviceKind.touch},
        ) {
    _shouldIgnorePointer = shouldIgnorePointer;
    _gatedTarget = _IosGatedGestureTarget(this);
    machine = IosCanvasGestureStateMachine(
      target: _gatedTarget,
      isAllowed: isAllowed,
      isTwoFingerAllowed: isTwoFingerAllowed,
      transformSignature: transformSignature,
      viewportSignature: viewportSignature,
      isTouchMode: isTouchMode,
      onLongPressTimer: _scheduleLongPress,
      onRightClickTimer: _scheduleRightClickExpiry,
    );
  }

  final IosCanvasGestureTarget _target;
  final VoidCallback? _onPointerCancel;
  final VoidCallback? _onArenaRejected;
  final void Function(int pointer)? _onLongPressRightClickCancel;
  final VoidCallback? _onPointerReleased;
  late final _IosGatedGestureTarget _gatedTarget;
  late final IosCanvasGestureStateMachine machine;
  bool Function(PointerEvent event)? _shouldIgnorePointer;
  final List<void Function()> _pendingCallbacks = <void Function()>[];
  final Set<int> _acceptedPointers = <int>{};
  final Set<int> _sequencePointers = <int>{};
  final Set<int> _routedPointers = <int>{};
  Timer? _longPressTimer;
  Timer? _rightClickTimer;
  bool _bufferingDuringPointerDown = false;
  bool _twoFingerDispatched = false;
  bool _threeFingerDispatched = false;
  bool _disposed = false;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_shouldIgnorePointer?.call(event) ?? false) return;
    super.addAllowedPointer(event);
    _routedPointers.add(event.pointer);
    final firstPointer = machine.contactCount == 0;
    if (firstPointer) {
      _sequencePointers.clear();
      _acceptedPointers.clear();
    }
    _sequencePointers.add(event.pointer);
    if (!firstPointer) {
      _bufferingDuringPointerDown = true;
    }
    machine.pointerDown(
        event.pointer, event.localPosition, event.position, event.timeStamp);
    _bufferingDuringPointerDown = false;
    if (_pendingCallbacks.isNotEmpty || machine.wantsArena) {
      _ensureArenaAccepted();
    }
  }

  @override
  void handleEvent(PointerEvent event) {
    if (_disposed) return;
    if (event is PointerMoveEvent) {
      machine.pointerMove(
          event.pointer, event.localPosition, event.position, event.timeStamp);
      _afterMachineEvent();
    } else if (event is PointerUpEvent) {
      if (machine.state == IosCanvasGestureState.twoPending &&
          machine.rightClickCommitted) {
        _ensureArenaAccepted();
      }
      if (machine.state == IosCanvasGestureState.twoMotion &&
          !_allRequiredPointersAccepted()) {
        _ensureArenaAccepted();
        if (!_allRequiredPointersAccepted()) {
          _acceptedPointers.remove(event.pointer);
          _sequencePointers.remove(event.pointer);
          _pendingCallbacks.clear();
          _gatedTarget.cancelPendingStarts();
          resolvePointer(event.pointer, GestureDisposition.rejected);
          machine.onArenaRejected(event.pointer);
          if (machine.contactCount == 0) {
            _onArenaRejected?.call();
            _onPointerReleased?.call();
          }
          _stopTracking(event.pointer);
          _maybeResetArenaState();
          return;
        }
      }
      machine.pointerUp(
          event.pointer, event.localPosition, event.position, event.timeStamp);
      if (machine.state == IosCanvasGestureState.pinchHandoffPan) {
        _acceptedPointers.remove(event.pointer);
        _sequencePointers.remove(event.pointer);
        if (_pendingCallbacks.isNotEmpty) {
          _pendingCallbacks.clear();
          _gatedTarget.cancelPendingStarts();
        }
      }
      _afterMachineEvent();
      if (machine.contactCount == 0) {
        _onPointerReleased?.call();
      }
      _stopTracking(event.pointer);
      _maybeResetArenaState();
    } else if (event is PointerCancelEvent) {
      if (!machine.hasContact(event.pointer) && machine.isPinchHandoffSequence) {
        _stopTracking(event.pointer);
        _maybeResetArenaState();
        return;
      }
      final hadContact = machine.hasContact(event.pointer);
      _onLongPressRightClickCancel?.call(event.pointer);
      _acceptedPointers.remove(event.pointer);
      _sequencePointers.remove(event.pointer);
      _pendingCallbacks.clear();
      _gatedTarget.cancelPendingStarts();
      machine.pointerCancel(
          event.pointer, event.localPosition, event.position, event.timeStamp);
      if (hadContact && machine.contactCount == 0) {
        _onPointerCancel?.call();
        _onPointerReleased?.call();
      }
      _stopTracking(event.pointer);
      resolvePointer(event.pointer, GestureDisposition.rejected);
      _maybeResetArenaState();
    }
  }

  @override
  void acceptGesture(int pointer) {
    if (_disposed) return;
    _acceptedPointers.add(pointer);
    _flushPendingIfReady();
    _maybeResetArenaState();
  }

  @override
  void rejectGesture(int pointer) {
    if (_disposed) return;
    if (!machine.hasContact(pointer) && machine.isPinchHandoffSequence) {
      _stopTracking(pointer);
      _maybeResetArenaState();
      return;
    }
    final hadContact = machine.hasContact(pointer);
    if (!hadContact) {
      _acceptedPointers.remove(pointer);
      _sequencePointers.remove(pointer);
      _stopTracking(pointer);
      _maybeResetArenaState();
      return;
    }
    _onLongPressRightClickCancel?.call(pointer);
    _acceptedPointers.remove(pointer);
    _sequencePointers.remove(pointer);
    resolvePointer(pointer, GestureDisposition.rejected);
    _pendingCallbacks.clear();
    _gatedTarget.cancelPendingStarts();
    machine.onArenaRejected(pointer);
    if (machine.contactCount == 0) {
      _onArenaRejected?.call();
      _onPointerReleased?.call();
    }
    _stopTracking(pointer);
    _maybeResetArenaState();
  }

  /// Cancels a touch pointer that was later identified as a duplicate of a
  /// physical mouse click that arrived first.
  void revokePointer(int pointer) {
    if (_disposed) return;
    if (!machine.hasContact(pointer) && machine.isPinchHandoffSequence) {
      _stopTracking(pointer);
      return;
    }
    _onLongPressRightClickCancel?.call(pointer);
    if (!machine.hasContact(pointer)) return;
    _acceptedPointers.remove(pointer);
    _sequencePointers.remove(pointer);
    machine.revokeContact(pointer);
    _stopTracking(pointer);
    resolvePointer(pointer, GestureDisposition.rejected);
    _pendingCallbacks.clear();
    _gatedTarget.cancelPendingStarts();
    if (machine.contactCount == 0) {
      _onPointerReleased?.call();
    }
    _maybeResetArenaState();
  }

  /// Aborts an in-flight pinch handoff when the canvas viewport or lock
  /// changes, discarding queued callbacks before draining active contacts.
  void abortTwoFingerForCanvasChange() {
    if (_disposed) return;
    if (!machine.isPinchHandoffSequence) return;
    _pendingCallbacks.clear();
    _gatedTarget.cancelPendingStarts();
    machine.abortTwoFingerForCanvasChange();
    _maybeResetArenaState();
  }

  /// Drops all in-flight state when the session, round, permission or input
  /// mode changed. Pending side effects must never fire afterwards.
  void resetForInvalidation() {
    if (_disposed) return;
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _rightClickTimer?.cancel();
    _rightClickTimer = null;
    machine.abortTwoFingerForCanvasChange();
    machine.reset();
    _pendingCallbacks.clear();
    _acceptedPointers.clear();
    _sequencePointers.clear();
    _twoFingerDispatched = false;
    _threeFingerDispatched = false;
    _gatedTarget.cancelPendingStarts();
    resolve(GestureDisposition.rejected);
    for (final pointer in List<int>.of(_routedPointers)) {
      _stopTracking(pointer);
    }
    _routedPointers.clear();
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'iOS canvas gesture';

  void _ensureArenaAccepted() {
    if (_allRequiredPointersAccepted()) return;
    resolve(GestureDisposition.accepted);
  }

  void _afterMachineEvent() {
    if (_bufferingDuringPointerDown) return;
    if (_pendingCallbacks.isNotEmpty) {
      _ensureArenaAccepted();
    }
    _maybeResetArenaState();
  }

  void _maybeResetArenaState() {
    if (machine.state == IosCanvasGestureState.idle &&
        machine.contactCount == 0 &&
        _pendingCallbacks.isEmpty) {
      _acceptedPointers.clear();
      _sequencePointers.clear();
      _twoFingerDispatched = false;
      _threeFingerDispatched = false;
      _gatedTarget.cancelPendingStarts();
    }
  }

  void _dispatch(VoidCallback callback) {
    if (_disposed) return;
    if (_bufferingDuringPointerDown || !_allRequiredPointersAccepted()) {
      _pendingCallbacks.add(callback);
    } else {
      callback();
    }
  }

  bool _allRequiredPointersAccepted() {
    if (_sequencePointers.isEmpty) return false;
    return _sequencePointers.every(_acceptedPointers.contains);
  }

  void _flushPendingIfReady() {
    if (!_allRequiredPointersAccepted()) return;
    if (machine.isPinchHandoffSequence && !machine.isPinchHandoffValid) {
      _pendingCallbacks.clear();
      _gatedTarget.cancelPendingStarts();
      machine.abortTwoFingerForCanvasChange();
      return;
    }
    final pending = List<void Function()>.of(_pendingCallbacks);
    _pendingCallbacks.clear();
    for (final callback in pending) {
      callback();
    }
  }

  void _stopTracking(int pointer) {
    _routedPointers.remove(pointer);
    stopTrackingPointer(pointer);
  }

  void _scheduleLongPress(Duration? delay) {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    if (_disposed || delay == null) return;
    _longPressTimer = Timer(delay, () {
      _longPressTimer = null;
      if (_disposed) return;
      if (machine.canStartLongPress) {
        _ensureArenaAccepted();
      }
      machine.handleLongPressTimeout();
      _afterMachineEvent();
    });
  }

  void _scheduleRightClickExpiry(Duration? delay) {
    _rightClickTimer?.cancel();
    _rightClickTimer = null;
    if (_disposed || delay == null) return;
    _rightClickTimer = Timer(delay, () {
      _rightClickTimer = null;
      if (_disposed) return;
      machine.handleRightClickTimeout();
      _afterMachineEvent();
    });
  }

  @override
  void dispose() {
    if (_disposed) return;
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _rightClickTimer?.cancel();
    _rightClickTimer = null;
    machine.dispose();
    _disposed = true;
    _pendingCallbacks.clear();
    _acceptedPointers.clear();
    _sequencePointers.clear();
    _routedPointers.clear();
    super.dispose();
  }
}

class _IosGatedGestureTarget implements IosCanvasGestureTarget {
  _IosGatedGestureTarget(this._recognizer);

  final IosCanvasGestureRecognizer _recognizer;
  bool _twoFingerStartCancelled = false;
  bool _threeFingerStartCancelled = false;

  IosCanvasGestureTarget get _target => _recognizer._target;

  @override
  bool get isTwoFingerPinchActive =>
      _recognizer._twoFingerDispatched && _target.isTwoFingerPinchActive;

  void cancelPendingStarts() {
    _twoFingerStartCancelled = true;
    _threeFingerStartCancelled = true;
  }

  @override
  void onTap(Offset local, Offset global, Duration timeStamp, {int? pointer}) {
    _recognizer._dispatch(
        () => _target.onTap(local, global, timeStamp, pointer: pointer));
  }

  @override
  void onPanStart(Offset local, Offset global) {
    _recognizer._dispatch(() => _target.onPanStart(local, global));
  }

  @override
  void onPanUpdate(Offset local, Offset global, Offset delta) {
    _recognizer._dispatch(() => _target.onPanUpdate(local, global, delta));
  }

  @override
  void onPanEnd(Offset local, Offset global) {
    _target.onPanEnd(local, global);
  }

  @override
  void onPanCancel(Offset local, Offset global) {
    _target.onPanCancel(local, global);
  }

  @override
  bool onLongPressStart(Offset local, Offset global) {
    if (!_recognizer._allRequiredPointersAccepted()) {
      _recognizer._dispatch(() => _target.onLongPressStart(local, global));
      return true;
    }
    return _target.onLongPressStart(local, global);
  }

  @override
  void onLongPressUpdate(Offset local, Offset global, Offset delta) {
    _recognizer
        ._dispatch(() => _target.onLongPressUpdate(local, global, delta));
  }

  @override
  void onLongPressEnd(Offset local, Offset global) {
    _target.onLongPressEnd(local, global);
  }

  @override
  void onLongPressCancel(Offset local, Offset global) {
    _target.onLongPressCancel(local, global);
  }

  @override
  bool onRightClick(Offset local, Offset global) {
    if (!_recognizer._allRequiredPointersAccepted()) {
      _recognizer._dispatch(() {
        if (_target.onRightClick(local, global)) {
          _recognizer._dispatch(_target.onHapticSelectionClick);
        }
      });
      return false;
    }
    return _target.onRightClick(local, global);
  }

  @override
  bool onLongPressRightClick(Offset local, Offset global, {int? pointer}) {
    if (!_recognizer._allRequiredPointersAccepted()) {
      _recognizer._dispatch(() => _target
          .onLongPressRightClick(local, global, pointer: pointer));
      return false;
    }
    return _target.onLongPressRightClick(local, global, pointer: pointer);
  }

  @override
  void onMultiFingerDown() {
    _target.onMultiFingerDown();
  }

  @override
  void onTwoFingerStart(Offset focalLocal, Offset focalGlobal,
      {Offset? firstLocal, Offset? secondLocal}) {
    _twoFingerStartCancelled = false;
    _recognizer._dispatch(() {
      if (_twoFingerStartCancelled) return;
      _recognizer._twoFingerDispatched = true;
      _target.onTwoFingerStart(focalLocal, focalGlobal,
          firstLocal: firstLocal, secondLocal: secondLocal);
    });
  }

  @override
  void onTwoFingerUpdate(
      Offset focalLocal, Offset focalGlobal, Offset delta, double scale,
      {Offset? firstLocal, Offset? secondLocal}) {
    _recognizer._dispatch(() {
      if (!_recognizer._twoFingerDispatched) return;
      _target.onTwoFingerUpdate(focalLocal, focalGlobal, delta, scale,
          firstLocal: firstLocal, secondLocal: secondLocal);
    });
  }

  @override
  void onTwoFingerResume(Offset focalLocal,
      {required Offset firstLocal, required Offset secondLocal}) {
    _recognizer._dispatch(() {
      if (!_recognizer._twoFingerDispatched) return;
      _target.onTwoFingerResume(focalLocal,
          firstLocal: firstLocal, secondLocal: secondLocal);
    });
  }

  @override
  void onPinchHandoffPanUpdate(Offset delta) {
    _recognizer._dispatch(() {
      if (!_recognizer._twoFingerDispatched) return;
      _target.onPinchHandoffPanUpdate(delta);
    });
  }

  @override
  void onTwoFingerEnd({bool allowSnapBack = true}) {
    if (!_recognizer._twoFingerDispatched) {
      _twoFingerStartCancelled = true;
      return;
    }
    _recognizer._twoFingerDispatched = false;
    _recognizer._pendingCallbacks.clear();
    _target.onTwoFingerEnd(allowSnapBack: allowSnapBack);
  }

  @override
  void onThreeFingerStart(Offset focalLocal, Offset focalGlobal) {
    _threeFingerStartCancelled = false;
    _recognizer._dispatch(() {
      if (_threeFingerStartCancelled) return;
      _recognizer._threeFingerDispatched = true;
      _target.onThreeFingerStart(focalLocal, focalGlobal);
    });
  }

  @override
  void onThreeFingerUpdate(
      Offset focalLocal, Offset focalGlobal, Offset delta) {
    _recognizer._dispatch(() {
      if (!_recognizer._threeFingerDispatched) return;
      _target.onThreeFingerUpdate(focalLocal, focalGlobal, delta);
    });
  }

  @override
  void onThreeFingerEnd() {
    if (!_recognizer._threeFingerDispatched) {
      _threeFingerStartCancelled = true;
      return;
    }
    _recognizer._threeFingerDispatched = false;
    _target.onThreeFingerEnd();
  }

  @override
  void onHapticLongPress() {
    _recognizer._dispatch(_target.onHapticLongPress);
  }

  @override
  void onHapticSelectionClick() {
    _recognizer._dispatch(_target.onHapticSelectionClick);
  }
}
