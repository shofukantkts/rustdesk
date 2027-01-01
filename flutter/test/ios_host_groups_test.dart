import 'dart:async';
import 'dart:io' as io;

import 'package:flutter/material.dart';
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

  group('ordered connection plan', () {
    HostChannel channel(String peerId, String label) => HostChannel(
          peerId: peerId,
          label: label,
          isDirectAddress: false,
        );

    HostChannelProbe reachable(HostChannel c, [int? rtt]) => HostChannelProbe(
          channel: c,
          state: HostProbeState.reachable,
          rttMs: rtt,
        );

    HostChannelProbe unreachable(HostChannel c) => HostChannelProbe(
          channel: c,
          state: HostProbeState.unreachable,
        );

    final lan = channel('192.168.1.20', 'LAN');
    final tailnet = channel('100.64.0.10', 'Tailnet');
    final frp = channel('frp.example.com:443', 'FRP');
    final id = channel('1335010209', 'ID');

    HostGroup group(
      List<HostChannel> channels, {
      bool confirmed = true,
      Set<String> autoPublicPeerIds = const <String>{},
      bool autoFallback = true,
    }) =>
        HostGroup(
          id: 'host:test',
          displayName: 'host',
          channels: channels,
          channelBindingConfirmed: confirmed,
          autoPublicPeerIds: autoPublicPeerIds,
          autoFallback: autoFallback,
        );

    List<String> labelsOf(HostConnectionPlan? plan) =>
        plan?.candidates.map((c) => c.channel.label).toList() ?? const [];

    test('order is LAN, IPv6-capable numeric ID, Tailnet, confirmed FRP', () {
      final probes = {
        lan.peerId: reachable(lan, 5),
        tailnet.peerId: reachable(tailnet, 40),
        frp.peerId: reachable(frp, 20),
      };
      final plan = resolveConnectionPlan(
        group([id, frp, tailnet, lan], autoPublicPeerIds: {frp.peerId}),
        ipv6IdPreferred: true,
        probes: probes,
      );
      expect(labelsOf(plan), ['LAN', 'ID', 'Tailnet', 'FRP']);
      expect(plan!.candidates[1].isIpv6Id, isTrue);
      expect(plan.candidates[1].priority, 1);
      expect(plan.allowsAutomaticFallback, isTrue);
    });

    test('without local IPv6 the numeric ID stays the last attempt', () {
      final probes = {
        lan.peerId: reachable(lan, 5),
        tailnet.peerId: reachable(tailnet, 40),
        frp.peerId: reachable(frp, 20),
      };
      final plan = resolveConnectionPlan(
        group([id, frp, tailnet, lan], autoPublicPeerIds: {frp.peerId}),
        ipv6IdPreferred: false,
        probes: probes,
      );
      expect(labelsOf(plan), ['LAN', 'Tailnet', 'FRP', 'ID']);
      expect(plan!.candidates.last.isIpv6Id, isFalse);
      expect(plan.candidates.last.priority, 4);
    });

    test('non-numeric ID does not get the IPv6 preference', () {
      final custom = channel('my-custom-id', 'ID');
      final plan = resolveConnectionPlan(
        group([custom, tailnet]),
        ipv6IdPreferred: true,
        probes: {tailnet.peerId: reachable(tailnet, 40)},
      );
      expect(labelsOf(plan), ['Tailnet', 'ID']);
      expect(plan!.candidates.first.kind, HostChannelKind.tailnet);
      expect(plan.candidates.last.isIpv6Id, isFalse);
      expect(plan.candidates.last.priority, 4);
    });

    test('unreachable direct channels are dropped from the plan', () {
      final probes = {
        lan.peerId: unreachable(lan),
        tailnet.peerId: reachable(tailnet, 40),
        frp.peerId: unreachable(frp),
      };
      final plan = resolveConnectionPlan(
        group([lan, id, tailnet, frp], autoPublicPeerIds: {frp.peerId}),
        ipv6IdPreferred: false,
        probes: probes,
      );
      expect(labelsOf(plan), ['Tailnet', 'ID']);
    });

    test('bare public TCP FRP is manual-only unless the user allows it', () {
      final probes = {
        lan.peerId: reachable(lan, 5),
        tailnet.peerId: reachable(tailnet, 40),
        frp.peerId: reachable(frp, 20),
      };
      final manualOnly = resolveConnectionPlan(
        group([lan, id, tailnet, frp]),
        ipv6IdPreferred: true,
        probes: probes,
      );
      expect(labelsOf(manualOnly), ['LAN', 'ID', 'Tailnet']);
      expect(manualOnly!.autoPublicPeerIds, isEmpty);

      final allowed = resolveConnectionPlan(
        group([lan, id, tailnet, frp], autoPublicPeerIds: {frp.peerId}),
        ipv6IdPreferred: true,
        probes: probes,
      );
      expect(labelsOf(allowed), ['LAN', 'ID', 'Tailnet', 'FRP']);
      expect(allowed!.candidates.last.kind, HostChannelKind.frp);
      expect(allowed.autoPublicPeerIds.contains(frp.peerId), isTrue);
    });

    test('candidates are de-duplicated by effective dial endpoint', () {
      final lanWithPort = channel('192.168.1.20:21118', 'LAN');
      final plan = resolveConnectionPlan(
        group([lan, lanWithPort, id, id, tailnet]),
        ipv6IdPreferred: false,
        probes: {
          lan.peerId: reachable(lan, 5),
          lanWithPort.peerId: reachable(lanWithPort, 6),
          tailnet.peerId: reachable(tailnet, 40),
        },
      );
      expect(labelsOf(plan), ['LAN', 'Tailnet', 'ID']);
      expect(
        plan!.candidates.map((c) => c.connectId).toSet().length,
        plan.candidates.length,
      );
      expect(plan.candidates.first.connectId, '192.168.1.20');
    });

    test('unconfirmed multi-channel group never gets an automatic plan', () {
      final plan = resolveConnectionPlan(
        group([lan, tailnet], confirmed: false),
        ipv6IdPreferred: true,
        probes: {
          lan.peerId: reachable(lan, 5),
          tailnet.peerId: reachable(tailnet, 40),
        },
      );
      expect(plan, isNull);
    });

    test('group whose only reachable channel is disallowed FRP has no plan',
        () {
      final plan = resolveConnectionPlan(
        group([frp, lan]),
        ipv6IdPreferred: true,
        probes: {
          frp.peerId: reachable(frp, 20),
          lan.peerId: unreachable(lan),
        },
      );
      expect(plan, isNull);
    });

    test('single unconfirmed address is not a multi-channel fallback plan', () {
      final plan = resolveConnectionPlan(
        group([lan], confirmed: false),
        ipv6IdPreferred: true,
        probes: {lan.peerId: reachable(lan, 5)},
      );
      expect(plan, isNotNull);
      expect(plan!.candidates, hasLength(1));
      expect(plan.isMultiChannel, isFalse);
      expect(plan.allowsAutomaticFallback, isFalse);
    });

    test('confirmed group honours the auto fallback switch', () {
      final plan = resolveConnectionPlan(
        group([lan, tailnet], autoFallback: false),
        ipv6IdPreferred: true,
        probes: {
          lan.peerId: reachable(lan, 5),
          tailnet.peerId: reachable(tailnet, 40),
        },
      );
      expect(plan!.allowsAutomaticFallback, isFalse);
    });

    test('public endpoint auto allowance defaults to off and persists by id',
        () {
      final defaultGroup = HostGroup.fromJson({
        'id': 'g',
        'displayName': 'host',
        'channels': [
          {'peerId': 'frp.example.com:443', 'label': 'FRP'},
        ],
      });
      expect(defaultGroup.autoPublicPeerIds, isEmpty);
      expect(defaultGroup.autoFallback, isTrue);
      final roundTrip = HostGroup.fromJson(defaultGroup.toJson());
      expect(roundTrip.autoPublicPeerIds, isEmpty);
      final allowed = HostGroup.fromJson({
        ...defaultGroup.toJson(),
        'autoPublicPeerIds': ['frp.example.com:443'],
      });
      expect(allowed.autoPublicPeerIds, {'frp.example.com:443'});
      final legacy = HostGroup.fromJson({
        ...defaultGroup.toJson(),
        'autoFrpAllowed': true,
      });
      expect(legacy.autoPublicPeerIds, {'frp.example.com:443'});
    });

    test('public endpoint authorization ignores the editable label', () {
      final publicBlankLabel = channel('frp.example.com:443', '');
      final publicLookalike = channel('tunnel.example.com:21118', 'LAN');
      final privateLabeledFrp = channel('192.168.1.20:21118', 'FRP');
      expect(hostChannelKind(publicBlankLabel), HostChannelKind.frp);
      expect(hostChannelKind(publicLookalike), HostChannelKind.frp);
      expect(hostChannelKind(privateLabeledFrp), HostChannelKind.lan);

      final probes = {
        publicBlankLabel.peerId: reachable(publicBlankLabel, 10),
        publicLookalike.peerId: reachable(publicLookalike, 11),
        privateLabeledFrp.peerId: reachable(privateLabeledFrp, 5),
      };
      final plan = resolveConnectionPlan(
        group([id, publicBlankLabel, publicLookalike, privateLabeledFrp]),
        ipv6IdPreferred: false,
        probes: probes,
      );
      expect(
        plan!.candidates.map((c) => c.channel.peerId).toList(),
        ['192.168.1.20:21118', '1335010209'],
      );

      final authorized = resolveConnectionPlan(
        group([
          id,
          publicBlankLabel,
          publicLookalike,
          privateLabeledFrp,
        ], autoPublicPeerIds: {
          publicBlankLabel.peerId,
        }),
        ipv6IdPreferred: false,
        probes: probes,
      );
      expect(
        authorized!.candidates.map((c) => c.channel.peerId).toList(),
        ['192.168.1.20:21118', 'frp.example.com:443', '1335010209'],
      );
    });

    test('removeChannel keeps remaining autoFallback and public allowances',
        () async {
      IosHostGroups.instance.resetForTest();
      final group = await IosHostGroups.instance.ensureGroupForPeer(
        '192.168.1.20',
        hostname: 'host',
      );
      await IosHostGroups.instance
          .addChannelToGroup(group.id, 'frp.example.com:443', label: 'FRP');
      await IosHostGroups.instance
          .addChannelToGroup(group.id, 'tunnel.example.com:21118');
      await IosHostGroups.instance.confirmGroupBinding(
        group.id,
        expectedPeerIds: {
          '192.168.1.20',
          'frp.example.com:443',
          'tunnel.example.com:21118',
        },
      );
      await IosHostGroups.instance.setAutoFallback(group.id, false);
      await IosHostGroups.instance.setAutoPublicEndpointAllowed(
        group.id,
        'frp.example.com:443',
        true,
      );
      await IosHostGroups.instance.setAutoPublicEndpointAllowed(
        group.id,
        'tunnel.example.com:21118',
        true,
      );
      await IosHostGroups.instance
          .removeChannel(group.id, 'frp.example.com:443');
      final remaining = IosHostGroups.instance.groupById(group.id)!;
      expect(remaining.autoFallback, isFalse);
      expect(remaining.autoPublicPeerIds, {'tunnel.example.com:21118'});
      expect(remaining.channelBindingConfirmed, isTrue);
    });

    test('channel success records the raw channel peer id with port',
        () async {
      IosHostGroups.instance.resetForTest();
      final group = await IosHostGroups.instance.ensureGroupForPeer(
        '192.168.1.20:21118',
        hostname: 'host',
      );
      expect(group.channels.first.peerId, '192.168.1.20:21118');
      expect(hostChannelConnectId(group.channels.first.peerId), '192.168.1.20');
      final at = DateTime.now().millisecondsSinceEpoch;
      await IosHostGroups.instance.recordChannelSuccess(
        '192.168.1.20:21118',
        direct: true,
        streamType: 'TCP',
        sampledAtMs: at,
      );
      final channel = IosHostGroups.instance
          .groupById(group.id)!
          .channels
          .first;
      expect(channel.peerId, '192.168.1.20:21118');
      expect(channel.lastSuccessAtMs, at);
    });

    test('channel success only marks an IPv6 win when direct IPv6 won', () async {
      IosHostGroups.instance.resetForTest();
      await IosHostGroups.instance.ensureGroupForPeer(
        '1335010209',
        hostname: 'host',
      );
      HostChannel channel() =>
          IosHostGroups.instance.groupForPeer('1335010209')!.channels.first;
      final first = DateTime.now().millisecondsSinceEpoch - 1000;
      await IosHostGroups.instance.recordChannelSuccess(
        '1335010209',
        direct: false,
        streamType: 'Relay',
        sampledAtMs: first,
      );
      expect(channel().lastSuccessAtMs, first);
      expect(channel().lastIpv6WinAtMs, isNull);

      final second = first + 500;
      await IosHostGroups.instance.recordChannelSuccess(
        '1335010209',
        direct: true,
        streamType: 'IPv6',
        sampledAtMs: second,
      );
      expect(channel().lastSuccessAtMs, second);
      expect(channel().lastIpv6WinAtMs, second);

      final third = second + 500;
      await IosHostGroups.instance.recordChannelSuccess(
        '1335010209',
        direct: true,
        streamType: 'IPv6',
        sampledAtMs: third,
      );
      expect(channel().lastIpv6WinAtMs, third);

      final fourth = third + 500;
      await IosHostGroups.instance.recordChannelSuccess(
        '1335010209',
        direct: true,
        streamType: 'TCP',
        sampledAtMs: fourth,
      );
      expect(channel().lastSuccessAtMs, fourth);
      expect(channel().lastIpv6WinAtMs, third);
    });
  });

  group('quick connect authorization', () {
    Future<io.ServerSocket> startProbeServer() async {
      final server =
          await io.ServerSocket.bind(io.InternetAddress.loopbackIPv4, 0);
      final sockets = <io.Socket>[];
      server.listen((socket) {
        sockets.add(socket);
        socket.add(const <int>[1]);
        unawaited(socket.flush().catchError((_) {}));
      });
      addTearDown(() async {
        for (final socket in sockets) {
          socket.destroy();
        }
        await server.close();
      });
      return server;
    }

    test('sole unauthorized public endpoint yields no plan and no quick choice',
        () async {
      IosHostGroups.instance.resetForTest();
      addTearDown(IosHostGroups.instance.resetForTest);
      final server = await startProbeServer();
      final peerId = 'localhost:${server.port}';
      final created = await IosHostGroups.instance.ensureGroupForPeer(
        peerId,
        hostname: 'host',
      );
      expect(hostChannelKind(created.channels.single), HostChannelKind.frp);

      expect(
        await IosHostGroups.instance.resolvePeer(peerId, quick: true),
        isNull,
      );
      expect(
        await IosHostGroups.instance.resolvePlanForPeer(peerId, quick: true),
        isNull,
      );

      await IosHostGroups.instance
          .setAutoPublicEndpointAllowed(created.id, peerId, true);
      final plan = await IosHostGroups.instance
          .resolvePlanForPeer(peerId, quick: true);
      expect(plan, isNotNull);
      expect(plan!.candidates.single.kind, HostChannelKind.frp);
    });

    test('plan probes re-read latest members and public authorization', () async {
      IosHostGroups.instance.resetForTest();
      addTearDown(IosHostGroups.instance.resetForTest);
      final server = await startProbeServer();
      final frp = 'localhost:${server.port}';
      final created = await IosHostGroups.instance.ensureGroupForPeer(
        '1335010209',
        hostname: 'host',
      );
      await IosHostGroups.instance.addChannelToGroup(created.id, frp);
      await IosHostGroups.instance.confirmGroupBinding(
        created.id,
        expectedPeerIds: {'1335010209', frp},
      );
      await IosHostGroups.instance
          .setAutoPublicEndpointAllowed(created.id, frp, true);

      // The member list changes while the probe is running.
      final memberChange =
          IosHostGroups.instance.resolvePlanForPeer('1335010209', quick: true);
      await IosHostGroups.instance.removeChannel(created.id, '1335010209');
      final afterMemberChange = await memberChange;
      expect(afterMemberChange, isNotNull);
      expect(
        afterMemberChange!.candidates.map((c) => c.channel.peerId).toList(),
        [frp],
      );

      // Authorization is revoked while a fresh probe is running.
      final authChange =
          IosHostGroups.instance.resolvePlanForPeer(frp, quick: true);
      await IosHostGroups.instance
          .setAutoPublicEndpointAllowed(created.id, frp, false);
      expect(await authChange, isNull);
    });

    test('deleting a channel during probing cannot leave a direct fallback',
        () async {
      IosHostGroups.instance.resetForTest();
      addTearDown(IosHostGroups.instance.resetForTest);
      final server = await startProbeServer();
      final lan = '127.0.0.1:${server.port}';
      final public = 'localhost:${server.port}';
      final created = await IosHostGroups.instance.ensureGroupForPeer(
        lan,
        hostname: 'host',
      );
      await IosHostGroups.instance.addChannelToGroup(created.id, public);
      await IosHostGroups.instance.confirmGroupBinding(
        created.id,
        expectedPeerIds: {lan, public},
      );

      final resolving =
          IosHostGroups.instance.resolvePlanForPeer(lan, quick: true);
      await IosHostGroups.instance.removeChannel(created.id, lan);
      final plan = await resolving;

      expect(IosHostGroups.instance.groupForPeer(lan), isNull);
      expect(plan, isNull,
          reason: 'the remaining unauthorized public endpoint must not be used');
      expect(hasIosConnectablePlan(plan), isFalse,
          reason: 'quick connect may not turn an empty plan into a direct dial');
    });

    test('adding an unconfirmed member during probing revokes the choice',
        () async {
      IosHostGroups.instance.resetForTest();
      addTearDown(IosHostGroups.instance.resetForTest);
      final server = await startProbeServer();
      final frp = 'localhost:${server.port}';
      const id = '1335010209';
      final created = await IosHostGroups.instance.ensureGroupForPeer(
        id,
        hostname: 'host',
      );
      await IosHostGroups.instance.addChannelToGroup(created.id, frp);
      await IosHostGroups.instance.confirmGroupBinding(
        created.id,
        expectedPeerIds: {id, frp},
      );
      await IosHostGroups.instance
          .setAutoPublicEndpointAllowed(created.id, frp, true);

      final resolving = IosHostGroups.instance.resolvePeer(id, quick: true);
      await IosHostGroups.instance
          .addChannelToGroup(created.id, '192.168.1.99');
      final choice = await resolving;

      expect(choice, isNull,
          reason: 'a new member clears binding confirmation while probes run');
    });
  });

  group('IosHostGroupSheet manual channel selection', () {
    Future<HostConnectionPlan?> openSheetAndTapChannel(
      WidgetTester tester, {
      required String groupId,
      required String peerId,
      required String hostname,
      required String tapText,
    }) async {
      HostConnectionPlan? result;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showModalBottomSheet<HostConnectionPlan>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => IosHostGroupSheet(
                      groupId: groupId,
                      peerId: peerId,
                      hostname: hostname,
                    ),
                  );
                },
                child: const Text('open-sheet'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open-sheet'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tapText));
      await tester.pumpAndSettle();
      // Let the fire-and-forget direct-address probe time out and settle so no
      // timer outlives the widget test.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      return result;
    }

    testWidgets('tapping a direct channel returns a single-candidate plan',
        (tester) async {
      IosHostGroups.instance.resetForTest();
      addTearDown(IosHostGroups.instance.resetForTest);
      final created = await IosHostGroups.instance.ensureGroupForPeer(
        '192.168.1.8:21118',
        hostname: 'host',
      );
      final channel = created.channels.first;
      expect(channel.isDirectAddress, isTrue);

      final plan = await openSheetAndTapChannel(
        tester,
        groupId: created.id,
        peerId: channel.peerId,
        hostname: 'host',
        tapText: '192.168.1.8:21118',
      );

      expect(tester.takeException(), isNull);
      expect(plan, isNotNull);
      expect(plan!.groupId, created.id);
      expect(plan.bindingConfirmed, isFalse);
      expect(plan.autoFallback, isFalse);
      expect(plan.manualSelection, isTrue);
      expect(plan.candidates, hasLength(1));
      expect(plan.first.channel.peerId, channel.peerId);
      expect(plan.first.connectId, hostChannelConnectId(channel.peerId));
      expect(plan.first.connectId, '192.168.1.8');
      expect(plan.first.kind, hostChannelKind(channel));
    });

    testWidgets(
        'tapping a channel in an unconfirmed multi-channel group returns it',
        (tester) async {
      IosHostGroups.instance.resetForTest();
      addTearDown(IosHostGroups.instance.resetForTest);
      final created = await IosHostGroups.instance.ensureGroupForPeer(
        '192.168.1.8:21118',
        hostname: 'host',
      );
      await IosHostGroups.instance
          .addChannelToGroup(created.id, '1335010209');
      final group = IosHostGroups.instance.groupById(created.id)!;
      expect(group.channels, hasLength(2));
      expect(group.channelBindingConfirmed, isFalse);

      final plan = await openSheetAndTapChannel(
        tester,
        groupId: created.id,
        peerId: '192.168.1.8:21118',
        hostname: 'host',
        tapText: '1335010209',
      );

      expect(tester.takeException(), isNull);
      expect(plan, isNotNull);
      expect(plan!.groupId, created.id);
      expect(plan.autoFallback, isFalse);
      expect(plan.manualSelection, isTrue);
      expect(plan.candidates, hasLength(1));
      expect(plan.first.channel.peerId, '1335010209');
      expect(plan.first.connectId, hostChannelConnectId('1335010209'));
      expect(plan.first.kind, HostChannelKind.id);
      expect(plan.allowsAutomaticFallback, isFalse);
    });

    testWidgets('tapping an ID channel returns a manual non-fallback plan',
        (tester) async {
      IosHostGroups.instance.resetForTest();
      addTearDown(IosHostGroups.instance.resetForTest);
      final created = await IosHostGroups.instance.ensureGroupForPeer(
        '1335010209',
        hostname: 'host',
      );
      final group = IosHostGroups.instance.groupById(created.id)!;
      final candidate = group.channels.first;
      expect(hostChannelKind(candidate), HostChannelKind.id);

      final plan = await openSheetAndTapChannel(
        tester,
        groupId: created.id,
        peerId: candidate.peerId,
        hostname: 'host',
        tapText: '1335010209',
      );

      expect(tester.takeException(), isNull);
      expect(plan, isNotNull);
      expect(plan!.groupId, created.id);
      expect(plan.manualSelection, isTrue);
      expect(plan.autoFallback, isFalse);
      expect(plan.allowsAutomaticFallback, isFalse);
      expect(plan.candidates, hasLength(1));
      expect(plan.first.channel.peerId, candidate.peerId);
      expect(plan.first.kind, HostChannelKind.id);

      final anyDirectCandidate =
          plan.candidates.any((c) => c.kind != HostChannelKind.id);
      final choice = HostChannelChoice(
        channel: plan.first.channel,
        fallback: !plan.manualSelection &&
            plan.first.kind == HostChannelKind.id &&
            !anyDirectCandidate,
        rttMs: plan.first.rttMs,
      );
      expect(choice.toastText, 'ID · ID 协商');
      expect(choice.toastText, isNot(contains('失败')));
      expect(choice.toastText, isNot(contains('改用')));
    });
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
