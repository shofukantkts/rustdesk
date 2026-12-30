import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/input_model.dart';

enum RemoteKeyboardTab { inputMethod, shortcuts, computer }

class RemoteKeyboardPanel extends StatefulWidget {
  static const headerHeight = 40.0;
  final double reservedInset;

  static double defaultTotalHeight(MediaQueryData media) {
    final availableHeight = media.size.height - media.viewPadding.bottom;
    final portrait = media.orientation == Orientation.portrait;
    final maxHeight = math.max(headerHeight, availableHeight - 72.0);
    final minimumHeight = math.min(portrait ? 240.0 : 180.0, maxHeight);
    final preferredHeight = math.min(
        availableHeight * (portrait ? 0.40 : 0.54), portrait ? 320.0 : 240.0);
    return preferredHeight.clamp(minimumHeight, maxHeight).toDouble() +
        media.viewPadding.bottom;
  }

  const RemoteKeyboardPanel({
    super.key,
    required this.tab,
    required this.inputModel,
    required this.isMac,
    required this.isLinux,
    required this.onTabSelected,
    required this.onClose,
    required this.onHeightChanged,
    this.onPasteMedia,
    this.lockedTotalHeight,
    this.reservedInset = 0,
  });

  final RemoteKeyboardTab tab;
  final InputModel inputModel;
  final bool isMac;
  final bool isLinux;
  final ValueChanged<RemoteKeyboardTab> onTabSelected;
  final VoidCallback onClose;
  final ValueChanged<double> onHeightChanged;
  final VoidCallback? onPasteMedia;
  final double? lockedTotalHeight;

  @override
  State<RemoteKeyboardPanel> createState() => RemoteKeyboardPanelState();
}

class RemoteKeyboardPanelState extends State<RemoteKeyboardPanel> {
  static const _headerHeight = RemoteKeyboardPanel.headerHeight;
  static const _headerColor = Color(0xFF1F1F26);
  static const _panelColor = Color(0xFF0E0E13);
  static const _keyColor = Color(0xFF2B2B34);
  static const _keyBorderColor = Color(0x1FFFFFFF);
  static const _selectedColor = Color(0xFF3B82F6);
  final Map<String, Set<int>> _heldModifierPointers = <String, Set<int>>{};
  final Set<String> _latchedModifiers = <String>{};
  final Set<String> _heldModifiersUsedByKey = <String>{};
  final Set<String> _physicallyDownModifiers = <String>{};
  static final Map<String, int> _usbHidByKey = () {
    final map = <String, int>{};
    for (final entry in physicalKeyMap.entries) {
      map.putIfAbsent(entry.value, () => entry.key);
    }
    map.addAll({
      'VK_PERIOD': 0x00070037,
      'VK_BACKSLASH': 0x00070031,
      'VK_BACKQUOTE': 0x00070035,
      'VK_SNAPSHOT': 0x00070046,
      'VK_SCROLL': 0x00070047,
    });
    return map;
  }();

  final PageController _pageController = PageController();
  int _keyboardPage = 0;
  bool _combinedKeyMode = false;
  double? _reportedHeight;
  Timer? _keyRepeatTimer;

  bool get _hasActiveModifiers =>
      widget.inputModel.ctrl ||
      widget.inputModel.shift ||
      widget.inputModel.alt ||
      widget.inputModel.command;

  @override
  void initState() {
    super.initState();
    _combinedKeyMode = _hasActiveModifiers;
    widget.inputModel.addKeyboardModeListener(_onKeyboardModeChanged);
  }

