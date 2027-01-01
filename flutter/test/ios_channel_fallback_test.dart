import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/mobile/pages/remote_page.dart';
import 'package:flutter_hbb/mobile/widgets/ios_host_groups.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/ios_channel_fallback.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:uuid/uuid.dart';

class _ReconnectStateFFI implements FFI {
  @override
  final UuidValue sessionId = UuidValue(Uuid().v4());
  @override
  int get sessionGeneration => 1;
  @override
  bool closed = false;
  @override
  late final OverlayDialogManager dialogManager = OverlayDialogManager();
  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));
  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingDialogManager extends OverlayDialogManager {
  final List<String?> shownTags = [];

  @override
  Future<T?> show<T>(DialogBuilder builder,
      {bool clickMaskDismiss = false,
      bool backDismiss = false,
      String? tag,
      bool useAnimation = true,
      bool forceGlobal = false,
      VoidCallback? onShown}) {
    shownTags.add(tag);
    return Future<T?>.value();
  }
}

class _FakeInputModel implements InputModel {
  @override
  bool setRelativeMouseMode(bool enabled) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingPrivacyFfiModel extends FfiModel {
  _RecordingPrivacyFfiModel(super.parent);

  int privacyFailedDialogCalls = 0;
  String? privacyFailedDialogText;

  @override
  void showPrivacyFailedDialog(SessionID sessionId, String type, String title,
      String text, String link, bool hasRetry,
      OverlayDialogManager dialogManager) {
    privacyFailedDialogCalls++;
    privacyFailedDialogText = text;
  }
}

class _MsgBoxPathFFI implements FFI {
  @override
  final UuidValue sessionId = UuidValue(Uuid().v4());
  @override
  int get sessionGeneration => 1;
  @override
  bool closed = false;
  @override
  late final _RecordingDialogManager dialogManager = _RecordingDialogManager();
  @override
  late final _RecordingPrivacyFfiModel ffiModel =
      _RecordingPrivacyFfiModel(WeakReference(this));
  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));
  @override
  late final InputModel inputModel = _FakeInputModel();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingShowMsgBoxFfiModel extends FfiModel {
  _RecordingShowMsgBoxFfiModel(super.parent);

  final List<({String type, String title, bool hasRetry})> showMsgBoxCalls = [];

  @override
  showMsgBox(SessionID sessionId, String type, String title, String text,
      String link, bool hasRetry, OverlayDialogManager dialogManager,
      {bool? hasCancel}) async {
    showMsgBoxCalls.add((type: type, title: title, hasRetry: hasRetry));
  }
}

