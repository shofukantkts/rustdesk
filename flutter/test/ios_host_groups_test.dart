import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/widgets/ios_host_groups.dart';
import 'package:flutter_hbb/mobile/widgets/ios_server_config_migration.dart';

class _FakeServerConfigStore {
  final Map<String, String> options = {};
  final Map<String, String> localOptions = {};
  final List<String> writes = [];
  Future<void> Function(String key, String value)? onWriteOption;
  Future<void> Function(String key, String value)? afterWriteOption;
  Future<void> Function(String key, String value)? afterWriteLocal;
  bool Function(String key, String value)? ignoreLocalWrite;

  Future<void> writeOption(String key, String value) async {
    if (onWriteOption != null) {
      await onWriteOption!(key, value);
    }
    options[key] = value;
    writes.add('option:$key=$value');
    if (afterWriteOption != null) {
      await afterWriteOption!(key, value);
    }
  }

  Future<void> writeLocal(String key, String value) async {
    writes.add('local:$key=$value');
    if (ignoreLocalWrite?.call(key, value) != true) {
      localOptions[key] = value;
    }
    if (afterWriteLocal != null) {
      await afterWriteLocal!(key, value);
    }
  }

  IosServerConfigMigration migration() => IosServerConfigMigration(
        readOption: (key) => options[key] ?? '',
        readLocalOption: (key) => localOptions[key] ?? '',
        readLocalOptionRaw: (key) => localOptions[key] ?? '',
        writeOption: writeOption,
        writeLocalOption: writeLocal,
      );
}

