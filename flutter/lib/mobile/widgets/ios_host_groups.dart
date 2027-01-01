import 'dart:async';
import 'dart:convert';
import 'dart:io'
    if (dart.library.html) 'ios_host_groups.dart'
    if (dart.library.js_interop) 'ios_host_groups.dart' as io;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/ab_model.dart';
import '../../models/platform_model.dart';
import 'ios_linux_wallpaper_sync.dart';
import 'ios_wallpaper_cache.dart';

const String _iosHostGroupsOptionKey = 'ios-host-groups-v1';
const int _defaultDirectPort = 21118;
const Duration _defaultProbeTimeout = Duration(milliseconds: 900);
const MethodChannel _iosNetworkChannel =
    MethodChannel('rustdesk/ios_network');

// Conditional self-import selects this stub on web, where dart:io is absent.
class Socket {
  static Future<Socket> connect(
    String host,
    int port, {
    Duration? timeout,
  }) async =>
      throw UnsupportedError('TCP probing requires dart:io');

  void destroy() {}

  Stream<Uint8List> timeout(
    Duration timeLimit, {
    void Function(EventSink<Uint8List> sink)? onTimeout,
  }) =>
      Stream<Uint8List>.error(
          UnsupportedError('TCP probing requires dart:io'));
}

class HostChannel {
  HostChannel({
    required this.peerId,
    required this.label,
    required bool isDirectAddress,
    this.lastRealDelayMs,
    this.lastRealDelayAtMs,
    this.lastSuccessAtMs,
    this.lastIpv6WinAtMs,
  }) : isDirectAddress = _parseDirectHostAddress(peerId) != null;

  final String peerId;
  final String label;
  final bool isDirectAddress;
  final int? lastRealDelayMs;
  final int? lastRealDelayAtMs;
  final int? lastSuccessAtMs;
  final int? lastIpv6WinAtMs;

  int? get freshRealDelayMs {
    final ms = lastRealDelayMs;
    final at = lastRealDelayAtMs;
    if (ms == null || ms <= 0) return null;
    if (at == null) return null;
    final ageMs = DateTime.now().millisecondsSinceEpoch - at;
    if (ageMs < 0 || ageMs > 5 * 60 * 1000) return null;
    return ms;
  }

  factory HostChannel.fromJson(Map<String, dynamic> json) {
    final peerId = (json['peerId'] ?? '').toString().trim();
    final rawLabel = (json['label'] ?? '').toString().trim();
    final isDirectAddress = _parseDirectHostAddress(peerId) != null;
    final rawRealDelay = json['lastRealDelayMs'];
    final realDelay = rawRealDelay is int
        ? rawRealDelay
        : int.tryParse((rawRealDelay ?? '').toString());
    final rawRealDelayAt = json['lastRealDelayAtMs'];
    final realDelayAt = rawRealDelayAt is int
        ? rawRealDelayAt
        : int.tryParse((rawRealDelayAt ?? '').toString());
    final rawLastSuccess = json['lastSuccessAtMs'];
    final lastSuccess = rawLastSuccess is int
        ? rawLastSuccess
        : int.tryParse((rawLastSuccess ?? '').toString());
    final rawIpv6Win = json['lastIpv6WinAtMs'];
    final ipv6Win = rawIpv6Win is int
        ? rawIpv6Win
        : int.tryParse((rawIpv6Win ?? '').toString());
    return HostChannel(
      peerId: peerId,
      label: rawLabel.isEmpty ? inferHostChannelLabel(peerId) : rawLabel,
      isDirectAddress: isDirectAddress,
      lastRealDelayMs:
          realDelay != null && realDelay > 0 ? realDelay : null,
      lastRealDelayAtMs:
          realDelayAt != null && realDelayAt > 0 ? realDelayAt : null,
      lastSuccessAtMs:
          lastSuccess != null && lastSuccess > 0 ? lastSuccess : null,
      lastIpv6WinAtMs: ipv6Win != null && ipv6Win > 0 ? ipv6Win : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'peerId': peerId,
        'label': label,
        'isDirectAddress': isDirectAddress,
        if (lastRealDelayMs != null) 'lastRealDelayMs': lastRealDelayMs,
        if (lastRealDelayAtMs != null) 'lastRealDelayAtMs': lastRealDelayAtMs,
        if (lastSuccessAtMs != null) 'lastSuccessAtMs': lastSuccessAtMs,
        if (lastIpv6WinAtMs != null) 'lastIpv6WinAtMs': lastIpv6WinAtMs,
      };

  HostChannel copyWith({
    String? label,
    int? lastRealDelayMs,
    int? lastRealDelayAtMs,
    int? lastSuccessAtMs,
    int? lastIpv6WinAtMs,
  }) =>
      HostChannel(
        peerId: peerId,
        label: label ?? this.label,
        isDirectAddress: isDirectAddress,
        lastRealDelayMs: lastRealDelayMs ?? this.lastRealDelayMs,
        lastRealDelayAtMs: lastRealDelayAtMs ?? this.lastRealDelayAtMs,
        lastSuccessAtMs: lastSuccessAtMs ?? this.lastSuccessAtMs,
        lastIpv6WinAtMs: lastIpv6WinAtMs ?? this.lastIpv6WinAtMs,
      );
}

class HostGroup {
  const HostGroup({
    required this.id,
    required this.displayName,
    required this.channels,
    this.lastSuccessfulPeerId,
    this.channelBindingConfirmed = false,
    this.autoPublicPeerIds = const <String>{},
    this.autoFallback = true,
  });

  final String id;
  final String displayName;
  final List<HostChannel> channels;
  final String? lastSuccessfulPeerId;
  final bool channelBindingConfirmed;
  /// Raw ids of public (non-LAN, non-Tailnet) endpoints the user explicitly
  /// authorized for automatic use. Authorization is keyed by the endpoint
  /// itself, never by its editable display label.
  final Set<String> autoPublicPeerIds;
  /// Automatic sequential fallback for confirmed multi-channel groups.
  final bool autoFallback;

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
    final autoPublic = <String>{};
    final rawAutoPublic = json['autoPublicPeerIds'];
    if (rawAutoPublic is List) {
      for (final rawId in rawAutoPublic) {
        final id = rawId.toString().trim();
        if (id.isNotEmpty) autoPublic.add(id);
      }
    }
    if (json['autoFrpAllowed'] == true) {
      for (final channel in channels) {
        if (hostChannelKind(channel) == HostChannelKind.frp) {
          autoPublic.add(channel.peerId);
        }
      }
    }
    return HostGroup(
      id: (json['id'] ?? '').toString(),
      displayName: (json['displayName'] ?? '').toString(),
      channels: channels,
      lastSuccessfulPeerId: last.isEmpty ? null : last,
      channelBindingConfirmed: json['channelBindingConfirmed'] == true,
      autoPublicPeerIds: Set<String>.unmodifiable(autoPublic),
      autoFallback: json['autoFallback'] != false,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'displayName': displayName,
        'channels': channels.map((channel) => channel.toJson()).toList(),
        'lastSuccessfulPeerId': lastSuccessfulPeerId,
        'channelBindingConfirmed': channelBindingConfirmed,
        'autoPublicPeerIds': autoPublicPeerIds.toList(),
        'autoFallback': autoFallback,
      };