class _TerminatedRoundFFI implements FFI {
  @override
  final UuidValue sessionId = UuidValue(Uuid().v4());
  int generation = 1;
  @override
  int get sessionGeneration => generation;
  @override
  bool closed = false;
  @override
  late final _RecordingDialogManager dialogManager = _RecordingDialogManager();
  @override
  late final _RecordingShowMsgBoxFfiModel ffiModel =
      _RecordingShowMsgBoxFfiModel(WeakReference(this));
  @override
  late final QualityMonitorModel qualityMonitorModel =
      QualityMonitorModel(WeakReference(this));
  @override
  late final InputModel inputModel = _FakeInputModel();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('old-round security failure keeps the current reconnect armed', () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 8,
      rustConnectionRound: 7,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );
    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isTrue);

    final securityFailure = isIosChannelSecurityFailure(
      failureReason: 'key_mismatch',
      text: '',
    );
    expect(securityFailure, isTrue);
    ffi.ffiModel.cancelPendingReconnectForSecurityFailure(
      securityFailure,
      eventRound: 7,
      ios: true,
    );
    expect(
      ffi.ffiModel.debugHasPendingAutomaticReconnect,
      isTrue,
      reason: 'round 7 is stale while round 8 is dialing',
    );
  });

  test('security failure cleanup is disabled on non-iOS platforms', () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 8,
      rustConnectionRound: 7,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );
    final securityFailure = isIosChannelSecurityFailure(
      failureReason: 'key_mismatch',
      text: '',
    );
    ffi.ffiModel.cancelPendingReconnectForSecurityFailure(
      securityFailure,
      eventRound: 8,
      ios: false,
    );
    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isTrue);
  });

  test('pending current dial round cancels every automatic reconnect path', () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 8,
      rustConnectionRound: 7,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );

    final securityFailure = isIosChannelSecurityFailure(
      failureReason: 'key_mismatch',
      text: 'Connection reset without closing handshake',
    );
    expect(securityFailure, isTrue);
    ffi.ffiModel.cancelPendingReconnectForSecurityFailure(
      securityFailure,
      eventRound: 8,
      ios: true,
    );
    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isFalse);
  });

  test('first-round key_mismatch before connection_ready cancels reconnect',
      () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 0,
      rustConnectionRound: 0,
      awaitingRustReady: false,
      connectionRoundMatchesReady: false,
    );

    ffi.ffiModel.handleConnectionRoundEvent({'round': '1'}, ios: true);
    expect(ffi.ffiModel.rustActiveRound, 1);

    ffi.ffiModel.cancelPendingReconnectForSecurityFailure(
      true,
      eventRound: 1,
      ios: true,
    );
    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isFalse);
  });

  test('stale-round msgbox is dropped before it can touch reconnect timers', () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 2,
      rustConnectionRound: 1,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );

    ffi.ffiModel.handleMsgBox({
      'type': 'success',
      'title': 'ignored',
      'text': 'Key overuse',
      'failure_reason': 'key_mismatch',
      'round': '1',
    }, ffi.sessionId, 'peer', ios: true);

    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isTrue);
    expect(ffi.ffiModel.rustActiveRound, 2);
  });

  test('round-less Reset by the peer cannot cancel the reconnect timer', () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 3,
      rustConnectionRound: 2,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );

    ffi.ffiModel.handleMsgBox({
      'type': 'error',
      'title': 'Connection Error',
      'text': 'Reset by the peer',
      'hasRetry': 'true',
    }, ffi.sessionId, 'peer', ios: true);

    expect(backoffTimer.isActive, isTrue,
        reason: 'a round-less reset must not replace the backoff timer');
    expect(restartTimer.isActive, isTrue);
    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isTrue);
  });

  test('round-less restarting-show cannot cancel the restart reconnect', () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 3,
      rustConnectionRound: 2,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );

    ffi.ffiModel.handleMsgBox({
      'type': 'restarting-show',
      'title': 'Connecting...',
      'text': 'Connection in progress. Please wait.',
    }, ffi.sessionId, 'peer', ios: true);

    expect(restartTimer.isActive, isTrue,
        reason: 'a round-less restarting-show must not cancel the timer');
    expect(backoffTimer.isActive, isTrue);
    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isTrue);
  });

  test('current-round reconnect control passes the strict iOS round gate', () {
    final reset = {
      'type': 'error',
      'title': 'Connection Error',
      'text': 'Reset by the peer',
      'hasRetry': 'true',
    };
    final restartingShow = {
      'type': 'restarting-show',
      'title': 'Connecting...',
      'text': 'Connection in progress. Please wait.',
    };
    for (final evt in [reset, restartingShow]) {
      expect(
        isIosReconnectControlMsgBox(
          type: evt['type']!,
          title: evt['title']!,
          text: evt['text']!,
          failureReason: evt['failure_reason'],
          reportedHasRetry: evt['hasRetry'] == 'true',
        ),
        isTrue,
      );
      expect(
        isIosReconnectControlRoundCurrent(eventRound: 3, rustActiveRound: 3),
        isTrue,
      );
      expect(
        isIosReconnectControlRoundCurrent(eventRound: null, rustActiveRound: 3),
        isFalse,
      );
      expect(
        isIosReconnectControlRoundCurrent(eventRound: 2, rustActiveRound: 3),
        isFalse,
      );
    }
  });

  test('current-round relay hint still arms the iOS reconnect retry', () {
    final ffi = _ReconnectStateFFI();
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 3,
      rustConnectionRound: 2,
      awaitingRustReady: false,
      connectionRoundMatchesReady: false,
    );
    addTearDown(ffi.ffiModel.cancelIosReconnectLoading);

    ffi.ffiModel.handleMsgBox({
      'type': 'relay-hint',
      'title': 'Relay hint',
      'text': 'hint',
      'round': '3',
    }, ffi.sessionId, 'peer', ios: true);

    expect(ffi.ffiModel.debugHasPendingRelayHintRetry, isTrue);
  });

  group('terminated security round', () {
    setUp(IosChannelFallbackCoordinator.instance.resetForTest);
    tearDown(IosChannelFallbackCoordinator.instance.resetForTest);

    Map<String, dynamic> keyOveruseEvent(String type, String title) => {
          'type': type,
          'title': title,
          'text': 'Key overuse',
          'link': '',
          'failure_reason': '',
          'hasRetry': 'false',
          'round': '3',
        };

    Map<String, dynamic> resetByPeerEvent({String round = '3'}) => {
          'type': 'error',
          'title': 'Connection Error',
          'text': 'Reset by the peer',
          'link': '',
          'hasRetry': 'true',
          'round': round,
        };

    Map<String, dynamic> relayHintEvent(String type, {String round = '3'}) => {
          'type': type,
          'title': 'Relay hint',
          'text': 'hint',
          'link': '',
          'round': round,
        };

    _TerminatedRoundFFI ffiWithRound(int round) {
      final ffi = _TerminatedRoundFFI();
      ffi.ffiModel.debugSetRustRoundState(
        rustActiveRound: round,
        rustConnectionRound: round - 1,
        awaitingRustReady: false,
        connectionRoundMatchesReady: false,
      );
      return ffi;
    }

    test('Key overuse cancels current-round timers on every control message',
        () {
      for (final type in [
        'relay-hint',
        'relay-hint2',
        'error',
        'restarting',
        'restarting-show',
      ]) {
        final ffi = ffiWithRound(3);
        final restartTimer = Timer(const Duration(days: 1), () {});
        final backoffTimer = Timer(const Duration(days: 1), () {});
        final loadingTimer = Timer(const Duration(days: 1), () {});
        addTearDown(restartTimer.cancel);
        addTearDown(backoffTimer.cancel);
        addTearDown(loadingTimer.cancel);
        ffi.ffiModel.debugArmPendingReconnect(restartTimer);
        ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
        ffi.ffiModel.debugArmIosReconnectLoading(loadingTimer);
        expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isTrue);

        ffi.ffiModel.handleMsgBox(
          keyOveruseEvent(
            type,
            type == 'error' ? 'Connection Error' : 'Relay hint',
          ),
          ffi.sessionId,
          'peer',
          ios: true,
        );

        expect(restartTimer.isActive, isFalse, reason: type);
        expect(backoffTimer.isActive, isFalse, reason: type);
        expect(loadingTimer.isActive, isFalse, reason: type);
        expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isFalse,
            reason: type);
        expect(ffi.ffiModel.debugHasPendingIosReconnectLoading, isFalse,
            reason: type);
        expect(ffi.ffiModel.debugHasPendingRelayHintRetry, isFalse,
            reason: type);
        expect(ffi.ffiModel.showMsgBoxCalls, isNotEmpty, reason: type);
        expect(ffi.ffiModel.showMsgBoxCalls.last.type, 'error', reason: type);
        expect(ffi.ffiModel.showMsgBoxCalls.last.hasRetry, isFalse,
            reason: type);
      }
    });

    test('same-round reset after terminal failure cannot revive reconnect', () {
      final ffi = ffiWithRound(3);
      ffi.ffiModel.handleMsgBox(
        keyOveruseEvent('relay-hint', 'Relay hint'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.showMsgBoxCalls, hasLength(1));
      expect(ffi.ffiModel.showMsgBoxCalls.last.type, 'error');
      expect(ffi.ffiModel.showMsgBoxCalls.last.hasRetry, isFalse);
      ffi.ffiModel.showMsgBoxCalls.clear();

      final restartTimer = Timer(const Duration(days: 1), () {});
      final backoffTimer = Timer(const Duration(days: 1), () {});
      final loadingTimer = Timer(const Duration(days: 1), () {});
      addTearDown(restartTimer.cancel);
      addTearDown(backoffTimer.cancel);
      addTearDown(loadingTimer.cancel);
      ffi.ffiModel.debugArmPendingReconnect(restartTimer);
      ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
      ffi.ffiModel.debugArmIosReconnectLoading(loadingTimer);
      expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isTrue);

      ffi.ffiModel.handleMsgBox(
        resetByPeerEvent(),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.showMsgBoxCalls, isEmpty,
          reason: 'the trailing EOF reset must not replace the security dialog');
      expect(restartTimer.isActive, isFalse);
      expect(backoffTimer.isActive, isFalse);
      expect(loadingTimer.isActive, isFalse);
      expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isFalse);
      expect(ffi.ffiModel.debugHasPendingIosReconnectLoading, isFalse);
    });

    test('same-round relay hints after terminal failure never arm retry', () {
      final ffi = ffiWithRound(3);
      ffi.ffiModel.handleMsgBox(
        keyOveruseEvent('relay-hint2', 'Relay hint'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.showMsgBoxCalls.last.type, 'error');
      expect(ffi.ffiModel.showMsgBoxCalls.last.hasRetry, isFalse);
      ffi.ffiModel.showMsgBoxCalls.clear();

      for (final type in ['relay-hint', 'relay-hint2']) {
        ffi.ffiModel.handleMsgBox(
          relayHintEvent(type),
          ffi.sessionId,
          'peer',
          ios: true,
        );
        expect(ffi.ffiModel.debugHasPendingRelayHintRetry, isFalse,
            reason: type);
        expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isFalse,
            reason: type);
        expect(ffi.ffiModel.showMsgBoxCalls, isEmpty, reason: type);
      }
    });

    test('same-round restarting events after terminal failure do not reconnect',
        () {
      final ffi = ffiWithRound(3);
      ffi.ffiModel.handleMsgBox(
        keyOveruseEvent('error', 'Connection Error'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.showMsgBoxCalls.last.hasRetry, isFalse);
      ffi.ffiModel.showMsgBoxCalls.clear();

      for (final type in ['restarting', 'restarting-show']) {
        ffi.ffiModel.handleMsgBox({
          'type': type,
          'title': 'Connecting...',
          'text': 'Connection in progress. Please wait.',
          'link': '',
          'round': '3',
        }, ffi.sessionId, 'peer', ios: true);
        expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isFalse,
            reason: type);
        expect(ffi.ffiModel.showMsgBoxCalls, isEmpty, reason: type);
      }
    });

    test('elevation and privacy dialogs still show in a terminated round', () {
      final ffi = _MsgBoxPathFFI();
      ffi.ffiModel.debugSetRustRoundState(
        rustActiveRound: 3,
        rustConnectionRound: 2,
        awaitingRustReady: false,
        connectionRoundMatchesReady: false,
      );
      ffi.ffiModel.cancelPendingReconnectForSecurityFailure(
        true,
        eventRound: 3,
        ios: true,
      );

      ffi.ffiModel.handleMsgBox({
        'type': 'elevation-error',
        'title': 'Elevation Error',
        'text': 'No permission',
        'link': '',
        'round': '3',
      }, ffi.sessionId, 'peer', ios: true);
      expect(
        ffi.dialogManager.shownTags,
        ['${ffi.sessionId}-elevation-error'],
      );

      ffi.ffiModel.handleMsgBox({
        'type': 'custom-error',
        'title': 'Privacy mode',
        'text': 'Privacy mode is not supported',
        'link': '',
        'hasRetry': 'true',
        'round': '3',
      }, ffi.sessionId, 'peer', ios: true);
      expect(ffi.ffiModel.privacyFailedDialogCalls, 1);
      expect(ffi.ffiModel.privacyFailedDialogText,
          'Privacy mode is not supported');
    });

    test('same-round retryable reset still works before any terminal failure',
        () {
      final ffi = ffiWithRound(3);
      ffi.ffiModel.handleMsgBox(
        resetByPeerEvent(),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.showMsgBoxCalls.single.hasRetry, isTrue);
      ffi.ffiModel.showMsgBoxCalls.clear();

      ffi.ffiModel.handleMsgBox(
        relayHintEvent('relay-hint'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.debugHasPendingRelayHintRetry, isTrue);
      ffi.ffiModel.cancelIosReconnectLoading();
    });

    test('a new Rust round resets the terminated marker', () {
      final ffi = ffiWithRound(3);
      ffi.ffiModel.handleMsgBox(
        keyOveruseEvent('relay-hint', 'Relay hint'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      ffi.ffiModel.showMsgBoxCalls.clear();

      ffi.ffiModel.handleConnectionRoundEvent({'round': '4'}, ios: true);
      expect(ffi.ffiModel.rustActiveRound, 4);

      ffi.ffiModel.handleMsgBox(
        resetByPeerEvent(round: '4'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.showMsgBoxCalls.single.hasRetry, isTrue);
      ffi.ffiModel.showMsgBoxCalls.clear();

      addTearDown(ffi.ffiModel.cancelIosReconnectLoading);
      ffi.ffiModel.handleMsgBox(
        relayHintEvent('relay-hint', round: '4'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.debugHasPendingRelayHintRetry, isTrue);
      ffi.ffiModel.cancelIosReconnectLoading();
    });

    test('a new session generation resets the terminated marker', () {
      final ffi = ffiWithRound(3);
      ffi.ffiModel.handleMsgBox(
        keyOveruseEvent('relay-hint', 'Relay hint'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      ffi.ffiModel.showMsgBoxCalls.clear();

      ffi.generation = 2;
      ffi.ffiModel.handleMsgBox(
        resetByPeerEvent(),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(ffi.ffiModel.showMsgBoxCalls.single.hasRetry, isTrue);
    });

    test('showMsgBox retry suppression follows the terminated round', () {
      final ffi = ffiWithRound(3);
      bool suppressed({bool ios = true, int? generation}) =>
          ffi.ffiModel.shouldSuppressIosMsgBoxRetry(
            ios: ios,
            generation: generation ?? ffi.generation,
            type: 'error',
            title: 'Connection Error',
            text: 'Reset by the peer',
          );
      expect(suppressed(), isFalse);

      ffi.ffiModel.handleMsgBox(
        keyOveruseEvent('error', 'Connection Error'),
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(suppressed(), isTrue);
      expect(suppressed(ios: false), isFalse);

      ffi.ffiModel.handleConnectionRoundEvent({'round': '4'}, ios: true);
      expect(suppressed(), isFalse);

      final round4KeyOveruse = keyOveruseEvent('relay-hint', 'Relay hint');
      round4KeyOveruse['round'] = '4';
      ffi.ffiModel.handleMsgBox(
        round4KeyOveruse,
        ffi.sessionId,
        'peer',
        ios: true,
      );
      expect(suppressed(), isTrue);
      ffi.generation = 2;
      expect(suppressed(), isFalse);
    });
  });

  group('msgbox security failure scoping', () {
    setUp(IosChannelFallbackCoordinator.instance.resetForTest);
    tearDown(IosChannelFallbackCoordinator.instance.resetForTest);

    test('round-less elevation failure with security words opens its dialog',
        () {
      const text = 'Elevation failed: signature verification error';
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: null,
          type: 'elevation-error',
          title: 'Elevation Error',
          text: text,
          reportedHasRetry: false,
        ),
        isFalse,
      );
      expect(
        isIosReconnectControlMsgBox(
          type: 'elevation-error',
          title: 'Elevation Error',
          text: text,
          failureReason: null,
          reportedHasRetry: false,
        ),
        isFalse,
      );

      final ffi = _MsgBoxPathFFI();
      ffi.ffiModel.handleMsgBox({
        'type': 'elevation-error',
        'title': 'Elevation Error',
        'text': text,
        'link': '',
      }, ffi.sessionId, 'peer', ios: true);

      expect(
        ffi.dialogManager.shownTags,
        ['${ffi.sessionId}-elevation-error'],
      );
    });

    test('round-less privacy failure with security words opens its dialog',
        () {
      const text = 'Privacy mode failed: signature check error';
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: null,
          type: 'custom-error',
          title: 'Privacy mode',
          text: text,
          reportedHasRetry: false,
        ),
        isFalse,
      );
      expect(
        isIosReconnectControlMsgBox(
          type: 'custom-error',
          title: 'Privacy mode',
          text: text,
          failureReason: null,
          reportedHasRetry: false,
        ),
        isFalse,
      );

      final ffi = _MsgBoxPathFFI();
      ffi.ffiModel.handleMsgBox({
        'type': 'custom-error',
        'title': 'Privacy mode',
        'text': text,
        'link': '',
      }, ffi.sessionId, 'peer', ios: true);

      expect(ffi.ffiModel.privacyFailedDialogCalls, 1);
      expect(ffi.ffiModel.privacyFailedDialogText, text);
    });

    test('structured key_mismatch stays terminal and round-checked', () {
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: 'key_mismatch',
          type: 'elevation-error',
          title: 'Elevation Error',
          text: 'No permission',
          reportedHasRetry: false,
        ),
        isTrue,
      );
      expect(
        isIosReconnectControlMsgBox(
          type: 'custom-error',
          title: 'Privacy mode',
          text: 'No permission',
          failureReason: 'key_mismatch',
          reportedHasRetry: false,
        ),
        isTrue,
      );

      final ffi = _MsgBoxPathFFI();
      ffi.ffiModel.debugSetRustRoundState(
        rustActiveRound: 3,
        rustConnectionRound: 2,
        awaitingRustReady: true,
        connectionRoundMatchesReady: false,
      );
      for (final round in [null, '2']) {
        ffi.ffiModel.handleMsgBox({
          'type': 'elevation-error',
          'title': 'Elevation Error',
          'text': 'No permission',
          'failure_reason': 'key_mismatch',
          if (round != null) 'round': round,
        }, ffi.sessionId, 'peer', ios: true);
      }
      expect(ffi.dialogManager.shownTags, isEmpty);
      expect(ffi.ffiModel.privacyFailedDialogCalls, 0);

      ffi.ffiModel.handleMsgBox({
        'type': 'elevation-error',
        'title': 'Elevation Error',
        'text': 'No permission',
        'failure_reason': 'key_mismatch',
        'round': '3',
      }, ffi.sessionId, 'peer', ios: true);
      expect(
        ffi.dialogManager.shownTags,
        ['${ffi.sessionId}-elevation-error'],
      );
    });

    test('signature text is terminal only for connection-failure messages', () {
      const text = 'Failed to secure tcp: Signature mismatch in key exchange';
      for (final type in ['error', 'relay-hint']) {
        expect(
          isIosMsgBoxSecurityFailure(
            failureReason: null,
            type: type,
            title: type == 'error' ? 'Connection Error' : 'Relay hint',
            text: text,
            reportedHasRetry: false,
          ),
          isTrue,
          reason: type,
        );
        expect(
          isIosReconnectControlMsgBox(
            type: type,
            title: type == 'error' ? 'Connection Error' : 'Relay hint',
            text: text,
            failureReason: null,
            reportedHasRetry: false,
          ),
          isTrue,
          reason: type,
        );
      }
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: null,
          type: 'error',
          title: 'Error',
          text: text,
          reportedHasRetry: false,
        ),
        isFalse,
        reason: 'text heuristics must not classify a generic error dialog',
      );
    });

    test('Key overuse is terminal only for connection-failure messages', () {
      for (final type in [
        'error',
        'relay-hint',
        'relay-hint2',
        'restarting',
        'restarting-show',
      ]) {
        expect(
          isIosMsgBoxSecurityFailure(
            failureReason: '',
            type: type,
            title: type == 'error' ? 'Connection Error' : 'Relay hint',
            text: 'Key overuse',
            reportedHasRetry: false,
          ),
          isTrue,
          reason: type,
        );
      }
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: null,
          type: 'elevation-error',
          title: 'Elevation Error',
          text: 'Key overuse',
          reportedHasRetry: false,
        ),
        isFalse,
        reason: 'key overuse must not classify ordinary dialogs',
      );
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: null,
          type: 'custom-error',
          title: 'Privacy mode',
          text: 'Key overuse',
          reportedHasRetry: false,
        ),
        isFalse,
        reason: 'key overuse must not classify privacy dialogs',
      );
    });
  });

  test('current-round terminal security failure cancels reconnect loading', () {
    final ffi = _ReconnectStateFFI();
    final restartTimer = Timer(const Duration(days: 1), () {});
    final backoffTimer = Timer(const Duration(days: 1), () {});
    final loadingTimer = Timer(const Duration(days: 1), () {});
    addTearDown(restartTimer.cancel);
    addTearDown(backoffTimer.cancel);
    addTearDown(loadingTimer.cancel);
    ffi.ffiModel.debugArmPendingReconnect(restartTimer);
    ffi.ffiModel.debugArmBackoffReconnect(backoffTimer);
    ffi.ffiModel.debugArmIosReconnectLoading(loadingTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 3,
      rustConnectionRound: 2,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );
    expect(ffi.ffiModel.debugHasPendingIosReconnectLoading, isTrue);

    ffi.ffiModel.cancelPendingReconnectForSecurityFailure(
      true,
      eventRound: 3,
      ios: true,
    );

    expect(loadingTimer.isActive, isFalse,
        reason: 'the 2.2s loading overlay must not replace the error');
    expect(ffi.ffiModel.debugHasPendingIosReconnectLoading, isFalse);
    expect(restartTimer.isActive, isFalse);
    expect(backoffTimer.isActive, isFalse);
    expect(ffi.ffiModel.debugHasPendingAutomaticReconnect, isFalse);
  });

  test('stale terminal security failure keeps the reconnect loading timer', () {
    final ffi = _ReconnectStateFFI();
    final loadingTimer = Timer(const Duration(days: 1), () {});
    addTearDown(loadingTimer.cancel);
    ffi.ffiModel.debugArmIosReconnectLoading(loadingTimer);
    ffi.ffiModel.debugSetRustRoundState(
      rustActiveRound: 3,
      rustConnectionRound: 2,
      awaitingRustReady: true,
      connectionRoundMatchesReady: false,
    );

    ffi.ffiModel.cancelPendingReconnectForSecurityFailure(
      true,
      eventRound: 2,
      ios: true,
    );

    expect(loadingTimer.isActive, isTrue);
    expect(ffi.ffiModel.debugHasPendingIosReconnectLoading, isTrue);
  });

  test('non-iOS msgbox keeps the legacy retry decision', () {
    expect(
      isIosStaleMsgBoxRound(
        ios: false,
        eventRound: 1,
        rustActiveRound: 2,
      ),
      isFalse,
    );
    expect(
      resolveMsgBoxHasRetryForPlatform(
        ios: false,
        failureReason: 'key_mismatch',
        type: 'error',
        title: 'Connection Error',
        text: 'WebRTC DTLS fingerprint unavailable',
        reportedHasRetry: true,
        shouldAutoRetryOnOffline: (_, __, ___) => false,
      ),
      isTrue,
      reason: 'non-iOS keeps the original reported retry flag',
    );
  });

  test('stale generation close cannot complete a newer session token', () {
    IosChannelFallbackCoordinator.instance.resetForTest();
    addTearDown(IosChannelFallbackCoordinator.instance.resetForTest);
    final sessionId = UuidValue(Uuid().v4());
    final oldToken = IosMobileSessionToken()..attachPage();
    final newToken = IosMobileSessionToken()..attachPage();
    registerIosMobileSessionToken(oldToken, sessionId, sessionGeneration: 1);
    registerIosMobileSessionToken(newToken, sessionId, sessionGeneration: 2);
    oldToken.settleFromPage();
    newToken.settleFromPage();
    expect(oldToken.isSettled, isFalse);
    expect(newToken.isSettled, isFalse);

    notifyIosMobileSessionIoClosed(sessionId, sessionGeneration: 1);
    expect(oldToken.isSettled, isTrue);
    expect(newToken.isSettled, isFalse,
        reason:
            'a reused SessionID must not let the old stream settle the new token');

    notifyIosMobileSessionCloseFailed(sessionId, sessionGeneration: 1);
    expect(newToken.closeFailed, isFalse);
    expect(newToken.isSettled, isFalse);

    notifyIosMobileSessionIoClosed(sessionId, sessionGeneration: 2);
    expect(newToken.isSettled, isTrue);
  });

  test('failed close stays latched until retry success and I/O confirmation',
      () async {
    IosChannelFallbackCoordinator.instance.resetForTest();
    addTearDown(IosChannelFallbackCoordinator.instance.resetForTest);
    final sessionId = UuidValue(Uuid().v4());
    final token = IosMobileSessionToken()..attachPage();
    registerIosMobileSessionToken(token, sessionId, sessionGeneration: 1);
    token.settleFromPage();
    notifyIosMobileSessionCloseFailed(sessionId, sessionGeneration: 1);

    expect(token.closeFailed, isTrue);
    expect(token.isSettled, isFalse,
        reason:
            'a thrown close is not confirmation that the old session exited');

    var attempts = 0;
    Future<void> closeSession(SessionID id) async {
      expect(id, sessionId);
      attempts++;
      if (attempts == 1) {
        throw StateError('close is still failing');
      }
    }

    await expectLater(
      token.awaitClosed(closeSession: closeSession),
      throwsStateError,
    );
    expect(token.isSettled, isFalse);
    expect(attempts, 1);

    final released = token.awaitClosed(closeSession: closeSession);
    await pumpEventQueue();
    expect(attempts, 2);
    expect(token.isSettled, isFalse,
        reason: 'a successful retry still waits for the original I/O exit');

    notifyIosMobileSessionIoClosed(sessionId, sessionGeneration: 1);
    await released;
    expect(token.isSettled, isTrue);
    expect(token.closeFailed, isFalse);
  });

  test('I/O exit cannot release the gate while a retry close is in flight',
      () async {
    IosChannelFallbackCoordinator.instance.resetForTest();
    addTearDown(IosChannelFallbackCoordinator.instance.resetForTest);
    final sessionId = UuidValue(Uuid().v4());
    final token = IosMobileSessionToken()..attachPage();
    registerIosMobileSessionToken(token, sessionId, sessionGeneration: 1);
    token.settleFromPage();
    notifyIosMobileSessionCloseFailed(sessionId, sessionGeneration: 1);

    final close = Completer<void>();
    var retried = false;
    final waiting = token.awaitClosed(
      closeSession: (_) {
        retried = true;
        return close.future;
      },
    );
    await pumpEventQueue();
    expect(retried, isTrue);
    expect(token.isSettled, isFalse);

    notifyIosMobileSessionIoClosed(sessionId, sessionGeneration: 1);
    await pumpEventQueue();
    expect(token.isSettled, isFalse,
        reason:
            'I/O exit alone must not release a gate with a close in flight');

    close.complete();
    await waiting;
    expect(token.isSettled, isTrue);
  });

  test('failed close stays latched after I/O exit until retry succeeds',
      () async {
    IosChannelFallbackCoordinator.instance.resetForTest();
    addTearDown(IosChannelFallbackCoordinator.instance.resetForTest);
    final sessionId = UuidValue(Uuid().v4());
    final token = IosMobileSessionToken()..attachPage();
    registerIosMobileSessionToken(token, sessionId, sessionGeneration: 1);
    token.settleFromPage();
    notifyIosMobileSessionCloseFailed(sessionId, sessionGeneration: 1);
    notifyIosMobileSessionIoClosed(sessionId, sessionGeneration: 1);
    expect(token.isSettled, isFalse);

    final close = Completer<void>();
    final waiting = token.awaitClosed(closeSession: (_) => close.future);
    await pumpEventQueue();
    expect(token.isSettled, isFalse);
    close.complete();
    await waiting;
    expect(token.isSettled, isTrue);
  });

  _coordinatorTests();

  final t0 = DateTime(2026, 1, 1, 12, 0, 0);

  group('failure reason classification', () {
    test('WebRTC identity and DTLS failures are terminal security failures',
        () {
      for (final text in [
        'WebRTC peer identity could not be verified (refusing unbound channel)',
        'WebRTC DTLS fingerprint unavailable',
        'WebRTC DTLS fingerprint not bound to peer identity (possible MITM)',
        'WebRTC handshake id mismatch (possible MITM)',
        'Failed to secure tcp: Signature mismatch in key exchange',
      ]) {
        expect(
          isIosChannelSecurityFailure(failureReason: null, text: text),
          isTrue,
          reason: text,
        );
        expect(
          isIosChannelSecurityFailure(
            failureReason: 'offline',
            text: text,
          ),
          isTrue,
          reason: 'security text must win over a non-terminal code: $text',
        );
      }
      expect(
        isIosChannelSecurityFailure(failureReason: 'key_mismatch', text: ''),
        isTrue,
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: 'rendezvous_failed',
          text: 'the rendezvous server did not complete the key exchange',
        ),
        isFalse,
        reason: 'legacy incomplete key exchange is not a security failure',
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: 'connect_timeout',
          text: 'Connection timed out',
        ),
        isFalse,
      );
    });

    test('Key overuse is a terminal security failure', () {
      expect(
        isIosChannelSecurityFailure(failureReason: null, text: 'Key overuse'),
        isTrue,
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: 'key_mismatch',
          text: '',
        ),
        isTrue,
      );
      expect(
        resolveIosMsgBoxHasRetry(
          failureReason: null,
          type: 'relay-hint',
          title: 'Relay hint',
          text: 'Key overuse',
          reportedHasRetry: true,
          shouldAutoRetryOnOffline: (_, __, ___) => true,
        ),
        isFalse,
        reason: 'a key overuse body must close hasRetry even when forwarded',
      );
    });

    test('Key overuse with auth wording mirrors Rust two-stage classifiers',
        () {
      expect(
        isIosChannelSecurityFailure(
          failureReason: '',
          text: 'Key overuse',
        ),
        isTrue,
      );
      for (final text in [
        'Key overuse (2FA)',
        'Key overuse (two-factor)',
        'Key overuse (two factor)',
      ]) {
        expect(
          isIosChannelSecurityFailure(failureReason: '', text: text),
          isFalse,
          reason: 'auth challenges are excluded from key mismatch: $text',
        );
        expect(
          isIosMsgBoxSecurityFailure(
            failureReason: '',
            type: 'relay-hint',
            title: 'Relay hint',
            text: text,
            reportedHasRetry: false,
          ),
          isFalse,
          reason: text,
        );
      }
      expect(
        isIosChannelSecurityFailure(
          failureReason: '',
          text: 'Key overuse (2FA): DTLS fingerprint unavailable',
        ),
        isTrue,
        reason: 'auth exclusion only applies to the key-mismatch branch',
      );
      for (final text in [
        'Key overuse: verification code required',
        'Key overuse; password mismatch',
      ]) {
        expect(
          isIosChannelSecurityFailure(failureReason: '', text: text),
          isTrue,
          reason: 'the security-verification branch still matches verif/mismatch: '
              '$text',
        );
      }
    });

    test('transport phrases are stripped before both classifier branches', () {
      const text =
          'WebSocket protocol error: connection reset without closing handshake; '
          'did not complete the key exchange; DTLS fingerprint unavailable';
      expect(
        isIosChannelSecurityFailure(failureReason: null, text: text),
        isTrue,
      );
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: 'unknown',
          type: 'error',
          title: 'Connection Error',
          text: text,
          reportedHasRetry: true,
        ),
        isTrue,
      );
      for (final only in [
        'Connection reset without closing handshake',
        'the rendezvous server did not complete the key exchange',
        'connection reset without closing handshake; '
            'did not complete the key exchange',
      ]) {
        expect(
          isIosChannelSecurityFailure(failureReason: 'unknown', text: only),
          isFalse,
          reason: only,
        );
      }
    });

    test('structured key_mismatch wins even when the body mentions 2FA', () {
      expect(
        isIosChannelSecurityFailure(
          failureReason: 'key_mismatch',
          text: 'Key overuse (2FA)',
        ),
        isTrue,
      );
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: 'key_mismatch',
          type: 'relay-hint',
          title: 'Relay hint',
          text: 'Key overuse (2FA)',
          reportedHasRetry: false,
        ),
        isTrue,
      );
    });

    test('body lowercasing is ASCII-only like Rust to_ascii_lowercase', () {
      expect(
        isIosChannelSecurityFailure(
          failureReason: '',
          text: '\u212Aey overuse',
        ),
        isFalse,
        reason: 'the Kelvin sign must not fold to ASCII k',
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: '',
          text: 'Key overuse',
        ),
        isTrue,
      );
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: '',
          type: 'relay-hint',
          title: 'Relay hint',
          text: '\u212Aey overuse',
          reportedHasRetry: false,
        ),
        isFalse,
        reason: 'the Kelvin sign must not fold to ASCII k',
      );
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: '',
          type: 'relay-hint',
          title: 'Relay hint',
          text: 'Key overuse',
          reportedHasRetry: false,
        ),
        isTrue,
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: '',
          text: '\u212Aey exchange',
        ),
        isFalse,
        reason: 'the security-verification branch is ASCII-only too',
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: '',
          text: 'Key exchange',
        ),
        isTrue,
      );
    });

    test('structured key_mismatch is matched raw like Rust', () {
      expect(
        isIosChannelSecurityFailure(
          failureReason: ' KEY_MISMATCH ',
          text: 'Key overuse (2FA)',
        ),
        isFalse,
        reason: 'the raw failure_reason must not be trimmed or lowercased',
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: 'key_mismatch',
          text: 'Key overuse (2FA)',
        ),
        isTrue,
      );
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: ' KEY_MISMATCH ',
          type: 'relay-hint',
          title: 'Relay hint',
          text: 'Key overuse (2FA)',
          reportedHasRetry: false,
        ),
        isFalse,
        reason: 'the raw failure_reason must not be trimmed or lowercased',
      );
      expect(
        isIosMsgBoxSecurityFailure(
          failureReason: 'key_mismatch',
          type: 'relay-hint',
          title: 'Relay hint',
          text: 'Key overuse (2FA)',
          reportedHasRetry: false,
        ),
        isTrue,
      );
      expect(
        classifyIosChannelFailure(' KEY_MISMATCH '),
        IosChannelFailureReason.keyMismatch,
        reason: 'the general failure classifier keeps normalizing',
      );
    });

    test('security failure wins over reported hasRetry and offline heuristic',
        () {
      var offlineHeuristicCalled = false;
      final hasRetry = resolveIosMsgBoxHasRetry(
        failureReason: 'key_mismatch',
        type: 'error',
        title: 'Connection Error',
        text:
            'WebRTC peer identity could not be verified (refusing unbound channel)',
        reportedHasRetry: true,
        shouldAutoRetryOnOffline: (_, __, ___) {
          offlineHeuristicCalled = true;
          return true;
        },
      );
      expect(hasRetry, isFalse);
      expect(offlineHeuristicCalled, isFalse);
    });

    test('legacy incomplete key exchange keeps its normal retry decision', () {
      final hasRetry = resolveIosMsgBoxHasRetry(
        failureReason: 'rendezvous_failed',
        type: 'error',
        title: 'Connection Error',
        text: 'the rendezvous server did not complete the key exchange',
        reportedHasRetry: false,
        shouldAutoRetryOnOffline: (_, __, ___) => true,
      );
      expect(hasRetry, isTrue);
    });

    test(
        'WebSocket closing handshake keeps retry without bypassing key mismatch',
        () {
      const text =
          'WebSocket protocol error: connection reset without closing handshake';
      expect(
        isIosChannelSecurityFailure(failureReason: null, text: text),
        isFalse,
      );
      expect(
        resolveIosMsgBoxHasRetry(
          failureReason: 'unknown',
          type: 'error',
          title: 'Connection Error',
          text: text,
          reportedHasRetry: true,
          shouldAutoRetryOnOffline: (_, __, ___) => false,
        ),
        isTrue,
      );
      expect(
        isIosChannelSecurityFailure(
          failureReason: 'key_mismatch',
          text: text,
        ),
        isTrue,
        reason: 'the structured terminal reason still wins',
      );

      const mixed =
          'WebSocket protocol error: connection reset without closing handshake; '
          'WebRTC DTLS fingerprint unavailable';
      expect(
        isIosChannelSecurityFailure(failureReason: null, text: mixed),
        isTrue,
        reason: 'the reset phrase must not hide the remaining security error',
      );
      expect(
        resolveIosMsgBoxHasRetry(
          failureReason: 'unknown',
          type: 'error',
          title: 'Connection Error',
          text: mixed,
          reportedHasRetry: true,
          shouldAutoRetryOnOffline: (_, __, ___) => false,
        ),
        isFalse,
      );

      const legacyMixed =
          'WebSocket protocol error: connection reset without closing handshake; '
          'did not complete the key exchange; '
          'WebRTC DTLS fingerprint unavailable';
      expect(
        isIosChannelSecurityFailure(failureReason: null, text: legacyMixed),
        isTrue,
        reason:
            'the legacy phrase must not hide the remaining security error',
      );
      expect(
        resolveIosMsgBoxHasRetry(
          failureReason: 'unknown',
          type: 'error',
          title: 'Connection Error',
          text: legacyMixed,
          reportedHasRetry: true,
          shouldAutoRetryOnOffline: (_, __, ___) => false,
        ),
        isFalse,
      );
    });

    test('explicit network and offline failures allow fallback', () {
      const codes = [
        'dial_timeout',
        'unreachable',
        'refused',
        'offline',
        'rendezvous_failed',
        'connect_timeout',
      ];
      for (final code in codes) {
        final reason = classifyIosChannelFailure(code);
        expect(reason, isNot(IosChannelFailureReason.unknown), reason: code);
        expect(iosChannelFailureAllowsFallback(reason), isTrue, reason: code);
      }
    });

    test('terminal failures never allow fallback', () {
      const codes = [
        'auth_required',
        'password_wrong',
        'two_factor_required',
        'permission_denied',
        'key_mismatch',
        'insecure_rejected',
        'user_cancelled',
        'connected',
      ];
      for (final code in codes) {
        final reason = classifyIosChannelFailure(code);
        expect(reason, isNot(IosChannelFailureReason.unknown), reason: code);
        expect(iosChannelFailureAllowsFallback(reason), isFalse, reason: code);
      }
    });

    test('missing, empty and unknown reasons terminate', () {
      for (final raw in [null, '', '   ', 'expired_round', 'whatever']) {
        final reason = classifyIosChannelFailure(raw);
        expect(reason, IosChannelFailureReason.unknown, reason: '$raw');
        expect(iosChannelFailureAllowsFallback(reason), isFalse);
      }
      expect(
        classifyIosChannelFailure(' OFFLINE '),
        IosChannelFailureReason.offline,
      );
    });
  });

  group('IosChannelFallbackPlan', () {
    test('starts at the first candidate and only dials one at a time', () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id', 'tailnet'],
        clock: () => t0,
      );
      expect(plan.start(now: t0), 'lan');
      expect(plan.currentCandidate, 'lan');
      expect(plan.currentRound, 1);
      expect(plan.isDialing, isTrue);
      expect(plan.attemptedCount, 1);
    });

    test('failure sets closingPrevious; next candidate only after close', () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id', 'tailnet'],
        clock: () => t0,
      );
      plan.start(now: t0);
      final decision = plan.onFailure(
        round: 1,
        reason: 'offline',
        now: t0.add(const Duration(seconds: 1)),
      );
      expect(decision.shouldClosePrevious, isTrue);
      expect(decision.nextCandidate, 'id');
      expect(plan.isClosingPrevious, isTrue);
      // The previous session is still the current one until it reports done.
      expect(plan.currentCandidate, 'lan');
      expect(plan.pendingCandidate, 'id');

      final next = plan.completeClose(
        now: t0.add(const Duration(seconds: 2)),
      );
      expect(next, 'id');
      expect(plan.isDialing, isTrue);
      expect(plan.currentCandidate, 'id');
      expect(plan.currentRound, 1);
      expect(plan.attemptedCount, 2);
      // A second completeClose call cannot re-dial the same candidate.
      expect(
          plan.completeClose(now: t0.add(const Duration(seconds: 3))), isNull);
    });

    test('each candidate is attempted at most once until the plan is exhausted',
        () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id', 'tailnet'],
        clock: () => t0,
      );
      final opened = <String>[];
      opened.add(plan.start(now: t0)!);
      for (var i = 0; i < 5; i++) {
        final decision = plan.onFailure(
          round: 1,
          reason: 'refused',
          now: t0.add(Duration(seconds: 1 + i)),
        );
        if (!decision.shouldClosePrevious) {
          expect(decision.phase, IosChannelFallbackPhase.exhausted);
          break;
        }
        final next = plan.completeClose(now: t0.add(Duration(seconds: 1 + i)));
        if (next == null) break;
        opened.add(next);
      }
      expect(opened, ['lan', 'id', 'tailnet']);
      expect(plan.attemptedCount, 3);
      expect(plan.phase, IosChannelFallbackPhase.exhausted);
      expect(
        plan
            .onFailure(round: 1, reason: 'offline', now: t0)
            .shouldClosePrevious,
        isFalse,
      );
    });

    test('total budget exhaustion terminates before the next candidate', () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        totalBudget: const Duration(seconds: 30),
        clock: () => t0,
      );
      plan.start(now: t0);
      final decision = plan.onFailure(
        round: 1,
        reason: 'connect_timeout',
        now: t0.add(const Duration(seconds: 30)),
      );
      expect(decision.shouldClosePrevious, isFalse);
      expect(decision.phase, IosChannelFallbackPhase.exhausted);
      expect(plan.completeClose(now: t0), isNull);

      // Budget can also expire while the old session is closing.
      final plan2 = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        totalBudget: const Duration(seconds: 30),
        clock: () => t0,
      );
      plan2.start(now: t0);
      final d = plan2.onFailure(
        round: 1,
        reason: 'dial_timeout',
        now: t0.add(const Duration(seconds: 29)),
      );
      expect(d.shouldClosePrevious, isTrue);
      expect(
        plan2.completeClose(now: t0.add(const Duration(seconds: 31))),
        isNull,
      );
      expect(plan2.phase, IosChannelFallbackPhase.exhausted);
    });

    test('user cancel stops the plan and duplicate events do nothing', () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        clock: () => t0,
      );
      plan.start(now: t0);
      plan.cancel();
      final decision = plan.onFailure(
        round: 1,
        reason: 'offline',
        now: t0,
      );
      expect(decision.shouldClosePrevious, isFalse);
      expect(plan.completeClose(now: t0), isNull);
      expect(plan.phase, IosChannelFallbackPhase.stopped);
    });

    test('auth failure terminates immediately without offering a fallback', () {
      for (final reason in [
        'auth_required',
        'password_wrong',
        'two_factor_required',
        'permission_denied',
        'key_mismatch',
        'insecure_rejected',
        'user_cancelled',
        'connected',
        'unknown',
      ]) {
        final plan = IosChannelFallbackPlan<String>(
          candidates: const ['lan', 'id', 'tailnet'],
          clock: () => t0,
        );
        plan.start(now: t0);
        final decision = plan.onFailure(round: 1, reason: reason, now: t0);
        expect(decision.shouldClosePrevious, isFalse, reason: reason);
        expect(decision.phase, IosChannelFallbackPhase.stopped, reason: reason);
        expect(plan.completeClose(now: t0), isNull, reason: reason);
      }
    });

    test('missing round and stale round terminate the plan', () {
      final missingRound = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        clock: () => t0,
      );
      missingRound.start(now: t0);
      final missing = missingRound.onFailure(
        round: null,
        reason: 'offline',
        now: t0,
      );
      expect(missing.shouldClosePrevious, isFalse);
      expect(missingRound.phase, IosChannelFallbackPhase.stopped);
      expect(missingRound.completeClose(now: t0), isNull);

      final staleRound = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        initialRound: 2,
        clock: () => t0,
      );
      staleRound.start(now: t0);
      final stale = staleRound.onFailure(
        round: 1,
        reason: 'offline',
        now: t0,
      );
      expect(stale.stale, isTrue);
      expect(stale.shouldClosePrevious, isFalse);
      expect(staleRound.phase, IosChannelFallbackPhase.stopped);
      expect(staleRound.completeClose(now: t0), isNull);
    });

    test('duplicate failure while closing does not enqueue another attempt',
        () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id', 'tailnet'],
        clock: () => t0,
      );
      plan.start(now: t0);
      final first = plan.onFailure(round: 1, reason: 'offline', now: t0);
      expect(first.nextCandidate, 'id');
      final second = plan.onFailure(round: 1, reason: 'offline', now: t0);
      expect(second.shouldClosePrevious, isFalse);
      expect(plan.completeClose(now: t0), 'id');
      expect(plan.currentCandidate, 'id');
      expect(plan.attemptedCount, 2);
    });

    test('manual next requires explicit request and ignores repeated clicks',
        () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id', 'tailnet'],
        autoFallback: false,
        clock: () => t0,
      );
      plan.start(now: t0);
      final decision = plan.onFailure(round: 1, reason: 'unreachable', now: t0);
      expect(decision.shouldClosePrevious, isFalse);
      expect(decision.phase, IosChannelFallbackPhase.awaitingManual);
      expect(decision.nextCandidate, 'id');
      expect(plan.completeClose(now: t0), isNull);

      expect(plan.requestManualNext(now: t0), isTrue);
      expect(plan.requestManualNext(now: t0), isFalse);
      expect(plan.requestManualNext(now: t0), isFalse);
      expect(plan.isClosingPrevious, isTrue);
      expect(plan.completeClose(now: t0), 'id');
      expect(plan.requestManualNext(now: t0), isFalse);
      expect(plan.currentCandidate, 'id');
    });

    test('connected ends the plan and never advances', () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        clock: () => t0,
      );
      plan.start(now: t0);
      plan.onConnected();
      expect(plan.phase, IosChannelFallbackPhase.connected);
      expect(
        plan
            .onFailure(round: 1, reason: 'offline', now: t0)
            .shouldClosePrevious,
        isFalse,
      );
      expect(plan.completeClose(now: t0), isNull);
    });
  });

  group('single-session sequencing', () {
    test('never overlaps sessions: next opens only after old done settles',
        () async {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id', 'tailnet'],
        clock: () => t0,
      );
      final harness = _SequentialHarness(plan, t0);
      harness.start();
      expect(harness.opened, ['lan']);
      expect(harness.active, 1);
      expect(harness.maxActive, 1);

      final closeFuture = harness.failAndAdvance(1, 'offline');
      // Old session is closing; the next candidate must not be dialed yet.
      expect(harness.active, 1);
      expect(harness.opened, ['lan']);
      expect(harness.closedSessions, 0);
      harness.completeClose();
      await closeFuture;
      expect(harness.closedSessions, 1);
      expect(harness.opened, ['lan', 'id']);
      expect(harness.active, 1);
      expect(harness.maxActive, 1);

      final second = harness.failAndAdvance(1, 'connect_timeout');
      harness.completeClose();
      await second;
      expect(harness.opened, ['lan', 'id', 'tailnet']);
      expect(harness.active, 1);
      expect(harness.maxActive, 1);
      expect(harness.closedSessions, 2);
    });

    test('authentication failure stops without closing or opening a session',
        () async {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        clock: () => t0,
      );
      final harness = _SequentialHarness(plan, t0);
      harness.start();
      final result = plan.onFailure(
        round: 1,
        reason: 'password_wrong',
        now: t0,
      );
      expect(result.shouldClosePrevious, isFalse);
      expect(harness.opened, ['lan']);
      expect(harness.active, 1);
      expect(plan.completeClose(now: t0), isNull);
    });

    test('retryable failures wait for close before advancing through plan', () {
      for (final reason in [
        'rendezvous_failed',
        'refused',
        'dial_timeout',
        'connect_timeout',
      ]) {
        final plan = IosChannelFallbackPlan<String>(
          candidates: const ['lan', 'id'],
          clock: () => t0,
        );
        expect(plan.start(now: t0), 'lan');
        final decision = plan.onFailure(round: 1, reason: reason, now: t0);
        expect(decision.shouldClosePrevious, isTrue, reason: reason);
        expect(decision.phase, IosChannelFallbackPhase.closingPrevious,
            reason: reason);
        expect(plan.currentCandidate, 'lan', reason: reason);
        expect(decision.nextCandidate, 'id', reason: reason);
        expect(plan.completeClose(now: t0), 'id', reason: reason);
        expect(plan.currentCandidate, 'id', reason: reason);
      }
    });

    test('exhausted plan reports the last failure reason', () {
      final plan = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        clock: () => t0,
      );
      plan.start(now: t0);
      final first = plan.onFailure(
        round: 1,
        reason: 'rendezvous_failed',
        now: t0,
      );
      expect(first.reason, IosChannelFailureReason.rendezvousFailed);
      expect(first.shouldClosePrevious, isTrue);
      expect(plan.completeClose(now: t0), 'id');
      final last = plan.onFailure(round: 1, reason: 'refused', now: t0);
      expect(last.shouldClosePrevious, isFalse);
      expect(last.phase, IosChannelFallbackPhase.exhausted);
      expect(last.reason, IosChannelFailureReason.refused);
      expect(plan.lastReason, IosChannelFailureReason.refused);
      expect(plan.completeClose(now: t0), isNull);
    });

    test('manual single-candidate plan and key_mismatch never fall back', () {
      final manual = IosChannelFallbackPlan<String>(
        candidates: const ['lan'],
        autoFallback: false,
        clock: () => t0,
      );
      manual.start(now: t0);
      final manualDecision = manual.onFailure(
        round: 1,
        reason: 'rendezvous_failed',
        now: t0,
      );
      expect(manualDecision.shouldClosePrevious, isFalse);
      expect(manualDecision.phase, IosChannelFallbackPhase.exhausted);
      expect(manual.completeClose(now: t0), isNull);
      expect(manual.requestManualNext(now: t0), isFalse);

      final security = IosChannelFallbackPlan<String>(
        candidates: const ['lan', 'id'],
        clock: () => t0,
      );
      security.start(now: t0);
      final securityDecision = security.onFailure(
        round: 1,
        reason: 'key_mismatch',
        now: t0,
      );
      expect(securityDecision.shouldClosePrevious, isFalse);
      expect(securityDecision.phase, IosChannelFallbackPhase.stopped);
      expect(security.completeClose(now: t0), isNull);
      expect(security.requestManualNext(now: t0), isFalse);
    });
  });
}

