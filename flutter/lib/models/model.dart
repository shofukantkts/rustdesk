import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bot_toast/bot_toast.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/mobile/widgets/ios_host_groups.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/cm_file_model.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/group_model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/printer_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/terminal_model.dart';
import 'package:flutter_hbb/models/ios_channel_fallback.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/ios_cursor_size.dart';
import 'package:flutter_hbb/utils/ios_canvas_geometry.dart';
import 'package:flutter_hbb/utils/remote_display_scale.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;
import 'package:tuple/tuple.dart';
import 'package:image/image.dart' as img2;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';
import 'package:window_manager/window_manager.dart';
import 'package:file_picker/file_picker.dart';
import 'package:vector_math/vector_math.dart' show Vector2;

import '../common.dart';
import '../utils/image.dart' as img;
import '../common/widgets/dialog.dart';
import 'input_model.dart';
import 'platform_model.dart';
import 'package:flutter_hbb/utils/scale.dart';

import 'package:flutter_hbb/generated_bridge.dart'
    if (dart.library.html) 'package:flutter_hbb/web/bridge.dart';
import 'package:flutter_hbb/native/custom_cursor.dart'
    if (dart.library.html) 'package:flutter_hbb/web/custom_cursor.dart';

typedef HandleMsgBox = Function(Map<String, dynamic> evt, String id);
typedef ReconnectHandle = Function(OverlayDialogManager, SessionID, bool);
final _constSessionId = Uuid().v4obj();
// Empirical restart reconnect cadence: keep the last frame briefly and retry quickly.
const _restartReconnectSilentDelaySecs = 5;

class CachedPeerData {
  Map<String, dynamic> updatePrivacyMode = {};
  Map<String, dynamic> peerInfo = {};
  List<Map<String, dynamic>> cursorDataList = [];
  Map<String, dynamic> lastCursorId = {};
  Map<String, bool> permissions = {};

  bool secure = false;
  bool direct = false;
  String streamType = '';

  CachedPeerData();

  @override
  String toString() {
    return jsonEncode({
      'updatePrivacyMode': updatePrivacyMode,
      'peerInfo': peerInfo,
      'cursorDataList': cursorDataList,
      'lastCursorId': lastCursorId,
      'permissions': permissions,
      'secure': secure,
      'direct': direct,
      'streamType': streamType,
    });
  }

  static CachedPeerData? fromString(String s) {
    try {
      final map = jsonDecode(s);
      final data = CachedPeerData();
      data.updatePrivacyMode = map['updatePrivacyMode'];
      data.peerInfo = map['peerInfo'];
      for (final cursorData in map['cursorDataList']) {
        data.cursorDataList.add(cursorData);
      }
      data.lastCursorId = map['lastCursorId'];
      map['permissions'].forEach((key, value) {
        data.permissions[key] = value;
      });
      data.secure = map['secure'];
      data.direct = map['direct'];
      data.streamType = map['streamType'];
      return data;
    } catch (e) {
      debugPrint('Failed to parse CachedPeerData: $e');
      return null;
    }
  }
}

/// Validates a non-cache iOS `peer_info` event against the current Rust round
/// and ends the channel fallback plan as soon as it is accepted. This runs
/// before any await in [FfiModel.handlePeerInfo] so option loading can never
/// leave the plan's budget timer armed on an already-logged-in page.
bool acceptIosPeerInfoForFallback({
  required SessionID sessionId,
  required int sessionGeneration,
  required int? eventRound,
  required int rustConnectionRound,
  required bool awaitingRustReady,
  bool direct = false,
  String streamType = '',
}) {
  if (eventRound == null) return false;
  if (awaitingRustReady && eventRound <= rustConnectionRound) return false;
  if (eventRound != rustConnectionRound) return false;
  IosChannelFallbackCoordinator.instance.onPeerInfoSuccess(
    sessionId: sessionId,
    round: eventRound,
    direct: direct,
    streamType: streamType,
    sessionGeneration: sessionGeneration,
  );
  return true;
}

bool isIosSecurityFailureRoundCurrent({
  required int? eventRound,
  required int rustActiveRound,
}) {
  return eventRound != null &&
      rustActiveRound > 0 &&
      eventRound == rustActiveRound;
}

bool isIosStaleMsgBoxRound({
  required bool ios,
  required int? eventRound,
  required int rustActiveRound,
}) {
  if (!ios || eventRound == null || rustActiveRound <= 0) return false;
  return eventRound != rustActiveRound;
}

/// iOS msgbox events that can cancel or replace the reconnect timers, trigger
/// an automatic reconnect, or terminate the current attempt.
bool isIosReconnectControlMsgBox({
  required String type,
  required String title,
  required String text,
  required Object? failureReason,
  required bool reportedHasRetry,
}) {
  return isIosConnectionFailureOrReconnectControlMsgBox(
        type: type,
        title: title,
        reportedHasRetry: reportedHasRetry,
      ) ||
      isIosMsgBoxSecurityFailure(
        failureReason: failureReason,
        type: type,
        title: title,
        text: text,
        reportedHasRetry: reportedHasRetry,
      );
}

/// Non-security reconnect-control events that a terminal security round must
/// consume instead of showing, so a trailing reset cannot replace the security
/// error dialog it follows.
bool isIosTerminatedSecurityRoundConsumedMsgBox({
  required String type,
  required String title,
}) {
  return type == 'restarting' ||
      type == 'restarting-show' ||
      type == 'relay-hint' ||
      type == 'relay-hint2' ||
      (type == 'error' && title == 'Connection Error');
}

/// Reconnect control events must carry the exact round that is currently
/// dialing. A missing round is never trusted, so legacy round-less events
/// cannot overwrite the state of a newer round.
bool isIosReconnectControlRoundCurrent({
  required int? eventRound,
  required int rustActiveRound,
}) {
  return eventRound != null &&
      rustActiveRound > 0 &&
      eventRound == rustActiveRound;
}

bool resolveMsgBoxHasRetryForPlatform({
  required bool ios,
  required Object? failureReason,
  required String type,
  required String title,
  required String text,
  required bool reportedHasRetry,
  required bool Function(String type, String title, String text)
      shouldAutoRetryOnOffline,
}) {
  if (!ios) {
    return reportedHasRetry || shouldAutoRetryOnOffline(type, title, text);
  }
  return resolveIosMsgBoxHasRetry(
    failureReason: failureReason,
    type: type,
    title: title,
    text: text,
    reportedHasRetry: reportedHasRetry,
    shouldAutoRetryOnOffline: shouldAutoRetryOnOffline,
  );
}

class FfiModel with ChangeNotifier {
  CachedPeerData cachedPeerData = CachedPeerData();
  PeerInfo _pi = PeerInfo();
  int? lastUserDisplay;
  int? pendingMonitorRestore;
  Timer? _pendingRestoreTimer;
  Rect? _rect;

  var _inputBlocked = false;
  final _permissions = <String, bool>{};
  bool? _secure;
  bool? _direct;
  bool _touchMode = false;
  late VirtualMouseMode virtualMouseMode;
  Timer? _timer;
  Timer? _restartReconnectDelayTimer;
  var _reconnects = 1;
  DateTime? _offlineReconnectStartTime;
  bool _androidDocumentPickerActive = false;
  bool _androidDocumentPickerInterruptedConnection = false;
  bool _iosDocumentPickerActive = false;
  bool _iosDocumentPickerSuppressedInactive = false;
  bool isIosPipActive = false;
  bool _iosAppBackgrounded = false;
  int _iosReconnectEpoch = 0;
  int _connectionRound = 0;
  int _rustConnectionRound = 0;
  int _rustActiveRound = 0;
  int? _iosTerminatedSecurityRoundGeneration;
  int? _iosTerminatedSecurityRound;
  int _connectionRoundAtRustReady = 0;
  bool _iosAwaitingRustReady = false;
  int _peerInfoRustRound = 0;
  Timer? _iosReconnectLoadingTimer;
  bool _iosReconnectPending = false;
  bool _iosBackgroundInterruptedConnection = false;
  bool _iosSuppressReconnectDialog = false;
  DateTime? _iosLastResumedAt;
  bool _iosConnectHapticSent = false;
  int _peerInfoOptionAwaits = 0;
  static const int _relayHintMaxDirectRetries = 2;
  static const int _relayHintMaxBackoffSeconds = 8;
  int _relayHintDirectRetries = 0;
  Timer? _relayHintRetryTimer;
  bool _viewOnly = false;
  bool _showMyCursor = false;
  WeakReference<FFI> parent;
  late final SessionID sessionId;

  RxBool waitForImageDialogShow = true.obs;
  Timer? waitForImageTimer;
  RxBool waitForFirstImage = true.obs;
  bool isRefreshing = false;

  Timer? timerScreenshot;

  int get iosReconnectEpoch => _iosReconnectEpoch;
  int get connectionRound => _connectionRound;
  int get rustConnectionRound => _rustConnectionRound;
  int get rustActiveRound => _rustActiveRound;
  bool get isIosAwaitingRustReady => _iosAwaitingRustReady;

  bool get isPeerInfoReadyForCurrentRound =>
      _rustConnectionRound > 0 &&
      _connectionRound == _connectionRoundAtRustReady &&
      _peerInfoRustRound == _rustConnectionRound;

  bool isRustRoundCurrent(int round) =>
      _rustConnectionRound > 0 &&
      round == _rustConnectionRound &&
      _connectionRound == _connectionRoundAtRustReady;

  void bumpConnectionRound() {
    _connectionRound++;
  }

  void resetConnectionRoundsForNewSession() {
    _rustConnectionRound = 0;
    _rustActiveRound = 0;
    _resetIosTerminatedSecurityRound();
    _connectionRoundAtRustReady = 0;
    _iosAwaitingRustReady = false;
  }

  /// Records a reconnect request without advancing the Rust round. Rust is
  /// the single source of truth for the connection round and may ignore a
  /// duplicate reconnect request while it is still connecting.
  void onSessionReconnectRequested() {
    bumpConnectionRound();
    _iosAwaitingRustReady = true;
  }

  void _bumpIosReconnectEpoch() {
    _iosReconnectEpoch++;
    parent.target?.qualityMonitorModel.resetRound();
    notifyListeners();
  }

  int get _sessionGeneration => parent.target?.sessionGeneration ?? 0;

  void _resetIosTerminatedSecurityRound() {
    _iosTerminatedSecurityRoundGeneration = null;
    _iosTerminatedSecurityRound = null;
  }

  /// Remembers the (session generation, Rust round) whose attempt already
  /// ended in a terminal security failure. Later events from that same attempt
  /// (for example a trailing EOF reset) must never restart automatic reconnect.
  void _markIosTerminatedSecurityRound(int generation) {
    _iosTerminatedSecurityRoundGeneration = generation;
    _iosTerminatedSecurityRound = _rustActiveRound;
  }

  bool _isIosTerminatedSecurityRoundCurrent(int generation, {int? round}) {
    final terminatedGeneration = _iosTerminatedSecurityRoundGeneration;
    final terminatedRound = _iosTerminatedSecurityRound;
    if (terminatedGeneration == null || terminatedRound == null) return false;
    if (terminatedGeneration != generation ||
        terminatedRound != _rustActiveRound) {
      _resetIosTerminatedSecurityRound();
      return false;
    }
    return round == null || round == terminatedRound;
  }

  bool _isSessionCurrent(int generation) {
    final target = parent.target;
    return target != null &&
        !target.closed &&
        target.sessionGeneration == generation;
  }

  bool _isInsecureMsgBox(Map<String, dynamic> evt) {
    final type = evt['type'];
    return type is String && type.contains('insecure-connection');
  }

  void _logIosMsgBox(String stage, SessionID sessionId, Map<String, dynamic> evt,
      {String? reason}) {
    if (!isIOS) return;
    final insecure = _isInsecureMsgBox(evt);
    if (!kDebugMode && !insecure) return;
    final suffix = reason == null ? '' : ' reason=$reason';
    debugPrint('iOS msgbox[$stage] session=$sessionId '
        'type=${evt['type']} title=${evt['title']}$suffix');
  }

  Rect? get rect => _rect;
  bool get isOriginalResolutionSet =>
      _pi.tryGetDisplayIfNotAllDisplay()?.isOriginalResolutionSet ?? false;
  bool get isVirtualDisplayResolution =>
      _pi.tryGetDisplayIfNotAllDisplay()?.isVirtualDisplayResolution ?? false;
  bool get isOriginalResolution =>
      _pi.tryGetDisplayIfNotAllDisplay()?.isOriginalResolution ?? false;

  Map<String, bool> get permissions => _permissions;
  setPermissions(Map<String, bool> permissions) {
    _permissions.clear();
    _permissions.addAll(permissions);
  }

  bool? get secure => _secure;

  bool? get direct => _direct;

  PeerInfo get pi => _pi;

  bool get inputBlocked => _inputBlocked;

  bool get touchMode => _touchMode;

  bool get isPeerAndroid => _pi.platform == kPeerPlatformAndroid;
  bool get isPeerMobile => isPeerAndroid;

  bool get isPeerLinux => _pi.platform == kPeerPlatformLinux;

  bool get viewOnly => _viewOnly;
  bool get showMyCursor => _showMyCursor;

  set inputBlocked(v) {
    _inputBlocked = v;
  }

  FfiModel(this.parent) {
    clear();
    sessionId = parent.target!.sessionId;
    cachedPeerData.permissions = _permissions;
    virtualMouseMode = VirtualMouseMode(this);
  }

  Rect? globalDisplaysRect() => _getDisplaysRect(_pi.displays, true);
  Rect? displaysRect() => _getDisplaysRect(_pi.getCurDisplays(), false);
  Rect? _getDisplaysRect(List<Display> displays, bool useDisplayScale) {
    if (displays.isEmpty) {
      return null;
    }
    if (isPeerLinux) {
      useDisplayScale = true;
    }
    int scale(int len, double s) {
      if (useDisplayScale) {
        return len.toDouble() ~/ s;
      } else {
        return len;
      }
    }

    double l = displays[0].x;
    double t = displays[0].y;
    double r = displays[0].x + scale(displays[0].width, displays[0].scale);
    double b = displays[0].y + scale(displays[0].height, displays[0].scale);
    for (var display in displays.sublist(1)) {
      l = min(l, display.x);
      t = min(t, display.y);
      r = max(r, display.x + scale(display.width, display.scale));
      b = max(b, display.y + scale(display.height, display.scale));
    }
    return Rect.fromLTRB(l, t, r, b);
  }

  toggleTouchMode() {
    if (!isPeerAndroid) {
      _touchMode = !_touchMode;
      notifyListeners();
    }
  }

  updatePermission(Map<String, dynamic> evt, String id) {
    final round = int.tryParse(evt['round']?.toString() ?? '');
    if (round != null && round < _rustConnectionRound) return;
    if (_iosAwaitingRustReady &&
        (round == null || round <= _rustConnectionRound)) {
      return;
    }

    // Track previous keyboard permission to detect revocation.
    final hadKeyboardPerm = _permissions['keyboard'] != false;

    evt.forEach((k, v) {
      if (k == 'name' || k == 'round' || k.isEmpty) return;
      _permissions[k] = v == 'true';
    });
    // Only inited at remote page
    if (parent.target?.connType == ConnType.defaultConn) {
      KeyboardEnabledState.find(id).value = _permissions['keyboard'] != false;
    }

    // If keyboard permission was revoked while relative mouse mode is active,
    // forcefully disable relative mouse mode to prevent the user from being trapped.
    final hasKeyboardPerm = _permissions['keyboard'] != false;
    if (hadKeyboardPerm && !hasKeyboardPerm) {
      final inputModel = parent.target?.inputModel;
      if (inputModel != null && inputModel.relativeMouseMode.value) {
        inputModel.setRelativeMouseMode(false);
        showToast(translate('rel-mouse-permission-lost-tip'));
      }
    }

    debugPrint('updatePermission: $_permissions');
    notifyListeners();
  }

  bool get keyboard => _permissions['keyboard'] != false;

  clear() {
    _pi = PeerInfo();
    lastUserDisplay = null;
    _cancelPendingMonitorRestore();
    _secure = null;
    _direct = null;
    _inputBlocked = false;
    _timer?.cancel();
    _timer = null;
    _androidDocumentPickerActive = false;
    _androidDocumentPickerInterruptedConnection = false;
    _iosDocumentPickerActive = false;
    _iosDocumentPickerSuppressedInactive = false;
    isIosPipActive = false;
    _iosBackgroundInterruptedConnection = false;
    _iosAwaitingRustReady = false;
    _resetIosTerminatedSecurityRound();
    _bumpIosReconnectEpoch();
    _iosReconnectLoadingTimer?.cancel();
    _iosReconnectLoadingTimer = null;
    _iosReconnectPending = false;
    _iosSuppressReconnectDialog = false;
    _iosAppBackgrounded = false;
    _iosLastResumedAt = null;
    _iosConnectHapticSent = false;
    _peerInfoOptionAwaits = 0;
    _peerInfoRustRound = 0;
    resetRestartReconnectState();
    _resetRelayHintRetry();
    clearPermissions();
    waitForImageTimer?.cancel();
    waitForImageTimer = null;
    timerScreenshot?.cancel();
  }

  setConnectionType(
      String peerId, bool secure, bool direct, String streamType) {
    cachedPeerData.secure = secure;
    cachedPeerData.direct = direct;
    cachedPeerData.streamType = streamType;
    _secure = secure;
    _direct = direct;
    try {
      var connectionType = ConnectionTypeState.find(peerId);
      connectionType.setSecure(secure);
      connectionType.setDirect(direct);
      connectionType.setStreamType(streamType);
    } catch (e) {
      //
    }
  }

  void handleConnectionReadyEvent(Map<String, dynamic> evt, String peerId) {
    final round = int.tryParse(evt['round']?.toString() ?? '');
    if (round != null && round < _rustConnectionRound) return;
    if (_iosAwaitingRustReady &&
        (round == null || round <= _rustConnectionRound)) {
      return;
    }
    if (isIOS && round != null && round > _rustActiveRound) {
      _rustActiveRound = round;
      _resetIosTerminatedSecurityRound();
    }
    var resetQualitySamples = round == null;
    if (round != null && round >= _rustConnectionRound) {
      resetQualitySamples = round != _rustConnectionRound ||
          _iosAwaitingRustReady ||
          _connectionRound != _connectionRoundAtRustReady;
      _rustConnectionRound = round;
      _connectionRoundAtRustReady = _connectionRound;
      _iosAwaitingRustReady = false;
      parent.target?.fileModel.fileFetcher.setConnectionRound(round);
      notifyListeners();
    }
    setConnectionType(peerId, evt['secure'] == 'true', evt['direct'] == 'true',
        evt['stream_type'] ?? '');
    resetRestartReconnectState();
    if (resetQualitySamples) {
      parent.target?.qualityMonitorModel.resetRound();
    }
  }

  void handleConnectionRoundEvent(Map<String, dynamic> evt, {bool? ios}) {
    if (!(ios ?? isIOS)) return;
    final round = int.tryParse(evt['round']?.toString() ?? '');
    if (round == null || round <= 0) return;
    if (round > _rustActiveRound) {
      _rustActiveRound = round;
      _resetIosTerminatedSecurityRound();
    }
  }

