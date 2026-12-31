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
}