/// Mirrors the coordinator's transition order: close the current session, wait
/// for its `done` future, and only then ask the plan for the next candidate.
class _SequentialHarness {
  _SequentialHarness(this.plan, this.now);

  final IosChannelFallbackPlan<String> plan;
  final DateTime now;
  final List<String> opened = [];
  int active = 0;
  int maxActive = 0;
  int closedSessions = 0;
  Completer<void>? _pendingClose;

  void start() {
    final first = plan.start(now: now);
    if (first != null) _open(first);
  }

  void _open(String candidate) {
    opened.add(candidate);
    active++;
    if (active > maxActive) maxActive = active;
  }

  Future<void> failAndAdvance(int round, String reason) async {
    final decision = plan.onFailure(round: round, reason: reason, now: now);
    if (!decision.shouldClosePrevious) return;
    _pendingClose = Completer<void>();
    await _pendingClose!.future;
    active--;
    closedSessions++;
    final next = plan.completeClose(now: now);
    if (next != null) _open(next);
  }

  void completeClose() {
    _pendingClose?.complete();
  }
}

class _PushedSession {
  _PushedSession({
    required this.token,
    required this.route,
    required this.remoteId,
    required this.password,
    required this.isSharedPassword,
    required this.sessionId,
    required this.generation,
  });

