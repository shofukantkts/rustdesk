import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/widgets/ios_host_groups.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/utils/remote_display_scale.dart';
import 'package:uuid/uuid.dart';

final _sessionId = UuidValue('00000000-0000-4000-8000-0000000000b2');

class _RemoteDisplayScaleFakeFFI implements FFI {
  @override
  UuidValue get sessionId => _sessionId;

  @override
  bool closed = false;

  @override
  int get sessionGeneration => 0;

  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));

  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _buildSection({
  required ResolvedRemoteDisplayScalePref resolved,
  required RemoteDisplayScaleUiState uiState,
  required List<int> supportedPresets,
  required ValueChanged<String> onChanged,
}) {
  return MaterialApp(
    home: Scaffold(
      backgroundColor: Colors.black,
      body: SingleChildScrollView(
        child: RemoteDisplayScaleQuickActionSection(
          resolved: resolved,
          uiState: uiState,
          supportedPresets: supportedPresets,
          onChanged: onChanged,
          localize: (key) => key,
        ),
      ),
    ),
  );
}

HostConnectionPlan _singleChannelHostPlan() => HostConnectionPlan(
      groupId: 'host:display-scale-test',
      candidates: [
        HostConnectionCandidate(
          channel: HostChannel(
            peerId: '192.168.1.20',
            label: 'LAN',
            isDirectAddress: false,
          ),
          kind: HostChannelKind.lan,
          connectId: 'display-scale-test',
          priority: 0,
          ipv6Preferred: false,
        ),
      ],
      bindingConfirmed: true,
      autoFallback: false,
    );