  @override
  void didUpdateWidget(covariant RemoteKeyboardPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.inputModel != widget.inputModel) {
      oldWidget.inputModel.removeKeyboardModeListener(_onKeyboardModeChanged);
      widget.inputModel.addKeyboardModeListener(_onKeyboardModeChanged);
    }
    if (oldWidget.tab != widget.tab) {
      _clearModifierState();
    }
  }

  @override
  void dispose() {
    _keyRepeatTimer?.cancel();
    widget.inputModel.removeKeyboardModeListener(_onKeyboardModeChanged);
    _clearModifierState();
    _pageController.dispose();
    super.dispose();
  }

  /// Called right before `InputModel` commits a new effective keyboard mode.
  /// Release every modifier through the path that actually sent its key-down.
  void _onKeyboardModeChanged() {
    _clearModifierState();
    if (mounted) {
      setState(() {});
    }
  }

  void _clearModifierState({bool clearCombined = true}) {
    final held = _heldModifierPointers.keys.toList();
    _heldModifierPointers.clear();
    _heldModifiersUsedByKey.clear();
    _latchedModifiers.clear();
    for (final key in _physicallyDownModifiers.toList()) {
      _sendPhysicalKey(key, down: false);
    }
    _physicallyDownModifiers.clear();
    for (final key in held) {
      _setModifierState(key, false);
    }
    if (clearCombined) {
      _setModifierState('VK_CONTROL', false);
      _setModifierState('VK_SHIFT', false);
      _setModifierState('VK_MENU', false);
      _setModifierState('Meta', false);
    }
  }

  void resetModifiers() {
    _clearModifierState();
    if (mounted) {
      setState(() {});
    }
  }

  bool _isModifierHeld(String keyCode) =>
      _heldModifierPointers[keyCode]?.isNotEmpty ?? false;

  bool _isModifierLatched(String keyCode) =>
      _latchedModifiers.contains(keyCode);

  void _sendPhysicalKey(String keyCode, {required bool down}) {
    final usbHid = _usbHidByKey[keyCode];
    if (usbHid == null) return;
    final model = widget.inputModel;
    if (down) {
      // In Legacy/unknown mode on iOS, Rust event_to_key_events returns empty
      // events, so modifiers travel as flags on `inputKey` instead.
      if (model.usesLegacyInputKey) return;
      model.newKeyboardMode('', usbHid & 0xFFFF, true, false);
    } else {
      // Release through the path that actually sent the key-down, even if the
      // session keyboard mode changed in the meantime.
      model.releaseHidModifier(usbHid & 0xFFFF);
    }
  }

  void _pressModifierPointer(String keyCode, int pointer) {
    final pointers =
        _heldModifierPointers.putIfAbsent(keyCode, () => <int>{});
    final wasHeld = pointers.isNotEmpty;
    final added = pointers.add(pointer);
    if (!added || wasHeld) return;
    _heldModifiersUsedByKey.remove(keyCode);
    _latchedModifiers.remove(keyCode);
    HapticFeedback.selectionClick();
    if (_physicallyDownModifiers.add(keyCode)) {
      _sendPhysicalKey(keyCode, down: true);
    }
    setState(() {
      _setModifierState(keyCode, true);
    });
  }

  void _releaseModifierPointer(String keyCode, int pointer) {
    final pointers = _heldModifierPointers[keyCode];
    if (pointers == null || !pointers.remove(pointer)) return;
    if (pointers.isNotEmpty) return;
    _heldModifierPointers.remove(keyCode);
    _heldModifiersUsedByKey.remove(keyCode);
    _latchedModifiers.remove(keyCode);
    if (_physicallyDownModifiers.remove(keyCode)) {
      _sendPhysicalKey(keyCode, down: false);
    }
    setState(() {
      _setModifierState(keyCode, false);
    });
  }

  void _cancelModifierPointer(String keyCode, int pointer) {
    final pointers = _heldModifierPointers[keyCode];
    if (pointers == null || !pointers.remove(pointer)) return;
    if (pointers.isNotEmpty) return;
    _heldModifierPointers.remove(keyCode);
    _heldModifiersUsedByKey.remove(keyCode);
    _latchedModifiers.remove(keyCode);
    if (_physicallyDownModifiers.remove(keyCode)) {
      _sendPhysicalKey(keyCode, down: false);
    }
    if (mounted) {
      setState(() {
        _setModifierState(keyCode, false);
      });
    }
  }

  void _setModifierState(String key, bool pressed) {
    switch (key) {
      case 'VK_CONTROL':
        widget.inputModel.ctrl = pressed;
        break;
      case 'VK_SHIFT':
        widget.inputModel.shift = pressed;
        break;
      case 'VK_MENU':
        widget.inputModel.alt = pressed;
        break;
      case 'Meta':
        widget.inputModel.command = pressed;
        break;
    }
  }

  double _panelHeight(BuildContext context) {
    if (widget.tab == RemoteKeyboardTab.inputMethod) return _headerHeight;
    final media = MediaQuery.of(context);
    final availableHeight = media.size.height - media.viewPadding.bottom;
    final maxHeight = math.max(_headerHeight, availableHeight - 72.0);
    final locked = widget.lockedTotalHeight;
    if (locked != null && locked > _headerHeight) {
      final adjusted = math.max(0.0, locked - media.viewPadding.bottom);
      return adjusted.clamp(math.min(140.0, maxHeight), maxHeight).toDouble();
    }
    final defaultPanelHeight = RemoteKeyboardPanel.defaultTotalHeight(media) -
        media.viewPadding.bottom;
    return defaultPanelHeight
        .clamp(math.min(140.0, maxHeight), maxHeight)
        .toDouble();
  }

  void _reportHeight(BuildContext context, double panelHeight) {
    final height = panelHeight + (widget.reservedInset > 0
        ? widget.reservedInset
        : MediaQuery.viewPaddingOf(context).bottom);
    if (_reportedHeight == height) return;
    _reportedHeight = height;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _reportedHeight == height) {
        widget.onHeightChanged(height);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final panelHeight = _panelHeight(context);
    _reportHeight(context, panelHeight);
    return ColoredBox(
      color: _panelColor,
      child: SafeArea(
        top: false,
        bottom: widget.reservedInset == 0,
        maintainBottomViewPadding: widget.reservedInset == 0,
        child: SizedBox(
          height: panelHeight,
          child: Column(
            children: [
              _buildHeader(),
              if (widget.tab == RemoteKeyboardTab.shortcuts)
                Expanded(child: _buildShortcuts())
              else if (widget.tab == RemoteKeyboardTab.computer)
                Expanded(child: _buildComputerKeyboard()),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    final tabs = <(RemoteKeyboardTab, String)>[
      (RemoteKeyboardTab.inputMethod, translate('Input method')),
      (RemoteKeyboardTab.shortcuts, translate('Shortcuts')),
      (RemoteKeyboardTab.computer, translate('Computer keyboard')),
    ];

    return SizedBox(
      height: _headerHeight,
      child: ColoredBox(
        color: _headerColor,
        child: LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 600;
          return Row(
            children: [
              const SizedBox(width: 6),
              for (final (tab, label) in tabs)
                Expanded(
                  child: Padding(
                    padding:
                        EdgeInsets.symmetric(horizontal: compact ? 2 : 4, vertical: 5),
                    child: Material(
                      color: widget.tab == tab
                          ? _selectedColor.withOpacity(0.18)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: tab == widget.tab
                            ? null
                            : () {
                                HapticFeedback.selectionClick();
                                widget.onTabSelected(tab);
                              },
                        child: Center(
                          child: Padding(
                            padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                label,
                                maxLines: 1,
                                style: TextStyle(
                                  color: widget.tab == tab
                                      ? _selectedColor
                                      : Colors.white70,
                                  fontSize: compact ? 13 : 15,
                                  fontWeight: widget.tab == tab
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (widget.onPasteMedia != null)
                SizedBox(
                  width: compact ? 40 : 46,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    tooltip: '粘贴图片',
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      widget.onPasteMedia!.call();
                    },
                    icon: Icon(
                      Icons.add_photo_alternate_outlined,
                      color: Colors.white,
                      size: compact ? 21 : 23,
                    ),
                  ),
                ),
              SizedBox(
                width: compact ? 40 : 46,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  tooltip: translate('Close'),
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    widget.onClose();
                  },
                  icon: Icon(
                    Icons.keyboard_hide_rounded,
                    color: Colors.white70,
                    size: compact ? 22 : 24,
                  ),
                ),
              ),
              const SizedBox(width: 2),
            ],
          );
        }),
      ),
    );
  }

  Widget _buildShortcuts() {
    final modifier = widget.isMac ? 'Cmd' : 'Ctrl';
    final usesCommand = widget.isMac;
    final systemKey = widget.isMac
        ? 'Cmd'
        : widget.isLinux
            ? 'Super'
            : 'Win';
    final desktopShortcut = widget.isMac ? 'F11' : '$systemKey+D';
    final lockShortcut = widget.isMac ? 'Ctrl+Cmd+Q' : '$systemKey+L';
    final switchShortcut = widget.isMac ? 'Cmd+Tab' : 'Alt+Tab';
    final shortcuts = <_RemoteShortcut>[
      _RemoteShortcut('Caps Lock', translate('Caps lock'),
          () => _sendShortcutKey('VK_CAPITAL')),
      _RemoteShortcut('$modifier+C', translate('Copy'),
          () => _sendChord('VK_C', ctrl: !usesCommand, command: usesCommand)),
      _RemoteShortcut('$modifier+V', translate('Paste'),
          () => _sendChord('VK_V', ctrl: !usesCommand, command: usesCommand)),
      _RemoteShortcut('$modifier+X', translate('Cut'),
          () => _sendChord('VK_X', ctrl: !usesCommand, command: usesCommand)),
      _RemoteShortcut('$modifier+A', translate('Select All'),
          () => _sendChord('VK_A', ctrl: !usesCommand, command: usesCommand)),
      _RemoteShortcut('$modifier+Z', translate('Undo'),
          () => _sendChord('VK_Z', ctrl: !usesCommand, command: usesCommand)),
      _RemoteShortcut('$modifier+S', translate('Save'),
          () => _sendChord('VK_S', ctrl: !usesCommand, command: usesCommand)),
      if (!widget.isMac)
        _RemoteShortcut(systemKey, translate(widget.isLinux ? 'Apps' : 'Start'),
            () => _sendShortcutKey('Meta')),
      _RemoteShortcut(
        desktopShortcut,
        translate('Show desktop'),
        () => widget.isMac
            ? _sendShortcutKey('VK_F11')
            : _sendChord('VK_D', command: true),
      ),
      _RemoteShortcut(
          switchShortcut,
          translate('Switch windows'),
          () => widget.isMac
              ? _sendChord('VK_TAB', command: true)
              : _sendChord('VK_TAB', alt: true)),
      _RemoteShortcut(lockShortcut, translate('Lock screen'), () {
        if (widget.isMac) {
          _sendChord('VK_Q', ctrl: true, command: true);
        } else {
          _sendShortcutKey('LOCK_SCREEN');
        }
      }),
    ];

    return LayoutBuilder(builder: (context, constraints) {
      final columns = constraints.maxWidth >= 1000
          ? 6
          : constraints.maxWidth >= 700
              ? 5
              : constraints.maxWidth >= 480
                  ? 4
                  : 3;
      final compact = constraints.maxWidth < 600;
      return GridView.builder(
        padding:
            EdgeInsets.fromLTRB(compact ? 10 : 24, 10, compact ? 10 : 24, 18),
        physics: const BouncingScrollPhysics(),
        itemCount: shortcuts.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
          childAspectRatio: compact ? 1.85 : 2.15,
        ),
        itemBuilder: (context, index) {
          final shortcut = shortcuts[index];
          return Material(
            color: _keyColor,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: const BorderSide(color: _keyBorderColor, width: 0.5),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: shortcut.onPressed,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        shortcut.label,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: compact ? 15 : 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(height: 3),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        shortcut.description,
                        style: TextStyle(
                          color: const Color(0xFFCBD5E1),
                          fontSize: compact ? 12 : 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    });
  }

  Widget _buildComputerKeyboard() {
    return LayoutBuilder(builder: (context, constraints) {
      final compact = constraints.maxWidth < 600;
      final sidePadding = compact ? 12.0 : 16.0;
      final keySpacing = compact ? 2.0 : 3.0;
      final maxKeyboardWidth =
          compact ? double.infinity : math.min(constraints.maxWidth * 0.82, 640.0);
      return Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxKeyboardWidth),
          child: Column(
            children: [
              _buildKeyboardControls(compact, sidePadding, keySpacing),
              Expanded(
                child: PageView(
                  controller: _pageController,
                  onPageChanged: (page) => setState(() => _keyboardPage = page),
                  children: [
                    _buildKeyPage(_pageOneRows, sidePadding, keySpacing),
                    _buildKeyPage(_pageTwoRows, sidePadding, keySpacing),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 5, top: 2),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var page = 0; page < 2; page++)
                      GestureDetector(
                        onTap: () => _pageController.animateToPage(page,
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOut),
                        child: Container(
                          width: 28,
                          height: 5,
                          margin: const EdgeInsets.symmetric(horizontal: 4),
                          decoration: BoxDecoration(
                            color: page == _keyboardPage
                                ? Colors.white
                                : const Color(0xFF77777F),
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    });
  }

  Widget _buildKeyboardControls(
      bool compact, double sidePadding, double keySpacing) {
    final commandKeyLabel = widget.isMac
        ? 'Cmd'
        : widget.isLinux
            ? 'Super'
            : 'Win';
    final modifierRow = Row(
      children: [
        for (final modifier in [
          ('Ctrl', 'VK_CONTROL', widget.inputModel.ctrl),
          ('Shift', 'VK_SHIFT', widget.inputModel.shift),
          ('Alt', 'VK_MENU', widget.inputModel.alt),
          (commandKeyLabel, 'Meta', widget.inputModel.command),
        ])
          Expanded(
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: keySpacing),
              child: _modifierKeyCap(
                modifier.$1,
                keyCode: modifier.$2,
                active: modifier.$3,
              ),
            ),
          ),
      ],
    );

    if (compact) {
      return SizedBox(
        height: 58,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: sidePadding, vertical: 2),
          child: Column(
            children: [
              SizedBox(height: 24, child: _buildCombinedKeyToggle()),
              const SizedBox(height: 2),
              Expanded(child: modifierRow),
            ],
          ),
        ),
      );
    }

    return SizedBox(
      height: 36,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: sidePadding, vertical: 2),
        child: Row(
          children: [
            SizedBox(width: 150, child: _buildCombinedKeyToggle()),
            Expanded(child: modifierRow),
          ],
        ),
      ),
    );
  }

  Widget _buildCombinedKeyToggle() {
    return Row(
      children: [
        Checkbox(
          value: _combinedKeyMode,
          activeColor: _selectedColor,
          checkColor: Colors.white,
          side: const BorderSide(color: Colors.white70),
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          onChanged: _setCombinedKeyMode,
        ),
        Expanded(
          child: InkWell(
            onTap: () => _setCombinedKeyMode(!_combinedKeyMode),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                translate('Combined key mode'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 16),
              ),
            ),
          ),
        ),
      ],
    );
  }

  static final _pageOneRows = <List<_KeyboardKey>>[
    [
      for (var key = 1; key <= 9; key++) _KeyboardKey('$key', 'VK_$key'),
      _KeyboardKey('0', 'VK_0'),
    ],
    [for (final key in 'QWERTYUIOP'.split('')) _KeyboardKey(key, 'VK_$key')],
    [
      for (final key in 'ASDFGHJKL'.split('')) _KeyboardKey(key, 'VK_$key'),
      _KeyboardKey('⌫', 'VK_BACK', repeat: true),
    ],
    [
      _KeyboardKey('Shift', 'VK_SHIFT', flex: 2),
      for (final key in 'ZXCVBNM'.split('')) _KeyboardKey(key, 'VK_$key'),
      _KeyboardKey('Space', 'VK_SPACE', flex: 2),
      _KeyboardKey('Enter', 'VK_ENTER', flex: 2),
    ],
  ];

  static final _pageTwoRows = <List<_KeyboardKey>>[
    [
      _KeyboardKey('_\n-', 'VK_MINUS'),
      _KeyboardKey('+\n=', 'VK_PLUS'),
      _KeyboardKey('{\n[', 'VK_LBRACKET'),
      _KeyboardKey('}\n]', 'VK_RBRACKET'),
      _KeyboardKey('|\n\\', 'VK_BACKSLASH'),
      _KeyboardKey(':\n;', 'VK_SEMICOLON'),
      _KeyboardKey("\"\n'", 'VK_QUOTE'),
      _KeyboardKey('<\n,', 'VK_COMMA'),
      _KeyboardKey('>\n.', 'VK_PERIOD'),
      _KeyboardKey('?\n/', 'VK_SLASH'),
    ],
    [
      for (var key = 1; key <= 4; key++) _KeyboardKey('F$key', 'VK_F$key'),
      _KeyboardKey('PrtScr', 'VK_SNAPSHOT'),
      _KeyboardKey('ScrLk', 'VK_SCROLL'),
      _KeyboardKey('Pause', 'VK_PAUSE'),
      _KeyboardKey('Esc', 'VK_ESCAPE'),
      _KeyboardKey('Tab', 'VK_TAB'),
      _KeyboardKey('~\n`', 'VK_BACKQUOTE'),
    ],
    [
      for (var key = 5; key <= 8; key++) _KeyboardKey('F$key', 'VK_F$key'),
      _KeyboardKey('Ins', 'VK_INSERT'),
      _KeyboardKey('Home', 'VK_HOME'),
      _KeyboardKey('PgUp', 'VK_PRIOR'),
      _KeyboardKey('Caps', 'VK_CAPITAL'),
      _KeyboardKey('▲', 'VK_UP', repeat: true),
    ],
    [
      for (var key = 9; key <= 12; key++) _KeyboardKey('F$key', 'VK_F$key'),
      _KeyboardKey('Del', 'VK_DELETE', repeat: true),
      _KeyboardKey('End', 'VK_END'),
      _KeyboardKey('PgDn', 'VK_NEXT'),
      _KeyboardKey('◀', 'VK_LEFT', repeat: true),
      _KeyboardKey('▼', 'VK_DOWN', repeat: true),
      _KeyboardKey('▶', 'VK_RIGHT', repeat: true),
    ],
  ];

  Widget _buildKeyPage(
      List<List<_KeyboardKey>> rows, double sidePadding, double keySpacing) {
    return Padding(
      padding: EdgeInsets.fromLTRB(sidePadding, 4, sidePadding, 0),
      child: Column(
        children: [
          for (final row in rows)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Row(
                  children: [
                    for (final key in row)
                      Expanded(
                        flex: key.flex,
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: keySpacing),
                          child: key.key == 'VK_SHIFT'
                              ? _modifierKeyCap(
                                  key.label,
                                  keyCode: key.key,
                                  active: widget.inputModel.shift,
                                )
                              : _keyCap(
                                  key.label,
                                  keyCode: key.key,
                                  repeat: key.repeat,
                                ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _modifierKeyCap(String label,
      {required String keyCode, bool active = false}) {
    final isHeld = _isModifierHeld(keyCode);
    final highlighted = _combinedKeyMode
        ? active
        : (isHeld || _isModifierLatched(keyCode));
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (_combinedKeyMode) return;
        _pressModifierPointer(keyCode, event.pointer);
      },
      onPointerUp: (event) {
        if (_combinedKeyMode) return;
        _releaseModifierPointer(keyCode, event.pointer);
      },
      onPointerCancel: (event) {
        if (_combinedKeyMode) return;
        _cancelModifierPointer(keyCode, event.pointer);
      },
      child: Material(
        color: highlighted ? _selectedColor : _keyColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(
            color: highlighted ? _selectedColor : _keyBorderColor,
            width: 0.5,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: _combinedKeyMode ? () => _toggleModifier(keyCode) : null,
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _keyCap(String label,
      {required String keyCode, bool repeat = false}) {
    return _KeyboardKeyCap(
      label: label,
      repeat: repeat,
      hasModifiers: () =>
          _combinedKeyMode ||
          _latchedModifiers.isNotEmpty ||
          _heldModifierPointers.isNotEmpty,
      onTap: () => _sendKey(keyCode),
      onModifiedTap: () => _sendCombinedKey(keyCode),
      onRepeatStart: _startKeyRepeat,
      onRepeatEnd: _stopKeyRepeat,
    );
  }

  void _startKeyRepeat(VoidCallback action) {
    _keyRepeatTimer?.cancel();
    action();
    _keyRepeatTimer =
        Timer.periodic(const Duration(milliseconds: 75), (_) => action());
  }

  void _stopKeyRepeat() {
    _keyRepeatTimer?.cancel();
    _keyRepeatTimer = null;
  }

  void _toggleModifier(String key) {
    if (!_combinedKeyMode) {
      _sendKey(key);
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      switch (key) {
        case 'VK_CONTROL':
          widget.inputModel.ctrl = !widget.inputModel.ctrl;
          break;
        case 'VK_SHIFT':
          widget.inputModel.shift = !widget.inputModel.shift;
          break;
        case 'VK_MENU':
          widget.inputModel.alt = !widget.inputModel.alt;
          break;
        case 'Meta':
          widget.inputModel.command = !widget.inputModel.command;
          break;
      }
    });
  }

  void _setCombinedKeyMode(bool? value) {
    final next = value ?? false;
    _clearModifierState(clearCombined: !next);
    setState(() {
      _combinedKeyMode = next;
    });
  }

  void _sendKey(String key) {
    if (_combinedKeyMode ||
        _latchedModifiers.isNotEmpty ||
        _heldModifierPointers.isNotEmpty) {
      _sendCombinedKey(key);
      return;
    }
    _sendLegacyKey(key);
  }

  void _sendLegacyKey(String key) {
    HapticFeedback.selectionClick();
    widget.inputModel.inputKey(key);
  }

  void _sendCombinedKey(String key) {
    final model = widget.inputModel;
    final latched = _latchedModifiers.toList();
    final held = _heldModifierPointers.keys.toList();
    final combined = <String>[
      if (_combinedKeyMode && model.ctrl) 'VK_CONTROL',
      if (_combinedKeyMode && model.shift) 'VK_SHIFT',
      if (_combinedKeyMode && model.alt) 'VK_MENU',
      if (_combinedKeyMode && model.command) 'Meta',
    ];
    final active = <String>{...latched, ...held, ...combined};
    if (active.isEmpty) {
      _sendLegacyKey(key);
      return;
    }
    HapticFeedback.selectionClick();
    if (model.usesLegacyInputKey) {
      _sendLegacyCombinedKey(key, active, latched);
      return;
    }
    for (final modifier in active) {
      if (_physicallyDownModifiers.add(modifier)) {
        _sendPhysicalKey(modifier, down: true);
      }
    }
    final usbHid = _usbHidByKey[key];
    if (usbHid != null) {
      model.newKeyboardMode('', usbHid & 0xFFFF, true, false);
      model.newKeyboardMode('', usbHid & 0xFFFF, false, false);
    }
    for (final modifier in active) {
      if (held.contains(modifier)) {
        _heldModifiersUsedByKey.add(modifier);
      } else if (_physicallyDownModifiers.remove(modifier)) {
        _sendPhysicalKey(modifier, down: false);
      }
    }
    if (latched.isNotEmpty) {
      setState(() {
        _latchedModifiers.removeAll(latched);
      });
    }
  }

  /// Legacy/unknown effective mode: send the main key once through `inputKey`
  /// with the active modifier flags attached. No separate HID modifier key
  /// down/up is sent, so there is nothing left pressed after a mode switch.
  void _sendLegacyCombinedKey(
      String key, Set<String> active, List<String> latched) {
    final model = widget.inputModel;
    final saved = (model.ctrl, model.shift, model.alt, model.command);
    model.ctrl = active.contains('VK_CONTROL');
    model.shift = active.contains('VK_SHIFT');
    model.alt = active.contains('VK_MENU');
    model.command = active.contains('Meta');
    try {
      model.inputKey(key);
    } finally {
      model.ctrl = saved.$1;
      model.shift = saved.$2;
      model.alt = saved.$3;
      model.command = saved.$4;
    }
    if (latched.isNotEmpty) {
      setState(() {
        _latchedModifiers.removeAll(latched);
      });
    }
  }

  void _sendShortcutKey(String key) {
    HapticFeedback.selectionClick();
    final model = widget.inputModel;
    final saved = (model.ctrl, model.shift, model.alt, model.command);
    model.ctrl = false;
    model.shift = false;
    model.alt = false;
    model.command = false;
    try {
      model.inputKey(key);
    } finally {
      model.ctrl = saved.$1;
      model.shift = saved.$2;
      model.alt = saved.$3;
      model.command = saved.$4;
    }
  }

  void _sendChord(String key,
      {bool ctrl = false, bool alt = false, bool command = false}) {
    HapticFeedback.selectionClick();
    final model = widget.inputModel;
    final saved = (model.ctrl, model.shift, model.alt, model.command);
    model.ctrl = ctrl;
    model.shift = false;
    model.alt = alt;
    model.command = command;
    try {
      model.inputKey(key);
    } finally {
      model.ctrl = saved.$1;
      model.shift = saved.$2;
      model.alt = saved.$3;
      model.command = saved.$4;
    }
  }
}

class _KeyboardKeyCap extends StatefulWidget {
  const _KeyboardKeyCap({
    required this.label,
    required this.repeat,
    required this.hasModifiers,
    required this.onTap,
    required this.onModifiedTap,
    required this.onRepeatStart,
    required this.onRepeatEnd,
  });

  final String label;
  final bool repeat;
  final bool Function() hasModifiers;
  final VoidCallback onTap;
  final VoidCallback onModifiedTap;
  final void Function(VoidCallback action) onRepeatStart;
  final VoidCallback onRepeatEnd;

  @override
  State<_KeyboardKeyCap> createState() => _KeyboardKeyCapState();
}

class _KeyboardKeyCapState extends State<_KeyboardKeyCap> {
  void _triggerKey() {
    if (widget.hasModifiers()) {
      widget.onModifiedTap();
    } else {
      widget.onTap();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerUp: widget.repeat ? (_) => widget.onRepeatEnd() : null,
      onPointerCancel: widget.repeat ? (_) => widget.onRepeatEnd() : null,
      child: Material(
        color: RemoteKeyboardPanelState._keyColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(
            color: RemoteKeyboardPanelState._keyBorderColor,
            width: 0.5,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: _triggerKey,
          onLongPress:
              widget.repeat ? () => widget.onRepeatStart(_triggerKey) : null,
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                widget.label,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RemoteShortcut {
  const _RemoteShortcut(this.label, this.description, this.onPressed);

  final String label;
  final String description;
  final VoidCallback onPressed;
}

class _KeyboardKey {
  const _KeyboardKey(this.label, this.key,
      {this.flex = 1, this.repeat = false});

  final String label;
  final String key;
  final int flex;
  final bool repeat;
}