  final IosMobileSessionToken token;
  final Route<void> route;
  final String remoteId;
  final String? password;
  final bool isSharedPassword;
  final SessionID sessionId;
  final int generation;
}

class _IosFallbackCoordinatorHarness {
  _IosFallbackCoordinatorHarness(this.coordinator);

  final IosChannelFallbackCoordinator coordinator;
  final List<_PushedSession> pushed = [];
  final List<String> dismissed = [];
  int generation = 10;

  Future<void> install({
    bool pushRoutes = false,
  }) async {
    coordinator.resetForTest();
    coordinator.debugDismissManualDialog = dismissed.add;
    coordinator.debugPushSession = ({
      required navigator,
      required builder,
    }) async {
      final token = IosMobileSessionToken();
      token.attachPage();
      final page = builder(token) as RemotePage;
      final route = MaterialPageRoute<void>(builder: (_) => const SizedBox());
      if (pushRoutes) {
        unawaited(navigator.push<void>(route));
      }
      final pushedSession = _PushedSession(
        token: token,
        route: route,
        remoteId: page.id,
        password: page.password,
        isSharedPassword: page.isSharedPassword ?? false,
        sessionId: UuidValue(Uuid().v4()),
        generation: generation++,
      );
      pushed.add(pushedSession);
      return IosMobileSessionHandle(token: token, route: route);
    };
  }