void main() {
  setUp(IosServerConfigMigrationCoordinator.resetForTesting);

  test('numeric ID ignores a stale direct-address flag', () {
    final channel = HostChannel.fromJson({
      'peerId': '1335010209',
      'label': 'LAN',
      'isDirectAddress': true,
    });

    expect(channel.isDirectAddress, isFalse);
    expect(hostChannelUsesTcpProbe(channel), isFalse);
    expect(hostChannelConnectId(channel.peerId), '1335010209');
    expect(hostChannelPriorityRank(channel), greaterThan(3));
    expect(
      hostChannelPriorityRank(channel, ipv6IdPreferred: true),
      lessThan(hostChannelPriorityRank(
        HostChannel(
          peerId: '100.64.0.10',
          label: 'Tailnet',
          isDirectAddress: true,
        ),
      )),
    );
  });

  test('direct endpoint classification is always derived from syntax', () {
    final channel = HostChannel(
      peerId: '192.168.1.20',
      label: 'LAN',
      isDirectAddress: false,
    );

    expect(channel.isDirectAddress, isTrue);
    expect(hostChannelUsesTcpProbe(channel), isTrue);
    expect(hostChannelPriorityRank(channel), 0);
  });

  test('channel order prefers IPv6-capable IDs only when available', () {
    final channels = [
      HostChannel(
        peerId: '1335010209',
        label: 'ID',
        isDirectAddress: false,
      ),
      HostChannel(
        peerId: 'frp.example.com:443',
        label: 'FRP',
        isDirectAddress: true,
      ),
      HostChannel(
        peerId: '100.64.0.10',
        label: 'Tailnet',
        isDirectAddress: true,
      ),
      HostChannel(
        peerId: '192.168.1.20',
        label: 'LAN',
        isDirectAddress: true,
      ),
    ];

    int compare(HostChannel left, HostChannel right, bool ipv6) =>
        hostChannelPriorityRank(
          left,
          ipv6IdPreferred: ipv6,
        ).compareTo(
          hostChannelPriorityRank(
            right,
            ipv6IdPreferred: ipv6,
          ),
        );

    final ipv4Order = [...channels]
      ..sort((left, right) => compare(left, right, false));
    expect(
      ipv4Order.map((channel) => channel.label),
      ['LAN', 'Tailnet', 'FRP', 'ID'],
    );

    final ipv6Order = [...channels]
      ..sort((left, right) => compare(left, right, true));
    expect(
      ipv6Order.map((channel) => channel.label),
      ['LAN', 'ID', 'Tailnet', 'FRP'],
    );
  });

  test('ID channel label explains that port probing is unsupported', () {
    final idChannel = HostChannel(
      peerId: '1335010209',
      label: 'ID',
      isDirectAddress: false,
    );
    expect(
      iosHostChannelProbeLabel(idChannel, probing: false),
      'ID 协商 · 不支持端口测速',
    );

    final withDelay = HostChannel(
      peerId: '1335010209',
      label: 'ID',
      isDirectAddress: false,
      lastRealDelayMs: 42,
      lastRealDelayAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    expect(
      iosHostChannelProbeLabel(withDelay, probing: false),
      'ID 协商 · 不支持端口测速 · 上次会话 RTT 42ms',
    );

    final direct = HostChannel(
      peerId: '192.168.1.20',
      label: 'LAN',
      isDirectAddress: true,
      lastRealDelayMs: 18,
      lastRealDelayAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    expect(
      iosHostChannelProbeLabel(direct, probing: false),
      '未测速 · 实测 18ms',
    );
    expect(
      iosHostChannelProbeLabel(
        direct,
        probing: false,
        probe: HostChannelProbe(
          channel: direct,
          state: HostProbeState.reachable,
          rttMs: 12,
        ),
      ),
      '端口可达 12ms · 实测 18ms',
    );
  });

  test('manual ID channel selection is not described as a fallback', () {
    final idChannel = HostChannel(
      peerId: '1335010209',
      label: 'ID',
      isDirectAddress: false,
    );
    expect(
      HostChannelChoice(channel: idChannel, fallback: false).toastText,
      'ID · ID 协商',
    );
    expect(
      HostChannelChoice(channel: idChannel, fallback: true).toastText,
      'ID · 直连探测失败，改用 ID',
    );
  });

  test('ID-only group resolves to ID negotiation, not direct probe failure',
      () async {
    IosHostGroups.instance.resetForTest();
    await IosHostGroups.instance.ensureGroupForPeer(
      '1335010209',
      hostname: 'host',
    );
    final choice = await IosHostGroups.instance.resolvePeer('1335010209');
    expect(choice, isNotNull);
    expect(choice!.fallback, isFalse);
    expect(choice.toastText, 'ID · ID 协商');
    expect(choice.toastText, isNot(contains('直连探测失败')));
  });

  test('old real delay sample is not refreshed by repeated polling', () async {
    IosHostGroups.instance.resetForTest();
    await IosHostGroups.instance.ensureGroupForPeer(
      '1335010209',
      hostname: 'host',
    );
    final sampleAt = DateTime.now().millisecondsSinceEpoch - 60000;
    await IosHostGroups.instance.recordRealDelay(
      '1335010209',
      42,
      sampledAtMs: sampleAt,
    );
    HostChannel channel() =>
        IosHostGroups.instance.groupForPeer('1335010209')!.channels.first;
    expect(channel().lastRealDelayAtMs, sampleAt);
    expect(channel().freshRealDelayMs, 42);

    // Repeated polls carrying the same sample timestamp and stale polls
    // without a new sample must keep the original timestamp.
    await IosHostGroups.instance.recordRealDelay(
      '1335010209',
      42,
      sampledAtMs: sampleAt,
    );
    await IosHostGroups.instance.recordRealDelay('1335010209', 42);
    expect(channel().lastRealDelayAtMs, sampleAt);

    final staleAt = DateTime.now().millisecondsSinceEpoch -
        5 * 60 * 1000 -
        1000;
    await IosHostGroups.instance.recordRealDelay(
      '1335010209',
      43,
      sampledAtMs: staleAt,
    );
    expect(channel().lastRealDelayAtMs, sampleAt);
    expect(channel().freshRealDelayMs, 42);
  });

  group('iOS default server config migration', () {
    test('explicit relay-only config is never cleared', () async {
      final store = _FakeServerConfigStore();
      store.options[IosServerConfigMigration.relayServerKey] =
          'relay.example.com:21117';

      final migrated = await store.migration().ensureDefaultServer();

      expect(migrated, isFalse);
      expect(
        store.options[IosServerConfigMigration.relayServerKey],
        'relay.example.com:21117',
      );
      expect(
        store.options[IosServerConfigMigration.rendezvousServerKey],
        isNull,
      );
      expect(store.options[IosServerConfigMigration.keyOptionKey], isNull);
      expect(store.writes, isEmpty);
      expect(store.localOptions, isEmpty);
    });

    test('partial default write failure does not set the marker', () async {
      final store = _FakeServerConfigStore();
      var failKeyWrite = true;
      store.onWriteOption = (key, value) async {
        if (key == IosServerConfigMigration.keyOptionKey && failKeyWrite) {
          failKeyWrite = false;
          throw StateError('key write failed');
        }
      };

      await expectLater(
        store.migration().ensureDefaultServer(),
        throwsStateError,
      );
      expect(
        store.options[IosServerConfigMigration.rendezvousServerKey],
        IosServerConfigMigration.defaultHbbsHost,
      );
      expect(store.options[IosServerConfigMigration.keyOptionKey], isNull);
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        isNull,
      );
      expect(store.localOptions, isEmpty);

      final recovered = await store.migration().ensureDefaultServer();
      expect(recovered, isTrue);
      expect(
        store.options[IosServerConfigMigration.keyOptionKey],
        IosServerConfigMigration.defaultHbbsKey,
      );
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        'Y',
      );
      expect(store.localOptions[kOptionEnableUdpPunch], 'Y');
      expect(store.localOptions[kOptionEnableIpv6Punch], 'Y');
      expect(store.localOptions[kOptionEnableWebrtc], 'N');
      expect(store.localOptions[kOptionEnableTcpPunch], 'N');
    });

    test('startup migration and settings save are serialized', () async {
      final store = _FakeServerConfigStore();
      final order = <String>[];
      final hostWriteStarted = Completer<void>();
      final releaseHostWrite = Completer<void>();
      store.onWriteOption = (key, value) async {
        if (key == IosServerConfigMigration.rendezvousServerKey &&
            value == IosServerConfigMigration.defaultHbbsHost &&
            !hostWriteStarted.isCompleted) {
          order.add('migration:host-write-start');
          hostWriteStarted.complete();
          await releaseHostWrite.future;
          order.add('migration:host-write-end');
        }
      };

      final migrationFuture = IosServerConfigMigrationCoordinator.run(
        () => store.migration().ensureDefaultServer(),
      );
      await hostWriteStarted.future;

      var saveStarted = false;
      final saveFuture = IosServerConfigMigrationCoordinator.run(() async {
        saveStarted = true;
        order.add('settings-save');
        await store.writeOption(
          IosServerConfigMigration.rendezvousServerKey,
          'custom.example.com',
        );
        await store.writeOption(
          IosServerConfigMigration.keyOptionKey,
          'custom-key',
        );
      });
      await pumpEventQueue();
      expect(saveStarted, isFalse);

      releaseHostWrite.complete();
      await migrationFuture;
      await saveFuture;
      expect(
        order,
        [
          'migration:host-write-start',
          'migration:host-write-end',
          'settings-save',
        ],
      );
      expect(
        store.options[IosServerConfigMigration.rendezvousServerKey],
        'custom.example.com',
      );
      expect(
        store.options[IosServerConfigMigration.keyOptionKey],
        'custom-key',
      );
    });

    test('migration stops when a custom server appears between awaits',
        () async {
      final store = _FakeServerConfigStore();
      var switched = false;
      store.afterWriteOption = (key, value) async {
        if (key == IosServerConfigMigration.rendezvousServerKey && !switched) {
          switched = true;
          store.options[IosServerConfigMigration.rendezvousServerKey] =
              'custom.example.com';
          store.options[IosServerConfigMigration.keyOptionKey] = 'custom-key';
        }
      };

      final migrated = await store.migration().ensureDefaultServer();

      expect(migrated, isFalse);
      expect(
        store.options[IosServerConfigMigration.rendezvousServerKey],
        'custom.example.com',
      );
      expect(
        store.options[IosServerConfigMigration.keyOptionKey],
        'custom-key',
      );
      expect(store.localOptions, isEmpty);
    });

    test('built-in target classifier treats explicit relay as custom', () {
      expect(
        IosServerConfigMigration.isBuiltInDefaultTarget(
          rendezvousServer: '',
          key: '',
          relayServer: 'relay.example.com',
        ),
        isFalse,
      );
      expect(
        IosServerConfigMigration.isBuiltInDefaultTarget(
          rendezvousServer: IosServerConfigMigration.defaultHbbsHost,
          key: '',
          relayServer: '',
        ),
        isTrue,
      );
    });

    test('saving ID server keeps an explicit relay server', () async {
      final store = _FakeServerConfigStore();
      store.options[IosServerConfigMigration.relayServerKey] =
          'relay.example.com:21117';

      await IosServerConfigMigration.saveIdServer(
        rendezvousServer: ' custom.example.com ',
        key: ' custom-key ',
        writeOption: store.writeOption,
      );

      expect(
        store.options[IosServerConfigMigration.relayServerKey],
        'relay.example.com:21117',
      );
      expect(
        store.options[IosServerConfigMigration.rendezvousServerKey],
        'custom.example.com',
      );
      expect(
        store.options[IosServerConfigMigration.keyOptionKey],
        'custom-key',
      );
      expect(
        store.writes.any((write) => write.contains('relay-server')),
        isFalse,
      );
    });

    test('migration never sets the marker when a local write does not stick',
        () async {
      final store = _FakeServerConfigStore();
      store.ignoreLocalWrite = (key, value) =>
          key == kOptionEnableWebrtc && value == 'N';

      final migrated = await store.migration().ensureDefaultServer();

      expect(migrated, isFalse);
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        isNull,
      );
      expect(store.localOptions[kOptionEnableTcpPunch], 'N');
    });

    test('migration keeps the marker unset when enable-webrtc reads back as '
        'the missing-value fallback', () async {
      final store = _FakeServerConfigStore();
      store.ignoreLocalWrite = (key, value) =>
          key == kOptionEnableWebrtc && value == 'N';
      final migration = IosServerConfigMigration(
        readOption: (key) => store.options[key] ?? '',
        readLocalOption: (key) => key == kOptionEnableWebrtc
            ? (store.localOptions[key] ?? 'N')
            : (store.localOptions[key] ?? ''),
        writeOption: store.writeOption,
        writeLocalOption: store.writeLocal,
      );

      final migrated = await migration.ensureDefaultServer();

      expect(migrated, isFalse);
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        isNull,
      );
    });

    test('migration verifies an explicit enable-webrtc N through the raw reader',
        () async {
      final store = _FakeServerConfigStore();
      final migration = IosServerConfigMigration(
        readOption: (key) => store.options[key] ?? '',
        readLocalOption: (key) => key == kOptionEnableWebrtc
            ? (store.localOptions[key] ?? 'N')
            : (store.localOptions[key] ?? ''),
        readLocalOptionRaw: (key) => store.localOptions[key] ?? '',
        writeOption: store.writeOption,
        writeLocalOption: store.writeLocal,
      );

      final migrated = await migration.ensureDefaultServer();

      expect(migrated, isTrue);
      expect(store.localOptions[kOptionEnableWebrtc], 'N');
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        'Y',
      );
    });

    test('migration awaits an async raw local option reader', () async {
      final store = _FakeServerConfigStore();
      final migration = IosServerConfigMigration(
        readOption: (key) => store.options[key] ?? '',
        readLocalOption: (key) => key == kOptionEnableWebrtc
            ? (store.localOptions[key] ?? 'N')
            : (store.localOptions[key] ?? ''),
        readLocalOptionRaw: (key) async => store.localOptions[key],
        writeOption: store.writeOption,
        writeLocalOption: store.writeLocal,
      );

      final migrated = await migration.ensureDefaultServer();

      expect(migrated, isTrue);
      expect(store.localOptions[kOptionEnableWebrtc], 'N');
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        'Y',
      );
    });

    test('migration stops when server config changes during a p2p write',
        () async {
      final store = _FakeServerConfigStore();
      var switched = false;
      store.afterWriteLocal = (key, value) async {
        if (!switched && key == kOptionEnableUdpPunch && value == 'Y') {
          switched = true;
          store.options[IosServerConfigMigration.rendezvousServerKey] =
              'custom.example.com';
        }
      };

      final migrated = await store.migration().ensureDefaultServer();

      expect(migrated, isFalse);
      expect(
        store.options[IosServerConfigMigration.rendezvousServerKey],
        'custom.example.com',
      );
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        isNull,
      );
    });

    test('migration requires the marker write to read back as Y', () async {
      final store = _FakeServerConfigStore();
      store.ignoreLocalWrite = (key, value) =>
          key == IosServerConfigMigration.p2pMigrationMarkerKey;

      final migrated = await store.migration().ensureDefaultServer();

      expect(migrated, isFalse);
      expect(
        store.localOptions[IosServerConfigMigration.p2pMigrationMarkerKey],
        isNull,
      );
    });
  });
}