  bool publicEndpointAutoAllowed(String peerId) =>
      autoPublicPeerIds.contains(peerId);

  bool get allPublicEndpointsAutoAllowed {
    final publicIds = channels
        .where((channel) => hostChannelKind(channel) == HostChannelKind.frp)
        .map((channel) => channel.peerId);
    if (publicIds.isEmpty) return false;
    return publicIds.every(autoPublicPeerIds.contains);
  }

  HostGroup copyWith({
    String? displayName,
    List<HostChannel>? channels,
    String? lastSuccessfulPeerId,
    bool? channelBindingConfirmed,
    Set<String>? autoPublicPeerIds,
    bool? autoFallback,
  }) =>
      HostGroup(
        id: id,
        displayName: displayName ?? this.displayName,
        channels: channels ?? this.channels,
        lastSuccessfulPeerId: lastSuccessfulPeerId ?? this.lastSuccessfulPeerId,
        channelBindingConfirmed:
            channelBindingConfirmed ?? this.channelBindingConfirmed,
        autoPublicPeerIds: autoPublicPeerIds ?? this.autoPublicPeerIds,
        autoFallback: autoFallback ?? this.autoFallback,
      );
}

bool hostGroupAllowsAutomaticUse(HostGroup? group) {
  if (group == null || group.channels.isEmpty) return false;
  return group.channels.length == 1 || group.channelBindingConfirmed;
}

bool hostChannelAllowsAutomaticUse(HostGroup group, HostChannel channel) {
  if (!group.channels.any((member) => member.peerId == channel.peerId)) {
    return false;
  }
  return hostChannelKind(channel) != HostChannelKind.frp ||
      group.publicEndpointAutoAllowed(channel.peerId);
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
    if (fallback) {
      return channel.isDirectAddress
          ? '${channel.label} · 直连探测失败'
          : '${channel.label} · 直连探测失败，改用 ID';
    }
    final suffix = rttMs != null
        ? '${rttMs}ms'
        : (channel.isDirectAddress ? '直连' : 'ID 协商');
    return '${channel.label} · $suffix';
  }
}

enum HostChannelKind { lan, id, tailnet, frp, direct }

HostChannelKind hostChannelKind(HostChannel channel) {
  if (!hostChannelUsesTcpProbe(channel)) return HostChannelKind.id;
  final address = _parseDirectHostAddress(channel.peerId);
  if (address == null) return HostChannelKind.id;
  if (_isPrivateIpv4(address.host)) return HostChannelKind.lan;
  if (_isTailscaleHost(address.host)) return HostChannelKind.tailnet;
  // Anything else is a public endpoint (FRP, public host:port, public name).
  // Its editable label never affects whether it may be used automatically.
  return HostChannelKind.frp;
}

bool hostChannelIsNumericId(HostChannel channel) =>
    hostChannelKind(channel) == HostChannelKind.id &&
    RegExp(r'^\d+$').hasMatch(channel.peerId.trim());

bool hasIosConnectablePlan(HostConnectionPlan? plan) =>
    plan != null && plan.candidates.isNotEmpty;

class HostConnectionCandidate {
  const HostConnectionCandidate({
    required this.channel,
    required this.kind,
    required this.connectId,
    required this.priority,
    required this.ipv6Preferred,
    this.rttMs,
  });

  final HostChannel channel;
  final HostChannelKind kind;
  final String connectId;
  final int priority;
  final bool ipv6Preferred;
  final int? rttMs;

  bool get isIpv6Id => kind == HostChannelKind.id && ipv6Preferred;

  String get toastText {
    final suffix = rttMs != null
        ? '${rttMs}ms'
        : (kind == HostChannelKind.id ? 'ID 协商' : '直连');
    return '${channel.label} · $suffix';
  }
}

class HostConnectionPlan {
  const HostConnectionPlan({
    required this.groupId,
    required this.candidates,
    required this.bindingConfirmed,
    this.autoPublicPeerIds = const <String>{},
    required this.autoFallback,
    this.manualSelection = false,
  });

  final String groupId;
  final List<HostConnectionCandidate> candidates;
  final bool bindingConfirmed;
  final Set<String> autoPublicPeerIds;
  final bool autoFallback;
  final bool manualSelection;

  HostConnectionCandidate get first => candidates.first;

  bool get isMultiChannel => candidates.length > 1;

  /// Only confirmed bindings may switch channels automatically; a single
  /// unconfirmed address never becomes a multi-channel fallback plan.
  bool get allowsAutomaticFallback =>
      bindingConfirmed &&
      autoFallback &&
      candidates.length > 1 &&
      !manualSelection;
}

/// Builds the ordered, de-duplicated candidate list for a host group.
///
/// Order: reachable LAN -> IPv6-capable numeric ID (only when the device
/// supports IPv6 and the local switch is on) -> reachable Tailnet ->
/// reachable direct/FRP. Bare public-TCP FRP is excluded unless the user
/// explicitly allowed automatic use. Without IPv6 the numeric ID keeps the
/// existing IPv4 last attempt.
List<HostConnectionCandidate> orderHostConnectionCandidates(
  HostGroup group, {
  required bool ipv6IdPreferred,
  Map<String, HostChannelProbe> probes = const {},
  bool preferLastSuccessful = false,
}) {
  final entries = <_CandidateEntry>[];
  for (var i = 0; i < group.channels.length; i++) {
    final channel = group.channels[i];
    final kind = hostChannelKind(channel);
    if (kind == HostChannelKind.id) {
      final ipv6Pref = ipv6IdPreferred && hostChannelIsNumericId(channel);
      entries.add(_CandidateEntry(
        HostConnectionCandidate(
          channel: channel,
          kind: kind,
          connectId: hostChannelConnectId(channel.peerId),
          priority: ipv6Pref ? 1 : 4,
          ipv6Preferred: ipv6Pref,
        ),
        i,
      ));
      continue;
    }
    final probe = probes[channel.peerId];
    if (probe == null || probe.state != HostProbeState.reachable) continue;
    if (!hostChannelAllowsAutomaticUse(group, channel)) continue;
    final priority = switch (kind) {
      HostChannelKind.lan => 0,
      HostChannelKind.tailnet => 2,
      HostChannelKind.frp => 3,
      HostChannelKind.direct => 3,
      HostChannelKind.id => 4,
    };
    entries.add(_CandidateEntry(
      HostConnectionCandidate(
        channel: channel,
        kind: kind,
        connectId: hostChannelConnectId(channel.peerId),
        priority: priority,
        ipv6Preferred: false,
        rttMs: probe.rttMs,
      ),
      i,
    ));
  }
  entries.sort((left, right) {
    final priorityCompare =
        left.candidate.priority.compareTo(right.candidate.priority);
    if (priorityCompare != 0) return priorityCompare;
    if (preferLastSuccessful) {
      final leftLast =
          left.candidate.channel.peerId == group.lastSuccessfulPeerId;
      final rightLast =
          right.candidate.channel.peerId == group.lastSuccessfulPeerId;
      if (leftLast != rightLast) return leftLast ? -1 : 1;
    }
    final rttCompare =
        (left.candidate.rttMs ?? 0).compareTo(right.candidate.rttMs ?? 0);
    if (rttCompare != 0) return rttCompare;
    return left.order.compareTo(right.order);
  });
  final seen = <String>{};
  final deduped = <HostConnectionCandidate>[];
  for (final entry in entries) {
    final key = entry.candidate.connectId.trim().toLowerCase();
    if (!seen.add(key)) continue;
    deduped.add(entry.candidate);
  }
  return deduped;
}

