import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/mobile/widgets/ios_host_groups.dart';

void main() {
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
}
