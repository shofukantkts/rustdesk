import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/common/widgets/remote_input.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/utils/ios_canvas_geometry.dart';
import 'package:flutter_hbb/utils/image.dart';
import 'package:uuid/uuid.dart';

final _geometrySessionId =
    UuidValue('00000000-0000-4000-8000-000000000099');

class _GeometryFakeFFI implements FFI {
  _GeometryFakeFFI({int width = 1920, int height = 1080}) {
    final display = Display()
      ..width = width
      ..height = height;
    ffiModel.pi.displays.add(display);
    ffiModel.pi.currentDisplay = 0;
  }

  @override
  UuidValue get sessionId => _geometrySessionId;

  @override
  var connType = ConnType.terminal;

  @override
  bool closed = false;

  @override
  int get sessionGeneration => 1;

  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));

  @override
  late final CursorModel cursorModel = CursorModel(WeakReference(this));

  @override
  late final InputModel inputModel = InputModel(WeakReference(this));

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

CanvasModel _overscrolledCanvas(_GeometryFakeFFI ffi) {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('iOS canvas resting and overscroll bounds', () {
    test('portrait Y keeps valid top when scaled height is 500/800/900', () {
      final short = iosRestingAxisBounds(
        viewportAxis: 800,
        scaledAxis: 500,
        isVertical: true,
        isPortrait: true,
      );
      expect(short.min, 0);
      expect(short.max, 300);

      final exact = iosRestingAxisBounds(
        viewportAxis: 800,
        scaledAxis: 800,
        isVertical: true,
        isPortrait: true,
      );
      expect(exact.min, 0);
      expect(exact.max, 0);

      final tall = iosRestingAxisBounds(
        viewportAxis: 800,
        scaledAxis: 900,
        isVertical: true,
        isPortrait: true,
      );
      expect(tall.min, -100);
      expect(tall.max, 0);
    });

    test('portrait X and landscape Y overscroll gap capped at 28pt / 10%', () {
      expect(iosOverscrollGap(390), 28.0);
      expect(iosOverscrollGap(200), closeTo(20.0, 1e-9));
      expect(iosOverscrollGap(0), 0.0);

      for (final scaled in <double>[300, 390, 500]) {
        final resting = iosRestingAxisBounds(
          viewportAxis: 390,
          scaledAxis: scaled,
          isVertical: false,
          isPortrait: true,
        );
        final active = iosAxisBounds(
          viewportAxis: 390,
          scaledAxis: scaled,
          isVertical: false,
          isPortrait: true,
          allowOverscroll: true,
        );
        expect(active.min, closeTo(resting.min - 28.0, 1e-9));
        expect(active.max, closeTo(resting.max + 28.0, 1e-9));
      }

      final portraitY = iosAxisBounds(
        viewportAxis: 800,
        scaledAxis: 500,
        isVertical: true,
        isPortrait: true,
        allowOverscroll: true,
      );
      expect(portraitY.min, 0);
      expect(portraitY.max, 300);

      final landscapeX = iosAxisBounds(
        viewportAxis: 844,
        scaledAxis: 600,
        isVertical: false,
        isPortrait: false,
        allowOverscroll: true,
      );
      expect(landscapeX.min, closeTo((844 - 600) / 2.0, 1e-9));
      expect(landscapeX.max, closeTo((844 - 600) / 2.0, 1e-9));

      final landscapeY = iosAxisBounds(
        viewportAxis: 390,
        scaledAxis: 500,
        isVertical: true,
        isPortrait: false,
        allowOverscroll: true,
      );
      expect(landscapeY.min, closeTo(-110 - 28, 1e-9));
      expect(landscapeY.max, closeTo(0 + 28, 1e-9));
    });

    test('clampIosCanvasTranslation clamps each axis independently', () {
      final clamped = clampIosCanvasTranslation(
        translation: const Offset(500, -500),
        viewportSize: const Size(390, 800),
        scaledDisplaySize: const Size(600, 500),
        isPortrait: true,
        allowOverscroll: true,
      );
      // Portrait X: free=-210, resting [-210,0], gap 28 -> [-238, 28].
      expect(clamped.dx, 28);
      // Portrait Y: free=300, resting [0,300], never overscrolls.
      expect(clamped.dy, 0);
    });
  });

  group('iOS logical display scale limits', () {
    const portrait = Size(390, 844);
    const landscape = Size(844, 390);

    test('fit0 is based on baseline safe viewport for all bitmap sizes', () {
      const cases = <(int, int, double, double, double)>[
        (1920, 1080, 0.203125, 0.3611111111, 0.0),
        (1920, 1200, 0.203125, 0.325, 0.0),
        (3840, 2160, 0.1015625, 0.1805555556, 0.0),
      ];
      for (final (w, h, expectedPortrait, expectedLandscape, _) in cases) {
        final d = iosLogicalDisplaySize(
          bitmapWidth: w.toDouble(),
          bitmapHeight: h.toDouble(),
          linuxDisplayScale: 1.0,
        );
        final portraitLimits = iosScaleLimits(
          baseViewport: portrait,
          logicalDisplaySize: d,
        );
        expect(portraitLimits.minScale, closeTo(expectedPortrait, 1e-9));
        final portraitWithKeyboard = iosScaleLimits(
          baseViewport: portrait,
          logicalDisplaySize: d,
        );
        expect(portraitWithKeyboard.minScale, portraitLimits.minScale);
        final landscapeLimits = iosScaleLimits(
          baseViewport: landscape,
          logicalDisplaySize: d,
        );
        expect(landscapeLimits.minScale, closeTo(expectedLandscape, 1e-9));
      }
    });

    test('Linux display scale divides bitmap dimensions', () {
      for (final linuxScale in <double>[1.25, 2.0]) {
        final d = iosLogicalDisplaySize(
          bitmapWidth: 1920,
          bitmapHeight: 1080,
          linuxDisplayScale: linuxScale,
        );
        expect(d.width, closeTo(1920 / linuxScale, 1e-9));
        expect(d.height, closeTo(1080 / linuxScale, 1e-9));
        final limits = iosScaleLimits(
          baseViewport: portrait,
          logicalDisplaySize: d,
        );
        final expected = math.min(390 / d.width, 844 / d.height);
        expect(limits.minScale, closeTo(expected, 1e-9));
        expect(limits.maxScale, greaterThanOrEqualTo(limits.minScale));
      }
      final invalid = iosLogicalDisplaySize(
        bitmapWidth: 1920,
        bitmapHeight: 1080,
        linuxDisplayScale: double.nan,
      );
      expect(invalid, const Size(1920, 1080));
    });

    test('gesture start scale expands max but never breaks ordering', () {
      final d = Size(1920, 1080);
      final base = iosScaleLimits(
        baseViewport: portrait,
        logicalDisplaySize: d,
      );
      expect(base.maxScale, 1.5);
      final custom = iosScaleLimits(
        baseViewport: portrait,
        logicalDisplaySize: d,
        gestureStartScale: 3.0,
      );
      expect(custom.maxScale, 3.0);
      final zero = iosScaleLimits(
        baseViewport: Size.zero,
        logicalDisplaySize: d,
      );
      expect(zero.minScale, 1.0);
      expect(zero.maxScale, greaterThanOrEqualTo(zero.minScale));
    });
  });

  group('iOS keyboard layout', () {
    test('landscape 844x390 keeps 150pt native and 210pt custom canvas', () {
      const window = Size(844, 390);
      IosKeyboardLayout layout(double inset, IosKeyboardTab? tab) =>
          computeIosKeyboardLayout(
            windowSize: window,
            viewPaddingTop: 0,
            viewPaddingBottom: 0,
            viewInsetBottom: inset,
            tab: tab,
          );

      final native0 = layout(0, IosKeyboardTab.inputMethod);
      expect(native0.panelContentHeight, 40);
      expect(native0.panelBottomPadding, 0);
      expect(window.height - native0.panelContentHeight -
          native0.panelBottomPadding, 350);

      final native80 = layout(80, IosKeyboardTab.inputMethod);
      expect(window.height - native80.panelContentHeight -
          native80.panelBottomPadding, 270);

      final native200 = layout(200, IosKeyboardTab.inputMethod);
      expect(native200.panelContentHeight, 40);
      expect(native200.panelBottomPadding, 200);
      expect(window.height - native200.panelContentHeight -
          native200.panelBottomPadding, 150);

      final custom = layout(0, IosKeyboardTab.shortcuts);
      expect(custom.panelContentHeight, 180);
      expect(window.height - custom.panelContentHeight -
          custom.panelBottomPadding, 210);
    });

    test('portrait and landscape layouts cover I=0/80/200/0 and safe areas',
        () {
      for (final window in const <Size>[Size(390, 844), Size(844, 390)]) {
        for (final tab in <IosKeyboardTab>[
          IosKeyboardTab.inputMethod,
          IosKeyboardTab.shortcuts,
          IosKeyboardTab.computer,
        ]) {
          var previousBottom = double.infinity;
          for (final inset in const <double>[0, 80, 200, 0]) {
            final layout = computeIosKeyboardLayout(
              windowSize: window,
              viewPaddingTop: 20,
              viewPaddingBottom: 34,
              viewInsetBottom: inset,
              tab: tab,
            );
            expect(layout.panelContentHeight.isFinite, isTrue);
            expect(layout.panelBottomPadding, math.max(34, inset));
            expect(layout.safeViewport.width, window.width);
            expect(layout.safeViewport.height, window.height - 54);
            final canvasHeight = window.height -
                layout.panelBottomPadding -
                layout.panelContentHeight;
            expect(canvasHeight, greaterThanOrEqualTo(0));
            if (inset == 0 && previousBottom != double.infinity) {
              // Closing the IME returns exactly to the original partition.
              expect(layout.panelBottomPadding, 34);
            }
            previousBottom = layout.panelBottomPadding;
          }
        }
      }
    });

    test('IME taller than budget and tiny viewport do not produce negatives',
        () {
      final tall = computeIosKeyboardLayout(
        windowSize: const Size(844, 390),
        viewPaddingTop: 0,
        viewPaddingBottom: 34,
        viewInsetBottom: 400,
        tab: IosKeyboardTab.shortcuts,
      );
      expect(tall.panelBottomPadding, 390);
      expect(tall.panelContentHeight, 0);

      final tiny = computeIosKeyboardLayout(
        windowSize: const Size(390, 30),
        viewPaddingTop: 0,
        viewPaddingBottom: 0,
        viewInsetBottom: 0,
        tab: IosKeyboardTab.computer,
      );
      expect(tiny.panelContentHeight, 30);
      expect(tiny.panelBottomPadding, 0);

      final closed = computeIosKeyboardLayout(
        windowSize: const Size(390, 844),
        viewPaddingTop: 20,
        viewPaddingBottom: 34,
        viewInsetBottom: 120,
        tab: null,
        scaffoldBodyHeight: 844,
      );
      expect(closed.panelContentHeight, 0);
      expect(closed.canvasExtraBottomPadding, 120);
      expect(closed.safeViewport, const Size(390, 790));
    });
  });

  group('CanvasModel unified iOS pose', () {
    test('panX preserves valid non-centered portrait Y', () {
      final ffi = _GeometryFakeFFI();
      final canvas = ffi.canvasModel;
      canvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      // scaledH = 500, scaledW = 888.89
      canvas.update(0, 50, 500 / 1080);
      canvas.panX(-100);
      expect(canvas.x, closeTo(-100, 1e-6));
      expect(canvas.y, closeTo(50, 1e-6));

      canvas.panY(1000);
      expect(canvas.y, closeTo(300, 1e-6));
      canvas.panX(200);
      expect(canvas.y, closeTo(300, 1e-6));
    });

    test('portrait Y clamps at free=0 and tall overflow bounds', () {
      final ffi = _GeometryFakeFFI();
      final canvas = ffi.canvasModel;
      canvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      canvas.update(0, 0, 800 / 1080);
      canvas.panY(200);
      expect(canvas.y, 0);
      canvas.update(0, 0, 900 / 1080);
      canvas.panY(-500);
      expect(canvas.y, closeTo(-100, 1e-6));
      canvas.panY(500);
      expect(canvas.y, 0);
    });

    test('panIos overscroll clamps to gap and settles to resting target', () {
      final ffi = _GeometryFakeFFI();
      final canvas = _overscrolledCanvas(ffi);
      expect(canvas.x, closeTo(28, 1e-6));
      expect(canvas.y, closeTo(50, 1e-6));
      final target = canvas.iosRestingDisplayTranslation;
      expect(target.dx, closeTo(0, 1e-6));
      expect(target.dy, closeTo(50, 1e-6));
      canvas.applyIosOverscrollSnapFrame(
        start: Offset(canvas.x, canvas.y),
        target: target,
        t: 1.0,
      );
      expect(canvas.x, closeTo(0, 1e-6));
      expect(canvas.y, closeTo(50, 1e-6));
    });

    test('duplicate viewport commit preserves active overscroll pose', () {
      final ffi = _GeometryFakeFFI();
      final canvas = _overscrolledCanvas(ffi);
      expect(canvas.x, closeTo(28, 1e-6));
      canvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      expect(canvas.x, closeTo(28, 1e-6));
      expect(canvas.y, closeTo(50, 1e-6));

      canvas.applyIosOverscrollSnapFrame(
        start: Offset(canvas.x, canvas.y),
        target: canvas.iosRestingDisplayTranslation,
        t: 0.5,
      );
      final snapX = canvas.x;
      expect(snapX, closeTo(14, 1e-6));
      canvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      expect(canvas.x, closeTo(snapX, 1e-6));
    });

    test('first rotation reinitializes adaptive and custom scale from new V0',
        () {
      final adaptive = _GeometryFakeFFI();
      adaptive.canvasModel.commitIosViewport(
        viewportSize: const Size(844, 390),
        baseViewportSize: const Size(844, 390),
        windowOrientation: Orientation.landscape,
      );
      adaptive.canvasModel.update(0, 0, 390 / 1080);
      expect(adaptive.canvasModel.scale, closeTo(390 / 1080, 1e-6));
      adaptive.canvasModel.debugSetIosViewStyle(kRemoteViewStyleAdaptive);
      adaptive.canvasModel.commitIosViewport(
        viewportSize: const Size(390, 844),
        baseViewportSize: const Size(390, 844),
        windowOrientation: Orientation.portrait,
      );
      expect(adaptive.canvasModel.scale, closeTo(390 / 1920, 1e-6));
      expect(adaptive.canvasModel.x, closeTo(0, 1e-6));
      expect(
        adaptive.canvasModel.y,
        closeTo((844 - 1080 * (390 / 1920)) / 2, 1e-6),
      );

      final custom = _GeometryFakeFFI();
      custom.canvasModel.commitIosViewport(
        viewportSize: const Size(844, 390),
        baseViewportSize: const Size(844, 390),
        windowOrientation: Orientation.landscape,
      );
      custom.canvasModel.update(0, 0, 390 / 1080);
      custom.canvasModel.debugSetIosViewStyle(
        kRemoteViewStyleCustom,
        customScale: 0.5,
      );
      custom.canvasModel.commitIosViewport(
        viewportSize: const Size(390, 844),
        baseViewportSize: const Size(390, 844),
        windowOrientation: Orientation.portrait,
      );
      // kIgnoreDpi=true divides customScale by DPR (3.0 in tests -> 0.1667 < fit0).
      final fit0Portrait = 390 / 1920;
      expect(custom.canvasModel.scale, closeTo(fit0Portrait, 1e-6));
      expect(custom.canvasModel.x, closeTo(0, 1e-6));

      final customLarge = _GeometryFakeFFI();
      customLarge.canvasModel.commitIosViewport(
        viewportSize: const Size(844, 390),
        baseViewportSize: const Size(844, 390),
        windowOrientation: Orientation.landscape,
      );
      customLarge.canvasModel.update(0, 0, 390 / 1080);
      customLarge.canvasModel.debugSetIosViewStyle(
        kRemoteViewStyleCustom,
        customScale: 1.5,
      );
      customLarge.canvasModel.commitIosViewport(
        viewportSize: const Size(390, 844),
        baseViewportSize: const Size(390, 844),
        windowOrientation: Orientation.portrait,
      );
      // 1.5 / DPR(3.0) = 0.5 > fit0Portrait.
      expect(customLarge.canvasModel.scale, closeTo(0.5, 1e-6));
      expect(customLarge.canvasModel.x, closeTo((390 - 1920 * 0.5) / 2, 1e-6));
    });

    test('overscroll gap and drawn right/bottom edges reject clicks', () {
      final gapFfi = _GeometryFakeFFI();
      gapFfi.ffiModel.debugSetDisplayRect(const Rect.fromLTWH(0, 0, 1920, 1080));
      final gapCanvas = gapFfi.canvasModel;
      gapCanvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      gapCanvas.update(0, 0, 0.1);
      // update() enforces fit0 = 390 / 1920, so scaledW == 390 and x starts at 0.
      gapCanvas.panIos(4, 0, allowOverscroll: true);
      expect(gapCanvas.x, closeTo(4, 1e-6));
      expect(
          gapFfi.cursorModel.getRemotePosInRect(const Offset(1, 50)), isNull);
      expect(gapFfi.cursorModel.getIosTapPixel(const Offset(1, 50)), isNull);
      expect(
        gapFfi.inputModel.handlePointerDevicePos(
          'mouse',
          1,
          50,
          false,
          kMouseEventTypeDown,
        ),
        isNull,
      );

      final edgeFfi = _GeometryFakeFFI();
      edgeFfi.ffiModel
          .debugSetDisplayRect(const Rect.fromLTWH(0, 0, 1920, 1080));
      final edgeCanvas = edgeFfi.canvasModel;
      edgeCanvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      // fit0 = 390 / 1920 = 0.203125 -> drawn rect [0, 390) x [0, 219.375).
      edgeCanvas.update(0, 0, 0.1);
      final fitScale = 390 / 1920;
      final drawnH = 1080 * fitScale;
      expect(edgeCanvas.x, closeTo(0, 1e-6));
      expect(edgeCanvas.y, closeTo(0, 1e-6));
      expect(
        edgeFfi.cursorModel.getRemotePosInRect(const Offset(389.99, 50)),
        isNotNull,
      );
      expect(
        edgeFfi.cursorModel.getIosTapPixel(const Offset(389.99, 50)),
        Offset(1919, (50 / fitScale).floorToDouble()),
      );
      expect(
        edgeFfi.cursorModel.getRemotePosInRect(const Offset(390, 50)),
        isNull,
      );
      expect(
        edgeFfi.cursorModel.getRemotePosInRect(Offset(150, drawnH)),
        isNull,
      );
      expect(
        edgeFfi.inputModel.handlePointerDevicePos(
          'mouse',
          390,
          50,
          false,
          kMouseEventTypeDown,
        ),
        isNull,
      );
      expect(
        edgeFfi.inputModel.handlePointerDevicePos(
          'mouse',
          389.99,
          50,
          false,
          kMouseEventTypeDown,
        ),
        isNotNull,
      );
    });

    testWidgets(
        'Linux display scale and negative origin survive reconnect restore',
        (tester) async {
      final ffi = _GeometryFakeFFI(width: 288, height: 162);
      ffi.ffiModel.pi.platform = kPeerPlatformLinux;
      ffi.ffiModel.pi.displays.first.debugSetScale(1.5);
      final image = await tester.runAsync(() async {
        final bytes = Uint8List(288 * 162 * 4);
        return decodeImageFromPixels(
          bytes,
          288,
          162,
          ui.PixelFormat.rgba8888,
        );
      });
      expect(image, isNotNull);
      ffi.imageModel.debugSetImage(image);
      addTearDown(() {
        image?.dispose();
      });

      ffi.ffiModel
          .debugSetDisplayRect(const Rect.fromLTWH(-300, -200, 192, 108));
      ffi.cursorModel.updateDisplayOrigin(-300, -200, updateCursorPos: false);
      final canvas = ffi.canvasModel;
      expect(canvas.iosLogicalDisplaySizeForImage, const Size(192, 108));
      canvas.commitIosViewport(
        viewportSize: const Size(200, 150),
        baseViewportSize: const Size(200, 150),
        windowOrientation: Orientation.landscape,
      );
      canvas.update(-15.2, 10.2, 1.2);
      expect(canvas.x, closeTo(-15.2, 1e-6));
      expect(canvas.y, closeTo(10.2, 1e-6));
      expect(canvas.scale, closeTo(1.2, 1e-6));

      canvas.saveIosReconnectViewState();
      expect(canvas.hasPendingIosReconnectViewState, isTrue);
      canvas.update(0, 0, 2.0);
      expect(
          canvas.restoreIosReconnectViewState(imageCommitted: true), isTrue);
      expect(canvas.x, closeTo(-15.2, 1e-6));
      expect(canvas.y, closeTo(10.2, 1e-6));
      expect(canvas.scale, closeTo(1.2, 1e-6));

      final mapped =
          ffi.cursorModel.getIosRemotePosInRect(const Offset(50, 50));
      expect(mapped, isNotNull);
      expect(mapped!.dx, closeTo((50 + 15.2) / 1.2 - 300, 1e-6));
      expect(mapped.dy, closeTo((50 - 10.2) / 1.2 - 200, 1e-6));
      final pixel = ffi.cursorModel.getIosTapPixel(const Offset(50, 50));
      expect(
        pixel,
        Offset(
          mapped.dx.floorToDouble(),
          mapped.dy.floorToDouble(),
        ),
      );
    });

    test('adaptive commitIosViewport refits when Wayland logical display grows',
        () {
      final ffi = _GeometryFakeFFI();
      ffi.ffiModel.pi.platform = kPeerPlatformLinux;
      ffi.ffiModel.pi.displays.first.debugSetScale(1.5);
      final canvas = ffi.canvasModel;
      canvas.debugSetIosViewStyle(kRemoteViewStyleAdaptive);
      const viewport = Size(390, 800);
      canvas.commitIosViewport(
        viewportSize: viewport,
        baseViewportSize: viewport,
        windowOrientation: Orientation.portrait,
      );
      final previousMinScale = 390 / 1280;
      canvas.update(0, 0, previousMinScale);
      expect(canvas.scale, closeTo(previousMinScale, 1e-6));

      ffi.ffiModel.pi.displays.first.debugSetScale(1.0);
      canvas.commitIosViewport(
        viewportSize: viewport,
        baseViewportSize: viewport,
        windowOrientation: Orientation.portrait,
      );

      final nextMinScale = 390 / 1920;
      final expectedY = (800 - 1080 * nextMinScale) / 2;
      expect(canvas.scale, closeTo(nextMinScale, 1e-6));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(canvas.y, closeTo(expectedY, 1e-6));
      expect(
        canvas.viewStyle,
        ViewStyle(
          style: kRemoteViewStyleAdaptive,
          width: 390,
          height: 800,
          displayWidth: 1920,
          displayHeight: 1080,
        ),
      );
    });

    test('adaptive commitIosViewport preserves manual zoom on display growth',
        () {
      final ffi = _GeometryFakeFFI();
      ffi.ffiModel.pi.platform = kPeerPlatformLinux;
      ffi.ffiModel.pi.displays.first.debugSetScale(1.5);
      final canvas = ffi.canvasModel;
      canvas.debugSetIosViewStyle(kRemoteViewStyleAdaptive);
      const viewport = Size(390, 800);
      canvas.commitIosViewport(
        viewportSize: viewport,
        baseViewportSize: viewport,
        windowOrientation: Orientation.portrait,
      );
      final previousMinScale = 390 / 1280;
      final manualScale = previousMinScale * 1.5;
      canvas.update(0, 0, manualScale);

      ffi.ffiModel.pi.displays.first.debugSetScale(1.0);
      canvas.commitIosViewport(
        viewportSize: viewport,
        baseViewportSize: viewport,
        windowOrientation: Orientation.portrait,
      );

      expect(canvas.scale, closeTo(manualScale, 1e-6));
      expect(canvas.scale, greaterThan(390 / 1920));
    });

    testWidgets('adaptive onIosBitmapCommitted refits before viewport commit',
        (tester) async {
      final ffi = _GeometryFakeFFI();
      final firstImage = await tester.runAsync(() async {
        final bytes = Uint8List(1920 * 1080 * 4);
        return decodeImageFromPixels(
          bytes,
          1920,
          1080,
          ui.PixelFormat.rgba8888,
        );
      });
      expect(firstImage, isNotNull);
      ffi.imageModel.debugSetImage(firstImage);
      addTearDown(() {
        firstImage?.dispose();
      });
      final canvas = ffi.canvasModel;
      canvas.debugSetIosViewStyle(kRemoteViewStyleAdaptive);
      const viewport = Size(390, 800);
      canvas.commitIosViewport(
        viewportSize: viewport,
        baseViewportSize: viewport,
        windowOrientation: Orientation.portrait,
      );
      final previousMinScale = 390 / 1920;
      canvas.update(0, 0, previousMinScale);

      final secondImage = await tester.runAsync(() async {
        final bytes = Uint8List(3840 * 2160 * 4);
        return decodeImageFromPixels(
          bytes,
          3840,
          2160,
          ui.PixelFormat.rgba8888,
        );
      });
      expect(secondImage, isNotNull);
      ffi.imageModel.debugSetImage(secondImage);
      addTearDown(() {
        secondImage?.dispose();
      });

      canvas.onIosBitmapCommitted();
      final nextMinScale = 390 / 3840;
      final expectedY = (800 - 2160 * nextMinScale) / 2;
      expect(canvas.scale, closeTo(nextMinScale, 1e-6));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(canvas.y, closeTo(expectedY, 1e-6));
      expect(
        canvas.viewStyle,
        ViewStyle(
          style: kRemoteViewStyleAdaptive,
          width: 390,
          height: 800,
          displayWidth: 3840,
          displayHeight: 2160,
        ),
      );

      canvas.commitIosViewport(
        viewportSize: viewport,
        baseViewportSize: viewport,
        windowOrientation: Orientation.portrait,
      );
      expect(canvas.scale, closeTo(nextMinScale, 1e-6));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(canvas.y, closeTo(expectedY, 1e-6));
    });

    test('non-adaptive styles keep user scale when logical display grows', () {
      for (final (style, userScale) in [
        (kRemoteViewStyleOriginal, 1.0),
        (kRemoteViewStyleCustom, 0.5),
      ]) {
        final ffi = _GeometryFakeFFI();
        ffi.ffiModel.pi.platform = kPeerPlatformLinux;
        ffi.ffiModel.pi.displays.first.debugSetScale(1.5);
        final canvas = ffi.canvasModel;
        canvas.debugSetIosViewStyle(style, customScale: userScale);
        const viewport = Size(390, 800);
        canvas.commitIosViewport(
          viewportSize: viewport,
          baseViewportSize: viewport,
          windowOrientation: Orientation.portrait,
        );
        canvas.update(0, 0, userScale);

        ffi.ffiModel.pi.displays.first.debugSetScale(1.0);
        canvas.commitIosViewport(
          viewportSize: viewport,
          baseViewportSize: viewport,
          windowOrientation: Orientation.portrait,
        );

        expect(canvas.scale, closeTo(userScale, 1e-6));
        expect(canvas.viewStyle.style, style);
        expect(canvas.viewStyle.displayWidth, 1920);
        expect(canvas.viewStyle.displayHeight, 1080);
      }
    });
  });

  group('iOS overscroll snap-back controller', () {
    testWidgets('160ms animation pauses on new touch and resumes after tap',
        (tester) async {
      final ffi = _GeometryFakeFFI();
      final canvas = _overscrolledCanvas(ffi);
      var canRun = true;
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => canRun,
        disableAnimations: () => false,
        viewportSignature: () => canvas.iosViewportSignature,
      );
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(controller.isAnimating, isTrue);
      final midX = canvas.x;
      expect(midX, greaterThan(0));
      expect(midX, lessThan(28));

      controller.pauseForNewTouch();
      expect(controller.isPaused, isTrue);
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(midX, 1e-6));

      final token = controller.noteTapDispatched();
      expect(token, isNotNull);
      controller.settleAfterPointerRelease();
      await tester.pump(const Duration(milliseconds: 50));
      expect(canvas.x, closeTo(midX, 1e-6));
      controller.noteTapDone(token!);
      expect(controller.isPaused, isFalse);
      expect(canvas.x, closeTo(midX, 1e-6));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);
      controller.dispose();
    });

    testWidgets('lock and takeover settle immediate; blank release resumes',
        (tester) async {
      final ffi = _GeometryFakeFFI();
      final canvas = _overscrolledCanvas(ffi);
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => true,
        disableAnimations: () => false,
        viewportSignature: () => canvas.iosViewportSignature,
      );
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      controller.pauseForNewTouch();
      expect(canvas.x, greaterThan(0));
      controller.settleImmediate();
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);

      canvas.panIos(28, 0, allowOverscroll: true);
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      controller.pauseForNewTouch();
      controller.settleAfterPointerRelease();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);
      controller.dispose();
    });

    testWidgets('cancel on lock, viewport change, three-finger and dispose',
        (tester) async {
      final ffi = _GeometryFakeFFI();
      final canvas = _overscrolledCanvas(ffi);
      var canRun = true;
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => canRun,
        disableAnimations: () => false,
        viewportSignature: () => canvas.iosViewportSignature,
      );

      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      canRun = false;
      controller.handleCanvasModelChanged();
      expect(controller.isActive, isFalse);
      final lockedX = canvas.x;
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(lockedX, 1e-6));

      canRun = true;
      canvas.panIos(28 - canvas.x, 0, allowOverscroll: true);
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      canvas.commitIosViewport(
        viewportSize: const Size(390, 700),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      controller.handleCanvasModelChanged();
      expect(controller.isActive, isFalse);

      canRun = true;
      canvas.commitIosViewport(
        viewportSize: const Size(390, 800),
        baseViewportSize: const Size(390, 800),
        windowOrientation: Orientation.portrait,
      );
      canvas.panIos(28 - canvas.x, 0, allowOverscroll: true);
      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      controller.cancel(); // explicit cancellation stops without snapping
      expect(controller.isActive, isFalse);

      controller.start();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      controller.dispose();
      expect(controller.isActive, isFalse);
      final disposedX = canvas.x;
      await tester.pump(const Duration(milliseconds: 200));
      expect(canvas.x, closeTo(disposedX, 1e-6));
    });

    testWidgets('disableAnimations snaps immediately', (tester) async {
      final ffi = _GeometryFakeFFI();
      final canvas = _overscrolledCanvas(ffi);
      final controller = IosCanvasSnapBackController(
        canvasModel: canvas,
        vsync: const TestVSync(),
        canRun: () => true,
        disableAnimations: () => true,
        viewportSignature: () => canvas.iosViewportSignature,
      );
      controller.start();
      expect(canvas.x, closeTo(0, 1e-6));
      expect(controller.isActive, isFalse);
      controller.dispose();
    });
  });

  group('iOS unified keyboard Scaffold layout', () {
    testWidgets('canvas clip and snapshot match across IME and tab changes',
        (tester) async {
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final ffi = _GeometryFakeFFI(width: 844, height: 390);
      final canvas = ffi.canvasModel;
      Size? snapshot;

      Future<void> pumpScene({
        required MediaQueryData media,
        required IosKeyboardTab? tab,
      }) async {
        await tester.pumpWidget(_KeyboardLayoutHarness(
          media: media,
          tab: tab,
          canvas: canvas,
          onSnapshot: (size) => snapshot = size,
        ));
      }

      MediaQueryData media(double inset, {EdgeInsets? viewPadding}) =>
          MediaQueryData(
            size: const Size(844, 390),
            viewPadding: viewPadding ?? EdgeInsets.zero,
            viewInsets: EdgeInsets.only(bottom: inset),
          );

      await pumpScene(
        media: media(0),
        tab: IosKeyboardTab.inputMethod,
      );
      expect(snapshot, const Size(844, 350));
      expect(tester.getSize(find.byKey(const ValueKey('clip'))), snapshot);
      expect(tester.getSize(find.byKey(const ValueKey('canvas'))), snapshot);

      for (final inset in <double>[80, 200]) {
        await pumpScene(
          media: media(inset),
          tab: IosKeyboardTab.inputMethod,
        );
        final expected = Size(844, 390 - inset - 40);
        expect(snapshot, expected);
        expect(tester.getSize(find.byKey(const ValueKey('clip'))), expected);
        expect(tester.getSize(find.byKey(const ValueKey('canvas'))), expected);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.getSize(find.byKey(const ValueKey('clip'))), expected);
        expect(snapshot, expected);
      }

      await pumpScene(
        media: media(0),
        tab: IosKeyboardTab.inputMethod,
      );
      expect(snapshot, const Size(844, 350));
      expect(tester.getSize(find.byKey(const ValueKey('clip'))),
          const Size(844, 350));

      await pumpScene(
        media: media(0),
        tab: IosKeyboardTab.shortcuts,
      );
      expect(snapshot, const Size(844, 210));
      expect(tester.getSize(find.byKey(const ValueKey('clip'))),
          const Size(844, 210));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.getSize(find.byKey(const ValueKey('clip'))),
          const Size(844, 210));

      await pumpScene(
        media: media(0),
        tab: IosKeyboardTab.inputMethod,
      );
      expect(snapshot, const Size(844, 350));
      expect(tester.getSize(find.byKey(const ValueKey('clip'))),
          const Size(844, 350));
    });
  });
}

