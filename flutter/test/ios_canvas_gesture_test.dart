import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/common/widgets/ios_canvas_gesture_recognizer.dart';
import 'package:flutter_hbb/common/widgets/remote_input.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse_widgets.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/utils/ios_mouse_touch_dedup.dart';
import 'package:uuid/uuid.dart';

class RecordedGestureEvent {
  RecordedGestureEvent(
    this.type, {
    this.local,
    this.global,
    this.delta,
    this.scale,
    this.timeStamp,
    this.allowSnapBack,
    this.firstLocal,
    this.secondLocal,
  });

  final String type;
  final Offset? local;
  final Offset? global;
  final Offset? delta;
  final double? scale;
  final Duration? timeStamp;
  final bool? allowSnapBack;
  final Offset? firstLocal;
  final Offset? secondLocal;

  @override
  String toString() =>
      '$type(local=$local, global=$global, delta=$delta, scale=$scale, allowSnapBack=$allowSnapBack)';
}

class RecordingTarget implements IosCanvasGestureTarget {
  final List<RecordedGestureEvent> events = <RecordedGestureEvent>[];
  bool acceptLongPress = true;
  bool acceptRightClick = true;
  bool acceptLongPressRightClick = true;
  bool twoFingerPinchActive = false;

  @override
  bool get isTwoFingerPinchActive => twoFingerPinchActive;

  List<RecordedGestureEvent> ofType(String type) =>
      events.where((e) => e.type == type).toList();

  @override
  void onTap(Offset local, Offset global, Duration timeStamp,
      {int? pointer}) {
    events.add(RecordedGestureEvent('tap',
        local: local, global: global, timeStamp: timeStamp));
  }

  @override
  void onPanStart(Offset local, Offset global) {
    events.add(RecordedGestureEvent('panStart', local: local, global: global));
  }

  @override
  void onPanUpdate(Offset local, Offset global, Offset delta) {
    events.add(RecordedGestureEvent('panUpdate',
        local: local, global: global, delta: delta));
  }

  @override
  void onPanEnd(Offset local, Offset global) {
    events.add(RecordedGestureEvent('panEnd', local: local, global: global));
  }

  @override
  void onPanCancel(Offset local, Offset global) {
    events.add(RecordedGestureEvent('panCancel', local: local, global: global));
  }

  @override
  bool onLongPressStart(Offset local, Offset global) {
    events.add(
        RecordedGestureEvent('longPressStart', local: local, global: global));
    return acceptLongPress;
  }

  @override
  void onLongPressUpdate(Offset local, Offset global, Offset delta) {
    events.add(RecordedGestureEvent('longPressUpdate',
        local: local, global: global, delta: delta));
  }

  @override
  void onLongPressEnd(Offset local, Offset global) {
    events.add(
        RecordedGestureEvent('longPressEnd', local: local, global: global));
  }

  @override
  void onLongPressCancel(Offset local, Offset global) {
    events.add(
        RecordedGestureEvent('longPressCancel', local: local, global: global));
  }

  @override
  bool onRightClick(Offset local, Offset global) {
    events
        .add(RecordedGestureEvent('rightClick', local: local, global: global));
    return acceptRightClick;
  }

  @override
  bool onLongPressRightClick(Offset local, Offset global, {int? pointer}) {
    events.add(RecordedGestureEvent('longPressRightClick',
        local: local, global: global));
    return acceptLongPressRightClick;
  }

  @override
  void onMultiFingerDown() {
    events.add(RecordedGestureEvent('multiFingerDown'));
  }

  @override
  void onTwoFingerStart(Offset focalLocal, Offset focalGlobal,
      {Offset? firstLocal, Offset? secondLocal}) {
    events.add(RecordedGestureEvent('twoFingerStart',
        local: focalLocal,
        global: focalGlobal,
        firstLocal: firstLocal,
        secondLocal: secondLocal));
  }

  @override
  void onTwoFingerUpdate(
      Offset focalLocal, Offset focalGlobal, Offset delta, double scale,
      {Offset? firstLocal, Offset? secondLocal}) {
    events.add(RecordedGestureEvent('twoFingerUpdate',
        local: focalLocal,
        global: focalGlobal,
        delta: delta,
        scale: scale,
        firstLocal: firstLocal,
        secondLocal: secondLocal));
  }

  @override
  void onTwoFingerResume(Offset focalLocal,
      {required Offset firstLocal, required Offset secondLocal}) {
    events.add(RecordedGestureEvent('twoFingerResume',
        local: focalLocal,
        firstLocal: firstLocal,
        secondLocal: secondLocal));
  }

  @override
  void onPinchHandoffPanUpdate(Offset delta) {
    events.add(RecordedGestureEvent('pinchHandoffPanUpdate', delta: delta));
  }

  @override
  void onTwoFingerEnd({bool allowSnapBack = true}) {
    events.add(RecordedGestureEvent('twoFingerEnd',
        allowSnapBack: allowSnapBack));
  }

  @override
  void onThreeFingerStart(Offset focalLocal, Offset focalGlobal) {
    events.add(RecordedGestureEvent('threeFingerStart',
        local: focalLocal, global: focalGlobal));
  }

  @override
  void onThreeFingerUpdate(
      Offset focalLocal, Offset focalGlobal, Offset delta) {
    events.add(RecordedGestureEvent('threeFingerUpdate',
        local: focalLocal, global: focalGlobal, delta: delta));
  }

  @override
  void onThreeFingerEnd() {
    events.add(RecordedGestureEvent('threeFingerEnd'));
  }

  @override
  void onHapticLongPress() {
    events.add(RecordedGestureEvent('hapticLongPress'));
  }

  @override
  void onHapticSelectionClick() {
    events.add(RecordedGestureEvent('hapticSelection'));
  }
}

class _LongPressExecutorTarget extends RecordingTarget {
  _LongPressExecutorTarget(this.executor);

  final IosCanvasGestureExecutor executor;

  @override
  bool onLongPressRightClick(Offset local, Offset global, {int? pointer}) {
    return executor.onLongPressRightClick(
      local,
      global,
      pointer: pointer,
      onActionDone: () {},
    );
  }
}

class MachineHarness {
  MachineHarness({
    IosGestureAllowed? isAllowed,
    IosGestureAllowed? isTwoFingerAllowed,
    Object? Function()? viewportSignature,
    bool touchMode = false,
  }) {
    machine = IosCanvasGestureStateMachine(
      target: target,
      isAllowed: isAllowed,
      isTwoFingerAllowed: isTwoFingerAllowed,
      transformSignature: () => transform,
      viewportSignature: viewportSignature,
      isTouchMode: () => touchMode,
      onLongPressTimer: (delay) => longPressDelays.add(delay),
      onRightClickTimer: (delay) => rightClickDelays.add(delay),
    );
  }

  final RecordingTarget target = RecordingTarget();
  late final IosCanvasGestureStateMachine machine;
  final List<Duration?> longPressDelays = <Duration?>[];
  final List<Duration?> rightClickDelays = <Duration?>[];
  Object transform = 'v1';

  void down(int pointer, Offset local, int ms, {Offset? global}) {
    machine.pointerDown(pointer, local, global ?? local + const Offset(0, 100),
        Duration(milliseconds: ms));
  }

  void move(int pointer, Offset local, int ms, {Offset? global}) {
    machine.pointerMove(pointer, local, global ?? local + const Offset(0, 100),
        Duration(milliseconds: ms));
  }

  void up(int pointer, Offset local, int ms, {Offset? global}) {
    machine.pointerUp(pointer, local, global ?? local + const Offset(0, 100),
        Duration(milliseconds: ms));
  }

  void cancel(int pointer, Offset local, int ms) {
    machine.pointerCancel(pointer, local, local + const Offset(0, 100),
        Duration(milliseconds: ms));
  }
}

class FakeBridge implements IosCanvasInputBridge {
  FakeBridge();

  IosInputRound round = const IosInputRound(
    sessionId: 'session-1',
    sessionGeneration: 1,
    iosReconnectEpoch: 0,
    rustConnectionRound: 1,
  );
  bool alive = true;
  bool ready = true;
  bool control = true;
  bool touch = true;
  bool relative = false;
  bool specialHold = false;
  bool Function(Offset local, Offset global)? blockedAt;
  bool Function(Offset local, Offset global)? occludedAt;
  Offset? Function(Offset local)? pixelFor;
  Object? transform = 'v1';

  final List<String> events = <String>[];
  final List<String> roundEvents = <String>[];
  Completer<void>? moveGate;
  Completer<void>? buttonGate;
  Completer<void>? afterDownGate;

  @override
  IosInputRound captureRound() => round;

  @override
  bool isRoundAlive(IosInputRound r) => alive && r == round;

  @override
  bool isSessionReady(IosInputRound r) => ready;

  @override
  bool get canControl => control;

  @override
  bool get touchMode => touch;

  @override
  bool get relativeMouseMode => relative;

  @override
  bool get specialHoldDragActive => specialHold;

  @override
  Object? get transformSignature => transform;

  @override
  bool isBlockedAt(Offset local, Offset global) =>
      blockedAt?.call(local, global) ?? false;

  @override
  bool isOccludedAt(Offset local, Offset global) =>
      occludedAt?.call(local, global) ?? false;

  @override
  Offset? remotePixelFor(Offset local) =>
      pixelFor != null ? pixelFor!(local) : local / 2.0;

  @override
  Offset? localForRemotePixel(Offset pixel) => pixel * 2.0;

  @override
  Future<void> ensureCursorVisible(IosInputRound r) async {
    if (!isRoundAlive(r)) return;
    events.add('ensureVisible');
  }

  @override
  Future<bool> moveTo(Offset local, Offset global, IosInputRound r) async {
    if (!isRoundAlive(r)) return false;
    final gate = moveGate;
    if (gate != null) await gate.future;
    if (!isRoundAlive(r)) return false;
    events.add(
        'move ${local.dx.toStringAsFixed(1)},${local.dy.toStringAsFixed(1)}');
    return true;
  }

  @override
  Future<bool> moveToRemotePixel(Offset pixel, IosInputRound r) async {
    if (!isRoundAlive(r)) return false;
    final gate = moveGate;
    if (gate != null) await gate.future;
    if (!isRoundAlive(r)) return false;
    events.add(
        'pixel ${pixel.dx.toStringAsFixed(0)},${pixel.dy.toStringAsFixed(0)}');
    return true;
  }

  @override
  Future<void> panUpdate(Offset delta, Offset local, Offset global,
      bool touchMode, IosInputRound r) async {
    if (!isRoundAlive(r)) return;
    events.add(
        'pan ${delta.dx.toStringAsFixed(1)},${delta.dy.toStringAsFixed(1)} touch=$touchMode');
  }

  @override
  Future<void> relativeMove(Offset delta, IosInputRound r) async {
    if (!isRoundAlive(r)) return;
    events.add(
        'relative ${delta.dx.toStringAsFixed(1)},${delta.dy.toStringAsFixed(1)}');
  }

  @override
  Future<void> sendButton(
      String type, IosCanvasButton button, IosInputRound r) async {
    if (!isRoundAlive(r)) return;
    if (type == 'down') {
      final gate = buttonGate;
      if (gate != null) await gate.future;
      if (!isRoundAlive(r)) return;
    }
    events.add('$type ${button.name}');
    roundEvents.add('$type ${button.name}@${r.rustConnectionRound}');
    if (type == 'down' && afterDownGate != null) {
      await afterDownGate!.future;
    }
  }
}