/// Pure plan resolver. Returns null when the group has no usable candidate or
/// when a multi-channel binding has not been confirmed by the user.
HostConnectionPlan? resolveConnectionPlan(
  HostGroup group, {
  required bool ipv6IdPreferred,
  Map<String, HostChannelProbe> probes = const {},
  bool preferLastSuccessful = false,
}) {
  if (!hostGroupAllowsAutomaticUse(group)) return null;
  final candidates = orderHostConnectionCandidates(
    group,
    ipv6IdPreferred: ipv6IdPreferred,
    probes: probes,
    preferLastSuccessful: preferLastSuccessful,
  );
  if (candidates.isEmpty) return null;
  return HostConnectionPlan(
    groupId: group.id,
    candidates: List<HostConnectionCandidate>.unmodifiable(candidates),
    bindingConfirmed: group.channelBindingConfirmed,
    autoPublicPeerIds: group.autoPublicPeerIds,
    autoFallback: group.autoFallback,
  );
}

class _CandidateEntry {
  const _CandidateEntry(this.candidate, this.order);

  final HostConnectionCandidate candidate;
  final int order;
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

bool _isIpv6(String value) {
  if (!value.contains(':')) return false;
  try {
    Uri.parseIPv6Address(value);
    return true;
  } on FormatException {
    return false;
  }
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
    if (!_isIpv6(host)) return null;
    final rest = raw.substring(closing + 1);
    if (rest.isEmpty) return _HostAddress(host, _defaultDirectPort);
    if (!rest.startsWith(':')) return null;
    final port = int.tryParse(rest.substring(1));
    if (port == null || port < 1 || port > 65535) return null;
    return _HostAddress(host, port);
  }

  if (_isIpv6(raw)) {
    return _HostAddress(raw, _defaultDirectPort);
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

  if (_isIpv4(raw)) {
    return _HostAddress(raw, _defaultDirectPort);
  }
  return null;
}

bool hostChannelUsesTcpProbe(HostChannel channel) =>
    channel.isDirectAddress && _parseDirectHostAddress(channel.peerId) != null;

String iosHostChannelProbeLabel(
  HostChannel channel, {
  required bool probing,
  HostChannelProbe? probe,
}) {
  final freshReal = channel.freshRealDelayMs;
  if (!channel.isDirectAddress) {
    final rttPart = freshReal != null ? ' · 上次会话 RTT ${freshReal}ms' : '';
    return 'ID 协商 · 不支持端口测速$rttPart';
  }
  final realPart = freshReal != null ? ' · 实测 ${freshReal}ms' : '';
  if (probing) return '测速中…';
  if (probe == null) return '未测速$realPart';
  switch (probe.state) {
    case HostProbeState.reachable:
      return '端口可达 ${probe.rttMs}ms$realPart';
    case HostProbeState.unreachable:
      return '不可达$realPart';
    case HostProbeState.fallback:
      return '未测速$realPart';
  }
}

int hostChannelPriorityRank(
  HostChannel channel, {
  bool ipv6IdPreferred = false,
}) {
  if (!hostChannelUsesTcpProbe(channel)) {
    return ipv6IdPreferred ? 1 : 4;
  }
  switch (channel.label.toUpperCase()) {
    case 'LAN':
      return 0;
    case 'TAILNET':
      return 2;
    case 'FRP':
    case '直连地址':
      return 3;
    default:
      return 3;
  }
}

Future<bool> _preferIpv6Id() async {
  if (!isIOS) return false;
  try {
    if (!mainGetLocalBoolOptionSync(kOptionEnableIpv6Punch)) return false;
    return await _iosNetworkChannel.invokeMethod<bool>('supportsIPv6') == true;
  } catch (_) {
    return false;
  }
}

String hostChannelConnectId(String peerId) {
  final address = _parseDirectHostAddress(peerId);
  if (address == null) return peerId;
  final host = address.host;
  if (_isIpv6(host)) {
    return address.port == _defaultDirectPort
        ? host
        : '[$host]:${address.port}';
  }
  if (_isIpv4(host)) {
    return address.port == _defaultDirectPort
        ? host
        : '$host:${address.port}';
  }
  return '$host:${address.port}';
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
  return '直连地址';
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
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  bool _loaded = false;
  Future<void> _writeQueue = Future<void>.value();

  @override
  void notifyListeners() {
    revision.value++;
    super.notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    _groups.clear();
    _hostnames.clear();
    _lastRealDelayPersistAt.clear();
    _writeQueue = Future<void>.value();
    _loaded = true;
  }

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
          channelBindingConfirmed: group.channelBindingConfirmed,
          autoPublicPeerIds: Set<String>.unmodifiable(
            group.autoPublicPeerIds.where((id) => id != peerId),
          ),
          autoFallback: group.autoFallback,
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
    final channel = _newChannel(peerId);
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
    final addedNewChannel = existingIndex == -1;
    if (existingIndex == -1) {
      channels.add(channel);
    } else if (label.trim().isNotEmpty) {
      channels[existingIndex] = channel;
    }
    _replaceGroup(group.copyWith(
      channels: channels,
      channelBindingConfirmed:
          addedNewChannel && group.channels.isNotEmpty
              ? false
              : group.channelBindingConfirmed,
    ));
    notifyListeners();
    await _persist();
  }

  Future<bool> confirmGroupBinding(String groupId,
      {Set<String>? expectedPeerIds}) async {
    final group = groupById(groupId);
    if (group == null) return false;
    if (expectedPeerIds != null) {
      final currentPeerIds =
          group.channels.map((channel) => channel.peerId).toSet();
      if (currentPeerIds.length != expectedPeerIds.length ||
          !currentPeerIds.containsAll(expectedPeerIds)) {
        return false;
      }
    }
    if (group.channelBindingConfirmed) return true;
    _replaceGroup(group.copyWith(channelBindingConfirmed: true));
    notifyListeners();
    await _persist();
    IosLinuxWallpaperSync.instance.notifyGroupAvailable(groupId);
    return true;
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
        channelBindingConfirmed: group.channelBindingConfirmed,
        autoPublicPeerIds: Set<String>.unmodifiable(
          group.autoPublicPeerIds.where((id) => id != peerId),
        ),
        autoFallback: group.autoFallback,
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

    // Do not auto-merge distinct peers solely by hostname (two hosts can share
    // a generic name like "Windows" or "Linux"). Users merge explicitly via the
    // channel sheet.
    if (previousHostname != normalized) {
      notifyListeners();
      await _persist();
    }
  }