  Widget? getConnectionImageText() {
    if (secure == null || direct == null) {
      return null;
    } else {
      final icon =
          '${secure == true ? 'secure' : 'insecure'}${direct == true ? '' : '_relay'}';
      final iconWidget =
          SvgPicture.asset('assets/$icon.svg', width: 48, height: 48);
      String connectionText =
          getConnectionText(secure!, direct!, cachedPeerData.streamType);
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          iconWidget,
          SizedBox(height: 4),
          Text(
            connectionText,
            style: TextStyle(fontSize: 12),
            textAlign: TextAlign.center,
          ),
        ],
      );
    }
  }

  clearPermissions() {
    _inputBlocked = false;
    _permissions.clear();
  }

  handleCachedPeerData(CachedPeerData data, String peerId) async {
    handleMsgBox({
      'type': 'success',
      'title': 'Successful',
      'text': kMsgboxTextWaitingForImage,
      'link': '',
    }, sessionId, peerId);
    updatePrivacyMode(data.updatePrivacyMode, sessionId, peerId);
    setConnectionType(peerId, data.secure, data.direct, data.streamType);
    await handlePeerInfo(data.peerInfo, peerId, true);
    for (final element in data.cursorDataList) {
      await handleCursorData(element);
    }
    if (data.lastCursorId.isNotEmpty) {
      updateLastCursorId(data.lastCursorId);
      handleCursorId(data.lastCursorId);
    }
  }

  // todo: why called by two position
  StreamEventHandler startEventListener(SessionID sessionId, String peerId,
      {int? generation, JobController? jobController}) {
    return (evt) async {
      final target = parent.target;
      if (target == null) {
        return;
      }
      final name = evt['name'];
      if (name == 'session_io_closed') {
        if (isIOS && generation != null) {
          final sid = parseIosMobileSessionId(evt['session_id']) ?? sessionId;
          notifyIosMobileSessionIoClosed(sid, sessionGeneration: generation);
        }
        return;
      }
      final isStaleGeneration =
          generation != null && generation != target.sessionGeneration;
      if (isStaleGeneration || target.closed) {
        // A closing page or an exited round still needs its job settlement
        // events routed to the receiver captured when its stream was created.
        if (name == 'job_cancel_ack' ||
            name == 'job_done' ||
            name == 'job_error') {
          final jobs = jobController ?? target.fileModel.jobController;
          if (name == 'job_cancel_ack') {
            jobs.handleJobCancelAck(evt);
          } else if (name == 'job_done') {
            await jobs.jobDone(evt);
          } else {
            jobs.jobError(evt);
          }
        }
        return;
      }
      final eventGeneration = generation ?? target.sessionGeneration;
      if (name == 'msgbox') {
        handleMsgBox(evt, sessionId, peerId);
      } else if (name == 'toast') {
        handleToast(evt, sessionId, peerId);
      } else if (name == 'set_multiple_windows_session') {
        handleMultipleWindowsSession(evt, sessionId, peerId);
      } else if (name == 'peer_info') {
        handlePeerInfo(evt, peerId, false);
      } else if (name == 'sync_peer_info') {
        handleSyncPeerInfo(evt, sessionId, peerId);
      } else if (name == 'sync_platform_additions') {
        handlePlatformAdditions(evt, sessionId, peerId);
      } else if (name == 'connection_ready') {
        handleConnectionReadyEvent(evt, peerId);
      } else if (name == 'connection_round') {
        handleConnectionRoundEvent(evt);
      } else if (name == 'switch_display') {
        // switch display is kept for backward compatibility
        handleSwitchDisplay(evt, sessionId, peerId);
      } else if (name == 'cursor_data') {
        await handleCursorData(evt);
        if (!_isSessionCurrent(eventGeneration)) return;
      } else if (name == 'cursor_id') {
        updateLastCursorId(evt);
        handleCursorId(evt);
      } else if (name == 'cursor_position') {
        await parent.target?.cursorModel.updateCursorPosition(evt, peerId);
        if (!_isSessionCurrent(eventGeneration)) return;
      } else if (name == 'clipboard') {
        Clipboard.setData(ClipboardData(text: evt['content']));
      } else if (name == 'permission') {
        updatePermission(evt, peerId);
      } else if (name == 'chat_client_mode') {
        parent.target?.chatModel
            .receive(ChatModel.clientModeID, evt['text'] ?? '');
      } else if (name == 'chat_server_mode') {
        parent.target?.chatModel
            .receive(int.parse(evt['id'] as String), evt['text'] ?? '');
      } else if (name == 'terminal_response') {
        parent.target?.routeTerminalResponse(evt);
      } else if (name == 'file_dir') {
        parent.target?.fileModel.receiveFileDir(evt);
      } else if (name == 'empty_dirs') {
        parent.target?.fileModel.receiveEmptyDirs(evt);
      } else if (name == 'job_progress') {
        parent.target?.fileModel.jobController.tryUpdateJobProgress(evt);
      } else if (name == 'job_done') {
        bool? refresh =
            await parent.target?.fileModel.jobController.jobDone(evt);
        if (!_isSessionCurrent(eventGeneration)) return;
        if (refresh == true) {
          // many job done for delete directory
          // todo: refresh may not work when confirm delete local directory
          parent.target?.fileModel.refreshAll();
        }
      } else if (name == 'job_error') {
        parent.target?.fileModel.handleJobError(evt);
      } else if (name == 'job_cancel_ack') {
        parent.target?.fileModel.handleJobCancelAck(evt);
      } else if (name == 'override_file_confirm') {
        parent.target?.fileModel.postOverrideFileConfirm(evt);
      } else if (name == 'load_last_job') {
        parent.target?.fileModel.jobController.loadLastJob(evt);
      } else if (name == 'update_folder_files') {
        parent.target?.fileModel.jobController.updateFolderFiles(evt);
      } else if (name == 'add_connection') {
        parent.target?.serverModel.addConnection(evt);
      } else if (name == 'on_client_remove') {
        parent.target?.serverModel.onClientRemove(evt);
      } else if (name == 'update_quality_status') {
        parent.target?.qualityMonitorModel.updateQualityStatus(evt);
      } else if (name == 'update_block_input_state') {
        updateBlockInputState(evt, peerId);
      } else if (name == 'update_privacy_mode') {
        updatePrivacyMode(evt, sessionId, peerId);
      } else if (name == 'show_elevation') {
        final show = evt['show'].toString() == 'true';
        parent.target?.serverModel.setShowElevation(show);
      } else if (name == 'cancel_msgbox') {
        cancelMsgBox(evt, sessionId);
      } else if (name == 'switch_back') {
        final peer_id = evt['peer_id'].toString();
        await bind.sessionSwitchSides(sessionId: sessionId);
        if (!_isSessionCurrent(eventGeneration)) return;
        closeConnection(id: peer_id);
      } else if (name == 'portable_service_running') {
        _handlePortableServiceRunning(peerId, evt);
      } else if (name == 'on_url_scheme_received') {
        // currently comes from "_url" ipc of mac and dbus of linux
        onUrlSchemeReceived(evt);
      } else if (name == 'on_voice_call_waiting') {
        // Waiting for the response from the peer.
        parent.target?.chatModel.onVoiceCallWaiting();
      } else if (name == 'on_voice_call_started') {
        // Voice call is connected.
        parent.target?.chatModel.onVoiceCallStarted();
      } else if (name == 'on_voice_call_closed') {
        // Voice call is closed with reason.
        final reason = evt['reason'].toString();
        parent.target?.chatModel.onVoiceCallClosed(reason);
      } else if (name == 'on_voice_call_incoming') {
        // Voice call is requested by the peer.
        parent.target?.chatModel.onVoiceCallIncoming();
      } else if (name == 'update_voice_call_state') {
        parent.target?.serverModel.updateVoiceCallState(evt);
      } else if (name == 'fingerprint') {
        FingerprintState.find(peerId).value = evt['fingerprint'] ?? '';
      } else if (name == "sync_peer_hash_password_to_personal_ab") {
        if (desktopType == DesktopType.main || isWeb || isMobile) {
          final id = evt['id'];
          final hash = evt['hash'];
          if (id != null && hash != null) {
            gFFI.abModel
                .changePersonalHashPassword(id.toString(), hash.toString());
          }
        }
      } else if (name == "cm_file_transfer_log") {
        if (isDesktop) {
          gFFI.cmFileModel.onFileTransferLog(evt);
        }
      } else if (name == 'sync_peer_option') {
        _handleSyncPeerOption(evt, peerId);
      } else if (name == 'follow_current_display') {
        handleFollowCurrentDisplay(evt, sessionId, peerId);
      } else if (name == 'use_texture_render') {
        _handleUseTextureRender(evt, sessionId, peerId);
      } else if (name == "selected_files") {
        if (isWeb) {
          parent.target?.fileModel.onSelectedFiles(evt);
        }
      } else if (name == "send_emptry_dirs") {
        if (isWeb) {
          parent.target?.fileModel.sendEmptyDirs(evt);
        }
      } else if (name == "record_status") {
        if (desktopType == DesktopType.remote ||
            desktopType == DesktopType.viewCamera ||
            isMobile) {
          parent.target?.recordingModel.updateStatus(evt['start'] == 'true');
        }
      } else if (name == "printer_request") {
        _handlePrinterRequest(evt, sessionId, peerId);
      } else if (name == 'screenshot') {
        _handleScreenshot(evt, sessionId, peerId);
      } else if (name == 'exit_relative_mouse_mode') {
        // Handle exit shortcut from rdev grab loop (Ctrl+Alt on Win/Linux, Cmd+G on macOS)
        parent.target?.inputModel.exitRelativeMouseModeWithKeyRelease();
      } else {
        debugPrint('Event is not handled in the fixed branch: $name');
      }
    };
  }

  _handleScreenshot(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    timerScreenshot?.cancel();
    timerScreenshot = null;
    final generation = _sessionGeneration;
    bool isOwnerValid() => _isSessionCurrent(generation);
    final msg = evt['msg'] ?? '';
    final msgBoxType = 'custom-nook-nocancel-hasclose';
    final msgBoxTitle = 'Take screenshot';
    final dialogManager = parent.target!.dialogManager;
    if (msg.isNotEmpty) {
      msgBox(sessionId, msgBoxType, msgBoxTitle, msg, '', dialogManager,
          isOwnerValid: isOwnerValid);
    } else {
      final msgBoxText = 'screenshot-action-tip';

      close() {
        dialogManager.dismissAll();
      }

      saveAs() {
        close();
        Future.delayed(Duration.zero, () async {
          final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          String? outputFile = await FilePicker.platform.saveFile(
            dialogTitle: '${translate('Save as')}...',
            fileName: 'screenshot_$ts.png',
            allowedExtensions: ['png'],
            type: FileType.custom,
          );
          if (outputFile == null) {
            bind.sessionHandleScreenshot(sessionId: sessionId, action: '2');
          } else {
            final res = await bind.sessionHandleScreenshot(
                sessionId: sessionId, action: '0:$outputFile');
            if (res.isNotEmpty) {
              msgBox(sessionId, 'custom-nook-nocancel-hasclose-error',
                  'Take screenshot', res, '', dialogManager,
                  isOwnerValid: isOwnerValid);
            }
          }
        });
      }

      copyToClipboard() {
        bind.sessionHandleScreenshot(sessionId: sessionId, action: '1');
        close();
      }

      cancel() {
        bind.sessionHandleScreenshot(sessionId: sessionId, action: '2');
        close();
      }

      final List<Widget> buttons = [
        dialogButton('${translate('Save as')}...', onPressed: saveAs),
        dialogButton('Copy to clipboard', onPressed: copyToClipboard),
        dialogButton('Cancel', onPressed: cancel),
      ];
      dialogManager.dismissAll();
      dialogManager.show(
        (setState, close, context) => CustomAlertDialog(
          title: null,
          content: SelectionArea(
              child: msgboxContent(msgBoxType, msgBoxTitle, msgBoxText)),
          actions: buttons,
        ),
        tag: '$msgBoxType-$msgBoxTitle-$msgBoxTitle',
      );
    }
  }

  _handlePrinterRequest(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    final id = evt['id'];
    final path = evt['path'];
    final dialogManager = parent.target!.dialogManager;
    dialogManager.show((setState, close, context) {
      PrinterOptions printerOptions = PrinterOptions.load();
      final saveSettings = mainGetLocalBoolOptionSync(kKeyPrinterSave).obs;
      final dontShowAgain = false.obs;
      final Rx<String> selectedPrinterName = printerOptions.printerName.obs;
      final printerNames = printerOptions.printerNames;
      final defaultOrSelectedGroupValue =
          (printerOptions.action == kValuePrinterIncomingJobDismiss
                  ? kValuePrinterIncomingJobDefault
                  : printerOptions.action)
              .obs;

      onRatioChanged(String? value) {
        defaultOrSelectedGroupValue.value =
            value ?? kValuePrinterIncomingJobDefault;
      }

      onSubmit() {
        final printerName = defaultOrSelectedGroupValue.isEmpty
            ? ''
            : selectedPrinterName.value;
        bind.sessionPrinterResponse(
            sessionId: sessionId, id: id, path: path, printerName: printerName);
        if (saveSettings.value || dontShowAgain.value) {
          bind.mainSetLocalOption(key: kKeyPrinterSelected, value: printerName);
          bind.mainSetLocalOption(
              key: kKeyPrinterIncomingJobAction,
              value: defaultOrSelectedGroupValue.value);
        }
        if (dontShowAgain.value) {
          mainSetLocalBoolOption(kKeyPrinterAllowAutoPrint, true);
        }
        close();
      }

      onCancel() {
        if (dontShowAgain.value) {
          bind.mainSetLocalOption(
              key: kKeyPrinterIncomingJobAction,
              value: kValuePrinterIncomingJobDismiss);
        }
        close();
      }

      final printerItemHeight = 30.0;
      final selectionAreaHeight =
          printerItemHeight * min(8.0, max(printerNames.length, 3.0));
      final content = Column(
        children: [
          Text(translate('print-incoming-job-confirm-tip')),
          Row(
            children: [
              Obx(() => Radio<String>(
                  value: kValuePrinterIncomingJobDefault,
                  groupValue: defaultOrSelectedGroupValue.value,
                  onChanged: onRatioChanged)),
              GestureDetector(
                  child: Text(translate('use-the-default-printer-tip')),
                  onTap: () => onRatioChanged(kValuePrinterIncomingJobDefault)),
            ],
          ),
          Column(
            children: [
              Row(children: [
                Obx(() => Radio<String>(
                    value: kValuePrinterIncomingJobSelected,
                    groupValue: defaultOrSelectedGroupValue.value,
                    onChanged: onRatioChanged)),
                GestureDetector(
                    child: Text(translate('use-the-selected-printer-tip')),
                    onTap: () =>
                        onRatioChanged(kValuePrinterIncomingJobSelected)),
              ]),
              SizedBox(
                height: selectionAreaHeight,
                width: 500,
                child: ListView.builder(
                    itemBuilder: (context, index) {
                      return Obx(() => GestureDetector(
                            child: Container(
                              decoration: BoxDecoration(
                                color: selectedPrinterName.value ==
                                        printerNames[index]
                                    ? (defaultOrSelectedGroupValue.value ==
                                            kValuePrinterIncomingJobSelected
                                        ? MyTheme.button
                                        : MyTheme.button.withOpacity(0.5))
                                    : Theme.of(context).cardColor,
                                borderRadius: BorderRadius.all(
                                  Radius.circular(5.0),
                                ),
                              ),
                              key: ValueKey(printerNames[index]),
                              height: printerItemHeight,
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Padding(
                                  padding: const EdgeInsets.only(left: 10.0),
                                  child: Text(
                                    printerNames[index],
                                    style: TextStyle(fontSize: 14),
                                  ),
                                ),
                              ),
                            ),
                            onTap: defaultOrSelectedGroupValue.value ==
                                    kValuePrinterIncomingJobSelected
                                ? () {
                                    selectedPrinterName.value =
                                        printerNames[index];
                                  }
                                : null,
                          ));
                    },
                    itemCount: printerNames.length),
              ),
            ],
          ),
          Row(
            children: [
              Obx(() => Checkbox(
                  value: saveSettings.value,
                  onChanged: (value) {
                    if (value != null) {
                      saveSettings.value = value;
                      mainSetLocalBoolOption(kKeyPrinterSave, value);
                    }
                  })),
              GestureDetector(
                  child: Text(translate('save-settings-tip')),
                  onTap: () {
                    saveSettings.value = !saveSettings.value;
                    mainSetLocalBoolOption(kKeyPrinterSave, saveSettings.value);
                  }),
            ],
          ),
          Row(
            children: [
              Obx(() => Checkbox(
                  value: dontShowAgain.value,
                  onChanged: (value) {
                    if (value != null) {
                      dontShowAgain.value = value;
                    }
                  })),
              GestureDetector(
                  child: Text(translate('dont-show-again-tip')),
                  onTap: () {
                    dontShowAgain.value = !dontShowAgain.value;
                  }),
            ],
          ),
        ],
      );
      return CustomAlertDialog(
        title: Text(translate('Incoming Print Job')),
        content: content,
        actions: [
          dialogButton('OK', onPressed: onSubmit),
          dialogButton('Cancel', onPressed: onCancel),
        ],
        onSubmit: onSubmit,
        onCancel: onCancel,
      );
    });
  }

  _handleUseTextureRender(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    parent.target?.imageModel.setUseTextureRender(evt['v'] == 'Y');
    waitForFirstImage.value = true;
    isRefreshing = true;
    showConnectedWaitingForImage(parent.target!.dialogManager, sessionId,
        'success', 'Successful', kMsgboxTextWaitingForImage);
  }

  _handleSyncPeerOption(Map<String, dynamic> evt, String peer) {
    final k = evt['k'];
    final v = evt['v'];
    if (k == kOptionToggleViewOnly) {
      setViewOnly(peer, v as bool);
    } else if (k == 'keyboard_mode') {
      parent.target?.inputModel.updateKeyboardMode();
    } else if (k == 'input_source') {
      stateGlobal.getInputSource(force: true);
    }
  }

  onUrlSchemeReceived(Map<String, dynamic> evt) {
    final url = evt['url'].toString().trim();
    if (url.startsWith(bind.mainUriPrefixSync()) &&
        handleUriLink(uriString: url)) {
      return;
    }
    switch (url) {
      case kUrlActionClose:
        debugPrint("closing all instances");
        Future.microtask(() async {
          await rustDeskWinManager.closeAllSubWindows();
          windowManager.close();
        });
        break;
      default:
        windowOnTop(null);
        break;
    }
  }

  /// Bind the event listener to receive events from the Rust core.
  updateEventListener(SessionID sessionId, String peerId) {
    platformFFI.setEventCallback(startEventListener(sessionId, peerId));
  }

  _handlePortableServiceRunning(String peerId, Map<String, dynamic> evt) {
    final running = evt['running'] == 'true';
    parent.target?.elevationModel.onPortableServiceRunning(running);
  }

  handleAliasChanged(Map<String, dynamic> evt) {
    if (!(isDesktop || isWebDesktop)) return;
    final String peerId = evt['id'];
    final String alias = evt['alias'];
    String label = getDesktopTabLabel(peerId, alias);
    final rxTabLabel = PeerStringOption.find(evt['id'], 'tabLabel');
    if (rxTabLabel.value != label) {
      rxTabLabel.value = label;
    }
  }

  Future<void> updateCurDisplay(SessionID sessionId,
      {updateCursorPos = false}) async {
    final newRect = displaysRect();
    if (newRect == null) {
      return;
    }
    if (newRect != _rect) {
      if (newRect.left != _rect?.left || newRect.top != _rect?.top) {
        parent.target?.cursorModel.updateDisplayOrigin(
            newRect.left, newRect.top,
            updateCursorPos: updateCursorPos);
      }
      _rect = newRect;
      // Await updateViewStyle to ensure view geometry is fully updated before
      // updating pointer lock center. This prevents stale center calculations.
      await parent.target?.canvasModel
          .updateViewStyle(refreshMousePos: updateCursorPos);
      _updateSessionWidthHeight(sessionId);

      // Keep pointer lock center in sync when using relative mouse mode.
      // Note: updatePointerLockCenter is async-safe (handles errors internally),
      // so we fire-and-forget here.
      final inputModel = parent.target?.inputModel;
      if (inputModel != null && inputModel.relativeMouseMode.value) {
        inputModel.updatePointerLockCenter();
      }
    }
  }

  handleSwitchDisplay(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    final display = int.parse(evt['display']);

    if (_pi.currentDisplay != kAllDisplayValue) {
      if (bind.peerGetSessionsCount(
              id: peerId, connType: parent.target!.connType.index) >
          1) {
        if (display != _pi.currentDisplay) {
          return;
        }
      }
      if (!_pi.isSupportMultiUiSession) {
        _pi.currentDisplay = display;
      }
      // If `isSupportMultiUiSession` is true, the switch display message should not be used to update current display.
      // It is only used to update the display info.
    }

    var newDisplay = Display();
    newDisplay.x = double.tryParse(evt['x']) ?? newDisplay.x;
    newDisplay.y = double.tryParse(evt['y']) ?? newDisplay.y;
    newDisplay.width = int.tryParse(evt['width']) ?? newDisplay.width;
    newDisplay.height = int.tryParse(evt['height']) ?? newDisplay.height;
    newDisplay.cursorEmbedded = int.tryParse(evt['cursor_embedded']) == 1;
    newDisplay.originalWidth = int.tryParse(
            evt['original_width'] ?? kInvalidResolutionValue.toString()) ??
        kInvalidResolutionValue;
    newDisplay.originalHeight = int.tryParse(
            evt['original_height'] ?? kInvalidResolutionValue.toString()) ??
        kInvalidResolutionValue;
    newDisplay._scale = _pi.scaleOfDisplay(display);
    _pi.displays[display] = newDisplay;

    if (!_pi.isSupportMultiUiSession || _pi.currentDisplay == display) {
      updateCurDisplay(sessionId);
    }

    if (!_pi.isSupportMultiUiSession) {
      try {
        CurrentDisplayState.find(peerId).value = display;
      } catch (e) {
        //
      }
    }

    if (!_pi.isSupportMultiUiSession || _pi.currentDisplay == display) {
      handleResolutions(peerId, evt['resolutions']);
    }
    notifyListeners();
  }

  cancelMsgBox(Map<String, dynamic> evt, SessionID sessionId) {
    if (parent.target == null) return;
    final dialogManager = parent.target!.dialogManager;
    final tag = '$sessionId-${evt['tag']}';
    dialogManager.dismissByTag(tag);
  }

  handleMultipleWindowsSession(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    if (parent.target == null) return;
    final dialogManager = parent.target!.dialogManager;
    final sessions = evt['windows_sessions'];
    final title = translate('Multiple Windows sessions found');
    final text = translate('Please select the session you want to connect to');
    final type = "";

    showWindowsSessionsDialog(
        type, title, text, dialogManager, sessionId, peerId, sessions);
  }

  /// Handle the message box event based on [evt] and [id].
  handleMsgBox(Map<String, dynamic> evt, SessionID sessionId, String peerId,
      {bool? ios}) {
    _logIosMsgBox('received', sessionId, evt);
    if (parent.target == null) {
      _logIosMsgBox('not_shown', sessionId, evt, reason: 'no_target');
      return;
    }
    final iosPlatform = ios ?? isIOS;
    final generation = _sessionGeneration;
    if (iosPlatform && !_isSessionCurrent(generation)) {
      _logIosMsgBox('not_shown', sessionId, evt, reason: 'stale_session');
      return;
    }
    final eventRound = int.tryParse(evt['round']?.toString() ?? '');
    if (isIosStaleMsgBoxRound(
      ios: iosPlatform,
      eventRound: eventRound,
      rustActiveRound: _rustActiveRound,
    )) {
      _logIosMsgBox('not_shown', sessionId, evt, reason: 'stale_round');
      return;
    }
    final dialogManager = parent.target!.dialogManager;
    final type = evt['type'];
    final title = evt['title'];
    final text = evt['text'];
    final link = evt['link'];
    final typeStr = type?.toString() ?? '';
    final titleStr = title?.toString() ?? '';
    final textStr = text?.toString() ?? '';
    final hasRetry = evt['hasRetry'] == 'true';
    final securityFailure = iosPlatform &&
        isIosMsgBoxSecurityFailure(
          failureReason: evt['failure_reason'],
          type: typeStr,
          title: titleStr,
          text: textStr,
          reportedHasRetry: hasRetry,
        );
    if (iosPlatform &&
        isIosReconnectControlMsgBox(
          type: typeStr,
          title: titleStr,
          text: textStr,
          failureReason: evt['failure_reason'],
          reportedHasRetry: hasRetry,
        ) &&
        !isIosReconnectControlRoundCurrent(
          eventRound: eventRound,
          rustActiveRound: _rustActiveRound,
        )) {
      _logIosMsgBox('not_shown', sessionId, evt,
          reason: 'reconnect_round_mismatch');
      return;
    }
    final terminatedSecurityRound = iosPlatform &&
        _isIosTerminatedSecurityRoundCurrent(generation, round: eventRound);
    if (securityFailure) {
      cancelPendingReconnectForSecurityFailure(
        true,
        eventRound: evt['round'],
        ios: iosPlatform,
      );
    } else if (terminatedSecurityRound) {
      _cancelIosPendingReconnect();
    }
    if (terminatedSecurityRound &&
        !securityFailure &&
        isIosTerminatedSecurityRoundConsumedMsgBox(
          type: typeStr,
          title: titleStr,
        )) {
      _logIosMsgBox('not_shown', sessionId, evt,
          reason: 'terminated_security_round');
      return;
    }
    final suppressReconnect = securityFailure || terminatedSecurityRound;

    if (iosPlatform) {
      final action = IosChannelFallbackCoordinator.instance.onMsgBoxEvent(
        sessionId: sessionId,
        generation: generation,
        round: evt['round'],
        failureReason: evt['failure_reason'],
        type: type?.toString() ?? '',
        title: title?.toString() ?? '',
      );
      if (action == IosChannelFallbackEventAction.consume) return;
      if (action == IosChannelFallbackEventAction.showManualChoice) {
        final candidate =
            IosChannelFallbackCoordinator.instance.pendingNextCandidate;
        if (candidate != null) {
          _showIosChannelFallbackDialog(
              dialogManager, sessionId, candidate);
          return;
        }
      }
    }

    // The peer-gone detector reconnects under `restarting-show` rather than an error title, so
    // it needs naming here too. By its own title, not the type: an explicitly restarted remote
    // device reaches the same type from a path this change does not touch.
    if (isAndroid &&
        _androidDocumentPickerActive &&
        (title == 'Connection Error' ||
            (type == 'restarting-show' && title == 'Connecting...'))) {
      _androidDocumentPickerInterruptedConnection = true;
      return;
    }

    // Disable relative mouse mode on any error-type message to ensure cursor is released.
    // This includes connection errors, session-ending messages, elevation errors, etc.
    // Safety: releasing pointer lock on errors prevents the user from being stuck.
    if (title == 'Connection Error' ||
        type == 'error' ||
        type == 'restarting' ||
        (type is String && type.contains('error'))) {
      parent.target?.inputModel.setRelativeMouseMode(false);
    }

    if (type == 're-input-password') {
      wrongPasswordDialog(sessionId, dialogManager, type, title, text);
    } else if (type == 'input-2fa') {
      enter2FaDialog(sessionId, dialogManager);
    } else if (type == 'input-password') {
      enterPasswordDialog(sessionId, dialogManager);
    } else if (type == 'terminal-admin-login') {
      enterUserLoginDialog(
          sessionId, dialogManager, 'terminal-admin-login-tip');
    } else if (type == 'terminal-admin-login-password') {
      enterUserLoginAndPasswordDialog(
          sessionId, dialogManager, 'terminal-admin-login-tip');
    } else if (type == 'restarting') {
      // Treat restart messages as reconnect control events. Rust still sends
      // title/text for legacy UI and translation reuse; Flutter keeps the last
      // frame briefly, then shows the Connecting overlay.
      if (suppressReconnect) {
        showMsgBox(sessionId, 'error', title, text, link, false, dialogManager);
      } else if (_restartReconnectDelayTimer == null) {
        _resetRelayHintRetry();
        parent.target?.inputModel.setRelativeMouseMode(false);
        _cancelPendingMonitorRestore();
        parent.target?.fileModel.beginRemoteSession();
        onSessionReconnectRequested();
        bind.sessionReconnect(sessionId: sessionId, forceRelay: false);
        clearPermissions();
        final generation = _sessionGeneration;
        // Retry once more after the silent window so restart reconnect attempts
        // are spaced by the empirical short cadence instead of only updating UI.
        _restartReconnectDelayTimer =
            Timer(Duration(seconds: _restartReconnectSilentDelaySecs), () {
          _restartReconnectDelayTimer = null;
          if (!_isSessionCurrent(generation)) {
            return;
          }
          reconnect(dialogManager, sessionId, false);
        });
      }
    } else if (type == 'restarting-show') {
      if (suppressReconnect) {
        showMsgBox(sessionId, 'error', title, text, link, false, dialogManager);
      } else {
        _restartReconnectDelayTimer?.cancel();
        _restartReconnectDelayTimer = null;
        _resetRelayHintRetry();
        reconnect(dialogManager, sessionId, false);
      }
    } else if (type == 'wait-remote-accept-nook') {
      showWaitAcceptDialog(sessionId, type, title, text, dialogManager);
    } else if (type == 'on-uac' || type == 'on-foreground-elevated') {
      showOnBlockDialog(sessionId, type, title, text, dialogManager);
    } else if (type == 'wait-uac') {
      showWaitUacDialog(sessionId, dialogManager, type);
    } else if (type == 'elevation-error') {
      showElevationError(sessionId, type, title, text, dialogManager);
    } else if (type == 'relay-hint' || type == 'relay-hint2') {
      if (suppressReconnect) {
        showMsgBox(sessionId, 'error', title, text, link, false, dialogManager);
      } else if (iosPlatform) {
        _handleIosRelayHint(dialogManager, sessionId);
      } else {
        showRelayHintDialog(sessionId, type, title, text, dialogManager, peerId);
      }
    } else if (text == kMsgboxTextWaitingForImage) {
      showConnectedWaitingForImage(dialogManager, sessionId, type, title, text);
    } else if (title == 'Privacy mode') {
      showPrivacyFailedDialog(
          sessionId, type, title, text, link, hasRetry, dialogManager);
    } else {
      final resolvedHasRetry = suppressReconnect
          ? false
          : resolveMsgBoxHasRetryForPlatform(
              ios: iosPlatform,
              failureReason: evt['failure_reason'],
              type: typeStr,
              title: titleStr,
              text: textStr,
              reportedHasRetry: hasRetry,
              shouldAutoRetryOnOffline: shouldAutoRetryOnOffline,
            );
      showMsgBox(sessionId, securityFailure ? 'error' : type, title, text, link,
          resolvedHasRetry, dialogManager);
    }
  }

  void resetRestartReconnectState() {
    _restartReconnectDelayTimer?.cancel();
    _restartReconnectDelayTimer = null;
  }

  void cancelPendingReconnectForSecurityFailure(bool securityFailure,
      {Object? eventRound, bool? ios}) {
    if (!securityFailure || !(ios ?? isIOS)) return;
    final round = int.tryParse(eventRound?.toString() ?? '');
    if (!isIosSecurityFailureRoundCurrent(
      eventRound: round,
      rustActiveRound: _rustActiveRound,
    )) {
      return;
    }
    _markIosTerminatedSecurityRound(_sessionGeneration);
    _cancelIosPendingReconnect();
  }

  void _cancelIosPendingReconnect() {
    _restartReconnectDelayTimer?.cancel();
    _restartReconnectDelayTimer = null;
    _timer?.cancel();
    _timer = null;
    cancelIosReconnectLoading(clearSuppress: true);
    _iosBackgroundInterruptedConnection = false;
  }

  @visibleForTesting
  void debugArmPendingReconnect(Timer timer) {
    _restartReconnectDelayTimer = timer;
    _iosBackgroundInterruptedConnection = true;
  }

  @visibleForTesting
  void debugArmBackoffReconnect(Timer timer) {
    _timer = timer;
  }

  @visibleForTesting
  void debugArmIosReconnectLoading(Timer timer) {
    _iosReconnectPending = true;
    _iosReconnectLoadingTimer = timer;
  }

  @visibleForTesting
  bool get debugHasPendingIosReconnectLoading =>
      _iosReconnectLoadingTimer?.isActive ?? false;

  @visibleForTesting
  void debugSetDisplayRect(Rect? rect) {
    _rect = rect;
  }

  @visibleForTesting
  bool get debugHasPendingRelayHintRetry =>
      _relayHintRetryTimer?.isActive ?? false;

  @visibleForTesting
  void debugSetRustRoundState({
    int? rustActiveRound,
    required int rustConnectionRound,
    required bool awaitingRustReady,
    required bool connectionRoundMatchesReady,
  }) {
    _rustActiveRound = rustActiveRound ?? rustConnectionRound;
    _rustConnectionRound = rustConnectionRound;
    _iosAwaitingRustReady = awaitingRustReady;
    _connectionRoundAtRustReady =
        connectionRoundMatchesReady ? _connectionRound : _connectionRound - 1;
  }

  @visibleForTesting
  bool get debugHasPendingAutomaticReconnect =>
      _restartReconnectDelayTimer != null ||
      _timer != null ||
      _iosBackgroundInterruptedConnection;

  void _resetRelayHintRetry() {
    _relayHintRetryTimer?.cancel();
    _relayHintRetryTimer = null;
    _relayHintDirectRetries = 0;
  }

  void _handleIosRelayHint(
      OverlayDialogManager dialogManager, SessionID sessionId) {
    final generation = _sessionGeneration;
    _relayHintRetryTimer?.cancel();
    _relayHintRetryTimer = null;
    if (_relayHintDirectRetries >= _relayHintMaxDirectRetries) {
      _relayHintDirectRetries = 0;
      reconnect(dialogManager, sessionId, true);
      return;
    }
    final attempt = _relayHintDirectRetries;
    _relayHintDirectRetries++;
    final delay = min(1 << (attempt + 1), _relayHintMaxBackoffSeconds);
    final epoch = _iosReconnectEpoch;
    _relayHintRetryTimer = Timer(Duration(seconds: delay), () {
      _relayHintRetryTimer = null;
      if (!_isSessionCurrent(generation) || epoch != _iosReconnectEpoch) {
        return;
      }
      reconnect(dialogManager, sessionId, false);
    });
  }

  void _showIosChannelFallbackDialog(
    OverlayDialogManager dialogManager,
    SessionID sessionId,
    HostConnectionCandidate candidate,
  ) {
    final generation = _sessionGeneration;
    final coordinator = IosChannelFallbackCoordinator.instance;
    final planId = coordinator.currentPlanId;
    final planGeneration = coordinator.currentSessionGeneration;
    final planRound = coordinator.currentRound;
    if (planId == null || planGeneration == null || planRound == null) return;
    dialogManager.show(tag: '$sessionId-ios-channel-fallback',
        (setState, close, context) {
      void onClose() {
        if (!_isSessionCurrent(generation)) return;
        if (!coordinator.manualChoiceIsCurrent(
          planId: planId,
          sessionGeneration: planGeneration,
          round: planRound,
        )) {
          return;
        }
        coordinator.onSessionReconnect(sessionId: sessionId);
        _closeOwnerSession(generation);
        close();
      }

      return CustomAlertDialog(
        title: null,
        content: Text(
          '当前渠道连接失败，可继续尝试下一个渠道：'
          '${candidate.channel.label} · ${candidate.connectId}',
        ),
        actions: [
          dialogButton('关闭', onPressed: onClose, isOutline: true),
          dialogButton('试下一渠道', onPressed: () async {
            final accepted = await coordinator.tryNextChannelNow(
              planId: planId,
              sessionGeneration: planGeneration,
              round: planRound,
            );
            if (accepted) close();
          }),
        ],
        onCancel: onClose,
      );
    });
  }

  void beginAndroidDocumentPicker() {
    if (!isAndroid) return;
    _androidDocumentPickerActive = true;
    _androidDocumentPickerInterruptedConnection = false;
  }

  void endAndroidDocumentPicker() {
    if (!isAndroid) return;
    _androidDocumentPickerActive = false;
    if (!_androidDocumentPickerInterruptedConnection ||
        parent.target?.closed == true) {
      return;
    }
    _androidDocumentPickerInterruptedConnection = false;
    reconnect(parent.target!.dialogManager, sessionId, false);
  }

  void beginIosDocumentPicker() {
    if (!isIOS) return;
    _iosDocumentPickerActive = true;
    _iosDocumentPickerSuppressedInactive = false;
  }

  void endIosDocumentPicker() {
    if (!isIOS) return;
    _iosDocumentPickerActive = false;
  }

  void setIosAppBackgrounded(bool backgrounded, {bool inactive = false}) {
    if (!isIOS) return;
    if (backgrounded && inactive && _iosDocumentPickerActive) {
      _iosDocumentPickerSuppressedInactive = true;
      return;
    }
    _iosDocumentPickerSuppressedInactive = false;
    _iosAppBackgrounded = backgrounded;
    if (backgrounded) {
      _iosReconnectLoadingTimer?.cancel();
      _iosReconnectLoadingTimer = null;
      if (_pi.isSet.isTrue) {
        parent.target?.dialogManager.dismissByTag('$sessionId-connecting');
      }
      parent.target?.canvasModel.saveIosReconnectViewState();
    }
  }

  bool get _isIosReconnectGraceWindowActive =>
      isIOS &&
      _pi.isSet.isTrue &&
      _iosReconnectPending &&
      (_iosReconnectLoadingTimer?.isActive ?? false);

  bool _isIosBackgroundReconnectContext() {
    if (!isIOS || _pi.isSet.isFalse) return false;
    if (_iosAppBackgrounded ||
        _iosBackgroundInterruptedConnection ||
        _iosSuppressReconnectDialog) {
      return true;
    }
    final resumedAt = _iosLastResumedAt;
    if (resumedAt != null &&
        DateTime.now().difference(resumedAt) < const Duration(seconds: 5)) {
      return true;
    }
    return false;
  }

  void _beginIosReconnectCycle() {
    if (!isIOS) return;
    if (!_iosReconnectPending) {
      _bumpIosReconnectEpoch();
    }
  }

  void onIosAppResumed() {
    if (!isIOS) return;
    if (!_iosAppBackgrounded &&
        (_iosDocumentPickerActive || _iosDocumentPickerSuppressedInactive)) {
      _iosDocumentPickerSuppressedInactive = false;
      return;
    }
    _iosDocumentPickerSuppressedInactive = false;
    if (!isIosPipActive) {
      bind.sessionResetAudio(sessionId: sessionId);
    }
    _iosAppBackgrounded = false;
    _iosLastResumedAt = DateTime.now();
    if (!_iosBackgroundInterruptedConnection || parent.target?.closed == true) {
      if (!_iosReconnectPending && !_iosSuppressReconnectDialog) {
        parent.target?.canvasModel.clearIosReconnectViewState();
      }
      return;
    }
    _iosBackgroundInterruptedConnection = false;
    _iosSuppressReconnectDialog = true;
    _iosReconnectLoadingTimer?.cancel();
    _iosReconnectLoadingTimer = null;
    _iosConnectHapticSent = false;
    _timer?.cancel();
    _timer = null;
    _reconnects = 1;
    _resetRelayHintRetry();
    parent.target?.dialogManager.dismissAll();
    reconnect(parent.target!.dialogManager, sessionId, false);
  }

  /// Auto-retry check for "Remote desktop is offline" error.
  /// returns true to auto-retry, false otherwise.
  bool shouldAutoRetryOnOffline(
    String type,
    String title,
    String text,
  ) {
    if (type == 'error' &&
        title == 'Connection Error' &&
        text == 'Remote desktop is offline' &&
        _pi.isSet.isTrue) {
      // Auto retry for ~30s (server's peer offline threshold) when controlled peer's account changes
      // (e.g., signout, switch user, login into OS) causes temporary offline via websocket/tcp connection.
      // The actual wait may exceed 30s (e.g., 20s elapsed + 16s next retry = 36s), which is acceptable
      // since the controlled side reconnects quickly after account changes.
      // Uses time-based check instead of _reconnects count because user can manually retry.
      // https://github.com/rustdesk/rustdesk/discussions/14048
      if (_offlineReconnectStartTime == null) {
        // First offline, record time and start retry
        _offlineReconnectStartTime = DateTime.now();
        return true;
      } else {
        final elapsed =
            DateTime.now().difference(_offlineReconnectStartTime!).inSeconds;
        if (elapsed < 30) {
          return true;
        }
      }
    }
    return false;
  }

  handleToast(Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    final type = evt['type'] ?? 'info';
    final text = evt['text'] ?? '';
    final durMsc = evt['dur_msec'] ?? 2000;
    final duration = Duration(milliseconds: durMsc);
    if ((text).isEmpty) {
      BotToast.showLoading(
        duration: duration,
        clickClose: true,
        allowClick: true,
      );
    } else {
      if (type.contains('error')) {
        BotToast.showText(
          contentColor: Colors.red,
          text: translate(text),
          duration: duration,
          clickClose: true,
          onlyOne: true,
        );
      } else {
        BotToast.showText(
          text: translate(text),
          duration: duration,
          clickClose: true,
          onlyOne: true,
        );
      }
    }
  }

  void _scheduleIosReconnectLoading(OverlayDialogManager dialogManager) {
    final generation = _sessionGeneration;
    if (!isIOS || _pi.isSet.isFalse) {
      dialogManager.dismissAll();
      dialogManager.showLoading(translate('Connecting...'),
          onCancel: () => _closeOwnerSession(generation),
          tag: '$sessionId-connecting');
      return;
    }
    if (_isIosBackgroundReconnectContext()) {
      _iosSuppressReconnectDialog = true;
      _iosReconnectPending = true;
      _iosReconnectLoadingTimer?.cancel();
      _iosReconnectLoadingTimer = null;
      return;
    }
    if (_iosReconnectPending) return;
    _iosReconnectPending = true;
    _iosReconnectLoadingTimer?.cancel();
    final epoch = _iosReconnectEpoch;
    _iosReconnectLoadingTimer = Timer(const Duration(milliseconds: 2200), () {
      if (!_isSessionCurrent(generation) ||
          epoch != _iosReconnectEpoch ||
          !_iosReconnectPending ||
          _isIosBackgroundReconnectContext()) {
        return;
      }
      _iosReconnectLoadingTimer = null;
      dialogManager.dismissAll();
      dialogManager.showLoading(translate('Connecting...'),
          onCancel: () => _closeOwnerSession(generation),
          tag: '$sessionId-connecting');
    });
  }

  void _closeOwnerSession(int generation) {
    if (!_isSessionCurrent(generation)) return;
    closeOwnerConnection(
      isOwnerValid: () => _isSessionCurrent(generation),
      owner: parent.target,
      id: parent.target?.id,
    );
  }

  /// True when an iOS message box must drop its retry flag: either its text
  /// is a terminal security failure or the current `(sessionGeneration,
  /// rustRound)` already ended in one.
  bool shouldSuppressIosMsgBoxRetry({
    required bool ios,
    required int generation,
    required String type,
    required String title,
    required String text,
  }) {
    if (!ios) return false;
    if (_isIosTerminatedSecurityRoundCurrent(generation)) return true;
    return isIosMsgBoxSecurityFailure(
      failureReason: null,
      type: type,
      title: title,
      text: text,
      reportedHasRetry: true,
    );
  }

  void cancelIosReconnectLoading({bool clearSuppress = false}) {
    _iosReconnectPending = false;
    _iosReconnectLoadingTimer?.cancel();
    _iosReconnectLoadingTimer = null;
    _resetRelayHintRetry();
    if (clearSuppress) {
      _iosSuppressReconnectDialog = false;
      _iosBackgroundInterruptedConnection = false;
    }
  }

  /// Show a message box with [type], [title] and [text].
  showMsgBox(SessionID sessionId, String type, String title, String text,
      String link, bool hasRetry, OverlayDialogManager dialogManager,
      {bool? hasCancel}) async {
    final generation = _sessionGeneration;
    if (hasRetry &&
        shouldSuppressIosMsgBoxRetry(
          ios: isIOS,
          generation: generation,
          type: type,
          title: title,
          text: text,
        )) {
      hasRetry = false;
    }
    final logEvt = <String, dynamic>{'type': type, 'title': title};
    if (!_isSessionCurrent(generation)) {
      _logIosMsgBox('not_shown', sessionId, logEvt, reason: 'stale_session');
      return;
    }
    _logIosMsgBox('show', sessionId, logEvt);
    _resetRelayHintRetry();
    if (isIOS && hasRetry) {
      if (_iosAppBackgrounded) {
        _iosBackgroundInterruptedConnection = true;
      }
      _beginIosReconnectCycle();
      _timer?.cancel();
      _timer = null;
      _scheduleIosReconnectLoading(dialogManager);
      if (_reconnects <= 1) {
        _reconnects = 2;
        reconnect(dialogManager, sessionId, false);
      } else {
        final delay = min(_reconnects, 8);
        _reconnects = min(_reconnects * 2, 8);
        final epoch = _iosReconnectEpoch;
        _timer = Timer(Duration(seconds: delay), () {
          if (!_isSessionCurrent(generation) || epoch != _iosReconnectEpoch) {
            return;
          }
          reconnect(dialogManager, sessionId, false);
        });
      }
      return;
    }
    final noteAllowed = parent.target != null &&
        allowAskForNoteAtEndOfConnection(parent.target, false) &&
        (title == "Connection Error" || type == "restarting");
    final showNoteEdit = noteAllowed && !hasRetry;
    if (showNoteEdit) {
      await showConnEndAuditDialogCloseCanceled(
          ffi: parent.target!, type: type, title: title, text: text);
      if (!_isSessionCurrent(generation)) return;
      _closeOwnerSession(generation);
    } else {
      VoidCallback? onSubmit;
      if (noteAllowed && hasRetry) {
        final ffi = parent.target!;
        onSubmit = () async {
          _timer?.cancel();
          _timer = null;
          await showConnEndAuditDialogCloseCanceled(
              ffi: ffi, type: type, title: title, text: text);
          if (!_isSessionCurrent(generation)) return;
          _closeOwnerSession(generation);
        };
      }
      unawaited(msgBox(sessionId, type, title, text, link, dialogManager,
              hasCancel: hasCancel,
              reconnect: hasRetry ? reconnect : null,
              reconnectTimeout: hasRetry ? _reconnects : null,
              onSubmit: onSubmit,
              isOwnerValid: () => _isSessionCurrent(generation),
              onCloseConnection: () => _closeOwnerSession(generation),
              onShown: () => _logIosMsgBox('dispatched', sessionId, logEvt))
          .catchError((Object error, StackTrace stackTrace) {
        _logIosMsgBox('show_failed', sessionId, logEvt,
            reason: 'overlay_unavailable');
      }));
    }
    _timer?.cancel();
    if (hasRetry) {
      _timer = Timer(Duration(seconds: _reconnects), () {
        if (!_isSessionCurrent(generation)) return;
        reconnect(dialogManager, sessionId, false);
      });
      _reconnects *= 2;
    } else {
      _reconnects = 1;
      _offlineReconnectStartTime = null;
    }
  }

  void _cancelPendingMonitorRestore() {
    _pendingRestoreTimer?.cancel();
    _pendingRestoreTimer = null;
    pendingMonitorRestore = null;
  }

  void cancelPendingRestoreTimer() {
    _pendingRestoreTimer?.cancel();
    _pendingRestoreTimer = null;
  }

  void reconnect(OverlayDialogManager dialogManager, SessionID sessionId,
      bool forceRelay) {
    // Disable relative mouse mode before reconnecting to ensure cursor is released.
    parent.target?.inputModel.setRelativeMouseMode(false);
    _relayHintRetryTimer?.cancel();
    _relayHintRetryTimer = null;
    if (isIOS) {
      if (!isIosPipActive) {
        bind.sessionResetAudio(sessionId: sessionId);
      }
      _beginIosReconnectCycle();
      if (_isIosBackgroundReconnectContext()) {
        _iosSuppressReconnectDialog = true;
      }
      parent.target?.canvasModel.saveIosReconnectViewState();
    }
    _iosConnectHapticSent = false;
    _cancelPendingMonitorRestore();
    final generation = _sessionGeneration;
    if (isIOS) {
      IosChannelFallbackCoordinator.instance.onSessionReconnect(
        sessionId: sessionId,
        generation: generation,
      );
    }
    parent.target?.fileModel.beginRemoteSession();
    onSessionReconnectRequested();
    bind.sessionReconnect(sessionId: sessionId, forceRelay: forceRelay);
    clearPermissions();
    if (isIOS && _pi.isSet.isTrue) {
      _scheduleIosReconnectLoading(dialogManager);
    } else {
      dialogManager.dismissAll();
      dialogManager.showLoading(translate('Connecting...'),
          onCancel: () => _closeOwnerSession(generation),
          tag: '$sessionId-connecting');
    }
  }

  Future<void> showRelayHintDialog(
      SessionID sessionId,
      String type,
      String title,
      String text,
      OverlayDialogManager dialogManager,
      String peerId) async {
    final generation = _sessionGeneration;
    if (!_isSessionCurrent(generation)) return;
    var hint = "\n\n${translate('relay_hint_tip')}";
    if (text.contains("10054") || text.contains("104")) {
      hint = "";
    }
    final text2 = "${translate(text)}$hint";

    if (parent.target != null &&
        allowAskForNoteAtEndOfConnection(parent.target, false) &&
        pi.isSet.isTrue) {
      if (await showConnEndAuditDialogCloseCanceled(
          ffi: parent.target!, type: type, title: title, text: text2)) {
        return;
      }
      if (!_isSessionCurrent(generation)) return;
      _closeOwnerSession(generation);
      return;
    }

    dialogManager.show(tag: '$sessionId-$type', (setState, close, context) {
      onClose() {
        if (!_isSessionCurrent(generation)) return;
        _closeOwnerSession(generation);
        close();
      }

      final style =
          ElevatedButton.styleFrom(backgroundColor: Colors.green[700]);

      return CustomAlertDialog(
        title: null,
        content: msgboxContent(type, title, text2),
        actions: [
          dialogButton('Close', onPressed: onClose, isOutline: true),
          if (type == 'relay-hint')
            dialogButton('Connect via relay',
                onPressed: () {
                  if (!_isSessionCurrent(generation)) return;
                  reconnect(dialogManager, sessionId, true);
                },
                buttonStyle: style,
                isOutline: true),
          dialogButton('Retry', onPressed: () {
            if (!_isSessionCurrent(generation)) return;
            reconnect(dialogManager, sessionId, false);
          }),
          if (type == 'relay-hint2')
            dialogButton('Connect via relay',
                onPressed: () {
                  if (!_isSessionCurrent(generation)) return;
                  reconnect(dialogManager, sessionId, true);
                },
                buttonStyle: style),
        ],
        onCancel: onClose,
      );
    });
  }

  void showConnectedWaitingForImage(OverlayDialogManager dialogManager,
      SessionID sessionId, String type, String title, String text) {
    final generation = _sessionGeneration;
    if (!_isSessionCurrent(generation)) return;
    onClose() {
      if (!_isSessionCurrent(generation)) return;
      _closeOwnerSession(generation);
    }

    final awaitingPeerInfo =
        _peerInfoOptionAwaits > 0 || (isIOS && _iosReconnectPending);
    if (waitForFirstImage.isFalse && !awaitingPeerInfo) return;
    if (!_isIosBackgroundReconnectContext() &&
        !_isIosReconnectGraceWindowActive) {
      dialogManager.show(
        (setState, close, context) => CustomAlertDialog(
            title: null,
            content: SelectionArea(child: msgboxContent(type, title, text)),
            actions: [
              dialogButton("Cancel", onPressed: onClose, isOutline: true)
            ],
            onCancel: onClose),
        tag: '$sessionId-waiting-for-image',
      );
    }
    waitForImageDialogShow.value = true;
    final epoch = _iosReconnectEpoch;
    waitForImageTimer?.cancel();
    waitForImageTimer = Timer(Duration(milliseconds: 1500), () {
      if (!_isSessionCurrent(generation) || epoch != _iosReconnectEpoch) {
        return;
      }
      final stillWaitingForImage = waitForFirstImage.isTrue ||
          _peerInfoOptionAwaits > 0 ||
          (isIOS && _iosReconnectPending);
      if (stillWaitingForImage && !isRefreshing) {
        bind.sessionInputOsPassword(sessionId: sessionId, value: '');
      }
    });
    bind.sessionOnWaitingForImageDialogShow(sessionId: sessionId);
  }

  void showPrivacyFailedDialog(
      SessionID sessionId,
      String type,
      String title,
      String text,
      String link,
      bool hasRetry,
      OverlayDialogManager dialogManager) {
    final generation = _sessionGeneration;
    if (!_isSessionCurrent(generation)) return;
    // There are display changes on the remote side,
    // which will cause some messages to refresh the canvas and dismiss dialogs.
    // So we add a delay here to ensure the dialog is displayed.
    Future.delayed(Duration(milliseconds: 3000), () {
      if (!_isSessionCurrent(generation)) return;
      showMsgBox(sessionId, type, title, text, link, hasRetry, dialogManager);
    });
  }

  _updateSessionWidthHeight(SessionID sessionId) {
    if (_rect == null) return;
    if (_rect!.width <= 0 || _rect!.height <= 0) {
      debugPrintStack(
          label: 'invalid display size (${_rect!.width},${_rect!.height})');
    } else {
      final displays = _pi.getCurDisplays();
      if (displays.length == 1) {
        bind.sessionSetSize(
          sessionId: sessionId,
          display:
              pi.currentDisplay == kAllDisplayValue ? 0 : pi.currentDisplay,
          width: displays[0].width,
          height: displays[0].height,
        );
      } else {
        for (int i = 0; i < displays.length; ++i) {
          bind.sessionSetSize(
            sessionId: sessionId,
            display: i,
            width: displays[i].width,
            height: displays[i].height,
          );
        }
      }
    }
  }

  void _queryAuditGuid(String peerId) async {
    try {
      if (bind.isDisableAccount()) {
        return;
      }
      if (bind
          .sessionGetAuditServerSync(sessionId: sessionId, typ: "conn/active")
          .isEmpty) {
        return;
      }
      if (!mainGetLocalBoolOptionSync(
          kOptionAllowAskForNoteAtEndOfConnection)) {
        return;
      }
      if (bind.sessionGetAuditGuid(sessionId: sessionId).isNotEmpty) {
        debugPrint('Get cached audit GUID');
        return;
      }
      final url = bind.sessionGetAuditServerSync(
          sessionId: sessionId, typ: "conn/active");
      if (url.isEmpty) {
        return;
      }
      final initialConnSessionId =
          bind.sessionGetConnSessionId(sessionId: sessionId);
      final connType = switch (parent.target?.connType) {
        ConnType.defaultConn => 0,
        ConnType.fileTransfer => 1,
        ConnType.portForward => 2,
        ConnType.rdp => 2,
        ConnType.viewCamera => 3,
        ConnType.terminal => 4,
        _ => 0,
      };

      const retryIntervals = [1, 1, 2, 2, 3, 3];

      for (int attempt = 1; attempt <= retryIntervals.length; attempt++) {
        final currentConnSessionId =
            bind.sessionGetConnSessionId(sessionId: sessionId);
        if (currentConnSessionId != initialConnSessionId) {
          debugPrint('connSessionId changed, stopping audit GUID query');
          return;
        }

        final fullUrl =
            '$url?id=$peerId&session_id=$currentConnSessionId&conn_type=$connType';

        debugPrint(
            'Querying audit GUID, attempt $attempt/${retryIntervals.length}');
        try {
          var headers = getHttpHeaders();
          headers['Content-Type'] = "application/json";

          final response = await http.get(
            Uri.parse(fullUrl),
            headers: headers,
          );

          if (response.statusCode == 200) {
            final guid = jsonDecode(response.body) as String?;
            if (guid != null && guid.isNotEmpty) {
              bind.sessionSetAuditGuid(sessionId: sessionId, guid: guid);
              debugPrint('Successfully retrieved audit GUID');
              return;
            }
          } else {
            debugPrint(
                'Failed to query audit GUID. Status: ${response.statusCode}, Body: ${response.body}');
            return;
          }
        } catch (e) {
          debugPrint('Error querying audit GUID (attempt $attempt): $e');
        }

        if (attempt < retryIntervals.length) {
          await Future.delayed(Duration(seconds: retryIntervals[attempt - 1]));
        }
      }

      debugPrint(
          'Failed to retrieve audit GUID after ${retryIntervals.length} attempts');
    } catch (e) {
      debugPrint('Error in _queryAuditGuid: $e');
    }
  }

  /// Handle the peer info event based on [evt].
  handlePeerInfo(Map<String, dynamic> evt, String peerId, bool isCache) async {
    final generation = _sessionGeneration;
    if (!_isSessionCurrent(generation)) return;
    final eventRound = int.tryParse(evt['round']?.toString() ?? '');
    if (!isCache && isIOS) {
      if (!acceptIosPeerInfoForFallback(
        sessionId: sessionId,
        sessionGeneration: generation,
        eventRound: eventRound,
        rustConnectionRound: _rustConnectionRound,
        awaitingRustReady: _iosAwaitingRustReady,
        direct: direct == true,
        streamType: cachedPeerData.streamType,
      )) {
        return;
      }
    }
    final rustRound = _rustConnectionRound;
    parent.target?.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;

    _queryAuditGuid(peerId);

    // Map clone is required here, otherwise "evt" may be changed by other threads through the reference.
    // Because this function is asynchronous, there's an "await" in this function.
    cachedPeerData.peerInfo = {...evt};
    // Do not cache resolutions, because a new display connection have different resolutions.
    cachedPeerData.peerInfo.remove('resolutions');

    // Recent peer is updated by handle_peer_info(ui_session_interface.rs) --> handle_peer_info(client.rs) --> save_config(client.rs)
    bind.mainLoadRecentPeers();

    parent.target?.dialogManager.dismissAll();
    _pi.version = evt['version'];
    // Note: Relative mouse mode is NOT auto-enabled on connect.
    // Users must manually enable it via toolbar or keyboard shortcut (Ctrl+Alt+Shift+M).
    //
    // For desktop/webDesktop, keyboard mode initialization is handled later by
    // checkDesktopKeyboardMode() which may change the mode if not supported,
    // followed by updateKeyboardMode() to sync InputModel.keyboardMode.
    // For mobile, updateKeyboardMode() is currently a no-op (only executes on desktop/web),
    // but we call it here for consistency and future-proofing.
    if (isMobile) {
      parent.target?.inputModel.updateKeyboardMode();
    }
    _pi.isSupportMultiUiSession =
        bind.isSupportMultiUiSession(version: _pi.version);
    _pi.username = evt['username'];
    _pi.hostname = evt['hostname'];
    _pi.platform = evt['platform'];
    _pi.sasEnabled = evt['sas_enabled'] == 'true';
    final currentDisplay = int.parse(evt['current_display']);
    if (_pi.primaryDisplay == kInvalidDisplayIndex) {
      _pi.primaryDisplay = currentDisplay;
    }

    if (bind.peerGetSessionsCount(
            id: peerId, connType: parent.target!.connType.index) <=
        1) {
      _pi.currentDisplay = currentDisplay;
    }

    try {
      CurrentDisplayState.find(peerId).value = _pi.currentDisplay;
    } catch (e) {
      //
    }

    final connType = parent.target?.connType;
    if (isPeerAndroid) {
      _touchMode = true;
    } else {
      // `kOptionTouchMode` is originally peer option, but it is moved to local option later.
      // We check local option first, if not set, then check peer option.
      // Because if local option is not empty:
      // 1. User has set the touch mode explicitly.
      // 2. The advanced option (custom client) is set.
      //    Then we choose to use the local option.
      final optLocal = bind.mainGetLocalOption(key: kOptionTouchMode);
      if (optLocal != '') {
        _touchMode = optLocal == 'Y';
      } else {
        _peerInfoOptionAwaits++;
        try {
          final optSession = await bind.sessionGetOption(
              sessionId: sessionId, arg: kOptionTouchMode);
          if (!_isSessionCurrent(generation)) return;
          if (!isCache &&
              isIOS &&
              (eventRound == null || eventRound != _rustConnectionRound)) {
            return;
          }
          _touchMode = optSession != '';
        } finally {
          if (_peerInfoOptionAwaits > 0) _peerInfoOptionAwaits--;
        }
      }
    }
    if (isMobile) {
      virtualMouseMode.loadOptions();
    }
    if (connType == ConnType.fileTransfer) {
      parent.target?.fileModel.onReady();
    } else if (connType == ConnType.terminal) {
      // Call onReady on all registered terminal models
      final models = parent.target?._terminalModels.values ?? [];
      for (final model in models) {
        model.onReady();
      }
    } else if (connType == ConnType.defaultConn ||
        connType == ConnType.viewCamera) {
      List<Display> newDisplays = [];
      List<dynamic> displays = json.decode(evt['displays']);
      for (int i = 0; i < displays.length; ++i) {
        newDisplays.add(evtToDisplay(displays[i]));
      }
      _pi.displays.value = newDisplays;
      _pi.displaysCount.value = _pi.displays.length;
      if (_pi.currentDisplay < _pi.displays.length) {
        // now replaced to _updateCurDisplay
        updateCurDisplay(sessionId);
      }
      // After reconnecting, restore the last selected monitor once the canvas is ready.
      // Switching earlier can offset the view if the monitor sizes differ.
      final last = lastUserDisplay;
      pendingMonitorRestore = (!isCache &&
              last != null &&
              last != currentDisplay &&
              bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
                      sessionId: sessionId) !=
                  'Y' &&
              ((last == kAllDisplayValue && _pi.displays.isNotEmpty) ||
                  (last >= 0 && last < _pi.displays.length)))
          ? last
          : null;
      // Fallback if the first image event never reaches this tab (multi-UI).
      _pendingRestoreTimer?.cancel();
      if (pendingMonitorRestore != null) {
        _pendingRestoreTimer = Timer(const Duration(milliseconds: 1500),
            () {
          if (_isSessionCurrent(generation)) {
            parent.target?._applyPendingMonitorRestore();
          }
        });
      }
      if (displays.isNotEmpty) {
        if (isIOS && !_iosConnectHapticSent) {
          _iosConnectHapticSent = true;
          HapticFeedback.lightImpact();
        }
        _reconnects = 1;
        _offlineReconnectStartTime = null;
        resetRestartReconnectState();
        waitForFirstImage.value = true;
        isRefreshing = false;
      }
      Map<String, dynamic> features = json.decode(evt['features']);
      _pi.features.privacyMode = features['privacy_mode'] == true;
      if (!isCache) {
        handleResolutions(peerId, evt["resolutions"]);
      }
      parent.target?.elevationModel.onPeerInfo(_pi);
    }
    if (connType == ConnType.defaultConn) {
      setViewOnly(
          peerId,
          bind.sessionGetToggleOptionSync(
              sessionId: sessionId, arg: kOptionToggleViewOnly));
      setShowMyCursor(bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: kOptionToggleShowMyCursor));
    }
    if (connType == ConnType.defaultConn || connType == ConnType.viewCamera) {
      updateRemoteDisplayScalePlatformAdditions(
        _pi.platformAdditions,
        rawPlatformAdditions: evt['platform_additions'],
        isCache: isCache,
      );
    }

    _pi.isSet.value = true;
    if (!isCache && isIOS) {
      if (eventRound == null ||
          eventRound != _rustConnectionRound ||
          _connectionRound != _connectionRoundAtRustReady) {
        return;
      }
      _peerInfoRustRound = eventRound;
    } else if (rustRound == _rustConnectionRound) {
      _peerInfoRustRound = rustRound;
    }
    if (!_permissions.containsKey('file')) {
      // The controlled side only sends PermissionInfo for disabled permissions;
      // peer_info for this round establishes the session, so record the default
      // allowed state explicitly for round-scoped file checks.
      _permissions['file'] = true;
    }
    stateGlobal.resetLastResolutionGroupValues(peerId);

    if (isDesktop || isWebDesktop) {
      // checkDesktopKeyboardMode may change the keyboard mode if the current
      // mode is not supported. Re-sync InputModel.keyboardMode afterwards.
      // Note: updateKeyboardMode() is a no-op on mobile (early-returns).
      await checkDesktopKeyboardMode();
      await parent.target?.inputModel.updateKeyboardMode();
    }

    notifyListeners();

    if (!isCache) {
      tryUseAllMyDisplaysForTheRemoteSession(peerId);
    }
  }

  checkDesktopKeyboardMode() async {
    if (isInputSourceFlutter) {
      // Local side, flutter keyboard input source
      // Currently only map mode is supported, legacy mode is used for compatibility.
      for (final mode in [kKeyMapMode, kKeyLegacyMode]) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: sessionId, mode: mode)) {
          await bind.sessionSetKeyboardMode(sessionId: sessionId, value: mode);
          break;
        }
      }
    } else {
      final curMode = await bind.sessionGetKeyboardMode(sessionId: sessionId);
      if (curMode != null) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: sessionId, mode: curMode)) {
          return;
        }
      }

      // If current keyboard mode is not supported, change to another one.
      for (final mode in [kKeyMapMode, kKeyTranslateMode, kKeyLegacyMode]) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: sessionId, mode: mode)) {
          bind.sessionSetKeyboardMode(sessionId: sessionId, value: mode);
          break;
        }
      }
    }
  }

  tryUseAllMyDisplaysForTheRemoteSession(String peerId) async {
    if (bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
            sessionId: sessionId) !=
        'Y') {
      return;
    }

    if (!_pi.isSupportMultiDisplay || _pi.displays.length <= 1) {
      return;
    }

    final screenRectList = await getScreenRectList();
    if (screenRectList.length <= 1) {
      return;
    }

    // to-do: peer currentDisplay is the primary display, but the primary display may not be the first display.
    // local primary display also may not be the first display.
    //
    // 0 is assumed to be the primary display here, for now.

    // move to the first display and set fullscreen
    bind.sessionSwitchDisplay(
      isDesktop: isDesktop,
      sessionId: sessionId,
      value: Int32List.fromList([0]),
    );
    _pi.currentDisplay = 0;
    try {
      CurrentDisplayState.find(peerId).value = _pi.currentDisplay;
    } catch (e) {
      //
    }
    await tryMoveToScreenAndSetFullscreen(screenRectList[0]);

    final length = _pi.displays.length < screenRectList.length
        ? _pi.displays.length
        : screenRectList.length;
    for (var i = 1; i < length; i++) {
      openMonitorInNewTabOrWindow(i, peerId, _pi,
          screenRect: screenRectList[i]);
    }
  }

  tryShowAndroidActionsOverlay({int delayMSecs = 10}) {
    if (isPeerAndroid) {
      if (parent.target?.connType == ConnType.defaultConn &&
          parent.target != null &&
          parent.target!.ffiModel.permissions['keyboard'] != false) {
        Timer(Duration(milliseconds: delayMSecs), () {
          if (parent.target!.dialogManager.mobileActionsOverlayVisible.isTrue) {
            parent.target!.dialogManager
                .showMobileActionsOverlay(ffi: parent.target!);
          }
        });
      }
    }
  }

  handleResolutions(String id, dynamic resolutions) {
    try {
      final resolutionsObj = json.decode(resolutions as String);
      late List<dynamic> dynamicArray;
      if (resolutionsObj is Map) {
        // The web version
        dynamicArray = (resolutionsObj as Map<String, dynamic>)['resolutions']
            as List<dynamic>;
      } else {
        // The rust version
        dynamicArray = resolutionsObj as List<dynamic>;
      }
      List<Resolution> arr = List.empty(growable: true);
      for (int i = 0; i < dynamicArray.length; i++) {
        var width = dynamicArray[i]["width"];
        var height = dynamicArray[i]["height"];
        if (width is int && width > 0 && height is int && height > 0) {
          arr.add(Resolution(width, height));
        }
      }
      arr.sort((a, b) {
        if (b.width != a.width) {
          return b.width - a.width;
        } else {
          return b.height - a.height;
        }
      });
      _pi.resolutions = arr;
    } catch (e) {
      debugPrint("Failed to parse resolutions:$e");
    }
  }

  Display evtToDisplay(Map<String, dynamic> evt) {
    var d = Display();
    d.x = evt['x']?.toDouble() ?? d.x;
    d.y = evt['y']?.toDouble() ?? d.y;
    d.width = evt['width'] ?? d.width;
    d.height = evt['height'] ?? d.height;
    d.cursorEmbedded = evt['cursor_embedded'] == 1;
    d.originalWidth = evt['original_width'] ?? kInvalidResolutionValue;
    d.originalHeight = evt['original_height'] ?? kInvalidResolutionValue;
    d._scale = 1.0;
    final scaledWidth = evt['scaled_width'];
    if (scaledWidth != null) {
      final sw = int.tryParse(scaledWidth.toString());
      if (sw != null && sw > 0 && d.width > 0) {
        d._scale = max(d.width.toDouble() / sw, 1.0);
      } else {
        debugPrint(
            "Invalid scaled_width ($scaledWidth) or width (${d.width}), using default scale 1.0");
      }
    }
    return d;
  }

  updateLastCursorId(Map<String, dynamic> evt) {
    // int.parse(evt['id']) may cause FormatException
    // Unhandled Exception: FormatException: Positive input exceeds the limit of integer 18446744071749110741
    parent.target?.cursorModel.id = evt['id'];
  }

  handleCursorId(Map<String, dynamic> evt) {
    cachedPeerData.lastCursorId = evt;
    parent.target?.cursorModel.updateCursorId(evt);
  }

  Future<bool> handleCursorData(Map<String, dynamic> evt) async {
    final committed =
        await parent.target?.cursorModel.updateCursorData(evt) ?? false;
    if (!committed) return false;
    cachedPeerData.cursorDataList.add(evt);
    return true;
  }

  /// Handle the peer info synchronization event based on [evt].
  handleSyncPeerInfo(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    if (evt['displays'] != null) {
      cachedPeerData.peerInfo['displays'] = evt['displays'];
      List<dynamic> displays = json.decode(evt['displays']);
      List<Display> newDisplays = [];
      for (int i = 0; i < displays.length; ++i) {
        newDisplays.add(evtToDisplay(displays[i]));
      }
      _pi.displays.value = newDisplays;
      _pi.displaysCount.value = _pi.displays.length;

      if (_pi.currentDisplay == kAllDisplayValue) {
        updateCurDisplay(sessionId);
        // to-do: What if the displays are changed?
      } else {
        if (_pi.currentDisplay >= 0 &&
            _pi.currentDisplay < _pi.displays.length) {
          updateCurDisplay(sessionId);
        } else {
          if (_pi.displays.isNotEmpty) {
            // Notify to switch display
            final generation = _sessionGeneration;
            msgBox(sessionId, 'custom-nook-nocancel-hasclose-info', 'Prompt',
                'display_is_plugged_out_msg', '', parent.target!.dialogManager,
                isOwnerValid: () => _isSessionCurrent(generation));
            final isPeerPrimaryDisplayValid =
                pi.primaryDisplay == kInvalidDisplayIndex ||
                    pi.primaryDisplay >= pi.displays.length;
            final newDisplay =
                isPeerPrimaryDisplayValid ? 0 : pi.primaryDisplay;
            bind.sessionSwitchDisplay(
              isDesktop: isDesktop,
              sessionId: sessionId,
              value: Int32List.fromList([newDisplay]),
            );

            if (_pi.isSupportMultiUiSession) {
              // If the peer supports multi-ui-session, no switch display message will be send back.
              // We need to update the display manually.
              switchToNewDisplay(newDisplay, sessionId, peerId);
            }
          } else {
            msgBox(sessionId, 'nocancel-error', 'Prompt', 'No Displays', '',
                parent.target!.dialogManager);
          }
        }
      }
    }
    parent.target!.canvasModel
        .tryUpdateScrollStyle(Duration(milliseconds: 300), null);
    notifyListeners();
  }

  handlePlatformAdditions(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    final updateData = evt['platform_additions'] as String?;
    if (updateData == null) {
      return;
    }

    if (updateData.isEmpty) {
      _pi.platformAdditions.remove(kPlatformAdditionsRustDeskVirtualDisplays);
      _pi.platformAdditions.remove(kPlatformAdditionsAmyuniVirtualDisplays);
    } else {
      try {
        final updateJson = json.decode(updateData) as Map<String, dynamic>;
        for (final key in updateJson.keys) {
          _pi.platformAdditions[key] = updateJson[key];
        }
        if (!updateJson
            .containsKey(kPlatformAdditionsRustDeskVirtualDisplays)) {
          _pi.platformAdditions
              .remove(kPlatformAdditionsRustDeskVirtualDisplays);
        }
        if (!updateJson.containsKey(kPlatformAdditionsAmyuniVirtualDisplays)) {
          _pi.platformAdditions.remove(kPlatformAdditionsAmyuniVirtualDisplays);
        }
      } catch (e) {
        debugPrint('Failed to decode platformAdditions $e');
      }
    }

    cachedPeerData.peerInfo['platform_additions'] =
        json.encode(_pi.platformAdditions);
  }

  handleFollowCurrentDisplay(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    if (evt['display_idx'] != null) {
      if (pi.currentDisplay == kAllDisplayValue) {
        return;
      }
      _pi.currentDisplay = int.parse(evt['display_idx']);
      try {
        CurrentDisplayState.find(peerId).value = _pi.currentDisplay;
      } catch (e) {
        //
      }
      bind.sessionSwitchDisplay(
        isDesktop: isDesktop,
        sessionId: sessionId,
        value: Int32List.fromList([_pi.currentDisplay]),
      );
    }
    notifyListeners();
  }

  // Directly switch to the new display without waiting for the response.
  switchToNewDisplay(int display, SessionID sessionId, String peerId,
      {bool updateCursorPos = false}) {
    // no need to wait for the response
    pi.currentDisplay = display;
    updateCurDisplay(sessionId, updateCursorPos: updateCursorPos);
    try {
      CurrentDisplayState.find(peerId).value = display;
    } catch (e) {
      //
    }
  }

  updateBlockInputState(Map<String, dynamic> evt, String peerId) {
    _inputBlocked = evt['input_state'] == 'on';
    notifyListeners();
    try {
      BlockInputState.find(peerId).value = evt['input_state'] == 'on';
    } catch (e) {
      //
    }
  }

  updatePrivacyMode(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    notifyListeners();
    try {
      final isOn = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'privacy-mode');
      if (isOn) {
        var privacyModeImpl = await bind.sessionGetOption(
            sessionId: sessionId, arg: 'privacy-mode-impl-key');
        // For compatibility, version < 1.2.4, the default value is 'privacy_mode_impl_mag'.
        final initDefaultPrivacyMode = 'privacy_mode_impl_mag';
        PrivacyModeState.find(peerId).value =
            privacyModeImpl ?? initDefaultPrivacyMode;
      } else {
        PrivacyModeState.find(peerId).value = '';
      }
    } catch (e) {
      //
    }
  }

  void setViewOnly(String id, bool value) {
    if (versionCmp(_pi.version, '1.2.0') < 0) return;
    // tmp fix for https://github.com/rustdesk/rustdesk/pull/3706#issuecomment-1481242389
    // because below rx not used in mobile version, so not initialized, below code will cause crash
    // current our flutter code quality is fucking shit now. !!!!!!!!!!!!!!!!
    try {
      if (value) {
        ShowRemoteCursorState.find(id).value = value;
      } else {
        ShowRemoteCursorState.find(id).value = bind.sessionGetToggleOptionSync(
            sessionId: sessionId, arg: 'show-remote-cursor');
      }
    } catch (e) {
      //
    }
    if (_viewOnly != value) {
      _viewOnly = value;
      notifyListeners();
    }
  }

  void setShowMyCursor(bool value) {
    if (_showMyCursor != value) {
      _showMyCursor = value;
      notifyListeners();
    }
  }
}

