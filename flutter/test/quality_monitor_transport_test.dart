import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/mobile/widgets/ios_uu_overlays.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

final _sessionId = UuidValue('00000000-0000-0000-0000-000000000000');

class _FakeFFI implements FFI {
  @override
  UuidValue get sessionId => _sessionId;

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the quality monitor names the WebRTC transport only on web', () {
    final ffi = _FakeFFI();
    ffi.ffiModel.cachedPeerData.streamType = 'WebRTC';
    final model = QualityMonitorModel(WeakReference(ffi));
    // Off the web the session tab's tooltip already names the transport.
    expect(isWeb, isFalse);
    expect(model.webrtcTransport, isNull);
  });

  test('new connection round clears every sample from the previous round', () {
    final ffi = _FakeFFI();
    final model = ffi.qualityMonitorModel;
    // Initialize the FFI model first; its constructor clears quality samples.
    expect(ffi.ffiModel.sessionId, isNotNull);
    model.updateQualityStatus({
      'speed': '1.2Mbps',
      'fps': jsonEncode({'0': 30}),
      'delay': '42',
      'target_bitrate': '8000',
      'codec_format': 'H264',
      'chroma': '4:2:0',
      'loss': '0.0%',
    });
    expect(model.data.speed, '1.2Mbps');
    expect(model.data.fps, '30');
    expect(model.data.delay, '42');
    expect(model.data.targetBitrate, '8000');
    expect(model.data.codecFormat, 'H264');
    expect(model.data.chroma, '4:2:0');
    expect(model.data.loss, '0.0%');
    expect(model.lastDelaySampleAtMs, isNotNull);

    ffi.ffiModel.handleConnectionReadyEvent({
      'round': '1',
      'secure': 'true',
      'direct': 'true',
      'stream_type': 'tcp',
    }, 'peer');

    expect(model.data.speed, isNull);
    expect(model.data.fps, isNull);
    expect(model.data.delay, isNull);
    expect(model.data.targetBitrate, isNull);
    expect(model.data.codecFormat, isNull);
    expect(model.data.chroma, isNull);
    expect(model.data.loss, isNull);
    expect(model.lastDelaySampleAtMs, isNull);
  });

  test('delay and loss expire to missing while fresh 0.0% is preserved', () {
    final ffi = _FakeFFI();
    var nowMs = 1000000;
    final model = QualityMonitorModel(WeakReference(ffi), nowMs: () => nowMs);

    model.updateQualityStatus({'delay': '42', 'loss': '0.0%'});
    expect(model.data.delay, '42');
    expect(model.data.loss, '0.0%');

    nowMs += 1000;
    model.updateQualityStatus({'delay': '', 'loss': ''});
    expect(model.data.delay, '42');
    expect(model.data.loss, '0.0%');

    nowMs += QualityMonitorData.sampleTimeout.inMilliseconds;
    expect(model.data.delay, isNull);
    expect(model.data.loss, isNull);

    model.updateQualityStatus({'loss': '0.0%'});
    expect(model.data.loss, '0.0%');
    nowMs += QualityMonitorData.sampleTimeout.inMilliseconds;
    expect(model.data.loss, '0.0%');
    nowMs += 1;
    expect(model.data.loss, isNull);
  });

  test('quality samples are ignored while awaiting the new round ready', () {
    final ffi = _FakeFFI();
    final model = ffi.qualityMonitorModel;
    expect(ffi.ffiModel.sessionId, isNotNull);
    ffi.ffiModel.handleConnectionReadyEvent({
      'round': '1',
      'secure': 'true',
      'direct': 'true',
      'stream_type': 'tcp',
    }, 'peer');
    model.updateQualityStatus({'delay': '42', 'loss': '0.0%', 'speed': '1.0Mbps'});
    expect(model.data.delay, '42');
    expect(model.data.loss, '0.0%');

    ffi.ffiModel.onSessionReconnectRequested();
    model.resetRound();
    expect(ffi.ffiModel.isIosAwaitingRustReady, isTrue);
    expect(model.data.delay, isNull);
    expect(model.data.loss, isNull);

    model.updateQualityStatus({
      'speed': '9.9Mbps',
      'fps': jsonEncode({'0': 60}),
      'delay': '999',
      'loss': '88%',
      'target_bitrate': '9000',
      'codec_format': 'H265',
      'chroma': '4:4:4',
    });
    expect(model.data.speed, isNull);
    expect(model.data.fps, isNull);
    expect(model.data.delay, isNull);
    expect(model.data.loss, isNull);
    expect(model.data.targetBitrate, isNull);
    expect(model.data.codecFormat, isNull);
    expect(model.data.chroma, isNull);
    expect(model.lastDelaySampleAtMs, isNull);

    ffi.ffiModel.handleConnectionReadyEvent({
      'round': '2',
      'secure': 'true',
      'direct': 'true',
      'stream_type': 'tcp',
    }, 'peer');
    expect(ffi.ffiModel.isIosAwaitingRustReady, isFalse);
    model.updateQualityStatus({'delay': '18', 'loss': '0.0%'});
    expect(model.data.delay, '18');
    expect(model.data.loss, '0.0%');
  });

  test('stale same-round ready keeps awaiting the reconnected Rust round', () {
    final ffi = _FakeFFI();
    final model = ffi.qualityMonitorModel;
    final ffiModel = ffi.ffiModel;
    expect(ffiModel.sessionId, isNotNull);

    ffiModel.handleConnectionReadyEvent({
      'round': '2',
      'secure': 'true',
      'direct': 'true',
      'stream_type': 'tcp',
    }, 'peer');
    expect(ffiModel.rustConnectionRound, 2);

    ffiModel.onSessionReconnectRequested();
    expect(ffiModel.isIosAwaitingRustReady, isTrue);

    ffiModel.handleConnectionReadyEvent({
      'round': '2',
      'secure': 'false',
      'direct': 'false',
      'stream_type': 'rdp',
    }, 'peer');
    expect(ffiModel.isIosAwaitingRustReady, isTrue);
    expect(ffiModel.cachedPeerData.streamType, 'tcp');

    model.updateQualityStatus({'round': '2', 'delay': '77'});
    expect(model.data.delay, isNull);

    ffiModel.handleConnectionReadyEvent({
      'round': '3',
      'secure': 'true',
      'direct': 'false',
      'stream_type': 'relay',
    }, 'peer');
    expect(ffiModel.rustConnectionRound, 3);
    expect(ffiModel.isIosAwaitingRustReady, isFalse);

    model.updateQualityStatus({'round': '3', 'delay': '18', 'loss': '0.0%'});
    expect(model.data.delay, '18');
    expect(model.data.loss, '0.0%');
  });

  test('quality samples older than the Rust connection round are rejected', () {
    final ffi = _FakeFFI();
    final model = ffi.qualityMonitorModel;
    final ffiModel = ffi.ffiModel;
    expect(ffiModel.sessionId, isNotNull);

    ffiModel.handleConnectionReadyEvent({
      'round': '2',
      'secure': 'true',
      'direct': 'true',
      'stream_type': 'tcp',
    }, 'peer');
    model.updateQualityStatus({
      'round': '1',
      'delay': '99',
      'loss': '50%',
      'speed': '9.9Mbps',
    });
    expect(model.data.delay, isNull);
    expect(model.data.loss, isNull);
    expect(model.data.speed, isNull);

    model.updateQualityStatus({
      'round': '2',
      'delay': '18',
      'loss': '0.0%',
      'speed': '1.0Mbps',
    });
    expect(model.data.delay, '18');
    expect(model.data.loss, '0.0%');
    expect(model.data.speed, '1.0Mbps');
  });

  testWidgets('HUD shows a dash when delay and loss samples expired',
      (tester) async {
    final ffi = _FakeFFI();
    var nowMs = 1000000;
    final model = QualityMonitorModel(WeakReference(ffi), nowMs: () => nowMs);
    model.updateQualityStatus({'delay': '42', 'loss': '0.0%'});

    await tester.pumpWidget(
      MaterialApp(
        home: IosStatusHud(
          qualityMonitorModel: model,
          ffiModel: ffi.ffiModel,
        ),
      ),
    );
    expect(find.text('42 ms'), findsOneWidget);
    expect(find.text('丢帧 0.0%'), findsOneWidget);

    nowMs += QualityMonitorData.sampleTimeout.inMilliseconds + 1;
    // The HUD refreshes from its ticker; advance a frame to rebuild it.
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('42 ms'), findsNothing);
    expect(find.text('—'), findsOneWidget);
    expect(find.text('丢帧 —'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('HUD survives sample expiry between delay and loss reads',
      (tester) async {
    final ffi = _FakeFFI();
    const sampleAt = 1000000;
    var reading = false;
    var readCount = 0;
    final model = QualityMonitorModel(WeakReference(ffi), nowMs: () {
      if (!reading) return sampleAt;
      readCount++;
      return readCount.isOdd
          ? sampleAt + QualityMonitorData.sampleTimeout.inMilliseconds
          : sampleAt + QualityMonitorData.sampleTimeout.inMilliseconds + 1;
    });
    model.updateQualityStatus({'delay': '42', 'loss': '0.0%'});
    reading = true;

    await tester.pumpWidget(
      MaterialApp(
        home: IosStatusHud(
          qualityMonitorModel: model,
          ffiModel: ffi.ffiModel,
        ),
      ),
    );
    expect(find.text('42 ms'), findsOneWidget);
    expect(find.text('丢帧 —'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });
}