  /// Records a channel result only after the current round's `peer_info`
  /// succeeded. IPv6 only wins when the winning stream is direct and reports
  /// `IPv6`; relays, WebRTC and IPv4 never mark an IPv6 win.
  Future<void> recordChannelSuccess(
    String peerId, {
    required bool direct,
    required String streamType,
    int? sampledAtMs,
  }) async {
    _ensureLoaded();
    final group = groupForPeer(peerId);
    if (group == null) return;
    final index = group.channels.indexWhere((c) => c.peerId == peerId);
    if (index < 0) return;
    final at = sampledAtMs ?? DateTime.now().millisecondsSinceEpoch;
    if (at <= 0) return;
    final current = group.channels[index];
    final ipv6Win = direct && streamType == 'IPv6';
    final updatedChannels = [...group.channels];
    updatedChannels[index] = HostChannel(
      peerId: current.peerId,
      label: current.label,
      isDirectAddress: current.isDirectAddress,
      lastRealDelayMs: current.lastRealDelayMs,
      lastRealDelayAtMs: current.lastRealDelayAtMs,
      lastSuccessAtMs: at,
      lastIpv6WinAtMs: ipv6Win ? at : current.lastIpv6WinAtMs,
    );
    _replaceGroup(group.copyWith(
      channels: updatedChannels,
      lastSuccessfulPeerId: peerId,
    ));
    notifyListeners();
    await _persist();
  }

  Future<void> setAutoPublicEndpointAllowed(
    String groupId,
    String peerId,
    bool allowed,
  ) async {
    _ensureLoaded();
    final group = groupById(groupId);
    if (group == null) return;
    final next = {...group.autoPublicPeerIds};
    if (allowed) {
      next.add(peerId);
    } else {
      next.remove(peerId);
    }
    if (next.length == group.autoPublicPeerIds.length &&
        next.containsAll(group.autoPublicPeerIds)) {
      return;
    }
    _replaceGroup(
      group.copyWith(autoPublicPeerIds: Set<String>.unmodifiable(next)),
    );
    notifyListeners();
    await _persist();
  }

  /// Group-level convenience switch that authorizes every current public
  /// endpoint of this group; authorization itself stays stored per endpoint.
  Future<void> setAutoPublicAllowed(String groupId, bool allowed) async {
    _ensureLoaded();
    final group = groupById(groupId);
    if (group == null) return;
    final publicIds = group.channels
        .where((channel) => hostChannelKind(channel) == HostChannelKind.frp)
        .map((channel) => channel.peerId)
        .toSet();
    if (publicIds.isEmpty) return;
    final next = {...group.autoPublicPeerIds};
    if (allowed) {
      next.addAll(publicIds);
    } else {
      next.removeAll(publicIds);
    }
    if (next.length == group.autoPublicPeerIds.length &&
        next.containsAll(group.autoPublicPeerIds)) {
      return;
    }
    _replaceGroup(
      group.copyWith(autoPublicPeerIds: Set<String>.unmodifiable(next)),
    );
    notifyListeners();
    await _persist();
  }

  Future<void> setAutoFallback(String groupId, bool enabled) async {
    _ensureLoaded();
    final group = groupById(groupId);
    if (group == null || group.autoFallback == enabled) return;
    _replaceGroup(group.copyWith(autoFallback: enabled));
    notifyListeners();
    await _persist();
  }

  final Map<String, DateTime> _lastRealDelayPersistAt = <String, DateTime>{};

  Future<void> recordRealDelay(String peerId, int delayMs,
      {int? sampledAtMs}) async {
    if (delayMs <= 0) return;
    _ensureLoaded();
    final group = groupForPeer(peerId);
    if (group == null) return;
    final idx = group.channels.indexWhere((c) => c.peerId == peerId);
    if (idx < 0) return;
    final current = group.channels[idx];
    final prev = current.lastRealDelayMs;
    final prevAt = current.lastRealDelayAtMs;
    final sampleAt = sampledAtMs ?? DateTime.now().millisecondsSinceEpoch;
    if (sampleAt <= 0) return;
    // A cached value polled again must never refresh the timestamp.
    if (prevAt != null && sampleAt <= prevAt) return;
    if (sampledAtMs == null && prev == delayMs && prevAt != null) return;
    final now = DateTime.now();
    final lastPersist = _lastRealDelayPersistAt[peerId];
    final significantChange = prev == null || (delayMs - prev).abs() >= 10;
    final persistDue = lastPersist == null ||
        now.difference(lastPersist).inSeconds >= 30;
    final shouldPersist = significantChange || persistDue;
    if (shouldPersist) {
      _lastRealDelayPersistAt[peerId] = now;
    }
    final updatedChannels = [...group.channels];
    updatedChannels[idx] = current.copyWith(
      lastRealDelayMs: delayMs,
      lastRealDelayAtMs: sampleAt,
    );
    _replaceGroup(group.copyWith(channels: updatedChannels));
    if (shouldPersist) {
      notifyListeners();
      await _persist();
    }
  }

  Future<HostChannelChoice?> resolvePeer(
    String peerId, {
    bool quick = false,
  }) async {
    final group = groupForPeer(peerId);
    if (group == null || !hostGroupAllowsAutomaticUse(group)) return null;
    return quick ? _resolveQuick(group) : _resolveDefault(group);
  }

  Future<HostConnectionPlan?> resolvePlanForPeer(
    String peerId, {
    bool quick = false,
  }) async {
    final group = groupForPeer(peerId);
    if (group == null || !hostGroupAllowsAutomaticUse(group)) return null;
    final direct =
        group.channels.where(hostChannelUsesTcpProbe).toList(growable: false);
    final hasNumericId = group.channels.any(hostChannelIsNumericId);
    final ipv6Future =
        hasNumericId ? _preferIpv6Id() : Future<bool>.value(false);
    final probes = await Future.wait(
      direct.map((channel) async {
        try {
          return await _probeChannel(channel, _defaultProbeTimeout);
        } catch (_) {
          return HostChannelProbe(
            channel: channel,
            state: HostProbeState.unreachable,
          );
        }
      }),
    );
    final ipv6IdPreferred = await ipv6Future;
    final probeByPeer = <String, HostChannelProbe>{
      for (final probe in probes) probe.channel.peerId: probe,
    };
    // Probes are async: members and public-endpoint authorization may have
    // changed while they ran, so filter the current group state.
    final currentGroup = groupById(group.id);
    if (currentGroup == null || !hostGroupAllowsAutomaticUse(currentGroup)) {
      return null;
    }
    return resolveConnectionPlan(
      currentGroup,
      ipv6IdPreferred: ipv6IdPreferred,
      probes: probeByPeer,
      preferLastSuccessful: quick,
    );
  }

  Future<List<HostChannelProbe>> _probeDirectChannels(
    List<HostChannel> channels,
  ) {
    if (channels.isEmpty) {
      return Future.value(const <HostChannelProbe>[]);
    }
    final completer = Completer<List<HostChannelProbe>>();
    final probes = <HostChannelProbe>[];
    var remaining = channels.length;
    for (final channel in channels) {
      unawaited(() async {
        HostChannelProbe probe;
        try {
          probe = await _probeChannel(channel, _defaultProbeTimeout);
        } catch (_) {
          probe = HostChannelProbe(
            channel: channel,
            state: HostProbeState.unreachable,
          );
        }
        if (completer.isCompleted) return;
        probes.add(probe);
        remaining--;
        if (probe.state == HostProbeState.reachable &&
            hostChannelPriorityRank(channel) == 0) {
          completer.complete([probe]);
        } else if (remaining == 0) {
          completer.complete(probes);
        }
      }());
    }
    return completer.future;
  }

