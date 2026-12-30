import 'dart:async';
import 'dart:io' as io;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse_widgets.dart';
import 'package:flutter_hbb/mobile/widgets/gesture_help.dart';
import 'package:flutter_hbb/mobile/widgets/ios_data_usage.dart';
import 'package:flutter_hbb/mobile/widgets/ios_files_transfer_sheet.dart';
import 'package:flutter_hbb/mobile/widgets/ios_host_groups.dart';
import 'package:flutter_hbb/mobile/widgets/ios_uu_overlays.dart';
import 'package:flutter_hbb/mobile/widgets/ios_wallpaper_cache.dart';
import 'package:flutter_hbb/mobile/widgets/remote_keyboard_panel.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_keyboard_visibility/flutter_keyboard_visibility.dart';
import 'package:flutter_svg/svg.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';

import '../../common.dart';
import '../../common/widgets/overlay.dart';
import '../../common/widgets/dialog.dart';
import '../../common/widgets/remote_input.dart';
import '../../models/file_model.dart';
import '../../models/input_model.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../utils/image.dart';
import '../widgets/dialog.dart';
import '../widgets/custom_scale_widget.dart';

final initText = '1' * 1024;

// Workaround for Android (default input method, Microsoft SwiftKey keyboard) when using physical keyboard.
// When connecting a physical keyboard, `KeyEvent.physicalKey.usbHidUsage` are wrong is using Microsoft SwiftKey keyboard.
// https://github.com/flutter/flutter/issues/159384
// https://github.com/flutter/flutter/issues/159383
void _disableAndroidSoftKeyboard({bool? isKeyboardVisible}) {
  if (isAndroid) {
    if (isKeyboardVisible != true) {
      // `enable_soft_keyboard` will be set to `true` when clicking the keyboard icon, in `openKeyboard()`.
      gFFI.invokeMethod("enable_soft_keyboard", false);
    }
  }
}

class _IosPipFrame {
  const _IosPipFrame({
    required this.width,
    required this.height,
    required this.rgba,
  });

  final int width;
  final int height;
  final Uint8List rgba;
}

class RemotePage extends StatefulWidget {
  RemotePage(
      {Key? key,
      required this.id,
      this.password,
      this.isSharedPassword,
      this.forceRelay})
      : super(key: key);

  final String id;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;

  @override
  State<RemotePage> createState() => _RemotePageState(id);
}

class _RemotePageState extends State<RemotePage> with WidgetsBindingObserver {
  Timer? _timer;
  bool _showBar = !isWebDesktop;
  bool _showGestureHelp = false;
  String _value = '';
  Orientation? _currentOrientation;
  final _uniqueKey = UniqueKey();
  Timer? _iosKeyboardWorkaroundTimer;
  int _focusEpoch = 0;
  Timer? _keyboardMeasurement;
  Timer? _rotationTimer;

  final _blockableOverlayState = BlockableOverlayState();

  final keyboardVisibilityController = KeyboardVisibilityController();
  late final StreamSubscription<bool> keyboardSubscription;
  final FocusNode _mobileFocusNode = FocusNode();
  final FocusNode _physicalFocusNode = FocusNode();
  var _showEdit = false; // use soft keyboard
  bool _showKeyboardPanel = false;
  RemoteKeyboardTab _keyboardTab = RemoteKeyboardTab.inputMethod;
  RemoteKeyboardTab _lastKeyboardTab = RemoteKeyboardTab.inputMethod;
  bool _iosQuickBarCollapsed = true;
  Timer? _iosQuickBarAutoCollapseTimer;
  bool _iosDirectAsciiInput = true;
  bool _iosShowStatusHud = true;
  bool _iosCellularAutoLimit = true;
  bool _iosOnCellular = false;
  bool _iosCellularThrottleApplied = false;
  String _iosNetworkLabel = '';
  String? _iosSavedImageQuality;
  List<int>? _iosSavedCustomImageQuality;
  int? _iosSavedCustomFps;
  String _iosCellularTargetQuality = 'low';
  int _iosCellularTargetFps = 30;
  String? _iosAppliedThrottleQuality;
  int? _iosAppliedThrottleFps;
  int? _iosDisplayBitrateMbps;
  int? _iosDisplayFps;
  int _iosLastReconnectEpoch = 0;
  final GlobalKey<RemoteKeyboardPanelState> _iosKeyboardPanelKey =
      GlobalKey<RemoteKeyboardPanelState>();
  static const _iosCellularQualityOption = 'ios-cellular-auto-quality';
  static const _iosCellularFpsOption = 'ios-cellular-auto-fps';
  static const _iosBitratePresetsMbps = <int>[2, 4, 8, 12, 20, 30];
  static const _iosFpsPresets = <int>[30, 45, 60];
  static const _iosCellularFpsPresets = <int>[15, 30, 45, 60];
  Future<void> _iosCellularThrottleQueue = Future.value();
  bool _iosCellularRestoreStarted = false;
  bool _iosDisposed = false;
  int _iosNetworkStateEpoch = 0;
  int _galleryPasteEpoch = 0;
  double? _lastPortraitKeyboardHeight;
  double? _lastLandscapeKeyboardHeight;
  static const MethodChannel _iosNetworkChannel =
      MethodChannel('rustdesk/ios_network');
  static const MethodChannel _iosPipChannel =
      MethodChannel('rustdesk/ios_pip');
  static const MethodChannel _iosFilesChannel =
      MethodChannel('rustdesk/ios_files');
  static const Duration _iosPipFrameInterval =
      Duration(milliseconds: 125);
  static const double _iosInputSensitivityMin = 0.5;
  static const double _iosInputSensitivityMax = 3.0;
  static const int _iosInputSensitivityDivisions = 25;
  static const String _iosSensitivityScopePrefix =
      'ios-input-sensitivity-scope-';
  static const String _iosScrollSensitivityGlobalKey =
      'ios-scroll-sensitivity-global';
  static const String _iosScrollSensitivityPrefix =
      'ios-scroll-sensitivity-';
  static const String _iosCursorSensitivityGlobalKey =
      'ios-cursor-sensitivity-global';
  static const String _iosCursorSensitivityPrefix =
      'ios-cursor-sensitivity-';
  bool _iosPipSupported = false;
  bool _iosPipActive = false;
  bool _iosWallpaperSyncTried = false;
  Timer? _iosPipFrameTimer;
  Timer? _iosTelemetryTimer;
  bool _iosPipFrameBusy = false;
  ui.Image? _iosPipLastImage;
  bool _iosSensitivityPerConnection = false;
  double _iosScrollSensitivity = 1.0;
  double _iosCursorSensitivity = 1.0;
  bool _iosHostChannelRecorded = false;

  Worker? _waylandKeyboardGateWorker;
  bool _waylandKeyboardGateInitialized = false;

  InputModel get inputModel => gFFI.inputModel;
  SessionID get sessionId => gFFI.sessionId;
  // The controlled peer's platform does not limit this local iOS panel.
  bool get _supportsRemoteKeyboardPanel => isIOS;
  bool get _useIosUuOverlay => isIOS;

  final TextEditingController _textController =
      TextEditingController(text: initText);

  _RemotePageState(String id) {
    initSharedStates(id);
    gFFI.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;
    gFFI.dialogManager.loadMobileActionsOverlayVisible();
  }

  @override
  void initState() {
    super.initState();
    gFFI.ffiModel.updateEventListener(sessionId, widget.id);
    gFFI.start(
      widget.id,
      password: widget.password,
      isSharedPassword: widget.isSharedPassword,
      forceRelay: widget.forceRelay,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      gFFI.dialogManager.showLoading(translate('Connecting...'),
          onCancel: closeConnection, tag: '$sessionId-connecting');
    });
    WakelockManager.enable(_uniqueKey);
    _physicalFocusNode.requestFocus();
    gFFI.inputModel.listenToMouse(true);
    gFFI.qualityMonitorModel.checkShowQualityMonitor(sessionId);
    keyboardSubscription =
        keyboardVisibilityController.onChange.listen(onSoftKeyboardChanged);
    gFFI.chatModel
        .changeCurrentKey(MessageKey(widget.id, ChatModel.clientModeID));
    _blockableOverlayState.applyFfi(gFFI);
    gFFI.imageModel.addCallbackOnFirstImage((String peerId) {
      gFFI.recordingModel
          .updateStatus(bind.sessionGetIsRecording(sessionId: gFFI.sessionId));
      if (gFFI.recordingModel.start) {
        showToast(translate('Automatically record outgoing sessions'));
      }
      _disableAndroidSoftKeyboard(
          isKeyboardVisible: keyboardVisibilityController.isVisible);
    });
    WidgetsBinding.instance.addObserver(this);

    inputModel.keyboardInputAllowed = true;