class VirtualMouseMode with ChangeNotifier {
  bool _showVirtualMouse = false;
  double _virtualMouseScale = 1.0;
  bool _showVirtualJoystick = false;

  bool get showVirtualMouse => _showVirtualMouse;
  double get virtualMouseScale => _virtualMouseScale;
  bool get showVirtualJoystick => _showVirtualJoystick;

  FfiModel ffiModel;

  VirtualMouseMode(this.ffiModel);

  bool _shouldShow() => !ffiModel.isPeerAndroid;

  setShowVirtualMouse(bool b) {
    if (b == _showVirtualMouse) return;
    if (_shouldShow()) {
      _showVirtualMouse = b;
      notifyListeners();
    }
  }

  setVirtualMouseScale(double s) {
    if (s <= 0) return;
    if (s == _virtualMouseScale) return;
    _virtualMouseScale = s;
    bind.mainSetLocalOption(key: kOptionVirtualMouseScale, value: s.toString());
    notifyListeners();
  }

  setShowVirtualJoystick(bool b) {
    if (b == _showVirtualJoystick) return;
    if (_shouldShow()) {
      _showVirtualJoystick = b;
      notifyListeners();
    }
  }

  void loadOptions() {
    _showVirtualMouse =
        bind.mainGetLocalOption(key: kOptionShowVirtualMouse) == 'Y';
    _virtualMouseScale = double.tryParse(
            bind.mainGetLocalOption(key: kOptionVirtualMouseScale)) ??
        1.0;
    _showVirtualJoystick =
        bind.mainGetLocalOption(key: kOptionShowVirtualJoystick) == 'Y';
    notifyListeners();
  }

  Future<void> toggleVirtualMouse() async {
    await bind.mainSetLocalOption(
        key: kOptionShowVirtualMouse, value: showVirtualMouse ? 'N' : 'Y');
    setShowVirtualMouse(
        bind.mainGetLocalOption(key: kOptionShowVirtualMouse) == 'Y');
  }

  Future<void> toggleVirtualJoystick() async {
    await bind.mainSetLocalOption(
        key: kOptionShowVirtualJoystick,
        value: showVirtualJoystick ? 'N' : 'Y');
    setShowVirtualJoystick(
        bind.mainGetLocalOption(key: kOptionShowVirtualJoystick) == 'Y');
  }
}

class _VideoDiag {
  final int display;
  final int round;
  Stopwatch? _window;
  int _fetchCount = 0;
  int _fetchMicros = 0;
  int _createCount = 0;
  int _createMicros = 0;