  Future<HostChannelChoice?> _resolveDefault(HostGroup group) =>
      _resolveChannels(group, preferLastSuccessful: false);

  Future<HostChannelChoice?> _resolveQuick(HostGroup group) =>
      _resolveChannels(group, preferLastSuccessful: true);

  Future<HostChannelChoice?> _resolveChannels(
    HostGroup group, {
    required bool preferLastSuccessful,
  }) async {
    final direct = group.channels
        .where(hostChannelUsesTcpProbe)
        .toList(growable: false);
    final hasIdCandidate =
        group.channels.any((channel) => !hostChannelUsesTcpProbe(channel));
    final ipv6Future =
        hasIdCandidate ? _preferIpv6Id() : Future<bool>.value(false);
    final probes = await _probeDirectChannels(direct);
    final ipv6IdPreferred = await ipv6Future;
    final probeByPeer = <String, HostChannelProbe>{
      for (final probe in probes) probe.channel.peerId: probe,
    };
    final currentGroup = groupById(group.id);
    if (currentGroup == null || !hostGroupAllowsAutomaticUse(currentGroup)) {
      return null;
    }
    final plan = resolveConnectionPlan(
      currentGroup,
      ipv6IdPreferred: ipv6IdPreferred,
      probes: probeByPeer,
      preferLastSuccessful: preferLastSuccessful,
    );
    if (plan != null) {
      final candidate = plan.first;
      final anyDirectReachable = probes
          .any((probe) => probe.state == HostProbeState.reachable);
      final anyDirectFailed = probes
          .any((probe) => probe.state != HostProbeState.reachable);
      return HostChannelChoice(
        channel: candidate.channel,
        rttMs: candidate.rttMs,
        fallback: candidate.kind == HostChannelKind.id &&
            !anyDirectReachable &&
            anyDirectFailed,
      );
    }
    return _fallbackChoice(currentGroup);
  }

  HostChannelChoice? _fallbackChoice(HostGroup group) {
    bool usable(HostChannel channel) =>
        hostChannelAllowsAutomaticUse(group, channel);
    HostChannel? selected;
    for (final channel in group.channels) {
      if (usable(channel) && !hostChannelUsesTcpProbe(channel)) {
        selected = channel;
        break;
      }
    }
    if (selected == null && group.lastSuccessfulPeerId != null) {
      for (final channel in group.channels) {
        if (usable(channel) &&
            channel.peerId == group.lastSuccessfulPeerId) {
          selected = channel;
          break;
        }
      }
    }
    if (selected == null) {
      for (final channel in group.channels) {
        if (usable(channel)) {
          selected = channel;
          break;
        }
      }
    }
    if (selected == null) return null;
    return HostChannelChoice(channel: selected, fallback: true);
  }

  Future<List<HostChannelProbe>> probeGroup(HostGroup group) async {
    return Future.wait(
      group.channels.map(
        (channel) => _probeChannel(channel, _defaultProbeTimeout),
      ),
    );
  }

  Future<HostChannelProbe> probeChannel(HostChannel channel) =>
      _probeChannel(channel, _defaultProbeTimeout);

  Future<HostChannelProbe> _probeChannel(
    HostChannel channel,
    Duration timeout,
  ) async {
    if (isWeb) {
      return HostChannelProbe(
        channel: channel,
        state: HostProbeState.unreachable,
      );
    }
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
    io.Socket? socket;
    try {
      socket = await io.Socket.connect(
        address.host,
        address.port,
        timeout: timeout,
      );
      // RustDesk server proactively sends a Message::Hash frame immediately
      // after TCP accept. Waiting for at least 1 byte filters out fake local
      // SYN-ACK replies synthesized by VPN/TUN proxy apps when off-LAN.
      final remainingMs = timeout.inMilliseconds - stopwatch.elapsedMilliseconds;
      if (remainingMs <= 0) {
        return HostChannelProbe(
          channel: channel,
          state: HostProbeState.unreachable,
        );
      }
      final firstChunk = await socket
          .timeout(Duration(milliseconds: remainingMs))
          .first;
      if (firstChunk.isEmpty) {
        return HostChannelProbe(
          channel: channel,
          state: HostProbeState.unreachable,
        );
      }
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
    this.platform = '',
    required this.isMultiSelectionMode,
    required this.onSelect,
    required this.onConnect,
  }) : super(key: key);

  final Widget child;
  final String peerId;
  final String hostname;
  final String platform;
  final bool Function() isMultiSelectionMode;
  final VoidCallback onSelect;
  final Future<void> Function(
      String peerId, BaseAb? sourceAb, HostConnectionPlan? plan) onConnect;

  @override
  State<IosHostGroupedPeerCard> createState() => _IosHostGroupedPeerCardState();
}

class _IosHostGroupedPeerCardState extends State<IosHostGroupedPeerCard> {
  bool _resolving = false;

  Future<void> _connect({bool quick = false}) async {
    if (_resolving) return;
    _resolving = true;
    final sourceAb = gFFI.abModel.current;
    try {
      final store = IosHostGroups.instance;
      if (quick) {
        await store.ensureGroupForPeer(
          widget.peerId,
          hostname: widget.hostname,
        );
      }
      final plan = await store.resolvePlanForPeer(widget.peerId, quick: quick);
      if (!mounted) return;
      if (plan == null || !hasIosConnectablePlan(plan)) {
        showToast('暂无可自动使用的渠道，请先开启公网端点自动授权，或从主机渠道菜单手动选择渠道');
        return;
      }
      final candidate = plan.first;
      final anyDirectCandidate =
          plan.candidates.any((c) => c.kind != HostChannelKind.id);
      final choice = HostChannelChoice(
        channel: candidate.channel,
        rttMs: candidate.rttMs,
        fallback:
            candidate.kind == HostChannelKind.id && !anyDirectCandidate,
      );
      showToast(
        choice.toastText,
        timeout: const Duration(seconds: 2),
      );
      await widget.onConnect(
        candidate.channel.peerId,
        sourceAb,
        plan.isMultiChannel && plan.bindingConfirmed ? plan : null,
      );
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

  void _handleCardDoubleTap() {
    if (widget.isMultiSelectionMode()) {
      widget.onSelect();
    } else {
      unawaited(_connect(quick: true));
    }
  }

  void _handleMenuTap() {
    if (widget.isMultiSelectionMode()) {
      widget.onSelect();
    } else {
      unawaited(_openManageSheet());
    }
  }

  Future<void> _openManageSheet() async {
    final store = IosHostGroups.instance;
    final sourceAb = gFFI.abModel.current;
    final group = await store.ensureGroupForPeer(
      widget.peerId,
      hostname: widget.hostname,
    );
    if (!mounted) return;
    final plan = await showModalBottomSheet<HostConnectionPlan>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF17171D),
      builder: (_) => IosHostGroupSheet(
        groupId: group.id,
        peerId: widget.peerId,
        hostname: widget.hostname,
      ),
    );
    if (!mounted || plan == null || plan.candidates.isEmpty) return;
    final candidate = plan.first;
    final anyDirectCandidate =
        plan.candidates.any((c) => c.kind != HostChannelKind.id);
    final choice = HostChannelChoice(
      channel: candidate.channel,
      rttMs: candidate.rttMs,
      fallback: !plan.manualSelection &&
          candidate.kind == HostChannelKind.id &&
          !anyDirectCandidate,
    );
    showToast(choice.toastText, timeout: const Duration(seconds: 2));
    await widget.onConnect(
      candidate.channel.peerId,
      sourceAb,
      plan.isMultiChannel && plan.bindingConfirmed ? plan : null,
    );
  }

