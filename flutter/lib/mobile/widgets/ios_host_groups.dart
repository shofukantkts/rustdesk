import 'dart:async';
import 'dart:convert';
import 'dart:io'
    if (dart.library.html) 'ios_host_groups.dart'
    if (dart.library.js_interop) 'ios_host_groups.dart' as io;

import 'package:flutter/material.dart';

import '../../common.dart';
import '../../models/platform_model.dart';

const String _iosHostGroupsOptionKey = 'ios-host-groups-v1';
const int _defaultDirectPort = 21118;
const Duration _defaultProbeTimeout = Duration(milliseconds: 900);
const Duration _quickProbeTimeout = Duration(milliseconds: 700);

// Conditional self-import selects this stub on web, where dart:io is absent.
class Socket {
  static Future<Socket> connect(
    String host,
    int port, {
    Duration? timeout,
  }) async =>
      throw UnsupportedError('TCP probing requires dart:io');

  void destroy() {}
}

class HostChannel {
  const HostChannel({
    required this.peerId,
    required this.label,
    required this.isDirectAddress,
  });

  final String peerId;
  final String label;
  final bool isDirectAddress;

  factory HostChannel.fromJson(Map<String, dynamic> json) {
    final peerId = (json['peerId'] ?? '').toString().trim();
    final rawLabel = (json['label'] ?? '').toString().trim();
    final direct = json['isDirectAddress'];
    return HostChannel(
      peerId: peerId,
      label: rawLabel.isEmpty ? inferHostChannelLabel(peerId) : rawLabel,
      isDirectAddress:
          direct is bool ? direct : _parseDirectHostAddress(peerId) != null,
    );
  }

  Map<String, dynamic> toJson() => {
        'peerId': peerId,
        'label': label,
        'isDirectAddress': isDirectAddress,
      };

  HostChannel copyWith({String? label}) => HostChannel(
        peerId: peerId,
        label: label ?? this.label,
        isDirectAddress: isDirectAddress,
      );
}

class HostGroup {
  const HostGroup({
    required this.id,
    required this.displayName,
    required this.channels,
    this.lastSuccessfulPeerId,
  });

  final String id;
  final String displayName;
  final List<HostChannel> channels;
  final String? lastSuccessfulPeerId;

  factory HostGroup.fromJson(Map<String, dynamic> json) {
    final rawChannels = json['channels'];
    final channels = <HostChannel>[];
    if (rawChannels is List) {
      for (final rawChannel in rawChannels) {
        if (rawChannel is Map) {
          final channel =
              HostChannel.fromJson(Map<String, dynamic>.from(rawChannel));
          if (channel.peerId.isNotEmpty) channels.add(channel);
        }
      }
    }
    final last = (json['lastSuccessfulPeerId'] ?? '').toString().trim();
    return HostGroup(
      id: (json['id'] ?? '').toString(),
      displayName: (json['displayName'] ?? '').toString(),
      channels: channels,
      lastSuccessfulPeerId: last.isEmpty ? null : last,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'displayName': displayName,
        'channels': channels.map((channel) => channel.toJson()).toList(),
        'lastSuccessfulPeerId': lastSuccessfulPeerId,
      };

  HostGroup copyWith({
    String? displayName,
    List<HostChannel>? channels,
    String? lastSuccessfulPeerId,
  }) =>
      HostGroup(
        id: id,
        displayName: displayName ?? this.displayName,
        channels: channels ?? this.channels,
        lastSuccessfulPeerId: lastSuccessfulPeerId ?? this.lastSuccessfulPeerId,
      );
}

enum HostProbeState { reachable, unreachable, fallback }

class HostChannelProbe {
  const HostChannelProbe({
    required this.channel,
    required this.state,
    this.rttMs,
  });

  final HostChannel channel;
  final HostProbeState state;
  final int? rttMs;
}

class HostChannelChoice {
  const HostChannelChoice({
    required this.channel,
    required this.fallback,
    this.rttMs,
  });

  final HostChannel channel;
  final bool fallback;
  final int? rttMs;

  String get toastText {
    final suffix = rttMs == null ? '回退' : '${rttMs}ms';
    return '${channel.label} · $suffix';
  }
}

class _HostAddress {
  const _HostAddress(this.host, this.port);

