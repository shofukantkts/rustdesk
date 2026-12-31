import 'dart:async';
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

void sendIosOverview(InputModel inputModel,
    {required bool isMac, required bool isLinux}) {
  if (isLinux) {
    // GNOME overview on Zorin.
    sendIosQuickChord(inputModel, 'VK_F1', alt: true);
  } else if (isMac) {
    sendIosQuickChord(inputModel, 'VK_UP', ctrl: true);
  } else {
    sendIosQuickChord(inputModel, 'VK_TAB', command: true);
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
/// Transparent background with subtle text shadow so it stays legible on both
/// light and dark remote content without blocking the screen.
class IosStatusHud extends StatefulWidget {
  final QualityMonitorModel qualityMonitorModel;
  final FfiModel ffiModel;
  final bool visible;
  final String networkLabel;
  final String channelLabel;

  const IosStatusHud({
    Key? key,
    required this.qualityMonitorModel,
    required this.ffiModel,
    this.visible = true,
    this.networkLabel = '',
    this.channelLabel = '',
  }) : super(key: key);

  @override
  State<IosStatusHud> createState() => _IosStatusHudState();
}

class _IosStatusHudState extends State<IosStatusHud> {
  final Stopwatch _stopwatch = Stopwatch()..start();
  Timer? _tickTimer;

  static const Color _textColor = Color(0x99D0D5DD);
  static const List<Shadow> _textShadows = [
    Shadow(
      color: Color(0x66000000),
      blurRadius: 2.0,
      offset: Offset(0, 0.5),
    ),
  ];

  @override
  void initState() {
    super.initState();
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.visible) {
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

  String _formatBitrate(String? kb) {
    if (kb == null || kb.isEmpty) return '—';
    final v = int.tryParse(kb);
    if (v == null || v <= 0) return '—';
    return '${(v / 1000).toStringAsFixed(1)} Mbps';
  }

  Color _delayColor(String? delayText) {
    final ms = int.tryParse(delayText ?? '');
    if (ms == null) return _textColor;
    if (ms < 80) return _textColor;
    if (ms < 150) return const Color(0xAAFDE68A);
    return const Color(0xAAFCA5A5);
  }

  String _transportLabel() {
    final ffiModel = widget.ffiModel;
    final direct = ffiModel.direct;
    final secure = ffiModel.secure;
    final streamType = ffiModel.cachedPeerData.streamType.trim();
    final upper = streamType.toUpperCase();
    String path;
    if (upper.startsWith('WEBRTC')) {
      if (direct == false) {
        path = 'ICE 中继';
      } else if (upper.contains('IPV6')) {
        path = 'WebRTC 直连 · IPv6';
      } else {
        path = 'WebRTC 直连';
      }
    } else if (upper.contains('IPV6')) {
      path = 'IPv6/KCP';
    } else if (upper == 'UDP') {
      path = 'UDP/KCP';
    } else if (upper == 'RELAY' || upper == 'WEBSOCKET') {
      path = 'RustDesk 中继';
    } else if (upper == 'TCP') {
      path = direct == false ? 'RustDesk 中继' : 'TCP 直连';
    } else if (streamType.isNotEmpty) {
      path = streamType;
    } else if (direct == true) {
      path = '直连';
    } else if (direct == false) {
      path = 'RustDesk 中继';
    } else {
      path = '连接中';
    }
    if (secure == false) {
      path = '$path · 未加密';
    }
    final codec = widget.qualityMonitorModel.data.codecFormat;
    if (codec != null && codec.isNotEmpty) {
      return '$path · $codec';
    }
    return path;
  }

  String? _entryLabel() {
    final channel = widget.channelLabel.trim();
    if (channel.isEmpty || channel == 'ID') return null;
    return '入口 $channel';
  }

  Widget _line(String text, {Color color = _textColor}) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: color,
        fontSize: 10,
        height: 1.25,
        fontFamily: 'monospace',
        fontWeight: FontWeight.w500,
        fontFeatures: const [FontFeature.tabularFigures()],
        shadows: _textShadows,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    return ChangeNotifierProvider.value(
      value: widget.qualityMonitorModel,
      child: Consumer<QualityMonitorModel>(
        builder: (context, qm, _) {
          final d = qm.data;
          final delay = d.delay;
          final loss = d.loss;
          final delayText = delay == null || delay.isEmpty ? '—' : '$delay ms';
          final lossText = loss == null || loss.isEmpty ? '—' : loss;
          final bitrateText = _formatBitrate(d.targetBitrate);
          final entryText = _entryLabel();

          return IgnorePointer(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _line(_formatElapsed(_stopwatch.elapsed)),
                  _line(_transportLabel()),
                  if (entryText != null) _line(entryText),
                  if (d.fps != null && d.fps!.isNotEmpty) _line('${d.fps} fps'),
                  if (d.speed != null && d.speed!.isNotEmpty) _line(d.speed!),
                  _line(delayText, color: _delayColor(delay)),
                  _line('Tgt $bitrateText'),
                  _line('丢帧 $lossText'),
                  if (d.chroma != null && d.chroma!.isNotEmpty) _line(d.chroma!),
                  if (widget.networkLabel.isNotEmpty) _line(widget.networkLabel),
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
/// Anchored flush to the right edge with a smooth slide animation (< 0.5s).
class IosQuickBar extends StatefulWidget {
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

  @override
  State<IosQuickBar> createState() => _IosQuickBarState();
}

class _IosQuickBarState extends State<IosQuickBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _curve;
  Timer? _handleTapTimer;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
      reverseDuration: const Duration(milliseconds: 190),
      value: widget.collapsed ? 0.0 : 1.0,
    );
    _curve = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
  }

  @override
  void didUpdateWidget(covariant IosQuickBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collapsed != widget.collapsed) {
      if (widget.collapsed) {
        _controller.reverse();
      } else {
        _controller.forward();
      }
    }
  }

  @override
  void dispose() {
    _handleTapTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onHandleTap() {
    if (_handleTapTimer != null && _handleTapTimer!.isActive) {
      _handleTapTimer!.cancel();
      _handleTapTimer = null;
      if (widget.showKeyboardButton) {
        HapticFeedback.lightImpact();
        widget.onOpenKeyboard();
      } else {
        widget.onToggleCollapsed();
      }
      return;
    }
    _handleTapTimer = Timer(const Duration(milliseconds: 240), () {
      _handleTapTimer = null;
      if (!mounted) return;
      widget.onToggleCollapsed();
    });
  }

  Widget _buildItem({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color color = Colors.white,
  }) {
    return InkWell(
      onTap: () {
        HapticFeedback.lightImpact();
        onTap();
      },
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

  Widget _buildCollapsedHandle() {
    return Material(
      color: Colors.black.withOpacity(0.58),
      borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
      child: InkWell(
        onTap: _onHandleTap,
        borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 16),
          decoration: BoxDecoration(
            borderRadius:
                const BorderRadius.horizontal(left: Radius.circular(10)),
            border: Border(
              top: BorderSide(color: Colors.white.withOpacity(0.16), width: 0.5),
              bottom:
                  BorderSide(color: Colors.white.withOpacity(0.16), width: 0.5),
              left:
                  BorderSide(color: Colors.white.withOpacity(0.16), width: 0.5),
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

  Widget _buildExpandedPanel() {
    return Material(
      color: Colors.black.withOpacity(0.72),
      borderRadius: const BorderRadius.horizontal(left: Radius.circular(14)),
      elevation: 4,
      child: Container(
        decoration: BoxDecoration(
          borderRadius:
              const BorderRadius.horizontal(left: Radius.circular(14)),
          border: Border(
            top: BorderSide(color: Colors.white.withOpacity(0.14), width: 0.5),
            bottom:
                BorderSide(color: Colors.white.withOpacity(0.14), width: 0.5),
            left: BorderSide(color: Colors.white.withOpacity(0.14), width: 0.5),
          ),
        ),
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildItem(
              icon: Icons.tune,
              label: translate('Actions'),
              onTap: widget.onOpenActions,
            ),
            if (widget.showKeyboardButton)
              _buildItem(
                icon: Icons.keyboard,
                label: translate('Keyboard'),
                onTap: widget.onOpenKeyboard,
              ),
            if (widget.showShortcutButtons) ...[
              _buildItem(
                icon: Icons.desktop_windows_outlined,
                label: translate('Show desktop'),
                onTap: widget.onShowDesktop,
              ),
              _buildItem(
                icon: Icons.grid_view_rounded,
                label: translate('Switch windows'),
                onTap: widget.onSwitchWindows,
              ),
            ],
            _buildItem(
              icon: Icons.power_settings_new,
              label: translate('Disconnect'),
              color: Colors.redAccent,
              onTap: widget.onDisconnect,
            ),
            InkWell(
              onTap: widget.onToggleCollapsed,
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

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _curve,
      builder: (context, _) {
        final t = _curve.value;
        return Stack(
          alignment: Alignment.centerRight,
          clipBehavior: Clip.none,
          children: [
            IgnorePointer(
              ignoring: t > 0.5,
              child: Opacity(
                opacity: (1.0 - t * 2.0).clamp(0.0, 1.0),
                child: _buildCollapsedHandle(),
              ),
            ),
            if (t > 0.001)
              IgnorePointer(
                ignoring: widget.collapsed,
                child: FractionalTranslation(
                  translation: Offset(1.0 - t, 0),
                  child: _buildExpandedPanel(),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Portrait bottom 4-slot action bar modeled after UU Remote's iOS layout,
/// plus a compact top-level disconnect button on the trailing edge.
class IosPortraitBottomBar extends StatelessWidget {
  final bool showKeyboardButton;
  final bool showShortcutButtons;
  final VoidCallback onOpenActions;
  final VoidCallback onOpenKeyboard;
  final VoidCallback onShowDesktop;
  final VoidCallback onSwitchWindows;
  final VoidCallback onDisconnect;

  static const List<Shadow> _shadow = [
    Shadow(color: Color(0x99000000), blurRadius: 1.5),
  ];

  const IosPortraitBottomBar({
    Key? key,
    required this.showKeyboardButton,
    required this.showShortcutButtons,
    required this.onOpenActions,
    required this.onOpenKeyboard,
    required this.onShowDesktop,
    required this.onSwitchWindows,
    required this.onDisconnect,
  }) : super(key: key);

  Widget _buildSlot({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color color = Colors.white,
  }) {
    return Expanded(
      child: InkWell(
        onTap: () {
          HapticFeedback.lightImpact();
          onTap();
        },
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: color, size: 22, shadows: _shadow),
              const SizedBox(height: 3),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    color: color,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    shadows: _shadow,
                  ),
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
    return Material(
      color: const Color(0x33111115),
      borderRadius: BorderRadius.circular(16),
      elevation: 0,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: const Color(0x26FFFFFF),
            width: 0.5,
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          children: [
            if (showShortcutButtons) ...[
              _buildSlot(
                icon: Icons.grid_view_rounded,
                label: '展开所有窗口',
                onTap: onSwitchWindows,
              ),
              _buildSlot(
                icon: Icons.desktop_windows_outlined,
                label: '显示桌面',
                onTap: onShowDesktop,
              ),
            ],
            if (showKeyboardButton)
              _buildSlot(
                icon: Icons.keyboard,
                label: '键盘',
                onTap: onOpenKeyboard,
              ),
            _buildSlot(
              icon: Icons.tune,
              label: '操作',
              onTap: onOpenActions,
            ),
            Container(
              width: 0.5,
              height: 28,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              color: Colors.white.withOpacity(0.16),
            ),
            InkWell(
              onTap: () {
                HapticFeedback.lightImpact();
                onDisconnect();
              },
              borderRadius: BorderRadius.circular(10),
              child: const Padding(
                padding: EdgeInsets.all(11),
                child: Icon(
                  Icons.power_settings_new,
                  color: Colors.redAccent,
                  size: 22,
                  shadows: _shadow,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