  void startPage(_PushedSession session) {
    registerIosMobileSessionToken(
      session.token,
      session.sessionId,
      sessionGeneration: session.generation,
    );
    coordinator.onPageStarted(
      token: session.token,
      sessionId: session.sessionId,
      sessionGeneration: session.generation,
    );
  }

  IosChannelFallbackEventAction fail(
    _PushedSession session, {
    required Object? reason,
    Object? round,
  }) {
    return coordinator.onMsgBoxEvent(
      sessionId: session.sessionId,
      generation: session.generation,
      round: round ?? coordinator.currentRound,
      failureReason: reason,
      type: 'error',
      title: 'Connection Error',
    );
  }
}

HostChannel _testChannel(String peerId, String label) => HostChannel(
      peerId: peerId,
      label: label,
      isDirectAddress: false,
    );

HostConnectionCandidate _testCandidate(
  String peerId, {
  HostChannelKind kind = HostChannelKind.lan,
}) {
  final channel =
      _testChannel(peerId, kind == HostChannelKind.id ? 'ID' : 'LAN');
  return HostConnectionCandidate(
    channel: channel,
    kind: kind,
    connectId: hostChannelConnectId(peerId),
    priority: kind == HostChannelKind.id ? 4 : 0,
    ipv6Preferred: false,
  );
}