Duration ms(int value) => Duration(milliseconds: value);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('iOS canvas single-finger state machine', () {
    test('single tap fires immediately at pointer up', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      expect(h.machine.state, IosCanvasGestureState.singlePending);
      expect(h.target.events, isEmpty);
      expect(h.longPressDelays, [IosCanvasGestureConfig.longPressDelay]);

      h.up(1, const Offset(102, 101), 120);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('tap'), hasLength(1));
      expect(h.target.ofType('tap').single.local, const Offset(102, 101));
      expect(h.target.ofType('tap').single.timeStamp, ms(120));
      expect(h.longPressDelays.last, isNull);
    });

    test('tap duration and travel boundaries', () {
      // Exactly at both limits still taps.
      var h = MachineHarness();
      h.down(1, const Offset(0, 0), 0);
      h.move(1, const Offset(12, 0), 100);
      h.up(1, const Offset(12, 0), 350);
      expect(h.target.ofType('tap'), hasLength(1));

      // Over the duration limit.
      h = MachineHarness();
      h.down(1, const Offset(0, 0), 0);
      h.up(1, const Offset(0, 0), 351);
      expect(h.target.ofType('tap'), isEmpty);

      // Over the travel limit.
      h = MachineHarness();
      h.down(1, const Offset(0, 0), 0);
      h.move(1, const Offset(12.5, 0), 50);
      expect(h.machine.state, IosCanvasGestureState.singlePan);
      h.up(1, const Offset(12.5, 0), 100);
      expect(h.target.ofType('tap'), isEmpty);
    });

    test('exceeding slop switches to pan synchronously and cancels tap', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.move(1, const Offset(113, 100), 40);
      expect(h.machine.state, IosCanvasGestureState.singlePan);
      expect(h.target.ofType('panStart').single.local, const Offset(100, 100));
      expect(h.target.ofType('panUpdate').single.delta, const Offset(13, 0));
      expect(h.machine.tapEligible, isFalse);
      h.move(1, const Offset(120, 100), 60);
      expect(h.target.ofType('panUpdate').last.delta, const Offset(7, 0));
      h.up(1, const Offset(120, 100), 80);
      expect(h.target.ofType('panEnd'), hasLength(1));
      expect(h.target.ofType('tap'), isEmpty);
      expect(h.longPressDelays.last, isNull);
    });

    test('500ms stationary hold starts long press drag with haptic', () {
      final h = MachineHarness();
      h.down(1, const Offset(50, 60), 0);
      h.machine.handleLongPressTimeout();
      expect(h.machine.state, IosCanvasGestureState.longPressDrag);
      expect(
          h.target.ofType('longPressStart').single.local, const Offset(50, 60));
      expect(h.target.ofType('hapticLongPress'), hasLength(1));
      h.move(1, const Offset(54, 63), 560);
      expect(
          h.target.ofType('longPressUpdate').single.delta, const Offset(4, 3));
      h.up(1, const Offset(54, 63), 600);
      expect(h.target.ofType('longPressEnd'), hasLength(1));
      expect(h.target.ofType('tap'), isEmpty);
      expect(h.target.ofType('panStart'), isEmpty);
    });

    test('blocked long press does not start or tap', () {
      final h = MachineHarness(isAllowed: (_, __) => false);
      h.down(1, const Offset(50, 60), 0);
      expect(h.machine.state, IosCanvasGestureState.singlePending);
      expect(h.machine.tapEligible, isFalse);
      h.machine.handleLongPressTimeout();
      expect(h.target.events, isEmpty);
      h.up(1, const Offset(50, 60), 100);
      expect(h.target.events, isEmpty);
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('tap then press-and-hold uses the hold-drag delay', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.up(1, const Offset(100, 100), 80);
      expect(h.target.ofType('tap'), hasLength(1));

      h.down(1, const Offset(101, 100), 150);
      expect(h.longPressDelays.last, IosCanvasGestureConfig.holdDragDelay);
      expect(h.machine.state, IosCanvasGestureState.singlePending);
      h.machine.handleLongPressTimeout();
      expect(h.machine.state, IosCanvasGestureState.longPressDrag);
      h.move(1, const Offset(110, 100), 460);
      expect(h.target.ofType('longPressUpdate'), hasLength(1));
      h.up(1, const Offset(110, 100), 500);
      expect(h.target.ofType('longPressEnd'), hasLength(1));
      expect(h.target.ofType('tap'), hasLength(1));
    });

    test('touch mode stationary long press fires one anchored right click and drains',
        () {
      final h = MachineHarness(touchMode: true);
      h.down(1, const Offset(50, 60), 0);
      expect(h.target.events, isEmpty);
      h.machine.handleLongPressTimeout();
      expect(h.machine.state, IosCanvasGestureState.drain);
      final rightClick = h.target.ofType('longPressRightClick');
      expect(rightClick, hasLength(1));
      expect(rightClick.single.local, const Offset(50, 60));
      expect(rightClick.single.global, const Offset(50, 160));
      expect(h.target.ofType('longPressStart'), isEmpty);
      expect(h.target.ofType('hapticLongPress'), isEmpty);
      h.move(1, const Offset(90, 80), 550);
      h.down(2, const Offset(110, 80), 560);
      h.move(2, const Offset(110, 170), 580);
      h.up(2, const Offset(110, 170), 600);
      h.up(1, const Offset(90, 80), 620);
      expect(h.target.ofType('panStart'), isEmpty);
      expect(h.target.ofType('panUpdate'), isEmpty);
      expect(h.target.ofType('longPressUpdate'), isEmpty);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.target.ofType('twoFingerStart'), isEmpty);
      expect(h.target.ofType('threeFingerStart'), isEmpty);
      expect(h.target.ofType('longPressRightClick'), hasLength(1));
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('touch mode followsTap hold keeps left-button long press drag', () {
      final h = MachineHarness(touchMode: true);
      h.down(1, const Offset(100, 100), 0);
      h.up(1, const Offset(100, 100), 80);
      h.down(1, const Offset(101, 100), 150);
      expect(h.machine.state, IosCanvasGestureState.singlePending);
      h.machine.handleLongPressTimeout();
      expect(h.machine.state, IosCanvasGestureState.longPressDrag);
      expect(h.target.ofType('longPressStart'), hasLength(1));
      expect(h.target.ofType('longPressRightClick'), isEmpty);
      h.move(1, const Offset(105, 100), 460);
      expect(h.target.ofType('longPressUpdate'), hasLength(1));
      h.up(1, const Offset(105, 100), 500);
      expect(h.target.ofType('longPressEnd'), hasLength(1));
    });

    test('mouse pointer mode stationary long press keeps left drag', () {
      final h = MachineHarness(touchMode: false);
      h.down(1, const Offset(50, 60), 0);
      h.machine.handleLongPressTimeout();
      expect(h.machine.state, IosCanvasGestureState.longPressDrag);
      expect(h.target.ofType('longPressStart'), hasLength(1));
      expect(h.target.ofType('hapticLongPress'), hasLength(1));
      expect(h.target.ofType('longPressRightClick'), isEmpty);
    });

    test('blocked position keeps two fingers out of motion', () {
      final h = MachineHarness(isAllowed: (_, __) => false);
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      expect(h.machine.state, IosCanvasGestureState.drain);
      h.move(1, const Offset(100, 120), 60);
      h.move(2, const Offset(140, 120), 60);
      expect(h.target.ofType('twoFingerStart'), isEmpty);
      expect(h.target.ofType('twoFingerUpdate'), isEmpty);
      h.up(2, const Offset(140, 120), 90);
      h.up(1, const Offset(100, 120), 110);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.target.ofType('tap'), isEmpty);
    });

    test('disallowed position at up blocks the tap', () {
      var allowed = true;
      final h = MachineHarness(isAllowed: (_, __) => allowed);
      h.down(1, const Offset(10, 10), 0);
      allowed = false;
      h.up(1, const Offset(10, 10), 100);
      expect(h.target.ofType('tap'), isEmpty);
    });

    test('transform change between down and up cancels the tap', () {
      final h = MachineHarness();
      h.down(1, const Offset(10, 10), 0);
      h.transform = 'v2';
      h.up(1, const Offset(10, 10), 100);
      expect(h.target.ofType('tap'), isEmpty);
    });

    test('second finger cancels pending single tap and ends an active drag',
        () {
      var h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      // The second finger arrives too late for a right click, which makes the
      // two-finger gesture start in motion mode instead.
      h.down(2, const Offset(160, 100), 150);
      h.up(2, const Offset(160, 100), 190);
      h.up(1, const Offset(100, 100), 200);
      expect(h.target.ofType('tap'), isEmpty);
      expect(h.target.ofType('rightClick'), isEmpty);

      h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.move(1, const Offset(120, 100), 30);
      expect(h.machine.state, IosCanvasGestureState.singlePan);
      h.down(2, const Offset(140, 100), 50);
      expect(h.target.ofType('panCancel'), hasLength(1));
      expect(h.target.ofType('panEnd'), isEmpty);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
    });
  });

  group('iOS canvas two-finger right click state machine', () {
    test('second finger up then first finger up', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      expect(h.machine.state, IosCanvasGestureState.twoPending);
      expect(h.rightClickDelays.last, ms(200));

      h.up(2, const Offset(140, 100), 100);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.machine.frozenRightClickMidpoint, const Offset(120, 100));
      h.up(1, const Offset(100, 100), 150);
      expect(h.target.ofType('rightClick'), hasLength(1));
      expect(
          h.target.ofType('rightClick').single.local, const Offset(120, 100));
      expect(
          h.target.ofType('rightClick').single.global, const Offset(120, 200));
      expect(h.target.ofType('hapticSelection'), hasLength(1));
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('first finger up then second finger up uses latest midpoint', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.up(1, const Offset(100, 100), 100);
      h.up(2, const Offset(140, 100), 160);
      expect(h.target.ofType('rightClick'), hasLength(1));
      expect(
          h.target.ofType('rightClick').single.local, const Offset(120, 100));
      expect(h.target.ofType('hapticSelection'), hasLength(1));
    });

    test('frozen midpoint is taken at first up even if last finger moves', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.up(2, const Offset(140, 100), 100);
      expect(h.machine.frozenRightClickMidpoint, const Offset(120, 100));
      h.move(1, const Offset(105, 100), 130);
      h.up(1, const Offset(105, 100), 160);
      expect(
          h.target.ofType('rightClick').single.local, const Offset(120, 100));
    });

    test('small jitter within thresholds still right clicks', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.move(1, const Offset(104, 103), 70);
      h.move(2, const Offset(143, 102), 80);
      h.up(2, const Offset(143, 102), 110);
      h.up(1, const Offset(104, 103), 150);
      expect(h.target.ofType('rightClick'), hasLength(1));
      expect(h.target.ofType('rightClick').single.local,
          const Offset(123.5, 102.5));
      expect(h.target.ofType('panStart'), isEmpty);
      expect(h.target.ofType('twoFingerStart'), isEmpty);
    });

    test('third finger revokes right click immediately', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.down(3, const Offset(120, 130), 70);
      expect(h.machine.state, IosCanvasGestureState.threeMotion);
      expect(h.target.ofType('threeFingerStart'), hasLength(1));
      h.up(3, const Offset(120, 130), 100);
      h.up(2, const Offset(140, 100), 110);
      h.up(1, const Offset(100, 100), 120);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.target.ofType('hapticSelection'), isEmpty);
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('slop violation then return never becomes a right click', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.move(1, const Offset(111, 100), 70);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      expect(h.target.ofType('twoFingerStart'), hasLength(1));
      h.move(1, const Offset(100, 100), 90);
      h.up(2, const Offset(140, 100), 110);
      h.up(1, const Offset(100, 100), 130);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.target.ofType('tap'), isEmpty);
    });

    test('centroid drift and span change revoke right click', () {
      // Centroid drift > 6pt with both fingers moving together.
      var h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.move(1, const Offset(107, 100), 60);
      h.move(2, const Offset(147, 100), 70);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.up(2, const Offset(147, 100), 90);
      h.up(1, const Offset(107, 100), 100);
      expect(h.target.ofType('rightClick'), isEmpty);

      // Span change > 8pt without moving the centroid.
      h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.move(1, const Offset(95, 100), 60);
      h.move(2, const Offset(145, 100), 70);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.up(1, const Offset(95, 100), 90);
      h.up(2, const Offset(145, 100), 100);
      expect(h.target.ofType('rightClick'), isEmpty);
    });

    test('second finger too late is not a right click', () {
      var h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(130, 100), 101);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.up(2, const Offset(130, 100), 140);
      h.up(1, const Offset(100, 100), 150);
      expect(h.target.ofType('rightClick'), isEmpty);
    });

    test('wide finger separation is still a right click', () {
      // The 48pt initial-separation cap was not part of the spec.
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(200, 100), 30);
      expect(h.machine.state, IosCanvasGestureState.twoPending);
      h.up(2, const Offset(200, 100), 100);
      h.up(1, const Offset(100, 100), 150);
      expect(h.target.ofType('rightClick'), hasLength(1));
      expect(
          h.target.ofType('rightClick').single.local, const Offset(150, 100));
    });

    test('total duration over 250ms revokes right click', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.machine.handleRightClickTimeout();
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.up(2, const Offset(140, 100), 260);
      h.up(1, const Offset(100, 100), 270);
      expect(h.target.ofType('rightClick'), isEmpty);

      // Even without the timer firing, a late last up is rejected.
      final h2 = MachineHarness();
      h2.down(1, const Offset(100, 100), 0);
      h2.down(2, const Offset(140, 100), 50);
      h2.up(2, const Offset(140, 100), 100);
      h2.up(1, const Offset(100, 100), 260);
      expect(h2.target.ofType('rightClick'), isEmpty);
    });

    test('cancel and arena loss revoke right click', () {
      var h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.cancel(1, const Offset(100, 100), 70);
      h.up(2, const Offset(140, 100), 90);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.machine.state, IosCanvasGestureState.idle);

      h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.machine.onArenaRejected(1);
      expect(h.machine.state, IosCanvasGestureState.drain);
      h.up(2, const Offset(140, 100), 90);
      h.up(1, const Offset(100, 100), 100);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.target.ofType('tap'), isEmpty);
      expect(h.target.ofType('hapticSelection'), isEmpty);
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('drain after two-finger gesture does not allow a tap until all up',
        () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.move(1, const Offset(100, 120), 60);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.up(2, const Offset(140, 100), 80);
      expect(h.machine.state, IosCanvasGestureState.drain);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      h.up(1, const Offset(100, 120), 100);
      expect(h.target.ofType('tap'), isEmpty);
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('two consecutive rounds produce two right clicks and no left events',
        () {
      final h = MachineHarness();
      for (var round = 0; round < 2; round++) {
        final t = round * 1000;
        h.down(1, const Offset(100, 100), t);
        h.down(2, const Offset(140, 100), t + 40);
        h.up(2, const Offset(140, 100), t + 100);
        h.up(1, const Offset(100, 100), t + 150);
      }
      expect(h.target.ofType('rightClick'), hasLength(2));
      expect(h.target.ofType('hapticSelection'), hasLength(2));
      expect(h.target.ofType('tap'), isEmpty);
      expect(h.target.ofType('panStart'), isEmpty);
      expect(h.target.ofType('panEnd'), isEmpty);
      expect(h.target.ofType('longPressStart'), isEmpty);
      expect(h.target.ofType('twoFingerEnd'), isEmpty);
    });

    test('first finger up then remaining finger exceeds limits revokes', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 50);
      h.up(2, const Offset(140, 100), 80);
      h.move(1, const Offset(89, 100), 100);
      h.up(1, const Offset(89, 100), 120);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.target.ofType('hapticSelection'), isEmpty);
    });

    test('timeout keeps the second-finger baseline and emits pending motion',
        () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      expect(h.machine.state, IosCanvasGestureState.twoPending);
      // Slow pinch while still inside right-click jitter limits.
      h.move(1, const Offset(96, 100), 60);
      h.move(2, const Offset(144, 100), 80);
      h.machine.handleRightClickTimeout();
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      expect(h.target.ofType('twoFingerStart').single.local,
          const Offset(120, 100));

      // The displacement accumulated while pending is delivered on the first
      // update and measured against the baseline saved at second-finger-down.
      final first = h.target.ofType('twoFingerUpdate').single;
      expect(first.local, const Offset(120, 100));
      expect(first.delta, Offset.zero);
      expect(first.scale, closeTo(48.0 / 40.0, 0.001));

      h.move(1, const Offset(95, 100), 100);
      final second = h.target.ofType('twoFingerUpdate')[1];
      expect(second.local, const Offset(119.5, 100));
      expect(second.scale, closeTo(49.0 / 40.0, 0.001));
    });

    test('slow pinch across the 250ms timeout does not lose displacement', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(200, 100), 40);
      // 100pt baseline; stay under the 8pt span jitter limit before expiry.
      h.move(1, const Offset(97, 100), 120);
      h.move(2, const Offset(203, 100), 160);
      expect(h.machine.state, IosCanvasGestureState.twoPending);
      h.machine.handleRightClickTimeout();
      final update = h.target.ofType('twoFingerUpdate').single;
      // 106pt from the original 100pt baseline, not restarted at 106pt.
      expect(update.scale, closeTo(106.0 / 100.0, 0.001));
    });

    test('local two-finger motion ignores viewOnly and letterbox rejection',
        () {
      final h = MachineHarness(
        isAllowed: (_, __) => false,
        isTwoFingerAllowed: (_, __) => true,
      );
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      expect(h.target.ofType('twoFingerStart'), hasLength(1));
      h.move(1, const Offset(100, 110), 60);
      h.move(2, const Offset(140, 110), 80);
      expect(h.target.ofType('twoFingerUpdate'), isNotEmpty);
    });

    test('two to three fingers ends two fingers before starting three', () {
      var viewport = 'v1';
      final h = MachineHarness(viewportSignature: () => viewport);
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      h.move(1, const Offset(100, 112), 60);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);

      // Canvas zoom/pan changes the full transform but not the viewport.
      h.transform = 'v2';
      h.down(3, const Offset(180, 100), 100);
      expect(h.machine.state, IosCanvasGestureState.threeMotion);
      final events = h.target.events.map((e) => e.type).toList();
      final twoIndex = events.lastIndexOf('twoFingerEnd');
      final threeIndex = events.lastIndexOf('threeFingerStart');
      expect(twoIndex, isNonNegative);
      expect(threeIndex, greaterThan(twoIndex));
      final start = h.target.ofType('threeFingerStart').single;
      expect(start.local, const Offset(140, 104));
    });

    test('viewport change still aborts three-finger takeover cleanly', () {
      var viewport = 'v1';
      final h = MachineHarness(viewportSignature: () => viewport);
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      h.move(1, const Offset(100, 112), 60);
      viewport = 'rotated';
      h.down(3, const Offset(180, 100), 100);
      expect(h.machine.state, IosCanvasGestureState.drain);
      final events = h.target.events.map((e) => e.type).toList();
      expect(events.where((e) => e == 'twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('threeFingerStart'), isEmpty);
    });

    test('first finger up then new finger down is two fingers, not three', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      h.up(1, const Offset(100, 100), 80);
      expect(h.machine.rightClickCommitted, isTrue);

      h.down(3, const Offset(170, 100), 100);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      expect(h.target.ofType('threeFingerStart'), isEmpty);
      expect(h.target.ofType('twoFingerStart'), hasLength(1));
      expect(h.target.ofType('rightClick'), isEmpty);

      h.up(3, const Offset(170, 100), 140);
      h.up(2, const Offset(140, 100), 160);
      expect(h.target.ofType('rightClick'), isEmpty);
      expect(h.target.ofType('threeFingerEnd'), isEmpty);
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('second finger down immediately ends a click group', () {
      final h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      expect(h.target.ofType('multiFingerDown'), isEmpty);
      h.down(2, const Offset(140, 100), 40);
      expect(h.target.ofType('multiFingerDown'), hasLength(1));
    });

    test('isAllowed failure keeps two fingers out of twoMotion', () {
      final h = MachineHarness(isAllowed: (_, __) => false);
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      expect(h.machine.state, IosCanvasGestureState.drain);
      expect(h.target.ofType('twoFingerStart'), isEmpty);
      h.move(1, const Offset(100, 140), 60);
      expect(h.target.ofType('twoFingerUpdate'), isEmpty);
      h.up(2, const Offset(140, 100), 90);
      h.up(1, const Offset(100, 140), 110);
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('second finger, cancel and dispose use cancel, not normal end', () {
      var h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.move(1, const Offset(120, 100), 30);
      expect(h.machine.state, IosCanvasGestureState.singlePan);
      h.down(2, const Offset(140, 100), 50);
      expect(h.target.ofType('panCancel'), hasLength(1));
      expect(h.target.ofType('panEnd'), isEmpty);

      h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.move(1, const Offset(120, 100), 30);
      h.cancel(1, const Offset(120, 100), 50);
      expect(h.target.ofType('panCancel'), hasLength(1));
      expect(h.target.ofType('panEnd'), isEmpty);

      h = MachineHarness();
      h.down(1, const Offset(100, 100), 0);
      h.machine.handleLongPressTimeout();
      expect(h.machine.state, IosCanvasGestureState.longPressDrag);
      h.machine.dispose();
      expect(h.target.ofType('longPressCancel'), hasLength(1));
      expect(h.target.ofType('longPressEnd'), isEmpty);
      expect(h.target.ofType('twoFingerEnd'), isEmpty);
    });
  });

  group('iOS canvas pinch handoff state machine', () {
    MachineHarness pinchTwoMotion({bool pinchActive = true}) {
      final h = MachineHarness()
        ..target.twoFingerPinchActive = pinchActive;
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(200, 100), 150);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      return h;
    }

    test('both lift orders keep zero jump and exact survivor delta', () {
      var h = pinchTwoMotion();
      h.up(1, const Offset(10, 10), 200);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(h.machine.handoffPointerId, 2);
      expect(h.machine.isPinchHandoffSequence, isTrue);
      expect(h.target.ofType('twoFingerEnd'), isEmpty);
      expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty);
      h.move(2, const Offset(215, 130), 220);
      expect(h.target.ofType('pinchHandoffPanUpdate').single.delta,
          const Offset(15, 30));
      h.move(2, const Offset(210, 125), 240);
      expect(h.target.ofType('pinchHandoffPanUpdate')[1].delta,
          const Offset(-5, -5));
      h.up(2, const Offset(210, 125), 260);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
      expect(h.target.ofType('tap'), isEmpty);
      expect(h.target.ofType('panStart'), isEmpty);

      h = pinchTwoMotion();
      h.up(2, const Offset(300, 300), 200);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(h.machine.handoffPointerId, 1);
      expect(h.target.ofType('twoFingerEnd'), isEmpty);
      expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty);
      h.move(1, const Offset(95, 120), 220);
      expect(h.target.ofType('pinchHandoffPanUpdate').single.delta,
          const Offset(-5, 20));
      h.up(1, const Offset(95, 120), 240);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
    });

    test('only pinch enters handoff; other intents end two motion', () {
      for (final intent
          in <String>['pan', 'verticalScroll', 'horizontalScroll', 'pending']) {
        final h = pinchTwoMotion(pinchActive: false);
        h.move(1, const Offset(100, 110), 170);
        h.move(2, const Offset(200, 110), 180);
        expect(h.machine.state, IosCanvasGestureState.twoMotion,
            reason: intent);
        h.up(1, const Offset(100, 110), 200);
        expect(h.machine.state, IosCanvasGestureState.drain, reason: intent);
        expect(h.target.ofType('twoFingerEnd'), hasLength(1), reason: intent);
        expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isTrue,
            reason: intent);
        expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty,
            reason: intent);
        h.move(2, const Offset(220, 130), 220);
        expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty,
            reason: intent);
        h.up(2, const Offset(220, 130), 240);
        expect(h.machine.state, IosCanvasGestureState.idle, reason: intent);
      }
    });

    test('twoPending keeps right click behavior even if pinch flag is set', () {
      final h = MachineHarness()..target.twoFingerPinchActive = true;
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(200, 100), 40);
      expect(h.machine.state, IosCanvasGestureState.twoPending);
      h.up(1, const Offset(100, 100), 120);
      h.up(2, const Offset(200, 100), 180);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('rightClick'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd'), isEmpty);
      expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty);
    });

    test('pan upgrade to pinch enables handoff on lift', () {
      final h = pinchTwoMotion(pinchActive: false);
      h.move(1, const Offset(100, 110), 170);
      h.move(2, const Offset(200, 110), 180);
      h.target.twoFingerPinchActive = true;
      h.up(2, const Offset(250, 150), 200);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(h.machine.handoffPointerId, 1);
      expect(h.target.ofType('twoFingerEnd'), isEmpty);
      h.move(1, const Offset(120, 140), 220);
      expect(h.target.ofType('pinchHandoffPanUpdate').single.delta,
          const Offset(20, 30));
    });

    test('repeated 2-1-2-1-2 resumes with new baseline and zero landing jump',
        () {
      final h = pinchTwoMotion();
      final initialUpdates = h.target.ofType('twoFingerUpdate').length;
      h.up(1, const Offset(10, 10), 200);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      h.move(2, const Offset(210, 105), 220);
      expect(h.target.ofType('pinchHandoffPanUpdate').single.delta,
          const Offset(10, 5));

      h.down(3, const Offset(300, 200), 240);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      expect(h.machine.handoffPointerId, isNull);
      expect(h.target.ofType('twoFingerResume'), hasLength(1));
      final resume = h.target.ofType('twoFingerResume').single;
      expect(resume.local, const Offset(255, 152.5));
      expect(resume.firstLocal, const Offset(210, 105));
      expect(resume.secondLocal, const Offset(300, 200));
      expect(h.target.ofType('twoFingerUpdate').length, initialUpdates);
      expect(h.machine.isPinchHandoffSequence, isTrue);

      h.move(2, const Offset(220, 105), 260);
      final update = h.target.ofType('twoFingerUpdate').last;
      expect(update.delta, const Offset(5, 0));
      final baselineSpan =
          (const Offset(210, 105) - const Offset(300, 200)).distance;
      final newSpan =
          (const Offset(220, 105) - const Offset(300, 200)).distance;
      expect(update.scale, closeTo(newSpan / baselineSpan, 1e-9));

      h.target.twoFingerPinchActive = false;
      h.up(2, const Offset(220, 105), 280);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(h.machine.handoffPointerId, 3);
      expect(h.target.ofType('twoFingerEnd'), isEmpty);
      h.move(3, const Offset(310, 210), 300);
      expect(h.target.ofType('pinchHandoffPanUpdate').last.delta,
          const Offset(10, 10));

      h.down(1, const Offset(50, 50), 320);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      expect(h.target.ofType('twoFingerResume'), hasLength(2));
      final resume2 = h.target.ofType('twoFingerResume').last;
      expect(resume2.local, const Offset(180, 130));
      expect(resume2.firstLocal, const Offset(310, 210));
      expect(resume2.secondLocal, const Offset(50, 50));

      h.move(3, const Offset(320, 210), 340);
      expect(h.target.ofType('twoFingerUpdate').last.delta,
          const Offset(5, 0));

      h.up(3, const Offset(320, 210), 360);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(h.machine.handoffPointerId, 1);
      h.move(1, const Offset(60, 60), 380);
      expect(h.target.ofType('pinchHandoffPanUpdate').last.delta,
          const Offset(10, 10));
      h.up(1, const Offset(60, 60), 400);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
      expect(h.target.ofType('threeFingerStart'), isEmpty);
      expect(h.target.ofType('tap'), isEmpty);
    });

    test('resume with coincident landing points keeps unit scale', () {
      final h = pinchTwoMotion();
      h.up(1, const Offset(10, 10), 200);
      h.move(2, const Offset(210, 105), 220);
      h.down(3, const Offset(210, 105), 240);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      expect(h.target.ofType('twoFingerResume').single.local,
          const Offset(210, 105));
      expect(h.target.ofType('twoFingerUpdate'), isEmpty);

      h.move(3, const Offset(230, 105), 260);
      var update = h.target.ofType('twoFingerUpdate').single;
      expect(update.delta, const Offset(10, 0));
      expect(update.scale, 1.0);

      h.move(3, const Offset(260, 105), 280);
      update = h.target.ofType('twoFingerUpdate').last;
      expect(update.delta, const Offset(15, 0));
      expect(update.scale, 1.0);
    });

    test('third finger takeover ends handoff and starts three motion', () {
      final h = pinchTwoMotion();
      h.up(1, const Offset(10, 10), 200);
      h.down(3, const Offset(300, 200), 240);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.down(4, const Offset(400, 300), 260);
      expect(h.machine.state, IosCanvasGestureState.threeMotion);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      final three = h.target.ofType('threeFingerStart').single;
      expect(three.local, const Offset(300, 200));
      h.up(4, const Offset(400, 300), 280);
      expect(h.target.ofType('threeFingerEnd'), isNotEmpty);
      expect(h.machine.state, IosCanvasGestureState.drain);
      h.up(3, const Offset(300, 200), 300);
      h.up(2, const Offset(200, 100), 320);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
    });

    test('third finger disallowed drains without three motion', () {
      var threeAllowed = true;
      final h = MachineHarness(
        isAllowed: (_, __) => threeAllowed,
        isTwoFingerAllowed: (_, __) => true,
      )..target.twoFingerPinchActive = true;
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(200, 100), 150);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.up(1, const Offset(10, 10), 200);
      h.down(3, const Offset(300, 200), 220);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      threeAllowed = false;
      h.down(4, const Offset(400, 300), 240);
      expect(h.machine.state, IosCanvasGestureState.drain);
      expect(h.target.ofType('threeFingerStart'), isEmpty);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      h.up(4, const Offset(400, 300), 260);
      h.up(3, const Offset(300, 200), 270);
      h.up(2, const Offset(200, 100), 280);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
    });

    test('disallowed third finger keeps snap-back only for plain pan', () {
      var threeAllowed = true;
      final pan = MachineHarness(
        isAllowed: (_, __) => threeAllowed,
        isTwoFingerAllowed: (_, __) => true,
      );
      pan.down(1, const Offset(100, 100), 0);
      pan.down(2, const Offset(200, 100), 150);
      expect(pan.machine.state, IosCanvasGestureState.twoMotion);
      threeAllowed = false;
      pan.down(3, const Offset(300, 200), 220);
      expect(pan.machine.state, IosCanvasGestureState.drain);
      expect(pan.target.ofType('twoFingerEnd'), hasLength(1));
      expect(pan.target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
      expect(pan.machine.isPinchHandoffDraining, isFalse);

      final initialPinch = MachineHarness(
        isAllowed: (_, __) => threeAllowed,
        isTwoFingerAllowed: (_, __) => true,
      )..target.twoFingerPinchActive = true;
      initialPinch.down(1, const Offset(100, 100), 0);
      initialPinch.down(2, const Offset(200, 100), 150);
      initialPinch.down(3, const Offset(300, 200), 220);
      expect(initialPinch.machine.state, IosCanvasGestureState.drain);
      expect(initialPinch.target.ofType('twoFingerEnd'), hasLength(1));
      expect(initialPinch.target.ofType('twoFingerEnd').single.allowSnapBack,
          isFalse);
      expect(initialPinch.machine.isPinchHandoffDraining, isTrue);

      final handoff = MachineHarness(
        isAllowed: (_, __) => threeAllowed,
        isTwoFingerAllowed: (_, __) => true,
      )..target.twoFingerPinchActive = true;
      handoff.down(1, const Offset(100, 100), 0);
      handoff.down(2, const Offset(200, 100), 150);
      handoff.up(1, const Offset(10, 10), 200);
      handoff.down(3, const Offset(300, 200), 220);
      handoff.down(4, const Offset(400, 300), 240);
      expect(handoff.machine.state, IosCanvasGestureState.drain);
      expect(handoff.target.ofType('twoFingerEnd'), hasLength(1));
      expect(handoff.target.ofType('twoFingerEnd').single.allowSnapBack,
          isFalse);
      expect(handoff.machine.isPinchHandoffDraining, isTrue);
    });

    test('disallowed resume ends handoff with no snap-back and drains', () {
      var allowed = true;
      final h = MachineHarness(isTwoFingerAllowed: (_, __) => allowed)
        ..target.twoFingerPinchActive = true;
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(200, 100), 150);
      h.up(1, const Offset(10, 10), 200);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      allowed = false;
      h.down(3, const Offset(300, 200), 220);
      expect(h.machine.state, IosCanvasGestureState.drain);
      expect(h.target.ofType('twoFingerResume'), isEmpty);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      h.move(2, const Offset(210, 105), 240);
      expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty);
      h.up(3, const Offset(300, 200), 260);
      h.up(2, const Offset(200, 100), 280);
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
    });

    test('late cancel, revoke and reject on lifted pointer are ignored', () {
      for (final inject in <void Function(MachineHarness)>[
        (h) => h.cancel(1, const Offset(10, 10), 220),
        (h) => h.machine.revokeContact(1),
        (h) => h.machine.onArenaRejected(1),
      ]) {
        final h = pinchTwoMotion();
        h.up(1, const Offset(10, 10), 200);
        expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
        inject(h);
        expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
        expect(h.machine.handoffPointerId, 2);
        expect(h.machine.contactCount, 1);
        expect(h.target.ofType('twoFingerEnd'), isEmpty);
        h.move(2, const Offset(215, 130), 240);
        expect(h.target.ofType('pinchHandoffPanUpdate').single.delta,
            const Offset(15, 30));
        h.up(2, const Offset(215, 130), 260);
        expect(h.machine.state, IosCanvasGestureState.idle);
        expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      }
    });

    test('late reject of lifted pointer after resume does not disturb motion',
        () {
      for (final inject in <void Function(MachineHarness)>[
        (h) => h.cancel(1, const Offset(10, 10), 260),
        (h) => h.machine.revokeContact(1),
        (h) => h.machine.onArenaRejected(1),
      ]) {
        final h = pinchTwoMotion();
        h.up(1, const Offset(10, 10), 200);
        h.down(3, const Offset(300, 200), 220);
        expect(h.machine.state, IosCanvasGestureState.twoMotion);
        expect(h.target.ofType('twoFingerResume'), hasLength(1));
        inject(h);
        expect(h.machine.state, IosCanvasGestureState.twoMotion);
        expect(h.target.ofType('twoFingerEnd'), isEmpty);
        h.move(2, const Offset(210, 105), 280);
        expect(h.target.ofType('twoFingerUpdate'), isNotEmpty);
      }
    });

    test('cancelling or rejecting surviving pointer ends without snap-back', () {
      for (final inject in <void Function(MachineHarness)>[
        (h) => h.cancel(2, const Offset(200, 100), 220),
        (h) => h.machine.revokeContact(2),
        (h) => h.machine.onArenaRejected(2),
      ]) {
        final h = pinchTwoMotion();
        h.up(1, const Offset(10, 10), 200);
        inject(h);
        expect(h.machine.state, IosCanvasGestureState.idle);
        expect(h.machine.contactCount, 0);
        expect(h.target.ofType('twoFingerEnd'), hasLength(1));
        expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      }
    });

    test('cancelling or rejecting resumed finger drains with no snap-back', () {
      for (final inject in <void Function(MachineHarness)>[
        (h) => h.cancel(3, const Offset(300, 200), 240),
        (h) => h.machine.revokeContact(3),
        (h) => h.machine.onArenaRejected(3),
      ]) {
        final h = pinchTwoMotion();
        h.up(1, const Offset(10, 10), 200);
        h.down(3, const Offset(300, 200), 220);
        expect(h.machine.state, IosCanvasGestureState.twoMotion);
        inject(h);
        expect(h.machine.state, IosCanvasGestureState.drain);
        expect(h.machine.contactCount, 1);
        expect(h.target.ofType('twoFingerEnd'), hasLength(1));
        expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
        h.move(2, const Offset(220, 130), 260);
        expect(h.target.ofType('twoFingerUpdate'), isEmpty);
        h.up(2, const Offset(200, 100), 280);
        expect(h.machine.state, IosCanvasGestureState.idle);
        expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      }
    });

    test('reset clears handoff silently and next tap works', () {
      final h = pinchTwoMotion();
      h.up(1, const Offset(10, 10), 200);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      final before = h.target.events.length;
      h.machine.reset();
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.machine.contactCount, 0);
      expect(h.machine.handoffPointerId, isNull);
      expect(h.machine.isPinchHandoffSequence, isFalse);
      expect(h.target.events.length, before);

      h.down(9, const Offset(50, 50), 1000);
      h.up(9, const Offset(50, 50), 1050);
      expect(h.target.ofType('tap'), hasLength(1));
      expect(h.machine.state, IosCanvasGestureState.idle);
    });

    test('dispose emits allowSnapBack false for handoff but keeps plain motion',
        () {
      var h = pinchTwoMotion();
      h.up(1, const Offset(10, 10), 200);
      h.machine.dispose();
      expect(h.machine.state, IosCanvasGestureState.idle);
      expect(h.machine.contactCount, 0);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);

      h = pinchTwoMotion();
      h.up(1, const Offset(10, 10), 200);
      h.down(3, const Offset(300, 200), 220);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.machine.dispose();
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);

      h = pinchTwoMotion(pinchActive: false);
      h.machine.dispose();
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
    });

    test('abortTwoFingerForCanvasChange drains handoff and next tap works', () {
      final h = pinchTwoMotion();
      h.up(1, const Offset(10, 10), 200);
      h.machine.abortTwoFingerForCanvasChange();
      expect(h.machine.state, IosCanvasGestureState.drain);
      expect(h.machine.contactCount, 1);
      expect(h.machine.isPinchHandoffSequence, isFalse);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      h.move(2, const Offset(240, 140), 220);
      expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty);
      h.up(2, const Offset(240, 140), 240);
      expect(h.machine.state, IosCanvasGestureState.idle);
      h.down(9, const Offset(50, 50), 300);
      h.up(9, const Offset(50, 50), 350);
      expect(h.target.ofType('tap'), hasLength(1));

      final resumed = pinchTwoMotion();
      resumed.up(1, const Offset(10, 10), 200);
      resumed.down(3, const Offset(300, 200), 220);
      expect(resumed.machine.state, IosCanvasGestureState.twoMotion);
      resumed.machine.abortTwoFingerForCanvasChange();
      expect(resumed.machine.state, IosCanvasGestureState.drain);
      expect(resumed.machine.contactCount, 2);
      expect(resumed.target.ofType('twoFingerEnd'), hasLength(1));
      expect(
          resumed.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
    });

    test('viewport change during handoff uses no snap-back', () {
      var viewport = 'v1';
      final h = MachineHarness(viewportSignature: () => viewport)
        ..target.twoFingerPinchActive = true;
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(200, 100), 150);
      h.up(1, const Offset(10, 10), 200);
      expect(h.machine.state, IosCanvasGestureState.pinchHandoffPan);
      viewport = 'rotated';
      h.move(2, const Offset(210, 105), 220);
      expect(h.machine.state, IosCanvasGestureState.drain);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      expect(h.target.ofType('pinchHandoffPanUpdate'), isEmpty);
    });
  });

  group('iOS canvas click group and ordered sender', () {
    test('single tap sends anchored move then down/up', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(
          const Offset(10.4, 20.6), const Offset(10.4, 200.6), ms(100));
      await executor.idle;
      // remotePixelFor divides by 2 and is rounded to an integer pixel.
      expect(bridge.events, ['pixel 5,10', 'down left', 'up left']);
    });

    test('double and triple clicks reuse the first anchor', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(
          const Offset(10.4, 20.6), const Offset(10.4, 200.6), ms(100));
      executor.onTap(const Offset(12, 21), const Offset(12, 201), ms(200));
      executor.onTap(const Offset(9, 19), const Offset(9, 199), ms(300));
      await executor.idle;
      expect(executor.clickGroup!.count, 3);
      expect(bridge.events, [
        'pixel 5,10',
        'down left',
        'up left',
        'pixel 5,10',
        'down left',
        'up left',
        'pixel 5,10',
        'down left',
        'up left',
      ]);
    });

    test('far fast tap starts a new group with a new anchor', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      executor.onTap(const Offset(40, 20), const Offset(40, 200), ms(50));
      await executor.idle;
      expect(executor.clickGroup!.count, 1);
      expect(bridge.events, [
        'pixel 5,10',
        'down left',
        'up left',
        'pixel 20,10',
        'down left',
        'up left',
      ]);
    });

    test('click group ends after 300ms gap', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(301));
      await executor.idle;
      expect(executor.clickGroup!.count, 1);
    });

    test('fourth click is sent immediately without throttling', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      for (var i = 0; i < 4; i++) {
        executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(i * 40));
      }
      expect(executor.clickGroup!.count, 4);
      await executor.idle;
      expect(bridge.events.where((e) => e == 'down left'), hasLength(4));
      expect(bridge.events.where((e) => e == 'up left'), hasLength(4));
    });

    test('mouse mode clicks at the current cursor without moving', () async {
      final bridge = FakeBridge()..touch = false;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      executor.onTap(const Offset(12, 20), const Offset(12, 200), ms(100));
      await executor.idle;
      expect(executor.clickGroup!.count, 2);
      expect(executor.clickGroup!.firstRemotePixel, isNull);
      expect(bridge.events, [
        'down left',
        'up left',
        'down left',
        'up left',
      ]);
    });

    test('relative mouse mode only sends buttons', () async {
      final bridge = FakeBridge()..relative = true;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      await executor.idle;
      expect(bridge.events, ['down left', 'up left']);
    });

    test('transform change or physical input ends the click group', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      bridge.transform = 'v2';
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(50));
      await executor.idle;
      expect(executor.clickGroup!.count, 1);

      IosCanvasClickEpoch.invalidate();
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(100));
      await executor.idle;
      expect(executor.clickGroup!.count, 1);
    });

    test('blocked tap or right click does not enqueue input', () async {
      final bridge = FakeBridge()
        ..blockedAt = (local, global) => global.dy > 150;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      expect(executor.onRightClick(const Offset(10, 20), const Offset(10, 200)),
          isFalse);
      await executor.idle;
      expect(bridge.events, isEmpty);
    });

    test('pan serializes move -> down -> drag -> up exactly once', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      executor.onPanUpdate(
          const Offset(105, 102), const Offset(105, 202), const Offset(5, 2));
      executor.onPanEnd(const Offset(105, 102), const Offset(105, 202));
      // A stray duplicate end must not send another up.
      executor.onPanEnd(const Offset(105, 102), const Offset(105, 202));
      await executor.idle;
      expect(bridge.events, [
        'move 100.0,100.0',
        'down left',
        'pan 5.0,2.0 touch=true',
        'up left',
      ]);
      expect(executor.hasActiveDrag, isFalse);
    });

    test('quick release before await still releases once', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      executor.onPanEnd(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, [
        'move 100.0,100.0',
        'down left',
        'up left',
      ]);
    });

    test('touch-mode followsTap long press drag uses ButtonLease exactly once',
        () async {
      final bridge = FakeBridge()..touch = true;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      expect(
          executor.onLongPressStart(
              const Offset(50, 60), const Offset(50, 160)),
          isTrue);
      executor.onLongPressUpdate(
          const Offset(52, 61), const Offset(52, 161), const Offset(2, 1));
      executor.onLongPressEnd(const Offset(52, 61), const Offset(52, 161));
      await executor.idle;
      expect(bridge.events, [
        'move 50.0,60.0',
        'down left',
        'pan 2.0,1.0 touch=true',
        'up left',
      ]);
    });

    test('touch-mode long press right click sends one anchored move and buttons',
        () async {
      final bridge = FakeBridge()..touch = true;
      var haptics = 0;
      final executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );
      expect(
        executor.onLongPressRightClick(
            const Offset(10.4, 20.6), const Offset(10.4, 120.6)),
        isTrue,
      );
      await executor.idle;
      expect(bridge.events, ['pixel 5,10', 'down right', 'up right']);
      expect(haptics, 1);
    });

    test('long press right click rejects wrong mode, permissions and holds',
        () async {
      var bridge = FakeBridge();
      var haptics = 0;
      var executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );

      final rejectedBridges = <FakeBridge>[
        FakeBridge()..touch = false,
        FakeBridge()..relative = true,
        FakeBridge()..specialHold = true,
        FakeBridge()..control = false,
        FakeBridge()..ready = false,
        FakeBridge()..alive = false,
        FakeBridge()..blockedAt = ((_, __) => true),
        FakeBridge()..pixelFor = ((_) => null),
      ];
      for (final b in rejectedBridges) {
        var h = 0;
        final e = IosCanvasGestureExecutor(
          bridge: b,
          onHapticLongPress: () => h++,
        );
        expect(
          e.onLongPressRightClick(
              const Offset(10, 20), const Offset(10, 120)),
          isFalse,
        );
        await e.idle;
        expect(b.events, isEmpty);
        expect(h, 0);
      }

      bridge = FakeBridge()..moveGate = Completer<void>();
      executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );
      expect(
        executor.onLongPressRightClick(
            const Offset(10, 20), const Offset(10, 120)),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      bridge.transform = 'v2';
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events, ['pixel 5,10']);
      expect(haptics, 0);
    });

    test('long press right click rechecks after move await and round change',
        () async {
      var bridge = FakeBridge()..moveGate = Completer<void>();
      var haptics = 0;
      var executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );
      expect(
        executor.onLongPressRightClick(
            const Offset(10, 20), const Offset(10, 120)),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      bridge.control = false;
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(bridge.events.where((e) => e.startsWith('up')), isEmpty);
      expect(haptics, 0);

      bridge = FakeBridge()..moveGate = Completer<void>();
      executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );
      expect(
        executor.onLongPressRightClick(
            const Offset(10, 20), const Offset(10, 120)),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      bridge.round = const IosInputRound(
        sessionId: 'session-2',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(haptics, 0);
    });

    test('long press right click cancel blocks queued down but releases sent down',
        () async {
      var bridge = FakeBridge()..moveGate = Completer<void>();
      var haptics = 0;
      var executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );
      expect(
        executor.onLongPressRightClick(
            const Offset(10, 20), const Offset(10, 120)),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      executor.cancelPendingLongPressRightClicks();
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events, ['pixel 5,10']);
      expect(haptics, 0);

      bridge = FakeBridge()..buttonGate = Completer<void>();
      executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );
      expect(
        executor.onLongPressRightClick(
            const Offset(10, 20), const Offset(10, 120)),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      executor.cancelPendingLongPressRightClicks();
      bridge.buttonGate!.complete();
      await executor.idle;
      expect(bridge.events, ['pixel 5,10', 'down right', 'up right']);
      expect(haptics, 1);
    });

    test('viewOnly or keyboard permission change releases drag and blocks taps',
        () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left']);
      bridge.control = false;
      executor.onPanUpdate(
          const Offset(110, 100), const Offset(110, 200), const Offset(10, 0));
      executor.onPanUpdate(
          const Offset(120, 100), const Offset(120, 200), const Offset(10, 0));
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(500));
      await executor.idle;
      // The pending down is released once; no further moves or clicks.
      expect(bridge.events, ['move 100.0,100.0', 'down left', 'up left']);
    });

    test('stale round actions never leak into a new session', () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      // Session round changes before the queued action runs.
      bridge.round = const IosInputRound(
        sessionId: 'session-2',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      await executor.idle;
      expect(bridge.events, isEmpty);
    });

    test('down sent then session dies does not send up into the new session',
        () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left']);
      bridge.round = const IosInputRound(
        sessionId: 'session-2',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      executor.onPanEnd(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left']);
    });

    test('right click sends only buttons in touch, mouse and relative modes',
        () async {
      var pixelCalls = 0;
      for (final configure in <void Function(FakeBridge)>[
        (bridge) => bridge.touch = true,
        (bridge) => bridge.touch = false,
        (bridge) {
          bridge.touch = true;
          bridge.relative = true;
        },
      ]) {
        final bridge = FakeBridge()
          ..pixelFor = ((_) {
            pixelCalls++;
            throw StateError('right click must not map pixels');
          });
        configure(bridge);
        final executor = IosCanvasGestureExecutor(bridge: bridge);
        expect(
            executor.onRightClick(
                const Offset(120, 100), const Offset(120, 200)),
            isTrue);
        await executor.idle;
        expect(bridge.events, ['down right', 'up right']);
      }
      expect(pixelCalls, 0);
    });

    test('actions are strictly serialized, no interleaving across gestures',
        () async {
      final bridge = FakeBridge()..moveGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      executor.onTap(const Offset(12, 20), const Offset(12, 200), ms(100));
      executor.onRightClick(const Offset(120, 100), const Offset(120, 200));
      await Future<void>.delayed(Duration.zero);
      // The first action is still suspended in its move; nothing else ran.
      expect(bridge.events, isEmpty);
      bridge.moveGate!.complete();
      bridge.moveGate = null;
      await executor.idle;
      expect(bridge.events, [
        'pixel 5,10',
        'down left',
        'up left',
        'pixel 5,10',
        'down left',
        'up left',
        'down right',
        'up right',
      ]);
    });

    test('right-click blocked by viewOnly or not-ready session', () async {
      final bridge = FakeBridge()..control = false;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      expect(
          executor.onRightClick(const Offset(120, 100), const Offset(120, 200)),
          isFalse);
      bridge.control = true;
      bridge.ready = false;
      expect(
          executor.onRightClick(const Offset(120, 100), const Offset(120, 200)),
          isFalse);
      bridge.ready = true;
      bridge.touch = true;
      bridge.pixelFor = (_) => null;
      expect(
          executor.onRightClick(const Offset(120, 100), const Offset(120, 200)),
          isTrue);
      await executor.idle;
      expect(bridge.events, ['down right', 'up right']);
    });

    test('late revoke before down stops the drag from pressing', () async {
      final bridge = FakeBridge()..moveGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      executor.invalidate();
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(bridge.events.where((e) => e.startsWith('up')), isEmpty);
      expect(executor.hasActiveDrag, isFalse);
    });

    test('tap suspended in move never sends down after revoke', () async {
      final bridge = FakeBridge()..moveGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      await Future<void>.delayed(Duration.zero);
      expect(bridge.events, isEmpty);
      bridge.control = false;
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(bridge.events.where((e) => e.startsWith('up')), isEmpty);
    });

    test('invalidate during pending move cancels queued taps', () async {
      final bridge = FakeBridge()..moveGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      executor.onTap(const Offset(12, 20), const Offset(12, 200), ms(100));
      await Future<void>.delayed(Duration.zero);
      executor.invalidate();
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(bridge.events.where((e) => e.startsWith('up')), isEmpty);
    });

    test('right click queued behind FIFO re-validates before pressing',
        () async {
      final changes =
          <String, void Function(FakeBridge, IosCanvasGestureExecutor)>{
        'invalidate': (_, executor) => executor.invalidate(),
        'mode': (bridge, _) => bridge.touch = false,
        'transform': (bridge, _) => bridge.transform = 'v2',
        'round': (bridge, _) => bridge.round = const IosInputRound(
              sessionId: 'session-1',
              sessionGeneration: 2,
              iosReconnectEpoch: 1,
              rustConnectionRound: 2,
            ),
        'control': (bridge, _) => bridge.control = false,
        'blocked': (bridge, _) => bridge.blockedAt = (_, __) => true,
      };
      for (final entry in changes.entries) {
        final queue = IosInputSerialQueue();
        final gate = Completer<void>();
        queue.enqueue(() async {
          await gate.future;
        });
        final bridge = FakeBridge();
        var done = 0;
        final executor = IosCanvasGestureExecutor(bridge: bridge, queue: queue);
        expect(
          executor.onRightClick(
            const Offset(120, 100),
            const Offset(120, 200),
            onActionDone: () => done++,
          ),
          isTrue,
          reason: entry.key,
        );
        await Future<void>.delayed(Duration.zero);
        expect(bridge.events, isEmpty, reason: entry.key);
        expect(done, 0, reason: entry.key);
        entry.value(bridge, executor);
        gate.complete();
        await executor.idle;
        expect(bridge.events, isEmpty, reason: entry.key);
        expect(done, 1, reason: entry.key);
      }

      var bridge = FakeBridge()..buttonGate = Completer<void>();
      var executor = IosCanvasGestureExecutor(bridge: bridge);
      expect(
          executor.onRightClick(const Offset(120, 100), const Offset(120, 200)),
          isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(bridge.events, isEmpty);
      bridge.buttonGate!.complete();
      await executor.idle;
      expect(bridge.roundEvents, ['down right@1', 'up right@1']);

      bridge = FakeBridge()..afterDownGate = Completer<void>();
      executor = IosCanvasGestureExecutor(bridge: bridge);
      expect(
          executor.onRightClick(const Offset(120, 100), const Offset(120, 200)),
          isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(bridge.roundEvents, ['down right@1']);
      bridge.round = const IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      bridge.afterDownGate!.complete();
      await executor.idle;
      expect(bridge.roundEvents, ['down right@1']);
    });

    test('tap suspended in move never sends down after mode switch', () async {
      final bridge = FakeBridge()..moveGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      await Future<void>.delayed(Duration.zero);
      bridge.touch = false;
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(bridge.events.where((e) => e.startsWith('up')), isEmpty);
    });

    test('tap suspended in move never sends down after same-UUID round bump',
        () async {
      final bridge = FakeBridge()..moveGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      await Future<void>.delayed(Duration.zero);
      bridge.round = const IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events, isEmpty);
    });

    test('tap suspended in move never sends down after dispose', () async {
      final bridge = FakeBridge()..moveGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      await Future<void>.delayed(Duration.zero);
      executor.dispose();
      bridge.moveGate!.complete();
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(bridge.events.where((e) => e.startsWith('up')), isEmpty);
    });

    test('down sent then control revoked still releases the lease up',
        () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left']);

      bridge.control = false;
      executor.onPanEnd(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left', 'up left']);
      expect(executor.hasActiveDrag, isFalse);
    });

    test('down sent then canvas occluded still releases the lease up',
        () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left']);

      bridge.blockedAt = (_, __) => true;
      executor.onPanUpdate(
          const Offset(110, 100), const Offset(110, 200), const Offset(10, 0));
      executor.onPanEnd(const Offset(110, 100), const Offset(110, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left', 'up left']);
    });

    test('down sent then same-UUID round bump never sends up into new round',
        () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left']);
      expect(bridge.roundEvents, ['down left@1']);

      bridge.round = const IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      executor.onPanEnd(const Offset(100, 100), const Offset(100, 200));
      await executor.idle;
      expect(bridge.events, ['move 100.0,100.0', 'down left']);
      expect(bridge.roundEvents, ['down left@1']);
    });

    test('mouse-mode plain pan moves cursor and never presses left', () async {
      final bridge = FakeBridge()..touch = false;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      executor.onPanUpdate(
          const Offset(105, 100), const Offset(105, 200), const Offset(5, 0));
      executor.onPanEnd(const Offset(105, 100), const Offset(105, 200));
      await executor.idle;
      expect(bridge.events, ['ensureVisible', 'pan 5.0,0.0 touch=false']);
    });

    test('mouse-mode long press keeps hold-drag left button semantics',
        () async {
      final bridge = FakeBridge()..touch = false;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      expect(
          executor.onLongPressStart(
              const Offset(50, 60), const Offset(50, 160)),
          isTrue);
      executor.onLongPressUpdate(
          const Offset(52, 61), const Offset(52, 161), const Offset(2, 1));
      executor.onLongPressEnd(const Offset(52, 61), const Offset(52, 161));
      await executor.idle;
      expect(bridge.events, [
        'down left',
        'pan 2.0,1.0 touch=false',
        'up left',
      ]);
    });

    test('floating special hold suppresses canvas button events', () async {
      final bridge = FakeBridge()
        ..touch = false
        ..specialHold = true;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(100, 100), const Offset(100, 200));
      executor.onPanUpdate(
          const Offset(105, 100), const Offset(105, 200), const Offset(5, 0));
      executor.onPanEnd(const Offset(105, 100), const Offset(105, 200));
      await executor.idle;
      expect(bridge.events, ['pan 5.0,0.0 touch=false']);
    });

    test('repeated tap re-validates the locked anchor before pressing',
        () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(0));
      await executor.idle;
      expect(bridge.events, ['pixel 5,10', 'down left', 'up left']);

      // The anchor pixel maps back to global (10, 200); cover that point while
      // keeping the finger position itself uncovered.
      bridge.blockedAt = (local, global) => global.dx == 10 && global.dy == 200;
      executor.onTap(const Offset(12, 20), const Offset(12, 200), ms(100));
      await executor.idle;
      expect(bridge.events, ['pixel 5,10', 'down left', 'up left']);
    });

    test('clamped tap pixels use the half-open display range', () {
      const display = Rect.fromLTWH(0, 0, 1280, 720);
      const visible = Rect.fromLTWH(0, 0, 1280, 720);
      expect(
          clampIosRemotePixelToRect(
              const Offset(1279.6, 719.9), display, visible),
          const Offset(1279, 719));
      expect(
          clampIosRemotePixelToRect(const Offset(1280, 720), display, visible),
          const Offset(1279, 719));
      expect(
          clampIosRemotePixelToRect(const Offset(-0.5, -0.5), display, visible),
          const Offset(0, 0));
    });

    test('fractional display and visible bounds share integer pixel intersection',
        () {
      const display = Rect.fromLTWH(0, 0, 1280, 720);
      const visible = Rect.fromLTWH(0.5, 0.5, 100.2, 50.2);
      final bounds = iosRemotePixelBounds(display, visible);
      expect(bounds, isNotNull);
      expect(bounds!.left, 1);
      expect(bounds.top, 1);
      // Visible right/bottom edges are 100.7 / 50.7, so pixels 100 and 50
      // are partially visible and must stay reachable.
      expect(bounds.right, 100);
      expect(bounds.bottom, 50);
      expect(
          clampIosRemotePixelToRect(
              const Offset(0.4, 0.4), display, visible),
          const Offset(1, 1));
      expect(
          clampIosRemotePixelToRect(
              const Offset(200, 200), display, visible),
          const Offset(100, 50));
      expect(
          iosRemotePixelBounds(
              const Rect.fromLTWH(0, 0, 1280, 720),
              const Rect.fromLTWH(10, 10, 0, 20)),
          isNull);
    });

    test(
        'long press right click rechecks occlusion with the final integer pixel',
        () async {
      final bridge = FakeBridge()
        ..touch = true
        ..pixelFor = ((_) => const Offset(1279, 719))
        ..blockedAt = (local, global) =>
            global.dx == 2558 && global.dy == 1618;
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      expect(
          executor.onLongPressRightClick(
              const Offset(10, 20), const Offset(10, 200)),
          isTrue);
      await executor.idle;
      expect(bridge.events, isEmpty);
    });

    test('lifted touch tap is cancelled when physical down confirms duplicate',
        () async {
      final bridge = FakeBridge();
      final queue = IosInputSerialQueue();
      final executor = IosCanvasGestureExecutor(bridge: bridge, queue: queue);
      final dedup = IosMouseTouchDedup();
      final physicalDownGate = Completer<void>();

      // Synthesized touch down is forwarded first.
      dedup.recordForwardedTouchDown(
        pointer: 5,
        position: const Offset(40, 40),
        timeStamp: ms(200),
      );

      // The physical mouse down is queued first and waits for its FFI send.
      queue.enqueue(() async {
        await physicalDownGate.future;
        final touch = dedup.matchTouchForMouseDown(
            position: const Offset(40, 40), timeStamp: ms(210));
        if (touch != null) {
          executor.cancelQueuedClickForPointer(touch);
        }
      });

      // The synthesized touch lifts while the physical down is still pending,
      // queueing the touch tap behind it.
      dedup.releaseTouch(5);
      executor.onTap(const Offset(40, 40), const Offset(40, 140), ms(220),
          pointer: 5);

      physicalDownGate.complete();
      await queue.idle;

      expect(bridge.events.where((e) => e.startsWith('down')), isEmpty);
      expect(bridge.events.where((e) => e.startsWith('up')), isEmpty);
    });

    test(
        'single touch tap waits outside the send queue and mouse-first '
        'confirmation cancels it before any cursor move', () async {
      expect(
        IosCanvasGestureConfig.touchTapDedupWindow,
        const Duration(milliseconds: 40),
      );
      final queue = IosInputSerialQueue();
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(
        bridge: bridge,
        queue: queue,
        touchTapDedupWindow: const Duration(seconds: 5),
      );
      final dedup = IosMouseTouchDedup();
      dedup.recordForwardedTouchDown(
        pointer: 5,
        position: const Offset(40, 40),
        timeStamp: ms(200),
      );

      executor.onTap(
        const Offset(40, 40),
        const Offset(40, 140),
        ms(220),
        pointer: 5,
      );
      final queueOrder = <String>[];
      queue.enqueue(() async {
        queueOrder.add('probe');
      });
      await queue.idle;
      expect(queueOrder, ['probe']);
      expect(bridge.events, isEmpty);

      final touch = dedup.matchTouchForMouseDown(
        position: const Offset(40, 40),
        timeStamp: ms(230),
      );
      expect(touch, 5);
      executor.cancelQueuedClickForPointer(touch!);
      await executor.idle.timeout(const Duration(milliseconds: 100));
      expect(bridge.events, isEmpty);
    });

    test('second and third touch taps commit immediately at the first anchor',
        () async {
      final bridge = FakeBridge();
      final executor = IosCanvasGestureExecutor(
        bridge: bridge,
        touchTapDedupWindow: const Duration(seconds: 5),
      );
      executor.onTap(const Offset(10, 20), const Offset(10, 200), ms(100),
          pointer: 1);
      executor.onTap(const Offset(12, 21), const Offset(12, 201), ms(110),
          pointer: 2);
      executor.onTap(const Offset(9, 19), const Offset(9, 199), ms(120),
          pointer: 3);

      await executor.idle.timeout(const Duration(milliseconds: 100));
      expect(executor.clickGroup!.count, 3);
      expect(bridge.events, [
        'pixel 5,10',
        'down left',
        'up left',
        'pixel 5,10',
        'down left',
        'up left',
        'pixel 5,10',
        'down left',
        'up left',
      ]);
    });

    test('invalidate and dispose cancel delayed touch taps', () async {
      final invalidatedBridge = FakeBridge();
      final invalidated = IosCanvasGestureExecutor(
        bridge: invalidatedBridge,
        touchTapDedupWindow: const Duration(seconds: 5),
      );
      invalidated.onTap(
        const Offset(10, 20),
        const Offset(10, 200),
        ms(0),
        pointer: 1,
      );
      invalidated.invalidate();
      await invalidated.idle.timeout(const Duration(milliseconds: 100));
      expect(invalidatedBridge.events, isEmpty);

      final disposedBridge = FakeBridge();
      final disposed = IosCanvasGestureExecutor(
        bridge: disposedBridge,
        touchTapDedupWindow: const Duration(seconds: 5),
      );
      disposed.onTap(
        const Offset(10, 20),
        const Offset(10, 200),
        ms(0),
        pointer: 2,
      );
      disposed.dispose();
      await disposed.idle.timeout(const Duration(milliseconds: 100));
      expect(disposedBridge.events, isEmpty);
    });
  });

  group('iOS physical mouse planning', () {
    test('hover A, touch tap B, press at A commits A before down', () async {
      const a = Offset(30, 40);
      const b = Offset(300, 400);
      // A touch tap moved the remote cursor to B while the physical pointer
      // still hovered at A.
      var remoteCursor = b;
      Offset? pressedAt;
      final sent = <String>[];
      final steps = planIosMouseDownSteps(
        position: a,
        relativeMouseMode: false,
        previousButtons: 0,
        buttons: kPrimaryMouseButton,
      );
      final ok = await runIosMouseSteps(
        steps,
        isRoundAlive: () => true,
        send: (step) async {
          if (step.kind == IosMouseStepKind.move) {
            remoteCursor = step.position!;
            sent.add('move');
          } else if (step.kind == IosMouseStepKind.down) {
            pressedAt = remoteCursor;
            sent.add('down ${step.button}');
          }
          return true;
        },
      );
      expect(ok, isTrue);
      expect(sent, ['move', 'down left']);
      expect(pressedAt, a);
    });

    test('non-canvas pointer move never presses a new button but can release',
        () {
      final pressedSteps = planIosMouseMoveSteps(
        position: const Offset(10, 10),
        relativeMouseMode: false,
        previousButtons: kPrimaryMouseButton,
        buttons: kPrimaryMouseButton | kSecondaryMouseButton,
        canvasStarted: false,
        isCommitted: (button) => button == 'left',
      );
      expect(pressedSteps.where((s) => s.kind == IosMouseStepKind.down),
          isEmpty);

      final releasedSteps = planIosMouseMoveSteps(
        position: const Offset(10, 10),
        relativeMouseMode: false,
        previousButtons: kPrimaryMouseButton | kSecondaryMouseButton,
        buttons: kPrimaryMouseButton,
        canvasStarted: false,
        isCommitted: (button) => button == 'right',
      );
      expect(releasedSteps.map((s) => s.kind),
          [IosMouseStepKind.move, IosMouseStepKind.up]);
      expect(releasedSteps.last.button, 'right');
    });

    test('relative move reports second-button changes per bit', () {
      final pressedSteps = planIosMouseMoveSteps(
        position: const Offset(10, 10),
        relativeMouseMode: true,
        previousButtons: kPrimaryMouseButton,
        buttons: kPrimaryMouseButton | kSecondaryMouseButton,
        canvasStarted: true,
        isCommitted: (button) => button == 'left',
      );
      expect(pressedSteps.map((s) => s.kind), [IosMouseStepKind.down]);
      expect(pressedSteps.single.button, 'right');

      final releasedSteps = planIosMouseMoveSteps(
        position: const Offset(10, 10),
        relativeMouseMode: true,
        previousButtons: kPrimaryMouseButton | kSecondaryMouseButton,
        buttons: kPrimaryMouseButton,
        canvasStarted: true,
        isCommitted: (button) => button == 'right',
      );
      expect(releasedSteps.map((s) => s.kind), [IosMouseStepKind.up]);
      expect(releasedSteps.single.button, 'right');
    });

    test(
        'relative second button keeps the canvas-started snapshot across a '
        'synchronous pointer unregister', () async {
      final queue = IosInputSerialQueue();
      final gate = Completer<void>();
      final startedPointers = <int>{7};
      final canvasStarted = startedPointers.contains(7);
      List<IosMouseStep>? steps;

      queue.enqueue(() async {
        await gate.future;
        steps = planIosMouseMoveSteps(
          position: const Offset(10, 20),
          relativeMouseMode: true,
          previousButtons: kPrimaryMouseButton,
          buttons: kPrimaryMouseButton | kSecondaryMouseButton,
          canvasStarted: canvasStarted,
          isCommitted: (button) => button == 'left',
        );
      });
      startedPointers.remove(7);
      gate.complete();
      await queue.idle;

      expect(steps!.map((step) => step.kind), [IosMouseStepKind.down]);
      expect(steps!.single.button, 'right');
    });

    test(
        'viewport change during move drops late down for down and '
        'canvas-started move paths', () async {
      final batches = <List<IosMouseStep>>[
        planIosMouseDownSteps(
          position: const Offset(10, 20),
          relativeMouseMode: false,
          previousButtons: 0,
          buttons: kPrimaryMouseButton,
        ),
        planIosMouseMoveSteps(
          position: const Offset(10, 20),
          relativeMouseMode: false,
          previousButtons: 0,
          buttons: kPrimaryMouseButton,
          canvasStarted: true,
          isCommitted: (_) => false,
        ),
      ];
      for (final steps in batches) {
        var viewportSignature = 'landscape';
        final sent = <String>[];
        final ok = await runIosMouseSteps(
          steps,
          isRoundAlive: () => true,
          canSendDown: () => viewportSignature == 'landscape',
          send: (step) async {
            if (step.kind == IosMouseStepKind.move) {
              await Future<void>.delayed(Duration.zero);
              viewportSignature = 'portrait';
              return true;
            }
            sent.add('${step.kind.name} ${step.button}');
            return true;
          },
        );
        expect(ok, isFalse);
        expect(sent.where((event) => event.startsWith('down')), isEmpty);
      }
    });

    test('committed down still keeps its paired up after viewport change',
        () async {
      var canSendDown = true;
      final sent = <String>[];
      final steps = <IosMouseStep>[
        const IosMouseStep.button(
            IosMouseStepKind.down, kPrimaryMouseButton),
        const IosMouseStep.button(IosMouseStepKind.up, kPrimaryMouseButton),
      ];
      final ok = await runIosMouseSteps(
        steps,
        isRoundAlive: () => true,
        canSendDown: () => canSendDown,
        send: (step) async {
          sent.add('${step.kind.name} ${step.button}');
          return true;
        },
        onSent: (step) {
          if (step.kind == IosMouseStepKind.down) canSendDown = false;
        },
      );
      expect(ok, isTrue);
      expect(sent, ['down left', 'up left']);
    });

    test('move failure still releases a committed button and blocks new downs',
        () async {
      final steps = planIosMouseMoveSteps(
        position: const Offset(-10, 20),
        relativeMouseMode: false,
        previousButtons: kPrimaryMouseButton,
        buttons: kSecondaryMouseButton,
        canvasStarted: true,
        isCommitted: (button) => button == 'left',
      );
      final sent = <String>[];
      final ok = await runIosMouseSteps(
        steps,
        isRoundAlive: () => true,
        send: (step) async {
          if (step.kind == IosMouseStepKind.move) return false;
          sent.add('${step.kind.name} ${step.button}');
          return true;
        },
      );

      expect(ok, isFalse);
      expect(sent, ['up left']);
    });

    test('snap-back shift during move aborts the stale down', () async {
      final ffi = _IosCanvasTestFFI();
      ffi.ffiModel
          .debugSetDisplayRect(const Rect.fromLTWH(0, 0, 1920, 1080));
      final cursor = ffi.cursorModel;
      final canvas = ffi.canvasModel;
      canvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      canvas.update(0, 0, 0.1);
      canvas.panIos(24, 0, allowOverscroll: true);
      expect(canvas.x, closeTo(24, 1e-6));
      final viewportSignature = canvas.iosViewportSignature;

      const position = Offset(100, 100);
      final movePixel = cursor.getIosTapPixel(position);
      expect(movePixel, isNotNull);

      // Snap-back moves the canvas while the queued move is awaited.
      canvas.panIos(12 - canvas.x, 0, allowOverscroll: true);
      expect(canvas.x, closeTo(12, 1e-6));
      expect(canvas.iosViewportSignature, viewportSignature);
      final currentPixel = cursor.getIosTapPixel(position);
      expect(currentPixel, isNotNull);
      expect(currentPixel, isNot(movePixel));

      expect(
        iosMouseDownStillTargetsMovePixel(
          cursorModel: cursor,
          position: position,
          movePixel: movePixel,
        ),
        isFalse,
      );

      final steps = planIosMouseMoveSteps(
        position: position,
        relativeMouseMode: false,
        previousButtons: 0,
        buttons: kPrimaryMouseButton,
        canvasStarted: true,
        isCommitted: (_) => false,
      );
      final sent = <String>[];
      final ok = await runIosMouseSteps(
        steps,
        isRoundAlive: () => true,
        canSendDown: () => iosMouseDownStillTargetsMovePixel(
          cursorModel: cursor,
          position: position,
          movePixel: movePixel,
        ),
        send: (step) async {
          if (step.kind == IosMouseStepKind.move) {
            sent.add('move');
            return true;
          }
          sent.add('${step.kind.name} ${step.button}');
          return true;
        },
      );
      expect(ok, isFalse);
      expect(sent, ['move']);
    });

    test('overscroll gap move releases committed left and suppresses right',
        () async {
      final ffi = _IosCanvasTestFFI();
      ffi.ffiModel
          .debugSetDisplayRect(const Rect.fromLTWH(0, 0, 1920, 1080));
      final cursor = ffi.cursorModel;
      final canvas = ffi.canvasModel;
      canvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      canvas.update(0, 0, 0.1);
      canvas.panIos(24, 0, allowOverscroll: true);
      const gapPosition = Offset(10, 100);
      expect(cursor.getIosTapPixel(gapPosition), isNull);

      final steps = planIosMouseMoveSteps(
        position: gapPosition,
        relativeMouseMode: false,
        previousButtons: kPrimaryMouseButton,
        buttons: kSecondaryMouseButton,
        canvasStarted: true,
        isCommitted: (button) => button == 'left',
      );
      expect(steps.map((step) => step.kind), [
        IosMouseStepKind.move,
        IosMouseStepKind.up,
        IosMouseStepKind.down,
      ]);
      expect(steps[1].button, 'left');
      expect(steps[2].button, 'right');

      final sent = <String>[];
      final ok = await runIosMouseSteps(
        steps,
        isRoundAlive: () => true,
        canSendDown: () => iosMouseDownStillTargetsMovePixel(
          cursorModel: cursor,
          position: gapPosition,
          movePixel: cursor.getIosTapPixel(gapPosition),
        ),
        send: (step) async {
          if (step.kind == IosMouseStepKind.move) {
            // The half-open hit check rejects moves in the overscroll gap.
            return cursor.getIosTapPixel(gapPosition) != null;
          }
          sent.add('${step.kind.name} ${step.button}');
          return true;
        },
      );
      expect(ok, isFalse);
      expect(sent, ['up left']);
    });
  });

  group('iOS canvas snap-back interactions', () {
    testWidgets('deduplicated Magic Mouse touch does not freeze snap-back',
        (tester) async {
      final ffi = _IosCanvasTestFFI();
      final canvas = _overscrolledIosCanvas(ffi);
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => true,
        disableAnimations: () => false,
        viewportSignature: () => canvas.iosViewportSignature,
      );
      addTearDown(controller.dispose);
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(controller.isAnimating, isTrue);
      final runningX = canvas.x;
      expect(runningX, greaterThan(0));

      var duplicate = true;
      final recognizer = IosCanvasGestureRecognizer(
        target: RecordingTarget(),
        isAllowed: (_, __) => true,
        shouldIgnorePointer: (event) => iosCanvasTouchPointerIgnored(
          duplicate: duplicate,
          pauseSnapBack: controller.pauseForNewTouch,
        ),
        onPointerReleased: controller.settleAfterPointerRelease,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<
                    IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));

      // A deduplicated touch is dropped before it can pause snap-back.
      final duplicateTouch = await tester.startGesture(
        const Offset(100, 100),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      expect(controller.isPaused, isFalse);
      await tester.pump(const Duration(milliseconds: 80));
      expect(canvas.x, lessThan(runningX));
      await duplicateTouch.up();
      await tester.pump();

      // A genuine touch pauses snap-back and resumes it on release.
      duplicate = false;
      final genuineTouch = await tester.startGesture(
        const Offset(120, 120),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      expect(controller.isPaused, isTrue);
      final pausedX = canvas.x;
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(pausedX, 1e-6));
      await genuineTouch.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);
      recognizer.dispose();
    });

    testWidgets('two-finger right click holds snap-back token until done',
        (tester) async {
      final ffi = _IosCanvasTestFFI();
      final canvas = _overscrolledIosCanvas(ffi);
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => true,
        disableAnimations: () => false,
        viewportSignature: () => canvas.iosViewportSignature,
      );
      addTearDown(controller.dispose);
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      controller.pauseForNewTouch();
      final pausedX = canvas.x;
      expect(controller.isPaused, isTrue);

      final bridge = FakeBridge()..buttonGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);

      final token = controller.noteTapDispatched();
      expect(
        executor.onRightClick(
          const Offset(120, 100),
          const Offset(120, 200),
          onActionDone:
              token == null ? null : () => controller.noteTapDone(token),
        ),
        isTrue,
      );
      controller.settleAfterPointerRelease();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(pausedX, 1e-6));
      expect(bridge.events, isEmpty);

      bridge.buttonGate!.complete();
      await tester.pump();
      await tester.idle();
      expect(bridge.events, ['down right', 'up right']);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);
    });

    testWidgets('cancelled two-finger right click releases snap-back token',
        (tester) async {
      final ffi = _IosCanvasTestFFI();
      final canvas = _overscrolledIosCanvas(ffi);
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => true,
        disableAnimations: () => false,
        viewportSignature: () => canvas.iosViewportSignature,
      );
      addTearDown(controller.dispose);
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      controller.pauseForNewTouch();
      final pausedX = canvas.x;

      final bridge = FakeBridge();
      final queue = IosInputSerialQueue();
      final gate = Completer<void>();
      queue.enqueue(() async {
        await gate.future;
      });
      final executor = IosCanvasGestureExecutor(bridge: bridge, queue: queue);
      final token = controller.noteTapDispatched();
      expect(
        executor.onRightClick(
          const Offset(120, 100),
          const Offset(120, 200),
          onActionDone:
              token == null ? null : () => controller.noteTapDone(token),
        ),
        isTrue,
      );
      controller.settleAfterPointerRelease();
      await tester.pump();
      expect(canvas.x, closeTo(pausedX, 1e-6));

      executor.invalidate();
      gate.complete();
      await tester.runAsync(() => executor.idle);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(
        bridge.events.where((event) =>
            event.startsWith('down') || event.startsWith('up')),
        isEmpty,
      );
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);
    });

    testWidgets(
        'rejected second right click keeps first wait token held until done',
        (tester) async {
      final ffi = _IosCanvasTestFFI();
      final canvas = _overscrolledIosCanvas(ffi);
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => true,
        disableAnimations: () => false,
        viewportSignature: () => canvas.iosViewportSignature,
      );
      addTearDown(controller.dispose);
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      controller.pauseForNewTouch();
      final pausedX = canvas.x;

      final bridge = FakeBridge()..buttonGate = Completer<void>();
      final executor = IosCanvasGestureExecutor(bridge: bridge);

      final tokenA = controller.noteTapDispatched();
      expect(tokenA, isNotNull);
      expect(
        executor.onRightClick(
          const Offset(120, 100),
          const Offset(120, 200),
          onActionDone:
              tokenA == null ? null : () => controller.noteTapDone(tokenA),
        ),
        isTrue,
      );
      controller.settleAfterPointerRelease();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(pausedX, 1e-6));

      // Right click B is rejected immediately while A is waiting to press.
      // B may only release its own wait token.
      bridge.blockedAt = (local, global) => local == const Offset(200, 300);
      final tokenB = controller.noteTapDispatched();
      expect(tokenB, isNotNull);
      expect(
        executor.onRightClick(
          const Offset(200, 300),
          const Offset(200, 400),
          onActionDone:
              tokenB == null ? null : () => controller.noteTapDone(tokenB),
        ),
        isFalse,
      );
      controller.settleAfterPointerRelease();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(pausedX, 1e-6));
      expect(controller.isPaused, isTrue);

      // A's transform signature is still valid, so it completes and only then
      // resumes snap-back.
      bridge.buttonGate!.complete();
      await tester.pump();
      await tester.idle();
      expect(bridge.events, ['down right', 'up right']);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);
    });
  });

  group('iOS legacy two-finger viewport abort', () {
    const roundA = IosInputRound(
      sessionId: 'session-1',
      sessionGeneration: 1,
      iosReconnectEpoch: 0,
      rustConnectionRound: 1,
    );
    const roundB = IosInputRound(
      sessionId: 'session-1',
      sessionGeneration: 2,
      iosReconnectEpoch: 1,
      rustConnectionRound: 2,
    );

    test('pure scroll emits no up on abort or later end', () {
      final state = IosLegacyTwoFingerGestureState();
      state.begin(viewportSignature: 'landscape', round: roundA);
      expect(iosLegacyTwoFingerViewportChanged(
          state.viewportSignature, 'portrait'), isTrue);

      expect(state.abortOnViewportChange(), isNull);
      expect(state.aborted, isTrue);
      // Subsequent updates and the scale end stay ignored even after the
      // connection switched rounds.
      expect(state.abortOnViewportChange(), isNull);
      state.end();
      expect(state.aborted, isTrue);
      state.reset();
      expect(state.aborted, isTrue);
      state.clearAborted();
      expect(state.aborted, isFalse);
    });

    test('prior mouse down releases the original round exactly once', () {
      final state = IosLegacyTwoFingerGestureState();
      state.begin(
        viewportSignature: 'landscape',
        round: roundA,
        hadMouseDown: true,
      );
      expect(state.hadMouseDown, isTrue);

      expect(state.abortOnViewportChange(), roundA);
      expect(state.hadMouseDown, isFalse);
      expect(state.aborted, isTrue);
      // Later updates, scale end or a reconnect never release again.
      expect(state.abortOnViewportChange(), isNull);
      state.end();
      expect(state.aborted, isTrue);

      // A fresh sequence starts clean after all fingers lift.
      state.reset();
      expect(state.aborted, isTrue);
      state.begin(viewportSignature: 'portrait', round: roundB);
      expect(state.aborted, isFalse);
      expect(state.hadMouseDown, isFalse);
    });

    test('long-press down releases its round once on two-finger abort', () {
      final state = IosLegacyTwoFingerGestureState();
      // The legacy long press already sent left down on roundA before two
      // fingers took over after the connection had moved to roundB.
      state.begin(viewportSignature: 'landscape', round: roundB);
      state.adoptMouseDown(roundA);
      expect(state.hadMouseDown, isTrue);

      expect(state.abortOnViewportChange(), roundA);
      expect(state.hadMouseDown, isFalse);
      expect(state.aborted, isTrue);

      // Trailing updates, pointer cleanup and scale end never release again.
      expect(state.abortOnViewportChange(), isNull);
      state.reset();
      state.end();
      expect(state.aborted, isTrue);
      expect(state.abortOnViewportChange(), isNull);
    });

    test('adopted long-press down round beats a pan-started capture', () {
      final state = IosLegacyTwoFingerGestureState();
      state.begin(
        viewportSignature: 'landscape',
        round: roundB,
        hadMouseDown: true,
      );
      state.adoptMouseDown(roundA);
      expect(state.abortOnViewportChange(), roundA);
    });

    test('pointer cancel keeps abort until the trailing scale end drains', () {
      final state = IosLegacyTwoFingerGestureState();
      state.begin(viewportSignature: 'landscape', round: roundA);

      // Pure scroll aborted by rotation never sends an up.
      expect(state.abortOnViewportChange(), isNull);
      expect(state.aborted, isTrue);

      // Round switch then PointerCancelEvent: resetting active state keeps
      // the abort flag until ScaleGestureRecognizer delivers onEnd.
      state.reset();
      expect(state.aborted, isTrue);
      state.end();
      expect(state.aborted, isTrue);
      expect(state.abortOnViewportChange(), isNull);

      // Once the aborted sequence has drained with no pointers left, the
      // marker clears; a fresh two-finger start also clears it.
      state.clearAborted();
      expect(state.aborted, isFalse);
      state.begin(viewportSignature: 'portrait', round: roundB);
      expect(state.aborted, isFalse);
    });
  });

  group('iOS legacy Android peer two-finger takeover', () {
    testWidgets(
        'long-press cancel keeps sent down and viewport abort releases once',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      ffi.ffiModel.pi.platform = kPeerPlatformAndroid;
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final input = ffi.inputModel;
      input.events.clear();
      final dynamic state =
          tester.state(find.byType(RawTouchGestureDetectorRegion));
      final listener = _iosRemoteListener(tester);

      listener.onPointerDown!(PointerDownEvent(
        pointer: 11,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      await state.onLongPressDown(LongPressDownDetails(
        localPosition: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      expect(input.events.where((event) => event.startsWith('down left')),
          hasLength(1));
      listener.onPointerDown!(PointerDownEvent(
        pointer: 12,
        position: const Offset(200, 200),
        kind: PointerDeviceKind.touch,
      ));
      state.onLongPressCancel();
      state.onTwoFingerScaleStart(ScaleStartDetails(
        focalPoint: const Offset(150, 200),
        localFocalPoint: const Offset(150, 200),
        pointerCount: 2,
      ));
      expect(input.events.where((event) => event.startsWith('up left')),
          isEmpty);

      tester.view.physicalSize = const Size(800, 390);
      canvas.commitIosViewport(
        viewportSize: const Size(800, 390),
        baseViewportSize: const Size(800, 390),
        windowOrientation: Orientation.landscape,
      );
      await tester.pump();

      await state.onTwoFingerScaleUpdate(ScaleUpdateDetails(
        focalPoint: const Offset(155, 205),
        localFocalPoint: const Offset(155, 205),
        focalPointDelta: const Offset(2, 2),
        scale: 1.0,
        pointerCount: 2,
      ));
      expect(
        input.events.where((event) => event.startsWith('up left')).toList(),
        ['up left@1'],
      );

      await state.onTwoFingerScaleEnd(ScaleEndDetails(
        velocity: Velocity.zero,
        pointerCount: 2,
      ));
      expect(
        input.events.where((event) => event.startsWith('up left')).toList(),
        ['up left@1'],
      );
      listener.onPointerUp!(PointerUpEvent(
        pointer: 11,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      listener.onPointerUp!(PointerUpEvent(
        pointer: 12,
        position: const Offset(200, 200),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets(
        'normal release sends one up and a later scroll does not inherit it',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.9, offset: const Offset(-100, 100));
      ffi.ffiModel.pi.platform = kPeerPlatformAndroid;
      await _pumpIosCanvasRegion(tester, ffi);
      final input = ffi.inputModel;
      input.events.clear();
      final dynamic state =
          tester.state(find.byType(RawTouchGestureDetectorRegion));
      final listener = _iosRemoteListener(tester);

      listener.onPointerDown!(PointerDownEvent(
        pointer: 21,
        position: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      await state.onLongPressDown(LongPressDownDetails(
        localPosition: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      expect(input.events.where((event) => event.startsWith('down left')),
          hasLength(1));
      listener.onPointerDown!(PointerDownEvent(
        pointer: 22,
        position: const Offset(250, 200),
        kind: PointerDeviceKind.touch,
      ));
      state.onLongPressCancel();
      state.onTwoFingerScaleStart(ScaleStartDetails(
        focalPoint: const Offset(200, 200),
        localFocalPoint: const Offset(200, 200),
        pointerCount: 2,
      ));
      await state.onTwoFingerScaleEnd(ScaleEndDetails(
        velocity: Velocity.zero,
        pointerCount: 2,
      ));
      expect(
        input.events.where((event) => event.startsWith('up left')).toList(),
        ['up left@1'],
      );
      listener.onPointerUp!(PointerUpEvent(
        pointer: 21,
        position: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      listener.onPointerUp!(PointerUpEvent(
        pointer: 22,
        position: const Offset(250, 200),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();

      input.events.clear();
      listener.onPointerDown!(PointerDownEvent(
        pointer: 23,
        position: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      listener.onPointerDown!(PointerDownEvent(
        pointer: 24,
        position: const Offset(250, 200),
        kind: PointerDeviceKind.touch,
      ));
      state.onTwoFingerScaleStart(ScaleStartDetails(
        focalPoint: const Offset(200, 200),
        localFocalPoint: const Offset(200, 200),
        pointerCount: 2,
      ));
      listener.onPointerMove!(PointerMoveEvent(
        pointer: 23,
        position: const Offset(150, 230),
        delta: const Offset(0, 30),
        kind: PointerDeviceKind.touch,
      ));
      listener.onPointerMove!(PointerMoveEvent(
        pointer: 24,
        position: const Offset(250, 230),
        delta: const Offset(0, 30),
        kind: PointerDeviceKind.touch,
      ));
      await state.onTwoFingerScaleUpdate(ScaleUpdateDetails(
        focalPoint: const Offset(200, 230),
        localFocalPoint: const Offset(200, 230),
        focalPointDelta: const Offset(0, 30),
        scale: 1.0,
        pointerCount: 2,
      ));
      await state.onTwoFingerScaleEnd(ScaleEndDetails(
        velocity: Velocity.zero,
        pointerCount: 2,
      ));
      expect(input.events.where((event) => event.startsWith('up left')),
          isEmpty);
      listener.onPointerUp!(PointerUpEvent(
        pointer: 23,
        position: const Offset(150, 230),
        kind: PointerDeviceKind.touch,
      ));
      listener.onPointerUp!(PointerUpEvent(
        pointer: 24,
        position: const Offset(250, 230),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
    });

    testWidgets(
        'pending move aborted by two-finger takeover and viewport change sends '
        'no down or up', (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      ffi.ffiModel.pi.platform = kPeerPlatformAndroid;
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final input = ffi.inputModel;
      input.events.clear();
      final dynamic state =
          tester.state(find.byType(RawTouchGestureDetectorRegion));
      final listener = _iosRemoteListener(tester);

      final moveGate = Completer<void>();
      ffi.cursorModel.moveGate = moveGate;

      listener.onPointerDown!(PointerDownEvent(
        pointer: 31,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      final downFuture = state.onLongPressDown(LongPressDownDetails(
        localPosition: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);

      listener.onPointerDown!(PointerDownEvent(
        pointer: 32,
        position: const Offset(200, 200),
        kind: PointerDeviceKind.touch,
      ));
      state.onLongPressCancel();
      state.onTwoFingerScaleStart(ScaleStartDetails(
        focalPoint: const Offset(150, 200),
        localFocalPoint: const Offset(150, 200),
        pointerCount: 2,
      ));

      tester.view.physicalSize = const Size(800, 390);
      canvas.commitIosViewport(
        viewportSize: const Size(800, 390),
        baseViewportSize: const Size(800, 390),
        windowOrientation: Orientation.landscape,
      );
      await tester.pump();

      await state.onTwoFingerScaleUpdate(ScaleUpdateDetails(
        focalPoint: const Offset(155, 205),
        localFocalPoint: const Offset(155, 205),
        focalPointDelta: const Offset(2, 2),
        scale: 1.0,
        pointerCount: 2,
      ));
      await state.onTwoFingerScaleEnd(ScaleEndDetails(
        velocity: Velocity.zero,
        pointerCount: 2,
      ));

      moveGate.complete();
      await downFuture;
      await tester.pump();

      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);
      expect(input.events.where((event) => event.startsWith('up left')),
          isEmpty);

      listener.onPointerUp!(PointerUpEvent(
        pointer: 31,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      listener.onPointerUp!(PointerUpEvent(
        pointer: 32,
        position: const Offset(200, 200),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets('pending move dropped when connection round advances',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      ffi.ffiModel.pi.platform = kPeerPlatformAndroid;
      await _pumpIosCanvasRegion(tester, ffi);
      final input = ffi.inputModel;
      input.events.clear();
      final dynamic state =
          tester.state(find.byType(RawTouchGestureDetectorRegion));

      final moveGate = Completer<void>();
      ffi.cursorModel.moveGate = moveGate;

      final downFuture = state.onLongPressDown(LongPressDownDetails(
        localPosition: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);

      ffi.ffiModel.debugSetRustRoundState(
        rustConnectionRound: 2,
        awaitingRustReady: false,
        connectionRoundMatchesReady: true,
      );

      moveGate.complete();
      await downFuture;
      await tester.pump();

      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets(
        'stale one-finger pan after tap-down move sends no late down',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      ffi.ffiModel.pi.platform = kPeerPlatformAndroid;
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final input = ffi.inputModel;
      input.events.clear();
      final dynamic state =
          tester.state(find.byType(RawTouchGestureDetectorRegion));
      final context =
          tester.element(find.byType(RawTouchGestureDetectorRegion));
      final listener = _iosRemoteListener(tester);

      final moveGate = Completer<void>();
      ffi.cursorModel.moveGate = moveGate;

      listener.onPointerDown!(PointerDownEvent(
        pointer: 41,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      await state.onTapDown(TapDownDetails(
        localPosition: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      final panStartFuture = state.onOneFingerPanStart(
        context,
        DragStartDetails(
          localPosition: const Offset(155, 200),
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();
      expect(input.events.where((event) => event.startsWith('moveMouse')),
          isEmpty);

      await state.onOneFingerPanEnd(DragEndDetails(velocity: Velocity.zero));
      state.onTwoFingerScaleStart(ScaleStartDetails(
        focalPoint: const Offset(150, 200),
        localFocalPoint: const Offset(150, 200),
        pointerCount: 2,
      ));

      tester.view.physicalSize = const Size(800, 390);
      canvas.commitIosViewport(
        viewportSize: const Size(800, 390),
        baseViewportSize: const Size(800, 390),
        windowOrientation: Orientation.landscape,
      );
      await tester.pump();

      await state.onTwoFingerScaleUpdate(ScaleUpdateDetails(
        focalPoint: const Offset(155, 205),
        localFocalPoint: const Offset(155, 205),
        focalPointDelta: const Offset(2, 2),
        scale: 1.0,
        pointerCount: 2,
      ));
      await state.onTwoFingerScaleEnd(ScaleEndDetails(
        velocity: Velocity.zero,
        pointerCount: 2,
      ));

      moveGate.complete();
      await panStartFuture;
      await tester.pump();

      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);
      expect(input.events.where((event) => event.startsWith('moveMouse')),
          hasLength(1));

      listener.onPointerUp!(PointerUpEvent(
        pointer: 41,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets(
        'stale one-finger pan after fresh long press sends no late down',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      ffi.ffiModel.pi.platform = kPeerPlatformAndroid;
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final input = ffi.inputModel;
      input.events.clear();
      final dynamic state =
          tester.state(find.byType(RawTouchGestureDetectorRegion));
      final context =
          tester.element(find.byType(RawTouchGestureDetectorRegion));
      final listener = _iosRemoteListener(tester);

      listener.onPointerDown!(PointerDownEvent(
        pointer: 51,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      await state.onLongPressDown(LongPressDownDetails(
        localPosition: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      expect(input.events.where((event) => event.startsWith('down left')),
          hasLength(1));
      state.onLongPressCancel();
      input.events.clear();

      final moveGate = Completer<void>();
      ffi.cursorModel.moveGate = moveGate;

      final panStartFuture = state.onOneFingerPanStart(
        context,
        DragStartDetails(
          localPosition: const Offset(155, 200),
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();
      expect(input.events.where((event) => event.startsWith('moveMouse')),
          isEmpty);

      await state.onOneFingerPanEnd(DragEndDetails(velocity: Velocity.zero));
      state.onTwoFingerScaleStart(ScaleStartDetails(
        focalPoint: const Offset(150, 200),
        localFocalPoint: const Offset(150, 200),
        pointerCount: 2,
      ));

      tester.view.physicalSize = const Size(800, 390);
      canvas.commitIosViewport(
        viewportSize: const Size(800, 390),
        baseViewportSize: const Size(800, 390),
        windowOrientation: Orientation.landscape,
      );
      await tester.pump();

      await state.onTwoFingerScaleUpdate(ScaleUpdateDetails(
        focalPoint: const Offset(155, 205),
        localFocalPoint: const Offset(155, 205),
        focalPointDelta: const Offset(2, 2),
        scale: 1.0,
        pointerCount: 2,
      ));
      await state.onTwoFingerScaleEnd(ScaleEndDetails(
        velocity: Velocity.zero,
        pointerCount: 2,
      ));

      moveGate.complete();
      await panStartFuture;
      await tester.pump();

      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);
      expect(input.events.where((event) => event.startsWith('moveMouse')),
          hasLength(1));

      listener.onPointerUp!(PointerUpEvent(
        pointer: 51,
        position: const Offset(100, 200),
        kind: PointerDeviceKind.touch,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets(
        'pending one-finger pan dropped when connection round advances',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      ffi.ffiModel.pi.platform = kPeerPlatformAndroid;
      await _pumpIosCanvasRegion(tester, ffi);
      final input = ffi.inputModel;
      input.events.clear();
      final dynamic state =
          tester.state(find.byType(RawTouchGestureDetectorRegion));
      final context =
          tester.element(find.byType(RawTouchGestureDetectorRegion));

      final moveGate = Completer<void>();
      ffi.cursorModel.moveGate = moveGate;

      await state.onTapDown(TapDownDetails(
        localPosition: const Offset(150, 200),
        kind: PointerDeviceKind.touch,
      ));
      final panStartFuture = state.onOneFingerPanStart(
        context,
        DragStartDetails(
          localPosition: const Offset(155, 200),
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();
      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);

      ffi.ffiModel.debugSetRustRoundState(
        rustConnectionRound: 2,
        awaitingRustReady: false,
        connectionRoundMatchesReady: true,
      );

      moveGate.complete();
      await panStartFuture;
      await tester.pump();

      expect(input.events.where((event) => event.startsWith('down left')),
          isEmpty);
      await tester.pump(const Duration(milliseconds: 200));
    });
  });

  group('iOS canvas gesture recognizer arena behavior', () {
    testWidgets('single tap is recognized as soon as the pointer lifts',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final gesture = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch);
      await tester.pump();
      expect(target.ofType('tap'), isEmpty);
      await gesture.up();
      await tester.pump();
      expect(target.ofType('tap'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets('mouse-mode long press timer fires after 500ms', (tester) async {
      final target = RecordingTarget();
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTouchMode: () => false,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final gesture = await tester.startGesture(const Offset(100, 100));
      await tester.pump(const Duration(milliseconds: 600));
      expect(recognizer.machine.state, IosCanvasGestureState.longPressDrag);
      expect(target.ofType('longPressStart'), hasLength(1));
      expect(target.ofType('hapticLongPress'), hasLength(1));
      await gesture.up();
      await tester.pump();
      expect(target.ofType('longPressEnd'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets('touch-mode 499ms does nothing and 500ms fires one right click',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTouchMode: () => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final gesture = await tester.startGesture(const Offset(100, 100));
      await tester.pump(const Duration(milliseconds: 499));
      expect(target.ofType('longPressRightClick'), isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      expect(target.ofType('longPressRightClick'), hasLength(1));
      expect(target.ofType('longPressStart'), isEmpty);
      await gesture.moveBy(const Offset(40, 20));
      await tester.pump();
      final second = await tester.startGesture(const Offset(220, 120),
          kind: PointerDeviceKind.touch, pointer: 42);
      await tester.pump();
      await second.up();
      await gesture.up();
      await tester.pump();
      expect(target.ofType('longPressRightClick'), hasLength(1));
      expect(target.ofType('panStart'), isEmpty);
      expect(target.ofType('longPressStart'), isEmpty);
      expect(target.ofType('longPressUpdate'), isEmpty);
      expect(target.ofType('twoFingerStart'), isEmpty);
      expect(target.ofType('rightClick'), isEmpty);
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      recognizer.dispose();
    });

    testWidgets('touch-mode hold-drag follow-up keeps left long press',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTouchMode: () => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final tap =
          await tester.startGesture(const Offset(100, 100), pointer: 1);
      await tap.up();
      await tester.pump(const Duration(milliseconds: 50));
      expect(target.ofType('tap'), hasLength(1));
      final hold =
          await tester.startGesture(const Offset(101, 100), pointer: 2);
      await tester.pump(const Duration(milliseconds: 299));
      expect(target.ofType('longPressStart'), isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(recognizer.machine.state, IosCanvasGestureState.longPressDrag);
      expect(target.ofType('longPressStart'), hasLength(1));
      expect(target.ofType('longPressRightClick'), isEmpty);
      await hold.up();
      await tester.pump();
      expect(target.ofType('longPressEnd'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets('touch-mode long press right click is dropped on arena reject',
        (tester) async {
      final target = RecordingTarget();
      final competitor = _TogglingRecognizer()..eager = true;
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTouchMode: () => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
            _TogglingRecognizer:
                GestureRecognizerFactoryWithHandlers<_TogglingRecognizer>(
              () => competitor,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final gesture = await tester.startGesture(const Offset(100, 100));
      await tester.pump(const Duration(milliseconds: 600));
      expect(target.ofType('longPressRightClick'), isEmpty);
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      await gesture.up();
      await tester.pump();
      recognizer.dispose();
    });

    testWidgets(
        'touch-mode cancel during suspended move aborts right click',
        (tester) async {
      final bridge = FakeBridge()
        ..touch = true
        ..moveGate = Completer<void>();
      var haptics = 0;
      final executor = IosCanvasGestureExecutor(
        bridge: bridge,
        onHapticLongPress: () => haptics++,
      );
      final target = _LongPressExecutorTarget(executor);
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTouchMode: () => true,
        onLongPressRightClickCancel:
            executor.cancelPendingLongPressRightClickForPointer,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final gesture = await tester.startGesture(
        const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        pointer: 77,
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      await gesture.cancel();
      await tester.pump();
      bridge.moveGate!.complete();
      await executor.idle;
      expect(
        bridge.events.where(
          (event) => event.startsWith('down') || event.startsWith('up'),
        ),
        isEmpty,
      );
      expect(haptics, 0);
      recognizer.dispose();
    });

    testWidgets('touch-mode long press right click is dropped after dedup revoke',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTouchMode: () => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final gesture = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 91);
      await tester.pump(const Duration(milliseconds: 100));
      recognizer.revokePointer(91);
      await tester.pump(const Duration(milliseconds: 600));
      expect(target.ofType('longPressRightClick'), isEmpty);
      expect(recognizer.machine.contactCount, 0);
      await gesture.up();
      await tester.pump();
      recognizer.dispose();
    });

    testWidgets(
        'arena loss cleans up and the next tap/right click recover immediately',
        (tester) async {
      final target = RecordingTarget();
      final competitor = _TogglingRecognizer()..eager = true;
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
            _TogglingRecognizer:
                GestureRecognizerFactoryWithHandlers<_TogglingRecognizer>(
              () => competitor,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));

      // First round: the competitor wins the arena. Our recognizer must drop
      // the rejected pointer (it will never see that pointer's up) and stay
      // usable for the next round without a manual up.
      final lost = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch);
      await tester.pump();
      expect(recognizer.machine.contactCount, 0);
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      await lost.moveBy(const Offset(30, 0));
      await lost.up();
      await tester.pump();
      expect(target.ofType('tap'), isEmpty);
      expect(target.ofType('panStart'), isEmpty);

      // Second round: same arena, competitor no longer claims it. An immediate
      // single tap must work.
      competitor.eager = false;
      final tap = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch);
      await tap.up();
      await tester.pump();
      expect(target.ofType('tap'), hasLength(1));

      // And an immediate two-finger right click must also work.
      final f1 = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 21);
      final f2 = await tester.startGesture(const Offset(150, 100),
          kind: PointerDeviceKind.touch, pointer: 22);
      await tester.pump();
      await f2.up();
      await f1.up();
      await tester.pump();
      expect(target.ofType('rightClick'), hasLength(1));
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(recognizer.machine.contactCount, 0);
      recognizer.dispose();
    });

    testWidgets('losing the arena during a pan emits no pan side effects',
        (tester) async {
      final target = RecordingTarget();
      final competitor = _TogglingRecognizer()..eager = true;
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
            _TogglingRecognizer:
                GestureRecognizerFactoryWithHandlers<_TogglingRecognizer>(
              () => competitor,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));

      final lost = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch);
      await lost.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(target.ofType('panStart'), isEmpty);
      expect(target.ofType('panUpdate'), isEmpty);
      await lost.up();
      await tester.pump();

      competitor.eager = false;
      final pan = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch);
      await pan.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(target.ofType('panStart'), hasLength(1));
      expect(target.ofType('panUpdate'), isNotEmpty);
      await pan.up();
      await tester.pump();
      expect(target.ofType('panEnd'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets('revokePointer cancels a touch candidate before its up',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final gesture = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 31);
      await tester.pump();
      expect(recognizer.machine.contactCount, 1);
      expect(recognizer.machine.state, IosCanvasGestureState.singlePending);

      recognizer.revokePointer(31);
      expect(recognizer.machine.contactCount, 0);
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      await gesture.up();
      await tester.pump();
      expect(target.ofType('tap'), isEmpty);
      recognizer.dispose();
    });

    testWidgets(
        'partial lift then remaining rejection recovers tap and right click',
        (tester) async {
      final target = RecordingTarget();
      final competitor = _TogglingRecognizer()..eager = false;
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
            _TogglingRecognizer:
                GestureRecognizerFactoryWithHandlers<_TogglingRecognizer>(
              () => competitor,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));

      final f1 = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 21);
      final f2 = await tester.startGesture(const Offset(150, 100),
          kind: PointerDeviceKind.touch, pointer: 22);
      await tester.pump();
      await f1.up();
      await tester.pump();
      expect(recognizer.machine.rightClickCommitted, isTrue);

      competitor.acceptPointer(22);
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(recognizer.machine.contactCount, 0);
      await f2.up();
      await tester.pump();
      expect(target.ofType('rightClick'), isEmpty);

      final tap = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 31);
      await tap.up();
      await tester.pump();
      expect(target.ofType('tap'), hasLength(1));

      final r1 = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 41);
      final r2 = await tester.startGesture(const Offset(150, 100),
          kind: PointerDeviceKind.touch, pointer: 42);
      await tester.pump();
      await r2.up();
      await r1.up();
      await tester.pump();
      expect(target.ofType('rightClick'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets(
        'two-finger action waits until every pointer has been accepted',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(150, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(40),
      ));
      recognizer.acceptPointer(1);
      recognizer.feed(PointerUpEvent(
        pointer: 2,
        position: const Offset(150, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(100),
      ));
      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      await tester.pump();
      expect(target.ofType('rightClick'), isEmpty);

      recognizer.acceptPointer(2);
      await tester.pump();
      expect(target.ofType('rightClick'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets('real gestures handoff pan and release only on final lift',
        (tester) async {
      final target = RecordingTarget();
      var releases = 0;
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTwoFingerAllowed: (_, __) => true,
        onPointerReleased: () => releases++,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final f1 = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 11);
      final f2 = await tester.startGesture(const Offset(200, 100),
          kind: PointerDeviceKind.touch, pointer: 12);
      await tester.pump();
      await f1.moveBy(const Offset(0, 20));
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.twoMotion);
      expect(target.ofType('twoFingerStart'), hasLength(1));
      target.twoFingerPinchActive = true;

      await f1.up();
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(recognizer.machine.handoffPointerId, 12);
      expect(releases, 0);
      expect(target.ofType('twoFingerEnd'), isEmpty);
      expect(target.ofType('pinchHandoffPanUpdate'), isEmpty);

      await f2.moveBy(const Offset(15, 5));
      await tester.pump();
      expect(target.ofType('pinchHandoffPanUpdate').single.delta,
          const Offset(15, 5));
      expect(releases, 0);

      await f2.up();
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(releases, 1);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
      expect(target.ofType('tap'), isEmpty);
      expect(target.ofType('longPressStart'), isEmpty);
      expect(target.ofType('rightClick'), isEmpty);
      expect(target.ofType('panStart'), isEmpty);
      recognizer.dispose();
    });

    testWidgets(
        'handoff buffers resume until the new finger wins the arena',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      expect(target.ofType('twoFingerStart'), hasLength(1));
      target.twoFingerPinchActive = true;

      recognizer.feed(PointerMoveEvent(
        pointer: 1,
        position: const Offset(100, 120),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(160),
      ));
      expect(target.ofType('twoFingerUpdate'), hasLength(1));

      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(200),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(target.ofType('twoFingerEnd'), isEmpty);
      expect(target.ofType('pinchHandoffPanUpdate'), isEmpty);

      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(215, 130),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      expect(target.ofType('pinchHandoffPanUpdate').single.delta,
          const Offset(15, 30));

      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(240),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.twoMotion);
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), hasLength(1));

      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(225, 130),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(260),
      ));
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), hasLength(1));

      recognizer.acceptPointer(3);
      await tester.pump();
      expect(target.ofType('twoFingerResume'), hasLength(1));
      final resume = target.ofType('twoFingerResume').single;
      expect(resume.local, const Offset(257.5, 165));
      expect(resume.firstLocal, const Offset(215, 130));
      expect(resume.secondLocal, const Offset(300, 200));
      expect(target.ofType('twoFingerUpdate'), hasLength(2));
      expect(target.ofType('twoFingerUpdate').last.delta,
          const Offset(5, 0));

      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(235, 130),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(280),
      ));
      expect(target.ofType('twoFingerUpdate'), hasLength(3));

      recognizer.feed(PointerUpEvent(
        pointer: 2,
        position: const Offset(235, 130),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(300),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(target.ofType('twoFingerEnd'), isEmpty);

      recognizer.feed(PointerUpEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(320),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
      expect(target.ofType('tap'), isEmpty);
      expect(target.ofType('longPressStart'), isEmpty);
      expect(target.ofType('rightClick'), isEmpty);
      expect(target.ofType('panStart'), isEmpty);
      recognizer.dispose();
    });

    testWidgets('losing resumed finger drops buffered resume with no snap-back',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      target.twoFingerPinchActive = true;
      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(200),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);

      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(240),
      ));
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);

      recognizer.rejectGesture(3);
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      expect(recognizer.machine.contactCount, 1);

      recognizer.feed(PointerUpEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(260),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets(
        'plain two-finger pan allows snap-back when third finger loses arena',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTwoFingerAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      expect(recognizer.machine.state, IosCanvasGestureState.twoMotion);
      expect(recognizer.machine.isPinchHandoffSequence, isFalse);

      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.threeMotion);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isTrue);
      expect(target.ofType('threeFingerStart'), isEmpty);

      recognizer.rejectGesture(3);
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      expect(target.ofType('threeFingerStart'), isEmpty);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets(
        'lifting new finger before arena acceptance drops pending resume',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      target.twoFingerPinchActive = true;
      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(200),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);

      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(240),
      ));
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);

      recognizer.feed(PointerUpEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(260),
      ));
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      expect(recognizer.machine.contactCount, 1);

      recognizer.feed(PointerUpEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(280),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets(
        'lifting accepted finger before new finger acceptance drops resume',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      target.twoFingerPinchActive = true;
      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(200),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);

      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(240),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.twoMotion);
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);

      recognizer.feed(PointerUpEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(260),
      ));
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      expect(recognizer.machine.contactCount, 1);
      expect(recognizer.machine.isPinchHandoffDraining, isTrue);

      recognizer.acceptPointer(3);
      await tester.pump();
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);

      recognizer.feed(PointerUpEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(280),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(recognizer.machine.contactCount, 0);
      expect(recognizer.machine.isPinchHandoffDraining, isFalse);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets(
        'cancelling undecided finger after surviving lift notifies release once',
        (tester) async {
      final target = RecordingTarget();
      var cancels = 0;
      var arenaRejected = 0;
      var releases = 0;
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTwoFingerAllowed: (local, global) => local.dx < 250,
        onPointerCancel: () => cancels++,
        onArenaRejected: () => arenaRejected++,
        onPointerReleased: () => releases++,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      target.twoFingerPinchActive = true;
      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(200),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);

      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      expect(recognizer.machine.contactCount, 2);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      expect(recognizer.machine.isPinchHandoffDraining, isTrue);

      recognizer.feed(PointerUpEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(240),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.drain);
      expect(recognizer.machine.contactCount, 1);
      expect(cancels, 0);
      expect(arenaRejected, 0);
      expect(releases, 0);

      recognizer.feed(PointerCancelEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(260),
      ));
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(recognizer.machine.contactCount, 0);
      expect(recognizer.machine.isPinchHandoffDraining, isFalse);
      expect(cancels, 1);
      expect(arenaRejected, 0);
      expect(releases, 1);
      recognizer.dispose();
    });

    testWidgets('late signals for lifted pointer do not clear buffered resume',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      target.twoFingerPinchActive = true;
      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(200),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(240),
      ));
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);

      recognizer.feed(PointerCancelEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(250),
      ));
      recognizer.revokePointer(1);
      recognizer.rejectGesture(1);
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);
      expect(target.ofType('twoFingerEnd'), isEmpty);

      recognizer.acceptPointer(3);
      await tester.pump();
      expect(target.ofType('twoFingerResume'), hasLength(1));
      expect(target.ofType('twoFingerUpdate'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets('resetForInvalidation ends handoff and drops queued callbacks',
        (tester) async {
      final target = RecordingTarget();
      final recognizer = _ManualArenaRecognizer(
        target: target,
        isAllowed: (_, __) => true,
      );
      await tester.pumpWidget(const SizedBox());
      recognizer.addDown(PointerDownEvent(
        pointer: 1,
        position: const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(0),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 2,
        position: const Offset(200, 100),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(150),
      ));
      recognizer.acceptPointer(1);
      recognizer.acceptPointer(2);
      target.twoFingerPinchActive = true;
      recognizer.feed(PointerUpEvent(
        pointer: 1,
        position: const Offset(10, 10),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(200),
      ));
      recognizer.addDown(PointerDownEvent(
        pointer: 3,
        position: const Offset(300, 200),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(220),
      ));
      recognizer.feed(PointerMoveEvent(
        pointer: 2,
        position: const Offset(210, 105),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(240),
      ));
      expect(target.ofType('twoFingerResume'), isEmpty);

      recognizer.resetForInvalidation();
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(recognizer.machine.contactCount, 0);

      recognizer.acceptPointer(3);
      await tester.pump();
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerUpdate'), isEmpty);

      recognizer.addDown(PointerDownEvent(
        pointer: 4,
        position: const Offset(50, 50),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(400),
      ));
      recognizer.acceptPointer(4);
      recognizer.feed(PointerUpEvent(
        pointer: 4,
        position: const Offset(50, 50),
        kind: PointerDeviceKind.touch,
        timeStamp: ms(420),
      ));
      expect(target.ofType('tap'), hasLength(1));
      recognizer.dispose();
    });

    testWidgets('new finger losing arena during handoff ends without snap-back',
        (tester) async {
      final target = RecordingTarget();
      final competitor = _TogglingRecognizer()..eager = false;
      final recognizer = IosCanvasGestureRecognizer(
        target: target,
        isAllowed: (_, __) => true,
        isTwoFingerAllowed: (_, __) => true,
      );
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            _TogglingRecognizer:
                GestureRecognizerFactoryWithHandlers<_TogglingRecognizer>(
              () => competitor,
              (_) {},
            ),
            IosCanvasGestureRecognizer: GestureRecognizerFactoryWithHandlers<
                IosCanvasGestureRecognizer>(
              () => recognizer,
              (_) {},
            ),
          },
          child: const SizedBox(width: 400, height: 400),
        ),
      ));
      final f1 = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 501);
      final f2 = await tester.startGesture(const Offset(200, 100),
          kind: PointerDeviceKind.touch, pointer: 502);
      await tester.pump();
      await f1.moveBy(const Offset(0, 20));
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.twoMotion);
      expect(target.ofType('twoFingerStart'), hasLength(1));
      target.twoFingerPinchActive = true;

      await f1.up();
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.pinchHandoffPan);
      expect(target.ofType('twoFingerEnd'), isEmpty);

      competitor.eager = true;
      final f3 = await tester.startGesture(const Offset(300, 200),
          kind: PointerDeviceKind.touch, pointer: 503);
      await tester.pump();
      expect(target.ofType('twoFingerResume'), isEmpty);
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      expect(target.ofType('twoFingerEnd').single.allowSnapBack, isFalse);
      expect(recognizer.machine.state, IosCanvasGestureState.drain);

      await f3.up();
      await tester.pump();
      expect(target.ofType('twoFingerEnd'), hasLength(1));
      await f2.up();
      await tester.pump();
      expect(recognizer.machine.state, IosCanvasGestureState.idle);
      expect(target.ofType('twoFingerEnd'), hasLength(1));

      competitor.eager = false;
      final recovery = await tester.startGesture(const Offset(100, 100),
          kind: PointerDeviceKind.touch, pointer: 504);
      await recovery.moveBy(const Offset(0, 30));
      await tester.pump();
      expect(target.ofType('panStart'), hasLength(1));
      await recovery.up();
      await tester.pump();
      recognizer.dispose();
    });
  });

  group('iOS canvas Region pinch handoff and right click', () {
    testWidgets(
        'portrait handoff pans within X overscroll and snaps only on final lift',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      expect(canvas.x, closeTo(-100, 1e-6));
      expect(canvas.y, closeTo(100, 1e-6));
      expect(canvas.scale, closeTo(0.5, 1e-6));

      final survivor = await _startIosCanvasPinchHandoff(tester);
      final scaleAfterPinch = canvas.scale;
      final yAfterPinch = canvas.y;
      expect(scaleAfterPinch, greaterThan(0.5));
      expect(canvas.x, closeTo(-200, 1e-6));
      expect(yAfterPinch, closeTo(44, 1e-6));

      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      final restingMinX = 390.0 - 1920.0 * scaleAfterPinch;
      expect(canvas.x, closeTo(restingMinX - 28.0, 1e-6));
      expect(canvas.y, closeTo(yAfterPinch, 1e-6));
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(restingMinX - 28.0, 1e-6));

      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(restingMinX, 1e-6));
      expect(canvas.y, closeTo(yAfterPinch, 1e-6));
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));
    });

    testWidgets('portrait Y clamps to resting bounds without overscroll',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      final scaleNow = canvas.scale;
      final maxY = 800.0 - 1080.0 * scaleNow;
      expect(maxY, greaterThan(0));

      await survivor.moveTo(const Offset(220, 1000));
      await tester.pump();
      expect(canvas.y, closeTo(maxY, 1e-6));

      await survivor.moveTo(const Offset(220, -1000));
      await tester.pump();
      expect(canvas.y, closeTo(0, 1e-6));

      await survivor.up();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.y, closeTo(0, 1e-6));
    });

    testWidgets('landscape Y overscrolls and snaps back to resting bounds',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(
        tester,
        viewport: const Size(800, 390),
        orientation: Orientation.landscape,
        scale: 0.5,
        offset: const Offset(-50, -75),
      );
      await _pumpIosCanvasRegion(tester, ffi, size: const Size(800, 390));
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(
        tester,
        first: const Offset(100, 150),
        second: const Offset(200, 150),
      );
      final scaleNow = canvas.scale;
      final restingMinY = 390.0 - 1080.0 * scaleNow;
      expect(restingMinY, lessThan(0));
      expect(canvas.y, closeTo(-165, 1e-6));

      await survivor.moveTo(const Offset(220, 1150));
      await tester.pump();
      expect(canvas.y, closeTo(28.0, 1e-6));
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.y, closeTo(28.0, 1e-6));

      await survivor.moveTo(const Offset(220, -1850));
      await tester.pump();
      expect(canvas.y, closeTo(restingMinY - 28.0, 1e-6));

      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.y, closeTo(restingMinY, 1e-6));
    });

    testWidgets('coincident resume keeps unit scale until first positive span',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      final scaleAfterPinch = canvas.scale;
      final second = await tester.startGesture(const Offset(220, 200),
          kind: PointerDeviceKind.touch, pointer: 13);
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await second.moveTo(const Offset(240, 200));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await second.moveTo(const Offset(260, 200));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch * 2.0, 1e-6));

      await second.up();
      await tester.pump();
      await survivor.up();
      await tester.pump();
    });

    testWidgets('second coincident span after resume resets pinch baseline',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      final scaleAfterPinch = canvas.scale;
      final second = await tester.startGesture(const Offset(220, 200),
          kind: PointerDeviceKind.touch, pointer: 13);
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await second.moveTo(const Offset(221, 200));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await second.moveTo(const Offset(220, 200));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await second.moveTo(const Offset(228, 200));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await second.up();
      await tester.pump();
      await survivor.up();
      await tester.pump();
    });

    testWidgets('rotation during handoff drains and settles immediately',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      final overscrolledX = canvas.x;
      expect(overscrolledX, lessThan(canvas.iosRestingDisplayTranslation.dx));
      final scaleNow = canvas.scale;

      tester.view.physicalSize = const Size(800, 390);
      canvas.commitIosViewport(
        viewportSize: const Size(800, 390),
        baseViewportSize: const Size(800, 390),
        windowOrientation: Orientation.landscape,
      );
      await tester.pump();
      await tester.pump();
      expect(canvas.scale, closeTo(scaleNow, 1e-6));
      final resting = Offset(canvas.x, canvas.y);
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y, closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));

      await survivor.moveTo(const Offset(-650, 220));
      await tester.pump();
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
    });

    testWidgets('keyboard viewport change during handoff drains and settles',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      expect(canvas.x, lessThan(canvas.iosRestingDisplayTranslation.dx));

      canvas.commitIosViewport(
        viewportSize: const Size(390, 560),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      await tester.pump();
      await tester.pump();
      final resting = Offset(canvas.x, canvas.y);
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y, closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));

      await survivor.moveTo(const Offset(-650, 220));
      await tester.pump();
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
      await survivor.up();
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets('display change during handoff drains and settles',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      expect(canvas.x, lessThan(canvas.iosRestingDisplayTranslation.dx));

      final displayImage = await tester.runAsync(() async {
        final bytes = Uint8List(1280 * 720 * 4);
        final completer = Completer<ui.Image>();
        ui.decodeImageFromPixels(
          bytes,
          1280,
          720,
          ui.PixelFormat.rgba8888,
          completer.complete,
        );
        return completer.future;
      });
      expect(displayImage, isNotNull);
      ffi.imageModel.debugSetImage(displayImage);
      addTearDown(() {
        displayImage?.dispose();
      });
      ffi.ffiModel.debugSetDisplayRect(const Rect.fromLTWH(0, 0, 1280, 720));
      canvas.onIosBitmapCommitted();
      await tester.pump();
      final resting = Offset(canvas.x, canvas.y);
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y, closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));

      await survivor.moveTo(const Offset(-650, 220));
      await tester.pump();
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
      await survivor.up();
      await tester.pump(const Duration(milliseconds: 200));
    });

    testWidgets(
        'locking during handoff settles immediately and stays drained after unlock',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      expect(canvas.x, lessThan(canvas.iosRestingDisplayTranslation.dx));

      canvas.setLocked(true);
      await tester.pump();
      final resting = Offset(canvas.x, canvas.y);
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y, closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));

      canvas.setLocked(false);
      await tester.pump();
      await survivor.moveTo(const Offset(-650, 220));
      await tester.pump();
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));

      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
    });

    testWidgets('locking and unlocking during initial pinch aborts it',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final pinch = await _startIosCanvasInitialPinch(tester);
      expect(canvas.scale, greaterThan(0.5));
      await _overscrollIosInitialPinch(tester, pinch.first, pinch.second);
      final scaleBeforeLock = canvas.scale;
      expect(canvas.x, lessThan(canvas.iosRestingDisplayTranslation.dx));

      canvas.setLocked(true);
      await tester.pump();
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y, closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));
      final resting = Offset(canvas.x, canvas.y);

      canvas.setLocked(false);
      await tester.pump();
      await pinch.first.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleBeforeLock, 1e-6));
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));

      await pinch.first.up();
      await tester.pump();
      await pinch.second.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleBeforeLock, 1e-6));
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
      await pinch.second.up();
      await tester.pump();
    });

    testWidgets('viewport change during initial pinch aborts immediately',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final pinch = await _startIosCanvasInitialPinch(tester);
      await _overscrollIosInitialPinch(tester, pinch.first, pinch.second);
      final scaleNow = canvas.scale;
      expect(canvas.x, lessThan(canvas.iosRestingDisplayTranslation.dx));

      canvas.commitIosViewport(
        viewportSize: const Size(390, 560),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      await tester.pump();
      await tester.pump();
      expect(canvas.scale, closeTo(scaleNow, 1e-6));
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y, closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));
      final keyboardResting = Offset(canvas.x, canvas.y);

      await pinch.first.moveBy(const Offset(-25, 0));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleNow, 1e-6));
      expect(canvas.x, closeTo(keyboardResting.dx, 1e-6));
      expect(canvas.y, closeTo(keyboardResting.dy, 1e-6));

      tester.view.physicalSize = const Size(800, 390);
      canvas.commitIosViewport(
        viewportSize: const Size(800, 390),
        baseViewportSize: const Size(800, 390),
        windowOrientation: Orientation.landscape,
      );
      await tester.pump();
      await tester.pump();
      expect(canvas.scale, closeTo(scaleNow, 1e-6));
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y, closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));
      final rotatedResting = Offset(canvas.x, canvas.y);

      await pinch.first.up();
      await tester.pump();
      await pinch.second.moveBy(const Offset(-25, 0));
      await tester.pump();
      expect(canvas.scale, closeTo(scaleNow, 1e-6));
      expect(canvas.x, closeTo(rotatedResting.dx, 1e-6));
      expect(canvas.y, closeTo(rotatedResting.dy, 1e-6));
      await pinch.second.up();
      await tester.pump();
    });

    testWidgets('viewOnly still allows local pinch handoff pan',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      ffi.ffiModel.setTestViewOnly(true);
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      final xAfterPinch = canvas.x;
      expect(xAfterPinch, closeTo(-200, 1e-6));
      expect(canvas.y, closeTo(44, 1e-6));

      await survivor.moveTo(const Offset(200, 150));
      await tester.pump();
      expect(canvas.x, closeTo(xAfterPinch - 20, 1e-6));
      expect(canvas.y, closeTo(0, 1e-6));

      await survivor.up();
      await tester.pump();
    });

    testWidgets('letterboxing still allows local pinch handoff pan',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: Offset.zero);
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(
        tester,
        first: const Offset(100, 650),
        second: const Offset(200, 650),
      );
      final xAfterPinch = canvas.x;
      expect(xAfterPinch, closeTo(-60, 1e-6));
      expect(canvas.y, closeTo(0, 1e-6));

      await survivor.moveTo(const Offset(200, 700));
      await tester.pump();
      expect(canvas.x, closeTo(xAfterPinch - 20, 1e-6));
      expect(canvas.y, closeTo(44, 1e-6));

      await survivor.up();
      await tester.pump();
    });

    testWidgets(
        'floating occlusion ends handoff without snap-back until release',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      final overscrolledX = canvas.x;
      expect(overscrolledX, lessThan(canvas.iosRestingDisplayTranslation.dx));

      const blocker = Rect.fromLTWH(-720, 180, 80, 80);
      ffi.cursorModel.addBlockedRect(blocker);
      await survivor.moveTo(const Offset(-710, 200));
      await tester.pump();
      expect(canvas.x, closeTo(overscrolledX, 1e-6));
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(overscrolledX, 1e-6));

      ffi.cursorModel.removeBlockedRect(blocker);
      await survivor.moveTo(const Offset(-650, 200));
      await tester.pump();
      expect(canvas.x, closeTo(overscrolledX, 1e-6));

      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
    });

    testWidgets('occluded second finger rejects resume without pose jump',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      final xBefore = canvas.x;
      final yBefore = canvas.y;

      const blocker = Rect.fromLTWH(280, 180, 40, 40);
      ffi.cursorModel.addBlockedRect(blocker);
      final second = await tester.startGesture(const Offset(300, 200),
          kind: PointerDeviceKind.touch, pointer: 13);
      await tester.pump();
      expect(canvas.x, closeTo(xBefore, 1e-6));
      expect(canvas.y, closeTo(yBefore, 1e-6));

      await survivor.moveTo(const Offset(240, 180));
      await tester.pump();
      expect(canvas.x, closeTo(xBefore, 1e-6));
      expect(canvas.y, closeTo(yBefore, 1e-6));

      await second.up();
      await tester.pump();
      await survivor.up();
      await tester.pump();
      ffi.cursorModel.removeBlockedRect(blocker);
    });

    testWidgets(
        'two-finger tap right-clicks at current cursor, long press moves to tap',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(
        tester,
        scale: 390 / 1920,
        offset: const Offset(0, 200),
      );
      await _pumpIosCanvasRegion(tester, ffi);
      final cursor = ffi.cursorModel;
      final input = ffi.inputModel;
      const pointA = Offset(300, 340);
      const pointB = Offset(100, 260);
      final pixelA = cursor.getIosTapPixel(pointA);
      final pixelB = cursor.getIosTapPixel(pointB);
      expect(pixelA, isNotNull);
      expect(pixelB, isNotNull);
      expect(pixelB, isNot(equals(pixelA)));

      expect(await cursor.moveToIosRemotePixel(pixelA!), isTrue);
      final cursorAtA = cursor.offset;
      input.events.clear();

      await _twoFingerTapAt(tester, pointB);
      expect(cursor.offset, cursorAtA);
      expect(input.events, ['down right@1', 'up right@1']);

      input.events.clear();
      final hold = await tester.startGesture(pointB,
          kind: PointerDeviceKind.touch, pointer: 23);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump();
      expect(cursor.offset, pixelB);
      expect(input.events, hasLength(3));
      expect(input.events[0], startsWith('moveMouse '));
      expect(input.events[1], 'down right@1');
      expect(input.events[2], 'up right@1');
      await hold.up();
      await tester.pump();
    });

    testWidgets('two-finger right click respects letterbox and occlusion gates',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(
        tester,
        scale: 390 / 1920,
        offset: const Offset(0, 200),
      );
      await _pumpIosCanvasRegion(tester, ffi);
      final input = ffi.inputModel;
      const pointB = Offset(100, 260);
      const letterboxPoint = Offset(200, 600);

      await _twoFingerTapAt(tester, letterboxPoint);
      expect(input.events, isEmpty);

      const blocker = Rect.fromLTWH(80, 240, 40, 40);
      ffi.cursorModel.addBlockedRect(blocker);
      await _twoFingerTapAt(tester, pointB, firstPointer: 33, secondPointer: 34);
      expect(input.events, isEmpty);
      ffi.cursorModel.removeBlockedRect(blocker);
      await _twoFingerTapAt(tester, pointB, firstPointer: 35, secondPointer: 36);
      expect(input.events, ['down right@1', 'up right@1']);

      input.events.clear();
      ffi.ffiModel.setTestViewOnly(true);
      await _twoFingerTapAt(tester, pointB, firstPointer: 37, secondPointer: 38);
      expect(input.events, isEmpty);
      ffi.ffiModel.setTestViewOnly(false);

      ffi.ffiModel.waitForFirstImage.value = true;
      await _twoFingerTapAt(tester, pointB, firstPointer: 39, secondPointer: 40);
      expect(input.events, isEmpty);
      ffi.ffiModel.waitForFirstImage.value = false;
      await _twoFingerTapAt(tester, pointB, firstPointer: 41, secondPointer: 42);
      expect(input.events, ['down right@1', 'up right@1']);
    });

    testWidgets('permission revoke and restore drops two-finger right click',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(
        tester,
        scale: 390 / 1920,
        offset: const Offset(0, 200),
      );
      await _pumpIosCanvasRegion(tester, ffi);
      final input = ffi.inputModel;
      input.events.clear();
      const pointB = Offset(100, 260);
      final first = await tester.startGesture(pointB + const Offset(-15, 0),
          kind: PointerDeviceKind.touch, pointer: 31);
      await tester.pump();
      final second = await tester.startGesture(pointB + const Offset(15, 0),
          kind: PointerDeviceKind.touch, pointer: 32);
      await tester.pump();

      ffi.ffiModel.setTestViewOnly(true);
      await tester.pump();
      ffi.ffiModel.setTestViewOnly(false);
      await tester.pump();

      await second.up();
      await tester.pump();
      await first.up();
      await tester.pump();
      await tester.pump();
      expect(input.events, isEmpty);
    });

    testWidgets('permission revoke and restore stops old two-finger scroll',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(
        tester,
        scale: 390 / 1920,
        offset: const Offset(0, 200),
      );
      await _pumpIosCanvasRegion(tester, ffi);
      final input = ffi.inputModel;
      input.events.clear();
      final first = await tester.startGesture(const Offset(85, 260),
          kind: PointerDeviceKind.touch, pointer: 51);
      await tester.pump();
      final second = await tester.startGesture(const Offset(115, 260),
          kind: PointerDeviceKind.touch, pointer: 52);
      await tester.pump();
      await first.moveBy(const Offset(0, 40));
      await tester.pump();
      await second.moveBy(const Offset(0, 40));
      await tester.pump();
      await tester.pump();
      final scrollEvents =
          input.events.where((event) => event.startsWith('scroll')).toList();
      expect(scrollEvents, isNotEmpty);

      ffi.ffiModel.setTestViewOnly(true);
      await tester.pump();
      ffi.ffiModel.setTestViewOnly(false);
      await tester.pump();
      final scrollCount =
          input.events.where((event) => event.startsWith('scroll')).length;

      await first.moveBy(const Offset(0, 40));
      await tester.pump();
      await second.moveBy(const Offset(0, 40));
      await tester.pump();
      await tester.pump();
      expect(
        input.events.where((event) => event.startsWith('scroll')).length,
        scrollCount,
      );
      await first.up();
      await second.up();
      await tester.pump();
    });

    testWidgets('viewOnly keeps active initial pinch local', (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final pinch = await _startIosCanvasInitialPinch(tester);
      final scaleAfterPinch = canvas.scale;
      expect(scaleAfterPinch, greaterThan(0.5));

      ffi.ffiModel.setTestViewOnly(true);
      await tester.pump();
      expect(canvas.scale, closeTo(scaleAfterPinch, 1e-6));

      await pinch.second.moveTo(const Offset(260, 200));
      await tester.pump();
      expect(canvas.scale, greaterThan(scaleAfterPinch));

      final xBeforeHandoff = canvas.x;
      final yBeforeHandoff = canvas.y;
      await pinch.first.up();
      await tester.pump();
      await pinch.second.moveBy(const Offset(-20, 0));
      await tester.pump();
      expect(canvas.x, closeTo(xBeforeHandoff - 20, 1e-6));
      expect(canvas.y, closeTo(yBeforeHandoff, 1e-6));
      await pinch.second.up();
      await tester.pump();
    });

    testWidgets('viewOnly keeps active handoff pan local', (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      final xBefore = canvas.x;
      final yBefore = canvas.y;

      ffi.ffiModel.setTestViewOnly(true);
      await tester.pump();
      await survivor.moveBy(const Offset(-20, 0));
      await tester.pump();
      expect(canvas.x, closeTo(xBefore - 20, 1e-6));
      expect(canvas.y, closeTo(yBefore, 1e-6));
      await survivor.up();
      await tester.pump();
    });

    testWidgets('touch mode change settles overscrolled handoff immediately',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      expect(canvas.x, lessThan(canvas.iosRestingDisplayTranslation.dx));

      ffi.ffiModel.toggleTouchMode();
      await tester.pump();
      final resting = canvas.iosRestingDisplayTranslation;
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));

      await survivor.moveTo(const Offset(-650, 220));
      await tester.pump();
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
      await survivor.up();
      await tester.pump();
    });

    testWidgets(
        'relative mouse mode change settles overscrolled handoff immediately',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      expect(canvas.x, lessThan(canvas.iosRestingDisplayTranslation.dx));

      ffi.inputModel.relativeMouseMode.value = true;
      await tester.pump();
      final resting = canvas.iosRestingDisplayTranslation;
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));

      await survivor.moveTo(const Offset(-650, 220));
      await tester.pump();
      expect(canvas.x, closeTo(resting.dx, 1e-6));
      expect(canvas.y, closeTo(resting.dy, 1e-6));
      await survivor.up();
      await tester.pump();
    });

    testWidgets('duplicate touch during drain does not settle canvas early',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      final overscrolledX = canvas.x;
      expect(overscrolledX, lessThan(canvas.iosRestingDisplayTranslation.dx));

      const blocker = Rect.fromLTWH(280, 180, 40, 40);
      ffi.cursorModel.addBlockedRect(blocker);
      final third = await tester.startGesture(const Offset(300, 200),
          kind: PointerDeviceKind.touch, pointer: 13);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(overscrolledX, 1e-6));

      ffi.inputModel.notifyIosDuplicateTouch(13);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(overscrolledX, 1e-6));

      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x,
          closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y,
          closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));

      ffi.cursorModel.removeBlockedRect(blocker);
      await third.up();
      await tester.pump();
    });

    testWidgets(
        'viewOnly during pinch handoff drain settles on final lift',
        (tester) async {
      final ffi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      await _pumpIosCanvasRegion(tester, ffi);
      final canvas = ffi.canvasModel;
      final input = ffi.inputModel;
      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      final overscrolledX = canvas.x;
      expect(overscrolledX, lessThan(canvas.iosRestingDisplayTranslation.dx));

      const blocker = Rect.fromLTWH(-720, 180, 80, 80);
      ffi.cursorModel.addBlockedRect(blocker);
      await survivor.moveTo(const Offset(-710, 200));
      await tester.pump();
      expect(canvas.x, closeTo(overscrolledX, 1e-6));

      final eventCountBeforeViewOnly = input.events.length;
      ffi.ffiModel.setTestViewOnly(true);
      await tester.pump();
      expect(canvas.x, closeTo(overscrolledX, 1e-6));
      await survivor.moveTo(const Offset(-650, 220));
      await tester.pump();
      expect(canvas.x, closeTo(overscrolledX, 1e-6));
      expect(input.events.length, eventCountBeforeViewOnly);

      ffi.cursorModel.removeBlockedRect(blocker);
      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x,
          closeTo(canvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(canvas.y,
          closeTo(canvas.iosRestingDisplayTranslation.dy, 1e-6));
    });

    testWidgets(
        'mode switch after rebind clamps the new canvas only',
        (tester) async {
      final oldFfi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      final newFfi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      final oldCanvas = oldFfi.canvasModel;
      final newCanvas = newFfi.canvasModel;

      void overscroll(CanvasModel canvas) {
        canvas.update(0, 50, 500 / 1080);
        canvas.commitIosViewport(
          viewportSize: const Size(390, 800),
          baseViewportSize: const Size(390, 800),
          windowOrientation: Orientation.portrait,
        );
        canvas.panIos(28, 0, allowOverscroll: true);
      }

      overscroll(oldCanvas);
      final oldOverscrolledX = oldCanvas.x;
      expect(oldOverscrolledX,
          greaterThan(oldCanvas.iosRestingDisplayTranslation.dx));

      await _pumpIosCanvasRegion(tester, oldFfi);
      await _pumpIosCanvasRegion(tester, newFfi);

      overscroll(newCanvas);
      final newOverscrolledX = newCanvas.x;
      expect(newOverscrolledX,
          greaterThan(newCanvas.iosRestingDisplayTranslation.dx));

      newFfi.ffiModel.toggleTouchMode();
      await tester.pump();

      expect(newCanvas.x,
          closeTo(newCanvas.iosRestingDisplayTranslation.dx, 1e-6));
      expect(newCanvas.y,
          closeTo(newCanvas.iosRestingDisplayTranslation.dy, 1e-6));
      expect(oldCanvas.x, oldOverscrolledX);
    });

    testWidgets(
        'normal lift after rebind snaps back the new canvas only',
        (tester) async {
      final oldFfi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      final newFfi = await _prepareIosCanvasTestFFI(tester,
          scale: 0.5, offset: const Offset(-100, 100));
      final oldCanvas = oldFfi.canvasModel;
      final newCanvas = newFfi.canvasModel;

      void overscroll(CanvasModel canvas) {
        canvas.update(0, 50, 500 / 1080);
        canvas.commitIosViewport(
          viewportSize: const Size(390, 800),
          baseViewportSize: const Size(390, 800),
          windowOrientation: Orientation.portrait,
        );
        canvas.panIos(28, 0, allowOverscroll: true);
      }

      overscroll(oldCanvas);
      final oldOverscrolledX = oldCanvas.x;
      final oldOverscrolledY = oldCanvas.y;
      expect(oldOverscrolledX,
          greaterThan(oldCanvas.iosRestingDisplayTranslation.dx));

      await _pumpIosCanvasRegion(tester, oldFfi);
      await _pumpIosCanvasRegion(tester, newFfi);

      final survivor = await _startIosCanvasPinchHandoff(tester);
      await survivor.moveTo(const Offset(-700, 200));
      await tester.pump();
      final restingX = newCanvas.iosRestingDisplayTranslation.dx;
      final restingY = newCanvas.iosRestingDisplayTranslation.dy;
      expect(newCanvas.x, lessThan(restingX));
      await tester.pump(const Duration(milliseconds: 200));
      expect(newCanvas.x, lessThan(restingX));

      await survivor.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(newCanvas.x, closeTo(restingX, 1e-6));
      expect(newCanvas.y, closeTo(restingY, 1e-6));
      expect(oldCanvas.x, oldOverscrolledX);
      expect(oldCanvas.y, oldOverscrolledY);
    });
  });

  group('iOS Magic Mouse touch dedup', () {
    test('mouse-first matches one synthesized touch once', () {
      final dedup = IosMouseTouchDedup();
      dedup.recordForwardedMouseDown(
        pointer: 7,
        position: const Offset(100, 100),
        timeStamp: ms(1000),
      );
      expect(
          dedup.isDuplicateTouch(
              pointer: 3,
              position: const Offset(108, 100),
              timeStamp: ms(1010)),
          isTrue);
      // The mouse candidate was consumed: a nearby genuine touch is kept.
      expect(
          dedup.isDuplicateTouch(
              pointer: 4,
              position: const Offset(108, 100),
              timeStamp: ms(1012)),
          isFalse);
    });

    test('mouse-first ignores far or late touches and is time based', () {
      final dedup = IosMouseTouchDedup();
      dedup.recordForwardedMouseDown(
        pointer: 7,
        position: const Offset(100, 100),
        timeStamp: ms(1000),
      );
      // Outside the 16pt radius.
      expect(
          dedup.isDuplicateTouch(
              position: const Offset(120, 100), timeStamp: ms(1010)),
          isFalse);
      // A real touch far away is never swallowed.
      expect(
          dedup.isDuplicateTouch(
              position: const Offset(300, 300), timeStamp: ms(1010)),
          isFalse);
      // Out-of-order event timestamps within the window still match.
      expect(
          dedup.isDuplicateTouch(
              position: const Offset(100, 100), timeStamp: ms(990)),
          isTrue);
      dedup.recordForwardedMouseDown(
        pointer: 7,
        position: const Offset(100, 100),
        timeStamp: ms(1000),
      );
      // Outside the 40ms window (event timestamps, not wall clock).
      expect(
          dedup.isDuplicateTouch(
              position: const Offset(100, 100), timeStamp: ms(1041)),
          isFalse);
    });

    test('synthesized touch only needs the short time window', () {
      final dedup = IosMouseTouchDedup();
      dedup.recordForwardedMouseDown(
        pointer: 1,
        position: const Offset(10, 10),
        timeStamp: ms(500),
      );
      expect(
          dedup.isDuplicateTouch(
              position: const Offset(350, 350),
              timeStamp: ms(510),
              synthesized: true),
          isTrue);
      expect(
          dedup.isDuplicateTouch(
              position: const Offset(350, 350),
              timeStamp: ms(560),
              synthesized: true),
          isFalse);
    });

    test('touch-first mouse down consumes and revokes the touch candidate', () {
      final dedup = IosMouseTouchDedup();
      dedup.recordForwardedTouchDown(
        pointer: 9,
        position: const Offset(100, 100),
        timeStamp: ms(200),
      );
      expect(
        dedup.matchTouchForMouseDown(
            position: const Offset(104, 100), timeStamp: ms(210)),
        9,
      );
      // One-shot: a subsequent real mouse click is not swallowed.
      expect(
        dedup.matchTouchForMouseDown(
            position: const Offset(104, 100), timeStamp: ms(212)),
        isNull,
      );
    });

    test('touch-first only matches nearby and recent touches', () {
      final dedup = IosMouseTouchDedup();
      dedup.recordForwardedTouchDown(
        pointer: 9,
        position: const Offset(100, 100),
        timeStamp: ms(200),
      );
      expect(
        dedup.matchTouchForMouseDown(
            position: const Offset(140, 100), timeStamp: ms(210)),
        isNull,
      );
      expect(
        dedup.matchTouchForMouseDown(
            position: const Offset(100, 100), timeStamp: ms(300)),
        isNull,
      );
    });

    test('mouse up and cancel clear per-pointer pairing state', () {
      final dedup = IosMouseTouchDedup();
      expect(dedup.hasForwardedMouseDown, isFalse);
      dedup.recordForwardedMouseDown(
        pointer: 3,
        position: const Offset(1, 1),
        timeStamp: ms(0),
      );
      expect(dedup.hasForwardedMouseDown, isTrue);
      expect(dedup.consumeMouseUp(4), isFalse);
      expect(dedup.consumeMouseUp(3), isTrue);
      expect(dedup.consumeMouseUp(3), isFalse);
      expect(dedup.hasForwardedMouseDown, isFalse);

      dedup.recordForwardedTouchDown(
        pointer: 5,
        position: const Offset(2, 2),
        timeStamp: ms(10),
      );
      dedup.releaseTouch(5);
      // The touch-first candidate survives the lift so a physical down that
      // arrives right after can still confirm the duplicate.
      expect(
        dedup.matchTouchForMouseDown(
            position: const Offset(2, 2), timeStamp: ms(12)),
        5,
      );
    });

    test('touch-first candidate expires after the window', () {
      final dedup = IosMouseTouchDedup();
      dedup.recordForwardedTouchDown(
        pointer: 6,
        position: const Offset(3, 3),
        timeStamp: ms(100),
      );
      dedup.releaseTouch(6);
      expect(
        dedup.matchTouchForMouseDown(
            position: const Offset(3, 3), timeStamp: ms(200)),
        isNull,
      );
    });
  });

  group('iOS floating button hold', () {
    test('fast release while syncing the cursor never sends up before down',
        () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final syncGate = Completer<void>();
      const round = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      final controller = IosFloatingHoldController(
        queue: queue,
        captureRound: () => round,
        isRoundAlive: (value) => value == round,
        syncCursorPosition: (value) async {
          events.add('sync@${value.rustConnectionRound}');
          await syncGate.future;
        },
        tapDown: (value) async {
          events.add('down@${value.rustConnectionRound}');
        },
        tapUp: (value) async {
          events.add('up@${value.rustConnectionRound}');
        },
      );

      controller.startHold();
      await pumpEventQueue();
      expect(events, ['sync@1']);

      controller.release();
      syncGate.complete();
      await queue.idle;

      expect(events, ['sync@1']);
      expect(controller.holdActive, isFalse);
    });

    test('committed hold releases after its down in the serial queue',
        () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final gate = Completer<void>();
      const round = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      final controller = IosFloatingHoldController(
        queue: queue,
        captureRound: () => round,
        isRoundAlive: (value) => value == round,
        syncCursorPosition: (value) async {
          events.add('sync@${value.rustConnectionRound}');
          await gate.future;
        },
        tapDown: (value) async {
          events.add('down@${value.rustConnectionRound}');
        },
        tapUp: (value) async {
          events.add('up@${value.rustConnectionRound}');
        },
      );

      controller.startHold();
      await pumpEventQueue();
      gate.complete();
      await pumpEventQueue();
      expect(events, ['sync@1', 'down@1']);
      expect(controller.holdActive, isTrue);

      controller.release();
      await queue.idle;
      expect(events, ['sync@1', 'down@1', 'up@1']);
      expect(controller.holdActive, isFalse);
    });

    test('hold rechecks the captured round before sending down', () async {
      const original = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      const reconnect = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final syncGate = Completer<void>();
      var current = original;
      final controller = IosFloatingHoldController(
        queue: queue,
        captureRound: () => current,
        isRoundAlive: (round) => round == current,
        syncCursorPosition: (round) async {
          events.add('sync@${round.rustConnectionRound}');
          await syncGate.future;
        },
        tapDown: (round) async {
          events.add('down@${round.rustConnectionRound}');
        },
        tapUp: (round) async {
          events.add('up@${round.rustConnectionRound}');
        },
      );

      controller.startHold();
      await pumpEventQueue();
      current = reconnect;
      syncGate.complete();
      await queue.idle;

      expect(events, ['sync@1']);
      expect(controller.holdActive, isFalse);
    });

    test('committed hold never releases up into a replacement round',
        () async {
      const original = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      const reconnect = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      final queue = IosInputSerialQueue();
      final events = <String>[];
      var current = original;
      final controller = IosFloatingHoldController(
        queue: queue,
        captureRound: () => current,
        isRoundAlive: (round) => round == current,
        syncCursorPosition: (round) async {
          events.add('sync@${round.rustConnectionRound}');
        },
        tapDown: (round) async {
          events.add('down@${round.rustConnectionRound}');
        },
        tapUp: (round) async {
          events.add('up@${round.rustConnectionRound}');
        },
      );

      controller.startHold();
      await queue.idle;
      expect(events, ['sync@1', 'down@1']);

      current = reconnect;
      controller.release();
      await queue.idle;

      expect(events, ['sync@1', 'down@1']);
      expect(controller.holdActive, isFalse);
    });

    test('quick tap captures its round before the serial queue action',
        () async {
      const original = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      const reconnect = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final syncGate = Completer<void>();
      var current = original;
      final controller = IosFloatingHoldController(
        queue: queue,
        captureRound: () => current,
        isRoundAlive: (round) => round == current,
        syncCursorPosition: (round) async {
          events.add('sync@${round.rustConnectionRound}');
          await syncGate.future;
        },
        tapDown: (round) async {
          events.add('down@${round.rustConnectionRound}');
        },
        tapUp: (round) async {
          events.add('up@${round.rustConnectionRound}');
        },
      );

      final quickTap = controller.quickTap();
      await pumpEventQueue();
      current = reconnect;
      syncGate.complete();
      await quickTap;

      expect(events, ['sync@1']);
    });

    test('committed quick tap never releases up into a replacement round',
        () async {
      const original = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      const reconnect = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      final queue = IosInputSerialQueue();
      final events = <String>[];
      var current = original;
      final controller = IosFloatingHoldController(
        queue: queue,
        captureRound: () => current,
        isRoundAlive: (round) => round == current,
        syncCursorPosition: (round) async {
          events.add('sync@${round.rustConnectionRound}');
        },
        tapDown: (round) async {
          events.add('down@${round.rustConnectionRound}');
          current = reconnect;
        },
        tapUp: (round) async {
          events.add('up@${round.rustConnectionRound}');
        },
      );

      await controller.quickTap();

      expect(events, ['sync@1', 'down@1']);
    });
  });

  group('iOS floating mouse interaction epoch', () {
    const round = IosInputRound(
      sessionId: 'session-1',
      sessionGeneration: 1,
      iosReconnectEpoch: 0,
      rustConnectionRound: 1,
    );

    IosFloatingButtonController buildController(
      IosInputSerialQueue queue,
      List<String> events, {
      bool Function()? canControl,
      Completer<void>? downGate,
    }) {
      return IosFloatingButtonController(
        queue: queue,
        canControl: canControl ?? () => true,
        isRoundAlive: (value) => value == round,
        sendDown: (value, button) async {
          events.add('down-start ${button.name}@${value.rustConnectionRound}');
          if (downGate != null) {
            await downGate.future;
          }
          events.add('down-end ${button.name}@${value.rustConnectionRound}');
        },
        sendUp: (value, button) async {
          events.add('up ${button.name}@${value.rustConnectionRound}');
        },
      );
    }

    test('hide or collapse invalidates a queued down before FFI', () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final blocker = Completer<void>();
      queue.enqueue(() => blocker.future);
      final controller = buildController(queue, events);

      controller.down(MouseButtons.left, round, prepare: () async {
        events.add('prepare');
        return true;
      });
      controller.invalidate();
      blocker.complete();
      await queue.idle;

      expect(events, isEmpty);
    });

    test('invalidate while preparing stops the pending down', () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final prepareGate = Completer<void>();
      final controller = buildController(queue, events);

      controller.down(MouseButtons.left, round, prepare: () async {
        await prepareGate.future;
        return true;
      });
      await pumpEventQueue();
      controller.invalidate();
      prepareGate.complete();
      await queue.idle;

      expect(events, isEmpty);
    });

    test('invalidate releases a committed button on its original round',
        () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      var canControl = true;
      final controller = buildController(
        queue,
        events,
        canControl: () => canControl,
      );

      controller.down(MouseButtons.left, round, prepare: () async => true);
      await queue.idle;
      expect(events, ['down-start left@1', 'down-end left@1']);

      canControl = false;
      controller.invalidate();
      await queue.idle;
      expect(
        events,
        ['down-start left@1', 'down-end left@1', 'up left@1'],
      );
    });

    test('invalidate during FFI down releases after the down returns',
        () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final downGate = Completer<void>();
      final controller = buildController(
        queue,
        events,
        downGate: downGate,
      );

      controller.down(MouseButtons.left, round, prepare: () async => true);
      await pumpEventQueue();
      expect(events, ['down-start left@1']);

      controller.invalidate();
      await pumpEventQueue();
      expect(events, ['down-start left@1']);

      downGate.complete();
      await queue.idle;
      expect(
        events,
        ['down-start left@1', 'down-end left@1', 'up left@1'],
      );
    });

    test('fast tap emits down then up even when up arrives first', () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final blocker = Completer<void>();
      queue.enqueue(() => blocker.future);
      final controller = buildController(queue, events);

      controller.down(MouseButtons.left, round, prepare: () async {
        events.add('prepare');
        return true;
      });
      controller.up(MouseButtons.left);
      blocker.complete();
      await queue.idle;

      expect(
        events,
        ['prepare', 'down-start left@1', 'down-end left@1', 'up left@1'],
      );
    });

    test('hiding and immediately pressing again keeps the new press', () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final blocker = Completer<void>();
      queue.enqueue(() => blocker.future);
      final controller = buildController(queue, events);

      controller.down(MouseButtons.left, round, prepare: () async => true);
      controller.invalidate();
      controller.down(MouseButtons.left, round, prepare: () async => true);
      blocker.complete();
      await queue.idle;

      expect(events, ['down-start left@1', 'down-end left@1']);

      controller.up(MouseButtons.left);
      await queue.idle;
      expect(
        events,
        ['down-start left@1', 'down-end left@1', 'up left@1'],
      );
    });

    test('cross-round overwrite still releases each press on its own round',
        () async {
      const roundA = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      const roundB = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final controller = IosFloatingButtonController(
        queue: queue,
        canControl: () => true,
        isRoundAlive: (value) => value == roundA || value == roundB,
        sendDown: (value, button) async {
          events.add('down ${button.name}@${value.rustConnectionRound}');
        },
        sendUp: (value, button) async {
          events.add('up ${button.name}@${value.rustConnectionRound}');
        },
      );

      controller.down(MouseButtons.left, roundA, prepare: () async => true);
      await queue.idle;
      controller.down(MouseButtons.left, roundB, prepare: () async => true);
      await queue.idle;
      expect(events, ['down left@1', 'down left@2']);

      controller.invalidate();
      await queue.idle;
      expect(
        events,
        ['down left@1', 'down left@2', 'up left@1', 'up left@2'],
      );
    });

    test('pointer-bound up releases only its own press token and round',
        () async {
      const roundA = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 1,
        iosReconnectEpoch: 0,
        rustConnectionRound: 1,
      );
      const roundB = IosInputRound(
        sessionId: 'session-1',
        sessionGeneration: 2,
        iosReconnectEpoch: 1,
        rustConnectionRound: 2,
      );
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final controller = IosFloatingButtonController(
        queue: queue,
        canControl: () => true,
        isRoundAlive: (value) => value == roundA || value == roundB,
        sendDown: (value, button) async {
          events.add('down ${button.name}@${value.rustConnectionRound}');
        },
        sendUp: (value, button) async {
          events.add('up ${button.name}@${value.rustConnectionRound}');
        },
      );

      final tokenA = controller.down(
        MouseButtons.left,
        roundA,
        prepare: () async => true,
      );
      final tokenB = controller.down(
        MouseButtons.left,
        roundB,
        prepare: () async => true,
      );
      expect(tokenA, isNot(tokenB));
      await queue.idle;
      expect(events, ['down left@1', 'down left@2']);

      controller.up(MouseButtons.left, token: tokenA);
      await queue.idle;
      expect(events, ['down left@1', 'down left@2', 'up left@1']);

      controller.up(MouseButtons.left, token: tokenB);
      await queue.idle;
      expect(
        events,
        ['down left@1', 'down left@2', 'up left@1', 'up left@2'],
      );
    });

    test('pointer tracker keeps same-button pointers independent', () {
      final tracker = IosFloatingPointerTracker();
      tracker.down(1, MouseButtons.left, 11);
      tracker.down(2, MouseButtons.left, 12);
      expect(tracker.holds(MouseButtons.left), isTrue);

      final first = tracker.up(1);
      expect(first?.token, 11);
      expect(tracker.holds(MouseButtons.left), isTrue);

      final second = tracker.up(2);
      expect(second?.token, 12);
      expect(tracker.holds(MouseButtons.left), isFalse);
      expect(tracker.up(2), isNull);
    });

    test('null-token touch up does not release another touch press', () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final controller = buildController(queue, events);
      final token = controller.down(
        MouseButtons.left,
        round,
        prepare: () async => true,
      );
      await queue.idle;
      expect(events, ['down-start left@1', 'down-end left@1']);

      final tracker = IosFloatingPointerTracker();
      tracker.down(1, MouseButtons.left, null);
      tracker.down(2, MouseButtons.left, token);

      final ignored = tracker.upWithToken(1);
      expect(ignored, isNull);
      expect(tracker.holds(MouseButtons.left), isTrue);
      controller.up(MouseButtons.left, token: ignored?.token, strict: true);
      await queue.idle;
      expect(events, ['down-start left@1', 'down-end left@1']);
      expect(tracker.holds(MouseButtons.left), isTrue);

      final held = tracker.upWithToken(2);
      expect(held?.token, token);
      expect(tracker.holds(MouseButtons.left), isFalse);
      controller.up(MouseButtons.left, token: held?.token, strict: true);
      await queue.idle;
      expect(events, ['down-start left@1', 'down-end left@1', 'up left@1']);
    });

    test('strict up never falls back to the latest press', () async {
      final queue = IosInputSerialQueue();
      final events = <String>[];
      final controller = buildController(queue, events);
      final token = controller.down(
        MouseButtons.left,
        round,
        prepare: () async => true,
      );
      await queue.idle;

      controller.up(MouseButtons.left, strict: true);
      await queue.idle;
      expect(events, ['down-start left@1', 'down-end left@1']);

      controller.up(MouseButtons.left, token: token, strict: true);
      await queue.idle;
      expect(events, ['down-start left@1', 'down-end left@1', 'up left@1']);
    });
  });

  group('iOS floating mouse init scheduling', () {
    testWidgets('post-frame init callback respects mounted', (tester) async {
      var calls = 0;
      scheduleFloatingMouseInit(
        isMounted: () => false,
        callback: () => calls++,
      );
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(calls, 0);

      scheduleFloatingMouseInit(
        isMounted: () => true,
        callback: () => calls++,
      );
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(calls, 1);
    });
  });

  group('iOS two-finger wheel remote hit', () {
    test('pan to pinch continuation does not replay consumed pan delta', () {
      final transition = iosPanToPinchTransition(
        baselineFocal: const Offset(200, 300),
        lastFrameFocal: const Offset(207, 300),
        lastFrameSpan: 100,
        lastFrameScale: 1.0,
        currentSpan: 120,
        scale: 1.2,
        initialSpan: 100,
      );
      expect(transition, isNotNull);
      expect(transition!.scaleFactor, closeTo(1.2, 1e-9));
      expect(transition.prevFocal, const Offset(207, 300));

      final result = computeIosTwoFingerPinchTransform(
        currentScale: 1.0,
        currentX: 0,
        currentY: 0,
        adjustY: 0,
        scaleFactor: transition.scaleFactor,
        minScale: 0.5,
        maxScale: 4.0,
        prevLocalFocal: transition.prevFocal,
        localFocal: const Offset(207, 300),
      );
      expect(result.x, closeTo(207 - 207 * 1.2, 1e-9));
      expect(result.x, isNot(closeTo(207 - 200 * 1.2, 1e-3)));
    });

    test('legacy two-finger aborts when viewport signature changes', () {
      expect(iosLegacyTwoFingerViewportChanged('landscape', 'landscape'),
          isFalse);
      expect(iosLegacyTwoFingerViewportChanged('landscape', 'portrait'),
          isTrue);
      expect(iosLegacyTwoFingerViewportChanged(null, 'portrait'), isFalse);
    });

    test('right and bottom edges do not dispatch wheel steps', () {
      const visible = Rect.fromLTWH(0, 0, 800, 600);
      bool hitsRemote(Offset local) =>
          isPointInIosRemoteRect(local, visible, visible);
      bool hits(Offset? first, Offset? second) => iosTwoFingerWheelHitsRemote(
            hitsRemote: hitsRemote,
            firstLocal: first,
            secondLocal: second,
          );

      expect(hits(const Offset(0, 0), const Offset(799.5, 599.5)), isTrue);
      expect(hits(const Offset(800, 100), const Offset(100, 100)), isFalse);
      expect(hits(const Offset(100, 600), const Offset(100, 100)), isFalse);

      var sends = 0;
      final accumulator = IosWheelAccumulator();
      final blocked = iosTwoFingerWheelSteps(
        hitsRemote: hits(const Offset(800, 100), const Offset(100, 100)),
        accumulator: accumulator,
        dy: 40,
        sensitivity: 1.0,
      );
      if (blocked != 0) sends++;
      expect(blocked, 0);
      expect(sends, 0);
      expect(accumulator.integral, 0);

      final allowed = iosTwoFingerWheelSteps(
        hitsRemote: hits(const Offset(100, 100), const Offset(799, 599)),
        accumulator: accumulator,
        dy: 40,
        sensitivity: 1.0,
      );
      if (allowed != 0) sends++;
      expect(allowed, 2);
      expect(sends, 1);
    });

    test('horizontal dx keeps sign and hit-remote gating', () {
      final accumulator = IosWheelAccumulator();
      expect(
        iosTwoFingerWheelSteps(
          hitsRemote: true,
          accumulator: accumulator,
          dy: 40,
          sensitivity: 1.0,
        ),
        2,
      );
      expect(
        iosTwoFingerWheelSteps(
          hitsRemote: true,
          accumulator: accumulator,
          dy: -24,
          sensitivity: 1.0,
        ),
        -1,
      );
      expect(accumulator.integral, closeTo(0.0, 1e-9));
      expect(
        iosTwoFingerWheelSteps(
          hitsRemote: false,
          accumulator: accumulator,
          dy: -80,
          sensitivity: 1.0,
        ),
        0,
      );
      expect(accumulator.integral, closeTo(0.0, 1e-9));
    });
  });

  group('iOS two-finger scroll intent resolution', () {
    test('remote scroll is kept when both fingers hit remote and can control',
        () {
      for (final intent in [
        IosTwoFingerIntent.verticalScroll,
        IosTwoFingerIntent.horizontalScroll,
      ]) {
        expect(
          resolveIosTwoFingerScrollIntent(
            intent: intent,
            hitsRemote: true,
            canControl: true,
            primaryAxisPannable: false,
          ),
          intent,
        );
        expect(
          resolveIosTwoFingerScrollIntent(
            intent: intent,
            hitsRemote: true,
            canControl: true,
            primaryAxisPannable: true,
          ),
          intent,
        );
      }
    });

    test('view-only canvas pans when zoomed, stays pending when not', () {
      for (final intent in [
        IosTwoFingerIntent.verticalScroll,
        IosTwoFingerIntent.horizontalScroll,
      ]) {
        expect(
          resolveIosTwoFingerScrollIntent(
            intent: intent,
            hitsRemote: true,
            canControl: false,
            primaryAxisPannable: true,
          ),
          IosTwoFingerIntent.pan,
        );
        expect(
          resolveIosTwoFingerScrollIntent(
            intent: intent,
            hitsRemote: true,
            canControl: false,
            primaryAxisPannable: false,
          ),
          IosTwoFingerIntent.pending,
        );
      }
    });

    test('off-remote two-finger drag pans when zoomed, stays pending when not',
        () {
      for (final intent in [
        IosTwoFingerIntent.verticalScroll,
        IosTwoFingerIntent.horizontalScroll,
      ]) {
        expect(
          resolveIosTwoFingerScrollIntent(
            intent: intent,
            hitsRemote: false,
            canControl: true,
            primaryAxisPannable: true,
          ),
          IosTwoFingerIntent.pan,
        );
        expect(
          resolveIosTwoFingerScrollIntent(
            intent: intent,
            hitsRemote: false,
            canControl: true,
            primaryAxisPannable: false,
          ),
          IosTwoFingerIntent.pending,
        );
      }
    });

    test('horizontal scroll without peer support pans or stays pending', () {
      expect(
        resolveIosTwoFingerScrollIntent(
          intent: IosTwoFingerIntent.horizontalScroll,
          hitsRemote: true,
          canControl: true,
          primaryAxisPannable: true,
          supportsHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pan,
      );
      expect(
        resolveIosTwoFingerScrollIntent(
          intent: IosTwoFingerIntent.horizontalScroll,
          hitsRemote: true,
          canControl: true,
          primaryAxisPannable: false,
          supportsHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pending,
      );
      expect(
        resolveIosTwoFingerScrollIntent(
          intent: IosTwoFingerIntent.horizontalScroll,
          hitsRemote: false,
          canControl: false,
          primaryAxisPannable: true,
          supportsHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pan,
      );
      expect(
        resolveIosTwoFingerScrollIntent(
          intent: IosTwoFingerIntent.horizontalScroll,
          hitsRemote: false,
          canControl: false,
          primaryAxisPannable: false,
          supportsHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pending,
      );
    });

    test('vertical scroll still works when horizontal scroll is unsupported',
        () {
      expect(
        resolveIosTwoFingerScrollIntent(
          intent: IosTwoFingerIntent.verticalScroll,
          hitsRemote: true,
          canControl: true,
          primaryAxisPannable: false,
          supportsHorizontalScroll: false,
        ),
        IosTwoFingerIntent.verticalScroll,
      );
      expect(
        resolveIosTwoFingerScrollIntent(
          intent: IosTwoFingerIntent.verticalScroll,
          hitsRemote: false,
          canControl: true,
          primaryAxisPannable: true,
          supportsHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pan,
      );
      expect(
        resolveIosTwoFingerScrollIntent(
          intent: IosTwoFingerIntent.verticalScroll,
          hitsRemote: false,
          canControl: true,
          primaryAxisPannable: false,
          supportsHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pending,
      );
    });
  });

  group('iOS two-finger pending blocked scroll', () {
    test('letterbox diagonal before entering remote never replays backlog', () {
      final blockedAfterLetterbox = iosTwoFingerPendingHadBlockedScrollUpdate(
        hadBlockedScroll: false,
        hitsRemote: false,
        canControl: true,
        classified: IosTwoFingerIntent.pending,
        resolved: IosTwoFingerIntent.pending,
      );
      expect(blockedAfterLetterbox, isTrue);

      final blockedAfterCommit = iosTwoFingerPendingHadBlockedScrollUpdate(
        hadBlockedScroll: blockedAfterLetterbox,
        hitsRemote: true,
        canControl: true,
        classified: IosTwoFingerIntent.horizontalScroll,
        resolved: IosTwoFingerIntent.horizontalScroll,
      );
      expect(blockedAfterCommit, isTrue);

      const accumulatedDelta = Offset(24, 24);
      const frameDelta = Offset(8, 0);
      expect(
        iosTwoFingerInitialScrollDelta(
          firstFrame: true,
          hadBlockedScroll: blockedAfterCommit,
          accumulatedDelta: accumulatedDelta.dx,
          frameDelta: frameDelta.dx,
        ),
        0.0,
      );
      expect(
        iosTwoFingerInitialScrollDelta(
          firstFrame: true,
          hadBlockedScroll: false,
          accumulatedDelta: accumulatedDelta.dx,
          frameDelta: frameDelta.dx,
        ),
        accumulatedDelta.dx,
      );

      final accumulator = IosWheelAccumulator();
      final crossingFrameDelta = iosTwoFingerInitialScrollDelta(
        firstFrame: true,
        hadBlockedScroll: blockedAfterCommit,
        accumulatedDelta: accumulatedDelta.dy,
        frameDelta: 21,
      );
      expect(
        iosTwoFingerWheelSteps(
          hitsRemote: true,
          accumulator: accumulator,
          dy: crossingFrameDelta,
          sensitivity: 1.0,
        ),
        0,
      );
      expect(accumulator.integral, 0.0);

      final followingFrameDelta = iosTwoFingerInitialScrollDelta(
        firstFrame: false,
        hadBlockedScroll: blockedAfterCommit,
        accumulatedDelta: accumulatedDelta.dy,
        frameDelta: 18,
      );
      expect(
        iosTwoFingerWheelSteps(
          hitsRemote: true,
          accumulator: accumulator,
          dy: followingFrameDelta,
          sensitivity: 1.0,
        ),
        1,
      );
    });

    test('letterbox touch-down zeroes the first scroll frame after crossing',
        () {
      const visible = Rect.fromLTWH(100, 0, 700, 600);
      bool hitsRemote(Offset local) =>
          isPointInIosRemoteRect(local, visible, visible);
      bool hits(Offset first, Offset second) => iosTwoFingerWheelHitsRemote(
            hitsRemote: hitsRemote,
            firstLocal: first,
            secondLocal: second,
          );

      var first = const Offset(99, 100);
      var second = const Offset(105, 200);
      expect(hits(first, second), isFalse);
      var blocked = iosTwoFingerInitialBlockedScroll(
        hitsRemote: hits(first, second),
        canControl: true,
      );
      expect(blocked, isTrue);

      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: (first + second) / 2,
        firstLocal: first,
        secondLocal: second,
      );

      var gesture = IosTwoFingerIntent.pending;
      var accumulatedDelta = Offset.zero;
      final accumulator = IosWheelAccumulator();

      int feed(Offset nextFirst, Offset nextSecond, Offset delta) {
        first = nextFirst;
        second = nextSecond;
        accumulatedDelta += delta;
        var firstFrame = false;
        if (gesture == IosTwoFingerIntent.pending) {
          final hitsNow = hits(first, second);
          final classified = tracker.classify(
            focalLocal: (first + second) / 2,
            firstLocal: first,
            secondLocal: second,
            isPrimaryAxisPannable: (_) => false,
          );
          final resolved = resolveIosTwoFingerScrollIntent(
            intent: classified,
            hitsRemote: hitsNow,
            canControl: true,
            primaryAxisPannable: false,
          );
          blocked = iosTwoFingerPendingHadBlockedScrollUpdate(
            hadBlockedScroll: blocked,
            hitsRemote: hitsNow,
            canControl: true,
            classified: classified,
            resolved: resolved,
          );
          if (resolved == IosTwoFingerIntent.pending) return 0;
          gesture = resolved;
          firstFrame = true;
        }
        if (gesture != IosTwoFingerIntent.horizontalScroll) return 0;
        final dx = iosTwoFingerInitialScrollDelta(
          firstFrame: firstFrame,
          hadBlockedScroll: blocked,
          accumulatedDelta: accumulatedDelta.dx,
          frameDelta: delta.dx,
        );
        return iosTwoFingerWheelSteps(
          hitsRemote: hits(first, second),
          accumulator: accumulator,
          dy: dx,
          sensitivity: 2.0,
        );
      }

      expect(feed(const Offset(109, 100), second, const Offset(10, 0)), 0);
      expect(gesture, IosTwoFingerIntent.pending);

      expect(
        feed(const Offset(115, 100), const Offset(111, 200),
            const Offset(6, 0)),
        0,
      );
      expect(gesture, IosTwoFingerIntent.horizontalScroll);
      expect(accumulatedDelta.dx, 16);
      expect(accumulator.integral, 0.0);

      expect(
        feed(const Offset(123, 100), const Offset(119, 200),
            const Offset(8, 0)),
        1,
      );
      expect(accumulator.integral, 0.0);
    });

    test('remote touch-down preserves first-frame accumulated delta', () {
      bool hitsRemote(Offset local) => local.dx >= 100;
      bool hits(Offset first, Offset second) => iosTwoFingerWheelHitsRemote(
            hitsRemote: hitsRemote,
            firstLocal: first,
            secondLocal: second,
          );
      const first = Offset(105, 100);
      const second = Offset(115, 200);
      expect(hits(first, second), isTrue);

      final blocked = iosTwoFingerInitialBlockedScroll(
        hitsRemote: hits(first, second),
        canControl: true,
      );
      expect(blocked, isFalse);
      expect(
        iosTwoFingerInitialScrollDelta(
          firstFrame: true,
          hadBlockedScroll: blocked,
          accumulatedDelta: 40,
          frameDelta: 10,
        ),
        40,
      );
      expect(
        iosTwoFingerInitialBlockedScroll(
          hitsRemote: true,
          canControl: false,
        ),
        isTrue,
      );
    });

    test('scroll blocked by view-only or off-remote is marked blocked', () {
      for (final hitsRemote in [true, false]) {
        for (final canControl in [true, false]) {
          if (hitsRemote && canControl) continue;
          expect(
            iosTwoFingerPendingHadBlockedScrollUpdate(
              hadBlockedScroll: false,
              hitsRemote: hitsRemote,
              canControl: canControl,
              classified: IosTwoFingerIntent.verticalScroll,
              resolved: IosTwoFingerIntent.pending,
            ),
            isTrue,
          );
        }
      }
    });

    test('off-remote unclassified drag marks blocked immediately', () {
      expect(
        iosTwoFingerPendingHadBlockedScrollUpdate(
          hadBlockedScroll: false,
          hitsRemote: false,
          canControl: true,
          classified: IosTwoFingerIntent.pan,
          resolved: IosTwoFingerIntent.pan,
        ),
        isTrue,
      );
      expect(
        iosTwoFingerPendingHadBlockedScrollUpdate(
          hadBlockedScroll: false,
          hitsRemote: true,
          canControl: true,
          classified: IosTwoFingerIntent.horizontalScroll,
          resolved: IosTwoFingerIntent.horizontalScroll,
        ),
        isFalse,
      );
    });
  });

  group('iOS two-finger scroll re-entry baseline', () {
    for (final intent in [
      IosTwoFingerIntent.verticalScroll,
      IosTwoFingerIntent.horizontalScroll,
    ]) {
      test('${intent.name} resets after leaving and re-entering remote', () {
        final accumulator = IosWheelAccumulator();
        var wasOffRemote = false;

        int feed({required bool hitsRemote, required double delta}) {
          final decision = iosTwoFingerScrollFrameDecision(
            hitsRemote: hitsRemote,
            wasOffRemote: wasOffRemote,
          );
          wasOffRemote = decision.nextWasOffRemote;
          if (decision.resetAccumulator) {
            accumulator.reset();
          }
          if (decision.suppress) {
            return 0;
          }
          return iosTwoFingerWheelSteps(
            hitsRemote: hitsRemote,
            accumulator: accumulator,
            dy: delta,
            sensitivity: 1.0,
          );
        }

        expect(feed(hitsRemote: true, delta: 48), 3);
        expect(accumulator.integral, 0.0);
        expect(feed(hitsRemote: true, delta: 8), 0);
        expect(accumulator.integral, closeTo(0.5, 1e-9));
        expect(wasOffRemote, isFalse);

        expect(feed(hitsRemote: false, delta: 8), 0);
        expect(accumulator.integral, 0.0);
        expect(wasOffRemote, isTrue);

        expect(feed(hitsRemote: true, delta: 21), 0);
        expect(accumulator.integral, 0.0);
        expect(wasOffRemote, isFalse);

        expect(feed(hitsRemote: true, delta: 8), 0);
        expect(accumulator.integral, closeTo(0.5, 1e-9));
        expect(feed(hitsRemote: true, delta: 8), 1);
        expect(accumulator.integral, 0.0);
      });
    }
  });

  group('iOS wheel mouse payload', () {
    Map<String, dynamic> Function(Map<String, dynamic>) modifiers({
      bool shift = false,
      bool ctrl = false,
      bool alt = false,
      bool command = false,
    }) {
      return (evt) {
        if (ctrl) evt['ctrl'] = 'true';
        if (shift) evt['shift'] = 'true';
        if (alt) evt['alt'] = 'true';
        if (command) evt['command'] = 'true';
        return evt;
      };
    }

    test('macOS horizontal wheel drops shift but keeps other modifiers', () {
      final payload = buildWheelMouseEventPayload(
        id: 'peer-1',
        y: 0,
        x: 2,
        expectedRound: 7,
        peerPlatform: kPeerPlatformMacOS,
        modify: modifiers(shift: true, ctrl: true, alt: true, command: true),
      );
      expect(payload.containsKey('shift'), isFalse);
      expect(payload['ctrl'], 'true');
      expect(payload['alt'], 'true');
      expect(payload['command'], 'true');
      expect(payload['x'], '2');
      expect(payload['y'], '0');
      expect(payload['expected_round'], '7');
      expect(payload['type'], 'wheel');
      expect(payload['id'], 'peer-1');
    });

    test('macOS vertical wheel keeps shift', () {
      final payload = buildWheelMouseEventPayload(
        id: 'peer-1',
        y: 2,
        peerPlatform: kPeerPlatformMacOS,
        modify: modifiers(shift: true),
      );
      expect(payload['shift'], 'true');
      expect(payload.containsKey('x'), isFalse);
    });

    test('Linux horizontal wheel keeps shift', () {
      final payload = buildWheelMouseEventPayload(
        id: 'peer-1',
        y: 0,
        x: 2,
        peerPlatform: kPeerPlatformLinux,
        modify: modifiers(shift: true),
      );
      expect(payload['shift'], 'true');
      expect(payload['x'], '2');
      expect(payload['y'], '0');
    });

    test('vertical-only wheel omits x and non-positive expected_round', () {
      final payload = buildWheelMouseEventPayload(
        id: 'peer-1',
        y: 1,
        expectedRound: 0,
        modify: modifiers(),
      );
      expect(payload.containsKey('x'), isFalse);
      expect(payload.containsKey('expected_round'), isFalse);
      expect(payload.keys.toSet(), {'id', 'type', 'y'});
    });
  });

  group('iOS two-finger initial scroll delta', () {
    test('first frame replays accumulated delta when not previously blocked',
        () {
      expect(
        iosTwoFingerInitialScrollDelta(
          firstFrame: true,
          hadBlockedScroll: false,
          accumulatedDelta: 40,
          frameDelta: 6,
        ),
        40,
      );
    });

    test('first frame after a blocked letterbox scroll zeroes delta', () {
      expect(
        iosTwoFingerInitialScrollDelta(
          firstFrame: true,
          hadBlockedScroll: true,
          accumulatedDelta: 40,
          frameDelta: 21,
        ),
        0.0,
      );
    });

    test('subsequent frames always use only frame delta', () {
      expect(
        iosTwoFingerInitialScrollDelta(
          firstFrame: false,
          hadBlockedScroll: false,
          accumulatedDelta: 40,
          frameDelta: 6,
        ),
        6,
      );
      expect(
        iosTwoFingerInitialScrollDelta(
          firstFrame: false,
          hadBlockedScroll: true,
          accumulatedDelta: 40,
          frameDelta: 6,
        ),
        6,
      );
    });
  });

  group('iOS two-finger classification without horizontal scroll', () {
    test('6.5pt horizontal move stays pending instead of panning', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(200, 250),
        secondLocal: const Offset(200, 350),
      );
      expect(
        tracker.classify(
          focalLocal: const Offset(206.5, 300),
          firstLocal: const Offset(206.5, 250),
          secondLocal: const Offset(206.5, 350),
          isPrimaryAxisPannable: (_) => true,
          enableHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pending,
      );
      expect(
        tracker.classify(
          focalLocal: const Offset(206.5, 300),
          firstLocal: const Offset(181.5, 250),
          secondLocal: const Offset(231.5, 350),
          isPrimaryAxisPannable: (_) => true,
          enableHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pinch,
      );
    });

    test('7.5pt horizontal move commits pan', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(200, 250),
        secondLocal: const Offset(200, 350),
      );
      expect(
        tracker.classify(
          focalLocal: const Offset(207.5, 300),
          firstLocal: const Offset(207.5, 250),
          secondLocal: const Offset(207.5, 350),
          isPrimaryAxisPannable: (_) => true,
          enableHorizontalScroll: false,
        ),
        IosTwoFingerIntent.pan,
      );
    });
  });

  group('iOS two-finger intent classification', () {
    test('centroid drift into scroll can still become pinch before first wheel',
        () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(150, 300),
        secondLocal: const Offset(250, 300),
      );
      // Centroid drifts down 7pt with only a 2pt span change: scroll wins first.
      expect(
        tracker.classify(
          focalLocal: const Offset(200, 307),
          firstLocal: const Offset(151, 307),
          secondLocal: const Offset(251, 307),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.verticalScroll,
      );
      // Spreading 20pt more clears both pinch thresholds before any wheel step.
      expect(
        tracker.isPinchIntent(
          focalLocal: const Offset(200, 307),
          firstLocal: const Offset(141, 307),
          secondLocal: const Offset(261, 307),
        ),
        isTrue,
      );
      expect(
        tracker.classify(
          focalLocal: const Offset(200, 307),
          firstLocal: const Offset(141, 307),
          secondLocal: const Offset(261, 307),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.pinch,
      );
    });

    test('pinch requires both a span threshold and centroid dominance', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(150, 300),
        secondLocal: const Offset(250, 300),
      );
      // 3pt span change is under the 4.5pt threshold for a 100pt baseline.
      expect(
        tracker.isPinchIntent(
          focalLocal: const Offset(200, 300),
          firstLocal: const Offset(148.5, 300),
          secondLocal: const Offset(251.5, 300),
        ),
        isFalse,
      );
      // 5pt span change with a 6pt centroid move fails 1.25 * |C|.
      expect(
        tracker.isPinchIntent(
          focalLocal: const Offset(206, 300),
          firstLocal: const Offset(152.5, 300),
          secondLocal: const Offset(257.5, 300),
        ),
        isFalse,
      );
      // 6pt span change with no centroid movement commits pinch.
      expect(
        tracker.isPinchIntent(
          focalLocal: const Offset(200, 300),
          firstLocal: const Offset(147, 300),
          secondLocal: const Offset(253, 300),
        ),
        isTrue,
      );
    });

    test('fingers moving apart along the line commit pinch immediately', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(250, 300),
        firstLocal: const Offset(150, 300),
        secondLocal: const Offset(350, 300),
      );
      // 3pt each way = 6pt total, below the 8pt threshold for a 200pt span.
      expect(
        tracker.isPinchIntent(
          focalLocal: const Offset(250, 300),
          firstLocal: const Offset(147, 300),
          secondLocal: const Offset(353, 300),
        ),
        isTrue,
      );
    });

    test('vertical scroll needs both fingers moving down at least 2pt', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(150, 300),
        secondLocal: const Offset(250, 300),
      );
      // Only one finger moved: centroid is 4.5pt, below the 6pt threshold.
      expect(
        tracker.classify(
          focalLocal: const Offset(200, 304.5),
          firstLocal: const Offset(150, 309),
          secondLocal: const Offset(250, 300),
          isPrimaryAxisPannable: (_) => true,
        ),
        IosTwoFingerIntent.pending,
      );
      // Both fingers moved down 4pt together: centroid is 4pt.
      expect(
        tracker.classify(
          focalLocal: const Offset(200, 304),
          firstLocal: const Offset(150, 304),
          secondLocal: const Offset(250, 304),
          isPrimaryAxisPannable: (_) => true,
        ),
        IosTwoFingerIntent.pending,
      );
      // Both fingers moved down 7pt: vertical scroll.
      expect(
        tracker.classify(
          focalLocal: const Offset(200, 307),
          firstLocal: const Offset(150, 307),
          secondLocal: const Offset(250, 307),
          isPrimaryAxisPannable: (_) => true,
        ),
        IosTwoFingerIntent.verticalScroll,
      );
    });

    test('pan requires a pannable primary axis', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(150, 300),
        secondLocal: const Offset(250, 300),
      );
      expect(
        tracker.classify(
          focalLocal: const Offset(206, 306),
          firstLocal: const Offset(156, 306),
          secondLocal: const Offset(256, 306),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.pending,
      );
      expect(
        tracker.classify(
          focalLocal: const Offset(206, 306),
          firstLocal: const Offset(156, 306),
          secondLocal: const Offset(256, 306),
          isPrimaryAxisPannable: (_) => true,
        ),
        IosTwoFingerIntent.pan,
      );
    });

    test('horizontal scroll needs both fingers moving horizontally at least 2pt',
        () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(200, 250),
        secondLocal: const Offset(200, 350),
      );
      // Only one finger moved: centroid is 4.5pt, below the 6pt threshold.
      expect(
        tracker.classify(
          focalLocal: const Offset(204.5, 300),
          firstLocal: const Offset(209, 250),
          secondLocal: const Offset(200, 350),
          isPrimaryAxisPannable: (_) => true,
        ),
        IosTwoFingerIntent.pending,
      );
      // Both fingers moved right 4pt together: centroid is 4pt.
      expect(
        tracker.classify(
          focalLocal: const Offset(204, 300),
          firstLocal: const Offset(204, 250),
          secondLocal: const Offset(204, 350),
          isPrimaryAxisPannable: (_) => true,
        ),
        IosTwoFingerIntent.pending,
      );
      // Both fingers moved right 7pt: horizontal scroll.
      expect(
        tracker.classify(
          focalLocal: const Offset(207, 300),
          firstLocal: const Offset(207, 250),
          secondLocal: const Offset(207, 350),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.horizontalScroll,
      );
      // Both fingers moved left 7pt: horizontal scroll in the reverse direction.
      expect(
        tracker.classify(
          focalLocal: const Offset(193, 300),
          firstLocal: const Offset(193, 250),
          secondLocal: const Offset(193, 350),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.horizontalScroll,
      );
    });

    test('horizontal scroll dominates vertical when |cx| >= 1.35 * |cy|', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(150, 300),
        secondLocal: const Offset(250, 300),
      );
      // |cx| = 10, |cy| = 7: 10 >= 1.35 * 7 = 9.45 -> horizontal scroll.
      expect(
        tracker.classify(
          focalLocal: const Offset(210, 307),
          firstLocal: const Offset(160, 307),
          secondLocal: const Offset(260, 307),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.horizontalScroll,
      );
      // |cx| = 7, |cy| = 10: 10 >= 1.35 * 7 = 9.45 -> vertical scroll.
      expect(
        tracker.classify(
          focalLocal: const Offset(207, 310),
          firstLocal: const Offset(157, 310),
          secondLocal: const Offset(257, 310),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.verticalScroll,
      );
      // |cx| = 10, |cy| = 8: neither axis clears 1.35x -> diagonal pan.
      expect(
        tracker.classify(
          focalLocal: const Offset(210, 308),
          firstLocal: const Offset(160, 308),
          secondLocal: const Offset(260, 308),
          isPrimaryAxisPannable: (_) => true,
        ),
        IosTwoFingerIntent.pan,
      );
    });

    test('horizontal scroll can still become pinch before first wheel', () {
      final tracker = IosTwoFingerGestureTracker();
      tracker.begin(
        focalLocal: const Offset(200, 300),
        firstLocal: const Offset(150, 300),
        secondLocal: const Offset(250, 300),
      );
      // Centroid drifts right 7pt with no span change: horizontal scroll wins.
      expect(
        tracker.classify(
          focalLocal: const Offset(207, 300),
          firstLocal: const Offset(157, 300),
          secondLocal: const Offset(257, 300),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.horizontalScroll,
      );
      // Spreading 20pt more clears both pinch thresholds before any wheel step.
      expect(
        tracker.isPinchIntent(
          focalLocal: const Offset(207, 300),
          firstLocal: const Offset(147, 300),
          secondLocal: const Offset(267, 300),
        ),
        isTrue,
      );
      expect(
        tracker.classify(
          focalLocal: const Offset(207, 300),
          firstLocal: const Offset(147, 300),
          secondLocal: const Offset(267, 300),
          isPrimaryAxisPannable: (_) => false,
        ),
        IosTwoFingerIntent.pinch,
      );
    });
  });

  group('iOS atomic two-finger pinch', () {
    test('zoom and pan keep the content point under the focal point', () {
      final result = computeIosTwoFingerPinchTransform(
        currentScale: 2.0,
        currentX: 10.0,
        currentY: 20.0,
        adjustY: 5.0,
        scaleFactor: 1.5,
        minScale: 1.0,
        maxScale: 4.0,
        prevLocalFocal: const Offset(100, 100),
        localFocal: const Offset(110, 105),
      );
      double toLocalX(double remoteX) => remoteX * result.scale + result.x;
      double toLocalY(double remoteY) =>
          remoteY * result.scale + result.y + 5.0;
      expect(toLocalX(45.0), closeTo(110.0, 1e-9));
      expect(toLocalY(37.5), closeTo(105.0, 1e-9));
      expect(result.scale, closeTo(3.0, 1e-9));
    });

    test('reversing after hitting min/max scale responds immediately', () {
      final atMax = computeIosTwoFingerPinchTransform(
        currentScale: 4.0,
        currentX: 0,
        currentY: 0,
        adjustY: 0,
        scaleFactor: 1.2,
        minScale: 1.0,
        maxScale: 4.0,
        prevLocalFocal: Offset.zero,
        localFocal: Offset.zero,
      );
      expect(atMax.scale, 4.0);
      final fromMax = computeIosTwoFingerPinchTransform(
        currentScale: atMax.scale,
        currentX: atMax.x,
        currentY: atMax.y,
        adjustY: 0,
        scaleFactor: 0.9,
        minScale: 1.0,
        maxScale: 4.0,
        prevLocalFocal: Offset.zero,
        localFocal: Offset.zero,
      );
      expect(fromMax.scale, closeTo(3.6, 1e-9));

      final atMin = computeIosTwoFingerPinchTransform(
        currentScale: 1.0,
        currentX: 0,
        currentY: 0,
        adjustY: 0,
        scaleFactor: 0.8,
        minScale: 1.0,
        maxScale: 4.0,
        prevLocalFocal: Offset.zero,
        localFocal: Offset.zero,
      );
      expect(atMin.scale, 1.0);
      final fromMin = computeIosTwoFingerPinchTransform(
        currentScale: atMin.scale,
        currentX: atMin.x,
        currentY: atMin.y,
        adjustY: 0,
        scaleFactor: 1.25,
        minScale: 1.0,
        maxScale: 4.0,
        prevLocalFocal: Offset.zero,
        localFocal: Offset.zero,
      );
      expect(fromMin.scale, closeTo(1.25, 1e-9));
    });
  });

  group('iOS wheel integration', () {
    test('16pt per step with fractional residue preserved', () {
      final accumulator = IosWheelAccumulator();
      expect(accumulator.add(5), 0);
      expect(accumulator.add(5), 0);
      expect(accumulator.add(6), 1);
      expect(accumulator.integral, closeTo(0.0, 1e-9));
      expect(accumulator.add(-8), 0);
      expect(accumulator.integral, closeTo(-0.5, 1e-9));
      expect(accumulator.add(-8), -1);
    });

    test('scroll sensitivity clamps down to 0.2x', () {
      IosRemoteInputSensitivity.update(scroll: 0.05, cursor: 0.05);
      expect(IosRemoteInputSensitivity.scrollMultiplier, 0.2);
      expect(IosRemoteInputSensitivity.cursorMultiplier, 0.2);
      IosRemoteInputSensitivity.update(scroll: 9, cursor: 9);
      expect(IosRemoteInputSensitivity.scrollMultiplier, 3.0);
      IosRemoteInputSensitivity.update(scroll: 1.0, cursor: 1.0);
    });

    test('large forward flick then small reverse drops positive backlog', () {
      final accumulator = IosWheelAccumulator();
      expect(accumulator.add(64), 4);
      expect(accumulator.add(-8), 0);
      expect(accumulator.integral, closeTo(-0.5, 1e-9));
    });
  });

  group('iOS slow cursor drag accumulation', () {
    test('fractional steps accumulate without losing movement', () {
      var position = const Offset(100, 100);
      var quantized = quantizeIosRemotePosition(position);
      for (var i = 0; i < 5; i++) {
        final step = advanceIosCursorPosition(
            position, position + const Offset(0.4, 0));
        position = step.position;
        quantized += step.delta;
      }
      expect(quantized.dx, 102);
      expect(quantized.dy, 100);
      expect(position.dx, closeTo(102.0, 1e-9));

      for (var i = 0; i < 5; i++) {
        final step = advanceIosCursorPosition(
            position, position + const Offset(-0.4, 0));
        position = step.position;
        quantized += step.delta;
      }
      expect(quantized.dx, 100);
      expect(position.dx, closeTo(100.0, 1e-9));
    });
  });

  group('iOS two-finger canvas lock policy', () {
    test('locked canvas keeps remote wheel scroll only', () {
      expect(
          iosTwoFingerIntentAllowedWithCanvasLock(
              canvasLocked: true,
              intent: IosTwoFingerIntent.verticalScroll),
          isTrue);
      expect(
          iosTwoFingerIntentAllowedWithCanvasLock(
              canvasLocked: true,
              intent: IosTwoFingerIntent.horizontalScroll),
          isTrue);
      expect(
          iosTwoFingerIntentAllowedWithCanvasLock(
              canvasLocked: true, intent: IosTwoFingerIntent.pan),
          isFalse);
      expect(
          iosTwoFingerIntentAllowedWithCanvasLock(
              canvasLocked: true, intent: IosTwoFingerIntent.pinch),
          isFalse);
      expect(
          iosTwoFingerIntentAllowedWithCanvasLock(
              canvasLocked: false, intent: IosTwoFingerIntent.pan),
          isTrue);
    });
  });

  group('iOS three-finger remote admission', () {
    test('letterboxed third finger does not start remote three-finger action',
        () {
      final h = MachineHarness(
        isAllowed: (local, global) => local.dx >= 100,
        isTwoFingerAllowed: (_, __) => true,
      );
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      h.move(1, const Offset(100, 112), 60);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);

      h.down(3, const Offset(20, 100), 100);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('threeFingerStart'), isEmpty);
      expect(h.machine.state, IosCanvasGestureState.drain);
    });

    test('unpermitted three fingers do not start remote gesture', () {
      final h = MachineHarness(
        isAllowed: (_, __) => false,
        isTwoFingerAllowed: (_, __) => true,
      );
      h.down(1, const Offset(100, 100), 0);
      h.down(2, const Offset(140, 100), 40);
      expect(h.machine.state, IosCanvasGestureState.twoMotion);
      h.down(3, const Offset(180, 100), 100);
      expect(h.target.ofType('twoFingerEnd'), hasLength(1));
      expect(h.target.ofType('threeFingerStart'), isEmpty);
    });
  });

  group('iOS relative drag letterboxing', () {
    test('started relative drag keeps sending deltas inside black bars',
        () async {
      final bridge = FakeBridge()
        ..relative = true
        ..blockedAt = ((local, global) => local.dx < 100)
        ..occludedAt = ((local, global) => false);
      final executor = IosCanvasGestureExecutor(bridge: bridge);
      executor.onPanStart(const Offset(200, 200), const Offset(200, 300));
      await executor.idle;
      executor.onPanUpdate(
          const Offset(50, 200), const Offset(50, 300), const Offset(-10, 0));
      await executor.idle;
      expect(bridge.events, contains('relative -10.0,0.0'));

      bridge.occludedAt = (local, global) => true;
      executor.onPanUpdate(
          const Offset(50, 200), const Offset(50, 300), const Offset(-5, 0));
      await executor.idle;
      expect(bridge.events.where((e) => e.startsWith('relative')), hasLength(1));
      executor.onPanEnd(const Offset(50, 200), const Offset(50, 300));
      await executor.idle;
    });
  });

  group('iOS reconnect round sync', () {
    Map<String, dynamic> ready(String round) => {
          'round': round,
          'secure': 'true',
          'direct': 'true',
          'stream_type': 'lan',
        };

    test('stale same-round ready is dropped while awaiting reconnect', () {
      final ffi = _RoundFakeFFI();
      final model = ffi.ffiModel;
      model.handleConnectionReadyEvent(ready('2'), 'peer');
      expect(model.rustConnectionRound, 2);
      expect(model.connectionRound, 0);

      model.onSessionReconnectRequested();
      model.onSessionReconnectRequested();
      expect(model.connectionRound, 2);
      expect(model.rustConnectionRound, 2);
      expect(model.isIosAwaitingRustReady, isTrue);

      // A permission event still carrying the previous round is dropped.
      model.updatePermission(
          {'name': 'permission', 'round': '2', 'audio': 'false'}, 'peer');
      expect(model.permissions['audio'], isNot(false));

      // A late ready for the already-published round must not clear the wait;
      // only a ready for a newer Rust round does.
      model.handleConnectionReadyEvent(ready('2'), 'peer');
      expect(model.rustConnectionRound, 2);
      expect(model.isIosAwaitingRustReady, isTrue);

      model.handleConnectionReadyEvent(ready('3'), 'peer');
      expect(model.rustConnectionRound, 3);
      expect(model.isIosAwaitingRustReady, isFalse);

      model.updatePermission(
          {'name': 'permission', 'round': '3', 'audio': 'false'}, 'peer');
      expect(model.permissions['audio'], isFalse);
      expect(ffi.fileModel.fileFetcher.isStaleResponse(3), isFalse);
    });

    test('ready(3) while Rust is connecting round 3 syncs to 3', () {
      final ffi = _RoundFakeFFI();
      final model = ffi.ffiModel;
      model.handleConnectionReadyEvent(ready('2'), 'peer');
      expect(model.rustConnectionRound, 2);

      model.onSessionReconnectRequested();
      expect(model.connectionRound, 1);
      expect(model.isIosAwaitingRustReady, isTrue);

      // Rust is already connecting round 3 and sends ready(3) after reconnect.
      model.handleConnectionReadyEvent(ready('3'), 'peer');
      expect(model.rustConnectionRound, 3);
      expect(model.isIosAwaitingRustReady, isFalse);
      expect(model.isRustRoundCurrent(3), isTrue);

      model.updatePermission(
          {'name': 'permission', 'round': '3', 'audio': 'false'}, 'peer');
      expect(model.permissions['audio'], isFalse);
      expect(ffi.fileModel.fileFetcher.isStaleResponse(3), isFalse);
    });

    test('stale ready(1) is dropped without updating connection type', () {
      final ffi = _RoundFakeFFI();
      final model = ffi.ffiModel;
      model.handleConnectionReadyEvent(ready('2'), 'peer');
      expect(model.rustConnectionRound, 2);
      expect(model.cachedPeerData.secure, isTrue);
      expect(model.cachedPeerData.direct, isTrue);
      expect(model.cachedPeerData.streamType, 'lan');
      ffi.qualityMonitorModel.data.loss = 'keep';

      model.handleConnectionReadyEvent({
        'round': '1',
        'secure': 'false',
        'direct': 'false',
        'stream_type': 'rdp',
      }, 'peer');

      expect(model.rustConnectionRound, 2);
      expect(model.cachedPeerData.secure, isTrue);
      expect(model.cachedPeerData.direct, isTrue);
      expect(model.cachedPeerData.streamType, 'lan');
      expect(ffi.qualityMonitorModel.data.loss, 'keep');
    });

    test('reused FfiModel accepts ready(1) for a new session', () {
      final ffi = _RoundFakeFFI();
      final model = ffi.ffiModel;
      model.handleConnectionReadyEvent(ready('2'), 'peer');
      expect(model.rustConnectionRound, 2);

      model.resetConnectionRoundsForNewSession();
      model.bumpConnectionRound();
      expect(model.rustConnectionRound, 0);
      expect(model.isIosAwaitingRustReady, isFalse);

      model.handleConnectionReadyEvent(ready('1'), 'peer');
      expect(model.rustConnectionRound, 1);
      expect(model.isIosAwaitingRustReady, isFalse);
      expect(model.isRustRoundCurrent(1), isTrue);
    });
  });
}