  Future<void> _requestWallpaperRefresh(HostGroup? group) async {
    final resolved = group ??
        await IosHostGroups.instance.ensureGroupForPeer(
          widget.peerId,
          hostname: widget.hostname,
        );
    IosLinuxWallpaperSync.instance.requestRefreshForGroup(resolved.id);
    if (mounted) showToast('已请求刷新壁纸');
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
        } else if (value == 'refresh-wallpaper') {
          unawaited(_requestWallpaperRefresh(group));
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
        const PopupMenuItem<String>(
          value: 'refresh-wallpaper',
          height: 44,
          child: Row(
            children: [
              Icon(
                Icons.refresh,
                size: 19,
                color: Color(0xFF60A5FA),
              ),
              SizedBox(width: 10),
              Text('刷新壁纸'),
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

  Widget _buildCollapsedLeading({required double size}) {
    final platform = widget.platform.trim();
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: str2color('${widget.peerId}$platform', 0x7f),
        borderRadius: BorderRadius.circular(8),
      ),
      alignment: Alignment.center,
      child: platform.isNotEmpty
          ? getPlatformImage(platform, size: size * 0.68)
          : Icon(
              Icons.computer_outlined,
              size: size * 0.6,
              color: Colors.white70,
            ),
    );
  }

  Widget _buildChannelPill(
    HostChannel channel, {
    required bool isLastSuccessful,
    required bool compact,
  }) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 5 : 8,
        vertical: compact ? 2 : 4,
      ),
      decoration: BoxDecoration(
        color: isLastSuccessful
            ? const Color(0x522563EB)
            : const Color(0x59000000),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isLastSuccessful
              ? const Color(0xCC60A5FA)
              : Colors.white24,
          width: 0.6,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isLastSuccessful) ...[
            Container(
              width: compact ? 3.5 : 4.5,
              height: compact ? 3.5 : 4.5,
              decoration: const BoxDecoration(
                color: Color(0xFF60A5FA),
                shape: BoxShape.circle,
              ),
            ),
            SizedBox(width: compact ? 3 : 4),
          ],
          Text(
            channel.label,
            style: TextStyle(
              color: isLastSuccessful
                  ? const Color(0xFFBFDBFE)
                  : Colors.white60,
              fontSize: compact ? 9.5 : 10.5,
              fontWeight:
                  isLastSuccessful ? FontWeight.w600 : FontWeight.w500,
              height: 1.0,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChannelPills(HostGroup group, {required bool compact}) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      physics: const NeverScrollableScrollPhysics(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var index = 0; index < group.channels.length; index++) ...[
            if (index > 0)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: compact ? 3 : 4),
                child: Text(
                  '·',
                  style: TextStyle(
                    color: Colors.white38,
                    fontSize: compact ? 10 : 11,
                    height: 1.0,
                  ),
                ),
              ),
            _buildChannelPill(
              group.channels[index],
              isLastSuccessful: group.lastSuccessfulPeerId ==
                  group.channels[index].peerId,
              compact: compact,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCountBadge(HostGroup group, {required bool compact}) {
    return Tooltip(
      message: '查看渠道',
      child: InkWell(
        borderRadius: BorderRadius.circular(11),
        onTap: _handleMenuTap,
        child: Container(
          constraints: BoxConstraints(minWidth: compact ? 20 : 22),
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 5 : 6,
            vertical: compact ? 2 : 3,
          ),
          decoration: BoxDecoration(
            color: const Color(0x8C000000),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.white24, width: 0.6),
          ),
          alignment: Alignment.center,
          child: Text(
            '${group.channels.length}',
            style: TextStyle(
              color: Colors.white,
              fontSize: compact ? 10.5 : 11.5,
              fontWeight: FontWeight.w700,
              height: 1.0,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCollapsedCard(HostGroup group) {
    return ValueListenableBuilder<int>(
      valueListenable: IosWallpaperCache.instance.revision,
      builder: (context, _, __) {
        final wallpaperFile = IosWallpaperCache.instance.fileForGroup(
          group.id,
          legacyKeys: [
            ...group.channels.map((channel) => channel.peerId),
            widget.peerId,
            widget.hostname,
          ],
        );
        final lastChannel = group.channels
            .where((c) => c.peerId == group.lastSuccessfulPeerId)
            .cast<HostChannel?>()
            .firstWhere((_) => true, orElse: () => null);
        final realDelay = lastChannel?.freshRealDelayMs;
        return LayoutBuilder(
          builder: (context, constraints) {
            final compact =
                constraints.maxHeight.isFinite && constraints.maxHeight < 64;
            final cardHeight = compact ? 52.0 : 192.0;
            final leadingSize = compact ? 28.0 : 40.0;
            final titleSize = compact ? 13.5 : 20.0;
            return Align(
              alignment: Alignment.center,
              child: SizedBox(
                width: double.infinity,
                height: cardHeight,
                child: Material(
                  color: const Color(0xFF14161F),
                  elevation: compact ? 0 : 8,
                  shadowColor: Colors.black54,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(compact ? 10 : 20),
                    side: BorderSide(
                      color: Colors.white.withOpacity(0.14),
                      width: 0.8,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: _handleCardTap,
                    onDoubleTap: _handleCardDoubleTap,
                    onLongPress: widget.onSelect,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (wallpaperFile != null)
                          Image.file(
                            wallpaperFile,
                            key: ValueKey(wallpaperFile.path),
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                          )
                        else
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  str2color(group.id, 0x55),
                                  const Color(0xFF141720),
                                ],
                              ),
                            ),
                          ),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              stops: const [0.0, 0.42, 1.0],
                              colors: [
                                Colors.black
                                    .withOpacity(wallpaperFile != null ? 0.50 : 0.14),
                                Colors.black
                                    .withOpacity(wallpaperFile != null ? 0.18 : 0.08),
                                Colors.black
                                    .withOpacity(wallpaperFile != null ? 0.86 : 0.52),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: compact ? 6 : 10,
                          ),
                          child: compact
                              ? Row(
                                  children: [
                                    _buildCollapsedLeading(size: leadingSize),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        group.displayName.trim().isEmpty
                                            ? widget.peerId
                                            : group.displayName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: titleSize,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    _buildCountBadge(group, compact: true),
                                    const SizedBox(width: 2),
                                    InkWell(
                                      borderRadius: BorderRadius.circular(14),
                                      onTap: _handleMenuTap,
                                      child: const SizedBox(
                                        width: 26,
                                        height: 26,
                                        child: Icon(
                                          Icons.more_vert,
                                          size: 17,
                                          color: Colors.white70,
                                        ),
                                      ),
                                    ),
                                  ],
                                )
                              : Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.center,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.all(4),
                                          decoration: BoxDecoration(
                                            color: const Color(0x66000000),
                                            borderRadius:
                                                BorderRadius.circular(12),
                                            border: Border.all(
                                              color: Colors.white24,
                                              width: 0.6,
                                            ),
                                          ),
                                          child: _buildCollapsedLeading(
                                              size: leadingSize - 8),
                                        ),
                                        const SizedBox(width: 11),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Text(
                                                group.displayName.trim().isEmpty
                                                    ? widget.peerId
                                                    : group.displayName,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  color: Colors.white,
                                                  fontSize: titleSize,
                                                  fontWeight: FontWeight.w800,
                                                  letterSpacing: -0.3,
                                                  height: 1.15,
                                                  shadows: const [
                                                    Shadow(
                                                      color: Color(0xCC000000),
                                                      blurRadius: 6,
                                                    ),
                                                  ],
                                                ),
                                              ),
                                              const SizedBox(height: 3),
                                              Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Container(
                                                    width: 6,
                                                    height: 6,
                                                    decoration:
                                                        const BoxDecoration(
                                                      color: Color(0xFF34D399),
                                                      shape: BoxShape.circle,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 5),
                                                  Text(
                                                    '${group.channels.length} 个可用渠道',
                                                    style: const TextStyle(
                                                      color: Colors.white70,
                                                      fontSize: 11.5,
                                                      fontWeight:
                                                          FontWeight.w500,
                                                      shadows: [
                                                        Shadow(
                                                          color:
                                                              Color(0xAA000000),
                                                          blurRadius: 4,
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                        Tooltip(
                                          message: '主机渠道与壁纸',
                                          child: Material(
                                            color: const Color(0x66000000),
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(11),
                                              side: const BorderSide(
                                                color: Colors.white24,
                                                width: 0.6,
                                              ),
                                            ),
                                            child: InkWell(
                                              borderRadius:
                                                  BorderRadius.circular(11),
                                              onTap: _handleMenuTap,
                                              child: const SizedBox(
                                                width: 34,
                                                height: 34,
                                                child: Icon(
                                                  Icons.more_horiz_rounded,
                                                  size: 20,
                                                  color: Colors.white,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Row(
                                          children: [
                                            Expanded(
                                              child: _buildChannelPills(group,
                                                  compact: false),
                                            ),
                                            if (realDelay != null) ...[
                                              const SizedBox(width: 8),
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                        horizontal: 8,
                                                        vertical: 4),
                                                decoration: BoxDecoration(
                                                  color:
                                                      const Color(0xA6000000),
                                                  borderRadius:
                                                      BorderRadius.circular(8),
                                                  border: Border.all(
                                                    color: Colors.white24,
                                                    width: 0.5,
                                                  ),
                                                ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    Container(
                                                      width: 5,
                                                      height: 5,
                                                      decoration: BoxDecoration(
                                                        color: realDelay < 60
                                                            ? const Color(
                                                                0xFF34D399)
                                                            : const Color(
                                                                0xFFFBBF24),
                                                        shape: BoxShape.circle,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 5),
                                                    Text(
                                                      '实测 ${realDelay}ms',
                                                      style: TextStyle(
                                                        color: realDelay < 60
                                                            ? const Color(
                                                                0xFF86EFAC)
                                                            : const Color(
                                                                0xFFFDE68A),
                                                        fontSize: 10.5,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                        const SizedBox(height: 10),
                                        Row(
                                          children: [
                                            Expanded(
                                              flex: 2,
                                              child: Material(
                                                color: Colors.transparent,
                                                borderRadius:
                                                    BorderRadius.circular(12),
                                                child: Ink(
                                                  decoration: BoxDecoration(
                                                    gradient:
                                                        const LinearGradient(
                                                      colors: [
                                                        Color(0xFF3B82F6),
                                                        Color(0xFF2563EB),
                                                      ],
                                                    ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            12),
                                                  ),
                                                  child: InkWell(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            12),
                                                    onTap: _handleCardTap,
                                                    child: const SizedBox(
                                                      height: 40,
                                                      child: Row(
                                                        mainAxisAlignment:
                                                            MainAxisAlignment
                                                                .center,
                                                        children: [
                                                          Icon(
                                                            Icons
                                                                .play_arrow_rounded,
                                                            color: Colors.white,
                                                            size: 20,
                                                          ),
                                                          SizedBox(width: 4),
                                                          Text(
                                                            '立即连接',
                                                            style: TextStyle(
                                                              color:
                                                                  Colors.white,
                                                              fontSize: 14,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w700,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              flex: 1,
                                              child: Material(
                                                color: const Color(0xB3151822),
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(12),
                                                  side: const BorderSide(
                                                    color: Colors.white24,
                                                    width: 0.6,
                                                  ),
                                                ),
                                                child: InkWell(
                                                  borderRadius:
                                                      BorderRadius.circular(12),
                                                  onTap: _handleMenuTap,
                                                  child: const SizedBox(
                                                    height: 40,
                                                    child: Row(
                                                      mainAxisAlignment:
                                                          MainAxisAlignment
                                                              .center,
                                                      children: [
                                                        Icon(
                                                          Icons.speed_rounded,
                                                          color: Colors.white,
                                                          size: 16,
                                                        ),
                                                        SizedBox(width: 4),
                                                        Text(
                                                          '测速',
                                                          style: TextStyle(
                                                            color: Colors.white,
                                                            fontSize: 13,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: IosHostGroups.instance,
      builder: (context, _) {
        final group = IosHostGroups.instance.groupForPeer(widget.peerId);
        if (group != null &&
            group.channels.length > 1 &&
            group.channelBindingConfirmed) {
          return _buildCollapsedCard(group);
        }
        return Stack(
          fit: StackFit.passthrough,
          children: [
            widget.child,
            Positioned(
              right: 50,
              top: 3,
              child: _buildGroupMenu(group, false),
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
  final Set<String> _probingChannels = {};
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

  Future<void> _probeChannel(HostChannel channel) async {
    if (_probingChannels.contains(channel.peerId)) return;
    setState(() => _probingChannels.add(channel.peerId));
    final result = await IosHostGroups.instance.probeChannel(channel);
    if (!mounted) return;
    setState(() {
      _probes[channel.peerId] = result;
      _probingChannels.remove(channel.peerId);
    });
  }

  void _connectChannel(HostChannel channel) {
    final group = _group;
    final probe = _probes[channel.peerId];
    final plan = HostConnectionPlan(
      groupId: group?.id ?? widget.groupId,
      bindingConfirmed: group?.channelBindingConfirmed ?? false,
      autoPublicPeerIds: group?.autoPublicPeerIds ?? const <String>{},
      autoFallback: false,
      manualSelection: true,
      candidates: [
        HostConnectionCandidate(
          channel: channel,
          kind: hostChannelKind(channel),
          connectId: hostChannelConnectId(channel.peerId),
          priority: 0,
          ipv6Preferred: false,
          rttMs:
              probe?.state == HostProbeState.reachable ? probe?.rttMs : null,
        ),
      ],
    );
    Navigator.pop<HostConnectionPlan>(
      context,
      plan,
    );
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
    if (group.channels.length > 1 && !group.channelBindingConfirmed) return;
    final plan = await IosHostGroups.instance.resolvePlanForPeer(
      group.channels.first.peerId,
      quick: true,
    );
    if (!mounted) return;
    if (!hasIosConnectablePlan(plan)) {
      showToast('暂无可自动使用的渠道，请先开启公网端点自动授权，或点选具体渠道连接');
      return;
    }
    Navigator.pop<HostConnectionPlan>(context, plan);
  }

  Future<void> _confirmGroupBinding() async {
    final group = IosHostGroups.instance.groupById(widget.groupId);
    if (group == null || group.channelBindingConfirmed) return;
    final displayedPeerIds =
        group.channels.map((channel) => channel.peerId).toSet();
    final endpoints = group.channels
        .map((channel) => '${channel.label} · ${channel.peerId}')
        .join('\n');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('确认这些端点属于同一主机？'),
        content: SingleChildScrollView(
          child: Text(
            '确认后，以下 ${group.channels.length} 个端点会合并为同一主机，并启用折叠与自动选路：\n\n$endpoints',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认绑定'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final confirmedNow = await IosHostGroups.instance.confirmGroupBinding(
      widget.groupId,
      expectedPeerIds: displayedPeerIds,
    );
    if (!mounted) return;
    if (!confirmedNow) {
      showToast('成员已变化，请重新确认');
    }
    setState(_reload);
  }

  Future<void> _pickCustomWallpaper() async {
    final group = IosHostGroups.instance.groupById(widget.groupId) ?? _group;
    if (group == null) return;
    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 1280,
        imageQuality: 85,
      );
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      final saved = await IosWallpaperCache.instance.saveCustomBytes(
        groupId: group.id,
        bytes: bytes,
        name: picked.path,
      );
      if (!mounted) return;
      if (saved) {
        showToast('已更新主机壁纸');
        setState(_reload);
      }
    } catch (error) {
      debugPrint('Pick wallpaper failed: $error');
    }
  }

  Future<void> _followLinuxWallpaper() async {
    await IosWallpaperCache.instance.clearCustom(widget.groupId);
    IosLinuxWallpaperSync.instance.requestRefreshForGroup(widget.groupId);
    if (!mounted) return;
    showToast('已改为跟随 Linux');
    setState(_reload);
  }

  void _refreshLinuxWallpaper() {
    IosLinuxWallpaperSync.instance.requestRefreshForGroup(widget.groupId);
    showToast('已请求刷新壁纸');
  }

  String _probeLabel(HostChannel channel) {
    final probing = _probingChannels.contains(channel.peerId) ||
        (_probing && !_probes.containsKey(channel.peerId));
    return iosHostChannelProbeLabel(
      channel,
      probing: probing,
      probe: _probes[channel.peerId],
    );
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
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: const Color(0xFF26262E),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _connectChannel(channel),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
            child: Row(
              children: [
                Container(
                  constraints: const BoxConstraints(minWidth: 48),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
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
                if (channel.isDirectAddress)
                  Tooltip(
                    message: '重新测速',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () => unawaited(_probeChannel(channel)),
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(
                          Icons.speed,
                          size: 18,
                          color: _probingChannels.contains(channel.peerId)
                              ? Colors.white30
                              : Colors.white60,
                        ),
                      ),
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
          ),
        ),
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
                            group.channels.length > 1 &&
                                    !group.channelBindingConfirmed
                                ? '${group.channels.length} 个渠道 · 旧分组未确认端点，自动选路已暂停'
                                : '${group.channels.length} 个渠道 · 按优先级选择可用渠道',
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: '壁纸',
                      padding: EdgeInsets.zero,
                      color: const Color(0xFF25252D),
                      icon: const Icon(
                        Icons.wallpaper_outlined,
                        size: 20,
                        color: Colors.white70,
                      ),
                      onSelected: (value) {
                        if (value == 'custom') {
                          unawaited(_pickCustomWallpaper());
                        } else if (value == 'follow-linux') {
                          unawaited(_followLinuxWallpaper());
                        } else if (value == 'refresh-linux') {
                          _refreshLinuxWallpaper();
                        }
                      },
                      itemBuilder: (_) {
                        final hasCustom =
                            IosWallpaperCache.instance.hasCustomForGroup(
                          widget.groupId,
                        );
                        return [
                          const PopupMenuItem<String>(
                            value: 'custom',
                            child: Text('设置自定义壁纸'),
                          ),
                          PopupMenuItem<String>(
                            value: 'follow-linux',
                            enabled: hasCustom,
                            child: const Text('跟随 Linux'),
                          ),
                          const PopupMenuItem<String>(
                            value: 'refresh-linux',
                            child: Text('刷新壁纸'),
                          ),
                        ];
                      },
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
                        label: const Text('快速连接（上次成功且连通）'),
                        onPressed: group.channels.length > 1 &&
                                !group.channelBindingConfirmed
                            ? null
                            : () => unawaited(_quickConnect()),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        backgroundColor: const Color(0xFF25252D),
                        disabledBackgroundColor: const Color(0xFF1F1F26),
                        foregroundColor: Colors.white,
                        disabledForegroundColor: Colors.white54,
                        side: const BorderSide(color: Colors.white24),
                        minimumSize: const Size(76, 42),
                      ),
                      onPressed: _probing ? null : () => unawaited(_probe()),
                      child: Text(_probing ? '测直连地址中' : '测直连地址'),
                    ),
                  ],
                ),
              ),
              if (group.channels.length > 1 && !group.channelBindingConfirmed)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white24),
                      ),
                      onPressed: () => unawaited(_confirmGroupBinding()),
                      icon: const Icon(Icons.link, size: 18),
                      label: Text(
                          '确认 ${group.channels.length} 个端点属于同一主机'),
                    ),
                  ),
                ),
              if (group.channels.length > 1 && group.channelBindingConfirmed)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Column(
                    children: [
                      _IosGroupToggleRow(
                        label: '失败后自动试下一渠道',
                        subtitle: '仅在明确网络/离线失败时，先关闭当前会话再拨下一条',
                        value: group.autoFallback,
                        onChanged: (value) async {
                          await IosHostGroups.instance
                              .setAutoFallback(group.id, value);
                          if (!mounted) return;
                          setState(_reload);
                        },
                      ),
                      if (group.channels.any(
                          (c) => hostChannelKind(c) == HostChannelKind.frp))
                        _IosGroupToggleRow(
                          label: '允许自动使用公网端点',
                          subtitle: '按端点保存授权；留空标签的公网地址默认不自动切换',
                          value: group.allPublicEndpointsAutoAllowed,
                          onChanged: (value) async {
                            await IosHostGroups.instance
                                .setAutoPublicAllowed(group.id, value);
                            if (!mounted) return;
                            setState(_reload);
                          },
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
                      const SizedBox(height: 8),
                      const Text(
                        '管理/拆分渠道',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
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

class _IosGroupToggleRow extends StatelessWidget {
  const _IosGroupToggleRow({
    required this.label,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: const Color(0xFF26262E),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: SwitchListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          activeColor: const Color(0xFF60A5FA),
          title: Text(
            label,
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
          subtitle: Text(
            subtitle,
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
          value: value,
          onChanged: onChanged,
        ),
      ),
    );
  }
}
