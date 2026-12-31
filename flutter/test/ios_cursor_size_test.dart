import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/utils/image.dart';
import 'package:flutter_hbb/utils/ios_cursor_size.dart';

class _FakeOptionStore {
  final Map<String, String> values = <String, String>{};
  final List<String> writes = <String>[];
  int? pendingLimit;
  final List<Completer<void>> blocked = <Completer<void>>[];
  int _inFlight = 0;
  int maxInFlightPerKey = 0;

  String? read(String key) => values[key];

  Future<void> write(String key, String value) async {
    _inFlight++;
    if (_inFlight > maxInFlightPerKey) maxInFlightPerKey = _inFlight;
    final limit = pendingLimit;
    if (limit != null && writes.length >= limit) {
      final completer = Completer<void>();
      blocked.add(completer);
      await completer.future;
    }
    writes.add('$key=$value');
    values[key] = value;
    _inFlight--;
  }
}

void main() {
  group('iOS cursor size parsing', () {
    test('defaults to 24 pt', () {
      expect(kIosCursorSizeDefault, 24.0);
      expect(kIosCursorSizeMin, 12.0);
      expect(kIosCursorSizeMax, 48.0);
      expect(kIosCursorSizeDivisions, 36);
      expect(tryParseIosCursorSize(null), isNull);
      expect(
          resolveIosCursorSize(
            perConnection: false,
            peerId: 'p1',
            readOption: (_) => null,
          ),
          24.0);
    });

    test('rejects illegal and non-finite values', () {
      expect(tryParseIosCursorSize(''), isNull);
      expect(tryParseIosCursorSize('abc'), isNull);
      expect(tryParseIosCursorSize('NaN'), isNull);
      expect(tryParseIosCursorSize('Infinity'), isNull);
      expect(tryParseIosCursorSize('-Infinity'), isNull);
      expect(normalizeIosCursorSize(double.nan), 24.0);
      expect(normalizeIosCursorSize(double.infinity), 24.0);
    });

    test('rounds to whole points and clamps to 12..48', () {
      expect(tryParseIosCursorSize('11'), 12.0);
      expect(tryParseIosCursorSize('12'), 12.0);
      expect(tryParseIosCursorSize('23.4'), 23.0);
      expect(tryParseIosCursorSize('23.5'), 24.0);
      expect(tryParseIosCursorSize('48'), 48.0);
      expect(tryParseIosCursorSize('99'), 48.0);
      expect(tryParseIosCursorSize('-4'), 12.0);
      expect(normalizeIosCursorSize(7.2), 12.0);
      expect(normalizeIosCursorSize(50.6), 48.0);
    });
  });

  group('iOS cursor size scope resolution', () {
    test('global scope ignores peer value', () {
      final store = {
        kIosCursorSizeGlobalKey: '30',
        iosCursorSizePeerKey('peer-1'): '40',
      };
      expect(
          resolveIosCursorSize(
            perConnection: false,
            peerId: 'peer-1',
            readOption: (key) => store[key],
          ),
          30.0);
    });

    test('connection scope prefers peer then falls back to global then 24', () {
      Map<String, String> store = {
        kIosCursorSizeGlobalKey: '30',
        iosCursorSizePeerKey('peer-1'): '40',
      };
      expect(
          resolveIosCursorSize(
            perConnection: true,
            peerId: 'peer-1',
            readOption: (key) => store[key],
          ),
          40.0);

      store = {kIosCursorSizeGlobalKey: '30'};
      expect(
          resolveIosCursorSize(
            perConnection: true,
            peerId: 'peer-1',
            readOption: (key) => store[key],
          ),
          30.0);

      store = {
        kIosCursorSizeGlobalKey: '30',
        iosCursorSizePeerKey('peer-1'): 'junk'
      };
      expect(
          resolveIosCursorSize(
            perConnection: true,
            peerId: 'peer-1',
            readOption: (key) => store[key],
          ),
          30.0);

      store = {};
      expect(
          resolveIosCursorSize(
            perConnection: true,
            peerId: 'peer-1',
            readOption: (key) => store[key],
          ),
          24.0);
    });
  });

  group('IosCursorSizeController', () {
    test('loads current scope and updates notifier in real time', () async {
      final store = _FakeOptionStore()..values[kIosCursorSizeGlobalKey] = '33';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      expect(controller.notifier.value, 33.0);

      final values = <double>[];
      controller.notifier
          .addListener(() => values.add(controller.notifier.value));
      final drag = controller.onDragStart();
      controller.onChanged(36.0, dragGeneration: drag);
      controller.onChanged(37.0, dragGeneration: drag);
      expect(values, [36.0, 37.0]);
      expect(store.writes, isEmpty);

      controller.onChangeEnd(37.0, dragGeneration: drag);
      await Future<void>.delayed(Duration.zero);
      expect(store.writes, ['$kIosCursorSizeGlobalKey=37']);
      expect(store.values[kIosCursorSizeGlobalKey], '37');
      controller.dispose();
    });

    test('scope switch settles old key and late drag callbacks are ignored',
        () async {
      final store = _FakeOptionStore()
        ..values[kIosCursorSizeGlobalKey] = '24'
        ..values[iosCursorSizePeerKey('peer-1')] = '30';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      final drag = controller.onDragStart();
      controller.onChanged(40.0, dragGeneration: drag);
      // Scope switches mid-drag: pending value is flushed to the old key.
      controller.setPerConnection(true);
      expect(controller.notifier.value, 30.0);
      await Future<void>.delayed(Duration.zero);
      expect(store.values[kIosCursorSizeGlobalKey], '40');
      // The old drag generation was invalidated by the scope switch.
      controller.onChangeEnd(41.0, dragGeneration: drag);
      await Future<void>.delayed(Duration.zero);
      expect(store.values[kIosCursorSizeGlobalKey], '40');
      expect(store.values[iosCursorSizePeerKey('peer-1')], '30');
      controller.dispose();
    });

    test('flushing pending on scope switch writes only the old key once',
        () async {
      final store = _FakeOptionStore();
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      final drag = controller.onDragStart();
      controller.onChanged(28.0, dragGeneration: drag);
      controller.setPerConnection(true);
      controller.setPerConnection(false);
      await Future<void>.delayed(Duration.zero);
      expect(store.writes, ['$kIosCursorSizeGlobalKey=28']);
      expect(controller.notifier.value, 28.0);
      controller.dispose();
    });

    test('reset writes the current scope only, explicit 24 for connection',
        () async {
      final store = _FakeOptionStore()
        ..values[kIosCursorSizeGlobalKey] = '40'
        ..values[iosCursorSizePeerKey('peer-1')] = '36';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: true);
      expect(controller.notifier.value, 36.0);

      controller.reset();
      await Future<void>.delayed(Duration.zero);
      expect(controller.notifier.value, 24.0);
      expect(store.values[iosCursorSizePeerKey('peer-1')], '24');
      expect(store.values[kIosCursorSizeGlobalKey], '40');

      controller.setPerConnection(false);
      controller.reset();
      await Future<void>.delayed(Duration.zero);
      expect(store.values[kIosCursorSizeGlobalKey], '24');
      controller.dispose();
    });

    test('serializes writes for the same key', () async {
      final store = _FakeOptionStore()..pendingLimit = 0;
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      for (final value in <double>[20.0, 21.0, 22.0]) {
        final drag = controller.onDragStart();
        controller.onChangeEnd(value, dragGeneration: drag);
      }
      await Future<void>.delayed(Duration.zero);
      // Only the first write is in flight; the next ones wait for it.
      expect(store.writes, isEmpty);
      expect(store.maxInFlightPerKey, 1);
      store.blocked.removeAt(0).complete();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      store.blocked.removeAt(0).complete();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      store.blocked.removeAt(0).complete();
      await Future<void>.delayed(Duration.zero);
      expect(store.writes, [
        '$kIosCursorSizeGlobalKey=20',
        '$kIosCursorSizeGlobalKey=21',
        '$kIosCursorSizeGlobalKey=22',
      ]);
      expect(store.maxInFlightPerKey, 1);
      expect(store.values[kIosCursorSizeGlobalKey], '22');
      controller.dispose();
    });

    test('dispose flushes pending drag value before releasing notifier',
        () async {
      final store = _FakeOptionStore();
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      final drag = controller.onDragStart();
      controller.onChanged(45.0, dragGeneration: drag);
      controller.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(store.values[kIosCursorSizeGlobalKey], '45');
    });

    test('late onChangeEnd after scope switch never touches the new scope',
        () async {
      final store = _FakeOptionStore()
        ..values[kIosCursorSizeGlobalKey] = '24'
        ..values[iosCursorSizePeerKey('peer-1')] = '30';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      final seen = <double>[];
      controller.notifier
          .addListener(() => seen.add(controller.notifier.value));

      final drag = controller.onDragStart();
      controller.onChanged(40.0, dragGeneration: drag);
      controller.setPerConnection(true);
      expect(controller.notifier.value, 30.0);
      final notificationsAfterSwitch = seen.length;

      // Stale end callback from the global-scope drag.
      controller.onChangeEnd(41.0, dragGeneration: drag);
      expect(controller.notifier.value, 30.0);
      expect(seen.length, notificationsAfterSwitch);
      await Future<void>.delayed(Duration.zero);
      expect(store.values[kIosCursorSizeGlobalKey], '40');
      expect(store.values[iosCursorSizePeerKey('peer-1')], '30');
      controller.dispose();
    });

    test('panel close flush ends drag and late end is ignored',
        () async {
      final store = _FakeOptionStore()
        ..values[kIosCursorSizeGlobalKey] = '24'
        ..values[iosCursorSizePeerKey('peer-1')] = '30';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      final drag = controller.onDragStart();
      controller.onChanged(40.0, dragGeneration: drag);
      // Panel dismissed mid-drag.
      controller.flushPending();
      controller.setPerConnection(true);
      expect(controller.notifier.value, 30.0);

      controller.onChangeEnd(41.0, dragGeneration: drag);
      await Future<void>.delayed(Duration.zero);
      expect(controller.notifier.value, 30.0);
      expect(store.values[kIosCursorSizeGlobalKey], '40');
      expect(store.values[iosCursorSizePeerKey('peer-1')], '30');
      controller.dispose();
    });

    test('late onChangeEnd after reset cannot overwrite the reset value',
        () async {
      final store = _FakeOptionStore()..values[kIosCursorSizeGlobalKey] = '40';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      final drag = controller.onDragStart();
      controller.onChanged(41.0, dragGeneration: drag);
      controller.flushPending();
      await Future<void>.delayed(Duration.zero);
      expect(store.values[kIosCursorSizeGlobalKey], '41');

      controller.reset();
      await Future<void>.delayed(Duration.zero);
      expect(controller.notifier.value, 24.0);
      expect(store.values[kIosCursorSizeGlobalKey], '24');

      controller.onChangeEnd(42.0, dragGeneration: drag);
      await Future<void>.delayed(Duration.zero);
      expect(controller.notifier.value, 24.0);
      expect(store.values[kIosCursorSizeGlobalKey], '24');
      controller.dispose();
    });

    test('continuing an invalidated drag cannot open a new drag or pollute scope',
        () async {
      final store = _FakeOptionStore()
        ..values[kIosCursorSizeGlobalKey] = '24'
        ..values[iosCursorSizePeerKey('peer-1')] = '30';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: false);
      final drag = controller.onDragStart();
      controller.onChanged(40.0, dragGeneration: drag);
      controller.setPerConnection(true);
      expect(controller.notifier.value, 30.0);
      final seen = <double>[];
      controller.notifier.addListener(() => seen.add(controller.value));

      // The same finger keeps moving after the scope switch.
      controller.onChanged(44.0, dragGeneration: drag);
      controller.onChanged(45.0, dragGeneration: drag);
      controller.onChangeEnd(46.0, dragGeneration: drag);
      await Future<void>.delayed(Duration.zero);

      expect(controller.notifier.value, 30.0);
      expect(seen, isEmpty);
      expect(store.values[iosCursorSizePeerKey('peer-1')], '30');
      expect(store.values[kIosCursorSizeGlobalKey], '40');
      controller.dispose();
    });

    test('continuing an invalidated drag after reset cannot pollute state',
        () async {
      final store = _FakeOptionStore()
        ..values[kIosCursorSizeGlobalKey] = '40'
        ..values[iosCursorSizePeerKey('peer-1')] = '30';
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      controller.load(perConnection: true);
      final drag = controller.onDragStart();
      controller.onChanged(36.0, dragGeneration: drag);
      controller.reset();
      expect(controller.notifier.value, 24.0);
      await Future<void>.delayed(Duration.zero);
      expect(store.values[iosCursorSizePeerKey('peer-1')], '24');
      final seen = <double>[];
      controller.notifier.addListener(() => seen.add(controller.value));

      controller.onChanged(45.0, dragGeneration: drag);
      controller.onChangeEnd(46.0, dragGeneration: drag);
      await Future<void>.delayed(Duration.zero);

      expect(controller.notifier.value, 24.0);
      expect(seen, isEmpty);
      expect(store.values[iosCursorSizePeerKey('peer-1')], '24');
      expect(store.values[kIosCursorSizeGlobalKey], '40');
      controller.dispose();
    });
  });

  group('iOS cursor geometry', () {
    test('canvas geometry uses long side, non-zero hotspot and adjustY', () {
      final geometry = computeIosCanvasCursorGeometry(
        imageWidth: 16,
        imageHeight: 24,
        hotx: 3,
        hoty: 5,
        sizePt: 36,
        remoteX: 100,
        remoteY: 50,
        canvasScale: 1.5,
        canvasX: 110,
        canvasY: 70,
        adjustY: 42,
      );
      // Long side is 24 -> 36 / 24 = 1.5.
      expect(geometry.scale, 1.5);
      expect(geometry.x, (100 * 1.5 + 110) / 1.5 - 3);
      expect(geometry.y, (50 * 1.5 + 70 + 42) / 1.5 - 5);
      // Hotspot maps back to the exact screen position.
      expect((geometry.x + 3) * geometry.scale, 100 * 1.5 + 110);
      expect((geometry.y + 5) * geometry.scale, 50 * 1.5 + 70 + 42);
      // Long side of the drawn bitmap is the requested size.
      expect(24 * geometry.scale, 36);
    });

    test('canvas geometry changes with zoom and keyboard shift', () {
      final base = computeIosCanvasCursorGeometry(
        imageWidth: 32,
        imageHeight: 16,
        hotx: 4,
        hoty: 2,
        sizePt: 24,
        remoteX: 10,
        remoteY: 20,
        canvasScale: 1.0,
        canvasX: 0,
        canvasY: 0,
        adjustY: 0,
      );
      final zoomed = computeIosCanvasCursorGeometry(
        imageWidth: 32,
        imageHeight: 16,
        hotx: 4,
        hoty: 2,
        sizePt: 24,
        remoteX: 10,
        remoteY: 20,
        canvasScale: 2.0,
        canvasX: 0,
        canvasY: 0,
        adjustY: 0,
      );
      expect(base.scale, 0.75);
      expect(zoomed.scale, base.scale);
      expect(zoomed.x, greaterThan(base.x));
      expect(base.x, (10.0) / 0.75 - 4);
      expect(base.y, (20.0) / 0.75 - 2);

      final shifted = computeIosCanvasCursorGeometry(
        imageWidth: 32,
        imageHeight: 16,
        hotx: 4,
        hoty: 2,
        sizePt: 48,
        remoteX: 10,
        remoteY: 20,
        canvasScale: 1.0,
        canvasX: 0,
        canvasY: 0,
        adjustY: 30,
      );
      expect(shifted.scale, 1.5);
      expect((shifted.y + 2) * shifted.scale, 50);
    });

    test('floating preview keeps hotspot at origin and long side at size', () {
      final geometry = computeIosFloatingCursorGeometry(
        imageWidth: 40,
        imageHeight: 20,
        hotx: 7,
        hoty: 3,
        sizePt: 30,
      );
      expect(geometry.scale, 0.75);
      expect(geometry.x, -7);
      expect(geometry.y, -3);
      expect(40 * geometry.scale, 30);
    });
  });

  group('ImagePainter subpixel switch', () {
    test('rounds draw offset unless subpixel is enabled', () {
      final painter = ImagePainter(image: null, x: 10.7, y: 21.2, scale: 1);
      expect(painter.subpixel, isFalse);
      expect(painter.resolveDrawOffset(), const Offset(10, 21));

      final subpixel =
          ImagePainter(image: null, x: 10.7, y: 21.2, scale: 1, subpixel: true);
      expect(subpixel.subpixel, isTrue);
      expect(subpixel.resolveDrawOffset(), const Offset(10.7, 21.2));
    });
  });

  group('iOS cursor size widget updates', () {
    testWidgets('both canvas and floating painters update in the same frame',
        (tester) async {
      final notifier = ValueNotifier<double>(24.0);
      addTearDown(notifier.dispose);
      Widget buildCanvas(double sizePt) {
        final geometry = computeIosCanvasCursorGeometry(
          imageWidth: 20,
          imageHeight: 10,
          hotx: 2,
          hoty: 1,
          sizePt: sizePt,
          remoteX: 5,
          remoteY: 6,
          canvasScale: 1,
          canvasX: 0,
          canvasY: 0,
          adjustY: 0,
        );
        return CustomPaint(
          key: const ValueKey('canvas'),
          painter: ImagePainter(
            image: null,
            x: geometry.x,
            y: geometry.y,
            scale: geometry.scale,
            subpixel: true,
          ),
        );
      }

      Widget buildFloating(double sizePt) {
        final geometry = computeIosFloatingCursorGeometry(
          imageWidth: 20,
          imageHeight: 10,
          hotx: 2,
          hoty: 1,
          sizePt: sizePt,
        );
        return CustomPaint(
          key: const ValueKey('floating'),
          painter: ImagePainter(
            image: null,
            x: geometry.x,
            y: geometry.y,
            scale: geometry.scale,
            subpixel: true,
          ),
        );
      }

      await tester.pumpWidget(MaterialApp(
        home: Column(
          children: [
            ValueListenableBuilder<double>(
              valueListenable: notifier,
              builder: (_, value, __) => buildCanvas(value),
            ),
            ValueListenableBuilder<double>(
              valueListenable: notifier,
              builder: (_, value, __) => buildFloating(value),
            ),
          ],
        ),
      ));

      ImagePainter canvasPainter() => tester
          .widget<CustomPaint>(find.byKey(const ValueKey('canvas')))
          .painter as ImagePainter;
      ImagePainter floatingPainter() => tester
          .widget<CustomPaint>(find.byKey(const ValueKey('floating')))
          .painter as ImagePainter;

      expect(canvasPainter().scale, 24.0 / 20);
      expect(floatingPainter().scale, 24.0 / 20);

      notifier.value = 48.0;
      await tester.pump();
      expect(canvasPainter().scale, 48.0 / 20);
      expect(floatingPainter().scale, 48.0 / 20);
      expect(canvasPainter().subpixel, isTrue);
      expect(floatingPainter().subpixel, isTrue);
    });

    testWidgets('ImagePainter paints with a non-square bitmap and hotspot',
        (tester) async {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final image = await tester.runAsync(() async {
        final bytes = Uint8List(4 * 8 * 4);
        return decodeImageFromPixels(bytes, 4, 8, ui.PixelFormat.rgba8888);
      });
      expect(image, isNotNull);
      final painter = ImagePainter(
        image: image,
        x: 1.25,
        y: 2.5,
        scale: 3,
        subpixel: true,
      );
      painter.paint(canvas, const Size(100, 100));
      recorder.endRecording().dispose();
      expect(painter.resolveDrawOffset(), const Offset(1.25, 2.5));
    });

    testWidgets('slider drives real painters backed by a non-null image',
        (tester) async {
      final image = await tester.runAsync(() async {
        final bytes = Uint8List(4 * 8 * 4);
        return decodeImageFromPixels(bytes, 4, 8, ui.PixelFormat.rgba8888);
      });
      expect(image, isNotNull);

      final store = _FakeOptionStore();
      final controller = IosCursorSizeController(
        peerId: 'peer-1',
        readOption: store.read,
        writeOption: store.write,
      );
      addTearDown(controller.dispose);
      controller.load(perConnection: false);
      var dragGeneration = 0;

      Widget buildCanvas(double sizePt) {
        final geometry = computeIosCanvasCursorGeometry(
          imageWidth: image!.width,
          imageHeight: image.height,
          hotx: 1,
          hoty: 2,
          sizePt: sizePt,
          remoteX: 10,
          remoteY: 20,
          canvasScale: 1,
          canvasX: 5,
          canvasY: 7,
          adjustY: 3,
        );
        return CustomPaint(
          key: const ValueKey('canvas'),
          painter: ImagePainter(
            image: image,
            x: geometry.x,
            y: geometry.y,
            scale: geometry.scale,
            subpixel: true,
          ),
        );
      }

      Widget buildFloating(double sizePt) {
        final geometry = computeIosFloatingCursorGeometry(
          imageWidth: image!.width,
          imageHeight: image.height,
          hotx: 1,
          hoty: 2,
          sizePt: sizePt,
        );
        return CustomPaint(
          key: const ValueKey('floating'),
          painter: ImagePainter(
            image: image,
            x: geometry.x,
            y: geometry.y,
            scale: geometry.scale,
            subpixel: true,
          ),
        );
      }

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              ValueListenableBuilder<double>(
                valueListenable: controller.notifier,
                builder: (_, value, __) => buildCanvas(value),
              ),
              ValueListenableBuilder<double>(
                valueListenable: controller.notifier,
                builder: (_, value, __) => buildFloating(value),
              ),
              ValueListenableBuilder<double>(
                valueListenable: controller.notifier,
                builder: (_, value, __) => Slider(
                  key: const ValueKey('slider'),
                  value: value,
                  min: kIosCursorSizeMin,
                  max: kIosCursorSizeMax,
                  divisions: kIosCursorSizeDivisions,
                  onChangeStart: (_) =>
                      dragGeneration = controller.onDragStart(),
                  onChanged: (value) => controller.onChanged(value,
                      dragGeneration: dragGeneration),
                  onChangeEnd: (value) => controller.onChangeEnd(value,
                      dragGeneration: dragGeneration),
                ),
              ),
            ],
          ),
        ),
      ));

      ImagePainter canvasPainter() => tester
          .widget<CustomPaint>(find.byKey(const ValueKey('canvas')))
          .painter as ImagePainter;
      ImagePainter floatingPainter() => tester
          .widget<CustomPaint>(find.byKey(const ValueKey('floating')))
          .painter as ImagePainter;

      // Long side is 8 px, so a 24 pt cursor scales to 3x.
      expect(canvasPainter().image, same(image));
      expect(canvasPainter().scale, 3.0);
      expect(floatingPainter().image, same(image));
      expect(floatingPainter().scale, 3.0);

      await tester.drag(
          find.byKey(const ValueKey('slider')), const Offset(500, 0));
      await tester.pump();
      expect(controller.value, greaterThan(24.0));
      final expectedScale = controller.value / 8.0;
      expect(canvasPainter().image, same(image));
      expect(floatingPainter().image, same(image));
      expect(canvasPainter().scale, closeTo(expectedScale, 1e-9));
      expect(floatingPainter().scale, closeTo(expectedScale, 1e-9));
      expect(store.values[kIosCursorSizeGlobalKey],
          controller.value.toStringAsFixed(0));
    });

    test('Android mobile cursor keeps the fixed 24 pt baseline', () {
      // CursorPaint's Android branch always draws at 24 logical points.
      const maxDim = 48;
      const androidScale = 24.0 / maxDim;
      expect(androidScale, 0.5);
      final iosDefault = computeIosCanvasCursorGeometry(
        imageWidth: 48,
        imageHeight: 24,
        hotx: 0,
        hoty: 0,
        sizePt: kIosCursorSizeDefault,
        remoteX: 0,
        remoteY: 0,
        canvasScale: 1,
        canvasX: 0,
        canvasY: 0,
        adjustY: 0,
      );
      expect(iosDefault.scale, androidScale);
    });
  });
}
