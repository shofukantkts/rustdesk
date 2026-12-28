import 'dart:async';
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:provider/provider.dart';

/// Sends a remote key chord while safely restoring any active modifier toggles.
void sendIosQuickChord(
  InputModel inputModel,
  String key, {
  bool ctrl = false,
  bool shift = false,
  bool alt = false,
  bool command = false,
}) {
  final saved = (
    inputModel.ctrl,
    inputModel.shift,
    inputModel.alt,
    inputModel.command,
  );
  inputModel.ctrl = ctrl;
  inputModel.shift = shift;
  inputModel.alt = alt;
  inputModel.command = command;
  try {
    inputModel.inputKey(key);
  } finally {
    inputModel.ctrl = saved.$1;
    inputModel.shift = saved.$2;
    inputModel.alt = saved.$3;
    inputModel.command = saved.$4;
  }
}

void sendIosShowDesktop(InputModel inputModel, {required bool isMac}) {
  if (isMac) {
    sendIosQuickChord(inputModel, 'VK_F11');
  } else {
    sendIosQuickChord(inputModel, 'VK_D', command: true);
  }
}

void sendIosSwitchWindows(InputModel inputModel, {required bool isMac}) {
  if (isMac) {
    sendIosQuickChord(inputModel, 'VK_TAB', command: true);
  } else {
    sendIosQuickChord(inputModel, 'VK_TAB', alt: true);
  }
}

/// Compact top-left live status HUD modeled after UU Remote's iOS overlay.
/// Controlled by the existing [QualityMonitorModel.show] toggle.
class IosStatusHud extends StatefulWidget {
  final QualityMonitorModel qualityMonitorModel;
  final FfiModel ffiModel;

  const IosStatusHud({
    Key? key,
    required this.qualityMonitorModel,
    required this.ffiModel,
  }) : super(key: key);

  @override
  State<IosStatusHud> createState() => _IosStatusHudState();
}

class _IosStatusHudState extends State<IosStatusHud> {
  final Stopwatch _stopwatch = Stopwatch()..start();
  Timer? _tickTimer;

  @override
  void initState() {
    super.initState();
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.qualityMonitorModel.show) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    _stopwatch.stop();
    super.dispose();
  }

  String _formatElapsed(Duration d) {
    final hours = d.inHours;
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:$minutes:$seconds';
    }
    return '00:$minutes:$seconds';
  }

  String? _formatBitrate(String? kb) {
    if (kb == null || kb.isEmpty) return null;
    final v = int.tryParse(kb);
    if (v == null) return kb;
    return '${(v / 1000).toStringAsFixed(1)} Mbps';
  }

  Color _delayColor(String? delayText) {
    final ms = int.tryParse(delayText ?? '');
    if (ms == null) return Colors.white;
    if (ms < 80) return const Color(0xFF4ADE80);
    if (ms < 150) return const Color(0xFFFBBF24);
    return const Color(0xFFF87171);
  }

  String _transportLabel() {
    final direct = widget.ffiModel.direct;
    final path = direct == true
        ? 'DIRECT'
        : direct == false
            ? 'RELAY'
            : 'CONN';
    final codec = widget.qualityMonitorModel.data.codecFormat;
    if (codec != null && codec.isNotEmpty) {
      return '$path · $codec';
    }
    return path;
  }

  Widget _line(String text, {Color color = Colors.white}) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: color,
        fontSize: 11,
        height: 1.25,
        fontFamily: 'monospace',
        fontWeight: FontWeight.w500,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: widget.qualityMonitorModel,
      child: Consumer<QualityMonitorModel>(
        builder: (context, qm, _) {
          if (!qm.show) return const SizedBox.shrink();
          final d = qm.data;
          final fpsIsZero =
              (d.fps ?? '').replaceAll(' ', '').replaceAll('0', '').isEmpty;
          final delayText = d.delay == null
              ? '- ms'
              : '${fpsIsZero ? 0 : d.delay} ms';
          final bitrateText = _formatBitrate(d.targetBitrate);

          return IgnorePointer(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 150),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.58),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: Colors.white.withOpacity(0.12),
                  width: 0.5,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _line(_formatElapsed(_stopwatch.elapsed)),
                  _line(_transportLabel()),
                  if (d.fps != null && d.fps!.isNotEmpty) _line('${d.fps} fps'),
                  if (d.speed != null && d.speed!.isNotEmpty) _line(d.speed!),
                  _line(delayText, color: _delayColor(fpsIsZero ? '0' : d.delay)),
                  if (bitrateText != null) _line('Max $bitrateText'),
                  if (d.chroma != null && d.chroma!.isNotEmpty)
                    _line(d.chroma!, color: Colors.white70),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Vertical right-edge quick action rail modeled after UU Remote's iOS bar.
class IosQuickBar extends StatelessWidget {
  final bool collapsed;
  final bool showKeyboardButton;
  final bool showShortcutButtons;
  final VoidCallback onToggleCollapsed;
  final VoidCallback onOpenActions;
  final VoidCallback onOpenKeyboard;
  final VoidCallback onShowDesktop;
  final VoidCallback onSwitchWindows;
  final VoidCallback onDisconnect;

  const IosQuickBar({
    Key? key,
    required this.collapsed,
    required this.showKeyboardButton,
    required this.showShortcutButtons,
    required this.onToggleCollapsed,
    required this.onOpenActions,
    required this.onOpenKeyboard,
    required this.onShowDesktop,
    required this.onSwitchWindows,
    required this.onDisconnect,
  }) : super(key: key);

  Widget _buildItem({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color color = Colors.white,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        child: SizedBox(
          width: 56,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: color, size: 22),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 2,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: color,
                  fontSize: 10,
                  height: 1.15,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (collapsed) {
      return Material(
        color: Colors.black.withOpacity(0.55),
        borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
        child: InkWell(
          onTap: onToggleCollapsed,
          borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 14),
            decoration: BoxDecoration(
              borderRadius:
                  const BorderRadius.horizontal(left: Radius.circular(10)),
              border: Border.all(
                color: Colors.white.withOpacity(0.14),
                width: 0.5,
              ),
            ),
            child: const Icon(
              Icons.chevron_left,
              color: Colors.white,
              size: 18,
            ),
          ),
        ),
      );
    }

    return Material(
      color: Colors.black.withOpacity(0.68),
      borderRadius: BorderRadius.circular(14),
      elevation: 4,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: Colors.white.withOpacity(0.14),
            width: 0.5,
          ),
        ),
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildItem(
              icon: Icons.tune,
              label: translate('Actions'),
              onTap: onOpenActions,
            ),
            if (showKeyboardButton)
              _buildItem(
                icon: Icons.keyboard,
                label: translate('Keyboard'),
                onTap: onOpenKeyboard,
              ),
            if (showShortcutButtons) ...[
              _buildItem(
                icon: Icons.desktop_windows_outlined,
                label: translate('Show desktop'),
                onTap: onShowDesktop,
              ),
              _buildItem(
                icon: Icons.grid_view_rounded,
                label: translate('Switch windows'),
                onTap: onSwitchWindows,
              ),
            ],
            _buildItem(
              icon: Icons.power_settings_new,
              label: translate('Disconnect'),
              color: Colors.redAccent,
              onTap: onDisconnect,
            ),
            InkWell(
              onTap: onToggleCollapsed,
              borderRadius: BorderRadius.circular(8),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                child: Icon(
                  Icons.chevron_right,
                  color: Colors.white70,
                  size: 18,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