final _roundSessionId = UuidValue('00000000-0000-4000-8000-000000000042');

class _RoundFakeFFI implements FFI {
  @override
  UuidValue get sessionId => _roundSessionId;

  @override
  var connType = ConnType.terminal;

  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));

  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));

  @override
  late final FileModel fileModel = FileModel(WeakReference(this));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _canvasTestSessionId = UuidValue('00000000-0000-4000-8000-000000000043');

class _RecordingInputModel extends InputModel {
  _RecordingInputModel(WeakReference<FFI> parent) : super(parent);

  final List<String> events = <String>[];
  void Function(int pointer)? iosDuplicateTouchListener;

  @override
  void addIosDuplicateTouchListener(void Function(int pointer) listener) {
    iosDuplicateTouchListener = listener;
    super.addIosDuplicateTouchListener(listener);
  }

  @override
  void removeIosDuplicateTouchListener(void Function(int pointer) listener) {
    if (iosDuplicateTouchListener == listener) {
      iosDuplicateTouchListener = null;
    }
    super.removeIosDuplicateTouchListener(listener);
  }

  void notifyIosDuplicateTouch(int pointer) {
    iosDuplicateTouchListener?.call(pointer);
  }

  @override
  Future<void> moveMouse(double x, double y, {int? expectedRound}) async {
    events.add(
        'moveMouse ${x.toStringAsFixed(1)},${y.toStringAsFixed(1)}@${expectedRound ?? 0}');
  }