  final String host;
  final int port;
}

bool _isIpv4(String value) {
  final parts = value.split('.');
  if (parts.length != 4) return false;
  for (final part in parts) {
    if (part.isEmpty || int.tryParse(part) == null) return false;
    final octet = int.parse(part);
    if (octet < 0 || octet > 255) return false;
  }
  return true;
}

bool _looksLikeHostname(String value) {
  if (value.isEmpty || value.startsWith('.') || value.endsWith('.')) {
    return false;
  }
  return RegExp(r'^[A-Za-z0-9.-]+$').hasMatch(value);
}

_HostAddress? _parseDirectHostAddress(String peerId) {
  final raw = peerId.trim();
  if (raw.isEmpty || raw.contains('@') || raw.contains('/')) return null;

  if (raw.startsWith('[')) {
    final closing = raw.indexOf(']');
    if (closing <= 1) return null;
    final host = raw.substring(1, closing);
    if (host.isEmpty) return null;
    final rest = raw.substring(closing + 1);
    if (rest.isEmpty) return _HostAddress(host, _defaultDirectPort);
    if (!rest.startsWith(':')) return null;
    final port = int.tryParse(rest.substring(1));
    if (port == null || port < 1 || port > 65535) return null;
    return _HostAddress(host, port);
  }

  final colonCount = ':'.allMatches(raw).length;
  if (colonCount > 1) return null;
  if (colonCount == 1) {
    final separator = raw.lastIndexOf(':');
    final host = raw.substring(0, separator);
    final port = int.tryParse(raw.substring(separator + 1));
    if (host.isEmpty || port == null || port < 1 || port > 65535) {
      return null;
    }
    if (_isIpv4(host) || _looksLikeHostname(host)) {
      return _HostAddress(host, port);
    }
    return null;
  }

  if (_isIpv4(raw) ||
      _looksLikeHostname(raw) &&
          (raw.contains('.') || raw.toLowerCase() == 'localhost')) {
    return _HostAddress(raw, _defaultDirectPort);
  }
  return null;
}

bool _isPrivateIpv4(String host) {
  if (!_isIpv4(host)) return false;
  final parts = host.split('.').map(int.parse).toList();
  if (parts[0] == 10) return true;
  if (parts[0] == 192 && parts[1] == 168) return true;
  return parts[0] == 172 && parts[1] >= 16 && parts[1] <= 31;
}

bool _isTailscaleHost(String host) {
  final lower = host.toLowerCase();
  if (lower.endsWith('.ts.net')) return true;
  if (!_isIpv4(lower)) return false;
  final parts = lower.split('.').map(int.parse).toList();
  return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127;
}

String inferHostChannelLabel(String peerId) {
  final address = _parseDirectHostAddress(peerId);
  if (address == null) return 'ID';
  final host = address.host;
  if (_isPrivateIpv4(host)) return 'LAN';
  if (_isTailscaleHost(host)) return 'Tailnet';
  return 'FRP';
}

String normalizeHostname(String hostname) {
  var normalized = hostname.trim().toLowerCase();
  if (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (normalized.endsWith('.local')) {
    normalized = normalized.substring(0, normalized.length - 6);
  }
  return normalized;
}

class IosHostGroups extends ChangeNotifier {
  IosHostGroups._();

  static final IosHostGroups instance = IosHostGroups._();

  final List<HostGroup> _groups = [];
  final Map<String, String> _hostnames = {};
  bool _loaded = false;
  Future<void> _writeQueue = Future<void>.value();

  void _ensureLoaded() {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = bind.mainGetLocalOption(key: _iosHostGroupsOptionKey);
      if (raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final rawGroups = decoded['groups'];
      if (rawGroups is List) {
        for (final rawGroup in rawGroups) {
          if (rawGroup is! Map) continue;
          final group = HostGroup.fromJson(Map<String, dynamic>.from(rawGroup));
          if (group.id.isNotEmpty && group.channels.isNotEmpty) {
            _groups.add(group);
          }
        }
      }
      final rawHostnames = decoded['hostnames'];
      if (rawHostnames is Map) {
        rawHostnames.forEach((key, value) {
          final peerId = key.toString();
          final hostname = normalizeHostname(value.toString());
          if (peerId.isNotEmpty && hostname.isNotEmpty) {
            _hostnames[peerId] = hostname;
          }
        });
      }
    } catch (error) {
      debugPrint('Failed to load iOS host groups: $error');
    }
  }

  String _encode() => jsonEncode({
        'version': 1,
        'groups': _groups.map((group) => group.toJson()).toList(),
        'hostnames': _hostnames,
      });

  Future<void> _persist() {
    final value = _encode();
    _writeQueue = _writeQueue.then((_) async {
      try {
        await bind.mainSetLocalOption(
          key: _iosHostGroupsOptionKey,
          value: value,
        );
      } catch (error) {
        debugPrint('Failed to save iOS host groups: $error');
      }
    });
    return _writeQueue;
  }

  List<HostGroup> get groups {
    _ensureLoaded();
    return List<HostGroup>.unmodifiable(_groups);
  }

  HostGroup? groupById(String id) {
    _ensureLoaded();
    for (final group in _groups) {
      if (group.id == id) return group;
    }
    return null;
  }

  HostGroup? groupForPeer(String peerId) {
    _ensureLoaded();
    for (final group in _groups) {
      if (group.channels.any((channel) => channel.peerId == peerId)) {
        return group;
      }
    }
    return null;
  }

  bool isMultiChannelPeer(String peerId) {
    final group = groupForPeer(peerId);
    return group != null && group.channels.length > 1;
  }

  int _indexOfGroup(String id) => _groups.indexWhere((group) => group.id == id);

  void _replaceGroup(HostGroup group) {
    final index = _indexOfGroup(group.id);
    if (index == -1) {
      _groups.add(group);
    } else {
      _groups[index] = group;
    }
  }

  void _removePeerFromOtherGroups(String peerId, String keepGroupId) {
    for (var index = _groups.length - 1; index >= 0; index--) {
      final group = _groups[index];
      if (group.id == keepGroupId ||
          !group.channels.any((channel) => channel.peerId == peerId)) {
        continue;
      }
      final channels = group.channels
          .where((channel) => channel.peerId != peerId)
          .toList(growable: false);
      if (channels.isEmpty) {
        _groups.removeAt(index);
      } else {
        _groups[index] = HostGroup(
          id: group.id,
          displayName: group.displayName,
          channels: channels,
          lastSuccessfulPeerId: group.lastSuccessfulPeerId == peerId
              ? null
              : group.lastSuccessfulPeerId,
        );
      }
    }
  }

  String _newGroupId(String peerId, String hostname) {
    final normalized = normalizeHostname(hostname);
    final base = normalized.isNotEmpty ? 'host:$normalized' : 'channel:$peerId';
    var candidate = base;
    var suffix = 2;
    while (groupById(candidate) != null) {
      candidate = '$base-$suffix';
      suffix++;
    }
    return candidate;
  }

  HostChannel _newChannel(String peerId, {String label = ''}) {
    final cleanPeerId = peerId.trim();
    final cleanLabel = label.trim();
    return HostChannel(
      peerId: cleanPeerId,
      label:
          cleanLabel.isEmpty ? inferHostChannelLabel(cleanPeerId) : cleanLabel,
      isDirectAddress: _parseDirectHostAddress(cleanPeerId) != null,
    );
  }

  Future<HostGroup> ensureGroupForPeer(
    String peerId, {
    String hostname = '',
  }) async {
    _ensureLoaded();
    final existing = groupForPeer(peerId);
    if (existing != null) return existing;

    final normalized = normalizeHostname(hostname);
    final matchingId = normalized.isEmpty ? '' : 'host:$normalized';
    final matching = matchingId.isEmpty ? null : groupById(matchingId);
    final channel = _newChannel(peerId);
    if (matching != null) {
      _replaceGroup(
        matching.copyWith(channels: [...matching.channels, channel]),
      );
      notifyListeners();
      await _persist();
      return matching.copyWith(channels: [...matching.channels, channel]);
    }

    final group = HostGroup(
      id: _newGroupId(peerId, hostname),
      displayName: hostname.trim().isEmpty ? peerId : hostname.trim(),
      channels: [channel],
    );
    _groups.add(group);
    notifyListeners();
    await _persist();
    return group;
  }

  Future<void> addChannelToGroup(
    String groupId,
    String peerId, {
    String label = '',
  }) async {
    _ensureLoaded();
    final cleanPeerId = peerId.trim();
    if (cleanPeerId.isEmpty) return;
    var group = groupById(groupId);
    if (group == null) return;

    _removePeerFromOtherGroups(cleanPeerId, groupId);
    group = groupById(groupId);
    if (group == null) return;

    final existingIndex =
        group.channels.indexWhere((channel) => channel.peerId == cleanPeerId);
    final channel = _newChannel(cleanPeerId, label: label);
    final channels = [...group.channels];
    if (existingIndex == -1) {
      channels.add(channel);
    } else if (label.trim().isNotEmpty) {
      channels[existingIndex] = channel;
    }
    _replaceGroup(group.copyWith(channels: channels));
    notifyListeners();
    await _persist();
  }

  Future<void> updateChannelLabel(
    String groupId,
    String peerId,
    String label,
  ) async {
    final group = groupById(groupId);
    if (group == null) return;
    final channels = group.channels.map((channel) {
      if (channel.peerId != peerId) return channel;
      final cleanLabel = label.trim();
      return channel.copyWith(
        label: cleanLabel.isEmpty
            ? inferHostChannelLabel(channel.peerId)
            : cleanLabel,
      );
    }).toList(growable: false);
    _replaceGroup(group.copyWith(channels: channels));
    notifyListeners();
    await _persist();
  }

  Future<void> removeChannel(String groupId, String peerId) async {
    final group = groupById(groupId);
    if (group == null) return;
    final channels = group.channels
        .where((channel) => channel.peerId != peerId)
        .toList(growable: false);
    if (channels.isEmpty) {
      _groups.removeWhere((item) => item.id == groupId);
    } else {
      _replaceGroup(HostGroup(
        id: group.id,
        displayName: group.displayName,
        channels: channels,
        lastSuccessfulPeerId: group.lastSuccessfulPeerId == peerId
            ? null
            : group.lastSuccessfulPeerId,
      ));
    }
    notifyListeners();
    await _persist();
  }

  Future<void> renameGroup(String groupId, String displayName) async {
    final group = groupById(groupId);
    if (group == null) return;
    final cleanName = displayName.trim();
    if (cleanName.isEmpty) return;
    _replaceGroup(group.copyWith(displayName: cleanName));
    notifyListeners();
    await _persist();
  }

  List<String> peerIdsWithHostname(String hostname) {
    _ensureLoaded();
    final normalized = normalizeHostname(hostname);
    if (normalized.isEmpty) return const [];
    return _hostnames.entries
        .where((entry) => entry.value == normalized)
        .map((entry) => entry.key)
        .toList(growable: false);
  }

  Future<void> recordConnectedHost({
    required String peerId,
    required String hostname,
  }) async {
    _ensureLoaded();
    final normalized = normalizeHostname(hostname);
    if (normalized.isEmpty) return;

    final previousHostname = _hostnames[peerId];
    _hostnames[peerId] = normalized;
    final existing = groupForPeer(peerId);
    if (existing != null) {
      _replaceGroup(existing.copyWith(lastSuccessfulPeerId: peerId));
      notifyListeners();
      await _persist();
      return;
    }

    HostGroup? matching;
    final hostnameGroupId = 'host:$normalized';
    matching = groupById(hostnameGroupId);
    if (matching == null) {
      for (final group in _groups) {
        if (group.channels.any(
          (channel) => _hostnames[channel.peerId] == normalized,
        )) {
          matching = group;
          break;
        }
      }
    }
    if (matching != null) {
      _replaceGroup(matching.copyWith(
        channels: [...matching.channels, _newChannel(peerId)],
        lastSuccessfulPeerId: peerId,
      ));
      notifyListeners();
      await _persist();
      return;
    }

    final matchingPeers = _hostnames.entries
        .where(
          (entry) => entry.key != peerId && entry.value == normalized,
        )
        .map((entry) => entry.key)
        .toList(growable: false);
    if (matchingPeers.isNotEmpty) {
      final group = HostGroup(
        id: _newGroupId(peerId, hostname),
        displayName: hostname.trim(),
        channels: [
          for (final matchingPeerId in matchingPeers)
            _newChannel(matchingPeerId),
          _newChannel(peerId),
        ],
        lastSuccessfulPeerId: peerId,
      );
      _groups.add(group);
      notifyListeners();
      await _persist();
      return;
    }

    if (previousHostname != normalized) {
      notifyListeners();
      await _persist();
    }
  }

  Future<HostChannelChoice?> resolvePeer(
    String peerId, {
    bool quick = false,
  }) async {
    final group = groupForPeer(peerId);
    if (group == null || group.channels.isEmpty) return null;
    return quick ? _resolveQuick(group) : _resolveDefault(group);
  }

  Future<HostChannelChoice> _resolveDefault(HostGroup group) async {
    final direct = group.channels
        .where((channel) => channel.isDirectAddress)
        .toList(growable: false);
    final probes = await Future.wait(
      direct.map(
        (channel) => _probeChannel(channel, _defaultProbeTimeout),
      ),
    );
    final reachable = probes
        .where((probe) => probe.state == HostProbeState.reachable)
        .toList(growable: false)
      ..sort((left, right) => (left.rttMs ?? 0).compareTo(right.rttMs ?? 0));
    if (reachable.isNotEmpty) {
      final probe = reachable.first;
      return HostChannelChoice(
        channel: probe.channel,
        rttMs: probe.rttMs,
        fallback: false,
      );
    }
    return _fallbackChoice(group);
  }

  Future<HostChannelChoice> _resolveQuick(HostGroup group) async {
    HostChannel? last;
    for (final channel in group.channels) {
      if (channel.peerId == group.lastSuccessfulPeerId) {
        last = channel;
        break;
      }
    }

    if (last != null && last.isDirectAddress) {
      final probe = await _probeChannel(last, _quickProbeTimeout);
      if (probe.state == HostProbeState.reachable) {
        return HostChannelChoice(
          channel: last,
          rttMs: probe.rttMs,
          fallback: false,
        );
      }
    }

    final remainingDirect = group.channels
        .where(
          (channel) =>
              channel.isDirectAddress && channel.peerId != last?.peerId,
        )
        .toList(growable: false);
    final probes = await Future.wait(
      remainingDirect.map(
        (channel) => _probeChannel(channel, _defaultProbeTimeout),
      ),
    );
    final reachable = probes
        .where((probe) => probe.state == HostProbeState.reachable)
        .toList(growable: false)
      ..sort((left, right) => (left.rttMs ?? 0).compareTo(right.rttMs ?? 0));
    if (reachable.isNotEmpty) {
      final probe = reachable.first;
      return HostChannelChoice(
        channel: probe.channel,
        rttMs: probe.rttMs,
        fallback: false,
      );
    }
    return _fallbackChoice(group);
  }

  HostChannelChoice _fallbackChoice(HostGroup group) {
    HostChannel? selected;
    for (final channel in group.channels) {
      if (channel.peerId == group.lastSuccessfulPeerId) {
        selected = channel;
        break;
      }
    }
    return HostChannelChoice(
      channel: selected ?? group.channels.first,
      fallback: true,
    );
  }

  Future<List<HostChannelProbe>> probeGroup(HostGroup group) async {
    return Future.wait(
      group.channels.map(
        (channel) => _probeChannel(channel, _defaultProbeTimeout),
      ),
    );
  }

  Future<HostChannelProbe> _probeChannel(
    HostChannel channel,
    Duration timeout,
  ) async {
    if (!channel.isDirectAddress) {
      return HostChannelProbe(
        channel: channel,
        state: HostProbeState.fallback,
      );
    }
    final address = _parseDirectHostAddress(channel.peerId);
    if (address == null) {
      return HostChannelProbe(
        channel: channel,
        state: HostProbeState.unreachable,
      );
    }

    final stopwatch = Stopwatch()..start();
    dynamic socket;
    try {
      socket = await io.Socket.connect(
        address.host,
        address.port,
        timeout: timeout,
      );
      final rttMs = stopwatch.elapsedMilliseconds;
      socket.destroy();
      return HostChannelProbe(
        channel: channel,
        state: HostProbeState.reachable,
        rttMs: rttMs,
      );
    } catch (_) {
      return HostChannelProbe(
        channel: channel,
        state: HostProbeState.unreachable,
      );
    } finally {
      stopwatch.stop();
      socket?.destroy();
    }
  }
}

class IosHostGroupedPeerCard extends StatefulWidget {
  const IosHostGroupedPeerCard({
    Key? key,
    required this.child,
    required this.peerId,
    required this.hostname,
    required this.isMultiSelectionMode,
    required this.onSelect,
    required this.onConnect,
  }) : super(key: key);

  final Widget child;
  final String peerId;
  final String hostname;
  final bool Function() isMultiSelectionMode;
  final VoidCallback onSelect;
  final Future<void> Function(String peerId) onConnect;

  @override
  State<IosHostGroupedPeerCard> createState() => _IosHostGroupedPeerCardState();
}

class _IosHostGroupedPeerCardState extends State<IosHostGroupedPeerCard> {
  bool _resolving = false;

  Future<void> _connect({bool quick = false}) async {
    if (_resolving) return;
    _resolving = true;
    try {
      final store = IosHostGroups.instance;
      if (quick) {
        await store.ensureGroupForPeer(
          widget.peerId,
          hostname: widget.hostname,
        );
      }
      final choice = await store.resolvePeer(widget.peerId, quick: quick);
      if (!mounted) return;
      if (choice == null) {
        await widget.onConnect(widget.peerId);
        return;
      }
      showToast(
        choice.toastText,
        timeout: const Duration(seconds: 2),
      );
      await widget.onConnect(choice.channel.peerId);
    } finally {
      _resolving = false;
    }
  }

  void _handleCardTap() {
    if (widget.isMultiSelectionMode()) {
      widget.onSelect();
    } else {
      unawaited(_connect());
    }
  }

  Future<void> _openManageSheet() async {
    final store = IosHostGroups.instance;
    final group = await store.ensureGroupForPeer(
      widget.peerId,
      hostname: widget.hostname,
    );
    if (!mounted) return;
    final choice = await showModalBottomSheet<HostChannelChoice>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF17171D),
      builder: (_) => IosHostGroupSheet(
        groupId: group.id,
        peerId: widget.peerId,
        hostname: widget.hostname,
      ),
    );
    if (!mounted || choice == null) return;
    showToast(choice.toastText, timeout: const Duration(seconds: 2));
    await widget.onConnect(choice.channel.peerId);
  }