HostConnectionPlan _testPlan(
  List<HostConnectionCandidate> candidates, {
  bool autoFallback = true,
}) =>
    HostConnectionPlan(
      groupId: 'host:test',
      candidates: candidates,
      bindingConfirmed: true,
      autoFallback: autoFallback,
    );

Future<NavigatorState> _pumpTestNavigator(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
  return tester.state<NavigatorState>(find.byType(Navigator).first);
}

void _coordTest(
    String description, Future<void> Function(WidgetTester tester) body) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      IosChannelFallbackCoordinator.instance.resetForTest();
    }
  });
}

void _coordinatorTests() {
  final coordinator = IosChannelFallbackCoordinator.instance;

  _coordTest(
      'token.done waits for session_io_closed before dialing the next candidate',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    final plan = _testPlan([
      _testCandidate('192.168.1.20'),
      _testCandidate('1335010209', kind: HostChannelKind.id),
    ]);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: plan,
      resolveCredentials: (rawPeerId) => IosConnectionCredentials(
        password: rawPeerId == '192.168.1.20' ? 'pw-lan' : 'pw-id',
        isSharedPassword: true,
      ),
    );
    expect(harness.pushed, hasLength(1));
    expect(harness.pushed.first.password, 'pw-lan');
    final first = harness.pushed.first;
    harness.startPage(first);

    expect(
      harness.fail(first, reason: 'offline'),
      IosChannelFallbackEventAction.consume,
    );
    first.token.settleFromPage();
    await tester.pump();
    expect(harness.pushed, hasLength(1),
        reason: 'the next candidate must not dial before old I/O exits');

    notifyIosMobileSessionIoClosed(first.sessionId,
        sessionGeneration: first.generation);
    await tester.pump();
    expect(harness.pushed, hasLength(2));
    expect(harness.pushed[1].remoteId, '1335010209');
    expect(harness.pushed[1].password, 'pw-id',
        reason: 'each candidate must resolve its own credentials');
    expect(harness.pushed[1].isSharedPassword, isTrue);
  });

  _coordTest(
      'current-round rendezvous, refused and direct timeout wait for I/O close before the next channel',
      (tester) async {
    for (final reason in [
      'rendezvous_failed',
      'refused',
      'dial_timeout',
      'connect_timeout',
    ]) {
      final harness = _IosFallbackCoordinatorHarness(coordinator);
      await harness.install();
      final navigator = await _pumpTestNavigator(tester);
      await coordinator.begin(
        navigator: navigator,
        hostPlan: _testPlan([
          _testCandidate('192.168.1.20'),
          _testCandidate('1335010209', kind: HostChannelKind.id),
        ]),
      );
      expect(harness.pushed, hasLength(1), reason: reason);
      final first = harness.pushed.single;
      harness.startPage(first);

      expect(
        harness.fail(first, reason: reason),
        IosChannelFallbackEventAction.consume,
        reason: reason,
      );
      first.token.settleFromPage();
      await tester.pump();
      expect(harness.pushed, hasLength(1),
          reason: '$reason must wait for old session I/O exit');

      notifyIosMobileSessionIoClosed(first.sessionId,
          sessionGeneration: first.generation);
      await tester.pump();
      expect(harness.pushed, hasLength(2), reason: reason);
      expect(harness.pushed[1].remoteId, '1335010209', reason: reason);
    }
  });

  _coordTest('key_mismatch never advances to the next channel', (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    final first = harness.pushed.single;
    harness.startPage(first);
    expect(harness.fail(first, reason: 'key_mismatch'),
        IosChannelFallbackEventAction.ignore);
    first.token.settleFromPage();
    notifyIosMobileSessionIoClosed(first.sessionId,
        sessionGeneration: first.generation);
    await tester.pump();
    expect(harness.pushed, hasLength(1));
    expect(coordinator.isActive, isFalse);
  });

  _coordTest('a thrown session close aborts the plan instead of switching',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    final first = harness.pushed.first;
    harness.startPage(first);
    harness.fail(first, reason: 'offline');
    notifyIosMobileSessionCloseFailed(first.sessionId,
        sessionGeneration: first.generation);
    first.token.settleFromPage();
    await tester.pump();
    expect(first.token.closeFailed, isTrue);
    expect(harness.pushed, hasLength(1));
    expect(coordinator.isActive, isFalse);
    expect(coordinator.currentPlanId, isNull);
  });

  _coordTest('two consecutive begin() calls do not cross credentials',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    final firstBegin = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([_testCandidate('192.168.1.20')]),
      resolveCredentials: (_) => const IosConnectionCredentials(
          password: 'first-plan', isSharedPassword: true),
    );
    final secondBegin = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([_testCandidate('10.0.0.5')]),
      resolveCredentials: (_) => const IosConnectionCredentials(
          password: 'second-plan', isSharedPassword: true),
    );
    await firstBegin;
    await secondBegin;
    await tester.pump();
    expect(harness.pushed, hasLength(1));
    expect(harness.pushed.single.remoteId, '10.0.0.5');
    expect(harness.pushed.single.password, 'second-plan');
  });

  _coordTest('awaitingManual terminal event revokes the next-channel button',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ], autoFallback: false),
    );
    final first = harness.pushed.first;
    harness.startPage(first);
    expect(
      harness.fail(first, reason: 'offline'),
      IosChannelFallbackEventAction.showManualChoice,
    );
    final planId = coordinator.currentPlanId!;
    final generation = coordinator.currentSessionGeneration!;
    final round = coordinator.currentRound!;

    expect(harness.fail(first, reason: 'password_wrong'),
        IosChannelFallbackEventAction.ignore);
    expect(
        harness.dismissed, contains('${first.sessionId}-ios-channel-fallback'));
    expect(
      await coordinator.tryNextChannelNow(
        planId: planId,
        sessionGeneration: generation,
        round: round,
      ),
      isFalse,
    );
    await tester.pump();
    expect(harness.pushed, hasLength(1));
    expect(coordinator.isActive, isFalse);
  });

  _coordTest('awaitingManual stale tap is ignored for matching plan only',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ], autoFallback: false),
    );
    final first = harness.pushed.first;
    harness.startPage(first);
    harness.fail(first, reason: 'offline');
    final planId = coordinator.currentPlanId!;
    final generation = coordinator.currentSessionGeneration!;
    final round = coordinator.currentRound!;

    expect(
      await coordinator.tryNextChannelNow(
        planId: planId,
        sessionGeneration: generation + 1,
        round: round,
      ),
      isFalse,
    );
    expect(
      await coordinator.tryNextChannelNow(
        planId: planId,
        sessionGeneration: generation,
        round: round + 1,
      ),
      isFalse,
    );
    expect(
      await coordinator.tryNextChannelNow(
        planId: planId + 99,
        sessionGeneration: generation,
        round: round,
      ),
      isFalse,
    );
    expect(harness.pushed, hasLength(1));
  });

  _coordTest('30s budget expiry cancels the active dial and removes the route',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install(pushRoutes: true);
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    await tester.pump();
    final first = harness.pushed.first;
    expect(first.route.isActive, isTrue);
    await tester.pump(const Duration(seconds: 31));
    expect(first.route.isActive, isFalse);
    expect(coordinator.isActive, isFalse);
    expect(harness.pushed, hasLength(1));
  });

  _coordTest('30s budget expiry closes the manual choice dialog',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ], autoFallback: false),
    );
    final first = harness.pushed.first;
    harness.startPage(first);
    harness.fail(first, reason: 'offline');
    expect(coordinator.isActive, isTrue);
    await tester.pump(const Duration(seconds: 31));
    expect(
        harness.dismissed, contains('${first.sessionId}-ios-channel-fallback'));
    expect(coordinator.isActive, isFalse);
    expect(harness.pushed, hasLength(1));
  });

  _coordTest('same-round peer_info success ends the plan without hostname',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    final first = harness.pushed.first;
    harness.startPage(first);
    expect(
      coordinator.onPeerInfoSuccess(
        sessionId: first.sessionId,
        round: 1,
        direct: true,
        streamType: 'IPv6',
        sessionGeneration: first.generation,
      ),
      isTrue,
    );
    expect(coordinator.isActive, isFalse);
    expect(coordinator.currentPlanId, isNull);
  });

  _coordTest('stale peer_info round cannot end a newer round plan',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    final first = harness.pushed.first;
    harness.startPage(first);
    expect(
      coordinator.onPeerInfoSuccess(
        sessionId: first.sessionId,
        round: 2,
        direct: true,
        streamType: 'IPv6',
        sessionGeneration: first.generation,
      ),
      isFalse,
    );
    expect(coordinator.isActive, isTrue);
  });

  _coordTest('replacement plan waits for the in-flight close of the old plan',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    final first = harness.pushed.single;
    harness.startPage(first);
    harness.fail(first, reason: 'offline');
    first.token.settleFromPage();
    await tester.pump();
    expect(harness.pushed, hasLength(1));

    // Replace the plan while the old Rust session close is still awaiting
    // its I/O exit confirmation.
    final replacement = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('10.0.0.5', kind: HostChannelKind.id),
      ]),
    );
    await tester.pump();
    expect(harness.pushed, hasLength(1),
        reason: 'ownership change must not drop the in-flight close gate');

    notifyIosMobileSessionIoClosed(first.sessionId,
        sessionGeneration: first.generation);
    await replacement;
    await tester.pump();
    expect(harness.pushed, hasLength(2));
    expect(harness.pushed[1].remoteId, '10.0.0.5');
  });

  _coordTest(
      'replacement plan retries a failed close and waits for I/O confirmation',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    final first = harness.pushed.single;
    harness.startPage(first);
    harness.fail(first, reason: 'offline');
    first.token.settleFromPage();
    await tester.pump();
    coordinator.debugCloseSession = (_) async {
      throw StateError('close retry failed');
    };

    final replacement = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('10.0.0.5', kind: HostChannelKind.id),
      ]),
    );
    await tester.pump();
    notifyIosMobileSessionCloseFailed(first.sessionId,
        sessionGeneration: first.generation);
    await replacement;
    await tester.pump();
    expect(harness.pushed, hasLength(1),
        reason: 'a failed retry must keep the next connection blocked');
    expect(coordinator.isActive, isFalse);
    expect(first.token.isSettled, isFalse);

    coordinator.debugCloseSession = (_) async {};
    final retried = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('10.0.0.5', kind: HostChannelKind.id),
      ]),
    );
    await tester.pump();
    expect(harness.pushed, hasLength(1),
        reason:
            'a successful close retry still waits for the original I/O exit');
    expect(first.token.isSettled, isFalse);

    notifyIosMobileSessionIoClosed(first.sessionId,
        sessionGeneration: first.generation);
    await retried;
    await tester.pump();
    expect(first.token.isSettled, isTrue);
    expect(harness.pushed, hasLength(2));
    expect(harness.pushed[1].remoteId, '10.0.0.5');
  });

  _coordTest(
      'duplicate retryable event while awaiting manual does not reopen dialog',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ], autoFallback: false),
    );
    final first = harness.pushed.single;
    harness.startPage(first);
    expect(
      harness.fail(first, reason: 'offline'),
      IosChannelFallbackEventAction.showManualChoice,
    );
    expect(
      harness.fail(first, reason: 'connect_timeout'),
      IosChannelFallbackEventAction.consume,
      reason:
          'a repeated retryable event must be ignored, not show a second dialog',
    );
    expect(coordinator.isActive, isTrue);
    expect(coordinator.pendingNextCandidate?.channel.peerId, '1335010209');
  });

  _coordTest('manual choice buttons share the plan/generation/round check',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ], autoFallback: false),
    );
    final first = harness.pushed.single;
    harness.startPage(first);
    harness.fail(first, reason: 'offline');
    final planId = coordinator.currentPlanId!;
    final generation = coordinator.currentSessionGeneration!;
    final round = coordinator.currentRound!;
    expect(
      coordinator.manualChoiceIsCurrent(
        planId: planId,
        sessionGeneration: generation,
        round: round,
      ),
      isTrue,
    );
    for (final stale in [
      (planId + 1, generation, round),
      (planId, generation + 1, round),
      (planId, generation, round + 1),
    ]) {
      expect(
        coordinator.manualChoiceIsCurrent(
          planId: stale.$1,
          sessionGeneration: stale.$2,
          round: stale.$3,
        ),
        isFalse,
      );
    }
    expect(
      await coordinator.tryNextChannelNow(
        planId: planId,
        sessionGeneration: generation,
        round: round,
      ),
      isTrue,
    );
    expect(
      coordinator.manualChoiceIsCurrent(
        planId: planId,
        sessionGeneration: generation,
        round: round,
      ),
      isFalse,
      reason: 'after try-next, the close/cancel callback is stale too',
    );
  });

  _coordTest(
      'peer_info validation ends the plan synchronously before option loading',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install();
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('192.168.1.20'),
        _testCandidate('1335010209', kind: HostChannelKind.id),
      ]),
    );
    final first = harness.pushed.single;
    harness.startPage(first);
    expect(
      acceptIosPeerInfoForFallback(
        sessionId: first.sessionId,
        sessionGeneration: first.generation,
        eventRound: 2,
        rustConnectionRound: 1,
        awaitingRustReady: false,
      ),
      isFalse,
    );
    expect(coordinator.isActive, isTrue);
    // No await: the same synchronous entry used by handlePeerInfo before
    // sessionGetOption must end the plan immediately.
    expect(
      acceptIosPeerInfoForFallback(
        sessionId: first.sessionId,
        sessionGeneration: first.generation,
        eventRound: 1,
        rustConnectionRound: 1,
        awaitingRustReady: false,
        direct: true,
        streamType: 'IPv6',
      ),
      isTrue,
    );
    expect(coordinator.isActive, isFalse);
    expect(coordinator.currentPlanId, isNull);
  });

  _coordTest(
      'replacement plan closes an active old route before waiting for its exit',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install(pushRoutes: true);
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([_testCandidate('192.168.1.20')]),
    );
    await tester.pump();
    final first = harness.pushed.single;
    harness.startPage(first);
    expect(first.route.isActive, isTrue);

    final replacement = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('10.0.0.5', kind: HostChannelKind.id),
      ]),
    );
    await tester.pump();
    expect(
      first.route.isActive,
      isFalse,
      reason:
          'the old route must be removed before waiting on its session gate',
    );
    expect(harness.pushed, hasLength(1),
        reason: 'the old session has not confirmed its I/O exit yet');

    first.token.settleFromPage();
    notifyIosMobileSessionIoClosed(first.sessionId,
        sessionGeneration: first.generation);
    await replacement;
    await tester.pump();
    expect(harness.pushed, hasLength(2));
    expect(harness.pushed[1].remoteId, '10.0.0.5');
  });

  _coordTest(
      'replacement plan retains handles on failed close and retries the close',
      (tester) async {
    final harness = _IosFallbackCoordinatorHarness(coordinator);
    await harness.install(pushRoutes: true);
    final navigator = await _pumpTestNavigator(tester);
    await coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([_testCandidate('192.168.1.20')]),
    );
    await tester.pump();
    final first = harness.pushed.single;
    harness.startPage(first);
    var closeAttempts = 0;
    coordinator.debugCloseSession = (_) async {
      closeAttempts++;
      throw StateError('close failed');
    };

    final replacement = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('10.0.0.5', kind: HostChannelKind.id),
      ]),
    );
    await tester.pump();
    expect(first.route.isActive, isFalse);
    first.token.settleFromPage();
    notifyIosMobileSessionCloseFailed(first.sessionId,
        sessionGeneration: first.generation);
    await replacement;
    await tester.pump();
    expect(closeAttempts, 1);
    expect(first.token.closeFailed, isTrue);
    expect(first.token.isSettled, isFalse);
    expect(harness.pushed, hasLength(1),
        reason: 'a failed close must keep the old session gate closed');
    expect(coordinator.isActive, isFalse);

    coordinator.debugCloseSession = (_) async {
      closeAttempts++;
    };
    final retried = coordinator.begin(
      navigator: navigator,
      hostPlan: _testPlan([
        _testCandidate('10.0.0.5', kind: HostChannelKind.id),
      ]),
    );
    await tester.pump();
    expect(
      closeAttempts,
      2,
      reason: 'retry must still hold the old session handles to close it again',
    );
    expect(harness.pushed, hasLength(1),
        reason:
            'a successful close retry still waits for the original I/O exit');
    expect(first.token.isSettled, isFalse);

    notifyIosMobileSessionIoClosed(first.sessionId,
        sessionGeneration: first.generation);
    await retried;
    await tester.pump();
    expect(first.token.isSettled, isTrue);
    expect(harness.pushed, hasLength(2));
    expect(harness.pushed[1].remoteId, '10.0.0.5');
  });
}