    // Wayland sessions may use clipboard-based text input on the controlled side.
    // Require explicit user confirmation before allowing soft-keyboard and
    // clipboard-assisted text input. Physical keyboard events are not gated here.
    _waylandKeyboardGateWorker = ever(gFFI.ffiModel.pi.isSet, (bool isSet) {
      if (isSet) {
        _initWaylandKeyboardGateIfNeeded();
        _scheduleIosCellularThrottleUpdate();
      }
    });
    if (gFFI.ffiModel.pi.isSet.value) {
      _initWaylandKeyboardGateIfNeeded();
    }
    if (isIOS) {
      _loadIosCellularThrottleSettings();
      _loadIosInputSensitivitySettings();
      _iosLastReconnectEpoch = gFFI.ffiModel.iosReconnectEpoch;
      gFFI.ffiModel.addListener(_onIosFfiModelChanged);
      _initIosNetworkMonitor();
      _iosPipChannel.setMethodCallHandler(_handleIosPipCall);
      unawaited(_initIosPip());
      IosDataUsageStore.instance.startSession();
      gFFI.qualityMonitorModel.onRxBytes = (bytes) {
        if (!mounted || _iosDisposed || gFFI.closed) return;
        IosDataUsageStore.instance.recordExactBytes(
          peerId: widget.id,
          bytes: bytes,
          isCellular: _iosOnCellular,
        );
      };
      _iosTelemetryTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted || _iosDisposed || gFFI.closed) return;
        final qmData = gFFI.qualityMonitorModel.data;
        final delayStr = qmData.delay;
        final delayMs = delayStr == null ? null : int.tryParse(delayStr.trim());
        if (delayMs != null && delayMs > 0) {
          unawaited(IosHostGroups.instance.recordRealDelay(widget.id, delayMs));
        }
        _maybeSyncLinuxWallpaper();
      });
    }
  }

  void _maybeSyncLinuxWallpaper() {
    if (_iosWallpaperSyncTried || !isIOS || gFFI.closed) return;
    if (!gFFI.ffiModel.isPeerLinux) return;
    final group = IosHostGroups.instance.groupForPeer(widget.id);
    final keys = <String>[
      if (group != null) group.id,
      if (group != null) ...group.channels.map((c) => c.peerId),
      widget.id,
      gFFI.ffiModel.pi.hostname,
    ];
    if (IosWallpaperCache.instance.fileForKeys(keys) != null) {
      _iosWallpaperSyncTried = true;
      return;
    }
    _iosWallpaperSyncTried = true;
    unawaited(() async {
      final jobId = JobController.jobID.next();
      final tmpDir = io.Directory(
          '${io.Directory.systemTemp.path}/rustdesk_wp_$jobId');
      final dest = '${tmpDir.path}/wallpaper_b.jpg';
      try {
        tmpDir.createSync(recursive: true);
        final remoteEntry = Entry()
          ..name = 'wallpaper_b.jpg'
          ..path = '/usr/share/backgrounds/bing/wallpaper_b.jpg'
          ..entryType = 4;
        final trackedId =
            gFFI.fileModel.jobController.addTransferJob(remoteEntry, true);
        await bind.sessionSendFiles(
          sessionId: sessionId,
          actId: trackedId,
          path: remoteEntry.path,
          to: dest,
          fileNum: 0,
          includeHidden: false,
          isRemote: true,
          isDir: false,
        );
        // Poll the actual transfer job instead of guessing with a fixed sleep.
        var done = false;
        for (var i = 0; i < 60; i++) {
          if (gFFI.closed || _iosDisposed) return;
          await Future.delayed(const Duration(milliseconds: 500));
          final idx = gFFI.fileModel.jobController.getJob(trackedId);
          if (idx == -1) continue;
          final state = gFFI.fileModel.jobController.jobTable[idx].state;
          if (state == JobState.done) {
            done = true;
            break;
          }
          if (state == JobState.error) {
            return;
          }
        }
        if (!done || gFFI.closed || _iosDisposed) return;
        // Do not overwrite if user selected a custom wallpaper meanwhile.
        if (IosWallpaperCache.instance.fileForKeys(keys) != null) return;
        final file = io.File(dest);
        if (file.existsSync() && file.lengthSync() > 0) {
          await IosWallpaperCache.instance.saveCustomFile(
            keys: keys,
            sourceFile: file,
          );
        }
      } catch (e) {
        debugPrint('Sync Linux wallpaper skipped: $e');
      } finally {
        try {
          if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    }());
  }

  void _loadIosCellularThrottleSettings() {
    final quality = bind.mainGetLocalOption(key: _iosCellularQualityOption);
    if (quality == 'low' ||
        quality == '2' ||
        quality == '4' ||
        quality == '8') {
      _iosCellularTargetQuality = quality;
    }
    final fps =
        int.tryParse(bind.mainGetLocalOption(key: _iosCellularFpsOption));
    if (fps != null && _iosCellularFpsPresets.contains(fps)) {
      _iosCellularTargetFps = fps;
    }
  }

  double _readIosSensitivity(String key, double fallback) {
    final value = double.tryParse(bind.mainGetLocalOption(key: key));
    if (value == null || !value.isFinite) return fallback;
    return value
        .clamp(_iosInputSensitivityMin, _iosInputSensitivityMax)
        .toDouble();
  }

  double _readIosSensitivityForScope(
    String globalKey,
    String connectionPrefix,
    double fallback,
  ) {
    final global = _readIosSensitivity(globalKey, fallback);
    if (!_iosSensitivityPerConnection) return global;
    return _readIosSensitivity(
        '$connectionPrefix${widget.id}', global);
  }

  void _loadIosInputSensitivitySettings() {
    _iosSensitivityPerConnection = bind.mainGetLocalOption(
            key: '$_iosSensitivityScopePrefix${widget.id}') ==
        'connection';
    _iosScrollSensitivity = _readIosSensitivityForScope(
        _iosScrollSensitivityGlobalKey,
        _iosScrollSensitivityPrefix,
        1.0);
    _iosCursorSensitivity = _readIosSensitivityForScope(
        _iosCursorSensitivityGlobalKey,
        _iosCursorSensitivityPrefix,
        1.0);
    _applyIosInputSensitivity();
  }

  void _applyIosInputSensitivity() {
    IosRemoteInputSensitivity.update(
      scroll: _iosScrollSensitivity,
      cursor: _iosCursorSensitivity,
    );
  }

  void _setIosSensitivityScope(
      bool perConnection, StateSetter setSheetState) {
    if (_iosSensitivityPerConnection == perConnection) return;
    HapticFeedback.selectionClick();
    setState(() {
      _iosSensitivityPerConnection = perConnection;
      _iosScrollSensitivity = _readIosSensitivityForScope(
          _iosScrollSensitivityGlobalKey,
          _iosScrollSensitivityPrefix,
          1.0);
      _iosCursorSensitivity = _readIosSensitivityForScope(
          _iosCursorSensitivityGlobalKey,
          _iosCursorSensitivityPrefix,
          1.0);
    });
    bind.mainSetLocalOption(
      key: '$_iosSensitivityScopePrefix${widget.id}',
      value: perConnection ? 'connection' : 'global',
    );
    _applyIosInputSensitivity();
    setSheetState(() {});
  }

  void _setIosScrollSensitivity(
      double value, StateSetter setSheetState) {
    final next = value
        .clamp(_iosInputSensitivityMin, _iosInputSensitivityMax)
        .toDouble();
    if ((next - _iosScrollSensitivity).abs() < 0.001) return;
    setState(() => _iosScrollSensitivity = next);
    bind.mainSetLocalOption(
      key: _iosSensitivityPerConnection
          ? '$_iosScrollSensitivityPrefix${widget.id}'
          : _iosScrollSensitivityGlobalKey,
      value: next.toStringAsFixed(1),
    );
    _applyIosInputSensitivity();
    setSheetState(() {});
  }

  void _setIosCursorSensitivity(
      double value, StateSetter setSheetState) {
    final next = value
        .clamp(_iosInputSensitivityMin, _iosInputSensitivityMax)
        .toDouble();
    if ((next - _iosCursorSensitivity).abs() < 0.001) return;
    setState(() => _iosCursorSensitivity = next);
    bind.mainSetLocalOption(
      key: _iosSensitivityPerConnection
          ? '$_iosCursorSensitivityPrefix${widget.id}'
          : _iosCursorSensitivityGlobalKey,
      value: next.toStringAsFixed(1),
    );
    _applyIosInputSensitivity();
    setSheetState(() {});
  }

  void _resetIosInputSensitivity(StateSetter setSheetState) {
    HapticFeedback.selectionClick();
    setState(() {
      _iosScrollSensitivity = 1.0;
      _iosCursorSensitivity = 1.0;
    });
    bind.mainSetLocalOption(
      key: _iosSensitivityPerConnection
          ? '$_iosScrollSensitivityPrefix${widget.id}'
          : _iosScrollSensitivityGlobalKey,
      value: '1.0',
    );
    bind.mainSetLocalOption(
      key: _iosSensitivityPerConnection
          ? '$_iosCursorSensitivityPrefix${widget.id}'
          : _iosCursorSensitivityGlobalKey,
      value: '1.0',
    );
    _applyIosInputSensitivity();
    setSheetState(() {});
  }

  Future<void> _initIosPip() async {
    try {
      final supported =
          await _iosPipChannel.invokeMethod<bool>('isSupported') ?? false;
      if (_iosDisposed || !mounted) return;
      _iosPipSupported = supported;
      if (supported) {
        final active =
            await _iosPipChannel.invokeMethod<bool>('isActive') ?? false;
        if (_iosDisposed || !mounted) return;
        if (active) {
          _setIosPipActive(true);
        }
      }
      if (mounted) setState(() {});
    } catch (e) {
      debugPrint('Failed to initialize iOS PiP: $e');
    }
  }

  Future<void> _handleIosPipCall(MethodCall call) async {
    if (call.method != 'onPipStateChanged' || _iosDisposed) return;
    final arguments = call.arguments;
    if (arguments is Map && arguments['active'] is bool) {
      _setIosPipActive(arguments['active'] as bool);
    }
  }

  void _setIosPipActive(bool active) {
    _iosPipActive = active;
    gFFI.ffiModel.isIosPipActive = active;
    _iosPipFrameTimer?.cancel();
    _iosPipFrameTimer = null;
    if (active) {
      _iosPipFrameTimer = Timer.periodic(_iosPipFrameInterval, (_) {
        unawaited(_pushIosPipFrame());
      });
    } else {
      _iosPipLastImage = null;
    }
    if (mounted) setState(() {});
  }

  Future<void> _toggleIosPip() async {
    if (!_iosPipSupported) return;
    HapticFeedback.selectionClick();
    if (_iosPipActive) {
      await _stopIosPip();
      return;
    }
    final image = gFFI.imageModel.image;
    final width = image?.width ?? 1280;
    final height = image?.height ?? 720;
    try {
      final started = await _iosPipChannel.invokeMethod<bool>(
            'start',
            {'width': width, 'height': height},
          ) ??
          false;
      if (_iosDisposed || !mounted) {
        if (started) {
          await _sendIosPipStop();
        }
        return;
      }
      _setIosPipActive(started);
    } catch (e) {
      debugPrint('Failed to start iOS PiP: $e');
      _setIosPipActive(false);
    }
  }

  Future<void> _stopIosPip() async {
    _setIosPipActive(false);
    await _sendIosPipStop();
  }

  Future<void> _sendIosPipStop() async {
    try {
      await _iosPipChannel.invokeMethod<bool>('stop');
    } catch (e) {
      debugPrint('Failed to stop iOS PiP: $e');
    }
  }

  Future<void> _pushIosPipFrame() async {
    if (!_iosPipActive || _iosPipFrameBusy) return;
    final image = gFFI.imageModel.image;
    if (image == null || identical(image, _iosPipLastImage)) return;
    _iosPipFrameBusy = true;
    try {
      final frame = await _captureIosPipFrame(image);
      if (frame == null || !_iosPipActive) return;
      final pushed = await _iosPipChannel.invokeMethod<bool>(
            'pushFrame',
            {
              'rgba': frame.rgba,
              'width': frame.width,
              'height': frame.height,
            },
          ) ??
          false;
      if (pushed) {
        _iosPipLastImage = image;
      } else {
        debugPrint('Failed to enqueue iOS PiP frame');
      }
    } catch (e) {
      debugPrint('Failed to push iOS PiP frame: $e');
    } finally {
      _iosPipFrameBusy = false;
    }
  }

  Future<_IosPipFrame?> _captureIosPipFrame(ui.Image image) async {
    const maxWidth = 640;
    if (image.width <= maxWidth) {
      final data = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba);
      if (data == null) return null;
      return _IosPipFrame(
        width: image.width,
        height: image.height,
        rgba: data.buffer.asUint8List(
            data.offsetInBytes, data.lengthInBytes),
      );
    }
    final width = maxWidth;
    final height = math.max(1, (image.height * width / image.width).round());
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(
          0, 0, image.width.toDouble(), image.height.toDouble()),
      Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      Paint()..filterQuality = FilterQuality.medium,
    );
    final picture = recorder.endRecording();
    ui.Image? scaled;
    try {
      scaled = await picture.toImage(width, height);
      final data = await scaled.toByteData(
          format: ui.ImageByteFormat.rawRgba);
      if (data == null) return null;
      return _IosPipFrame(
        width: width,
        height: height,
        rgba: Uint8List.fromList(
            data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes)),
      );
    } finally {
      scaled?.dispose();
      picture.dispose();
    }
  }

  void _resetIosKeyboardModifiers() {
    _iosKeyboardPanelKey.currentState?.resetModifiers();
  }

  void _onIosFfiModelChanged() {
    _maybeResetIosKeyboardOnReconnect();
    _recordIosHostChannel();
  }

  void _recordIosHostChannel() {
    if (!isIOS || _iosHostChannelRecorded) return;
    final peerInfo = gFFI.ffiModel.pi;
    if (!peerInfo.isSet.value || peerInfo.hostname.trim().isEmpty) return;
    _iosHostChannelRecorded = true;
    unawaited(IosHostGroups.instance.recordConnectedHost(
      peerId: widget.id,
      hostname: peerInfo.hostname,
    ));
  }

  void _maybeResetIosKeyboardOnReconnect({bool defer = false}) {
    if (!isIOS) return;
    final epoch = gFFI.ffiModel.iosReconnectEpoch;
    if (epoch == _iosLastReconnectEpoch) return;
    _iosLastReconnectEpoch = epoch;
    if (defer) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _resetIosKeyboardModifiers();
        }
      });
    } else {
      _resetIosKeyboardModifiers();
    }
  }

  Future<void> _initIosNetworkMonitor() async {
    _iosNetworkChannel.setMethodCallHandler((call) async {
      if (_iosDisposed) return;
      if (call.method == 'onNetworkChanged') {
        final args = call.arguments;
        final cellular = args is Map && args['isCellular'] == true;
        final label = args is Map && args['networkType'] is String
            ? args['networkType'] as String
            : (cellular ? 'Cellular' : '');
        _iosNetworkStateEpoch++;
        final changed = _iosOnCellular != cellular || _iosNetworkLabel != label;
        _iosOnCellular = cellular;
        _iosNetworkLabel = label;
        if (changed) {
          if (mounted) setState(() {});
          _scheduleIosCellularThrottleUpdate();
        }
      }
    });
    final epoch = _iosNetworkStateEpoch;
    try {
      final result = await _iosNetworkChannel.invokeMethod<bool>('isCellular');
      final label =
          await _iosNetworkChannel.invokeMethod<String>('networkType');
      if (_iosDisposed || epoch != _iosNetworkStateEpoch) return;
      _iosOnCellular = result == true;
      _iosNetworkLabel = label ?? (_iosOnCellular ? 'Cellular' : '');
      if (mounted) setState(() {});
      _scheduleIosCellularThrottleUpdate();
    } catch (_) {}
  }

  void _scheduleIosCellularThrottleUpdate() {
    if (_iosDisposed || _iosCellularRestoreStarted) return;
    _iosCellularThrottleQueue = _iosCellularThrottleQueue
        .then((_) => _applyIosCellularThrottleIfNeeded())
        .catchError((_) {});
  }

  Future<int> _getIosInitialCustomFps() async {
    try {
      final fpsOption =
          await bind.sessionGetOption(sessionId: sessionId, arg: 'custom-fps');
      final fps = fpsOption == null ? null : int.tryParse(fpsOption);
      if (fps == null || fps < kMinFps || fps > kMaxFps) {
        return kDefaultFps.toInt();
      }
      return fps;
    } catch (_) {
      return kDefaultFps.toInt();
    }
  }

  static const _iosResolutionPresets = <(int, int, int)>[
    (640, 480, 400),
    (800, 600, 500),
    (1024, 768, 800),
    (1280, 720, 1000),
    (1366, 768, 1100),
    (1440, 900, 1300),
    (1600, 900, 1500),
    (1920, 1080, 2073),
    (2048, 1080, 2200),
    (2560, 1440, 3000),
    (3440, 1440, 4000),
    (3840, 2160, 5000),
    (7680, 4320, 12000),
  ];

  (int, int) _iosRemoteDisplaySize() {
    final pi = gFFI.ffiModel.pi;
    final displays = pi.getCurDisplays();
    final display = displays.isNotEmpty
        ? displays.reduce(
            (a, b) => a.width * a.height >= b.width * b.height ? a : b)
        : pi.tryGetDisplay();
    final width = display?.width ?? 0;
    final height = display?.height ?? 0;
    if (width > 0 && height > 0) return (width, height);
    return (1920, 1080);
  }

  int _iosBaseBitrateKbps(int width, int height) {
    final pixels = width * height;
    var bestPixels = 1920 * 1080;
    var bestBitrate = 2073;
    var bestDistance = (bestPixels - pixels).abs();
    for (final (w, h, bitrate) in _iosResolutionPresets) {
      final presetPixels = w * h;
      final distance = (presetPixels - pixels).abs();
      if (distance < bestDistance) {
        bestDistance = distance;
        bestPixels = presetPixels;
        bestBitrate = bitrate;
      }
    }
    return (bestBitrate * (pixels / bestPixels)).round();
  }

  int? _iosBitratePercentForMbps(int mbps, int width, int height) {
    final base = _iosBaseBitrateKbps(width, height);
    if (base <= 0) return null;
    final percent = (mbps * 1000 * 50 / base).round();
    return percent.clamp(10, 2000).toInt();
  }

  int? _iosBitratePresetForPercent(int percent, int width, int height) {
    for (final mbps in _iosBitratePresetsMbps) {
      if (_iosBitratePercentForMbps(mbps, width, height) == percent) {
        return mbps;
      }
    }
    return null;
  }

  Future<void> _refreshIosDisplayPresets() async {
    try {
      final quality =
          await bind.sessionGetImageQuality(sessionId: sessionId);
      final custom =
          await bind.sessionGetCustomImageQuality(sessionId: sessionId);
      final fpsOption =
          await bind.sessionGetOption(sessionId: sessionId, arg: 'custom-fps');
      final size = _iosRemoteDisplaySize();
      int? bitrateMbps;
      if (quality == 'custom' && custom != null && custom.isNotEmpty) {
        bitrateMbps =
            _iosBitratePresetForPercent(custom[0], size.$1, size.$2);
      }
      final fps = fpsOption == null ? null : int.tryParse(fpsOption);
      if (!mounted) return;
      setState(() {
        _iosDisplayBitrateMbps = bitrateMbps;
        _iosDisplayFps = fps;
      });
    } catch (_) {}
  }

  Future<void> _selectIosBitratePreset(
      int mbps, StateSetter setSheetState, BuildContext sheetContext) async {
    if (_iosDisplayBitrateMbps == mbps) return;
    final size = _iosRemoteDisplaySize();
    final percent = _iosBitratePercentForMbps(mbps, size.$1, size.$2);
    if (percent == null) return;
    try {
      await bind.sessionSetCustomImageQuality(
          sessionId: sessionId, value: percent);
      if (!mounted || !sheetContext.mounted) return;
      setState(() => _iosDisplayBitrateMbps = mbps);
      setSheetState(() {});
    } catch (_) {}
  }

  Future<void> _selectIosFpsPreset(
      int fps, StateSetter setSheetState, BuildContext sheetContext) async {
    if (_iosDisplayFps == fps) return;
    try {
      await bind.sessionSetCustomFps(sessionId: sessionId, fps: fps);
      if (!mounted || !sheetContext.mounted) return;
      setState(() => _iosDisplayFps = fps);
      setSheetState(() {});
    } catch (_) {}
  }

  Future<void> _restoreIosCellularThrottle(SessionID targetSessionId) async {
    if (!isIOS || !_iosCellularThrottleApplied) return;
    _iosAppliedThrottleQuality = null;
    _iosAppliedThrottleFps = null;
    final restoreQuality = _iosSavedImageQuality;
    final restoreCustomQuality = _iosSavedCustomImageQuality;
    final restoreFps = _iosSavedCustomFps;
    if (restoreQuality == 'custom' &&
        restoreCustomQuality != null &&
        restoreCustomQuality.isNotEmpty) {
      try {
        await bind.sessionSetCustomImageQuality(
            sessionId: targetSessionId, value: restoreCustomQuality[0]);
        _iosSavedImageQuality = null;
        _iosSavedCustomImageQuality = null;
      } catch (_) {}
    } else if (restoreQuality != null && restoreQuality.isNotEmpty) {
      try {
        await bind.sessionSetImageQuality(
            sessionId: targetSessionId, value: restoreQuality);
        _iosSavedImageQuality = null;
        _iosSavedCustomImageQuality = null;
      } catch (_) {}
    } else {
      _iosSavedImageQuality = null;
      _iosSavedCustomImageQuality = null;
    }
    if (restoreFps != null) {
      try {
        await bind.sessionSetCustomFps(
            sessionId: targetSessionId, fps: restoreFps);
        _iosSavedCustomFps = null;
      } catch (_) {}
    }
    if (_iosSavedImageQuality == null &&
        _iosSavedCustomImageQuality == null &&
        _iosSavedCustomFps == null) {
      _iosCellularThrottleApplied = false;
      _iosAppliedThrottleQuality = null;
      _iosAppliedThrottleFps = null;
    }
  }

  Future<void> _restoreIosCellularThrottleOnClose(
      SessionID targetSessionId) {
    if (_iosCellularRestoreStarted) return _iosCellularThrottleQueue;
    _iosCellularRestoreStarted = true;
    _iosCellularThrottleQueue = _iosCellularThrottleQueue.then((_) async {
      if (_iosCellularThrottleApplied) {
        await _restoreIosCellularThrottle(targetSessionId);
      }
    }).catchError((_) {});
    return _iosCellularThrottleQueue;
  }

  Future<void> _disconnect() async {
    final closingSessionId = sessionId;
    try {
      if (isIOS) {
        await _stopIosPip();
      }
      await _restoreIosCellularThrottleOnClose(closingSessionId);
    } finally {
      closeConnection();
    }
  }

  Future<void> _applyIosCellularThrottleIfNeeded() async {
    if (_iosDisposed ||
        _iosCellularRestoreStarted ||
        !isIOS ||
        !gFFI.ffiModel.pi.isSet.value) {
      return;
    }
    if (_iosCellularAutoLimit && _iosOnCellular) {
      if (!_iosCellularThrottleApplied) {
        try {
          _iosSavedImageQuality ??=
              await bind.sessionGetImageQuality(sessionId: sessionId);
          _iosSavedCustomImageQuality ??=
              await bind.sessionGetCustomImageQuality(sessionId: sessionId);
          _iosSavedCustomFps ??= await _getIosInitialCustomFps();
        } catch (_) {}
        if (_iosDisposed || _iosCellularRestoreStarted) {
          return;
        }
        if (_iosSavedImageQuality == null) return;
        _iosCellularThrottleApplied = true;
      } else if (_iosAppliedThrottleQuality == _iosCellularTargetQuality &&
          _iosAppliedThrottleFps == _iosCellularTargetFps) {
        return;
      }
      final targetQuality = _iosCellularTargetQuality;
      final targetFps = _iosCellularTargetFps;
      try {
        await _applyIosCellularThrottleTarget(
            quality: targetQuality, fps: targetFps);
        _iosAppliedThrottleQuality = targetQuality;
        _iosAppliedThrottleFps = targetFps;
      } catch (_) {
        // Keep the applied flag so a later restore or dispose can undo
        // partial changes.
      }
    } else if (_iosCellularThrottleApplied) {
      await _restoreIosCellularThrottle(sessionId);
    }
  }

  Future<void> _applyIosCellularThrottleTarget({
    required String quality,
    required int fps,
  }) async {
    if (quality == 'low') {
      await bind.sessionSetImageQuality(sessionId: sessionId, value: 'low');
    } else {
      final mbps = int.tryParse(quality);
      if (mbps != null) {
        final size = _iosRemoteDisplaySize();
        final percent = _iosBitratePercentForMbps(mbps, size.$1, size.$2);
        if (percent != null) {
          await bind.sessionSetCustomImageQuality(
              sessionId: sessionId, value: percent);
        }
      }
    }
    if (_iosDisposed || _iosCellularRestoreStarted) return;
    await bind.sessionSetCustomFps(sessionId: sessionId, fps: fps);
  }

  @override
  Future<void> dispose() async {
    WidgetsBinding.instance.removeObserver(this);
    _iosDisposed = true;
    if (isIOS) {
      _iosPipFrameTimer?.cancel();
      _iosPipFrameTimer = null;
      _iosTelemetryTimer?.cancel();
      _iosTelemetryTimer = null;
      gFFI.qualityMonitorModel.onRxBytes = null;
      unawaited(IosDataUsageStore.instance.flush());
      _iosPipActive = false;
      gFFI.ffiModel.isIosPipActive = false;
      unawaited(_sendIosPipStop());
      gFFI.ffiModel.removeListener(_onIosFfiModelChanged);
    }
    _galleryPasteEpoch++;
    _keyboardMeasurement?.cancel();
    _rotationTimer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    _iosQuickBarAutoCollapseTimer?.cancel();
    gFFI.ffiModel.cancelIosReconnectLoading(clearSuppress: true);
    if (isIOS) {
      _iosNetworkChannel.setMethodCallHandler(null);
      _iosPipChannel.setMethodCallHandler(null);
    }
    // Close the session up-front. `gFFI.close()` below only calls `sessionClose`
    // after several awaits (canvas save, image update, the `enable_soft_keyboard`
    // platform call), so if the app is backgrounded while this page is disposing,
    // dispose can be suspended before reaching it and the connection is never torn
    // down. The reconnect then re-attaches to the leaked session and is stuck on
    // "Connecting...". Dispatching it here makes teardown happen synchronously on
    // pop; the `sessionClose` in `gFFI.close()` becomes a no-op once removed.
    // Queue a best-effort restore of the saved quality/FPS without delaying
    // sessionClose, so a reused SessionID can never be closed by this page.
    final closingSessionId = sessionId;
    if (isIOS && _iosCellularThrottleApplied) {
      unawaited(_restoreIosCellularThrottleOnClose(closingSessionId));
    }
    unawaited(bind.sessionClose(sessionId: closingSessionId));
    // https://github.com/flutter/flutter/issues/64935
    super.dispose();
    gFFI.dialogManager.hideMobileActionsOverlay(store: false);
    gFFI.inputModel.listenToMouse(false);
    gFFI.imageModel.disposeImage();
    gFFI.cursorModel.disposeImages();
    await gFFI.invokeMethod("enable_soft_keyboard", true);
    _mobileFocusNode.dispose();
    _physicalFocusNode.dispose();
    clearWaylandKeyboardPromptSuppressedForConnection(sessionId.toString());
    _waylandKeyboardGateWorker?.dispose();
    inputModel.keyboardInputAllowed = true;
    await gFFI.close(closeSession: false);
    _timer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    gFFI.dialogManager.dismissAll();
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
        overlays: SystemUiOverlay.values);
    WakelockManager.disable(_uniqueKey);
    await keyboardSubscription.cancel();
    removeSharedStates(widget.id);
    // `on_voice_call_closed` should be called when the connection is ended.
    // The inner logic of `on_voice_call_closed` will check if the voice call is active.
    // Only one client is considered here for now.
    gFFI.chatModel.onVoiceCallClosed("End connection");
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (isIOS) {
      if (state == AppLifecycleState.paused ||
          state == AppLifecycleState.inactive) {
        _resetIosKeyboardModifiers();
        gFFI.ffiModel.setIosAppBackgrounded(
            true, inactive: state == AppLifecycleState.inactive);
      } else if (state == AppLifecycleState.resumed) {
        gFFI.ffiModel.onIosAppResumed();
      }
    }
    if (state == AppLifecycleState.resumed) {
      trySyncClipboard();
    }
  }

  // For client side
  // When swithing from other app to this app, try to sync clipboard.
  void trySyncClipboard() {
    gFFI.invokeMethod("try_sync_clipboard");
  }

  bool _shouldGateKeyboardForWayland() {
    if (!(isAndroid || isIOS)) return false;
    final pi = gFFI.ffiModel.pi;
    return pi.platform == kPeerPlatformLinux && pi.isWayland;
  }

  void _initWaylandKeyboardGateIfNeeded() {
    if (!mounted) return;
    if (_waylandKeyboardGateInitialized) return;
    if (!_shouldGateKeyboardForWayland()) return;

    _waylandKeyboardGateInitialized = true;

    final allowWaylandKeyboard =
        mainGetPeerBoolOptionSync(widget.id, kPeerOptionAllowWaylandKeyboard);
    if (!shouldShowWaylandKeyboardPrompt(
      connectionId: sessionId.toString(),
      isWaylandPeer: _shouldGateKeyboardForWayland(),
      allowWaylandKeyboardRemembered: allowWaylandKeyboard,
    )) {
      inputModel.keyboardInputAllowed = true;
      return;
    }

    inputModel.keyboardInputAllowed = false;

    // Ensure soft keyboard is not active before user confirms.
    _showEdit = false;
    gFFI.invokeMethod("enable_soft_keyboard", false);
    _mobileFocusNode.unfocus();
    _physicalFocusNode.requestFocus();
    setState(() {});
  }

  // to-do: It should be better to use transparent color instead of the bgColor.
  // But for now, the transparent color will cause the canvas to be white.
  // I'm sure that the white color is caused by the Overlay widget in BlockableOverlay.
  // But I don't know why and how to fix it.
  Widget emptyOverlay(Color bgColor) => BlockableOverlay(
        /// the Overlay key will be set with _blockableOverlayState in BlockableOverlay
        /// see override build() in [BlockableOverlay]
        state: _blockableOverlayState,
        underlying: Container(
          color: bgColor,
        ),
      );

  void onSoftKeyboardChanged(bool visible) {
    if (!mounted) return;
    if (!visible) {
      if (isIOS &&
          (_showEdit ||
              (_showKeyboardPanel &&
                  _keyboardTab == RemoteKeyboardTab.inputMethod))) {
        return;
      }
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
      // [pi.version.isNotEmpty] -> check ready or not, avoid login without soft-keyboard
      if (gFFI.chatModel.chatWindowOverlayEntry == null &&
          gFFI.ffiModel.pi.version.isNotEmpty) {
        gFFI.invokeMethod("enable_soft_keyboard", false);
      }

      // Workaround for iOS: physical keyboard input fails after virtual keyboard is hidden
      // https://github.com/flutter/flutter/issues/39900
      // https://github.com/rustdesk/rustdesk/discussions/11843#discussioncomment-13499698 - Virtual keyboard issue
      if (isIOS) {
        _iosKeyboardWorkaroundTimer?.cancel();
        final focusEpoch = _focusEpoch;
        _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 100), () {
          if (!mounted || focusEpoch != _focusEpoch) return;
          _physicalFocusNode.unfocus();
          _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 50), () {
            if (!mounted || focusEpoch != _focusEpoch) return;
            _physicalFocusNode.requestFocus();
          });
        });
      }
    } else {
      _iosKeyboardWorkaroundTimer?.cancel();
      _iosKeyboardWorkaroundTimer = null;
      _timer?.cancel();
      final focusEpoch = _focusEpoch;
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        if (!mounted || focusEpoch != _focusEpoch) return;
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
            overlays: SystemUiOverlay.values);
        _mobileFocusNode.requestFocus();
      });
    }
    // update for Scaffold
    setState(() {});
  }

  void _handleIOSSoftKeyboardInput(String newValue) {
    var oldValue = _value;
    _value = newValue;
    var i = newValue.length - 1;
    for (; i >= 0 && newValue[i] != '1'; --i) {}
    var j = oldValue.length - 1;
    for (; j >= 0 && oldValue[j] != '1'; --j) {}
    if (i < j) j = i;
    var subNewValue = newValue.substring(j + 1);
    var subOldValue = oldValue.substring(j + 1);

    // get common prefix of subNewValue and subOldValue
    var common = 0;
    for (;
        common < subOldValue.length &&
            common < subNewValue.length &&
            subNewValue[common] == subOldValue[common];
        ++common) {}

    // get newStr from subNewValue
    var newStr = "";
    if (subNewValue.length > common) {
      newStr = subNewValue.substring(common);
    }

    // Set the value to the old value and early return if is still composing. (1 && 2)
    // 1. The composing range is valid
    // 2. The new string is shorter than the composing range.
    if (_textController.value.isComposingRangeValid) {
      final composingLength = _textController.value.composing.end -
          _textController.value.composing.start;
      if (composingLength > newStr.length) {
        _value = oldValue;
        return;
      }
    }

    // Delete the different part in the old value.
    for (i = 0; i < subOldValue.length - common; ++i) {
      inputModel.inputKey('VK_BACK');
    }

    // Input the new string.
    if (newStr.isEmpty) {
      return;
    }
    if (newStr.length > 1 ||
        (_iosDirectAsciiInput && _isPrintableAsciiChar(newStr))) {
      bind.sessionInputString(sessionId: sessionId, value: newStr);
    } else {
      inputChar(newStr);
    }
  }

  bool _isPrintableAsciiChar(String value) {
    if (value.length != 1) return false;
    final code = value.codeUnitAt(0);
    return code >= 0x20 && code <= 0x7E;
  }

  void _handleNonIOSSoftKeyboardInput(String newValue) {
    var oldValue = _value;
    _value = newValue;
    if (oldValue.isNotEmpty &&
        newValue.isNotEmpty &&
        oldValue[0] == '1' &&
        newValue[0] != '1') {
      // clipboard
      oldValue = '';
    }
    if (newValue.length == oldValue.length) {
      // ?
    } else if (newValue.length < oldValue.length) {
      final char = 'VK_BACK';
      inputModel.inputKey(char);
    } else {
      final content = newValue.substring(oldValue.length);
      if (content.length > 1) {
        if (oldValue != '' &&
            content.length == 2 &&
            (content == '""' ||
                content == '()' ||
                content == '[]' ||
                content == '<>' ||
                content == "{}" ||
                content == '”“' ||
                content == '《》' ||
                content == '（）' ||
                content == '【】')) {
          // can not only input content[0], because when input ], [ are also auo insert, which cause ] never be input
          bind.sessionInputString(sessionId: sessionId, value: content);
          _openKeyboardUnlocked();
          return;
        }
        bind.sessionInputString(sessionId: sessionId, value: content);
      } else {
        inputChar(content);
      }
    }
  }

  // handle mobile virtual keyboard
  void handleSoftKeyboardInput(String newValue) {
    if (!inputModel.keyboardInputAllowed) {
      return;
    }
    if (isIOS) {
      _handleIOSSoftKeyboardInput(newValue);
    } else {
      _handleNonIOSSoftKeyboardInput(newValue);
    }
  }

  void inputChar(String char) {
    if (!inputModel.keyboardInputAllowed) {
      return;
    }
    if (char == '\n') {
      char = 'VK_RETURN';
    } else if (char == ' ') {
      char = 'VK_SPACE';
    }
    inputModel.inputKey(char);
  }

  void openKeyboard({bool forceInputMethod = false}) {
    if (!forceInputMethod &&
        _supportsRemoteKeyboardPanel &&
        _lastKeyboardTab != RemoteKeyboardTab.inputMethod) {
      _selectKeyboardTab(_lastKeyboardTab);
      return;
    }
    final allowWaylandKeyboard =
        mainGetPeerBoolOptionSync(widget.id, kPeerOptionAllowWaylandKeyboard);
    if (shouldShowWaylandKeyboardPrompt(
      connectionId: sessionId.toString(),
      isWaylandPeer: _shouldGateKeyboardForWayland(),
      allowWaylandKeyboardRemembered: allowWaylandKeyboard,
    )) {
      inputModel.keyboardInputAllowed = false;
      showWaylandKeyboardInputWarningDialog(
        id: widget.id,
        connectionId: sessionId.toString(),
        ffi: gFFI,
        onEnable: () async {
          _openKeyboardUnlocked();
        },
      );
      return;
    }
    _openKeyboardUnlocked();
  }

  void _openKeyboardUnlocked() {
    inputModel.keyboardInputAllowed = true;
    gFFI.invokeMethod("enable_soft_keyboard", true);
    // destroy first, so that our _value trick can work
    _value = initText;
    _textController.text = _value;
    setState(() {
      _keyboardTab = RemoteKeyboardTab.inputMethod;
      _lastKeyboardTab = RemoteKeyboardTab.inputMethod;
      _showKeyboardPanel = _supportsRemoteKeyboardPanel;
      _showEdit = false;
    });
    if (!_showKeyboardPanel) {
      gFFI.canvasModel.setMobileBottomOverlayHeight(0);
    }
    _timer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    _iosKeyboardWorkaroundTimer = null;
    final focusEpoch = ++_focusEpoch;
    _timer = Timer(kMobileDelaySoftKeyboard, () {
      if (!mounted || focusEpoch != _focusEpoch) return;
      // show now, and sleep a while to requestFocus to
      // make sure edit ready, so that keyboard won't show/hide/show/hide happen
      setState(() => _showEdit = true);
      _timer?.cancel();
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        if (!mounted || focusEpoch != _focusEpoch) return;
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
            overlays: SystemUiOverlay.values);
        _mobileFocusNode.requestFocus();
      });
    });
  }

  void _selectKeyboardTab(RemoteKeyboardTab tab) {
    if (!_supportsRemoteKeyboardPanel) return;
    if (_showKeyboardPanel && _keyboardTab != tab) {
      HapticFeedback.selectionClick();
    }
    _resetIosKeyboardModifiers();
    _lastKeyboardTab = tab;
    if (tab == RemoteKeyboardTab.inputMethod) {
      openKeyboard(forceInputMethod: true);
      return;
    }
    _timer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    _iosKeyboardWorkaroundTimer = null;
    _focusEpoch++;
    setState(() {
      _showKeyboardPanel = true;
      _keyboardTab = tab;
      _showEdit = false;
    });
    gFFI.invokeMethod("enable_soft_keyboard", false);
    _mobileFocusNode.unfocus();
    _physicalFocusNode.requestFocus();
  }

  void _closeKeyboardPanel() {
    if (_showKeyboardPanel) {
      HapticFeedback.lightImpact();
    }
    _resetIosKeyboardModifiers();
    _timer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    _iosKeyboardWorkaroundTimer = null;
    _focusEpoch++;
    setState(() {
      _showKeyboardPanel = false;
      _showEdit = false;
    });
    gFFI.invokeMethod("enable_soft_keyboard", false);
    gFFI.canvasModel.setMobileBottomOverlayHeight(0);
    _mobileFocusNode.unfocus();
    _physicalFocusNode.requestFocus();
  }

  void _onKeyboardPanelHeightChanged(double height) {
    if (!_showKeyboardPanel || !_supportsRemoteKeyboardPanel) return;
    gFFI.canvasModel.setMobileBottomOverlayHeight(height);
  }

  bool _iosCanPasteImageToRemote() {
    final ffiModel = gFFI.ffiModel;
    if (ffiModel.viewOnly ||
        !ffiModel.keyboard ||
        ffiModel.permissions['clipboard'] == false) {
      return false;
    }
    return !bind.sessionGetToggleOptionSync(
        sessionId: sessionId, arg: 'disable-clipboard');
  }

  bool _isCurrentGalleryPaste(
          int epoch, SessionID startSessionId, int reconnectEpoch) =>
      mounted &&
      !gFFI.closed &&
      _galleryPasteEpoch == epoch &&
      sessionId == startSessionId &&
      gFFI.ffiModel.iosReconnectEpoch == reconnectEpoch;

  Future<void> _pasteMediaToRemoteClipboard() async {
    final startSessionId = sessionId;
    final startReconnectEpoch = gFFI.ffiModel.iosReconnectEpoch;
    final pasteEpoch = ++_galleryPasteEpoch;
    if (!_isCurrentGalleryPaste(
            pasteEpoch, startSessionId, startReconnectEpoch) ||
        !_iosCanPasteImageToRemote()) {
      return;
    }
    ui.Codec? codec;
    ui.Image? image;
    try {
      final picker = ImagePicker();
      final file = await picker.pickImage(source: ImageSource.gallery);
      if (file == null ||
          !_isCurrentGalleryPaste(
              pasteEpoch, startSessionId, startReconnectEpoch)) {
        return;
      }
      final rawBytes = await file.readAsBytes();
      if (!_isCurrentGalleryPaste(
          pasteEpoch, startSessionId, startReconnectEpoch)) {
        return;
      }
      codec = await ui.instantiateImageCodec(rawBytes);
      final frame = await codec.getNextFrame();
      final decodedImage = frame.image;
      image = decodedImage;
      if (!_isCurrentGalleryPaste(
          pasteEpoch, startSessionId, startReconnectEpoch)) {
        return;
      }
      final pngData =
          await decodedImage.toByteData(format: ui.ImageByteFormat.png);
      if (pngData == null ||
          !_isCurrentGalleryPaste(
              pasteEpoch, startSessionId, startReconnectEpoch) ||
          !_iosCanPasteImageToRemote()) {
        return;
      }
      final pngBytes = pngData.buffer.asUint8List();
      await bind.sessionSendClipboardImage(
          sessionId: startSessionId, pngBytes: pngBytes);
      if (!_isCurrentGalleryPaste(
              pasteEpoch, startSessionId, startReconnectEpoch) ||
          !_iosCanPasteImageToRemote()) {
        return;
      }
      HapticFeedback.lightImpact();
      await Future.delayed(const Duration(milliseconds: 150));
      if (!_isCurrentGalleryPaste(
              pasteEpoch, startSessionId, startReconnectEpoch) ||
          !_iosCanPasteImageToRemote()) {
        return;
      }
      final isMac = gFFI.ffiModel.pi.platform == kPeerPlatformMacOS;
      sendIosQuickChord(inputModel, 'VK_V', ctrl: !isMac, command: isMac);
      showToast(translate('Copied'));
    } catch (e) {
      debugPrint('pasteMediaToRemoteClipboard failed: $e');
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  Future<void> _openIosFilesTransferSheet() async {
    if (!isIOS || !mounted || gFFI.closed) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => IosFilesTransferSheet(
        ffi: gFFI,
        filesChannel: _iosFilesChannel,
      ),
    );
  }

  double? _lockedKeyboardTotalHeight(BuildContext context) {
    final media = MediaQuery.of(context);
    final portrait = media.orientation == Orientation.portrait;
    return portrait ? _lastPortraitKeyboardHeight : _lastLandscapeKeyboardHeight;
  }

  Widget _bottomWidget() {
    if (_showKeyboardPanel && _supportsRemoteKeyboardPanel) {
      final media = MediaQuery.of(context);
      final input = _keyboardTab == RemoteKeyboardTab.inputMethod;
      final inset = media.viewInsets.bottom;
      final locked = _lockedKeyboardTotalHeight(context);
      final budget = locked ?? RemoteKeyboardPanel.defaultTotalHeight(media);
      const header = RemoteKeyboardPanel.headerHeight;
      // Save settled measurements only, never intermediate dismissal frames.
      _keyboardMeasurement?.cancel();
      if (input && inset >= 140 && inset + header <= media.size.height - 72 &&
          locked != inset + header) {
        _keyboardMeasurement = Timer(const Duration(milliseconds: 120), () {
          if (!mounted || !_showKeyboardPanel ||
              _keyboardTab != RemoteKeyboardTab.inputMethod) return;
          setState(() {
            if (media.orientation == Orientation.portrait) {
              _lastPortraitKeyboardHeight = inset + header;
            } else {
              _lastLandscapeKeyboardHeight = inset + header;
            }
          });
        });
      }
      // Reserve the shared budget while the native keyboard animates in.
      final reserved = input ? math.max(inset, budget - header) : 0.0;
      return Padding(
        padding: EdgeInsets.only(bottom: reserved),
        child: RemoteKeyboardPanel(
          key: _iosKeyboardPanelKey,
          tab: _keyboardTab,
          inputModel: inputModel,
          isMac: gFFI.ffiModel.pi.platform == kPeerPlatformMacOS,
          isLinux: gFFI.ffiModel.pi.platform == kPeerPlatformLinux,
          onTabSelected: _selectKeyboardTab,
          onClose: _closeKeyboardPanel,
          onHeightChanged: _onKeyboardPanelHeightChanged,
          onPasteMedia: isIOS ? _pasteMediaToRemoteClipboard : null,
          lockedTotalHeight: budget,
          reservedInset: reserved,
        ),
      );
    }
    if (_showGestureHelp) return getGestureHelp();
    if (_useIosUuOverlay) return Offstage();
    return _showBar && gFFI.ffiModel.pi.displays.isNotEmpty
        ? getBottomAppBar()
        : Offstage();
  }

  Widget _buildIosModeSegment({
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: selected ? const Color(0xFF3B82F6) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 18,
                color: selected ? Colors.white : const Color(0xFFCBD5E1),
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: selected ? Colors.white : const Color(0xFFCBD5E1),
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildIosActionCard({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: Material(
        color: const Color(0xFF26262E),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, color: Colors.white, size: 22),
                const SizedBox(height: 6),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    maxLines: 1,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildIosSwitchRow({
    required IconData icon,
    required String title,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return InkWell(
      onTap: () => onChanged(!value),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Row(
          children: [
            Icon(icon, color: Colors.white70, size: 20),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
            ),
            Switch(
              value: value,
              onChanged: onChanged,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildIosPresetChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: () {
        if (selected) return;
        HapticFeedback.selectionClick();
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

  Widget _buildIosPresetRow({
    required String label,
    required List<Widget> children,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 46,
          child: Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              label,
              style: const TextStyle(color: Colors.white60, fontSize: 11),
            ),
          ),
        ),
        Expanded(
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: children,
          ),
        ),
      ],
    );
  }

  Widget _buildIosDisplayPresetSection(
      StateSetter setSheetState, BuildContext sheetContext) {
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
              const Icon(Icons.hd_outlined, color: Colors.white70, size: 18),
              const SizedBox(width: 8),
              Text(
                translate('Display'),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _buildIosPresetRow(
            label: 'Mbps',
            children: [
              for (final mbps in _iosBitratePresetsMbps)
                _buildIosPresetChip(
                  label: '$mbps',
                  selected: _iosDisplayBitrateMbps == mbps,
                  onTap: () => _selectIosBitratePreset(
                      mbps, setSheetState, sheetContext),
                ),
            ],
          ),
          const SizedBox(height: 6),
          _buildIosPresetRow(
            label: 'FPS',
            children: [
              for (final fps in _iosFpsPresets)
                _buildIosPresetChip(
                  label: '$fps',
                  selected: _iosDisplayFps == fps,
                  onTap: () =>
                      _selectIosFpsPreset(fps, setSheetState, sheetContext),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildIosSensitivitySlider({
    required String label,
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            const Spacer(),
            Text(
              '${value.toStringAsFixed(1)}x',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 2,
            thumbShape:
                const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape:
                const RoundSliderOverlayShape(overlayRadius: 14),
          ),
          child: Slider(
            value: value,
            min: _iosInputSensitivityMin,
            max: _iosInputSensitivityMax,
            divisions: _iosInputSensitivityDivisions,
            label: '${value.toStringAsFixed(1)}x',
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }

  Widget _buildIosInputSensitivitySection(StateSetter setSheetState) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
      decoration: BoxDecoration(
        color: const Color(0xFF26262E),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.tune, color: Colors.white70, size: 18),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  '输入灵敏度',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFF60A5FA),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => _resetIosInputSensitivity(setSheetState),
                child: const Text('重置 1.0x',
                    style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: const Color(0xFF1F1F27),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                _buildIosModeSegment(
                  icon: Icons.public,
                  label: '全局',
                  selected: !_iosSensitivityPerConnection,
                  onTap: () =>
                      _setIosSensitivityScope(false, setSheetState),
                ),
                const SizedBox(width: 4),
                _buildIosModeSegment(
                  icon: Icons.link,
                  label: '当前连接',
                  selected: _iosSensitivityPerConnection,
                  onTap: () =>
                      _setIosSensitivityScope(true, setSheetState),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          _buildIosSensitivitySlider(
            label: '滚轮步长',
            value: _iosScrollSensitivity,
            onChanged: (value) =>
                _setIosScrollSensitivity(value, setSheetState),
          ),
          _buildIosSensitivitySlider(
            label: '光标灵敏度',
            value: _iosCursorSensitivity,
            onChanged: (value) =>
                _setIosCursorSensitivity(value, setSheetState),
          ),
        ],
      ),
    );
  }

  Widget _buildIosCellularTargetSelector(StateSetter setSheetState) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(46, 0, 14, 10),
      child: Column(
        children: [
          _buildIosPresetRow(
            label: 'Mbps',
            children: [
              _buildIosPresetChip(
                label: 'Low',
                selected: _iosCellularTargetQuality == 'low',
                onTap: () =>
                    _setIosCellularTargetQuality('low', setSheetState),
              ),
              for (final mbps in const [2, 4, 8])
                _buildIosPresetChip(
                  label: '$mbps',
                  selected: _iosCellularTargetQuality == '$mbps',
                  onTap: () => _setIosCellularTargetQuality(
                      '$mbps', setSheetState),
                ),
            ],
          ),
          const SizedBox(height: 6),
          _buildIosPresetRow(
            label: 'FPS',
            children: [
              for (final fps in _iosCellularFpsPresets)
                _buildIosPresetChip(
                  label: '$fps',
                  selected: _iosCellularTargetFps == fps,
                  onTap: () =>
                      _setIosCellularTargetFps(fps, setSheetState),
                ),
            ],
          ),
        ],
      ),
    );
  }

  void _setIosCellularTargetQuality(
      String value, StateSetter setSheetState) {
    if (_iosCellularTargetQuality == value) return;
    setState(() => _iosCellularTargetQuality = value);
    bind.mainSetLocalOption(key: _iosCellularQualityOption, value: value);
    _scheduleIosCellularThrottleUpdate();
    setSheetState(() {});
  }

  void _setIosCellularTargetFps(int value, StateSetter setSheetState) {
    if (_iosCellularTargetFps == value) return;
    setState(() => _iosCellularTargetFps = value);
    bind.mainSetLocalOption(
        key: _iosCellularFpsOption, value: value.toString());
    _scheduleIosCellularThrottleUpdate();
    setSheetState(() {});
  }

  Future<void> _showIosQuickActions() async {
    await _refreshIosDisplayPresets();
    if (!mounted) return;
    final ffiModel = gFFI.ffiModel;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF17171D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            final canControl = !ffiModel.viewOnly && ffiModel.keyboard;
            final canSwitchMode =
                canControl && !ffiModel.isPeerAndroid;
            final canToggleViewOnly = gFFI.connType == ConnType.defaultConn &&
                versionCmp(ffiModel.pi.version, '1.2.0') >= 0;
            final isTouch = ffiModel.touchMode;
            void setTouchMode(bool touch) {
              if (ffiModel.touchMode == touch) return;
              HapticFeedback.selectionClick();
              ffiModel.toggleTouchMode();
              bind.mainSetLocalOption(
                key: kOptionTouchMode,
                value: ffiModel.touchMode ? 'Y' : 'N',
              );
              setSheetState(() {});
              if (mounted) setState(() {});
            }

            bool dismissed = false;
            void dismissSheet() {
              if (dismissed) return;
              dismissed = true;
              Navigator.pop(sheetContext);
            }
            double dragDelta = 0;
            double overscrollPull = 0;

            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.88,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onVerticalDragStart: (_) => dragDelta = 0,
                      onVerticalDragUpdate: (d) {
                        dragDelta += d.delta.dy;
                      },
                      onVerticalDragEnd: (d) {
                        if (dragDelta > 40 ||
                            (d.primaryVelocity ?? 0) > 280) {
                          dismissSheet();
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 40,
                              height: 4,
                              decoration: BoxDecoration(
                                color: Colors.white30,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                const Text(
                                  '操作',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 17,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const Spacer(),
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    foregroundColor: Colors.redAccent,
                                    backgroundColor:
                                        Colors.redAccent.withOpacity(0.14),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 12, vertical: 6),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(20),
                                    ),
                                  ),
                                  onPressed: () {
                                    dismissSheet();
                                    _disconnect();
                                  },
                                  icon: const Icon(Icons.power_settings_new,
                                      size: 16),
                                  label: Text(
                                    translate('Disconnect'),
                                    style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    Flexible(
                      child: NotificationListener<ScrollNotification>(
                        onNotification: (notification) {
                          if (notification is OverscrollNotification) {
                            if (notification.metrics.pixels > 0 ||
                                notification.overscroll >= 0) {
                              overscrollPull = 0;
                              return false;
                            }
                            overscrollPull += notification.overscroll;
                            if (overscrollPull.abs() >= 48.0 ||
                                notification.velocity <= -700.0) {
                              overscrollPull = 0;
                              dismissSheet();
                              return true;
                            }
                          } else if (notification is ScrollUpdateNotification) {
                            if (notification.metrics.pixels > 0 ||
                                (notification.scrollDelta ?? 0) > 0) {
                              overscrollPull = 0;
                            }
                          } else if (notification is ScrollStartNotification) {
                            overscrollPull = 0;
                          } else if (notification is ScrollEndNotification) {
                            overscrollPull = 0;
                          }
                          return false;
                        },
                        child: SingleChildScrollView(
                          physics: const ClampingScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                    if (canSwitchMode) ...[
                      const SizedBox(height: 4),
                      Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: const Color(0xFF26262E),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            _buildIosModeSegment(
                              icon: Icons.touch_app,
                              label: '屏幕触控',
                              selected: isTouch,
                              onTap: () => setTouchMode(true),
                            ),
                            const SizedBox(width: 4),
                            _buildIosModeSegment(
                              icon: Icons.mouse,
                              label: '鼠标指针',
                              selected: !isTouch,
                              onTap: () => setTouchMode(false),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (canToggleViewOnly || _iosPipSupported) ...[
                      const SizedBox(height: 12),
                      Container(
                        decoration: BoxDecoration(
                          color: const Color(0xFF26262E),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          children: [
                            if (canToggleViewOnly)
                              _buildIosSwitchRow(
                                icon: ffiModel.viewOnly
                                    ? Icons.visibility
                                    : Icons.visibility_outlined,
                                title: '观看模式',
                                value: ffiModel.viewOnly,
                                onChanged: (value) async {
                                  if (ffiModel.viewOnly == value) return;
                                  HapticFeedback.selectionClick();
                                  await bind.sessionToggleOption(
                                    sessionId: sessionId,
                                    value: kOptionToggleViewOnly,
                                  );
                                  if (!mounted) return;
                                  ffiModel.setViewOnly(widget.id, value);
                                  if (value && _showKeyboardPanel) {
                                    _closeKeyboardPanel();
                                  }
                                  if (mounted) setState(() {});
                                  if (sheetContext.mounted) {
                                    setSheetState(() {});
                                  }
                                },
                              ),
                            if (canToggleViewOnly && _iosPipSupported)
                              const Divider(
                                height: 0.5,
                                thickness: 0.5,
                                indent: 46,
                                color: Colors.white12,
                              ),
                            if (_iosPipSupported)
                              _buildIosSwitchRow(
                                icon: _iosPipActive
                                    ? Icons.picture_in_picture_alt
                                    : Icons.picture_in_picture_alt_outlined,
                                title: '小窗模式',
                                value: _iosPipActive,
                                onChanged: (_) async {
                                  await _toggleIosPip();
                                  if (sheetContext.mounted) {
                                    setSheetState(() {});
                                  }
                                },
                              ),
                          ],
                        ),
                      ),
                    ],
                    if (ffiModel.permissions['file'] != false) ...[
                      const SizedBox(height: 12),
                      Container(
                        decoration: BoxDecoration(
                          color: const Color(0xFF26262E),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () {
                            HapticFeedback.lightImpact();
                            Navigator.pop(sheetContext);
                            _openIosFilesTransferSheet();
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 12),
                            child: Row(
                              children: [
                                const Icon(Icons.folder_outlined,
                                    color: Colors.white70, size: 20),
                                const SizedBox(width: 12),
                                const Expanded(
                                  child: Text(
                                    '双向传文件（文件 App）',
                                    style: TextStyle(
                                        color: Colors.white, fontSize: 14),
                                  ),
                                ),
                                const Icon(Icons.chevron_right,
                                    color: Colors.white38, size: 20),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Material(
                        color: const Color(0xFF23232A),
                        borderRadius: BorderRadius.circular(12),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () {
                            HapticFeedback.lightImpact();
                            Navigator.pop(sheetContext);
                            Navigator.push(context, MaterialPageRoute(
                              builder: (_) => const IosDataUsageHistoryPage(),
                            ));
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 11),
                            child: ValueListenableBuilder<int>(
                              valueListenable:
                                  IosDataUsageStore.instance.revision,
                              builder: (_, __, ___) {
                                final store = IosDataUsageStore.instance;
                                return Row(
                                  children: [
                                    const Icon(Icons.data_usage_rounded,
                                        color: Colors.orangeAccent, size: 20),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Text(
                                        '本次蜂窝 ${IosDataUsageStore.formatBytes(store.sessionCellularBytes)} · 今日 ${IosDataUsageStore.formatBytes(store.todayCellularBytes)}',
                                        style: const TextStyle(
                                            color: Colors.white, fontSize: 13),
                                      ),
                                    ),
                                    const Icon(Icons.chevron_right,
                                        color: Colors.white38, size: 20),
                                  ],
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        _buildIosActionCard(
                          icon: Icons.tv,
                          label: translate('Display'),
                          onTap: () {
                            HapticFeedback.lightImpact();
                            Navigator.pop(sheetContext);
                            setState(() => _showEdit = false);
                            showOptions(context, widget.id, gFFI.dialogManager);
                          },
                        ),
                        if (canControl &&
                            ffiModel.permissions['clipboard'] != false) ...[
                          const SizedBox(width: 8),
                          _buildIosActionCard(
                            icon: Icons.photo_library_outlined,
                            label: '粘贴图片',
                            onTap: () {
                              Navigator.pop(sheetContext);
                              _pasteMediaToRemoteClipboard();
                            },
                          ),
                        ],
                        if (canSwitchMode) ...[
                          const SizedBox(width: 8),
                          _buildIosActionCard(
                            icon: Icons.help_outline,
                            label: '手势说明',
                            onTap: () {
                              HapticFeedback.lightImpact();
                              Navigator.pop(sheetContext);
                              setState(
                                  () => _showGestureHelp = !_showGestureHelp);
                            },
                          ),
                        ],
                        const SizedBox(width: 8),
                        _buildIosActionCard(
                          icon: Icons.more_horiz,
                          label: translate('More'),
                          onTap: () {
                            HapticFeedback.lightImpact();
                            Navigator.pop(sheetContext);
                            setState(() => _showEdit = false);
                            showActions(widget.id);
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _buildIosDisplayPresetSection(setSheetState, sheetContext),
                    const SizedBox(height: 12),
                    _buildIosInputSensitivitySection(setSheetState),
                    const SizedBox(height: 12),
                    Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFF26262E),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        children: [
                          if (canControl) ...[
                            _buildIosSwitchRow(
                              icon: Icons.translate,
                              title: translate('Direct ASCII input'),
                              value: _iosDirectAsciiInput,
                              onChanged: (value) {
                                HapticFeedback.selectionClick();
                                setState(() => _iosDirectAsciiInput = value);
                                setSheetState(() {});
                              },
                            ),
                            const Divider(
                                height: 0.5,
                                thickness: 0.5,
                                indent: 46,
                                color: Colors.white12),
                          ],
                          _buildIosSwitchRow(
                            icon: _iosShowStatusHud
                                ? Icons.speed
                                : Icons.speed_outlined,
                            title: translate('Show quality monitor'),
                            value: _iosShowStatusHud,
                            onChanged: (value) {
                              HapticFeedback.selectionClick();
                              setState(() => _iosShowStatusHud = value);
                              setSheetState(() {});
                            },
                          ),
                          const Divider(
                              height: 0.5,
                              thickness: 0.5,
                              indent: 46,
                              color: Colors.white12),
                          _buildIosSwitchRow(
                            icon: _iosCellularAutoLimit
                                ? Icons.signal_cellular_alt
                                : Icons.signal_cellular_off,
                            title: '流量自动限流',
                            value: _iosCellularAutoLimit,
                            onChanged: (value) {
                              HapticFeedback.selectionClick();
                              setState(() => _iosCellularAutoLimit = value);
                              _scheduleIosCellularThrottleUpdate();
                              setSheetState(() {});
                            },
                          ),
                          _buildIosCellularTargetSelector(setSheetState),
                        ],
                      ),
                    ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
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
    _maybeResetIosKeyboardOnReconnect(defer: true);
    final keyboardIsVisible =
        keyboardVisibilityController.isVisible && _showEdit;
    final showActionButton = !_showKeyboardPanel &&
        ((_useIosUuOverlay && _showGestureHelp) ||
            (!_useIosUuOverlay &&
                (!_showBar || keyboardIsVisible || _showGestureHelp)));

    return WillPopScope(
      onWillPop: () async {
        if (_showKeyboardPanel) {
          _closeKeyboardPanel();
          return false;
        }
        clientClose(sessionId, gFFI);
        return false;
      },
      child: Scaffold(
          // workaround for https://github.com/rustdesk/rustdesk/issues/3131
          floatingActionButtonLocation: keyboardIsVisible
              ? FABLocation(FloatingActionButtonLocation.endFloat, 0, -35)
              : null,
          floatingActionButton: !showActionButton
              ? null
              : FloatingActionButton(
                  mini: !keyboardIsVisible,
                  child: Icon(
                    (keyboardIsVisible || _showGestureHelp)
                        ? Icons.expand_more
                        : Icons.expand_less,
                    color: Colors.white,
                  ),
                  backgroundColor: MyTheme.accent,
                  onPressed: () {
                    setState(() {
                      if (keyboardIsVisible) {
                        _showEdit = false;
                        gFFI.invokeMethod("enable_soft_keyboard", false);
                        _mobileFocusNode.unfocus();
                        _physicalFocusNode.requestFocus();
                      } else if (_showGestureHelp) {
                        _showGestureHelp = false;
                      } else {
                        _showBar = !_showBar;
                      }
                    });
                  }),
          bottomNavigationBar: Obx(() => Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  gFFI.ffiModel.pi.isSet.isTrue &&
                          gFFI.ffiModel.waitForFirstImage.isTrue
                      ? emptyOverlay(MyTheme.canvasColor)
                      : () {
                          gFFI.ffiModel.tryShowAndroidActionsOverlay();
                          return Offstage();
                        }(),
                  _bottomWidget(),
                  gFFI.ffiModel.pi.isSet.isFalse
                      ? emptyOverlay(MyTheme.canvasColor)
                      : Offstage(),
                ],
              )),
          body: Obx(
            () => getRawPointerAndKeyBody(Overlay(
              initialEntries: [
                OverlayEntry(builder: (context) {
                  return Container(
                    color: kColorCanvas,
                    child: isWebDesktop
                        ? getBodyForDesktopWithListener()
                        : OrientationBuilder(
                            builder: (ctx, availableOrientation) {
                              final orientation = isIOS
                                  ? MediaQuery.orientationOf(ctx)
                                  : availableOrientation;
                              if (_currentOrientation != orientation) {
                                _currentOrientation = orientation;
                                _rotationTimer?.cancel();
                                _rotationTimer = Timer(const Duration(milliseconds: 200), () {
                                  if (!mounted) return;
                                  gFFI.dialogManager
                                      .resetMobileActionsOverlay(ffi: gFFI);
                                  final handled = isIOS &&
                                      gFFI.canvasModel
                                          .applyIosOrientation(orientation);
                                  if (!handled) {
                                    gFFI.canvasModel.updateViewStyle();
                                  }
                                  if (_showKeyboardPanel &&
                                      _supportsRemoteKeyboardPanel) {
                                    setState(() {});
                                  }
                                });
                              }
                              return Container(
                                color: MyTheme.canvasColor,
                                child: getBodyForMobile(),
                              );
                            },
                          ),
                  );
                })
              ],
            )),
          )),
    );
  }

  Widget getRawPointerAndKeyBody(Widget child) {
    final ffiModel = Provider.of<FfiModel>(context);
    return RawPointerMouseRegion(
      cursor: ffiModel.keyboard ? SystemMouseCursors.none : MouseCursor.defer,
      inputModel: inputModel,
      // Disable RawKeyFocusScope before the connecting is established.
      // The "Delete" key on the soft keyboard may be grabbed when inputting the password dialog.
      child: gFFI.ffiModel.pi.isSet.isTrue
          ? RawKeyFocusScope(
              focusNode: _physicalFocusNode,
              inputModel: inputModel,
              child: child)
          : child,
    );
  }

  Widget getBottomAppBar() {
    final ffiModel = Provider.of<FfiModel>(context);
    return BottomAppBar(
      elevation: 10,
      color: MyTheme.accent,
      child: Row(
        mainAxisSize: MainAxisSize.max,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          Row(
              children: <Widget>[
                    IconButton(
                      color: Colors.white,
                      icon: Icon(Icons.clear),
                      onPressed: () {
                        clientClose(sessionId, gFFI);
                      },
                    ),
                    IconButton(
                      color: Colors.white,
                      icon: Icon(Icons.tv),
                      onPressed: () {
                        setState(() => _showEdit = false);
                        showOptions(context, widget.id, gFFI.dialogManager);
                      },
                    )
                  ] +
                  (isWebDesktop || ffiModel.viewOnly || !ffiModel.keyboard
                      ? []
                      : gFFI.ffiModel.isPeerAndroid
                          ? [
                              IconButton(
                                  color: Colors.white,
                                  icon: Icon(Icons.keyboard),
                                  onPressed: openKeyboard),
                              IconButton(
                                color: Colors.white,
                                icon: const Icon(Icons.build),
                                onPressed: () => gFFI.dialogManager
                                    .toggleMobileActionsOverlay(ffi: gFFI),
                              )
                            ]
                          : [
                              IconButton(
                                  color: Colors.white,
                                  icon: Icon(Icons.keyboard),
                                  onPressed: openKeyboard),
                              IconButton(
                                color: Colors.white,
                                icon: Icon(gFFI.ffiModel.touchMode
                                    ? Icons.touch_app
                                    : Icons.mouse),
                                onPressed: () => setState(
                                    () => _showGestureHelp = !_showGestureHelp),
                              ),
                            ]) +
                  (isWeb || isIOS
                      ? []
                      : <Widget>[
                          futureBuilder(
                              future: gFFI.invokeMethod(
                                  "get_value", "KEY_IS_SUPPORT_VOICE_CALL"),
                              hasData: (isSupportVoiceCall) => IconButton(
                                    color: Colors.white,
                                    icon: isAndroid && isSupportVoiceCall
                                        ? SvgPicture.asset('assets/chat.svg',
                                            colorFilter: ColorFilter.mode(
                                                Colors.white, BlendMode.srcIn))
                                        : Icon(Icons.message),
                                    onPressed: () =>
                                        isAndroid && isSupportVoiceCall
                                            ? showChatOptions(widget.id)
                                            : onPressedTextChat(widget.id),
                                  ))
                        ]) +
                  [
                    IconButton(
                      color: Colors.white,
                      icon: Icon(Icons.more_vert),
                      onPressed: () {
                        setState(() => _showEdit = false);
                        showActions(widget.id);
                      },
                    ),
                  ]),
          Obx(() => IconButton(
                color: Colors.white,
                icon: Icon(Icons.expand_more),
                onPressed: gFFI.ffiModel.waitForFirstImage.isTrue
                    ? null
                    : () {
                        setState(() => _showBar = !_showBar);
                      },
              )),
        ],
      ),
    );
  }

  bool get showCursorPaint =>
      !gFFI.ffiModel.isPeerAndroid &&
      !gFFI.canvasModel.cursorEmbedded &&
      !gFFI.inputModel.relativeMouseMode.value;

  void _startIosQuickBarAutoCollapse() {
    _iosQuickBarAutoCollapseTimer?.cancel();
    _iosQuickBarAutoCollapseTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted || _iosQuickBarCollapsed) return;
      setState(() => _iosQuickBarCollapsed = true);
    });
  }

  void _collapseIosQuickBar() {
    _iosQuickBarAutoCollapseTimer?.cancel();
    _iosQuickBarAutoCollapseTimer = null;
    if (_iosQuickBarCollapsed) return;
    setState(() => _iosQuickBarCollapsed = true);
  }

  void _toggleIosQuickBar() {
    if (_iosQuickBarCollapsed) {
      setState(() => _iosQuickBarCollapsed = false);
      _startIosQuickBarAutoCollapse();
    } else {
      _collapseIosQuickBar();
    }
  }

  Widget getBodyForMobile() {
    final keyboardIsVisible = keyboardVisibilityController.isVisible;
    final isPortrait = MediaQuery.orientationOf(context) == Orientation.portrait;
    final rightSafePadding = MediaQuery.paddingOf(context).right;
    final rightViewPadding = MediaQuery.viewPaddingOf(context).right;
    final iosQuickBarRightInset =
        rightSafePadding > rightViewPadding ? rightSafePadding : rightViewPadding;
    final showLandscapeQuickBar = _useIosUuOverlay &&
        gFFI.ffiModel.pi.displays.isNotEmpty &&
        !_showKeyboardPanel &&
        !_showGestureHelp &&
        !isPortrait;

    Widget remoteCanvas = Container(
      color: MyTheme.canvasColor,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ImagePaint(ffiModel: gFFI.ffiModel),
          if (showCursorPaint) CursorPaint(widget.id),
        ],
      ),
    );
    if (!inputModel.isPhysicalMouse.value) {
      remoteCanvas = RawTouchGestureDetectorRegion(
        child: remoteCanvas,
        ffi: gFFI,
      );
    }

    return Container(
      color: kColorCanvas,
      child: Stack(
        children: [
          Positioned.fill(
            child: SafeArea(
              child: Container(
                color: MyTheme.canvasColor,
                child: Stack(
                  children: [
                    Positioned.fill(child: remoteCanvas),
                    if (_useIosUuOverlay)
                      Positioned(
                        top: 10,
                        left: 10,
                        child: IosStatusHud(
                          qualityMonitorModel: gFFI.qualityMonitorModel,
                          ffiModel: gFFI.ffiModel,
                          visible: _iosShowStatusHud,
                          networkLabel: _iosNetworkLabel,
                          channelLabel: inferHostChannelLabel(widget.id),
                        ),
                      )
                    else
                      Positioned(
                        top: 10,
                        right: 10,
                        child: QualityMonitor(gFFI.qualityMonitorModel),
                      ),
                    if (_useIosUuOverlay &&
                        gFFI.ffiModel.pi.displays.isNotEmpty &&
                        !_showKeyboardPanel &&
                        !_showGestureHelp &&
                        isPortrait)
                      Positioned(
                        left: 10,
                        right: 10,
                        bottom: 8,
                        child: IosPortraitBottomBar(
                          showKeyboardButton: !gFFI.ffiModel.viewOnly &&
                              gFFI.ffiModel.keyboard,
                          showShortcutButtons: !gFFI.ffiModel.viewOnly &&
                              gFFI.ffiModel.keyboard &&
                              !gFFI.ffiModel.isPeerAndroid,
                          onOpenActions: _showIosQuickActions,
                          onOpenKeyboard: openKeyboard,
                          onShowDesktop: () => sendIosShowDesktop(
                            inputModel,
                            isMac:
                                gFFI.ffiModel.pi.platform == kPeerPlatformMacOS,
                          ),
                          onSwitchWindows: () => sendIosOverview(
                            inputModel,
                            isLinux: gFFI.ffiModel.isPeerLinux,
                            isMac:
                                gFFI.ffiModel.pi.platform == kPeerPlatformMacOS,
                          ),
                          onDisconnect: _disconnect,
                        ),
                      ),
                    KeyHelpTools(
                        keyboardIsVisible: keyboardIsVisible,
                        showGestureHelp: _showGestureHelp,
                        keyboardPanelOpen: _showKeyboardPanel),
                    SizedBox(
                      width: 0,
                      height: 0,
                      child: !_showEdit
                          ? Container()
                          : TextFormField(
                              textInputAction: TextInputAction.newline,
                              autocorrect: false,
                              // Flutter 3.16.9 Android.
                              // `enableSuggestions` causes secure keyboard to be shown.
                              // https://github.com/flutter/flutter/issues/139143
                              // https://github.com/flutter/flutter/issues/146540
                              // enableSuggestions: false,
                              autofocus: true,
                              focusNode: _mobileFocusNode,
                              maxLines: null,
                              controller: _textController,
                              // trick way to make backspace work always
                              keyboardType: TextInputType.multiline,
                              // `onChanged` may be called depending on the input method if this widget is wrapped in
                              // `Focus(onKeyEvent: ..., child: ...)`
                              // For `Backspace` button in the soft keyboard:
                              // en/fr input method:
                              //      1. The button will not trigger `onKeyEvent` if the text field is not empty.
                              //      2. The button will trigger `onKeyEvent` if the text field is empty.
                              // ko/zh/ja input method: the button will trigger `onKeyEvent`
                              //                     and the event will not popup if `KeyEventResult.handled` is returned.
                              onChanged: handleSoftKeyboardInput,
                            ).workaroundFreezeLinuxMint(),
                    ),
                    if (gFFI.ffiModel.touchMode)
                      FloatingMouse(
                        ffi: gFFI,
                      )
                    else
                      FloatingMouseWidgets(
                        ffi: gFFI,
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (showLandscapeQuickBar && !_iosQuickBarCollapsed)
            Positioned.fill(
              key: const ValueKey('ios_quick_bar_barrier'),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: _collapseIosQuickBar,
              ),
            ),
          if (showLandscapeQuickBar)
            Positioned(
              key: const ValueKey('ios_quick_bar'),
              right: iosQuickBarRightInset,
              top: 0,
              bottom: 0,
              child: Center(
                child: IosQuickBar(
                  collapsed: _iosQuickBarCollapsed,
                  showKeyboardButton:
                      !gFFI.ffiModel.viewOnly && gFFI.ffiModel.keyboard,
                  showShortcutButtons: !gFFI.ffiModel.viewOnly &&
                      gFFI.ffiModel.keyboard &&
                      !gFFI.ffiModel.isPeerAndroid,
                  onToggleCollapsed: _toggleIosQuickBar,
                  onOpenActions: () {
                    _collapseIosQuickBar();
                    _showIosQuickActions();
                  },
                  onOpenKeyboard: () {
                    _collapseIosQuickBar();
                    openKeyboard();
                  },
                  onShowDesktop: () {
                    _iosQuickBarAutoCollapseTimer?.cancel();
                    _iosQuickBarAutoCollapseTimer = null;
                    sendIosShowDesktop(
                      inputModel,
                      isMac: gFFI.ffiModel.pi.platform == kPeerPlatformMacOS,
                    );
                  },
                  onSwitchWindows: () {
                    _iosQuickBarAutoCollapseTimer?.cancel();
                    _iosQuickBarAutoCollapseTimer = null;
                    sendIosOverview(
                      inputModel,
                      isMac: gFFI.ffiModel.pi.platform == kPeerPlatformMacOS,
                      isLinux: gFFI.ffiModel.isPeerLinux,
                    );
                  },
                  onDisconnect: () {
                    _collapseIosQuickBar();
                    _disconnect();
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget getBodyForDesktopWithListener() {
    final ffiModel = Provider.of<FfiModel>(context);
    var paints = <Widget>[ImagePaint(ffiModel: ffiModel)];
    if (showCursorPaint) {
      final cursor = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'show-remote-cursor');
      if (ffiModel.keyboard || cursor) {
        paints.add(CursorPaint(widget.id));
      }
    }
    return Container(
        color: MyTheme.canvasColor, child: Stack(children: paints));
  }

  List<TTextMenu> _getMobileActionMenus() {
    if (gFFI.ffiModel.pi.platform != kPeerPlatformAndroid ||
        !gFFI.ffiModel.keyboard) {
      return [];
    }
    final enabled = versionCmp(gFFI.ffiModel.pi.version, '1.2.7') >= 0;
    if (!enabled) return [];
    return [
      TTextMenu(
        child: Text(translate('Back')),
        onPressed: () => gFFI.inputModel.onMobileBack(),
      ),
      TTextMenu(
        child: Text(translate('Home')),
        onPressed: () => gFFI.inputModel.onMobileHome(),
      ),
      TTextMenu(
        child: Text(translate('Apps')),
        onPressed: () => gFFI.inputModel.onMobileApps(),
      ),
      TTextMenu(
        child: Text(translate('Volume up')),
        onPressed: () => gFFI.inputModel.onMobileVolumeUp(),
      ),
      TTextMenu(
        child: Text(translate('Volume down')),
        onPressed: () => gFFI.inputModel.onMobileVolumeDown(),
      ),
      TTextMenu(
        child: Text(translate('Power')),
        onPressed: () => gFFI.inputModel.onMobilePower(),
      ),
    ];
  }

  void showActions(String id) async {
    final size = MediaQuery.of(context).size;
    final x = 120.0;
    final y = size.height;
    final mobileActionMenus = _getMobileActionMenus();
    final menus = toolbarControls(context, id, gFFI);

    final List<PopupMenuEntry<int>> more = [
      ...mobileActionMenus
          .asMap()
          .entries
          .map((e) =>
              PopupMenuItem<int>(child: e.value.getChild(), value: e.key))
          .toList(),
      if (mobileActionMenus.isNotEmpty) PopupMenuDivider(),
      ...menus
          .asMap()
          .entries
          .map((e) => PopupMenuItem<int>(
              child: e.value.getChild(),
              value: e.key + mobileActionMenus.length))
          .toList(),
    ];
    () async {
      var index = await showMenu(
        context: context,
        position: RelativeRect.fromLTRB(x, y, x, y),
        items: more,
        elevation: 8,
      );
      if (index != null) {
        if (index < mobileActionMenus.length) {
          mobileActionMenus[index].onPressed?.call();
        } else if (index < mobileActionMenus.length + more.length) {
          menus[index - mobileActionMenus.length].onPressed?.call();
        }
      }
    }();
  }

  onPressedTextChat(String id) {
    gFFI.chatModel.changeCurrentKey(MessageKey(id, ChatModel.clientModeID));
    gFFI.chatModel.toggleChatOverlay();
  }

  showChatOptions(String id) async {
    onPressVoiceCall() => bind.sessionRequestVoiceCall(sessionId: sessionId);
    onPressEndVoiceCall() => bind.sessionCloseVoiceCall(sessionId: sessionId);

    makeTextMenu(String label, Widget icon, VoidCallback onPressed,
            {TextStyle? labelStyle}) =>
        TTextMenu(
          child: Text(translate(label), style: labelStyle),
          trailingIcon: Transform.scale(
            scale: (isDesktop || isWebDesktop) ? 0.8 : 1,
            child: IgnorePointer(
              child: IconButton(
                onPressed: null,
                icon: icon,
              ),
            ),
          ),
          onPressed: onPressed,
        );

    final isInVoice = [
      VoiceCallStatus.waitingForResponse,
      VoiceCallStatus.connected
    ].contains(gFFI.chatModel.voiceCallStatus.value);
    final menus = [
      makeTextMenu('Text chat', Icon(Icons.message, color: MyTheme.accent),
          () => onPressedTextChat(widget.id)),
      isInVoice
          ? makeTextMenu(
              'End voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter:
                    ColorFilter.mode(Colors.redAccent, BlendMode.srcIn),
              ),
              onPressEndVoiceCall,
              labelStyle: TextStyle(color: Colors.redAccent))
          : makeTextMenu(
              'Voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter: ColorFilter.mode(MyTheme.accent, BlendMode.srcIn),
              ),
              onPressVoiceCall),
    ];

    final menuItems = menus
        .asMap()
        .entries
        .map((e) => PopupMenuItem<int>(child: e.value.getChild(), value: e.key))
        .toList();
    Future.delayed(Duration.zero, () async {
      final size = MediaQuery.of(context).size;
      final x = 120.0;
      final y = size.height;
      var index = await showMenu(
        context: context,
        position: RelativeRect.fromLTRB(x, y, x, y),
        items: menuItems,
        elevation: 8,
      );
      if (index != null && index < menus.length) {
        menus[index].onPressed?.call();
      }
    });
  }

  /// aka changeTouchMode
  BottomAppBar getGestureHelp() {
    return BottomAppBar(
        child: SingleChildScrollView(
            controller: ScrollController(),
            padding: EdgeInsets.symmetric(vertical: 10),
            child: GestureHelp(
              touchMode: gFFI.ffiModel.touchMode,
              onTouchModeChange: (t) {
                gFFI.ffiModel.toggleTouchMode();
                final v = gFFI.ffiModel.touchMode ? 'Y' : 'N';
                bind.mainSetLocalOption(key: kOptionTouchMode, value: v);
              },
              virtualMouseMode: gFFI.ffiModel.virtualMouseMode,
              inputModel: gFFI.inputModel,
            )));
  }

  // * Currently mobile does not enable map mode
  // void changePhysicalKeyboardInputMode() async {
  //   var current = await bind.sessionGetKeyboardMode(id: widget.id) ?? "legacy";
  //   gFFI.dialogManager.show((setState, close) {
  //     void setMode(String? v) async {
  //       await bind.sessionSetKeyboardMode(id: widget.id, value: v ?? "");
  //       setState(() => current = v ?? '');
  //       Future.delayed(Duration(milliseconds: 300), close);
  //     }
  //
  //     return CustomAlertDialog(
  //         title: Text(translate('Physical Keyboard Input Mode')),
  //         content: Column(mainAxisSize: MainAxisSize.min, children: [
  //           getRadio('Legacy mode', 'legacy', current, setMode),
  //           getRadio('Map mode', 'map', current, setMode),
  //         ]));
  //   }, clickMaskDismiss: true);
  // }
}

class KeyHelpTools extends StatefulWidget {
  final bool keyboardIsVisible;
  final bool showGestureHelp;
  final bool keyboardPanelOpen;

  /// need to show by external request, etc [keyboardIsVisible] or [changeTouchMode]
  bool get requestShow => keyboardIsVisible || showGestureHelp;

  KeyHelpTools(
      {required this.keyboardIsVisible,
      required this.showGestureHelp,
      required this.keyboardPanelOpen});

  @override
  State<KeyHelpTools> createState() => _KeyHelpToolsState();
}

class _KeyHelpToolsState extends State<KeyHelpTools> {
  var _more = true;
  var _fn = false;
  var _pin = false;
  final _keyboardVisibilityController = KeyboardVisibilityController();
  final _key = GlobalKey();

  InputModel get inputModel => gFFI.inputModel;

  Widget wrap(String text, void Function() onPressed,
      {bool? active, IconData? icon}) {
    return TextButton(
        style: TextButton.styleFrom(
          minimumSize: Size(0, 0),
          padding: EdgeInsets.symmetric(vertical: 10, horizontal: 9.75),
          //adds padding inside the button
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          //limits the touch area to the button area
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(5.0),
          ),
          backgroundColor: active == true ? MyTheme.accent80 : null,
        ),
        child: icon != null
            ? Icon(icon, size: 14, color: Colors.white)
            : Text(translate(text),
                style: TextStyle(color: Colors.white, fontSize: 11)),
        onPressed: onPressed);
  }

  _updateRect() {
    RenderObject? renderObject = _key.currentContext?.findRenderObject();
    if (renderObject == null) {
      return;
    }
    if (renderObject is RenderBox) {
      final size = renderObject.size;
      Offset pos = renderObject.localToGlobal(Offset.zero);
      gFFI.cursorModel.keyHelpToolsVisibilityChanged(
          Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height),
          widget.keyboardIsVisible);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.keyboardPanelOpen) {
      gFFI.cursorModel
          .keyHelpToolsVisibilityChanged(null, widget.keyboardIsVisible);
      return Offstage();
    }
    final hasModifierOn = inputModel.ctrl ||
        inputModel.alt ||
        inputModel.shift ||
        inputModel.command;

    if (!_pin && !hasModifierOn && !widget.requestShow) {
      gFFI.cursorModel
          .keyHelpToolsVisibilityChanged(null, widget.keyboardIsVisible);
      return Offstage();
    }
    final size = MediaQuery.of(context).size;

    final pi = gFFI.ffiModel.pi;
    final isMac = pi.platform == kPeerPlatformMacOS;
    final isWin = pi.platform == kPeerPlatformWindows;
    final isLinux = pi.platform == kPeerPlatformLinux;
    final modifiers = <Widget>[
      wrap('Ctrl ', () {
        setState(() => inputModel.ctrl = !inputModel.ctrl);
      }, active: inputModel.ctrl),
      wrap(' Alt ', () {
        setState(() => inputModel.alt = !inputModel.alt);
      }, active: inputModel.alt),
      wrap('Shift', () {
        setState(() => inputModel.shift = !inputModel.shift);
      }, active: inputModel.shift),
      wrap(isMac ? ' Cmd ' : ' Win ', () {
        setState(() => inputModel.command = !inputModel.command);
      }, active: inputModel.command),
    ];
    final keys = <Widget>[
      wrap(
          ' Fn ',
          () => setState(
                () {
                  _fn = !_fn;
                  if (_fn) {
                    _more = false;
                  }
                },
              ),
          active: _fn),
      wrap(
          '',
          () => setState(
                () => _pin = !_pin,
              ),
          active: _pin,
          icon: Icons.push_pin),
      wrap(
          ' ... ',
          () => setState(
                () {
                  _more = !_more;
                  if (_more) {
                    _fn = false;
                  }
                },
              ),
          active: _more),
    ];
    final fn = <Widget>[
      SizedBox(width: 9999),
    ];
    for (var i = 1; i <= 12; ++i) {
      final name = 'F$i';
      fn.add(wrap(name, () {
        inputModel.inputKey('VK_$name');
      }));
    }
    final more = <Widget>[
      SizedBox(width: 9999),
      wrap('Esc', () {
        inputModel.inputKey('VK_ESCAPE');
      }),
      wrap('Tab', () {
        inputModel.inputKey('VK_TAB');
      }),
      wrap('Home', () {
        inputModel.inputKey('VK_HOME');
      }),
      wrap('End', () {
        inputModel.inputKey('VK_END');
      }),
      wrap('Ins', () {
        inputModel.inputKey('VK_INSERT');
      }),
      wrap('Del', () {
        inputModel.inputKey('VK_DELETE');
      }),
      wrap('PgUp', () {
        inputModel.inputKey('VK_PRIOR');
      }),
      wrap('PgDn', () {
        inputModel.inputKey('VK_NEXT');
      }),
      // to-do: support PrtScr on Mac
      if (isWin || isLinux)
        wrap('PrtScr', () {
          inputModel.inputKey('VK_SNAPSHOT');
        }),
      if (isWin || isLinux)
        wrap('ScrollLock', () {
          inputModel.inputKey('VK_SCROLL');
        }),
      if (isWin || isLinux)
        wrap('Pause', () {
          inputModel.inputKey('VK_PAUSE');
        }),
      if (isWin || isLinux)
        // Maybe it's better to call it "Menu"
        // https://en.wikipedia.org/wiki/Menu_key
        wrap('Menu', () {
          inputModel.inputKey('Apps');
        }),
      wrap('Enter', () {
        inputModel.inputKey('VK_ENTER');
      }),
      SizedBox(width: 9999),
      wrap('', () {
        inputModel.inputKey('VK_LEFT');
      }, icon: Icons.keyboard_arrow_left),
      wrap('', () {
        inputModel.inputKey('VK_UP');
      }, icon: Icons.keyboard_arrow_up),
      wrap('', () {
        inputModel.inputKey('VK_DOWN');
      }, icon: Icons.keyboard_arrow_down),
      wrap('', () {
        inputModel.inputKey('VK_RIGHT');
      }, icon: Icons.keyboard_arrow_right),
      wrap(isMac ? 'Cmd+C' : 'Ctrl+C', () {
        sendPrompt(isMac, 'VK_C');
      }),
      wrap(isMac ? 'Cmd+V' : 'Ctrl+V', () {
        sendPrompt(isMac, 'VK_V');
      }),
      wrap(isMac ? 'Cmd+S' : 'Ctrl+S', () {
        sendPrompt(isMac, 'VK_S');
      }),
    ];
    final space = size.width > 320 ? 4.0 : 2.0;
    // 500 ms is long enough for this widget to be built!
    Future.delayed(Duration(milliseconds: 500), () {
      _updateRect();
    });
    return Container(
        key: _key,
        color: Color(0xAA000000),
        padding: EdgeInsets.only(
            top: _keyboardVisibilityController.isVisible ? 24 : 4, bottom: 8),
        child: Wrap(
          spacing: space,
          runSpacing: space,
          children: <Widget>[SizedBox(width: 9999)] +
              modifiers +
              keys +
              (_fn ? fn : []) +
              (_more ? more : []),
        ));
  }
}

class ImagePaint extends StatelessWidget {
  final FfiModel ffiModel;
  ImagePaint({Key? key, required this.ffiModel}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<ImageModel>(context);
    final c = Provider.of<CanvasModel>(context);
    var s = c.scale;
    if (ffiModel.isPeerLinux) {
      final displays = ffiModel.pi.getCurDisplays();
      if (displays.isNotEmpty) {
        s = s / displays[0].scale;
      }
    }
    if (s <= 0) s = 1.0;
    final adjust = c.getAdjustY();
    return CustomPaint(
      painter: ImagePainter(
          image: m.image, x: c.x / s, y: (c.y + adjust) / s, scale: s),
    );
  }
}

class CursorPaint extends StatelessWidget {
  late final String id;
  CursorPaint(this.id);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<CursorModel>(context);
    final c = Provider.of<CanvasModel>(context);
    final ffiModel = Provider.of<FfiModel>(context);
    final s = c.scale;
    double hotx = m.hotx;
    double hoty = m.hoty;
    var image = m.image;
    if (image == null) {
      if (preDefaultCursor.image != null) {
        image = preDefaultCursor.image;
        hotx = preDefaultCursor.image!.width / 2;
        hoty = preDefaultCursor.image!.height / 2;
      }
    }
    if (preForbiddenCursor.image != null &&
        !ffiModel.viewOnly &&
        !ffiModel.keyboard &&
        !ShowRemoteCursorState.find(id).value) {
      image = preForbiddenCursor.image;
      hotx = preForbiddenCursor.image!.width / 2;
      hoty = preForbiddenCursor.image!.height / 2;
    }
    if (image == null) {
      return Offstage();
    }

    final adjust = c.getAdjustY();
    if (isIOS || isAndroid) {
      // Keep remote cursor a constant, readable screen-space size on mobile
      // regardless of canvas zoom level, while keeping the hotspot exact.
      const mobileCursorLogicalSize = 24.0;
      final maxDim = image.width > image.height ? image.width : image.height;
      final s2 = maxDim > 0 ? mobileCursorLogicalSize / maxDim : 1.0;
      return CustomPaint(
        painter: ImagePainter(
          image: image,
          x: (m.x * s + c.x) / s2 - hotx,
          y: (m.y * s + c.y + adjust) / s2 - hoty,
          scale: s2,
        ),
      );
    }

    final minSize = 12.0;
    double mins =
        minSize / (image.width > image.height ? image.width : image.height);
    double factor = 1.0;
    if (s < mins) {
      factor = s / mins;
    }
    final s2 = s < mins ? mins : s;
    return CustomPaint(
      painter: ImagePainter(
          image: image,
          x: (m.x - hotx) * factor + c.x / s2,
          y: (m.y - hoty) * factor + (c.y + adjust) / s2,
          scale: s2),
    );
  }
}

void showOptions(
    BuildContext context, String id, OverlayDialogManager dialogManager) async {
  var displays = <Widget>[];
  final pi = gFFI.ffiModel.pi;
  final image = gFFI.ffiModel.getConnectionImageText();
  if (image != null) {
    displays.add(Padding(padding: const EdgeInsets.only(top: 8), child: image));
  }
  final privacyModeState = PrivacyModeState.find(id);
  if (pi.displays.length > 1 &&
      pi.currentDisplay != kAllDisplayValue &&
      (privacyModeState.isEmpty ||
          allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value))) {
    final cur = pi.currentDisplay;
    final children = <Widget>[];
    final isDarkTheme = MyTheme.currentThemeMode() == ThemeMode.dark;
    final numColorSelected = Colors.white;
    final numColorUnselected = isDarkTheme ? Colors.grey : Colors.black87;
    // We can't use `Theme.of(context).primaryColor` here, the color is:
    // - light theme: 0xff2196f3 (Colors.blue)
    // - dark theme: 0xff212121 (the canvas color?)
    final numBgSelected =
        Theme.of(context).colorScheme.primary.withOpacity(0.6);
    for (var i = 0; i < pi.displays.length; ++i) {
      children.add(InkWell(
          onTap: () {
            if (i == cur) return;
            openMonitorInTheSameTab(i, gFFI, pi);
            gFFI.dialogManager.dismissAll();
          },
          child: Ink(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  border: Border.all(color: Theme.of(context).hintColor),
                  borderRadius: BorderRadius.circular(2),
                  color: i == cur ? numBgSelected : null),
              child: Center(
                  child: Text((i + 1).toString(),
                      style: TextStyle(
                          color:
                              i == cur ? numColorSelected : numColorUnselected,
                          fontWeight: FontWeight.bold))))));
    }
    displays.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          children: children,
        )));
  }
  if (displays.isNotEmpty) {
    displays.add(const Divider(color: MyTheme.border));
  }

  List<TRadioMenu<String>> viewStyleRadios =
      await toolbarViewStyle(context, id, gFFI);
  List<TRadioMenu<String>> imageQualityRadios =
      await toolbarImageQuality(context, id, gFFI);
  List<TRadioMenu<String>> codecRadios = await toolbarCodec(context, id, gFFI);
  List<TToggleMenu> cursorToggles = await toolbarCursor(context, id, gFFI);
  List<TToggleMenu> displayToggles =
      await toolbarDisplayToggle(context, id, gFFI);
  if (isMobile) {
    displayToggles.insert(
        0,
        TToggleMenu(
            child: Text(translate('Lock canvas')),
            value: gFFI.canvasModel.locked,
            onChanged: (value) => gFFI.canvasModel.setLocked(value == true)));
  }

  List<TToggleMenu> privacyModeList = [];
  if (!isIOS &&
      ((gFFI.ffiModel.pi.features.privacyMode && gFFI.ffiModel.keyboard) ||
          privacyModeState.isNotEmpty)) {
    privacyModeList = toolbarPrivacyMode(privacyModeState, context, id, gFFI);
    if (privacyModeList.length == 1) {
      displayToggles.add(privacyModeList[0]);
    }
  }

  dialogManager.show((setState, close, context) {
    var viewStyle =
        (viewStyleRadios.isNotEmpty ? viewStyleRadios[0].groupValue : '').obs;
    var imageQuality =
        (imageQualityRadios.isNotEmpty ? imageQualityRadios[0].groupValue : '')
            .obs;
    var codec = (codecRadios.isNotEmpty ? codecRadios[0].groupValue : '').obs;
    final radios = [
      for (var e in viewStyleRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            viewStyle.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) viewStyle.value = v;
                  }
                : null)),
      // Show custom scale controls when custom view style is selected
      Obx(() => viewStyle.value == kRemoteViewStyleCustom
          ? MobileCustomScaleControls(ffi: gFFI)
          : const SizedBox.shrink()),
      const Divider(color: MyTheme.border),
      for (var e in imageQualityRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            imageQuality.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) imageQuality.value = v;
                  }
                : null)),
      const Divider(color: MyTheme.border),
      for (var e in codecRadios)
        Obx(() => getRadio<String>(
            e.child,
            e.value,
            codec.value,
            e.onChanged != null
                ? (v) {
                    e.onChanged?.call(v);
                    if (v != null) codec.value = v;
                  }
                : null)),
      if (codecRadios.isNotEmpty) const Divider(color: MyTheme.border),
    ];
    final rxCursorToggleValues = cursorToggles.map((e) => e.value.obs).toList();
    final cursorTogglesList = cursorToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxCursorToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxCursorToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();

    final rxToggleValues = displayToggles.map((e) => e.value.obs).toList();
    final displayTogglesList = displayToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();
    final toggles = [
      ...cursorTogglesList,
      if (cursorToggles.isNotEmpty) const Divider(color: MyTheme.border),
      ...displayTogglesList,
    ];

    Widget privacyModeWidget = Offstage();
    if (privacyModeList.length > 1) {
      privacyModeWidget = ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: Text(translate('Privacy mode')),
        onTap: () => setPrivacyModeDialog(
            dialogManager, privacyModeList, privacyModeState),
      );
    }

    var popupDialogMenus = List<Widget>.empty(growable: true);
    final resolution = getResolutionMenu(gFFI, id);
    if (resolution != null) {
      popupDialogMenus.add(ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: resolution.child,
        onTap: () {
          close();
          resolution.onPressed?.call();
        },
      ));
    }
    final virtualDisplayMenu = getVirtualDisplayMenu(gFFI, id);
    if (virtualDisplayMenu != null) {
      popupDialogMenus.add(ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: virtualDisplayMenu.child,
        onTap: () {
          close();
          virtualDisplayMenu.onPressed?.call();
        },
      ));
    }
    if (popupDialogMenus.isNotEmpty) {
      popupDialogMenus.add(const Divider(color: MyTheme.border));
    }

    return CustomAlertDialog(
      content: Column(
          mainAxisSize: MainAxisSize.min,
          children: displays +
              radios +
              popupDialogMenus +
              toggles +
              [privacyModeWidget]),
    );
  }, clickMaskDismiss: true, backDismiss: true).then((value) {
    _disableAndroidSoftKeyboard();
  });
}

TTextMenu? getVirtualDisplayMenu(FFI ffi, String id) {
  if (isIOS || !showVirtualDisplayMenu(ffi)) {
    return null;
  }
  return TTextMenu(
    child: Text(translate("Virtual display")),
    onPressed: () {
      ffi.dialogManager.show((setState, close, context) {
        final children = getVirtualDisplayMenuChildren(ffi, id, close);
        return CustomAlertDialog(
          title: Text(translate('Virtual display')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: children,
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

TTextMenu? getResolutionMenu(FFI ffi, String id) {
  final ffiModel = ffi.ffiModel;
  final pi = ffiModel.pi;
  final resolutions = pi.resolutions;
  final display = pi.tryGetDisplayIfNotAllDisplay(display: pi.currentDisplay);

  final visible =
      ffiModel.keyboard && (resolutions.length > 1) && display != null;
  if (!visible) return null;

  return TTextMenu(
    child: Text(translate("Resolution")),
    onPressed: () {
      ffi.dialogManager.show((setState, close, context) {
        final children = resolutions
            .map((e) => getRadio<String>(
                  Text('${e.width}x${e.height}'),
                  '${e.width}x${e.height}',
                  '${display.width}x${display.height}',
                  (value) {
                    close();
                    bind.sessionChangeResolution(
                      sessionId: ffi.sessionId,
                      display: pi.currentDisplay,
                      width: e.width,
                      height: e.height,
                    );
                  },
                ))
            .toList();
        return CustomAlertDialog(
          title: Text(translate('Resolution')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: children,
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

void sendPrompt(bool isMac, String key) {
  final old = isMac ? gFFI.inputModel.command : gFFI.inputModel.ctrl;
  if (isMac) {
    gFFI.inputModel.command = true;
  } else {
    gFFI.inputModel.ctrl = true;
  }
  gFFI.inputModel.inputKey(key);
  if (isMac) {
    gFFI.inputModel.command = old;
  } else {
    gFFI.inputModel.ctrl = old;
  }
}

class FABLocation extends FloatingActionButtonLocation {
  FloatingActionButtonLocation location;
  double offsetX;
  double offsetY;
  FABLocation(this.location, this.offsetX, this.offsetY);

  @override
  Offset getOffset(ScaffoldPrelayoutGeometry scaffoldGeometry) {
    final offset = location.getOffset(scaffoldGeometry);
    return Offset(offset.dx + offsetX, offset.dy + offsetY);
  }
}
