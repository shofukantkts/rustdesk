import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';

class SerialAsyncWriter {
  Future<void>? _tail;
  int _seq = 0;
  int _active = 0;
  int get seq => _seq;
  Future<void> get idle => _tail ?? Future<void>.value();

  Future<void> enqueue(Future<void> Function() task) {
    final done = Completer<void>();
    _seq++;
    _active++;
    final prev = _tail;
    final next = (prev ?? Future<void>.value()).then((_) async {
      try {
        await task();
        if (!done.isCompleted) done.complete();
      } catch (error, stackTrace) {
        if (!done.isCompleted) done.completeError(error, stackTrace);
      } finally {
        _active--;
        if (_active == 0) _tail = null;
      }
    });
    _tail = next;
    return done.future;
  }
}

class GlobalRemoteDisplayScaleStore extends ChangeNotifier {
  GlobalRemoteDisplayScaleStore();

  static final GlobalRemoteDisplayScaleStore instance =
      GlobalRemoteDisplayScaleStore();

  RemoteDisplayScalePref? _pendingPref;
  final SerialAsyncWriter writer = SerialAsyncWriter();

  RemoteDisplayScalePref current(String Function() readRaw) {
    return _pendingPref ??
        (parseRemoteDisplayScalePref(readRaw()) ??
            const RemoteDisplayScalePref(
              enabled: false,
              percent: kDefaultRemoteDisplayScalePercent,
            ));
  }

  Future<bool> update(
    RemoteDisplayScalePref next, {
    required Future<void> Function(String encoded) write,
    required String Function() readRaw,
  }) async {
    _pendingPref = next;
    notifyListeners();
    final future = writer.enqueue(() => write(next.encode()));
    final writeSeq = writer.seq;
    try {
      await future;
      if (writer.seq == writeSeq) {
        _pendingPref = null;
        notifyListeners();
      }
      return true;
    } catch (_) {
      if (writer.seq == writeSeq) {
        _pendingPref = null;
        notifyListeners();
      }
      return false;
    }
  }
}

class RemoteDisplayScalePref {
  const RemoteDisplayScalePref({
    required this.enabled,
    required this.percent,
  });

  final bool enabled;
  final int percent;

  String encode() => '${enabled ? 'on' : 'off'}:$percent';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RemoteDisplayScalePref &&
          runtimeType == other.runtimeType &&
          enabled == other.enabled &&
          percent == other.percent;

  @override
  int get hashCode => Object.hash(enabled, percent);
}

final RegExp _digitsOnly = RegExp(r'^\d+$');

RemoteDisplayScalePref? parseRemoteDisplayScalePref(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == 'inherit') {
    return null;
  }
  final parts = trimmed.split(':');
  if (parts.length != 2) {
    return null;
  }
  final mode = parts[0];
  if (mode != 'on' && mode != 'off') {
    return null;
  }
  final percentText = parts[1];
  if (!_digitsOnly.hasMatch(percentText)) {
    return null;
  }
  final percent = int.tryParse(percentText);
  if (percent == null || !kRemoteDisplayScalePresets.contains(percent)) {
    return null;
  }
  return RemoteDisplayScalePref(enabled: mode == 'on', percent: percent);
}

List<int> parseRemoteDisplayScalePresets(
    Map<String, dynamic> platformAdditions) {
  final raw = platformAdditions[kPlatformAdditionsRemoteDisplayScalePresets];
  if (raw is! List) {
    return <int>[];
  }
  final presets = <int>{};
  for (final value in raw) {
    if (value is int && kRemoteDisplayScalePresets.contains(value)) {
      presets.add(value);
    }
  }
  final sorted = presets.toList()..sort();
  return sorted;
}

void updateRemoteDisplayScalePlatformAdditions(
  Map<String, dynamic> platformAdditions, {
  required Object? rawPlatformAdditions,
  required bool isCache,
}) {
  if (!isCache) {
    platformAdditions.remove(kPlatformAdditionsRemoteDisplayScalePresets);
  }
  if (rawPlatformAdditions is! String || rawPlatformAdditions.isEmpty) {
    platformAdditions.remove(kPlatformAdditionsRemoteDisplayScalePresets);
    return;
  }
  try {
    final decoded = json.decode(rawPlatformAdditions);
    if (decoded is Map) {
      platformAdditions
        ..clear()
        ..addAll(Map<String, dynamic>.from(decoded));
    } else {
      platformAdditions.remove(kPlatformAdditionsRemoteDisplayScalePresets);
    }
  } catch (e) {
    debugPrint('Failed to decode platformAdditions $e');
    platformAdditions.remove(kPlatformAdditionsRemoteDisplayScalePresets);
  }
}

class ResolvedRemoteDisplayScalePref {
  const ResolvedRemoteDisplayScalePref({
    required this.isInherit,
    required this.enabled,
    required this.percent,
    required this.peerOverride,
    required this.localDefault,
  });

  final bool isInherit;
  final bool enabled;
  final int percent;
  final RemoteDisplayScalePref? peerOverride;
  final RemoteDisplayScalePref localDefault;
}