  _VideoDiag(this.display, this.round);

  void record({int? fetchMicros, int? createMicros}) {
    final sw = _window ??= Stopwatch()..start();
    if (fetchMicros != null) {
      _fetchCount++;
      _fetchMicros += fetchMicros;
    }
    if (createMicros != null) {
      _createCount++;
      _createMicros += createMicros;
    }
    if (sw.elapsedMilliseconds < 2000) return;
    final windowMs = sw.elapsedMilliseconds;
    final fetchCount = _fetchCount;
    final createCount = _createCount;
    final fetchMeanMs =
        fetchCount == 0 ? 0.0 : _fetchMicros / fetchCount / 1000.0;
    final createMeanMs =
        createCount == 0 ? 0.0 : _createMicros / createCount / 1000.0;
    debugPrint('ios_video_diag display=$display round=$round kind=ui_image '
        'fetch_count=$fetchCount '
        'fetch_mean_ms=${fetchMeanMs.toStringAsFixed(3)} '
        'create_count=$createCount '
        'create_mean_ms=${createMeanMs.toStringAsFixed(3)} '
        'window_ms=$windowMs');
    _fetchCount = 0;
    _fetchMicros = 0;
    _createCount = 0;
    _createMicros = 0;
    sw.reset();
    sw.start();
  }
}

class ImageModel with ChangeNotifier {
  static const bool kEnableVideoDiag =
      String.fromEnvironment('RUSTDESK_VIDEO_DIAG') == '1' ||
      String.fromEnvironment('RUSTDESK_VIDEO_DIAG') == 'true';
  static const int kMaxVideoDiags = 32;

  final Map<String, _VideoDiag> _videoDiags = {};
  int _videoDiagEpoch = 0;

  ui.Image? _image;

  ui.Image? get image => _image;

  @visibleForTesting
  void debugSetImage(ui.Image? image) {
    _image = image;
  }

  String id = '';

  late final SessionID sessionId;

  bool _useTextureRender = false;

  WeakReference<FFI> parent;

  final List<Function(String)> callbacksOnFirstImage = [];

  ImageModel(this.parent) {
    sessionId = parent.target!.sessionId;
  }

  get useTextureRender => _useTextureRender;

  addCallbackOnFirstImage(Function(String) cb) => callbacksOnFirstImage.add(cb);

  clearImage() {
    _resetVideoDiags();
    if (isIOS && _image != null && parent.target?.closed != true) {
      return;
    }
    _image = null;
  }

  bool _webDecodingRgba = false;
  final List<Uint8List> _webRgbaList = List.empty(growable: true);
  webOnRgba(int display, Uint8List rgba) async {
    // deep copy needed, otherwise "instantiateCodec failed: TypeError: Cannot perform Construct on a detached ArrayBuffer"
    _webRgbaList.add(Uint8List.fromList(rgba));
    if (_webDecodingRgba) {
      return;
    }
    _webDecodingRgba = true;
    try {
      while (_webRgbaList.isNotEmpty) {
        final rgba2 = _webRgbaList.last;
        _webRgbaList.clear();
        await decodeAndUpdate(display, rgba2);
      }
    } catch (e) {
      debugPrint('onRgba error: $e');
    }
    _webDecodingRgba = false;
  }

  onRgba(int display, Uint8List rgba,
      {bool Function()? isCurrentSession,
      bool releaseNextRgba = true,
      int? rustRound}) async {
    if (isCurrentSession != null && !isCurrentSession()) return;
    try {
      await decodeAndUpdate(display, rgba,
          isCurrentSession: isCurrentSession, rustRound: rustRound);
    } catch (e) {
      debugPrint('onRgba error: $e');
    }
    if (!releaseNextRgba) return;
    if (isCurrentSession != null && !isCurrentSession()) return;
    platformFFI.nextRgba(sessionId, display);
  }

  // web only: image already created from a decoded WebCodecs frame
  Future<void> onImage(
      int display, ui.Image image, bool Function() isCurrentSession) async {
    await update(image, isCurrentSession: isCurrentSession);
  }

  decodeAndUpdate(int display, Uint8List rgba,
      {bool Function()? isCurrentSession, int? rustRound}) async {
    if (isCurrentSession != null && !isCurrentSession()) return;
    final pid = parent.target?.id;
    final rect = parent.target?.ffiModel.pi.getDisplayRect(display);
    final createWatch =
        ImageModel.kEnableVideoDiag ? (Stopwatch()..start()) : null;
    final startRound =
        rustRound ?? parent.target?.ffiModel.connectionRound ?? -1;
    final startEpoch = _videoDiagEpoch;
    final image = await img.decodeImageFromPixels(
      rgba,
      rect?.width.toInt() ?? 0,
      rect?.height.toInt() ?? 0,
      isWeb | isWindows | isLinux
          ? ui.PixelFormat.rgba8888
          : ui.PixelFormat.bgra8888,
    );
    createWatch?.stop();
    if (isCurrentSession != null && !isCurrentSession()) {
      image?.dispose();
      return;
    }
    if (parent.target?.id != pid) {
      image?.dispose();
      return;
    }
    if (createWatch != null) {
      recordVideoDiagCreate(
        display,
        createWatch.elapsedMicroseconds,
        startRound: startRound,
        startEpoch: startEpoch,
        rustRound: rustRound,
      );
    }
    await update(image, isCurrentSession: isCurrentSession);
  }

  Future<void> update(ui.Image? image,
      {bool Function()? isCurrentSession}) async {
    if (_disposeIfStale(image, isCurrentSession)) return;
    // Keep the last rendered frame during iOS silent reconnects so the canvas
    // never flashes black before the first post-reconnect frame arrives.
    if (isIOS &&
        image == null &&
        _image != null &&
        parent.target?.closed != true) {
      return;
    }
    if (_image == null && image != null) {
      if (isDesktop || isWebDesktop) {
        await parent.target?.canvasModel
            .updateViewStyle(isCurrentSession: isCurrentSession);
        if (_disposeIfStale(image, isCurrentSession)) return;
        await parent.target?.canvasModel
            .updateScrollStyle(isCurrentSession: isCurrentSession);
        if (_disposeIfStale(image, isCurrentSession)) return;
        await parent.target?.canvasModel
            .initializeEdgeScrollEdgeThickness(isCurrentSession: isCurrentSession);
        if (_disposeIfStale(image, isCurrentSession)) return;
      }
      if (parent.target != null) {
        if (_disposeIfStale(image, isCurrentSession)) return;
        await initializeCursorAndCanvas(parent.target!,
            isCurrentSession: isCurrentSession);
      }
    }
    if (_disposeIfStale(image, isCurrentSession)) return;
    final previousImage = _image;
    final dimensionsChanged = image != null &&
        (previousImage == null ||
            previousImage.width != image.width ||
            previousImage.height != image.height);
    _image?.dispose();
    _image = image;
    if (image != null) {
      final canvasModel = parent.target?.canvasModel;
      if (canvasModel != null &&
          (isIOS || canvasModel.iosUnifiedViewportEnabled)) {
        if (canvasModel.hasPendingIosReconnectViewState) {
          final restored =
              canvasModel.restoreIosReconnectViewState(imageCommitted: true);
          if (!restored &&
              !canvasModel.hasPendingIosReconnectViewState &&
              parent.target?.closed != true &&
              (isCurrentSession?.call() ?? true)) {
            unawaited(canvasModel
                .updateViewStyle(isCurrentSession: isCurrentSession));
          }
        } else if (canvasModel.iosUnifiedViewportEnabled && dimensionsChanged) {
          canvasModel.onIosBitmapCommitted();
        }
      }
      notifyListeners();
    }
  }

  bool _disposeIfStale(ui.Image? image, bool Function()? isCurrentSession) {
    if (image == null || isCurrentSession == null) return false;
    if (isCurrentSession()) return false;
    image.dispose();
    return true;
  }

  // mobile only
  double get maxScale {
    if (_image == null) return 1.5;
    final canvasModel = parent.target?.canvasModel;
    if (canvasModel != null && canvasModel.iosUnifiedViewportEnabled) {
      final displaySize = iosLogicalDisplaySize(
        bitmapWidth: _image!.width.toDouble(),
        bitmapHeight: _image!.height.toDouble(),
        linuxDisplayScale: canvasModel.iosDisplayScale,
      );
      return iosScaleLimits(
        baseViewport: canvasModel.iosBaseViewportForLimits,
        logicalDisplaySize: displaySize,
      ).maxScale;
    }
    final size = parent.target!.canvasModel.getSize();
    final xscale = size.width / _image!.width;
    final yscale = size.height / _image!.height;
    return max(1.5, max(xscale, yscale));
  }

  // mobile only
  double get minScale {
    if (_image == null) return 1.5;
    final canvasModel = parent.target?.canvasModel;
    if (canvasModel != null && canvasModel.iosUnifiedViewportEnabled) {
      final displaySize = iosLogicalDisplaySize(
        bitmapWidth: _image!.width.toDouble(),
        bitmapHeight: _image!.height.toDouble(),
        linuxDisplayScale: canvasModel.iosDisplayScale,
      );
      return iosScaleLimits(
        baseViewport: canvasModel.iosBaseViewportForLimits,
        logicalDisplaySize: displaySize,
      ).minScale;
    }
    final size = parent.target!.canvasModel.getSize();
    final xscale = size.width / _image!.width;
    final yscale = size.height / _image!.height;
    return isIOS ? min(xscale, yscale) : min(xscale, yscale) / 1.5;
  }

  updateUserTextureRender() {
    final preValue = _useTextureRender;
    _useTextureRender = isDesktop && bind.mainGetUseTextureRender();
    if (preValue != _useTextureRender) {
      notifyListeners();
    }
  }

  setUseTextureRender(bool value) {
    _useTextureRender = value;
    notifyListeners();
  }

  void disposeImage() {
    _image?.dispose();
    _image = null;
    _resetVideoDiags();
  }

  void _resetVideoDiags() {
    _videoDiags.clear();
    _videoDiagEpoch++;
  }

  _VideoDiag? _videoDiagFor(int display, int round) {
    final key = '$display:$round';
    final existing = _videoDiags[key];
    if (existing != null) return existing;
    _videoDiags.removeWhere((_, diag) => diag.round < round);
    if (_videoDiags.length >= kMaxVideoDiags) return null;
    final diag = _VideoDiag(display, round);
    _videoDiags[key] = diag;
    return diag;
  }

  void recordVideoDiagFetch(int display, int micros, {int? rustRound}) {
    if (!kEnableVideoDiag) return;
    if (parent.target?.closed == true) return;
    if (rustRound != null) {
      if (parent.target?.ffiModel.isRustRoundCurrent(rustRound) != true) {
        return;
      }
      _videoDiagFor(display, rustRound)?.record(fetchMicros: micros);
      return;
    }
    final round = parent.target?.ffiModel.connectionRound ?? -1;
    _videoDiagFor(display, round)?.record(fetchMicros: micros);
  }

  void recordVideoDiagCreate(int display, int micros,
      {required int startRound, required int startEpoch, int? rustRound}) {
    if (!kEnableVideoDiag) return;
    if (parent.target?.closed == true) return;
    if (startEpoch != _videoDiagEpoch) return;
    if (rustRound != null) {
      if (rustRound != startRound ||
          parent.target?.ffiModel.isRustRoundCurrent(rustRound) != true) {
        return;
      }
      _videoDiagFor(display, rustRound)?.record(createMicros: micros);
      return;
    }
    final round = parent.target?.ffiModel.connectionRound ?? -1;
    if (round != startRound) return;
    _videoDiagFor(display, round)?.record(createMicros: micros);
  }

  void clearVideoDiag() {
    _resetVideoDiags();
  }
}

enum ScrollStyle {
  scrollbar(kRemoteScrollStyleBar),
  scrollauto(kRemoteScrollStyleAuto),
  scrolledge(kRemoteScrollStyleEdge);

  const ScrollStyle(this.stringValue);

  final String stringValue;

  String toJson() {
    return name;
  }

  static ScrollStyle fromJson(String json, [ScrollStyle? fallbackValue]) {
    switch (json) {
      case 'scrollbar':
        return scrollbar;
      case 'scrollauto':
        return scrollauto;
      case 'scrolledge':
        return scrolledge;
    }

    if (fallbackValue != null) {
      return fallbackValue;
    }

    throw ArgumentError("Unknown ScrollStyle JSON value: '$json'");
  }

  @override
  String toString() {
    return stringValue;
  }

  static ScrollStyle fromString(String string, [ScrollStyle? fallbackValue]) {
    switch (string) {
      case kRemoteScrollStyleBar:
        return scrollbar;
      case kRemoteScrollStyleAuto:
        return scrollauto;
      case kRemoteScrollStyleEdge:
        return scrolledge;
    }

    if (fallbackValue != null) {
      return fallbackValue;
    }

    throw ArgumentError("Unknown ScrollStyle string value: '$string'");
  }
}

class ViewStyle {
  final String style;
  final double width;
  final double height;
  final int displayWidth;
  final int displayHeight;
  ViewStyle({
    required this.style,
    required this.width,
    required this.height,
    required this.displayWidth,
    required this.displayHeight,
  });

  static defaultViewStyle() {
    final desktop = (isDesktop || isWebDesktop);
    final w =
        desktop ? kDesktopDefaultDisplayWidth : kMobileDefaultDisplayWidth;
    final h =
        desktop ? kDesktopDefaultDisplayHeight : kMobileDefaultDisplayHeight;
    return ViewStyle(
      style: '',
      width: w.toDouble(),
      height: h.toDouble(),
      displayWidth: w,
      displayHeight: h,
    );
  }

  static int _double2Int(double v) => (v * 100).round().toInt();

  @override
  bool operator ==(Object other) =>
      other is ViewStyle &&
      other.runtimeType == runtimeType &&
      _innerEqual(other);

  bool _innerEqual(ViewStyle other) {
    return style == other.style &&
        ViewStyle._double2Int(other.width) == ViewStyle._double2Int(width) &&
        ViewStyle._double2Int(other.height) == ViewStyle._double2Int(height) &&
        other.displayWidth == displayWidth &&
        other.displayHeight == displayHeight;
  }

  @override
  int get hashCode => Object.hash(
        style,
        ViewStyle._double2Int(width),
        ViewStyle._double2Int(height),
        displayWidth,
        displayHeight,
      ).hashCode;

  double get scale {
    double s = 1.0;
    if (style == kRemoteViewStyleAdaptive) {
      if (width != 0 &&
          height != 0 &&
          displayWidth != 0 &&
          displayHeight != 0) {
        final s1 = width / displayWidth;
        final s2 = height / displayHeight;
        s = s1 < s2 ? s1 : s2;
      }
    } else if (style == kRemoteViewStyleCustom) {
      // Custom scale is session-scoped and applied in CanvasModel.updateViewStyle()
    }
    return s;
  }
}

double iosScaleForViewStyle({
  required String style,
  required Size baseViewport,
  required Size logicalDisplaySize,
  double customScale = 1.0,
  bool ignoreDpi = false,
  double devicePixelRatio = 1.0,
  double fallbackScale = 1.0,
}) {
  final limits = iosScaleLimits(
    baseViewport: baseViewport,
    logicalDisplaySize: logicalDisplaySize,
  );
  final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
      ? devicePixelRatio
      : 1.0;
  double nextScale;
  if (style == kRemoteViewStyleAdaptive) {
    nextScale = limits.minScale;
  } else if (style == kRemoteViewStyleOriginal) {
    nextScale = ignoreDpi ? 1.0 / dpr : 1.0;
  } else if (style == kRemoteViewStyleCustom) {
    nextScale = customScale.isFinite && customScale > 0
        ? customScale
        : fallbackScale;
    if (ignoreDpi) nextScale /= dpr;
  } else {
    nextScale = fallbackScale;
  }
  if (!nextScale.isFinite || nextScale <= 0) {
    nextScale = limits.minScale;
  }
  return nextScale < limits.minScale ? limits.minScale : nextScale;
}

enum EdgeScrollState {
  inactive,
  armed,
  active,
}

class EdgeScrollFallbackState {
  final CanvasModel _owner;

  late Ticker _ticker;

  Duration _lastTotalElapsed = Duration.zero;
  bool _nextEventIsFirst = true;
  Vector2 _encroachment = Vector2.zero();

  EdgeScrollFallbackState(this._owner, TickerProvider tickerProvider) {
    _ticker = tickerProvider.createTicker(emitTick);
  }

  void setEncroachment(Vector2 encroachment) {
    _encroachment = encroachment;
  }

  void emitTick(Duration totalElapsed) {
    if (_nextEventIsFirst) {
      _lastTotalElapsed = totalElapsed;
      _nextEventIsFirst = false;
    } else {
      final thisTickElapsed = totalElapsed - _lastTotalElapsed;

      const double kFrameTime = 1000.0 / 60.0;
      const double kSpeedFactor = 0.1;

      var delta = _encroachment *
          (kSpeedFactor * thisTickElapsed.inMilliseconds / kFrameTime);

      _owner.performEdgeScroll(delta);

      _lastTotalElapsed = totalElapsed;
    }
  }

  void start() {
    if (!_ticker.isActive) {
      _nextEventIsFirst = true;
      _ticker.start();
    }
  }

  void stop() {
    _ticker.stop();
  }
}

class _IosReconnectViewState {
  const _IosReconnectViewState({
    required this.x,
    required this.y,
    required this.scale,
    required this.displayId,
    required this.displayRect,
    required this.bitmapWidth,
    required this.bitmapHeight,
    required this.linuxDisplayScale,
    required this.orientation,
  });

  final double x;
  final double y;
  final double scale;
  final int displayId;
  final Rect? displayRect;
  final int bitmapWidth;
  final int bitmapHeight;
  final double linuxDisplayScale;
  final Orientation? orientation;
}

class CanvasModel with ChangeNotifier {
  // image offset of canvas
  double _x = 0;
  // image offset of canvas
  double _y = 0;
  // image scale
  double _scale = 1.0;
  bool _locked = false;
  double _devicePixelRatio = 1.0;
  Size _size = Size.zero;
  double _mobileBottomOverlayHeight = 0.0;
  // the tabbar over the image
  // double tabBarHeight = 0.0;
  // the window border's width
  // double windowBorderWidth = 0.0;
  // remote id
  String id = '';
  late final SessionID sessionId;
  // scroll offset x percent
  double _scrollX = 0.0;
  // scroll offset y percent
  double _scrollY = 0.0;
  ScrollStyle _scrollStyle = ScrollStyle.scrollauto;
  // edge scroll mode: trigger scrolling when the cursor is close to the edge of the view
  int _edgeScrollEdgeThickness = 100;
  // tracks whether edge scroll should be active, prevents spurious
  // scrolling when the cursor enters the view from outside
  EdgeScrollState _edgeScrollState = EdgeScrollState.inactive;
  // fallback strategy for when Bump Mouse isn't available
  late EdgeScrollFallbackState _edgeScrollFallbackState;
  // to avoid hammering a non-functional Bump Mouse
  bool _bumpMouseIsWorking = true;
  ViewStyle _lastViewStyle = ViewStyle.defaultViewStyle();

  Timer? _timerMobileFocusCanvasCursor;
  Timer? _timerMobileRestoreCanvasOffset;
  Offset? _offsetBeforeMobileSoftKeyboard;
  double? _scaleBeforeMobileSoftKeyboard;
  Orientation? _orientationBeforeMobileSoftKeyboard;
  Orientation? _appliedOrientation;

  // `isMobileCanvasChanged` is used to avoid canvas reset when changing the input method
  // after showing the soft keyboard.
  bool isMobileCanvasChanged = false;
  final Map<Orientation, (double x, double y, double scale)>
      _iosOrientationViewStates = {};
  _IosReconnectViewState? _iosSavedReconnectViewState;

  bool _iosUnifiedViewportEnabled = false;
  Size? _iosViewportSize;
  Size? _iosBaseViewportSize;
  Size? _iosCommittedDisplaySize;
  double? _iosCommittedDisplayScale;
  double? _iosCustomScale;
  Orientation? _iosWindowOrientation;
  Offset _iosCanvasOrigin = Offset.zero;
  double _iosUserX = 0;
  double _iosUserY = 0;
  double _iosUserScale = 1.0;
  bool _iosPoseInitialized = false;
  bool _iosViewportNotifyScheduled = false;
  int _iosViewportNotifyEpoch = 0;

  final ScrollController _horizontal = ScrollController();
  final ScrollController _vertical = ScrollController();

  final _imageOverflow = false.obs;

  WeakReference<FFI> parent;

  CanvasModel(this.parent) {
    sessionId = parent.target!.sessionId;
  }

  double get x => _x;
  double get y => _y;
  double get scale => _scale;
  bool get locked => _locked;
  double get devicePixelRatio => _devicePixelRatio;
  Size get size => _size;
  ScrollStyle get scrollStyle => _scrollStyle;
  ViewStyle get viewStyle => _lastViewStyle;
  RxBool get imageOverflow => _imageOverflow;
  bool get hasPendingIosReconnectViewState =>
      (isIOS || _iosUnifiedViewportEnabled) &&
      _iosSavedReconnectViewState != null;
  bool get iosUnifiedViewportEnabled => _iosUnifiedViewportEnabled;
  Size? get iosViewportSize => _iosViewportSize;
  Size? get iosBaseViewportSize => _iosBaseViewportSize;
  Offset get iosCanvasViewportOrigin => _iosCanvasOrigin;
  Orientation? get iosWindowOrientation => _iosWindowOrientation;
  Size get iosBaseViewportForLimits =>
      _iosBaseViewportSize ?? _iosViewportSize ?? getSize();

  @visibleForTesting
  void debugSetIosViewStyle(String style, {double? customScale}) {
    final base = iosBaseViewportForLimits;
    final display = _iosLogicalDisplaySizeForStyle;
    _lastViewStyle = ViewStyle(
      style: style,
      width: base.width,
      height: base.height,
      displayWidth: (display?.width ?? getDisplayWidth().toDouble()).round(),
      displayHeight: (display?.height ?? getDisplayHeight().toDouble()).round(),
    );
    _iosCustomScale = customScale;
  }

  double get iosDisplayScale {
    if (parent.target?.ffiModel.isPeerLinux != true) return 1.0;
    final displays =
        parent.target?.ffiModel.pi.getCurDisplays() ?? const <Display>[];
    if (displays.isEmpty) return 1.0;
    final scale = displays.first.scale;
    return scale.isFinite && scale > 0 ? scale : 1.0;
  }

  Size? get iosLogicalDisplaySizeForImage {
    final image = parent.target?.imageModel.image;
    if (image == null || image.width <= 0 || image.height <= 0) return null;
    return iosLogicalDisplaySize(
      bitmapWidth: image.width.toDouble(),
      bitmapHeight: image.height.toDouble(),
      linuxDisplayScale: iosDisplayScale,
    );
  }

  Object get iosViewportSignature {
    final viewport = _iosViewportSize;
    final rect = parent.target?.ffiModel.rect;
    final image = parent.target?.imageModel.image;
    return Object.hash(
      sessionId,
      parent.target?.sessionGeneration,
      parent.target?.ffiModel.iosReconnectEpoch,
      parent.target?.ffiModel.rustConnectionRound,
      parent.target?.ffiModel.pi.currentDisplay,
      viewport?.width,
      viewport?.height,
      _iosCanvasOrigin,
      _iosBaseViewportSize,
      _iosWindowOrientation,
      rect?.left,
      rect?.top,
      rect?.width,
      rect?.height,
      iosDisplayScale,
      image?.width,
      image?.height,
    );
  }

  bool get _iosIsPortrait =>
      (_iosWindowOrientation ?? Orientation.portrait) == Orientation.portrait;

  Size? get _iosLogicalDisplaySizeForStyle {
    final fromImage = iosLogicalDisplaySizeForImage;
    if (fromImage != null) return fromImage;
    final displays =
        parent.target?.ffiModel.pi.getCurDisplays() ?? const <Display>[];
    if (displays.isNotEmpty &&
        displays.first.width > 0 &&
        displays.first.height > 0) {
      return iosLogicalDisplaySize(
        bitmapWidth: displays.first.width.toDouble(),
        bitmapHeight: displays.first.height.toDouble(),
        linuxDisplayScale: iosDisplayScale,
      );
    }
    final rect = parent.target?.ffiModel.rect;
    if (rect != null && rect.width > 0 && rect.height > 0) return rect.size;
    return null;
  }

  Size? get _iosEffectiveLogicalDisplaySize =>
      iosLogicalDisplaySizeForImage ?? _iosLogicalDisplaySizeForStyle;

  static bool _iosClose(double? a, double b) =>
      a != null && (a - b).abs() <= 1e-6;

  static bool _iosSizeClose(Size? a, Size b) =>
      a != null && _iosClose(a.width, b.width) && _iosClose(a.height, b.height);

  static bool _iosOffsetClose(Offset a, Offset b) =>
      _iosClose(a.dx, b.dx) && _iosClose(a.dy, b.dy);

  (double x, double y, double scale) _iosRestingPoseForOrientation({
    required Orientation orientation,
    required Size baseViewport,
    required double x,
    required double y,
    required double scale,
  }) {
    final display = _iosEffectiveLogicalDisplaySize;
    if (display == null ||
        baseViewport.width <= 0 ||
        baseViewport.height <= 0) {
      return (x, y, scale);
    }
    final limits = iosScaleLimits(
      baseViewport: baseViewport,
      logicalDisplaySize: display,
    );
    var nextScale = scale.isFinite && scale > 0 ? scale : limits.minScale;
    if (nextScale < limits.minScale) nextScale = limits.minScale;
    final scaled = Size(
      display.width * nextScale,
      display.height * nextScale,
    );
    final resting = clampIosCanvasTranslation(
      translation: Offset(x, y),
      viewportSize: baseViewport,
      scaledDisplaySize: scaled,
      isPortrait: orientation == Orientation.portrait,
      allowOverscroll: false,
    );
    return (resting.dx, resting.dy, nextScale);
  }

  void _refitIosAdaptiveIfDisplayChanged({
    required Size? previousDisplay,
    required Size? nextDisplay,
    required Size previousBase,
    required Size nextBase,
  }) {
    if (!_iosPoseInitialized ||
        _lastViewStyle.style != kRemoteViewStyleAdaptive ||
        previousDisplay == null ||
        nextDisplay == null ||
        previousBase.width <= 0 ||
        previousBase.height <= 0 ||
        nextBase.width <= 0 ||
        nextBase.height <= 0 ||
        _iosSizeClose(previousDisplay, nextDisplay)) {
      return;
    }
    final previousMinScale = iosScaleLimits(
      baseViewport: previousBase,
      logicalDisplaySize: previousDisplay,
    ).minScale;
    if (!previousMinScale.isFinite || previousMinScale <= 0) return;
    final tolerance = max(1e-6, previousMinScale * 1e-3);
    if ((_iosUserScale - previousMinScale).abs() > tolerance) return;
    final nextMinScale = iosScaleLimits(
      baseViewport: nextBase,
      logicalDisplaySize: nextDisplay,
    ).minScale;
    final scaled = Size(
      nextDisplay.width * nextMinScale,
      nextDisplay.height * nextMinScale,
    );
    final centered = clampIosCanvasTranslation(
      translation: Offset(
        (nextBase.width - scaled.width) / 2.0,
        (nextBase.height - scaled.height) / 2.0,
      ),
      viewportSize: nextBase,
      scaledDisplaySize: scaled,
      isPortrait: _iosIsPortrait,
      allowOverscroll: false,
    );
    _iosUserX = centered.dx;
    _iosUserY = centered.dy;
    _iosUserScale = nextMinScale;
  }

  void commitIosViewport({
    required Size viewportSize,
    required Size baseViewportSize,
    required Orientation windowOrientation,
    Offset canvasOrigin = Offset.zero,
  }) {
    final v = Size(
      viewportSize.width.isFinite ? max(0.0, viewportSize.width) : 0.0,
      viewportSize.height.isFinite ? max(0.0, viewportSize.height) : 0.0,
    );
    final b = Size(
      baseViewportSize.width.isFinite
          ? max(0.0, baseViewportSize.width)
          : 0.0,
      baseViewportSize.height.isFinite
          ? max(0.0, baseViewportSize.height)
          : 0.0,
    );
    final display = _iosEffectiveLogicalDisplaySize;
    final displayScale = iosDisplayScale;
    final sameViewport = _iosUnifiedViewportEnabled &&
        _iosPoseInitialized &&
        _iosSizeClose(_iosViewportSize, v) &&
        _iosSizeClose(_iosBaseViewportSize, b) &&
        _iosWindowOrientation == windowOrientation &&
        _iosOffsetClose(_iosCanvasOrigin, canvasOrigin) &&
        display != null &&
        _iosSizeClose(_iosCommittedDisplaySize, display) &&
        _iosClose(_iosCommittedDisplayScale, displayScale);
    if (sameViewport) {
      return;
    }
    final changed = !_iosUnifiedViewportEnabled ||
        !_iosSizeClose(_iosViewportSize, v) ||
        !_iosSizeClose(_iosBaseViewportSize, b) ||
        _iosWindowOrientation != windowOrientation ||
        !_iosOffsetClose(_iosCanvasOrigin, canvasOrigin) ||
        display == null ||
        !_iosSizeClose(_iosCommittedDisplaySize, display) ||
        !_iosClose(_iosCommittedDisplayScale, displayScale);
    _iosUnifiedViewportEnabled = true;
    final previousApplied = _appliedOrientation;
    final orientationChanged =
        previousApplied != null && previousApplied != windowOrientation;
    if (orientationChanged && _iosPoseInitialized) {
      final previousBase = _iosBaseViewportSize ?? _iosViewportSize ?? b;
      _iosOrientationViewStates[previousApplied] =
          _iosRestingPoseForOrientation(
        orientation: previousApplied,
        baseViewport: previousBase,
        x: _iosUserX,
        y: _iosUserY,
        scale: _iosUserScale,
      );
    }
    final previousDisplay = _iosCommittedDisplaySize;
    final previousBase = _iosBaseViewportSize ?? _iosViewportSize ?? b;
    _iosViewportSize = v;
    _iosBaseViewportSize = b;
    _iosCanvasOrigin = canvasOrigin;
    _iosWindowOrientation = windowOrientation;
    _size = v;
    if (previousApplied == null) {
      _appliedOrientation = windowOrientation;
    } else if (orientationChanged) {
      _appliedOrientation = windowOrientation;
      final saved = _iosOrientationViewStates[windowOrientation];
      if (saved != null) {
        final restored = _iosRestingPoseForOrientation(
          orientation: windowOrientation,
          baseViewport: b,
          x: saved.$1,
          y: saved.$2,
          scale: saved.$3,
        );
        _iosUserX = restored.$1;
        _iosUserY = restored.$2;
        _iosUserScale = restored.$3;
        _iosPoseInitialized = true;
      } else if (display != null && b.width > 0 && b.height > 0) {
        final nextScale = iosScaleForViewStyle(
          style: _lastViewStyle.style,
          baseViewport: b,
          logicalDisplaySize: display,
          customScale: _iosCustomScale ?? 1.0,
          ignoreDpi: kIgnoreDpi,
          devicePixelRatio: ui.window.devicePixelRatio,
          fallbackScale: _iosUserScale,
        );
        final scaled = Size(
          display.width * nextScale,
          display.height * nextScale,
        );
        final centered = clampIosCanvasTranslation(
          translation: Offset(
            (b.width - scaled.width) / 2.0,
            (b.height - scaled.height) / 2.0,
          ),
          viewportSize: b,
          scaledDisplaySize: scaled,
          isPortrait: windowOrientation == Orientation.portrait,
          allowOverscroll: false,
        );
        _iosUserX = centered.dx;
        _iosUserY = centered.dy;
        _iosUserScale = nextScale;
        _iosPoseInitialized = true;
      }
    }
    if (!_iosPoseInitialized && display != null) {
      final currentScale = _scale.isFinite && _scale > 0 ? _scale : 1.0;
      _iosUserX = _x;
      _iosUserY = _y;
      _iosUserScale = currentScale;
      _iosPoseInitialized = true;
    }
    if (!orientationChanged && _iosPoseInitialized) {
      _refitIosAdaptiveIfDisplayChanged(
        previousDisplay: previousDisplay,
        nextDisplay: display,
        previousBase: previousBase,
        nextBase: b,
      );
    }
    _projectIosUserPose();
    _syncIosViewStyle();
    _iosCommittedDisplaySize = display;
    _iosCommittedDisplayScale = displayScale;
    if (changed) _scheduleIosViewportNotify();
  }