class _KeyboardLayoutHarness extends StatefulWidget {
  const _KeyboardLayoutHarness({
    required this.media,
    required this.tab,
    required this.canvas,
    required this.onSnapshot,
  });

  final MediaQueryData media;
  final IosKeyboardTab? tab;
  final CanvasModel canvas;
  final ValueChanged<Size> onSnapshot;

  @override
  State<_KeyboardLayoutHarness> createState() => _KeyboardLayoutHarnessState();
}

class _KeyboardLayoutHarnessState extends State<_KeyboardLayoutHarness> {
  @override
  Widget build(BuildContext context) {
    final media = widget.media;
    final layout = computeIosKeyboardLayout(
      windowSize: media.size,
      viewPaddingTop: media.viewPadding.top,
      viewPaddingBottom: media.viewPadding.bottom,
      viewPaddingLeft: media.viewPadding.left,
      viewPaddingRight: media.viewPadding.right,
      viewInsetBottom: media.viewInsets.bottom,
      tab: widget.tab,
    );
    return MaterialApp(
      home: MediaQuery(
        data: media,
        child: Scaffold(
          resizeToAvoidBottomInset: false,
          bottomNavigationBar: SizedBox(
            key: const ValueKey('panel'),
            height: layout.panelContentHeight + layout.panelBottomPadding,
          ),
          body: LayoutBuilder(builder: (context, constraints) {
            final bodyLayout = computeIosKeyboardLayout(
              windowSize: media.size,
              viewPaddingTop: media.viewPadding.top,
              viewPaddingBottom: media.viewPadding.bottom,
              viewPaddingLeft: media.viewPadding.left,
              viewPaddingRight: media.viewPadding.right,
              viewInsetBottom: media.viewInsets.bottom,
              tab: widget.tab,
              scaffoldBodyHeight: constraints.maxHeight,
            );
            final viewport = Size(
              math.max(
                0.0,
                constraints.maxWidth -
                    media.viewPadding.left -
                    media.viewPadding.right,
              ),
              math.max(
                0.0,
                constraints.maxHeight -
                    media.viewPadding.top -
                    bodyLayout.canvasExtraBottomPadding,
              ),
            );
            widget.canvas.commitIosViewport(
              viewportSize: viewport,
              baseViewportSize: bodyLayout.safeViewport,
              windowOrientation: media.orientation,
              canvasOrigin: Offset(
                media.viewPadding.left,
                media.viewPadding.top,
              ),
            );
            widget.onSnapshot(widget.canvas.getSize());
            return Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: viewport.width,
                height: viewport.height,
                child: ClipRect(
                  key: const ValueKey('clip'),
                  child: const SizedBox.expand(key: ValueKey('canvas')),
                ),
              ),
            );
          }),
      ),
      ),
    );
  }
}