ResolvedRemoteDisplayScalePref resolveRemoteDisplayScalePref({
  required String peerRaw,
  required String localRaw,
}) {
  final peerOverride = parseRemoteDisplayScalePref(peerRaw);
  final localDefault = parseRemoteDisplayScalePref(localRaw) ??
      const RemoteDisplayScalePref(
        enabled: false,
        percent: kDefaultRemoteDisplayScalePercent,
      );
  final effective = peerOverride ?? localDefault;
  return ResolvedRemoteDisplayScalePref(
    isInherit: peerOverride == null,
    enabled: effective.enabled,
    percent: effective.percent,
    peerOverride: peerOverride,
    localDefault: localDefault,
  );
}

enum RemoteDisplayScaleUiState {
  waiting,
  unsupported,
  noPermission,
  viewOnly,
  ready,
}

RemoteDisplayScaleUiState remoteDisplayScaleUiState({
  required bool peerInfoReady,
  required List<int> supportedPresets,
  required bool keyboardEnabled,
  required bool viewOnly,
}) {
  if (!peerInfoReady) {
    return RemoteDisplayScaleUiState.waiting;
  }
  if (supportedPresets.isEmpty) {
    return RemoteDisplayScaleUiState.unsupported;
  }
  if (!keyboardEnabled) {
    return RemoteDisplayScaleUiState.noPermission;
  }
  if (viewOnly) {
    return RemoteDisplayScaleUiState.viewOnly;
  }
  return RemoteDisplayScaleUiState.ready;
}

String? _statusMessage(
  RemoteDisplayScaleUiState state,
  String Function(String) localize,
) {
  switch (state) {
    case RemoteDisplayScaleUiState.waiting:
      return localize('Waiting for peer display capabilities');
    case RemoteDisplayScaleUiState.unsupported:
      return localize('Remote host does not support automatic display scale');
    case RemoteDisplayScaleUiState.noPermission:
      return localize('Remote control permission is required to apply');
    case RemoteDisplayScaleUiState.viewOnly:
      return localize('Disabled while view-only mode is active');
    case RemoteDisplayScaleUiState.ready:
      return null;
  }
}

class RemoteDisplayScaleQuickActionSection extends StatelessWidget {
  const RemoteDisplayScaleQuickActionSection({
    super.key,
    required this.resolved,
    required this.uiState,
    required this.supportedPresets,
    required this.onChanged,
    this.localize,
  });

  final ResolvedRemoteDisplayScalePref resolved;
  final RemoteDisplayScaleUiState uiState;
  final List<int> supportedPresets;
  final ValueChanged<String> onChanged;
  final String Function(String)? localize;

  @override
  Widget build(BuildContext context) {
    final t = localize ?? translate;
    final status = _statusMessage(uiState, t);
    final unsupportedPreset = resolved.enabled &&
        supportedPresets.isNotEmpty &&
        !supportedPresets.contains(resolved.percent);
    final warning = unsupportedPreset
        ? t('Selected scale is not supported by the current remote mode')
        : null;

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: const Color(0xFF26262E),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.aspect_ratio, color: Colors.white70, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('Remote display scale'),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (resolved.isInherit)
                      Text(
                        '${t('Global default')} · ${resolved.percent}%',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 11,
                        ),
                      ),
                  ],
                ),
              ),
              Switch(
                value: resolved.enabled,
                onChanged: (value) {
                  onChanged(
                    RemoteDisplayScalePref(
                      enabled: value,
                      percent: resolved.percent,
                    ).encode(),
                  );
                },
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ],
          ),
          if (supportedPresets.isNotEmpty || !resolved.isInherit) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final percent in supportedPresets)
                  _RemoteDisplayScaleChip(
                    label: '$percent%',
                    selected:
                        resolved.enabled && resolved.percent == percent,
                    allowReselect: true,
                    onTap: () {
                      onChanged(
                        RemoteDisplayScalePref(
                          enabled: true,
                          percent: percent,
                        ).encode(),
                      );
                    },
                  ),
                if (!resolved.isInherit)
                  _RemoteDisplayScaleChip(
                    label: t('Use global default'),
                    selected: false,
                    onTap: () => onChanged('inherit'),
                  ),
              ],
            ),
          ],
          if (status != null) ...[
            const SizedBox(height: 8),
            Text(
              status,
              style: const TextStyle(
                color: Color(0xFFFBBF24),
                fontSize: 11,
              ),
            ),
          ],
          if (warning != null) ...[
            const SizedBox(height: 8),
            Text(
              warning,
              style: const TextStyle(
                color: Color(0xFFFBBF24),
                fontSize: 11,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RemoteDisplayScaleChip extends StatelessWidget {
  const _RemoteDisplayScaleChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.allowReselect = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool allowReselect;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () {
        if (selected && !allowReselect) return;
        onTap();
      },
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF3B82F6) : const Color(0xFF2F2F38),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? Colors.transparent : Colors.white12,
            width: 0.5,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? Colors.white : const Color(0xFFCBD5E1),
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}