  void _scheduleIosViewportNotify() {
    if (_iosViewportNotifyScheduled) return;
    _iosViewportNotifyScheduled = true;
    final startSessionId = sessionId;
    final startGeneration = parent.target?.sessionGeneration;
    final startRound = parent.target?.ffiModel.connectionRound;
    final startEpoch = parent.target?.ffiModel.iosReconnectEpoch;
    final startNotifyEpoch = _iosViewportNotifyEpoch;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _iosViewportNotifyScheduled = false;
      if (startNotifyEpoch != _iosViewportNotifyEpoch) return;
      final ffi = parent.target;
      if (ffi == null || ffi.closed) return;
      if (ffi.sessionId != startSessionId ||
          ffi.sessionGeneration != startGeneration ||
          ffi.ffiModel.connectionRound != startRound ||
          ffi.ffiModel.iosReconnectEpoch != startEpoch) {
        return;
      }
      notifyListeners();
    });
  }

  void onIosBitmapCommitted() {
    if (!_iosUnifiedViewportEnabled) return;
    final display = _iosEffectiveLogicalDisplaySize;
    if (display == null) return;
    final previousDisplay = _iosCommittedDisplaySize;
    final displayScale = iosDisplayScale;
    final base = iosBaseViewportForLimits;
    if (!_iosPoseInitialized) {
      _iosUserX = _x;
      _iosUserY = _y;
      _iosUserScale = _scale.isFinite && _scale > 0 ? _scale : 1.0;
      _iosPoseInitialized = true;
    } else if (base.width > 0 && base.height > 0) {
      _refitIosAdaptiveIfDisplayChanged(
        previousDisplay: previousDisplay,
        nextDisplay: display,
        previousBase: base,
        nextBase: base,
      );
    }
    _projectIosUserPose();
    _syncIosViewStyle();
    _iosCommittedDisplaySize = display;
    _iosCommittedDisplayScale = displayScale;
    notifyListeners();
  }

  void _projectIosUserPose({bool allowOverscroll = false}) {
    final viewport = _iosViewportSize;
    final display = _iosEffectiveLogicalDisplaySize;
    if (viewport == null || display == null) return;
    if (viewport.width <= 0 || viewport.height <= 0) return;
    final limits = iosScaleLimits(
      baseViewport: iosBaseViewportForLimits,
      logicalDisplaySize: display,
    );
    var nextScale = _iosUserScale;
    if (!nextScale.isFinite || nextScale <= 0) nextScale = limits.minScale;
    if (nextScale < limits.minScale) nextScale = limits.minScale;
    final scaled = Size(
      display.width * nextScale,
      display.height * nextScale,
    );
    final next = clampIosCanvasTranslation(
      translation: Offset(_iosUserX, _iosUserY),
      viewportSize: viewport,
      scaledDisplaySize: scaled,
      isPortrait: _iosIsPortrait,
      allowOverscroll: allowOverscroll,
    );
    _scale = nextScale;
    _x = next.dx;
    _y = next.dy;
  }

  void setMobileBottomOverlayHeight(double height) {
    final next = max(0.0, height);
    if ((_mobileBottomOverlayHeight - next).abs() < 0.5) return;
    _mobileBottomOverlayHeight = next;
    // The keyboard panel is transient. Recompute the available canvas area
    // while keeping the user's current zoom and pan position intact.
    updateSize();
    notifyListeners();
  }

  void setLocked(bool value) {
    if (_locked == value) return;
    _locked = value;
    notifyListeners();
  }

  _resetScroll() => setScrollPercent(0.0, 0.0);

  void setScrollPercent(double x, double y) {
    _scrollX = x.isFinite ? x : 0.0;
    _scrollY = y.isFinite ? y : 0.0;
  }

  void pushScrollPositionToUI(double scrollPixelX, double scrollPixelY) {
    if (_horizontal.hasClients) {
      _horizontal.jumpTo(scrollPixelX);
    }
    if (_vertical.hasClients) {
      _vertical.jumpTo(scrollPixelY);
    }
  }

  ScrollController get scrollHorizontal => _horizontal;
  ScrollController get scrollVertical => _vertical;
  double get scrollX => _scrollX;
  double get scrollY => _scrollY;

  static double get leftToEdge =>
      isDesktop ? windowBorderWidth + kDragToResizeAreaPadding.left : 0;
  static double get rightToEdge =>
      isDesktop ? windowBorderWidth + kDragToResizeAreaPadding.right : 0;
  static double get topToEdge => isDesktop
      ? tabBarHeight + windowBorderWidth + kDragToResizeAreaPadding.top
      : 0;
  static double get bottomToEdge =>
      isDesktop ? windowBorderWidth + kDragToResizeAreaPadding.bottom : 0;

  Size getSize() {
    if (_iosUnifiedViewportEnabled) {
      return _iosViewportSize ?? Size.zero;
    }
    final mediaData = MediaQueryData.fromView(ui.window);
    final size = mediaData.size;
    // If minimized, w or h may be negative here.
    double w = size.width - leftToEdge - rightToEdge;
    double h = size.height - topToEdge - bottomToEdge;
    if (isMobile) {
      // Account for horizontal safe area insets on both orientations.
      w = w - mediaData.padding.left - mediaData.padding.right;
      // The iOS panel reports the entire occupied area, including the IME.
      h = h -
          max(mediaData.viewInsets.bottom, _mobileBottomOverlayHeight) -
          (parent.target?.cursorModel.keyHelpToolsRectToAdjustCanvas?.bottom ??
              0);
      // Orientation-specific handling:
      //  - Portrait: additionally subtract top padding (e.g. status bar / notch)
      //  - Landscape: does not subtract mediaData.padding.top/bottom (home indicator auto-hides)
      final isPortrait = size.height > size.width;
      if (isPortrait) {
        // In portrait mode, subtract the top safe-area padding (e.g. status bar / notch)
        // so the remote image is not truncated, while keeping the bottom inset to avoid
        // introducing unnecessary blank space around the canvas.
        //
        // iOS -> Android, portrait, adjust mode:
        // h = h (no padding subtracted): top and bottom are truncated
        //   https://github.com/user-attachments/assets/30ed4559-c27e-432b-847f-8fec23c9f998
        // h = h - top - bottom: extra blank spaces appear
        //   https://github.com/user-attachments/assets/12a98817-3b4e-43aa-be0f-4b03cf364b7e
        // h = h - top (current): works fine
        //   https://github.com/user-attachments/assets/95f047f2-7f47-4a36-8113-5023989a0c81
        h = h - mediaData.padding.top;
      }
    }
    return Size(w < 0 ? 0 : w, h < 0 ? 0 : h);
  }

  // mobile only
  double getAdjustY() {
    if (_iosUnifiedViewportEnabled) return 0.0;
    final bottom =
        parent.target?.cursorModel.keyHelpToolsRectToAdjustCanvas?.bottom ?? 0;
    return max(bottom - MediaQueryData.fromView(ui.window).padding.top, 0);
  }

  updateSize() {
    if (_iosUnifiedViewportEnabled) {
      _size = _iosViewportSize ?? Size.zero;
    } else {
      _size = getSize();
    }
  }

  updateViewStyle({
    refreshMousePos = true,
    notify = true,
    bool Function()? isCurrentSession,
  }) async {
    bool isStale() =>
        isCurrentSession != null && !isCurrentSession();
    final startSessionId = sessionId;
    final startSessionGeneration = parent.target?.sessionGeneration;
    final startDisplayId = parent.target?.ffiModel.pi.currentDisplay;
    final startDisplayRect = parent.target?.ffiModel.rect;
    final startDisplayScale = iosDisplayScale;
    bool isIosStyleStale() {
      if (!_iosUnifiedViewportEnabled) return false;
      final ffi = parent.target;
      if (ffi == null || ffi.closed) return true;
      return ffi.sessionId != startSessionId ||
          ffi.sessionGeneration != startSessionGeneration ||
          ffi.ffiModel.pi.currentDisplay != startDisplayId ||
          ffi.ffiModel.rect != startDisplayRect ||
          (iosDisplayScale - startDisplayScale).abs() > 1e-6;
    }
    final style = await bind.sessionGetViewStyle(sessionId: sessionId);
    if (style == null || isStale() || isIosStyleStale()) {
      return;
    }

    if (_iosUnifiedViewportEnabled) {
      var customScale = 1.0;
      if (style == kRemoteViewStyleCustom) {
        try {
          customScale = await getSessionCustomScale(sessionId);
          _iosCustomScale = customScale;
        } catch (e, stack) {
          debugPrint('Error in getSessionCustomScale: $e');
          debugPrintStack(stackTrace: stack);
          customScale = 1.0;
        }
        if (isStale() || isIosStyleStale()) return;
      }
      final base = iosBaseViewportForLimits;
      final display =
          _iosLogicalDisplaySizeForStyle ?? _iosEffectiveLogicalDisplaySize;
      final displayWidth = display?.width ?? getDisplayWidth().toDouble();
      final displayHeight = display?.height ?? getDisplayHeight().toDouble();
      final viewStyle = ViewStyle(
        style: style,
        width: base.width,
        height: base.height,
        displayWidth: displayWidth.round(),
        displayHeight: displayHeight.round(),
      );
      if (_lastViewStyle == viewStyle && style != kRemoteViewStyleCustom) {
        return;
      }
      var nextScale =
          style == kRemoteViewStyleCustom ? customScale : viewStyle.scale;
      if (style == kRemoteViewStyleAdaptive && display != null) {
        nextScale = iosScaleLimits(
          baseViewport: base,
          logicalDisplaySize: display,
        ).minScale;
      }
      if (_lastViewStyle.style != viewStyle.style) {
        _resetScroll();
      }
      _lastViewStyle = viewStyle;
      _devicePixelRatio = ui.window.devicePixelRatio;
      if (kIgnoreDpi) {
        if (style == kRemoteViewStyleOriginal) {
          nextScale = 1.0 / _devicePixelRatio;
        } else if (nextScale != 0 && style == kRemoteViewStyleCustom) {
          nextScale /= _devicePixelRatio;
        }
      }
      if (display != null) {
        final minS = iosScaleLimits(
          baseViewport: base,
          logicalDisplaySize: display,
        ).minScale;
        if (!nextScale.isFinite || nextScale < minS) nextScale = minS;
      } else if (!nextScale.isFinite || nextScale <= 0) {
        nextScale = 1.0;
      }
      _iosUserScale = nextScale;
      _iosPoseInitialized = true;
      _resetCanvasOffset(displayWidth.round(), displayHeight.round());
      _syncIosViewStyle();
      final overflow = _x < 0 || y < 0;
      if (_imageOverflow.value != overflow) {
        _imageOverflow.value = overflow;
      }
      if (notify) {
        notifyListeners();
      }
      if (!isMobile && refreshMousePos) {
        parent.target?.inputModel.refreshMousePos();
      }
      tryUpdateScrollStyle(
        Duration.zero,
        style,
        isCurrentSession: isCurrentSession,
      );
      return;
    }

    updateSize();
    final displayWidth = getDisplayWidth();
    final displayHeight = getDisplayHeight();
    final viewStyle = ViewStyle(
      style: style,
      width: size.width,
      height: size.height,
      displayWidth: displayWidth,
      displayHeight: displayHeight,
    );
    // If only the Custom scale percent changed, proceed to update even if
    // the basic ViewStyle fields are equal.
    // In Custom scale mode, the scale percent can change independently of the other
    // ViewStyle fields and is not captured by the equality check. Therefore, we must
    // allow updates to proceed when style == kRemoteViewStyleCustom, even if the
    // rest of the ViewStyle fields are unchanged.
    if (_lastViewStyle == viewStyle && style != kRemoteViewStyleCustom) {
      return;
    }
    var nextScale = viewStyle.scale;

    // Apply custom scale percent when in Custom mode
    if (style == kRemoteViewStyleCustom) {
      try {
        nextScale = await getSessionCustomScale(sessionId);
        _iosCustomScale = nextScale;
      } catch (e, stack) {
        debugPrint('Error in getSessionCustomScale: $e');
        debugPrintStack(stackTrace: stack);
        nextScale = 1.0;
      }
      if (isStale()) return;
    }
    if (_lastViewStyle.style != viewStyle.style) {
      _resetScroll();
    }
    _lastViewStyle = viewStyle;
    _scale = nextScale;

    _devicePixelRatio = ui.window.devicePixelRatio;
    if (kIgnoreDpi) {
      if (style == kRemoteViewStyleOriginal) {
        _scale = 1.0 / _devicePixelRatio;
      } else if (_scale != 0 && style == kRemoteViewStyleCustom) {
        _scale /= _devicePixelRatio;
      }
    }
    _resetCanvasOffset(displayWidth, displayHeight);
    final overflow = _x < 0 || y < 0;
    if (_imageOverflow.value != overflow) {
      _imageOverflow.value = overflow;
    }
    if (notify) {
      notifyListeners();
    }
    if (!isMobile && refreshMousePos) {
      parent.target?.inputModel.refreshMousePos();
    }
    tryUpdateScrollStyle(
      Duration.zero,
      style,
      isCurrentSession: isCurrentSession,
    );
  }

  _resetCanvasOffset(int displayWidth, int displayHeight) {
    if (_iosUnifiedViewportEnabled) {
      final display = _iosEffectiveLogicalDisplaySize ??
          Size(displayWidth.toDouble(), displayHeight.toDouble());
      _centerIosUserPose(display);
      return;
    }
    _x = (size.width - displayWidth * _scale) / 2;
    _y = (size.height - displayHeight * _scale) / 2;
    if (isMobile) {
      _moveToCenterCursor();
    }
  }

  void _centerIosUserPose(Size display) {
    final base = _iosBaseViewportSize ?? _iosViewportSize;
    if (base == null || base.width <= 0 || base.height <= 0) return;
    final scale = _iosUserScale;
    var nextX = (base.width - display.width * scale) / 2.0;
    var nextY = (base.height - display.height * scale) / 2.0;
    final scaled = Size(display.width * scale, display.height * scale);
    if (isMobile) {
      final cursor = parent.target?.cursorModel;
      final imageRect = parent.target?.ffiModel.rect;
      if (cursor != null && imageRect != null) {
        final minX = base.width - scaled.width;
        final minY = base.height - scaled.height;
        final center = cursor.getCanvasOffsetToCenterCursor();
        if (minX < 0) {
          nextX = min(max(center.dx, minX), 0.0);
        }
        if (minY < 0) {
          nextY = min(max(center.dy, minY), 0.0);
        }
      }
    }
    _iosUserX = nextX;
    _iosUserY = nextY;
    _iosPoseInitialized = true;
    _projectIosUserPose();
  }

  tryUpdateScrollStyle(Duration duration, String? style,
      {bool Function()? isCurrentSession}) async {
    bool isStale() =>
        isCurrentSession != null && !isCurrentSession();
    if (_scrollStyle == ScrollStyle.scrollauto) return;
    style ??= await bind.sessionGetViewStyle(sessionId: sessionId);
    if (isStale()) return;
    if (style != kRemoteViewStyleOriginal && style != kRemoteViewStyleCustom) {
      return;
    }

    _resetScroll();

    Future.delayed(duration, () async {
      if (isStale()) return;
      updateScrollPercent();
    });
  }

  Future<void> updateScrollStyle(
      {bool Function()? isCurrentSession}) async {
    bool isStale() =>
        isCurrentSession != null && !isCurrentSession();
    final style = await bind.sessionGetScrollStyle(sessionId: sessionId);
    if (isStale()) return;

    _scrollStyle =
        style != null ? ScrollStyle.fromString(style) : ScrollStyle.scrollauto;

    if (_scrollStyle != ScrollStyle.scrollauto) {
      _resetScroll();
    }

    notifyListeners();
  }

  Future<void> initializeEdgeScrollEdgeThickness(
      {bool Function()? isCurrentSession}) async {
    bool isStale() =>
        isCurrentSession != null && !isCurrentSession();
    final savedValue =
        await bind.sessionGetEdgeScrollEdgeThickness(sessionId: sessionId);
    if (isStale()) return;

    if (savedValue != null) {
      _edgeScrollEdgeThickness = savedValue;
    }
  }

  void updateEdgeScrollEdgeThickness(int newThickness) {
    _edgeScrollEdgeThickness = newThickness;
    notifyListeners();
  }

  void update(double x, double y, double scale) {
    if (_iosUnifiedViewportEnabled) {
      _iosUserX = x.isFinite ? x : 0.0;
      _iosUserY = y.isFinite ? y : 0.0;
      _iosUserScale = scale.isFinite && scale > 0 ? scale : 1.0;
      _iosPoseInitialized = true;
      _projectIosUserPose();
    } else {
      _x = x;
      _y = y;
      _scale = scale;
    }
    notifyListeners();
  }

  bool get cursorEmbedded =>
      parent.target?.ffiModel._pi.cursorEmbedded ?? false;

  int getDisplayWidth() {
    final defaultWidth = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayWidth
        : kMobileDefaultDisplayWidth;
    return parent.target?.ffiModel.rect?.width.toInt() ?? defaultWidth;
  }

  int getDisplayHeight() {
    final defaultHeight = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayHeight
        : kMobileDefaultDisplayHeight;
    return parent.target?.ffiModel.rect?.height.toInt() ?? defaultHeight;
  }

  static double get windowBorderWidth => stateGlobal.windowBorderWidth.value;
  static double get tabBarHeight => stateGlobal.tabBarHeight;

  void activateLocalCursor() {
    if (isDesktop || isWebDesktop) {
      try {
        RemoteCursorMovedState.find(id).value = false;
      } catch (e) {
        //
      }
    }
  }

  void updateLocalCursor(double x, double y) {
    updateLocalCursorForRemote(x, y, null, null);
  }

  void updateLocalCursorForRemote(
      double x, double y, double? remoteX, double? remoteY) {
    if (parent.target?.ffiModel.viewOnly == true) return;
    // If keyboard is not permitted, do not move cursor when mouse is moving.
    if (parent.target != null && parent.target!.ffiModel.keyboard) {
      // Draw cursor if is not desktop.
      if (!(isDesktop || isWebDesktop)) {
        final cursorModel = parent.target!.cursorModel;
        if (remoteX != null && remoteY != null) {
          cursorModel.moveLocalToRemote(remoteX, remoteY);
        } else {
          cursorModel.moveLocal(x, y);
        }
      } else {
        try {
          RemoteCursorMovedState.find(id).value = false;
        } catch (e) {
          //
        }
      }
    }
  }

  void moveDesktopMouse(double x, double y) {
    if (size.width == 0 || size.height == 0) {
      return;
    }

    // On mobile platforms, move the canvas with the cursor.
    final dw = getDisplayWidth() * _scale;
    final dh = getDisplayHeight() * _scale;
    var dxOffset = 0;
    var dyOffset = 0;
    try {
      if (dw > size.width) {
        dxOffset = (x - dw * (x / size.width) - _x).toInt();
      }
      if (dh > size.height) {
        dyOffset = (y - dh * (y / size.height) - _y).toInt();
      }
    } catch (e) {
      debugPrintStack(
          label:
              '(x,y) ($x,$y), (_x,_y) ($_x,$_y), _scale $_scale, display size (${getDisplayWidth()},${getDisplayHeight()}), size $size, , $e');
      return;
    }

    _x += dxOffset;
    _y += dyOffset;
    if (dxOffset != 0 || dyOffset != 0) {
      notifyListeners();
    }
  }

  void initializeEdgeScrollFallback(TickerProvider tickerProvider) {
    _edgeScrollFallbackState = EdgeScrollFallbackState(this, tickerProvider);
  }

  void disableEdgeScroll() {
    _edgeScrollState = EdgeScrollState.inactive;
    cancelEdgeScroll();
  }

  void rearmEdgeScroll() {
    _edgeScrollState = EdgeScrollState.armed;
  }

  void cancelEdgeScroll() {
    _edgeScrollFallbackState.stop();
  }

  (Vector2, Vector2) getScrollInfo() {
    final scrollPixel = Vector2(
        _horizontal.hasClients ? _horizontal.position.pixels : 0,
        _vertical.hasClients ? _vertical.position.pixels : 0);

    final max = Vector2(
        _horizontal.hasClients ? _horizontal.position.maxScrollExtent : 0,
        _vertical.hasClients ? _vertical.position.maxScrollExtent : 0);

    return (scrollPixel, max);
  }

  void edgeScrollMouse(double x, double y) async {
    if ((_edgeScrollState == EdgeScrollState.inactive) ||
        (size.width == 0 || size.height == 0) ||
        !(_horizontal.hasClients || _vertical.hasClients)) {
      return;
    }

    if (_edgeScrollState == EdgeScrollState.armed) {
      // Edge scroll is armed to become active once the cursor
      // is observed within the rectangle interior to the
      // edge scroll regions. If the user has just moved the
      // cursor in from outside of the window, edge scrolling
      // doesn't happen yet.
      final clientArea = Rect.fromLTWH(0, 0, size.width, size.height);

      final innerZone = clientArea.deflate(_edgeScrollEdgeThickness.toDouble());

      if (innerZone.contains(Offset(x, y))) {
        _edgeScrollState = EdgeScrollState.active;
      } else {
        // Not yet.
        return;
      }
    }

    var dxOffset = 0.0;
    var dyOffset = 0.0;

    if (x < _edgeScrollEdgeThickness) {
      dxOffset = x - _edgeScrollEdgeThickness;
    } else if (x >= size.width - _edgeScrollEdgeThickness) {
      dxOffset = x - (size.width - _edgeScrollEdgeThickness);
    }

    if (y < _edgeScrollEdgeThickness) {
      dyOffset = y - _edgeScrollEdgeThickness;
    } else if (y >= size.height - _edgeScrollEdgeThickness) {
      dyOffset = y - (size.height - _edgeScrollEdgeThickness);
    }

    var encroachment = Vector2(dxOffset, dyOffset);

    var (scrollPixel, max) = getScrollInfo();

    encroachment.clamp(-scrollPixel, max - scrollPixel);

    if (encroachment.length2 == 0) {
      _edgeScrollFallbackState.stop();
    } else {
      var bumpAmount = -encroachment;

      // Round away from 0: this ensures that the mouse will be bumped clear of
      // whichever edge scroll zone(s) it is in
      bumpAmount.x += bumpAmount.x.sign * 0.5;
      bumpAmount.y += bumpAmount.y.sign * 0.5;

      var bumpMouseSucceeded = _bumpMouseIsWorking &&
          (await rustDeskWinManager.call(WindowType.Main, kWindowBumpMouse,
                  {"dx": bumpAmount.x.round(), "dy": bumpAmount.y.round()}))
              .result;

      if (bumpMouseSucceeded) {
        performEdgeScroll(encroachment);
      } else {
        // If we can't BumpMouse, then we switch to slower scrolling with autorepeat

        // Don't keep hammering BumpMouse if it's not working.
        _bumpMouseIsWorking = false;

        // Keep scrolling as long as the user is overtop of an edge.
        _edgeScrollFallbackState.setEncroachment(encroachment);
        _edgeScrollFallbackState.start();
      }
    }
  }

  void performEdgeScroll(Vector2 delta) {
    var (scrollPixel, max) = getScrollInfo();

    scrollPixel += delta;

    scrollPixel.clamp(Vector2.zero(), max);

    var scrollPixelPercent = scrollPixel.clone();

    scrollPixelPercent.divide(max);
    scrollPixelPercent.scale(100.0);

    setScrollPercent(scrollPixelPercent.x, scrollPixelPercent.y);
    pushScrollPositionToUI(scrollPixel.x, scrollPixel.y);

    notifyListeners();
  }

  bool get _iosViewStateEnabled => isIOS || _iosUnifiedViewportEnabled;

  void clearIosReconnectViewState() {
    if (!_iosViewStateEnabled) return;
    _iosSavedReconnectViewState = null;
  }

  void saveIosReconnectViewState() {
    if (!_iosViewStateEnabled) return;
    if (_iosSavedReconnectViewState != null) return;
    final image = parent.target?.imageModel.image;
    final ffiModel = parent.target?.ffiModel;
    if (ffiModel == null ||
        image == null ||
        image.width <= 0 ||
        image.height <= 0) {
      return;
    }
    final displayId = ffiModel.pi.currentDisplay;
    var x = _x;
    var y = _y;
    var scale = _scale;
    if (_iosUnifiedViewportEnabled && _iosPoseInitialized) {
      x = _iosUserX;
      y = _iosUserY;
      scale = _iosUserScale;
      final display = iosLogicalDisplaySize(
        bitmapWidth: image.width.toDouble(),
        bitmapHeight: image.height.toDouble(),
        linuxDisplayScale: iosDisplayScale,
      );
      final base = iosBaseViewportForLimits;
      if (base.width > 0 && base.height > 0) {
        final limits = iosScaleLimits(
          baseViewport: base,
          logicalDisplaySize: display,
        );
        if (!scale.isFinite || scale < limits.minScale) {
          scale = limits.minScale;
        }
        final scaled = Size(display.width * scale, display.height * scale);
        final resting = clampIosCanvasTranslation(
          translation: Offset(x, y),
          viewportSize: base,
          scaledDisplaySize: scaled,
          isPortrait:
              (_appliedOrientation ?? _iosWindowOrientation ?? Orientation.portrait) ==
                  Orientation.portrait,
          allowOverscroll: false,
        );
        x = resting.dx;
        y = resting.dy;
      }
    }
    _iosSavedReconnectViewState = _IosReconnectViewState(
      x: x,
      y: y,
      scale: scale,
      displayId: displayId,
      displayRect: ffiModel.rect,
      bitmapWidth: image.width,
      bitmapHeight: image.height,
      linuxDisplayScale: iosDisplayScale,
      orientation: _appliedOrientation ?? _iosWindowOrientation,
    );
  }

  bool restoreIosReconnectViewState({bool imageCommitted = false}) {
    if (!_iosViewStateEnabled) return false;
    final saved = _iosSavedReconnectViewState;
    if (saved == null) return false;
    final ffiModel = parent.target?.ffiModel;
    if (ffiModel == null) return false;
    if (ffiModel.pi.currentDisplay != saved.displayId) {
      if (ffiModel.pendingMonitorRestore == saved.displayId) return false;
      _iosSavedReconnectViewState = null;
      return false;
    }
    final image = parent.target?.imageModel.image;
    if (image == null ||
        image.width != saved.bitmapWidth ||
        image.height != saved.bitmapHeight) {
      if (imageCommitted) {
        _iosSavedReconnectViewState = null;
      }
      return false;
    }
    final displayRect = ffiModel.rect;
    if (displayRect == null ||
        displayRect != saved.displayRect ||
        (saved.linuxDisplayScale - iosDisplayScale).abs() > 1e-6) {
      _iosSavedReconnectViewState = null;
      return false;
    }
    if (saved.orientation != null &&
        saved.orientation != (_appliedOrientation ?? _iosWindowOrientation)) {
      _iosSavedReconnectViewState = null;
      return false;
    }
    _iosSavedReconnectViewState = null;
    _size = getSize();
    _syncIosViewStyle();
    if (_iosUnifiedViewportEnabled) {
      final display = iosLogicalDisplaySize(
        bitmapWidth: image.width.toDouble(),
        bitmapHeight: image.height.toDouble(),
        linuxDisplayScale: iosDisplayScale,
      );
      final limits = iosScaleLimits(
        baseViewport: iosBaseViewportForLimits,
        logicalDisplaySize: display,
      );
      var nextScale = saved.scale;
      if (!nextScale.isFinite || nextScale < limits.minScale) {
        nextScale = limits.minScale;
      }
      _iosUserX = saved.x;
      _iosUserY = saved.y;
      _iosUserScale = nextScale;
      _iosPoseInitialized = true;
      _projectIosUserPose();
    } else {
      var nextScale = saved.scale;
      final fitScale =
          min(_size.width / saved.bitmapWidth, _size.height / saved.bitmapHeight);
      if (nextScale < fitScale) {
        nextScale = fitScale;
      }
      _x = saved.x;
      _y = saved.y;
      _scale = nextScale;
      _clampIosCanvasOffset();
    }
    isMobileCanvasChanged = true;
    notifyListeners();
    return true;
  }

  void saveIosOrientationViewState(Orientation orientation) {
    if (!_iosViewStateEnabled) return;
    if (orientation != _appliedOrientation) return;
    if (_iosUnifiedViewportEnabled && _iosPoseInitialized) {
      final base = _iosBaseViewportSize ?? _iosViewportSize;
      _iosOrientationViewStates[orientation] = base != null
          ? _iosRestingPoseForOrientation(
              orientation: orientation,
              baseViewport: base,
              x: _iosUserX,
              y: _iosUserY,
              scale: _iosUserScale,
            )
          : (_iosUserX, _iosUserY, _iosUserScale);
      return;
    }
    final keyboardOffset = _offsetBeforeMobileSoftKeyboard;
    final keyboardScale = _scaleBeforeMobileSoftKeyboard;
    if (keyboardOffset != null &&
        keyboardScale != null &&
        _orientationBeforeMobileSoftKeyboard == orientation) {
      _iosOrientationViewStates[orientation] = (
        keyboardOffset.dx,
        keyboardOffset.dy,
        keyboardScale,
      );
      return;
    }
    _iosOrientationViewStates[orientation] = (_x, _y, _scale);
  }

  bool applyIosOrientation(Orientation orientation) {
    if (!_iosViewStateEnabled) return false;
    if (_iosUnifiedViewportEnabled) {
      return _appliedOrientation == orientation;
    }
    if (_appliedOrientation == orientation) return true;
    final previous = _appliedOrientation;
    if (previous != null) {
      saveIosOrientationViewState(previous);
    }
    _appliedOrientation = orientation;
    _iosWindowOrientation = orientation;
    return restoreIosOrientationViewState(orientation);
  }

  bool restoreIosOrientationViewState(Orientation orientation) {
    if (!_iosViewStateEnabled) return false;
    final saved = _iosOrientationViewStates[orientation];
    if (saved == null) return false;
    _size = getSize();
    _syncIosViewStyle();
    if (_iosUnifiedViewportEnabled) {
      final display = _iosEffectiveLogicalDisplaySize;
      var nextScale = saved.$3;
      if (display != null) {
        final limits = iosScaleLimits(
          baseViewport: iosBaseViewportForLimits,
          logicalDisplaySize: display,
        );
        if (!nextScale.isFinite || nextScale < limits.minScale) {
          nextScale = limits.minScale;
        }
      }
      _iosUserX = saved.$1;
      _iosUserY = saved.$2;
      _iosUserScale = nextScale;
      _iosPoseInitialized = true;
      _projectIosUserPose();
    } else {
      final image = parent.target?.imageModel.image;
      var nextScale = saved.$3;
      if (image != null && image.width > 0 && image.height > 0) {
        final fitScale =
            min(_size.width / image.width, _size.height / image.height);
        if (nextScale < fitScale) {
          nextScale = fitScale;
        }
      }
      _x = saved.$1;
      _y = saved.$2;
      _scale = nextScale;
      _clampIosCanvasOffset();
    }
    isMobileCanvasChanged = true;
    notifyListeners();
    return true;
  }

  void _syncIosViewStyle() {
    if (_iosUnifiedViewportEnabled) {
      final base = _iosBaseViewportSize ?? _size;
      final display = _iosLogicalDisplaySizeForStyle;
      _lastViewStyle = ViewStyle(
        style: _lastViewStyle.style,
        width: base.width,
        height: base.height,
        displayWidth: (display?.width ?? getDisplayWidth().toDouble()).round(),
        displayHeight:
            (display?.height ?? getDisplayHeight().toDouble()).round(),
      );
      return;
    }
    _lastViewStyle = ViewStyle(
      style: _lastViewStyle.style,
      width: _size.width,
      height: _size.height,
      displayWidth: getDisplayWidth(),
      displayHeight: getDisplayHeight(),
    );
  }

  void _clampIosCanvasOffset() {
    if (_iosUnifiedViewportEnabled) {
      final display = _iosEffectiveLogicalDisplaySize;
      final viewport = _iosViewportSize;
      if (display == null ||
          viewport == null ||
          viewport.width <= 0 ||
          viewport.height <= 0) {
        return;
      }
      final scaled = Size(display.width * _scale, display.height * _scale);
      final next = clampIosCanvasTranslation(
        translation: Offset(_x, _y),
        viewportSize: viewport,
        scaledDisplaySize: scaled,
        isPortrait: _iosIsPortrait,
        allowOverscroll: false,
      );
      _x = next.dx;
      _y = next.dy;
      return;
    }
    if (!isIOS) return;
    final image = parent.target?.imageModel.image;
    if (image == null) return;
    final size = getSize();
    final scaledW = image.width * _scale;
    final scaledH = image.height * _scale;
    if (scaledW <= size.width) {
      _x = (size.width - scaledW) / 2;
    } else {
      _x = _x.clamp(size.width - scaledW, 0.0).toDouble();
    }
    final adjust = getAdjustY();
    if (scaledH <= size.height) {
      _y = (size.height - scaledH) / 2 - adjust;
    } else {
      final top = (_y + adjust).clamp(size.height - scaledH, 0.0).toDouble();
      _y = top - adjust;
    }
  }

  void clampIosCanvasToResting() {
    if (_iosUnifiedViewportEnabled) {
      final beforeX = _x;
      final beforeY = _y;
      _clampIosCanvasOffset();
      if ((_x - beforeX).abs() > 1e-6 || (_y - beforeY).abs() > 1e-6) {
        notifyListeners();
      }
      return;
    }
    if (!isIOS) return;
    _clampIosCanvasOffset();
    notifyListeners();
  }

  Offset get iosRestingDisplayTranslation {
    if (!_iosUnifiedViewportEnabled) return Offset(_x, _y);
    final display = _iosEffectiveLogicalDisplaySize;
    final viewport = _iosViewportSize;
    if (display == null || viewport == null) return Offset(_x, _y);
    return clampIosCanvasTranslation(
      translation: Offset(_x, _y),
      viewportSize: viewport,
      scaledDisplaySize: Size(display.width * _scale, display.height * _scale),
      isPortrait: _iosIsPortrait,
      allowOverscroll: false,
    );
  }

  void applyIosOverscrollSnapFrame({
    required Offset start,
    required Offset target,
    required double t,
  }) {
    if (!_iosUnifiedViewportEnabled || !t.isFinite) return;
    final clamped = t.clamp(0.0, 1.0).toDouble();
    final nextX =
        clamped >= 1.0 ? target.dx : start.dx + (target.dx - start.dx) * clamped;
    final nextY =
        clamped >= 1.0 ? target.dy : start.dy + (target.dy - start.dy) * clamped;
    if ((nextX - _x).abs() < 1e-6 && (nextY - _y).abs() < 1e-6) return;
    _x = nextX;
    _y = nextY;
    notifyListeners();
  }

  panX(double dx) {
    if (_iosUnifiedViewportEnabled) {
      if (!dx.isFinite) return;
      final display = _iosEffectiveLogicalDisplaySize;
      final viewport = _iosViewportSize;
      if (display == null ||
          viewport == null ||
          viewport.width <= 0 ||
          viewport.height <= 0) {
        return;
      }
      final scaled = Size(display.width * _scale, display.height * _scale);
      final bounds = iosRestingAxisBounds(
        viewportAxis: viewport.width,
        scaledAxis: scaled.width,
        isVertical: false,
        isPortrait: _iosIsPortrait,
      );
      final oldX = _x;
      _x = (_x + dx).clamp(bounds.min, bounds.max).toDouble();
      if ((_x - oldX).abs() > 1e-6) {
        _iosUserX = _x;
      }
      _iosPoseInitialized = true;
      if (isMobile) {
        isMobileCanvasChanged = true;
      }
      notifyListeners();
      return;
    }
    _x += dx;
    _clampIosCanvasOffset();
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  resetOffset() {
    if (isWebDesktop) {
      updateViewStyle();
    } else if (_iosUnifiedViewportEnabled) {
      _iosUserScale = _scale;
      final display = _iosEffectiveLogicalDisplaySize ??
          Size(getDisplayWidth().toDouble(), getDisplayHeight().toDouble());
      _centerIosUserPose(display);
    } else {
      _resetCanvasOffset(getDisplayWidth(), getDisplayHeight());
    }
    notifyListeners();
  }

  panY(double dy) {
    if (_iosUnifiedViewportEnabled) {
      if (!dy.isFinite) return;
      final display = _iosEffectiveLogicalDisplaySize;
      final viewport = _iosViewportSize;
      if (display == null ||
          viewport == null ||
          viewport.width <= 0 ||
          viewport.height <= 0) {
        return;
      }
      final scaled = Size(display.width * _scale, display.height * _scale);
      final bounds = iosRestingAxisBounds(
        viewportAxis: viewport.height,
        scaledAxis: scaled.height,
        isVertical: true,
        isPortrait: _iosIsPortrait,
      );
      final oldY = _y;
      _y = (_y + dy).clamp(bounds.min, bounds.max).toDouble();
      if ((_y - oldY).abs() > 1e-6) {
        _iosUserY = _y;
      }
      _iosPoseInitialized = true;
      if (isMobile) {
        isMobileCanvasChanged = true;
      }
      notifyListeners();
      return;
    }
    _y += dy;
    _clampIosCanvasOffset();
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  void panIos(double dx, double dy, {bool allowOverscroll = false}) {
    if (!_iosUnifiedViewportEnabled) {
      if (dx != 0) panX(dx);
      if (dy != 0) panY(dy);
      return;
    }
    if (!dx.isFinite || !dy.isFinite) return;
    final display = _iosEffectiveLogicalDisplaySize;
    final viewport = _iosViewportSize;
    if (display == null ||
        viewport == null ||
        viewport.width <= 0 ||
        viewport.height <= 0) {
      return;
    }
    final scaled = Size(display.width * _scale, display.height * _scale);
    final oldX = _x;
    final oldY = _y;
    final next = clampIosCanvasTranslation(
      translation: Offset(_x + dx, _y + dy),
      viewportSize: viewport,
      scaledDisplaySize: scaled,
      isPortrait: _iosIsPortrait,
      allowOverscroll: allowOverscroll,
    );
    _x = next.dx;
    _y = next.dy;
    final resting = clampIosCanvasTranslation(
      translation: Offset(_x, _y),
      viewportSize: viewport,
      scaledDisplaySize: scaled,
      isPortrait: _iosIsPortrait,
      allowOverscroll: false,
    );
    if ((_x - oldX).abs() > 1e-6) _iosUserX = resting.dx;
    if ((_y - oldY).abs() > 1e-6) _iosUserY = resting.dy;
    _iosPoseInitialized = true;
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  // mobile only
  updateScale(double v, Offset focalPoint) {
    if (parent.target?.imageModel.image == null) return;
    if (_iosUnifiedViewportEnabled) {
      if (!v.isFinite || v <= 0) return;
      final display = _iosEffectiveLogicalDisplaySize;
      final viewport = _iosViewportSize;
      if (display == null ||
          viewport == null ||
          viewport.width <= 0 ||
          viewport.height <= 0) {
        return;
      }
      final s = _scale;
      if (!s.isFinite || s <= 0) return;
      final oldX = _x;
      final oldY = _y;
      final limits = iosScaleLimits(
        baseViewport: iosBaseViewportForLimits,
        logicalDisplaySize: display,
      );
      final nextScale =
          (s * v).clamp(limits.minScale, limits.maxScale).toDouble();
      final ratio = nextScale / s;
      final tx = focalPoint.dx - (focalPoint.dx - _x) * ratio;
      final ty = focalPoint.dy - (focalPoint.dy - _y) * ratio;
      final scaled = Size(display.width * nextScale, display.height * nextScale);
      final resting = clampIosCanvasTranslation(
        translation: Offset(tx, ty),
        viewportSize: viewport,
        scaledDisplaySize: scaled,
        isPortrait: _iosIsPortrait,
        allowOverscroll: false,
      );
      _scale = nextScale;
      _x = resting.dx;
      _y = resting.dy;
      if ((nextScale - s).abs() > 1e-9) {
        _iosUserScale = nextScale;
      }
      if ((_x - oldX).abs() > 1e-6) {
        _iosUserX = resting.dx;
      }
      if ((_y - oldY).abs() > 1e-6) {
        _iosUserY = resting.dy;
      }
      _iosPoseInitialized = true;
      if (isMobile) {
        isMobileCanvasChanged = true;
      }
      notifyListeners();
      return;
    }
    final s = _scale;
    _scale *= v;
    final maxs = parent.target?.imageModel.maxScale ?? 1;
    final mins = parent.target?.imageModel.minScale ?? 1;
    if (_scale > maxs) _scale = maxs;
    if (_scale < mins) _scale = mins;
    // (focalPoint.dx - _x_1) / s1 + displayOriginX = (focalPoint.dx - _x_2) / s2 + displayOriginX
    // _x_2 = focalPoint.dx - (focalPoint.dx - _x_1) / s1 * s2
    _x = focalPoint.dx - (focalPoint.dx - _x) / s * _scale;
    final adjust = getAdjustY();
    // (focalPoint.dy - _y_1 - adjust) / s1 + displayOriginY = (focalPoint.dy - _y_2 - adjust) / s2 + displayOriginY
    // _y_2 = focalPoint.dy - adjust - (focalPoint.dy - _y_1 - adjust) / s1 * s2
    _y = focalPoint.dy - adjust - (focalPoint.dy - _y - adjust) / s * _scale;
    _clampIosCanvasOffset();
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  /// iOS atomic two-finger zoom + pan.
  ///
  /// [scaleFactor] is the raw `Dnow / Dprev` span ratio so that reversing
  /// direction at the min/max scale boundary reacts immediately. The zoom
  /// and pan are applied together around the focal point and clamped once.
  void updateIosTwoFingerPinch({
    required double scaleFactor,
    required Offset prevLocalFocal,
    required Offset localFocal,
    bool allowOverscroll = false,
    double? gestureStartScale,
  }) {
    if (!scaleFactor.isFinite || scaleFactor <= 0) return;
    if (parent.target?.imageModel.image == null) return;
    if (_iosUnifiedViewportEnabled) {
      final display = _iosEffectiveLogicalDisplaySize;
      final viewport = _iosViewportSize;
      if (display == null ||
          viewport == null ||
          viewport.width <= 0 ||
          viewport.height <= 0) {
        return;
      }
      final limits = iosScaleLimits(
        baseViewport: iosBaseViewportForLimits,
        logicalDisplaySize: display,
        gestureStartScale: gestureStartScale,
      );
      final result = computeIosTwoFingerPinchTransform(
        currentScale: _scale,
        currentX: _x,
        currentY: _y,
        adjustY: 0.0,
        scaleFactor: scaleFactor,
        minScale: limits.minScale,
        maxScale: limits.maxScale,
        prevLocalFocal: prevLocalFocal,
        localFocal: localFocal,
      );
      final scaled =
          Size(display.width * result.scale, display.height * result.scale);
      final oldX = _x;
      final oldY = _y;
      final oldScale = _scale;
      final clamped = clampIosCanvasTranslation(
        translation: Offset(result.x, result.y),
        viewportSize: viewport,
        scaledDisplaySize: scaled,
        isPortrait: _iosIsPortrait,
        allowOverscroll: allowOverscroll,
      );
      _scale = result.scale;
      _x = clamped.dx;
      _y = clamped.dy;
      final resting = clampIosCanvasTranslation(
        translation: Offset(_x, _y),
        viewportSize: viewport,
        scaledDisplaySize: scaled,
        isPortrait: _iosIsPortrait,
        allowOverscroll: false,
      );
      _iosUserScale = result.scale;
      if ((_x - oldX).abs() > 1e-6) {
        _iosUserX = resting.dx;
      }
      if ((_y - oldY).abs() > 1e-6) {
        _iosUserY = resting.dy;
      }
      if ((result.scale - oldScale).abs() <= 1e-9 &&
          (_x - oldX).abs() <= 1e-6 &&
          (_y - oldY).abs() <= 1e-6) {
        _iosUserScale = oldScale;
      }
      _iosPoseInitialized = true;
      if (isMobile) {
        isMobileCanvasChanged = true;
      }
      notifyListeners();
      return;
    }
    final minS = parent.target?.imageModel.minScale ?? 1;
    final maxS = parent.target?.imageModel.maxScale ?? 1;
    final result = computeIosTwoFingerPinchTransform(
      currentScale: _scale,
      currentX: _x,
      currentY: _y,
      adjustY: getAdjustY(),
      scaleFactor: scaleFactor,
      minScale: minS,
      maxScale: maxS,
      prevLocalFocal: prevLocalFocal,
      localFocal: localFocal,
    );
    _scale = result.scale;
    _x = result.x;
    _y = result.y;
    _clampIosCanvasOffset();
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  // For reset canvas to the last view style
  reset() {
    final style = _lastViewStyle.style;
    _devicePixelRatio = ui.window.devicePixelRatio;
    if (_iosUnifiedViewportEnabled) {
      final display = _iosEffectiveLogicalDisplaySize;
      var nextScale = _scale;
      if (display != null) {
        final limits = iosScaleLimits(
          baseViewport: iosBaseViewportForLimits,
          logicalDisplaySize: display,
        );
        if (style == kRemoteViewStyleAdaptive) {
          nextScale = limits.minScale;
        } else if (style == kRemoteViewStyleOriginal) {
          nextScale = kIgnoreDpi ? 1.0 / _devicePixelRatio : 1.0;
        }
        if (!nextScale.isFinite || nextScale < limits.minScale) {
          nextScale = limits.minScale;
        }
      }
      _iosUserScale = nextScale;
      _scale = nextScale;
      _resetCanvasOffset(getDisplayWidth(), getDisplayHeight());
    } else {
      var nextScale = _lastViewStyle.scale;
      if (kIgnoreDpi && style == kRemoteViewStyleOriginal) {
        nextScale = 1.0 / _devicePixelRatio;
      }
      _scale = nextScale;
      _resetCanvasOffset(getDisplayWidth(), getDisplayHeight());
    }
    bind.sessionSetViewStyle(sessionId: sessionId, value: _lastViewStyle.style);
    notifyListeners();
  }

  clear() {
    _x = 0;
    _y = 0;
    _scale = 1.0;
    _locked = false;
    _mobileBottomOverlayHeight = 0.0;
    _lastViewStyle = ViewStyle.defaultViewStyle();
    _timerMobileFocusCanvasCursor?.cancel();
    _timerMobileRestoreCanvasOffset?.cancel();
    _offsetBeforeMobileSoftKeyboard = null;
    _scaleBeforeMobileSoftKeyboard = null;
    _orientationBeforeMobileSoftKeyboard = null;
    _appliedOrientation = null;
    _iosOrientationViewStates.clear();
    _iosSavedReconnectViewState = null;
    _iosUnifiedViewportEnabled = false;
    _iosViewportSize = null;
    _iosBaseViewportSize = null;
    _iosCommittedDisplaySize = null;
    _iosCommittedDisplayScale = null;
    _iosCustomScale = null;
    _iosWindowOrientation = null;
    _iosCanvasOrigin = Offset.zero;
    _iosUserX = 0;
    _iosUserY = 0;
    _iosUserScale = 1.0;
    _iosPoseInitialized = false;
    _iosViewportNotifyScheduled = false;
    _iosViewportNotifyEpoch++;
  }

  updateScrollPercent() {
    final percentX = _horizontal.hasClients
        ? _horizontal.position.extentBefore /
            (_horizontal.position.extentBefore +
                _horizontal.position.extentInside +
                _horizontal.position.extentAfter)
        : 0.0;
    final percentY = _vertical.hasClients
        ? _vertical.position.extentBefore /
            (_vertical.position.extentBefore +
                _vertical.position.extentInside +
                _vertical.position.extentAfter)
        : 0.0;
    setScrollPercent(percentX, percentY);
  }

  void mobileFocusCanvasCursor() {
    _timerMobileFocusCanvasCursor?.cancel();
    _timerMobileFocusCanvasCursor =
        Timer(Duration(milliseconds: 100), () async {
      updateSize();
      _resetCanvasOffset(getDisplayWidth(), getDisplayHeight());
      notifyListeners();
    });
  }

  void saveMobileOffsetBeforeSoftKeyboard() {
    _timerMobileRestoreCanvasOffset?.cancel();
    _offsetBeforeMobileSoftKeyboard = Offset(_x, _y);
    _scaleBeforeMobileSoftKeyboard = _scale;
    _orientationBeforeMobileSoftKeyboard = _appliedOrientation;
  }

  void restoreMobileOffsetAfterSoftKeyboard() {
    _timerMobileRestoreCanvasOffset?.cancel();
    _timerMobileFocusCanvasCursor?.cancel();
    if (isIOS && _mobileBottomOverlayHeight > 0) {
      // Switching keyboard panel tabs (inputMethod <-> computer/shortcuts)
      // while the panel stays open: keep current zoom/pan stable.
      return;
    }
    final targetOffset = _offsetBeforeMobileSoftKeyboard;
    final targetScale = _scaleBeforeMobileSoftKeyboard;
    if (targetOffset == null || targetScale == null) {
      return;
    }
    if (isIOS && _orientationBeforeMobileSoftKeyboard != _appliedOrientation) {
      _offsetBeforeMobileSoftKeyboard = null;
      _scaleBeforeMobileSoftKeyboard = null;
      _orientationBeforeMobileSoftKeyboard = null;
      return;
    }
    final orientation = _appliedOrientation;
    _timerMobileRestoreCanvasOffset = Timer(Duration(milliseconds: 100), () {
      if (isIOS) {
        final currentOrientation =
            MediaQueryData.fromView(ui.window).orientation;
        if (_orientationBeforeMobileSoftKeyboard != currentOrientation) {
          if (orientation != _appliedOrientation) {
            _offsetBeforeMobileSoftKeyboard = null;
            _scaleBeforeMobileSoftKeyboard = null;
            _orientationBeforeMobileSoftKeyboard = null;
          }
          return;
        }
        if (orientation != _appliedOrientation) {
          _offsetBeforeMobileSoftKeyboard = null;
          _scaleBeforeMobileSoftKeyboard = null;
          _orientationBeforeMobileSoftKeyboard = null;
          return;
        }
      }
      updateSize();
      var nextScale = targetScale;
      if (isIOS) {
        final image = parent.target?.imageModel.image;
        if (image != null && image.width > 0 && image.height > 0) {
          final fitScale =
              min(_size.width / image.width, _size.height / image.height);
          if (nextScale < fitScale) {
            nextScale = fitScale;
          }
        }
      }
      _x = targetOffset.dx;
      _y = targetOffset.dy;
      _scale = nextScale;
      _clampIosCanvasOffset();
      _offsetBeforeMobileSoftKeyboard = null;
      _scaleBeforeMobileSoftKeyboard = null;
      _orientationBeforeMobileSoftKeyboard = null;
      notifyListeners();
    });
  }

  // mobile only
  // Move the canvas to make the cursor visible(center) on the screen.
  void _moveToCenterCursor() {
    Rect? imageRect = parent.target?.ffiModel.rect;
    if (imageRect == null) {
      // unreachable
      return;
    }
    final maxX = 0.0;
    final minX = _size.width + (imageRect.left - imageRect.right) * _scale;
    final maxY = 0.0;
    final minY = _size.height + (imageRect.top - imageRect.bottom) * _scale;
    Offset offsetToCenter =
        parent.target?.cursorModel.getCanvasOffsetToCenterCursor() ??
            Offset.zero;
    if (minX < 0) {
      _x = min(max(offsetToCenter.dx, minX), maxX);
    } else {
      // _size.width > (imageRect.right, imageRect.left) * _scale, we should not change _x
    }
    if (minY < 0) {
      _y = min(max(offsetToCenter.dy, minY), maxY);
    } else {
      // _size.height > (imageRect.bottom - imageRect.top) * _scale, , we should not change _y
    }
  }
}

// data for cursor
class CursorData {
  final String peerId;
  final String id;
  final img2.Image image;
  double scale;
  Uint8List? data;
  final double hotxOrigin;
  final double hotyOrigin;
  double hotx;
  double hoty;
  final int width;
  final int height;

  CursorData({
    required this.peerId,
    required this.id,
    required this.image,
    required this.scale,
    required this.data,
    required this.hotxOrigin,
    required this.hotyOrigin,
    required this.width,
    required this.height,
  })  : hotx = hotxOrigin * scale,
        hoty = hotyOrigin * scale;

  int _doubleToInt(double v) => (v * 10e6).round().toInt();

  double _checkUpdateScale(double scale) {
    double oldScale = this.scale;
    if (scale != 1.0) {
      // Update data if scale changed.
      final tgtWidth = (width * scale).toInt();
      final tgtHeight = (width * scale).toInt();
      if (tgtWidth < kMinCursorSize || tgtHeight < kMinCursorSize) {
        double sw = kMinCursorSize.toDouble() / width;
        double sh = kMinCursorSize.toDouble() / height;
        scale = sw < sh ? sh : sw;
      }
    }

    if (_doubleToInt(oldScale) != _doubleToInt(scale)) {
      if (isWindows) {
        data = img2
            .copyResize(
              image,
              width: (width * scale).toInt(),
              height: (height * scale).toInt(),
              interpolation: img2.Interpolation.average,
            )
            .getBytes(order: img2.ChannelOrder.bgra);
      } else {
        data = Uint8List.fromList(
          img2.encodePng(
            img2.copyResize(
              image,
              width: (width * scale).toInt(),
              height: (height * scale).toInt(),
              interpolation: img2.Interpolation.average,
            ),
          ),
        );
      }
    }

    this.scale = scale;
    hotx = hotxOrigin * scale;
    hoty = hotyOrigin * scale;
    return scale;
  }

  String updateGetKey(double scale) {
    scale = _checkUpdateScale(scale);
    return '${peerId}_${id}_${_doubleToInt(width * scale)}_${_doubleToInt(height * scale)}';
  }
}

const _forbiddenCursorPng =
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAMAAABEpIrGAAAAAXNSR0IB2cksfwAAAAlwSFlzAAALEwAACxMBAJqcGAAAAkZQTFRFAAAA2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4GWAwCAAAAAAAA2B4GAAAAMTExAAAAAAAA2B4G2B4G2B4GAAAAmZmZkZGRAQEBAAAA2B4G2B4G2B4G////oKCgAwMDag8D2B4G2B4G2B4Gra2tBgYGbg8D2B4G2B4Gubm5CQkJTwsCVgwC2B4GxcXFDg4OAAAAAAAA2B4G2B4Gz8/PFBQUAAAAAAAA2B4G2B4G2B4G2B4G2B4G2B4G2B4GDgIA2NjYGxsbAAAAAAAA2B4GFwMB4eHhIyMjAAAAAAAA2B4G6OjoLCwsAAAAAAAA2B4G2B4G2B4G2B4G2B4GCQEA4ODgv7+/iYmJY2NjAgICAAAA9PT0Ojo6AAAAAAAAAAAA+/v7SkpKhYWFr6+vAAAAAAAA8/PzOTk5ERER9fX1KCgoAAAAgYGBKioqAAAAAAAApqamlpaWAAAAAAAAAAAAAAAAAAAAAAAALi4u/v7+GRkZAAAAAAAAAAAAAAAAAAAAfn5+AAAAAAAAV1dXkJCQAAAAAAAAAQEBAAAAAAAAAAAA7Hz6BAAAAMJ0Uk5TAAIWEwEynNz6//fVkCAatP2fDUHs6cDD8d0mPfT5fiEskiIR584A0gejr3AZ+P4plfALf5ZiTL85a4ziD6697fzN3UYE4v/4TwrNHuT///tdRKZh///+1U/ZBv///yjb///eAVL//50Cocv//6oFBbPvpGZCbfT//7cIhv///8INM///zBEcWYSZmO7//////1P////ts/////8vBv//////gv//R/z///QQz9sevP///2waXhNO/+fc//8mev/5gAe2r90MAAAByUlEQVR4nGNggANGJmYWBpyAlY2dg5OTi5uHF6s0H78AJxRwCAphyguLgKRExcQlQLSkFLq8tAwnp6ycPNABjAqKQKNElVDllVU4OVVhVquJA81Q10BRoAkUUYbJa4Edoo0sr6PLqaePLG/AyWlohKTAmJPTBFnelAFoixmSAnNOTgsUeQZLTk4rJAXWnJw2EHlbiDyDPCenHZICe04HFrh+RydnBgYWPU5uJAWinJwucPNd3dw9GDw5Ob2QFHBzcnrD7ffx9fMPCOTkDEINhmC4+3x8Q0LDwlEDIoKTMzIKKg9SEBIdE8sZh6SAJZ6Tkx0qD1YQkpCYlIwclCng0AXLQxSEpKalZyCryATKZwkhKQjJzsnNQ1KQXwBUUVhUXBJYWgZREFJeUVmFpMKlWg+anmqgCkJq6+obkG1pLEBTENLU3NKKrIKhrb2js8u4G6Kgpze0r3/CRAZMAHbkpJDJU6ZMmTqtFbuC6TNmhsyaMnsOFlmwgrnzpsxfELJwEXZ5Bp/FS3yWLlsesmLlKuwKVk9Ys5Zh3foN0zduwq5g85atDAzbpqSGbN9RhV0FGOzctWH3lD14FOzdt3H/gQw8Cg4u2gQPAwBYDXXdIH+wqAAAAABJRU5ErkJggg==';
const _defaultCursorPng =
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAAXNSR0IArs4c6QAAAARzQklUCAgICHwIZIgAAAFmSURBVFiF7dWxSlxREMbx34QFDRowYBchZSxSCWlMCOwD5FGEFHap06UI7KPsAyyEEIQFqxRaCqYTsqCJFsKkuAeRXb17wrqV918dztw55zszc2fo6Oh47MR/e3zO1/iAHWmznHKGQwx9ip/LEbCfazbsoY8j/JLOhcC6sCW9wsjEwJf483AC9nPNc1+lFRwI13d+l3rYFS799rFGxJMqARv2pBXh+72XQ7gWvklPS7TmMl9Ak/M+DqrENvxAv/guKKApuKPWl0/TROK4+LbSqzhuB+OZ3fRSeFPWY+Fkyn56Y29hfgTSpnQ+s98cvorVey66uPlNFxKwZOYLCGfCs5n9NMYVrsp6mvXSoFqpqYFDvMBkStgJJe93dZOwVXxbqUnBENulydSReqUrDhcX0PT2EXarBYS3GNXMhboinBgIl9K71kg0L3+PvyYGdVpruT2MwrF0iotiXfIwus0Dj+OOjo6Of+e7ab74RkpgAAAAAElFTkSuQmCC';

const kPreForbiddenCursorId = "-2";
final preForbiddenCursor = PredefinedCursor(
  png: _forbiddenCursorPng,
  id: kPreForbiddenCursorId,
);
const kPreDefaultCursorId = "-1";
final preDefaultCursor = PredefinedCursor(
  png: _defaultCursorPng,
  id: kPreDefaultCursorId,
  hotxGetter: (double w) => w / 2,
  hotyGetter: (double h) => h / 2,
);

class PredefinedCursor {
  ui.Image? _image;
  img2.Image? _image2;
  CursorData? _cache;
  int? _visibleMaxDim;
  String png;
  String id;
  double Function(double)? hotxGetter;
  double Function(double)? hotyGetter;

  PredefinedCursor(
      {required this.png, required this.id, this.hotxGetter, this.hotyGetter}) {
    init();
  }

  ui.Image? get image => _image;
  CursorData? get cache => _cache;
  int? get visibleMaxDim => _visibleMaxDim;

  init() {
    _visibleMaxDim = null;
    _image2 = img2.decodePng(base64Decode(png));
    if (_image2 != null) {
      // The png type of forbidden cursor image is `PngColorType.indexed`.
      if (id == kPreForbiddenCursorId) {
        _image2 = _image2!.convert(format: img2.Format.uint8, numChannels: 4);
      }
      try {
        final rgba = _image2!.getBytes(order: img2.ChannelOrder.rgba);
        _visibleMaxDim =
            computeCursorVisibleMaxDim(rgba, _image2!.width, _image2!.height);
      } catch (_) {
        _visibleMaxDim = null;
      }

      () async {
        final defaultImg = _image2!;
        // This function is called only one time, no need to care about the performance.
        Uint8List data = defaultImg.getBytes(order: img2.ChannelOrder.rgba);
        _image?.dispose();
        _image = await img.decodeImageFromPixels(
            data, defaultImg.width, defaultImg.height, ui.PixelFormat.rgba8888);
        if (_image == null) {
          print("decodeImageFromPixels failed, pre-defined cursor $id");
          return;
        }
        double scale = 1.0;
        if (isWindows) {
          data = _image2!.getBytes(order: img2.ChannelOrder.bgra);
        } else {
          data = Uint8List.fromList(img2.encodePng(_image2!));
        }

        _cache = CursorData(
          peerId: '',
          id: id,
          image: _image2!.clone(),
          scale: scale,
          data: data,
          hotxOrigin:
              hotxGetter != null ? hotxGetter!(_image2!.width.toDouble()) : 0,
          hotyOrigin:
              hotyGetter != null ? hotyGetter!(_image2!.height.toDouble()) : 0,
          width: _image2!.width,
          height: _image2!.height,
        );
      }();
    }
  }
}

/// Inclusive integer pixel bounds of the intersection of [display] and
/// [visible]. Returns null when the intersection contains no integer pixel.
({int left, int top, int right, int bottom})? iosRemotePixelBounds(
    Rect display, Rect visible) {
  final left = max(display.left, visible.left).ceil();
  final top = max(display.top, visible.top).ceil();
  final right = min(display.right, visible.right).ceil() - 1;
  final bottom = min(display.bottom, visible.bottom).ceil() - 1;
  if (right < left || bottom < top) return null;
  return (left: left, top: top, right: right, bottom: bottom);
}

/// Quantizes a remote display coordinate to the integer pixel shared by the
/// iOS local cursor preview and the value sent to the remote host.
int quantizeIosRemotePixel(double value) => value.floor();

Offset quantizeIosRemotePosition(Offset position) => Offset(
      quantizeIosRemotePixel(position.dx).toDouble(),
      quantizeIosRemotePixel(position.dy).toDouble(),
    );

/// Half-open remote display hit test used by iOS two-finger wheel gestures.
bool isPointInIosRemoteRect(Offset point, Rect visibleRect, Rect? displayRect) {
  if (!visibleRect.contains(point)) return false;
  if (displayRect != null && !displayRect.contains(point)) return false;
  return true;
}

/// Advances the unquantized cursor position and returns the integer pixel
/// delta for drawing and canvas panning, preserving fractional displacement.
({Offset position, Offset delta}) advanceIosCursorPosition(
    Offset current, Offset next) {
  final before = quantizeIosRemotePosition(current);
  final after = quantizeIosRemotePosition(next);
  return (position: next, delta: after - before);
}

/// Computes the iOS two-finger pinch transform from raw span ratios.
///
/// Zoom and pan are applied atomically around the focal point so the content
/// point under [prevLocalFocal] lands under [localFocal] without drift.
({double scale, double x, double y}) computeIosTwoFingerPinchTransform({
  required double currentScale,
  required double currentX,
  required double currentY,
  required double adjustY,
  required double scaleFactor,
  required double minScale,
  required double maxScale,
  required Offset prevLocalFocal,
  required Offset localFocal,
}) {
  final targetScale =
      (currentScale * scaleFactor).clamp(minScale, maxScale).toDouble();
  final r = currentScale > 0 ? targetScale / currentScale : 1.0;
  final tX = currentX;
  final tY = currentY + adjustY;
  final nextTX = localFocal.dx - (prevLocalFocal.dx - tX) * r;
  final nextTY = localFocal.dy - (prevLocalFocal.dy - tY) * r;
  return (scale: targetScale, x: nextTX, y: nextTY - adjustY);
}

/// Clamps a remote display coordinate to the valid integer pixel range
/// `[left, right] x [top, bottom]` of the visible display area.
Offset? clampIosRemotePixelToRect(Offset raw, Rect display, Rect visible) {
  final bounds = iosRemotePixelBounds(display, visible);
  if (bounds == null) return null;
  final x = quantizeIosRemotePixel(raw.dx).clamp(bounds.left, bounds.right).toDouble();
  final y = quantizeIosRemotePixel(raw.dy).clamp(bounds.top, bounds.bottom).toDouble();
  return Offset(x, y);
}

class CursorModel with ChangeNotifier {
  ui.Image? _image;
  final _images = <String, Tuple3<ui.Image, double, double>>{};
  final Map<String, int?> _visibleMaxDims = {};
  int? _visibleMaxDim;
  CursorData? _cache;
  final _cacheMap = <String, CursorData>{};
  final _cacheKeys = <String>{};
  double _x = -10000;
  double _y = -10000;
  // int.parse(evt['id']) may cause FormatException
  // So we use String here.
  String _id = "-1";
  int _idRevision = 0;
  double _hotx = 0;
  double _hoty = 0;
  double _displayOriginX = 0;
  double _displayOriginY = 0;
  DateTime? _firstUpdateMouseTime;
  Rect? _windowRect;
  List<RemoteWindowCoords> _remoteWindowCoords = [];
  bool gotMouseControl = true;
  DateTime _lastPeerMouse = DateTime.now()
      .subtract(Duration(milliseconds: 3000 * kMouseControlTimeoutMSec));
  String peerId = '';
  WeakReference<FFI> parent;

  // Only for mobile, touch mode
  // To block touch event above the KeyHelpTools
  //
  // A better way is to not listen events from the KeyHelpTools.
  // But we're now using a Container(child: Stack(...)) to wrap the KeyHelpTools,
  // and the listener is on the Container.
  Rect? _keyHelpToolsRect;
  // `lastIsBlocked` is only used in common/widgets/remote_input.dart -> _RawTouchGestureDetectorRegionState -> onDoubleTap()
  // Because onDoubleTap() doesn't have the `event` parameter, we can't get the touch event's position.
  bool _lastIsBlocked = false;
  bool _lastKeyboardIsVisible = false;

  bool get lastKeyboardIsVisible => _lastKeyboardIsVisible;

  Rect? get keyHelpToolsRectToAdjustCanvas =>
      _lastKeyboardIsVisible ? _keyHelpToolsRect : null;
  // The blocked rect is used to block the pointer/touch events in the remote page.
  final List<Rect> _blockedRects = [];
  // Used in shouldBlock().
  // _blockEvents is a flag to block pointer/touch events on the remote image.
  // It is set to true to prevent accidental touch events in the following scenarios:
  //   1. In floating mouse mode, when the scroll circle is shown.
  //   2. In floating mouse widgets mode, when the left/right buttons are moving.
  //   3. In floating mouse widgets mode, when using the virtual joystick.
  // When _blockEvents is true, all pointer/touch events are blocked regardless of the contents of _blockedRects.
  // _blockedRects contains specific rectangular regions where events are blocked; these are checked when _blockEvents is false.
  // In summary: _blockEvents acts as a global block, while _blockedRects provides fine-grained blocking.
  bool _blockEvents = false;
  List<Rect> get blockedRects => List.unmodifiable(_blockedRects);

  set blockEvents(bool v) => _blockEvents = v;

  keyHelpToolsVisibilityChanged(Rect? rect, bool keyboardIsVisible,
      {bool keyboardVisibilityEffects = true}) {
    _keyHelpToolsRect = rect;
    if (rect == null) {
      _lastIsBlocked = false;
    } else {
      // Block the touch event is safe here.
      // `lastIsBlocked` is only used in onDoubleTap() to block the touch event from the KeyHelpTools.
      // `lastIsBlocked` will be set when the cursor is moving or touch somewhere else.
      _lastIsBlocked = true;
    }
    if (keyboardVisibilityEffects &&
        isMobile &&
        _lastKeyboardIsVisible != keyboardIsVisible) {
      if (keyboardIsVisible) {
        parent.target?.canvasModel.saveMobileOffsetBeforeSoftKeyboard();
        parent.target?.canvasModel.mobileFocusCanvasCursor();
        parent.target?.canvasModel.isMobileCanvasChanged = false;
      } else {
        parent.target?.canvasModel.restoreMobileOffsetAfterSoftKeyboard();
      }
    }
    _lastKeyboardIsVisible = keyboardIsVisible;
  }

  addBlockedRect(Rect rect) {
    _blockedRects.add(rect);
  }

  removeBlockedRect(Rect rect) {
    _blockedRects.remove(rect);
  }

  get lastIsBlocked => _lastIsBlocked;

  ui.Image? get image => _image;
  CursorData? get cache => _cache;
  int? get visibleMaxDim => _visibleMaxDim;

  double get x =>
      (isIOS ? quantizeIosRemotePixel(_x) : _x) - _displayOriginX;
  double get y =>
      (isIOS ? quantizeIosRemotePixel(_y) : _y) - _displayOriginY;
  double get displayOriginX => _displayOriginX;
  double get displayOriginY => _displayOriginY;

  double get devicePixelRatio => parent.target!.canvasModel.devicePixelRatio;

  Offset get offset => Offset(_x, _y);

  double get hotx => _hotx;
  double get hoty => _hoty;

  set id(String id) {
    if (_id == id) {
      _idRevision++;
      return;
    }
    _id = id;
    _idRevision++;
  }

  bool get isPeerControlProtected =>
      DateTime.now().difference(_lastPeerMouse).inMilliseconds <
      kMouseControlTimeoutMSec;

  bool isConnIn2Secs() {
    if (_firstUpdateMouseTime == null) {
      _firstUpdateMouseTime = DateTime.now();
      return true;
    } else {
      return DateTime.now().difference(_firstUpdateMouseTime!).inSeconds < 2;
    }
  }

  CursorModel(this.parent);

  Set<String> get cachedKeys => _cacheKeys;
  addKey(String key) => _cacheKeys.add(key);

  // remote physical display coordinate
  // For update pan (mobile), onOneFingerPanStart, onOneFingerPanUpdate, onHoldDragUpdate
  Rect getVisibleRect() {
    final size = parent.target?.canvasModel.getSize() ??
        MediaQueryData.fromView(ui.window).size;
    final xoffset = parent.target?.canvasModel.x ?? 0;
    final yoffset = parent.target?.canvasModel.y ?? 0;
    final scale = parent.target?.canvasModel.scale ?? 1;
    final x0 = _displayOriginX - xoffset / scale;
    final adjust =
        isIOS ? (parent.target?.canvasModel.getAdjustY() ?? 0.0) : 0.0;
    final y0 = _displayOriginY - (yoffset + adjust) / scale;
    return Rect.fromLTWH(x0, y0, size.width / scale, size.height / scale);
  }

  Offset getCanvasOffsetToCenterCursor() {
    // Cursor should be at the center of the visible rect.
    // _x = rect.left + rect.width / 2
    // _y = rect.right + rect.height / 2
    // See `getVisibleRect()`
    // _x = _displayOriginX - xoffset / scale + size.width / scale * 0.5;
    // _y = _displayOriginY - yoffset / scale + size.height / scale * 0.5;
    final size = parent.target?.canvasModel.getSize() ??
        MediaQueryData.fromView(ui.window).size;
    final xoffset = (_displayOriginX - _x) * scale + size.width * 0.5;
    final yoffset = (_displayOriginY - _y) * scale + size.height * 0.5;
    return Offset(xoffset, yoffset);
  }

  get scale => parent.target?.canvasModel.scale ?? 1.0;

  // mobile Soft keyboard, block touch event from the KeyHelpTools
  shouldBlock(double x, double y) {
    if (_blockEvents) {
      return true;
    }
    final offset = Offset(x, y);
    for (final rect in _blockedRects) {
      if (isPointInRect(offset, rect)) {
        return true;
      }
    }

    // For help tools rectangle, only block touch event when in touch mode.
    if (!(parent.target?.ffiModel.touchMode ?? false)) {
      return false;
    }
    if (_keyHelpToolsRect != null &&
        isPointInRect(offset, _keyHelpToolsRect!)) {
      return true;
    }
    return false;
  }

  /// iOS variant of [shouldBlock] that always validates global coordinates.
  ///
  /// Blocked rectangles registered by the iOS floating controls are actual
  /// widget global rects, so touch events (local to the canvas) must be
  /// compared in global space.
  bool shouldBlockGlobal(Offset global) {
    if (_blockEvents) {
      return true;
    }
    for (final rect in _blockedRects) {
      if (isPointInRect(global, rect)) {
        return true;
      }
    }
    if (!(parent.target?.ffiModel.touchMode ?? false)) {
      return false;
    }
    if (_keyHelpToolsRect != null &&
        isPointInRect(global, _keyHelpToolsRect!)) {
      return true;
    }
    return false;
  }

  // For touch mode
  Future<bool> move(double x, double y, {int? expectedRound}) async {
    if (shouldBlock(x, y)) {
      _lastIsBlocked = true;
      return false;
    }
    _lastIsBlocked = false;
    if (!_moveLocalIfInRemoteRect(x, y)) {
      return false;
    }
    await parent.target?.inputModel
        .moveMouse(_x, _y, expectedRound: expectedRound);
    return true;
  }

  /// iOS pointer entry: blocked regions are validated in global coordinates
  /// while the remote cursor mapping uses local canvas coordinates.
  Future<bool> moveIosCanvas(Offset local, Offset global,
      {int? expectedRound}) async {
    _lastIsBlocked = false;
    if (shouldBlockGlobal(global)) {
      _lastIsBlocked = true;
      return false;
    }
    final raw = getRemotePosInRect(local);
    if (raw == null) {
      return false;
    }
    final visible = getVisibleRect();
    if (raw.dx >= visible.right || raw.dy >= visible.bottom) {
      return false;
    }
    final rect = parent.target?.ffiModel.rect;
    if (rect != null && (raw.dx >= rect.right || raw.dy >= rect.bottom)) {
      return false;
    }
    final canvas = parent.target?.canvasModel;
    final pixel = canvas != null && canvas.iosUnifiedViewportEnabled
        ? quantizeIosRemotePosition(raw)
        : clampIosRemotePixel(raw);
    if (pixel == null) {
      return false;
    }
    _x = pixel.dx;
    _y = pixel.dy;
    notifyListeners();
    await parent.target?.inputModel
        .moveMouse(_x, _y, expectedRound: expectedRound);
    return true;
  }

  /// Ensures the cursor is inside the visible remote canvas before a
  /// mouse-mode pan starts, matching the legacy pan behavior.
  Future<void> ensureIosCursorVisible({int? expectedRound}) async {
    final visible = getVisibleRect().inflate(1);
    if (visible.contains(offset)) return;
    final size = parent.target?.canvasModel.getSize() ??
        MediaQueryData.fromView(ui.window).size;
    await move(size.width / 2, size.height / 2, expectedRound: expectedRound);
  }

  /// Maps a local canvas position to a remote display pixel inside the valid
  /// half-open range `[left, right - 1] x [top, bottom - 1]`.
  Offset? getIosTapPixel(Offset local) {
    final raw = getRemotePosInRect(local);
    if (raw == null) return null;
    final canvas = parent.target?.canvasModel;
    return canvas != null && canvas.iosUnifiedViewportEnabled
        ? quantizeIosRemotePosition(raw)
        : clampIosRemotePixel(raw);
  }

  Offset? clampIosRemotePixel(Offset raw) {
    final display = parent.target?.ffiModel.rect;
    if (display == null) return null;
    return clampIosRemotePixelToRect(raw, display, getVisibleRect());
  }

  bool _isValidIosRemotePixel(Offset pixel) {
    final display = parent.target?.ffiModel.rect;
    if (display == null) return false;
    final bounds = iosRemotePixelBounds(display, getVisibleRect());
    if (bounds == null) return false;
    if (pixel.dx < bounds.left ||
        pixel.dx > bounds.right ||
        pixel.dy < bounds.top ||
        pixel.dy > bounds.bottom) return false;
    return true;
  }

  /// Inverse of [getIosTapPixel] used to re-validate a locked tap anchor.
  Offset? localForIosRemotePixel(Offset pixel) {
    if (!_isValidIosRemotePixel(pixel)) return null;
    final scale = this.scale;
    final xoffset = parent.target?.canvasModel.x ?? 0;
    final yoffset = parent.target?.canvasModel.y ?? 0;
    final adjust = parent.target?.canvasModel.getAdjustY() ?? 0;
    return Offset(
      (pixel.dx - _displayOriginX) * scale + xoffset,
      (pixel.dy - _displayOriginY) * scale + yoffset + adjust,
    );
  }

  /// Moves the cursor to an exact remote display pixel, used to keep
  /// consecutive taps of a multi-click group anchored to the first click.
  Future<bool> moveToIosRemotePixel(Offset remotePixel,
      {int? expectedRound}) async {
    _lastIsBlocked = false;
    if (!_isValidIosRemotePixel(remotePixel)) return false;
    final quantized = quantizeIosRemotePosition(remotePixel);
    _x = quantized.dx;
    _y = quantized.dy;
    notifyListeners();
    await parent.target?.inputModel
        .moveMouse(_x, _y, expectedRound: expectedRound);
    return true;
  }

  Future<void> syncCursorPosition({int? expectedRound}) async {
    await parent.target?.inputModel
        .moveMouse(_x, _y, expectedRound: expectedRound);
  }

  bool isInRemoteRect(Offset offset) {
    return getRemotePosInRect(offset) != null;
  }

  /// Like [getRemotePosInRect], but treats the right and bottom edges as
  /// outside the remote display.
  Offset? getIosRemotePosInRect(Offset offset) {
    final canvas = parent.target?.canvasModel;
    if (canvas != null && canvas.iosUnifiedViewportEnabled) {
      return _getIosUnifiedRemotePos(offset);
    }
    final adjust = parent.target?.canvasModel.getAdjustY() ?? 0;
    final newPos = _getNewPos(offset.dx, offset.dy, adjust);
    return isPointInIosRemoteRect(
            newPos, getVisibleRect(), parent.target?.ffiModel.rect)
        ? newPos
        : null;
  }

  Offset? getRemotePosInRect(Offset offset) {
    final canvas = parent.target?.canvasModel;
    if (canvas != null && canvas.iosUnifiedViewportEnabled) {
      return _getIosUnifiedRemotePos(offset);
    }
    final adjust = parent.target?.canvasModel.getAdjustY() ?? 0;
    final newPos = _getNewPos(offset.dx, offset.dy, adjust);
    final visibleRect = getVisibleRect();
    if (!isPointInRect(newPos, visibleRect)) {
      return null;
    }
    final rect = parent.target?.ffiModel.rect;
    if (rect != null) {
      if (!isPointInRect(newPos, rect)) {
        return null;
      }
    }
    return newPos;
  }

  Offset? _getIosUnifiedRemotePos(Offset offset) {
    final canvas = parent.target?.canvasModel;
    final rect = parent.target?.ffiModel.rect;
    final viewport = canvas?.iosViewportSize;
    final display = canvas?.iosLogicalDisplaySizeForImage ??
        canvas?._iosLogicalDisplaySizeForStyle;
    if (canvas == null ||
        rect == null ||
        viewport == null ||
        display == null ||
        viewport.width <= 0 ||
        viewport.height <= 0 ||
        canvas.scale <= 0) {
      return null;
    }
    final adjust = canvas.getAdjustY();
    final viewportRect = Rect.fromLTWH(
      0,
      0,
      viewport.width,
      viewport.height,
    );
    final drawnRect = iosDrawnDisplayRect(
      canvasOffset: Offset(canvas.x, canvas.y),
      adjustY: adjust,
      logicalDisplaySize: display,
      scale: canvas.scale,
    );
    final localBounds = viewportRect.intersect(drawnRect);
    if (!isPointInIosHalfOpenRect(offset, localBounds)) {
      return null;
    }
    final newPos = _getNewPos(offset.dx, offset.dy, adjust);
    if (!isPointInIosHalfOpenRect(newPos, rect) ||
        !isPointInIosHalfOpenRect(newPos, getVisibleRect())) {
      return null;
    }
    return newPos;
  }

  Offset _getNewPos(double x, double y, double adjust) {
    final xoffset = parent.target?.canvasModel.x ?? 0;
    final yoffset = parent.target?.canvasModel.y ?? 0;
    final newX = (x - xoffset) / scale + _displayOriginX;
    final newY = (y - yoffset - adjust) / scale + _displayOriginY;
    return Offset(newX, newY);
  }

  bool _moveLocalIfInRemoteRect(double x, double y) {
    var newPos = getRemotePosInRect(Offset(x, y));
    if (newPos == null) {
      return false;
    }
    if (isIOS) {
      newPos = quantizeIosRemotePosition(newPos);
    }
    _x = newPos.dx;
    _y = newPos.dy;
    notifyListeners();
    return true;
  }

  moveLocal(double x, double y, {double adjust = 0}) {
    final newPos = _getNewPos(x, y, adjust);
    _x = newPos.dx;
    _y = newPos.dy;
    notifyListeners();
  }

  /// Moves the local cursor preview to an already mapped remote position.
  void moveLocalToRemote(double x, double y) {
    if (isIOS) {
      final quantized = quantizeIosRemotePosition(Offset(x, y));
      _x = quantized.dx;
      _y = quantized.dy;
    } else {
      _x = x;
      _y = y;
    }
    notifyListeners();
  }

  reset() {
    _x = _displayOriginX;
    _y = _displayOriginY;
    parent.target?.inputModel.moveMouse(_x, _y);
    parent.target?.canvasModel.reset();
    notifyListeners();
  }

  updatePan(Offset delta, Offset localPosition, bool touchMode,
      {int? expectedRound}) async {
    if (touchMode) {
      await _handleTouchMode(delta, localPosition,
          expectedRound: expectedRound);
      return;
    }
    double dx = delta.dx;
    double dy = delta.dy;
    if (parent.target?.imageModel.image == null) return;
    final scale = parent.target?.canvasModel.scale ?? 1.0;
    dx /= scale;
    dy /= scale;
    final r = getVisibleRect();
    var cx = r.center.dx;
    var cy = r.center.dy;
    var tryMoveCanvasX = false;
    final displayRect = parent.target?.ffiModel.rect;
    if (dx > 0) {
      final maxCanvasCanMove = _displayOriginX +
          (displayRect?.width ?? 1280) -
          r.right.roundToDouble();
      tryMoveCanvasX = _x + dx > cx && maxCanvasCanMove > 0;
      if (tryMoveCanvasX) {
        dx = min(dx, maxCanvasCanMove);
      } else {
        final maxCursorCanMove = r.right - _x;
        dx = min(dx, maxCursorCanMove);
      }
    } else if (dx < 0) {
      final maxCanvasCanMove = _displayOriginX - r.left.roundToDouble();
      tryMoveCanvasX = _x + dx < cx && maxCanvasCanMove < 0;
      if (tryMoveCanvasX) {
        dx = max(dx, maxCanvasCanMove);
      } else {
        final maxCursorCanMove = r.left - _x;
        dx = max(dx, maxCursorCanMove);
      }
    }
    var tryMoveCanvasY = false;
    if (dy > 0) {
      final mayCanvasCanMove = _displayOriginY +
          (displayRect?.height ?? 720) -
          r.bottom.roundToDouble();
      tryMoveCanvasY = _y + dy > cy && mayCanvasCanMove > 0;
      if (tryMoveCanvasY) {
        dy = min(dy, mayCanvasCanMove);
      } else {
        final mayCursorCanMove = r.bottom - _y;
        dy = min(dy, mayCursorCanMove);
      }
    } else if (dy < 0) {
      final mayCanvasCanMove = _displayOriginY - r.top.roundToDouble();
      tryMoveCanvasY = _y + dy < cy && mayCanvasCanMove < 0;
      if (tryMoveCanvasY) {
        dy = max(dy, mayCanvasCanMove);
      } else {
        final mayCursorCanMove = r.top - _y;
        dy = max(dy, mayCursorCanMove);
      }
    }

    if (dx == 0 && dy == 0) return;

    Point<double>? newPos;
    final rect = parent.target?.ffiModel.rect;
    if (rect == null) {
      // unreachable
      return;
    }
    newPos = InputModel.getPointInRemoteRect(
        false,
        parent.target?.ffiModel.pi.platform,
        kPointerEventKindMouse,
        kMouseEventTypeDefault,
        _x + dx,
        _y + dy,
        rect,
        buttons: kPrimaryButton);
    if (newPos == null) {
      return;
    }
    dx = newPos.x - _x;
    dy = newPos.y - _y;
    if (isIOS) {
      final step = advanceIosCursorPosition(
          Offset(_x, _y), Offset(newPos.x, newPos.y));
      dx = step.delta.dx;
      dy = step.delta.dy;
      _x = step.position.dx;
      _y = step.position.dy;
    } else {
      _x = newPos.x;
      _y = newPos.y;
    }
    if (tryMoveCanvasX && dx != 0) {
      parent.target?.canvasModel.panX(-dx * scale);
    }
    if (tryMoveCanvasY && dy != 0) {
      parent.target?.canvasModel.panY(-dy * scale);
    }

    final move = parent.target?.inputModel
        .moveMouse(_x, _y, expectedRound: expectedRound);
    if (isIOS) {
      await move;
    }
    notifyListeners();
  }

  bool _isInCurrentWindow(double x, double y) {
    final w = _windowRect!.width / devicePixelRatio;
    final h = _windowRect!.width / devicePixelRatio;
    return x >= 0 && y >= 0 && x <= w && y <= h;
  }

  _handleTouchMode(Offset delta, Offset localPosition,
      {int? expectedRound}) async {
    bool isMoved = false;
    if (_remoteWindowCoords.isNotEmpty &&
        _windowRect != null &&
        !_isInCurrentWindow(localPosition.dx, localPosition.dy)) {
      final coords = InputModel.findRemoteCoords(localPosition.dx,
          localPosition.dy, _remoteWindowCoords, devicePixelRatio);
      if (coords != null) {
        double x2 =
            (localPosition.dx - coords.relativeOffset.dx / devicePixelRatio) /
                coords.canvas.scale;
        double y2 =
            (localPosition.dy - coords.relativeOffset.dy / devicePixelRatio) /
                coords.canvas.scale;
        x2 += coords.cursor.offset.dx;
        y2 += coords.cursor.offset.dy;
        await parent.target?.inputModel
            .moveMouse(x2, y2, expectedRound: expectedRound);
        isMoved = true;
      }
    }
    if (!isMoved) {
      final rect = parent.target?.ffiModel.rect;
      if (rect == null) {
        // unreachable
        return;
      }

      Offset? movementInRect(double x, double y, Rect r) {
        final isXInRect = x >= r.left && x <= r.right;
        final isYInRect = y >= r.top && y <= r.bottom;
        if (!(isXInRect || isYInRect)) {
          return null;
        }
        if (x < r.left) {
          x = r.left;
        } else if (x > r.right) {
          x = r.right;
        }
        if (y < r.top) {
          y = r.top;
        } else if (y > r.bottom) {
          y = r.bottom;
        }
        return Offset(x, y);
      }

      final scale = parent.target?.canvasModel.scale ?? 1.0;
      var movement =
          movementInRect(_x + delta.dx / scale, _y + delta.dy / scale, rect);
      if (movement == null) {
        return;
      }
      movement = movementInRect(movement.dx, movement.dy, getVisibleRect());
      if (movement == null) {
        return;
      }

      _x = movement.dx;
      _y = movement.dy;
      await parent.target?.inputModel
          .moveMouse(_x, _y, expectedRound: expectedRound);
    }
    notifyListeners();
  }

  disposeImages() {
    _images.forEach((_, v) => v.item1.dispose());
    _images.clear();
    _visibleMaxDims.clear();
    _visibleMaxDim = null;
  }

  bool _isCursorSessionCurrent(int generation, int rustRound, int dartRound) {
    final target = parent.target;
    if (target == null || target.closed) return false;
    if (target.sessionGeneration != generation) return false;
    final ffiModel = target.ffiModel;
    if (ffiModel.rustConnectionRound != rustRound) return false;
    if (ffiModel.connectionRound != dartRound) return false;
    if (ffiModel.isIosAwaitingRustReady) return false;
    return true;
  }

  Future<bool> updateCursorData(Map<String, dynamic> evt) async {
    final target = parent.target;
    final generation = target?.sessionGeneration ?? 0;
    final rustRound = target?.ffiModel.rustConnectionRound ?? 0;
    final dartRound = target?.ffiModel.connectionRound ?? 0;
    if (!_isCursorSessionCurrent(generation, rustRound, dartRound)) {
      return false;
    }

    final id = evt['id']?.toString();
    if (id == null || id.isEmpty) return false;
    final hotx = double.tryParse('${evt['hotx']}');
    final hoty = double.tryParse('${evt['hoty']}');
    final width = int.tryParse('${evt['width']}');
    final height = int.tryParse('${evt['height']}');
    if (hotx == null ||
        hoty == null ||
        width == null ||
        height == null ||
        width <= 0 ||
        height <= 0 ||
        !hotx.isFinite ||
        !hoty.isFinite) {
      return false;
    }

    final rawColors = evt['colors'];
    List<dynamic> colors;
    try {
      if (rawColors is String) {
        colors = json.decode(rawColors) as List<dynamic>;
      } else if (rawColors is List) {
        colors = rawColors;
      } else {
        return false;
      }
    } catch (_) {
      return false;
    }
    final expectedLength = width * height * 4;
    if (colors.length != expectedLength) return false;
    final rgba = Uint8List(expectedLength);
    for (var i = 0; i < expectedLength; i++) {
      final value = colors[i];
      if (value is! int || value < 0 || value > 255) return false;
      rgba[i] = value;
    }
    final visibleMaxDim = computeCursorVisibleMaxDim(rgba, width, height);
    if (!_isCursorSessionCurrent(generation, rustRound, dartRound)) {
      return false;
    }
    final idRevision = ++_idRevision;

    final image = await img.decodeImageFromPixels(
        rgba, width, height, ui.PixelFormat.rgba8888);
    if (image == null) {
      return false;
    }
    if (!_isCursorSessionCurrent(generation, rustRound, dartRound)) {
      image.dispose();
      return false;
    }
    final cache =
        await _buildCursorCache(rgba, image, id, hotx, hoty, width, height);
    if (!_isCursorSessionCurrent(generation, rustRound, dartRound)) {
      image.dispose();
      return false;
    }
    if (cache != null) {
      _cacheMap[id] = cache;
    }
    _images[id]?.item1.dispose();
    _images[id] = Tuple3(image, hotx, hoty);
    _visibleMaxDims[id] = visibleMaxDim;
    final isLatestSelection = _idRevision == idRevision;
    if (isLatestSelection) {
      _id = id;
    }
    // A cursor_id for this shape can arrive while its pixels are decoding.
    if (isLatestSelection || _id == id) {
      _updateCurData();
    }
    return true;
  }

  Future<CursorData?> _buildCursorCache(
    Uint8List rgba,
    ui.Image image,
    String id,
    double hotx,
    double hoty,
    int w,
    int h,
  ) async {
    Uint8List? data;
    img2.Image imgOrigin = img2.Image.fromBytes(
        width: w, height: h, bytes: rgba.buffer, order: img2.ChannelOrder.rgba);
    if (isWindows) {
      data = imgOrigin.getBytes(order: img2.ChannelOrder.bgra);
    } else {
      ByteData? imgBytes =
          await image.toByteData(format: ui.ImageByteFormat.png);
      if (imgBytes == null) {
        return null;
      }
      data = imgBytes.buffer.asUint8List();
    }
    return CursorData(
      peerId: peerId,
      id: id,
      image: imgOrigin,
      scale: 1.0,
      data: data,
      hotxOrigin: hotx,
      hotyOrigin: hoty,
      width: w,
      height: h,
    );
  }

  bool _updateCurData() {
    final tmp = _images[_id];
    if (tmp == null) {
      return false;
    }
    _cache = _cacheMap[_id];
    _visibleMaxDim = _visibleMaxDims[_id];
    _image = tmp.item1;
    _hotx = tmp.item2;
    _hoty = tmp.item3;
    try {
      // may throw exception, because the listener maybe already dispose
      notifyListeners();
    } catch (e) {
      debugPrint(
          'WARNING: updateCursorId $_id, without notifyListeners(). $e');
    }
    return true;
  }

  updateCursorId(Map<String, dynamic> evt) {
    final id = evt['id']?.toString();
    if (id != null &&
        id == _id &&
        _images.containsKey(id) &&
        identical(_image, _images[id]?.item1)) {
      return;
    }
    if (!_updateCurData()) {
      debugPrint(
          'WARNING: updateCursorId $_id, cache is ${_cache == null ? "null" : "not null"}. without notifyListeners()');
    }
  }

  /// Update the cursor position.
  updateCursorPosition(Map<String, dynamic> evt, String id) async {
    if (!isConnIn2Secs()) {
      gotMouseControl = false;
      _lastPeerMouse = DateTime.now();
    }
    _x = double.parse(evt['x']);
    _y = double.parse(evt['y']);
    try {
      RemoteCursorMovedState.find(id).value = true;
    } catch (e) {
      //
    }
    notifyListeners();
  }

  updateDisplayOrigin(double x, double y, {updateCursorPos = true}) {
    _displayOriginX = x;
    _displayOriginY = y;
    if (updateCursorPos) {
      _x = x;
      _y = y;
      parent.target?.inputModel.moveMouse(x, y);
    }
    parent.target?.canvasModel.resetOffset();
    notifyListeners();
  }

  updateDisplayOriginWithCursor(
      double x, double y, double xCursor, double yCursor) {
    _displayOriginX = x;
    _displayOriginY = y;
    _x = xCursor;
    _y = yCursor;
    parent.target?.inputModel.moveMouse(x, y);
    notifyListeners();
  }

  clear() {
    _x = -10000;
    _y = -10000;
    _image = null;
    _firstUpdateMouseTime = null;
    gotMouseControl = true;
    _lastPeerMouse = DateTime.now()
        .subtract(Duration(milliseconds: 3000 * kMouseControlTimeoutMSec));
    disposeImages();

    _clearCache();
    _cache = null;
    _cacheMap.clear();
  }

  _clearCache() {
    final keys = {...cachedKeys};
    for (var k in keys) {
      debugPrint("deleting cursor with key $k");
      deleteCustomCursor(k);
    }
    resetSystemCursor();
  }

  trySetRemoteWindowCoords() {
    Future.delayed(Duration.zero, () async {
      _windowRect =
          await InputModel.fillRemoteCoordsAndGetCurFrame(_remoteWindowCoords);
    });
  }

  clearRemoteWindowCoords() {
    _windowRect = null;
    _remoteWindowCoords.clear();
  }
}

class QualityMonitorData {
  static const Duration sampleTimeout = Duration(seconds: 5);

  String? speed;
  String? fps;
  String? targetBitrate;
  String? codecFormat;
  String? chroma;
  String? _delay;
  String? _loss;
  int? _delaySampledAtMs;
  int? _lossSampledAtMs;
  int Function() nowMs = () => DateTime.now().millisecondsSinceEpoch;

  int? get delaySampledAtMs => _delaySampledAtMs;
  int? get lossSampledAtMs => _lossSampledAtMs;

  String? get delay => _isFresh(_delay, _delaySampledAtMs) ? _delay : null;

  set delay(String? value) => recordDelay(value, atMs: nowMs());

  String? get loss => _isFresh(_loss, _lossSampledAtMs) ? _loss : null;

  set loss(String? value) => recordLoss(value, atMs: nowMs());

  void recordDelay(String? value, {required int atMs}) {
    _delay = value;
    _delaySampledAtMs = value == null || value.isEmpty ? null : atMs;
  }

  void recordLoss(String? value, {required int atMs}) {
    _loss = value;
    _lossSampledAtMs = value == null || value.isEmpty ? null : atMs;
  }

  bool _isFresh(String? value, int? sampledAtMs) {
    if (value == null || value.isEmpty || sampledAtMs == null) return false;
    final age = nowMs() - sampledAtMs;
    return age >= 0 && age <= sampleTimeout.inMilliseconds;
  }

  void clear() {
    speed = null;
    fps = null;
    _delay = null;
    targetBitrate = null;
    codecFormat = null;
    chroma = null;
    _loss = null;
    _delaySampledAtMs = null;
    _lossSampledAtMs = null;
  }
}

class QualityMonitorModel with ChangeNotifier {
  WeakReference<FFI> parent;

  QualityMonitorModel(this.parent, {int Function()? nowMs})
      : _nowMs = nowMs ?? _defaultNowMs {
    _data.nowMs = _nowMs;
  }

  static int _defaultNowMs() => DateTime.now().millisecondsSinceEpoch;

  final int Function() _nowMs;
  var _show = false;
  final _data = QualityMonitorData();
  void Function(int bytes)? onRxBytes;
  int _delaySampleRevision = 0;
  int? _lastDelaySampleAtMs;

  bool get show => _show;
  QualityMonitorData get data => _data;
  int get delaySampleRevision => _delaySampleRevision;
  int? get lastDelaySampleAtMs => _lastDelaySampleAtMs;

  void resetRound() {
    _data.clear();
    _lastDelaySampleAtMs = null;
    _delaySampleRevision++;
    notifyListeners();
  }

  // Only a WebRTC session on the web names its transport here: web has no
  // session tab to show it on (the desktop tab's tooltip already does), and
  // WebRTC is the one path that can be direct or TURN.
  String? get webrtcTransport {
    if (!isWeb) return null;
    final ffiModel = parent.target?.ffiModel;
    if (ffiModel == null) return null;
    final streamType = ffiModel.cachedPeerData.streamType;
    if (!streamType.startsWith('WebRTC')) return null;
    return ffiModel.direct == false ? '$streamType (TURN)' : streamType;
  }

  checkShowQualityMonitor(SessionID sessionId) async {
    final show = await bind.sessionGetToggleOption(
            sessionId: sessionId, arg: 'show-quality-monitor') ==
        true;
    if (_show != show) {
      _show = show;
      notifyListeners();
    }
  }

  updateQualityStatus(Map<String, dynamic> evt) {
    try {
      final ffiModel = parent.target?.ffiModel;
      if (ffiModel != null && ffiModel.isIosAwaitingRustReady) {
        return;
      }
      final eventRound = int.tryParse(evt['round']?.toString() ?? '');
      if (ffiModel != null &&
          eventRound != null &&
          eventRound < ffiModel.rustConnectionRound) {
        return;
      }
      final sampleAtMs = _nowMs();
      if (evt.containsKey('speed') && (evt['speed'] as String).isNotEmpty) {
        _data.speed = evt['speed'];
      }
      if (evt.containsKey('fps') && (evt['fps'] as String).isNotEmpty) {
        final fps = jsonDecode(evt['fps']) as Map<String, dynamic>;
        final pi = parent.target?.ffiModel.pi;
        if (pi != null) {
          final currentDisplay = pi.currentDisplay;
          if (currentDisplay != kAllDisplayValue) {
            final fps2 = fps[currentDisplay.toString()];
            if (fps2 != null) {
              _data.fps = fps2.toString();
            }
          } else if (fps.isNotEmpty) {
            final fpsList = [];
            for (var i = 0; i < pi.displays.length; i++) {
              fpsList.add((fps[i.toString()] ?? 0).toString());
            }
            _data.fps = fpsList.join(' ');
          }
        } else {
          _data.fps = null;
        }
      }
      if (evt.containsKey('delay') && (evt['delay'] as String).isNotEmpty) {
        _data.recordDelay(evt['delay'], atMs: sampleAtMs);
        _delaySampleRevision++;
        _lastDelaySampleAtMs = sampleAtMs;
      }
      if (evt.containsKey('target_bitrate') &&
          (evt['target_bitrate'] as String).isNotEmpty) {
        _data.targetBitrate = evt['target_bitrate'];
      }
      if (evt.containsKey('codec_format') &&
          (evt['codec_format'] as String).isNotEmpty) {
        _data.codecFormat = evt['codec_format'];
      }
      if (evt.containsKey('chroma') && (evt['chroma'] as String).isNotEmpty) {
        _data.chroma = evt['chroma'];
      }
      if (evt.containsKey('loss') && evt['loss'] != null) {
        final v = evt['loss'].toString().trim();
        if (v.isNotEmpty) {
          _data.recordLoss(v, atMs: sampleAtMs);
        }
      } else if (evt.containsKey('frame_loss') && evt['frame_loss'] != null) {
        final v = evt['frame_loss'].toString().trim();
        if (v.isNotEmpty) {
          _data.recordLoss(v, atMs: sampleAtMs);
        }
      }
      if (evt.containsKey('rx_bytes') && evt['rx_bytes'] != null) {
        final rxBytes = int.tryParse(evt['rx_bytes'].toString().trim());
        if (rxBytes != null && rxBytes > 0) {
          onRxBytes?.call(rxBytes);
        }
      }
      notifyListeners();
    } catch (e) {
      //
    }
  }
}

class RecordingModel with ChangeNotifier {
  WeakReference<FFI> parent;
  RecordingModel(this.parent);
  bool _start = false;
  bool get start => _start;

  toggle() async {
    if (isIOS) return;
    final sessionId = parent.target?.sessionId;
    if (sessionId == null) return;
    final pi = parent.target?.ffiModel.pi;
    if (pi == null) return;
    bool value = !_start;
    if (value) {
      await sessionRefreshVideo(sessionId, pi);
    }
    await bind.sessionRecordScreen(sessionId: sessionId, start: value);
  }

  updateStatus(bool status) {
    _start = status;
    notifyListeners();
  }
}

class ElevationModel with ChangeNotifier {
  WeakReference<FFI> parent;
  ElevationModel(this.parent);
  bool _running = false;
  bool _canElevate = false;
  bool get showRequestMenu => _canElevate && !_running;
  onPeerInfo(PeerInfo pi) {
    _canElevate = pi.platform == kPeerPlatformWindows && pi.sasEnabled == false;
    _running = false;
  }

  onPortableServiceRunning(bool running) => _running = running;
}

// The index values of `ConnType` are same as rust protobuf.
enum ConnType {
  defaultConn,
  fileTransfer,
  portForward,
  rdp,
  viewCamera,
  terminal
}

/// Flutter state manager and data communication with the Rust core.
class FFI {
  var id = '';
  var version = '';
  var connType = ConnType.defaultConn;
  var closed = false;
  int _sessionGeneration = 0;

  int get sessionGeneration => _sessionGeneration;

  /// dialogManager use late to ensure init after main page binding [globalKey]
  late final dialogManager = OverlayDialogManager();

  late final SessionID sessionId;
  late final ImageModel imageModel; // session
  late final FfiModel ffiModel; // session
  late final CursorModel cursorModel; // session
  late final CanvasModel canvasModel; // session
  late final ServerModel serverModel; // global
  late final ChatModel chatModel; // session
  late final FileModel fileModel; // session
  late final AbModel abModel; // global
  late final GroupModel groupModel; // global
  late final UserModel userModel; // global
  late final PeerTabModel peerTabModel; // global
  late final QualityMonitorModel qualityMonitorModel; // session
  late final RecordingModel recordingModel; // session
  late final InputModel inputModel; // session
  late final ElevationModel elevationModel; // session
  late final CmFileModel cmFileModel; // cm
  late final TextureModel textureModel; //session
  late final Peers recentPeersModel; // global
  late final Peers favoritePeersModel; // global
  late final Peers lanPeersModel; // global

  // Terminal model registry for multiple terminals
  final Map<int, TerminalModel> _terminalModels = {};

  // Getter for terminal models
  Map<int, TerminalModel> get terminalModels => _terminalModels;

  FFI(SessionID? sId) {
    sessionId = sId ?? (isDesktop ? Uuid().v4obj() : _constSessionId);
    imageModel = ImageModel(WeakReference(this));
    qualityMonitorModel = QualityMonitorModel(WeakReference(this));
    ffiModel = FfiModel(WeakReference(this));
    cursorModel = CursorModel(WeakReference(this));
    canvasModel = CanvasModel(WeakReference(this));
    serverModel = ServerModel(WeakReference(this));
    chatModel = ChatModel(WeakReference(this));
    fileModel = FileModel(WeakReference(this));
    userModel = UserModel(WeakReference(this));
    peerTabModel = PeerTabModel(WeakReference(this));
    abModel = AbModel(WeakReference(this));
    groupModel = GroupModel(WeakReference(this));
    recordingModel = RecordingModel(WeakReference(this));
    inputModel = InputModel(WeakReference(this));
    elevationModel = ElevationModel(WeakReference(this));
    cmFileModel = CmFileModel(WeakReference(this));
    textureModel = TextureModel(WeakReference(this));
    recentPeersModel = Peers(
        name: PeersModelName.recent,
        loadEvent: LoadEvent.recent,
        getInitPeers: null);
    favoritePeersModel = Peers(
        name: PeersModelName.favorite,
        loadEvent: LoadEvent.favorite,
        getInitPeers: null);
    lanPeersModel = Peers(
        name: PeersModelName.lan, loadEvent: LoadEvent.lan, getInitPeers: null);
  }

  /// Mobile reuse FFI
  void mobileReset() {
    ffiModel.resetConnectionRoundsForNewSession();
    ffiModel.resetRestartReconnectState();
    ffiModel._resetRelayHintRetry();
    ffiModel.waitForFirstImage.value = true;
    ffiModel.isRefreshing = false;
    ffiModel.waitForImageDialogShow.value = true;
    ffiModel.waitForImageTimer?.cancel();
    ffiModel.waitForImageTimer = null;
  }

  /// Start with the given [id]. Only transfer file if [isFileTransfer], only view camera if [isViewCamera], only port forward if [isPortForward].
  bool start(
    String id, {
    bool isFileTransfer = false,
    bool isViewCamera = false,
    bool isPortForward = false,
    bool isRdp = false,
    bool isTerminal = false,
    String? switchUuid,
    String? password,
    bool? isSharedPassword,
    String? connToken,
    bool? forceRelay,
    int? tabWindowId,
    int? display,
    List<int>? displays,
  }) {
    final generation = ++_sessionGeneration;
    fileModel.beginNewSession();
    imageModel.clearVideoDiag();
    ffiModel.resetConnectionRoundsForNewSession();
    ffiModel.bumpConnectionRound();
    closed = false;
    if (isMobile) {
      mobileReset();
      inputModel.resetKeyboardModeForNewSession();
    }
    assert(
        (!(isPortForward && isViewCamera)) &&
            (!(isViewCamera && isPortForward)) &&
            (!(isPortForward && isFileTransfer)) &&
            (!(isTerminal && isFileTransfer)) &&
            (!(isTerminal && isViewCamera)) &&
            (!(isTerminal && isPortForward)),
        'more than one connect type');
    if (isFileTransfer) {
      connType = ConnType.fileTransfer;
    } else if (isViewCamera) {
      connType = ConnType.viewCamera;
    } else if (isPortForward) {
      connType = ConnType.portForward;
    } else if (isTerminal) {
      connType = ConnType.terminal;
    } else {
      chatModel.resetClientMode();
      connType = ConnType.defaultConn;
      canvasModel.id = id;
      imageModel.id = id;
      cursorModel.peerId = id;
    }

    final isNewPeer = tabWindowId == null;
    // If tabWindowId != null, this session is a "tab -> window" one.
    // Else this session is a new one.
    if (isNewPeer) {
      final addRes = bind.sessionAddSync(
        sessionId: sessionId,
        id: id,
        isFileTransfer: isFileTransfer,
        isViewCamera: isViewCamera,
        isPortForward: isPortForward,
        isRdp: isRdp,
        isTerminal: isTerminal,
        switchUuid: switchUuid ?? '',
        forceRelay: forceRelay ?? false,
        password: password ?? '',
        isSharedPassword: isSharedPassword ?? false,
        connToken: connToken,
      );
      if (addRes != '') {
        debugPrint(
            'Failed to add session: sessionId=$sessionId generation=$generation code=session_add_failed');
        closed = true;
        return false;
      }
    } else if (display != null) {
      if (displays == null) {
        debugPrint(
            'Unreachable, failed to add existed session: sessionId=$sessionId generation=$generation code=displays_missing display=$display');
        return false;
      }
      final addRes = bind.sessionAddExistedSync(
          id: id,
          sessionId: sessionId,
          displays: Int32List.fromList(displays),
          isViewCamera: isViewCamera);
      if (addRes != '') {
        debugPrint(
            'Unreachable, failed to add existed session: sessionId=$sessionId generation=$generation code=session_add_existed_failed');
        return false;
      }
      ffiModel.pi.currentDisplay = display;
    }
    if (isDesktop && connType == ConnType.defaultConn) {
      textureModel.updateCurrentDisplay(display ?? 0);
    }
    // FIXME: separate cameras displays or shift all indices.
    if (isDesktop && connType == ConnType.viewCamera) {
      // FIXME: currently the default 0 is not used.
      textureModel.updateCurrentDisplay(display ?? 0);
    }

    if (isDesktop) {
      inputModel.updateTrackpadSpeed();
    }

    // CAUTION: `sessionStart()` and `sessionStartWithDisplays()` are an async functions.
    // Though the stream is returned immediately, the stream may not be ready.
    // Any operations that depend on the stream should be carefully handled.
    late final Stream<EventToUI> stream;
    if (isNewPeer || display == null || displays == null) {
      stream = bind.sessionStart(sessionId: sessionId, id: id);
    } else {
      // We have to put displays in `sessionStart()` to make sure the stream is ready
      // and then the displays' capturing requests can be sent.
      stream = bind.sessionStartWithDisplays(
          sessionId: sessionId, id: id, displays: Int32List.fromList(displays));
    }

    if (isWeb) {
      platformFFI.setRgbaCallback((int display, Uint8List data) {
        final round = ffiModel.connectionRound;
        bool isCurrentFrame() =>
            !closed &&
            generation == _sessionGeneration &&
            round == ffiModel.connectionRound;
        if (!isCurrentFrame()) return;
        onEvent2UIRgba(round: round);
        imageModel.onRgba(display, data, isCurrentSession: isCurrentFrame);
      });
      platformFFI.setVideoFrameCallback((int display, ui.Image image,
          bool Function() isCurrentSession) async {
        final round = ffiModel.connectionRound;
        bool isCurrentFrame() =>
            isCurrentSession() &&
            !closed &&
            generation == _sessionGeneration &&
            round == ffiModel.connectionRound;
        if (!isCurrentFrame()) {
          image.dispose();
          return;
        }
        await onEvent2UIRgba(round: round);
        if (!isCurrentFrame()) {
          image.dispose();
          return;
        }
        await imageModel.onImage(display, image, isCurrentFrame);
      });
      this.id = id;
      return true;
    }

    final settlementJobController = fileModel.jobController;
    final cb = ffiModel.startEventListener(sessionId, id,
        generation: generation, jobController: settlementJobController);

    imageModel.updateUserTextureRender();
    final hasGpuTextureRender = bind.mainHasGpuTextureRender();
    final SimpleWrapper<bool> isToNewWindowNotified = SimpleWrapper(false);
    // Preserved for the rgba data.
    stream.listen((message) {
      if (isIOS && message is EventToUI_Event) {
        if (message.field0 == "close") {
          notifyIosMobileSessionIoClosed(sessionId,
              sessionGeneration: generation);
        } else if (message.field0.contains('session_io_closed')) {
          try {
            final evt = json.decode(message.field0);
            if (evt is Map && evt['name'] == 'session_io_closed') {
              final sid =
                  parseIosMobileSessionId(evt['session_id']) ?? sessionId;
              notifyIosMobileSessionIoClosed(sid,
                  sessionGeneration: generation);
            }
          } catch (_) {
            //
          }
        }
      }
      if (generation != _sessionGeneration || closed) {
        _handleClosingJobSettlementMessage(message, cb);
        return;
      }
      if (tabWindowId != null && !isToNewWindowNotified.value) {
        // Session is read to be moved to a new window.
        // Get the cached data and handle the cached data.
        Future.delayed(Duration.zero, () async {
          if (closed || generation != _sessionGeneration) return;
          final args = jsonEncode({'id': id, 'close': display == null});
          final cachedData = await DesktopMultiWindow.invokeMethod(
              tabWindowId, kWindowEventGetCachedSessionData, args);
          if (closed || generation != _sessionGeneration) return;
          if (cachedData == null) {
            // unreachable
            debugPrint('Unreachable, the cached data is empty.');
            return;
          }
          final data = CachedPeerData.fromString(cachedData);
          if (data == null) {
            debugPrint('Unreachable, the cached data cannot be decoded.');
            return;
          }
          ffiModel.setPermissions(data.permissions);
          await ffiModel.handleCachedPeerData(data, id);
          if (closed || generation != _sessionGeneration) return;
          await sessionRefreshVideo(sessionId, ffiModel.pi);
          if (closed || generation != _sessionGeneration) return;
          await bind.sessionRequestNewDisplayInitMsgs(
              sessionId: sessionId, display: ffiModel.pi.currentDisplay);
        });
        isToNewWindowNotified.value = true;
      }
      () async {
        if (closed || generation != _sessionGeneration) return;
        if (message is EventToUI_Event) {
          if (message.field0 == "close") {
            closed = true;
            debugPrint('Exit session event loop');
            return;
          }

          Map<String, dynamic>? event;
          try {
            event = json.decode(message.field0);
          } catch (e) {
            debugPrint('json.decode fail1(): $e, ${message.field0}');
          }
          if (event != null) {
            if (event['name'] == 'rgba') {
              await _handleSoftRgbaEvent(event);
            } else {
              await cb(event);
            }
            if (closed || generation != _sessionGeneration) return;
          }
        } else if (message is EventToUI_Texture) {
          final display = message.field0;
          final gpuTexture = message.field1;
          debugPrint(
              "EventToUI_Texture display:$display, gpuTexture:$gpuTexture");
          if (gpuTexture && !hasGpuTextureRender) {
            debugPrint('the gpuTexture is not supported.');
            return;
          }
          textureModel.setTextureType(display: display, gpuTexture: gpuTexture);
          onEvent2UIRgba(round: ffiModel.connectionRound);
        }
      }();
    }, onDone: () {
      if (isIOS) {
        notifyIosMobileSessionIoClosed(sessionId,
            sessionGeneration: generation);
      }
    });
    // every instance will bind a stream
    this.id = id;
    return true;
  }

  Future<void> _handleSoftRgbaEvent(Map<String, dynamic> event) async {
    final display = int.tryParse(event['display']?.toString() ?? '');
    final round = int.tryParse(event['round']?.toString() ?? '');
    if (display == null || round == null) return;
    final generation = _sessionGeneration;
    final dartRound = ffiModel.connectionRound;
    bool isCurrentFrame() =>
        !closed &&
        generation == _sessionGeneration &&
        dartRound == ffiModel.connectionRound &&
        ffiModel.isRustRoundCurrent(round);
    if (!isCurrentFrame()) {
      if (!closed &&
          generation == _sessionGeneration &&
          round > ffiModel.rustConnectionRound) {
        platformFFI.nextRgba(sessionId, display);
      }
      return;
    }
    final size = platformFFI.getRgbaSize(sessionId, display);
    if (size == 0) {
      return;
    }
    try {
      final fetchWatch =
          ImageModel.kEnableVideoDiag ? (Stopwatch()..start()) : null;
      final rgba = platformFFI.getRgba(sessionId, display, size);
      if (fetchWatch != null) {
        fetchWatch.stop();
        imageModel.recordVideoDiagFetch(
            display, fetchWatch.elapsedMicroseconds, rustRound: round);
      }
      if (rgba == null) return;
      await onEvent2UIRgba(round: round, frameCheck: isCurrentFrame);
      if (!isCurrentFrame()) return;
      await imageModel.onRgba(
        display,
        rgba,
        isCurrentSession: isCurrentFrame,
        releaseNextRgba: false,
        rustRound: round,
      );
    } finally {
      if (generation == _sessionGeneration && (!isMobile || !closed)) {
        platformFFI.nextRgba(sessionId, display);
      }
    }
  }

  Future<void> onEvent2UIRgba({
    int? round,
    bool Function()? frameCheck,
  }) async {
    final generation = _sessionGeneration;
    final frameRound = round ?? ffiModel.connectionRound;
    bool isCurrentFrame() =>
        frameCheck?.call() ??
        (!closed &&
            generation == _sessionGeneration &&
            frameRound == ffiModel.connectionRound);
    if (!isCurrentFrame()) return;
    if (ffiModel.waitForImageDialogShow.isTrue) {
      ffiModel.waitForImageDialogShow.value = false;
      ffiModel.waitForImageTimer?.cancel();
      clearWaitingForImage(dialogManager, sessionId);
    }
    if (ffiModel.waitForFirstImage.value == true) {
      ffiModel.waitForFirstImage.value = false;
      ffiModel.cancelPendingRestoreTimer();
      ffiModel.resetRestartReconnectState();
      ffiModel.cancelIosReconnectLoading(clearSuppress: true);
      dialogManager.dismissAll();
      if (isIOS) {
        await _applyPendingMonitorRestore(isCurrentSession: isCurrentFrame);
        if (!isCurrentFrame()) return;
        final restored = canvasModel.restoreIosReconnectViewState();
        if (!restored && !canvasModel.hasPendingIosReconnectViewState) {
          await canvasModel.updateViewStyle(isCurrentSession: isCurrentFrame);
          if (!isCurrentFrame()) return;
        }
        await canvasModel.updateScrollStyle(isCurrentSession: isCurrentFrame);
        if (!isCurrentFrame()) return;
        await canvasModel.initializeEdgeScrollEdgeThickness(
            isCurrentSession: isCurrentFrame);
        if (!isCurrentFrame()) return;
        for (final cb in imageModel.callbacksOnFirstImage) {
          cb(id);
        }
      } else {
        try {
          final restored = canvasModel.restoreIosReconnectViewState();
          if (!restored) {
            await canvasModel.updateViewStyle(isCurrentSession: isCurrentFrame);
            if (!isCurrentFrame()) return;
          }
          await canvasModel.updateScrollStyle(isCurrentSession: isCurrentFrame);
          if (!isCurrentFrame()) return;
          await canvasModel.initializeEdgeScrollEdgeThickness(
              isCurrentSession: isCurrentFrame);
          if (!isCurrentFrame()) return;
          for (final cb in imageModel.callbacksOnFirstImage) {
            cb(id);
          }
        } finally {
          await _applyPendingMonitorRestore(isCurrentSession: isCurrentFrame);
        }
      }
    } else if (isIOS && canvasModel.hasPendingIosReconnectViewState) {
      if (!isCurrentFrame()) return;
      canvasModel.restoreIosReconnectViewState();
    }
  }

  Future<void> _applyPendingMonitorRestore(
      {bool Function()? isCurrentSession}) async {
    final generation = _sessionGeneration;
    final round = ffiModel.connectionRound;
    final restore = ffiModel.pendingMonitorRestore;
    ffiModel._cancelPendingMonitorRestore();
    bool isStale() =>
        isCurrentSession != null && !isCurrentSession();
    if (restore == null ||
        closed ||
        generation != _sessionGeneration ||
        round != ffiModel.connectionRound ||
        isStale()) {
      return;
    }
    // The display list may have changed since the restore was queued.
    final displays = ffiModel.pi.displays;
    if ((restore == kAllDisplayValue && displays.isNotEmpty) ||
        (restore >= 0 && restore < displays.length)) {
      openMonitorInTheSameTab(restore, this, ffiModel.pi,
          recordSelection: false, updateCursorPos: false);
      await canvasModel.updateViewStyle(isCurrentSession: isCurrentSession);
      if (closed ||
          generation != _sessionGeneration ||
          round != ffiModel.connectionRound ||
          isStale()) {
        return;
      }
    }
  }

  /// Login with [password], choose if the client should [remember] it.
  void login(String osUsername, String osPassword, SessionID sessionId,
      String password, bool remember) {
    bind.sessionLogin(
        sessionId: sessionId,
        osUsername: osUsername,
        osPassword: osPassword,
        password: password,
        remember: remember);
  }

  void send2FA(SessionID sessionId, String code, bool trustThisDevice) {
    bind.sessionSend2Fa(
        sessionId: sessionId, code: code, trustThisDevice: trustThisDevice);
  }

  void _handleClosingJobSettlementMessage(
      EventToUI message, StreamEventHandler cb) {
    if (message is! EventToUI_Event || message.field0 == "close") return;
    Map<String, dynamic>? event;
    try {
      event = json.decode(message.field0);
    } catch (e) {
      debugPrint('json.decode fail1(): $e, ${message.field0}');
      return;
    }
    final name = event?['name'];
    if (name == 'job_cancel_ack' ||
        name == 'job_done' ||
        name == 'job_error') {
      unawaited(cb(event!));
    }
  }

  /// Close the remote session.
  Future<void> close({bool closeSession = true, int? generation}) async {
    final closingGeneration = generation ?? _sessionGeneration;
    final closingSessionId = sessionId;
    if (closingGeneration != _sessionGeneration) return;
    closed = true;
    try {
      if (isWeb) {
        platformFFI.clearVideoFrameCallback();
      }
      chatModel.close();
      // Close all terminal models
      for (final model in _terminalModels.values) {
        model.dispose();
      }
      _terminalModels.clear();
      if (imageModel.image != null && !isWebDesktop) {
        await setCanvasConfig(
            sessionId,
            cursorModel.x,
            cursorModel.y,
            canvasModel.x,
            canvasModel.y,
            canvasModel.scale,
            ffiModel.pi.currentDisplay);
        if (closingGeneration != _sessionGeneration) return;
      }
      imageModel.callbacksOnFirstImage.clear();
      imageModel.clearVideoDiag();
      await imageModel.update(null);
      if (closingGeneration != _sessionGeneration) return;
      cursorModel.clear();
      ffiModel.clear();
      canvasModel.clear();
      qualityMonitorModel.resetRound();
      inputModel.resetModifiers();
      // Dispose relative mouse mode resources to ensure cursor is restored
      inputModel.disposeRelativeMouseMode();
      inputModel.disposeSideButtonTracking();
    } finally {
      if (closeSession && closingGeneration == _sessionGeneration) {
        await bind.sessionClose(sessionId: closingSessionId);
      }
    }
    if (closingGeneration != _sessionGeneration) return;
    debugPrint('model $id closed');
    id = '';
  }

  void setMethodCallHandler(FMethod callback) {
    platformFFI.setMethodCallHandler(callback);
  }

  Future<bool> invokeMethod(String method, [dynamic arguments]) async {
    return await platformFFI.invokeMethod(method, arguments);
  }

  Future<T?> invokeMethodWithResult<T>(String method,
      [dynamic arguments]) async {
    return await platformFFI.invokeMethodWithResult<T>(method, arguments);
  }

  // Terminal model management
  void registerTerminalModel(int terminalId, TerminalModel model) {
    debugPrint('[FFI] Registering terminal model for terminal $terminalId');
    _terminalModels[terminalId] = model;
  }

  void unregisterTerminalModel(int terminalId) {
    debugPrint('[FFI] Unregistering terminal model for terminal $terminalId');
    _terminalModels.remove(terminalId);
  }

  void routeTerminalResponse(Map<String, dynamic> evt) {
    final int terminalId = TerminalModel.getTerminalIdFromEvt(evt);

    // Route to specific terminal model if it exists
    final model = _terminalModels[terminalId];
    if (model != null) {
      model.handleTerminalResponse(evt);
    }
  }
}

const kInvalidResolutionValue = -1;
const kVirtualDisplayResolutionValue = 0;

class Display {
  double x = 0;
  double y = 0;
  int width = 0;
  int height = 0;
  bool cursorEmbedded = false;
  int originalWidth = kInvalidResolutionValue;
  int originalHeight = kInvalidResolutionValue;
  double _scale = 1.0;
  double get scale => _scale > 1.0 ? _scale : 1.0;

  @visibleForTesting
  void debugSetScale(double scale) {
    _scale = scale;
  }

  Display() {
    width = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayWidth
        : kMobileDefaultDisplayWidth;
    height = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayHeight
        : kMobileDefaultDisplayHeight;
  }

  @override
  bool operator ==(Object other) =>
      other is Display &&
      other.runtimeType == runtimeType &&
      _innerEqual(other);

  bool _innerEqual(Display other) =>
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height &&
      other.cursorEmbedded == cursorEmbedded;

  bool get isOriginalResolutionSet =>
      originalWidth != kInvalidResolutionValue &&
      originalHeight != kInvalidResolutionValue;
  bool get isVirtualDisplayResolution =>
      originalWidth == kVirtualDisplayResolutionValue &&
      originalHeight == kVirtualDisplayResolutionValue;
  bool get isOriginalResolution =>
      width == (originalWidth * scale).round() &&
      height == (originalHeight * scale).round();
}

class Resolution {
  int width = 0;
  int height = 0;
  Resolution(this.width, this.height);

  @override
  String toString() {
    return 'Resolution($width,$height)';
  }
}

class Features {
  bool privacyMode = false;
}

const kInvalidDisplayIndex = -1;

class PeerInfo with ChangeNotifier {
  String version = '';
  String username = '';
  String hostname = '';
  String platform = '';
  bool sasEnabled = false;
  bool isSupportMultiUiSession = false;
  int currentDisplay = 0;
  int primaryDisplay = kInvalidDisplayIndex;
  RxList<Display> displays = <Display>[].obs;
  Features features = Features();
  List<Resolution> resolutions = [];
  Map<String, dynamic> platformAdditions = {};

  RxInt displaysCount = 0.obs;
  RxBool isSet = false.obs;

  bool get isWayland => platformAdditions[kPlatformAdditionsIsWayland] == true;
  bool get isInstalled =>
      platform != kPeerPlatformWindows ||
      platformAdditions[kPlatformAdditionsIsInstalled] == true;
  List<int> get RustDeskVirtualDisplays => List<int>.from(
      platformAdditions[kPlatformAdditionsRustDeskVirtualDisplays] ?? []);
  List<int> get remoteDisplayScalePresets =>
      parseRemoteDisplayScalePresets(platformAdditions);
  int get amyuniVirtualDisplayCount =>
      platformAdditions[kPlatformAdditionsAmyuniVirtualDisplays] ?? 0;

  bool get isSupportMultiDisplay =>
      (isDesktop || isWebDesktop) && isSupportMultiUiSession;
  bool get forceTextureRender => currentDisplay == kAllDisplayValue;

  bool get cursorEmbedded => tryGetDisplay()?.cursorEmbedded ?? false;

  bool get isRustDeskIdd =>
      platformAdditions[kPlatformAdditionsIddImpl] == 'rustdesk_idd';
  bool get isAmyuniIdd =>
      platformAdditions[kPlatformAdditionsIddImpl] == 'amyuni_idd';

  Display? tryGetDisplay({int? display}) {
    if (displays.isEmpty) {
      return null;
    }
    display ??= currentDisplay;
    if (display == kAllDisplayValue) {
      return displays[0];
    } else {
      if (display > 0 && display < displays.length) {
        return displays[display];
      } else {
        return displays[0];
      }
    }
  }

  Display? tryGetDisplayIfNotAllDisplay({int? display}) {
    if (displays.isEmpty) {
      return null;
    }
    display ??= currentDisplay;
    if (display == kAllDisplayValue) {
      return null;
    }
    if (display >= 0 && display < displays.length) {
      return displays[display];
    } else {
      return null;
    }
  }

  List<Display> getCurDisplays() {
    if (currentDisplay == kAllDisplayValue) {
      return displays;
    } else {
      if (currentDisplay >= 0 && currentDisplay < displays.length) {
        return [displays[currentDisplay]];
      } else {
        return [];
      }
    }
  }

  double scaleOfDisplay(int display) {
    if (display >= 0 && display < displays.length) {
      return displays[display].scale;
    }
    return 1.0;
  }

  Rect? getDisplayRect(int display) {
    final d = tryGetDisplayIfNotAllDisplay(display: display);
    if (d == null) return null;
    return Rect.fromLTWH(d.x, d.y, d.width.toDouble(), d.height.toDouble());
  }
}

const canvasKey = 'canvas';

Future<void> setCanvasConfig(
    SessionID sessionId,
    double xCursor,
    double yCursor,
    double xCanvas,
    double yCanvas,
    double scale,
    int currentDisplay) async {
  final p = <String, dynamic>{};
  p['xCursor'] = xCursor;
  p['yCursor'] = yCursor;
  p['xCanvas'] = xCanvas;
  p['yCanvas'] = yCanvas;
  p['scale'] = scale;
  p['currentDisplay'] = currentDisplay;
  await bind.sessionSetFlutterOption(
      sessionId: sessionId, k: canvasKey, v: jsonEncode(p));
}

Future<Map<String, dynamic>?> getCanvasConfig(SessionID sessionId) async {
  if (!isWebDesktop) return null;
  var p =
      await bind.sessionGetFlutterOption(sessionId: sessionId, k: canvasKey);
  if (p == null || p.isEmpty) return null;
  try {
    Map<String, dynamic> m = json.decode(p);
    return m;
  } catch (e) {
    return null;
  }
}

Future<void> initializeCursorAndCanvas(FFI ffi,
    {bool Function()? isCurrentSession}) async {
  var p = await getCanvasConfig(ffi.sessionId);
  if (isCurrentSession != null && !isCurrentSession()) return;
  int currentDisplay = 0;
  if (p != null) {
    currentDisplay = p['currentDisplay'];
  }
  if (p == null || currentDisplay != ffi.ffiModel.pi.currentDisplay) {
    ffi.cursorModel.updateDisplayOrigin(
        ffi.ffiModel.rect?.left ?? 0, ffi.ffiModel.rect?.top ?? 0);
    return;
  }
  double xCursor = p['xCursor'];
  double yCursor = p['yCursor'];
  double xCanvas = p['xCanvas'];
  double yCanvas = p['yCanvas'];
  double scale = p['scale'];
  ffi.cursorModel.updateDisplayOriginWithCursor(ffi.ffiModel.rect?.left ?? 0,
      ffi.ffiModel.rect?.top ?? 0, xCursor, yCursor);
  ffi.canvasModel.update(xCanvas, yCanvas, scale);
}

clearWaitingForImage(OverlayDialogManager? dialogManager, SessionID sessionId) {
  dialogManager?.dismissByTag('$sessionId-waiting-for-image');
}