  Widget _buildGroupMenu(HostGroup? group, bool grouped) {
    final count = group?.channels.length ?? 0;
    return PopupMenuButton<String>(
      tooltip: '主机渠道',
      padding: EdgeInsets.zero,
      color: const Color(0xFF25252D),
      position: PopupMenuPosition.under,
      constraints: const BoxConstraints(minWidth: 210),
      onSelected: (value) {
        if (value == 'quick') {
          unawaited(_connect(quick: true));
        } else if (value == 'manage') {
          unawaited(_openManageSheet());
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem<String>(
          value: 'quick',
          height: 44,
          child: Row(
            children: [
              Icon(Icons.bolt, size: 19, color: Color(0xFF60A5FA)),
              SizedBox(width: 10),
              Text('快速连接'),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'manage',
          height: 44,
          child: Row(
            children: [
              const Icon(
                Icons.layers_outlined,
                size: 19,
                color: Color(0xFF60A5FA),
              ),
              const SizedBox(width: 10),
              Text(grouped ? '管理渠道' : '合并到同一主机'),
            ],
          ),
        ),
      ],
      child: Container(
        height: 24,
        padding: EdgeInsets.symmetric(horizontal: grouped ? 6 : 4),
        decoration: BoxDecoration(
          color: const Color(0xCC17171D),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              grouped ? Icons.layers : Icons.layers_outlined,
              size: 14,
              color: grouped ? const Color(0xFF60A5FA) : Colors.white60,
            ),
            if (grouped) ...[
              const SizedBox(width: 3),
              Text(
                '$count',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: IosHostGroups.instance,
      builder: (context, _) {
        final group = IosHostGroups.instance.groupForPeer(widget.peerId);
        final grouped = group != null && group.channels.length > 1;
        return Stack(
          fit: StackFit.passthrough,
          children: [
            widget.child,
            if (grouped)
              Positioned.fill(
                right: 50,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _handleCardTap,
                  onLongPress: widget.onSelect,
                ),
              ),
            Positioned(
              right: 50,
              top: 3,
              child: _buildGroupMenu(group, grouped),
            ),
          ],
        );
      },
    );
  }
}

class IosHostGroupSheet extends StatefulWidget {
  const IosHostGroupSheet({
    Key? key,
    required this.groupId,
    required this.peerId,
    required this.hostname,
  }) : super(key: key);

  final String groupId;
  final String peerId;
  final String hostname;

  @override
  State<IosHostGroupSheet> createState() => _IosHostGroupSheetState();
}

class _IosHostGroupSheetState extends State<IosHostGroupSheet> {
  final _peerController = TextEditingController();
  final _labelController = TextEditingController();
  final Map<String, HostChannelProbe> _probes = {};
  HostGroup? _group;
  bool _probing = false;

  @override
  void initState() {
    super.initState();
    _reload();
    unawaited(_probe());
  }

  @override
  void dispose() {
    _peerController.dispose();
    _labelController.dispose();
    super.dispose();
  }

  void _reload() {
    _group = IosHostGroups.instance.groupById(widget.groupId);
  }

  Future<void> _probe() async {
    final group = _group;
    if (group == null) return;
    setState(() => _probing = true);
    final results = await IosHostGroups.instance.probeGroup(group);
    if (!mounted) return;
    setState(() {
      _probes
        ..clear()
        ..addEntries(
          results.map((result) => MapEntry(result.channel.peerId, result)),
        );
      _probing = false;
    });
  }

  Future<void> _addChannel([String? suggestedPeerId]) async {
    final peerId = (suggestedPeerId ?? _peerController.text).trim();
    if (peerId.isEmpty) return;
    await IosHostGroups.instance.addChannelToGroup(
      widget.groupId,
      peerId,
      label: suggestedPeerId == null ? _labelController.text : '',
    );
    if (!mounted) return;
    _peerController.clear();
    _labelController.clear();
    setState(_reload);
    await _probe();
  }

  Future<void> _editLabel(HostChannel channel) async {
    final controller = TextEditingController(text: channel.label);
    final label = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('渠道标签'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(
            hintText: '留空则自动识别',
          ),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (label == null) return;
    await IosHostGroups.instance.updateChannelLabel(
      widget.groupId,
      channel.peerId,
      label,
    );
    if (!mounted) return;
    setState(_reload);
  }

  Future<void> _renameGroup() async {
    final group = _group;
    if (group == null) return;
    final controller = TextEditingController(text: group.displayName);
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('主机名称'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textInputAction: TextInputAction.done,
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null) return;
    await IosHostGroups.instance.renameGroup(widget.groupId, name);
    if (!mounted) return;
    setState(_reload);
  }

  Future<void> _removeChannel(HostChannel channel) async {
    await IosHostGroups.instance.removeChannel(
      widget.groupId,
      channel.peerId,
    );
    if (!mounted) return;
    _reload();
    if (_group == null) {
      Navigator.pop(context);
      return;
    }
    setState(() {});
    await _probe();
  }

  Future<void> _quickConnect() async {
    final group = IosHostGroups.instance.groupById(widget.groupId);
    if (group == null || group.channels.isEmpty) return;
    final choice = await IosHostGroups.instance.resolvePeer(
      group.channels.first.peerId,
      quick: true,
    );
    if (!mounted || choice == null) return;
    Navigator.pop(context, choice);
  }

  String _probeLabel(HostChannel channel) {
    if (!channel.isDirectAddress) return '回退';
    if (_probing && !_probes.containsKey(channel.peerId)) return '测速中…';
    final probe = _probes[channel.peerId];
    if (probe == null) return '未测速';
    switch (probe.state) {
      case HostProbeState.reachable:
        return '${probe.rttMs}ms';
      case HostProbeState.unreachable:
        return '不可达';
      case HostProbeState.fallback:
        return '回退';
    }
  }

  Color _probeColor(HostChannel channel) {
    final probe = _probes[channel.peerId];
    if (!channel.isDirectAddress) return Colors.white54;
    if (probe?.state == HostProbeState.reachable) {
      return const Color(0xFF4ADE80);
    }
    if (probe?.state == HostProbeState.unreachable) {
      return const Color(0xFFF87171);
    }
    return Colors.white60;
  }

  Widget _buildChannelRow(HostChannel channel) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
      decoration: BoxDecoration(
        color: const Color(0xFF26262E),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Container(
            constraints: const BoxConstraints(minWidth: 48),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: const Color(0xFF60A5FA).withOpacity(0.15),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              channel.label,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Color(0xFF93C5FD),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  channel.peerId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _probeLabel(channel),
                  style: TextStyle(
                    color: _probeColor(channel),
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '编辑标签',
            visualDensity: VisualDensity.compact,
            icon: const Icon(
              Icons.edit_outlined,
              size: 18,
              color: Colors.white60,
            ),
            onPressed: () => unawaited(_editLabel(channel)),
          ),
          IconButton(
            tooltip: '移除渠道',
            visualDensity: VisualDensity.compact,
            icon: const Icon(
              Icons.close,
              size: 18,
              color: Colors.white54,
            ),
            onPressed: () => unawaited(_removeChannel(channel)),
          ),
        ],
      ),
    );
  }

  Widget _buildSuggestions() {
    final group = _group;
    if (group == null) return const SizedBox.shrink();
    final existing = group.channels.map((channel) => channel.peerId).toSet();
    final suggestions = IosHostGroups.instance
        .peerIdsWithHostname(widget.hostname)
        .where((peerId) => !existing.contains(peerId))
        .toList(growable: false);
    if (suggestions.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '同一主机的其他渠道',
            style: TextStyle(color: Colors.white60, fontSize: 11),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: suggestions
                .map(
                  (peerId) => ActionChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(
                      '${inferHostChannelLabel(peerId)} · $peerId',
                      style: const TextStyle(fontSize: 11),
                    ),
                    onPressed: () => unawaited(_addChannel(peerId)),
                  ),
                )
                .toList(growable: false),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final group = _group;
    if (group == null) return const SizedBox.shrink();
    final viewInsets = MediaQuery.of(context).viewInsets;
    final maxHeight = MediaQuery.of(context).size.height * 0.78;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: viewInsets.bottom),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            group.displayName.isEmpty
                                ? widget.peerId
                                : group.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${group.channels.length} 个渠道 · 默认并行测速选最快',
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '编辑主机名称',
                      icon: const Icon(
                        Icons.edit_outlined,
                        size: 20,
                        color: Colors.white70,
                      ),
                      onPressed: () => unawaited(_renameGroup()),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      icon: const Icon(Icons.close, color: Colors.white70),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2563EB),
                          foregroundColor: Colors.white,
                          minimumSize: const Size(0, 42),
                        ),
                        icon: const Icon(Icons.bolt, size: 18),
                        label: const Text('快速连接 · 上次成功'),
                        onPressed: () => unawaited(_quickConnect()),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white70,
                        side: const BorderSide(color: Colors.white24),
                        minimumSize: const Size(72, 42),
                      ),
                      onPressed: _probing ? null : () => unawaited(_probe()),
                      child: const Text('测速'),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildSuggestions(),
                      ...group.channels.map(_buildChannelRow),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: _peerController,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                              ),
                              textInputAction: TextInputAction.done,
                              decoration: InputDecoration(
                                isDense: true,
                                hintText: 'FRP / LAN / Tailnet / ID',
                                hintStyle: const TextStyle(
                                  color: Colors.white38,
                                  fontSize: 12,
                                ),
                                filled: true,
                                fillColor: const Color(0xFF26262E),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 10,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                              onSubmitted: (_) => unawaited(_addChannel()),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            flex: 2,
                            child: TextField(
                              controller: _labelController,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                              ),
                              textInputAction: TextInputAction.done,
                              decoration: InputDecoration(
                                isDense: true,
                                hintText: '标签（可选）',
                                hintStyle: const TextStyle(
                                  color: Colors.white38,
                                  fontSize: 12,
                                ),
                                filled: true,
                                fillColor: const Color(0xFF26262E),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 10,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                              onSubmitted: (_) => unawaited(_addChannel()),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton.filled(
                            tooltip: '添加渠道',
                            style: IconButton.styleFrom(
                              backgroundColor: const Color(0xFF2563EB),
                              foregroundColor: Colors.white,
                            ),
                            icon: const Icon(Icons.add, size: 20),
                            onPressed: () => unawaited(_addChannel()),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