void main() {
  group('parseRemoteDisplayScalePref', () {
    test('accepts supported on/off presets and trims whitespace', () {
      expect(
        parseRemoteDisplayScalePref('on:100'),
        const RemoteDisplayScalePref(enabled: true, percent: 100),
      );
      expect(
        parseRemoteDisplayScalePref(' off:125 '),
        const RemoteDisplayScalePref(enabled: false, percent: 125),
      );
      expect(
        parseRemoteDisplayScalePref('on:150'),
        const RemoteDisplayScalePref(enabled: true, percent: 150),
      );
      expect(
        parseRemoteDisplayScalePref('on:175'),
        const RemoteDisplayScalePref(enabled: true, percent: 175),
      );
      expect(
        parseRemoteDisplayScalePref('off:200'),
        const RemoteDisplayScalePref(enabled: false, percent: 200),
      );
      expect(
        const RemoteDisplayScalePref(enabled: true, percent: 150).encode(),
        'on:150',
      );
      expect(
        const RemoteDisplayScalePref(enabled: false, percent: 150).encode(),
        'off:150',
      );
    });

    test('rejects inherit, empty, and malformed values', () {
      for (final raw in <String>[
        '',
        '   ',
        'inherit',
        ' inherit ',
        'on',
        'on:',
        ':150',
        'on:150:1',
        'maybe:150',
        'ON:150',
        'on:-150',
        'on:+150',
        'on:150.0',
        'on: 150',
        'on:123',
      ]) {
        expect(parseRemoteDisplayScalePref(raw), isNull, reason: raw);
      }
    });
  });

  group('resolveRemoteDisplayScalePref', () {
    test('prefers a valid peer override over the global default', () {
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'on:125',
        localRaw: 'off:100',
      );
      expect(resolved.isInherit, isFalse);
      expect(resolved.enabled, isTrue);
      expect(resolved.percent, 125);
      expect(
        resolved.peerOverride,
        const RemoteDisplayScalePref(enabled: true, percent: 125),
      );
      expect(
        resolved.localDefault,
        const RemoteDisplayScalePref(enabled: false, percent: 100),
      );
    });

    test('inherits the global default for inherit, empty, or invalid peer', () {
      for (final peerRaw in <String>['', 'inherit', 'invalid']) {
        final resolved = resolveRemoteDisplayScalePref(
          peerRaw: peerRaw,
          localRaw: 'on:175',
        );
        expect(resolved.isInherit, isTrue, reason: peerRaw);
        expect(resolved.enabled, isTrue, reason: peerRaw);
        expect(resolved.percent, 175, reason: peerRaw);
        expect(resolved.peerOverride, isNull, reason: peerRaw);
        expect(
          resolved.localDefault,
          const RemoteDisplayScalePref(enabled: true, percent: 175),
        );
      }
    });

    test('falls back to off:150 when the global default is invalid', () {
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'inherit',
        localRaw: 'bogus',
      );
      expect(resolved.isInherit, isTrue);
      expect(resolved.enabled, isFalse);
      expect(resolved.percent, kDefaultRemoteDisplayScalePercent);
      expect(
        resolved.localDefault,
        const RemoteDisplayScalePref(enabled: false, percent: 150),
      );
    });
  });

  group('parseRemoteDisplayScalePresets', () {
    test('accepts supported subsets, sorts, and deduplicates', () {
      expect(
        parseRemoteDisplayScalePresets({
          kPlatformAdditionsRemoteDisplayScalePresets: [150, 100, 150],
        }),
        <int>[100, 150],
      );
      expect(
        parseRemoteDisplayScalePresets({
          kPlatformAdditionsRemoteDisplayScalePresets: [
            200,
            125,
            200,
            100,
            175,
            150,
          ],
        }),
        <int>[100, 125, 150, 175, 200],
      );
    });

    test('rejects invalid types, unsupported values, and malformed maps', () {
      expect(
        parseRemoteDisplayScalePresets({
          kPlatformAdditionsRemoteDisplayScalePresets: [
            '150',
            150.0,
            true,
            -100,
            123,
            null,
            175,
            100,
          ],
        }),
        <int>[100, 175],
      );
      expect(parseRemoteDisplayScalePresets(<String, dynamic>{}), isEmpty);
      expect(
        parseRemoteDisplayScalePresets({
          kPlatformAdditionsRemoteDisplayScalePresets: 'not-a-list',
        }),
        isEmpty,
      );
      expect(
        parseRemoteDisplayScalePresets({
          kPlatformAdditionsRemoteDisplayScalePresets: json.encode([100]),
        }),
        isEmpty,
      );
    });
  });

  group('remoteDisplayScaleUiState', () {
    test('reports waiting, unsupported, noPermission, viewOnly, and ready', () {
      expect(
        remoteDisplayScaleUiState(
          peerInfoReady: false,
          supportedPresets: <int>[100],
          keyboardEnabled: true,
          viewOnly: false,
        ),
        RemoteDisplayScaleUiState.waiting,
      );
      expect(
        remoteDisplayScaleUiState(
          peerInfoReady: true,
          supportedPresets: <int>[],
          keyboardEnabled: true,
          viewOnly: false,
        ),
        RemoteDisplayScaleUiState.unsupported,
      );
      expect(
        remoteDisplayScaleUiState(
          peerInfoReady: true,
          supportedPresets: <int>[100],
          keyboardEnabled: false,
          viewOnly: false,
        ),
        RemoteDisplayScaleUiState.noPermission,
      );
      expect(
        remoteDisplayScaleUiState(
          peerInfoReady: true,
          supportedPresets: <int>[100],
          keyboardEnabled: true,
          viewOnly: true,
        ),
        RemoteDisplayScaleUiState.viewOnly,
      );
      expect(
        remoteDisplayScaleUiState(
          peerInfoReady: true,
          supportedPresets: <int>[150],
          keyboardEnabled: true,
          viewOnly: false,
        ),
        RemoteDisplayScaleUiState.ready,
      );
    });
  });

  group('FfiModel peer info platform additions', () {
    test('clears stale remote display scale presets across rounds', () {
      final ffi = _RemoteDisplayScaleFakeFFI();
      final pi = ffi.ffiModel.pi;
      expect(pi.remoteDisplayScalePresets, isEmpty);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: json.encode({
          kPlatformAdditionsRemoteDisplayScalePresets: <int>[100, 150],
          'is_wayland': true,
        }),
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, <int>[100, 150]);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: json.encode({'is_wayland': true}),
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, isEmpty);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: json.encode({
          kPlatformAdditionsRemoteDisplayScalePresets: <int>[125, 200],
        }),
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, <int>[125, 200]);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: '{bad json',
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, isEmpty);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: json.encode({
          kPlatformAdditionsRemoteDisplayScalePresets: <int>[150],
        }),
        isCache: true,
      );
      expect(pi.remoteDisplayScalePresets, <int>[150]);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: json.encode({'is_wayland': false}),
        isCache: true,
      );
      expect(pi.remoteDisplayScalePresets, isEmpty);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: json.encode({
          kPlatformAdditionsRemoteDisplayScalePresets: <int>[100],
        }),
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, <int>[100]);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: '',
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, isEmpty);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: json.encode({
          kPlatformAdditionsRemoteDisplayScalePresets: <int>[100],
        }),
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, <int>[100]);

      updateRemoteDisplayScalePlatformAdditions(
        pi.platformAdditions,
        rawPlatformAdditions: null,
        isCache: false,
      );
      expect(pi.remoteDisplayScalePresets, isEmpty);
    });
  });

  group('RemoteDisplayScaleQuickActionSection', () {
    testWidgets('waiting state stays editable', (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'off:150',
        localRaw: '',
      );
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.waiting,
        supportedPresets: <int>[],
        onChanged: changes.add,
      ));
      expect(find.text('Waiting for peer display capabilities'), findsOneWidget);
      expect(find.text('Remote display scale'), findsOneWidget);
      expect(find.text('Use global default'), findsOneWidget);

      await tester.tap(find.byType(Switch));
      expect(changes, <String>['on:150']);
    });

    testWidgets('waiting state hides stale presets and unsupported warning',
        (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'on:150',
        localRaw: 'off:150',
      );
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.waiting,
        supportedPresets: const <int>[],
        onChanged: changes.add,
      ));
      expect(find.text('Waiting for peer display capabilities'), findsOneWidget);
      expect(
        find.text('Selected scale is not supported by the current remote mode'),
        findsNothing,
      );
      for (final percent in kRemoteDisplayScalePresets) {
        expect(find.text('$percent%'), findsNothing);
      }
      expect(find.text('Use global default'), findsOneWidget);

      await tester.tap(find.byType(Switch));
      expect(changes, <String>['off:150']);
      await tester.tap(find.text('Use global default'));
      expect(changes, <String>['off:150', 'inherit']);
    });

    testWidgets('selected preset chip emits a retry on tap', (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'on:150',
        localRaw: 'off:150',
      );
      const supported = <int>[100, 125, 150, 175, 200];
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.ready,
        supportedPresets: supported,
        onChanged: changes.add,
      ));
      expect(
        tester.widget<Text>(find.text('150%')).style?.fontWeight,
        FontWeight.w600,
      );

      await tester.tap(find.text('150%'));
      expect(changes, <String>['on:150']);
    });

    testWidgets('preset chip while disabled emits an enabled preset',
        (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'off:150',
        localRaw: '',
      );
      const supported = <int>[100, 150];
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.ready,
        supportedPresets: supported,
        onChanged: changes.add,
      ));

      await tester.tap(find.text('150%'));
      expect(changes, <String>['on:150']);
    });

    testWidgets('unsupported state stays editable', (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'on:150',
        localRaw: '',
      );
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.unsupported,
        supportedPresets: <int>[],
        onChanged: changes.add,
      ));
      expect(
        find.text('Remote host does not support automatic display scale'),
        findsOneWidget,
      );

      await tester.tap(find.text('Use global default'));
      expect(changes, <String>['inherit']);
    });

    testWidgets('noPermission state stays editable', (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'on:150',
        localRaw: '',
      );
      const supported = <int>[100, 125, 150];
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.noPermission,
        supportedPresets: supported,
        onChanged: changes.add,
      ));
      expect(
        find.text('Remote control permission is required to apply'),
        findsOneWidget,
      );

      await tester.tap(find.text('125%'));
      expect(changes, <String>['on:125']);

      await tester.tap(find.byType(Switch));
      expect(changes, <String>['on:125', 'off:150']);
    });

    testWidgets('viewOnly state stays editable', (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'on:150',
        localRaw: '',
      );
      const supported = <int>[100, 150];
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.viewOnly,
        supportedPresets: supported,
        onChanged: changes.add,
      ));
      expect(
        find.text('Disabled while view-only mode is active'),
        findsOneWidget,
      );

      await tester.tap(find.text('100%'));
      expect(changes, <String>['on:100']);

      await tester.tap(find.byType(Switch));
      expect(changes, <String>['on:100', 'off:150']);
    });

    testWidgets('ready state emits switch, chip, and inherit changes',
        (tester) async {
      final changes = <String>[];
      const supported = <int>[100, 125, 150, 175, 200];
      var resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'on:150',
        localRaw: 'off:150',
      );
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.ready,
        supportedPresets: supported,
        onChanged: changes.add,
      ));
      expect(find.text('Use global default'), findsOneWidget);
      expect(
        tester.widget<Text>(find.text('150%')).style?.fontWeight,
        FontWeight.w600,
      );

      await tester.tap(find.byType(Switch));
      expect(changes, <String>['off:150']);

      await tester.tap(find.text('125%'));
      expect(changes, <String>['off:150', 'on:125']);

      await tester.tap(find.text('200%'));
      expect(changes, <String>['off:150', 'on:125', 'on:200']);

      await tester.tap(find.text('Use global default'));
      expect(changes, <String>['off:150', 'on:125', 'on:200', 'inherit']);

      changes.clear();
      resolved = resolveRemoteDisplayScalePref(
        peerRaw: 'off:150',
        localRaw: 'on:150',
      );
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: RemoteDisplayScaleUiState.ready,
        supportedPresets: supported,
        onChanged: changes.add,
      ));
      await tester.tap(find.byType(Switch));
      expect(changes, <String>['on:150']);
    });

    testWidgets('unsupported inherited global preset does not select another',
        (tester) async {
      final changes = <String>[];
      final resolved = resolveRemoteDisplayScalePref(
        peerRaw: '',
        localRaw: 'on:200',
      );
      const supported = <int>[100, 150];
      await tester.pumpWidget(_buildSection(
        resolved: resolved,
        uiState: remoteDisplayScaleUiState(
          peerInfoReady: true,
          supportedPresets: supported,
          keyboardEnabled: true,
          viewOnly: false,
        ),
        supportedPresets: supported,
        onChanged: changes.add,
      ));
      expect(resolved.isInherit, isTrue);
      expect(
        find.text('Selected scale is not supported by the current remote mode'),
        findsOneWidget,
      );
      expect(find.text('Global default · 200%'), findsOneWidget);
      expect(find.text('Use global default'), findsNothing);
      expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      expect(
        tester.widget<Text>(find.text('100%')).style?.fontWeight,
        FontWeight.w500,
      );
      expect(
        tester.widget<Text>(find.text('150%')).style?.fontWeight,
        FontWeight.w500,
      );
    });
  });

  group('SerialAsyncWriter', () {
    test('queues writes in FIFO order despite out-of-order completers',
        () async {
      final writer = SerialAsyncWriter();
      final saved = <String>[];
      final completers = <Completer<void>>[];
      final started = <String>[];

      Future<void> write(String value) {
        final completer = Completer<void>();
        completers.add(completer);
        return writer.enqueue(() async {
          started.add(value);
          await completer.future;
          saved.add(value);
        });
      }

      final slow = write('on:175');
      final fast = write('on:200');
      expect(writer.seq, 2);
      await Future<void>.delayed(Duration.zero);
      expect(started, <String>['on:175']);

      completers[1].complete();
      await Future<void>.delayed(Duration.zero);
      expect(saved, isEmpty);

      completers[0].complete();
      await slow;
      expect(saved, <String>['on:175']);
      await Future<void>.delayed(Duration.zero);
      expect(started, <String>['on:175', 'on:200']);

      await fast;
      await writer.idle;
      expect(saved, <String>['on:175', 'on:200']);
    });

    test('idle waits for queued writes and enqueue propagates single failure',
        () async {
      final writer = SerialAsyncWriter();
      final saved = <String>[];
      final release = Completer<void>();

      final failing = writer.enqueue(() async {
        await release.future;
        throw StateError('write failed');
      });
      final succeeding = writer.enqueue(() async {
        saved.add('on:200');
      });

      var idleCompleted = false;
      unawaited(writer.idle.then((_) => idleCompleted = true));
      await Future<void>.delayed(Duration.zero);
      expect(idleCompleted, isFalse);
      expect(saved, isEmpty);

      release.complete();
      await expectLater(failing, throwsStateError);
      await succeeding;
      await writer.idle;
      expect(saved, <String>['on:200']);
      expect(idleCompleted, isTrue);
    });
  });

  group('GlobalRemoteDisplayScaleStore', () {
    test('reopened page sees pending pref and serializes derived update',
        () async {
      final store = GlobalRemoteDisplayScaleStore();
      var savedRaw = 'off:150';
      final writes = <String>[];
      final releaseFirst = Completer<void>();
      final firstStarted = Completer<void>();

      final first = store.update(
        const RemoteDisplayScalePref(enabled: true, percent: 150),
        write: (encoded) async {
          writes.add(encoded);
          if (!firstStarted.isCompleted) firstStarted.complete();
          await releaseFirst.future;
          savedRaw = encoded;
        },
        readRaw: () => savedRaw,
      );
      await firstStarted.future;

      final current = store.current(() => savedRaw);
      expect(
        current,
        const RemoteDisplayScalePref(enabled: true, percent: 150),
      );

      final second = store.update(
        RemoteDisplayScalePref(enabled: current.enabled, percent: 175),
        write: (encoded) async {
          writes.add(encoded);
          savedRaw = encoded;
        },
        readRaw: () => savedRaw,
      );

      expect(writes, <String>['on:150']);
      releaseFirst.complete();
      expect(await first, isTrue);
      expect(await second, isTrue);
      expect(writes, <String>['on:150', 'on:175']);
      expect(savedRaw, 'on:175');
      expect(
        store.current(() => savedRaw),
        const RemoteDisplayScalePref(enabled: true, percent: 175),
      );
    });

    test('failed latest write clears pending state and falls back to saved raw',
        () async {
      final store = GlobalRemoteDisplayScaleStore();
      const saved = RemoteDisplayScalePref(enabled: false, percent: 150);
      var notifications = 0;
      store.addListener(() => notifications++);

      final result = await store.update(
        const RemoteDisplayScalePref(enabled: true, percent: 175),
        write: (encoded) async => throw StateError('disk full'),
        readRaw: () => saved.encode(),
      );

      expect(result, isFalse);
      expect(notifications, greaterThanOrEqualTo(2));
      expect(store.current(() => saved.encode()), saved);
    });

    test('failed older write keeps newer pending pref', () async {
      final store = GlobalRemoteDisplayScaleStore();
      var savedRaw = 'off:150';
      final releaseFirst = Completer<void>();
      final firstStarted = Completer<void>();
      final releaseSecond = Completer<void>();
      final secondStarted = Completer<void>();

      final first = store.update(
        const RemoteDisplayScalePref(enabled: true, percent: 150),
        write: (encoded) async {
          if (!firstStarted.isCompleted) firstStarted.complete();
          await releaseFirst.future;
          throw StateError('transient failure');
        },
        readRaw: () => savedRaw,
      );
      await firstStarted.future;

      final second = store.update(
        const RemoteDisplayScalePref(enabled: true, percent: 175),
        write: (encoded) async {
          if (!secondStarted.isCompleted) secondStarted.complete();
          await releaseSecond.future;
          savedRaw = encoded;
        },
        readRaw: () => savedRaw,
      );

      releaseFirst.complete();
      expect(await first, isFalse);
      await secondStarted.future;
      expect(
        store.current(() => savedRaw),
        const RemoteDisplayScalePref(enabled: true, percent: 175),
      );

      releaseSecond.complete();
      expect(await second, isTrue);
      expect(savedRaw, 'on:175');
      expect(
        store.current(() => savedRaw),
        const RemoteDisplayScalePref(enabled: true, percent: 175),
      );
    });
  });

  group('iOS default session startup', () {
    final coordinator = IosChannelFallbackCoordinator.instance;

    setUp(coordinator.resetForTest);
    tearDown(coordinator.resetForTest);

    testWidgets(
        'waits for a failed pending global scale write before pushing a session',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      final navigator =
          tester.state<NavigatorState>(find.byType(Navigator).first);
      final writeStarted = Completer<void>();
      final releaseWrite = Completer<void>();
      String? written;
      final update = GlobalRemoteDisplayScaleStore.instance.update(
        const RemoteDisplayScalePref(enabled: true, percent: 150),
        write: (encoded) async {
          written = encoded;
          writeStarted.complete();
          await releaseWrite.future;
          throw StateError('disk full');
        },
        readRaw: () => 'off:150',
      );
      addTearDown(() {
        if (!releaseWrite.isCompleted) releaseWrite.complete();
      });
      await writeStarted.future;

      var pushed = 0;
      coordinator.debugPushSession = ({
        required navigator,
        required builder,
      }) async {
        pushed++;
        return null;
      };
      final session = coordinator.begin(
        navigator: navigator,
        hostPlan: _singleChannelHostPlan(),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(coordinator.currentRound, 1);
      expect(pushed, 0);

      releaseWrite.complete();
      expect(await update, isFalse);
      expect(written, 'on:150');
      await session;
      await GlobalRemoteDisplayScaleStore.instance.writer.idle;
      expect(pushed, 1);
    });

    testWidgets('does not push a session cancelled while waiting for the write',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      final navigator =
          tester.state<NavigatorState>(find.byType(Navigator).first);
      final writeStarted = Completer<void>();
      final releaseWrite = Completer<void>();
      final update = GlobalRemoteDisplayScaleStore.instance.update(
        const RemoteDisplayScalePref(enabled: true, percent: 150),
        write: (_) async {
          writeStarted.complete();
          await releaseWrite.future;
        },
        readRaw: () => 'off:150',
      );
      addTearDown(() {
        if (!releaseWrite.isCompleted) releaseWrite.complete();
      });
      await writeStarted.future;

      var pushed = 0;
      coordinator.debugPushSession = ({
        required navigator,
        required builder,
      }) async {
        pushed++;
        return null;
      };
      final session = coordinator.begin(
        navigator: navigator,
        hostPlan: _singleChannelHostPlan(),
      );
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(coordinator.currentRound, 1);
      expect(pushed, 0);

      coordinator.cancel();
      releaseWrite.complete();
      expect(await update, isTrue);
      await session;
      await GlobalRemoteDisplayScaleStore.instance.writer.idle;
      expect(pushed, 0);
    });
  });
}