  @override
  Future<void> sendIosButton(String type, MouseButtons button,
      {int? expectedRound}) async {
    events.add('$type ${button.name}@${expectedRound ?? 0}');
  }

  @override
  Future<void> sendMouse(String type, MouseButtons button,
      {int? expectedRound}) async {
    events.add('$type ${button.name}@${expectedRound ?? 0}');
  }

  @override
  Future<void> scroll(int y, {int x = 0, int? expectedRound}) async {
    events.add('scroll y=$y x=$x@${expectedRound ?? 0}');
  }

  @override
  Future<void> sendMobileRelativeMouseMove(double dx, double dy,
      {int? expectedRound}) async {
    events.add(
        'relative ${dx.toStringAsFixed(1)},${dy.toStringAsFixed(1)}@${expectedRound ?? 0}');
  }
}

class _TestFfiModel extends FfiModel {
  _TestFfiModel(WeakReference<FFI> parent) : super(parent);

  bool _testViewOnly = false;

  @override
  bool get viewOnly => _testViewOnly;

  void setTestViewOnly(bool value) {
    if (_testViewOnly == value) return;
    _testViewOnly = value;
    notifyListeners();
  }
}

class _GatedCursorModel extends CursorModel {
  _GatedCursorModel(WeakReference<FFI> parent) : super(parent);

  Completer<void>? moveGate;

  @override
  Future<bool> move(double x, double y, {int? expectedRound}) async {
    final gate = moveGate;
    if (gate != null) {
      await gate.future;
    }
    return super.move(x, y, expectedRound: expectedRound);
  }
}

class _IosCanvasTestFFI implements FFI {
  _IosCanvasTestFFI({int width = 1920, int height = 1080}) {
    final display = Display()
      ..width = width
      ..height = height;
    ffiModel.pi.displays.add(display);
    ffiModel.pi.currentDisplay = 0;
  }

  @override
  UuidValue get sessionId => _canvasTestSessionId;

  @override
  var id = '';

  @override
  var connType = ConnType.terminal;

  @override
  bool closed = false;

  @override
  int get sessionGeneration => 1;

  @override
  late final _TestFfiModel ffiModel = _TestFfiModel(WeakReference(this));

  @override
  late final _GatedCursorModel cursorModel =
      _GatedCursorModel(WeakReference(this));

  @override
  late final _RecordingInputModel inputModel =
      _RecordingInputModel(WeakReference(this));

  @override
  late final CanvasModel canvasModel = CanvasModel(WeakReference(this));

  @override
  late final ImageModel imageModel = ImageModel(WeakReference(this));

  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

CanvasModel _overscrolledIosCanvas(_IosCanvasTestFFI ffi) {
  final canvas = ffi.canvasModel;
  canvas.update(0, 50, 500 / 1080);
  canvas.commitIosViewport(
    viewportSize: const Size(390, 800),
    baseViewportSize: const Size(390, 800),
    windowOrientation: Orientation.portrait,
  );
  canvas.panIos(28, 0, allowOverscroll: true);
  return canvas;
}

Future<_IosCanvasTestFFI> _prepareIosCanvasTestFFI(
  WidgetTester tester, {
  Size viewport = const Size(390, 800),
  Orientation orientation = Orientation.portrait,
  double scale = 0.5,
  Offset offset = Offset.zero,
}) async {
  final ffi = _IosCanvasTestFFI();
  ffi.ffiModel.pi.version = '1.3.0';
  ffi.ffiModel.pi.platform = kPeerPlatformLinux;
  ffi.ffiModel.pi.isSet.value = true;
  ffi.ffiModel.waitForFirstImage.value = false;
  ffi.ffiModel.debugSetRustRoundState(
    rustConnectionRound: 1,
    awaitingRustReady: false,
    connectionRoundMatchesReady: true,
  );
  ffi.ffiModel.debugSetDisplayRect(const Rect.fromLTWH(0, 0, 1920, 1080));
  ffi.ffiModel.toggleTouchMode();
  final image = await tester.runAsync(() async {
    final bytes = Uint8List(1920 * 1080 * 4);
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      bytes,
      1920,
      1080,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  });
  expect(image, isNotNull);
  ffi.imageModel.debugSetImage(image);
  addTearDown(() {
    image?.dispose();
  });
  final canvas = ffi.canvasModel;
  canvas.commitIosViewport(
    viewportSize: viewport,
    baseViewportSize: viewport,
    windowOrientation: orientation,
  );
  canvas.update(offset.dx, offset.dy, scale);
  return ffi;
}

Future<void> _pumpIosCanvasRegion(
  WidgetTester tester,
  _IosCanvasTestFFI ffi, {
  Size size = const Size(390, 800),
}) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    return null;
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData.fromView(tester.view),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: RawTouchGestureDetectorRegion(
          ffi: ffi,
          debugForceIosCanvasGestures: true,
          child: ColoredBox(
            color: const Color(0x00000000),
            child: SizedBox(width: size.width, height: size.height),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

Listener _iosRemoteListener(WidgetTester tester) {
  final finder = find.ancestor(
    of: find.byType(RawGestureDetector),
    matching: find.byType(Listener),
  );
  return tester
      .widgetList<Listener>(finder)
      .firstWhere((listener) => listener.onPointerDown != null);
}

Future<TestGesture> _startIosCanvasPinchHandoff(
  WidgetTester tester, {
  Offset first = const Offset(100, 200),
  Offset second = const Offset(200, 200),
  int firstPointer = 11,
  int secondPointer = 12,
}) async {
  final pinch = await _startIosCanvasInitialPinch(
    tester,
    first: first,
    second: second,
    firstPointer: firstPointer,
    secondPointer: secondPointer,
  );
  await pinch.first.up();
  await tester.pump();
  return pinch.second;
}

Future<({TestGesture first, TestGesture second})> _startIosCanvasInitialPinch(
  WidgetTester tester, {
  Offset first = const Offset(100, 200),
  Offset second = const Offset(200, 200),
  int firstPointer = 11,
  int secondPointer = 12,
}) async {
  final firstGesture = await tester.startGesture(first,
      kind: PointerDeviceKind.touch, pointer: firstPointer);
  final secondGesture = await tester.startGesture(second,
      kind: PointerDeviceKind.touch, pointer: secondPointer);
  await tester.pump();
  await firstGesture.moveTo(first - const Offset(20, 0));
  await tester.pump();
  await secondGesture.moveTo(second + const Offset(20, 0));
  await tester.pump();
  return (first: firstGesture, second: secondGesture);
}

Future<void> _overscrollIosInitialPinch(
  WidgetTester tester,
  TestGesture first,
  TestGesture second, {
  Offset firstStart = const Offset(80, 200),
  Offset secondStart = const Offset(220, 200),
  int steps = 20,
  double step = 60,
}) async {
  var firstPos = firstStart;
  var secondPos = secondStart;
  for (var i = 0; i < steps; i++) {
    firstPos -= Offset(step, 0);
    await first.moveTo(firstPos);
    secondPos -= Offset(step, 0);
    await second.moveTo(secondPos);
    await tester.pump();
  }
}

Future<void> _twoFingerTapAt(
  WidgetTester tester,
  Offset point, {
  int firstPointer = 31,
  int secondPointer = 32,
}) async {
  final first = await tester.startGesture(point + const Offset(-15, 0),
      kind: PointerDeviceKind.touch, pointer: firstPointer);
  final second = await tester.startGesture(point + const Offset(15, 0),
      kind: PointerDeviceKind.touch, pointer: secondPointer);
  await tester.pump();
  await second.up();
  await tester.pump();
  await first.up();
  await tester.pump();
  await tester.pump();
}

class _TogglingRecognizer extends OneSequenceGestureRecognizer {
  bool eager = true;

  void acceptPointer(int pointer) {
    resolvePointer(pointer, GestureDisposition.accepted);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    if (eager) {
      resolve(GestureDisposition.accepted);
    }
  }

  @override
  void handleEvent(PointerEvent event) {}

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'toggling';

  @override
  void acceptGesture(int pointer) {}

  @override
  void rejectGesture(int pointer) {
    stopTrackingPointer(pointer);
  }
}

class _ManualArenaRecognizer extends IosCanvasGestureRecognizer {
  _ManualArenaRecognizer({
    required super.target,
    required super.isAllowed,
    super.isTwoFingerAllowed,
    super.onPointerCancel,
    super.onArenaRejected,
    super.onPointerReleased,
  });

  void addDown(PointerDownEvent event) => addAllowedPointer(event);

  void feed(PointerEvent event) => handleEvent(event);

  void acceptPointer(int pointer) => acceptGesture(pointer);
}
