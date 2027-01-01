/// Pure single-session channel fallback state machine for confirmed iOS host
/// groups. It has no Flutter or plugin dependencies so it can be unit tested
/// without a platform binding.
enum IosChannelFailureReason {
  dialTimeout,
  unreachable,
  refused,
  offline,
  rendezvousFailed,
  connectTimeout,
  authRequired,
  passwordWrong,
  twoFactorRequired,
  permissionDenied,
  keyMismatch,
  insecureRejected,
  userCancelled,
  connected,
  unknown,
}

const Map<String, IosChannelFailureReason> _failureReasonByCode = {
  'dial_timeout': IosChannelFailureReason.dialTimeout,
  'unreachable': IosChannelFailureReason.unreachable,
  'refused': IosChannelFailureReason.refused,
  'offline': IosChannelFailureReason.offline,
  'rendezvous_failed': IosChannelFailureReason.rendezvousFailed,
  'connect_timeout': IosChannelFailureReason.connectTimeout,
  'auth_required': IosChannelFailureReason.authRequired,
  'password_wrong': IosChannelFailureReason.passwordWrong,
  'two_factor_required': IosChannelFailureReason.twoFactorRequired,
  'permission_denied': IosChannelFailureReason.permissionDenied,
  'key_mismatch': IosChannelFailureReason.keyMismatch,
  'insecure_rejected': IosChannelFailureReason.insecureRejected,
  'user_cancelled': IosChannelFailureReason.userCancelled,
  'connected': IosChannelFailureReason.connected,
};

IosChannelFailureReason classifyIosChannelFailure(Object? raw) {
  if (raw == null) return IosChannelFailureReason.unknown;
  final code = raw.toString().trim().toLowerCase();
  return _failureReasonByCode[code] ?? IosChannelFailureReason.unknown;
}

bool iosChannelFailureAllowsFallback(IosChannelFailureReason reason) {
  switch (reason) {
    case IosChannelFailureReason.dialTimeout:
    case IosChannelFailureReason.unreachable:
    case IosChannelFailureReason.refused:
    case IosChannelFailureReason.offline:
    case IosChannelFailureReason.rendezvousFailed:
    case IosChannelFailureReason.connectTimeout:
      return true;
    case IosChannelFailureReason.authRequired:
    case IosChannelFailureReason.passwordWrong:
    case IosChannelFailureReason.twoFactorRequired:
    case IosChannelFailureReason.permissionDenied:
    case IosChannelFailureReason.keyMismatch:
    case IosChannelFailureReason.insecureRejected:
    case IosChannelFailureReason.userCancelled:
    case IosChannelFailureReason.connected:
    case IosChannelFailureReason.unknown:
      return false;
  }
}

const List<String> _iosSecurityVerificationMarkers = [
  'mismatch',
  'mitm',
  'signature',
  'handshake',
  'key exchange',
  'key_exchange',
  'verif',
  'dtls fingerprint unavailable',
  'invalid public key',
  'invalid key',
  'wrong their public',
];

const List<String> _iosKeyMismatchAuthMarkers = [
  '2fa',
  'two-factor',
  'two factor',
  'verification code',
  'password mismatch',
];

const List<String> _iosKeyMismatchMarkers = [
  'mismatch',
  'mitm',
  'signature',
  'handshake',
  'key exchange',
  'key_exchange',
  'verif',
  'dtls fingerprint unavailable',
  'key overuse',
  'invalid public key',
  'invalid key',
  'wrong their public length',
];

const String _iosWebSocketClosingHandshakeError =
    'connection reset without closing handshake';
const String _iosLegacyIncompleteKeyExchange =
    'did not complete the key exchange';

String _stripIosWebSocketResetWithoutClosingHandshake(String lower) =>
    lower.replaceAll(_iosWebSocketClosingHandshakeError, '');

String _stripIosNonSecurityTransportPhrases(String lower) =>
    _stripIosWebSocketResetWithoutClosingHandshake(lower)
        .replaceAll(_iosLegacyIncompleteKeyExchange, '');

String _toAsciiLowerCase(String input) {
  final buffer = StringBuffer();
  for (final unit in input.codeUnits) {
    buffer.writeCharCode(unit >= 0x41 && unit <= 0x5A ? unit + 0x20 : unit);
  }
  return buffer.toString();
}

bool _isIosSecurityVerificationError(String err) {
  final lower =
      _stripIosNonSecurityTransportPhrases(_toAsciiLowerCase(err.trim()));
  return _iosSecurityVerificationMarkers.any(lower.contains);
}

bool _isIosKeyMismatchError(String err) {
  final lower =
      _stripIosNonSecurityTransportPhrases(_toAsciiLowerCase(err.trim()));
  if (_iosKeyMismatchAuthMarkers.any(lower.contains)) return false;
  return _iosKeyMismatchMarkers.any(lower.contains);
}

/// Mirrors the Rust `is_terminal_security_error` classifier: a failed security
/// verification or key-mismatch message is terminal for the attempt and must
/// never produce retry, relay-hint or automatic reconnect behavior. The legacy
/// incomplete key-exchange outcome is not a security failure and keeps its old
/// fallback. Auth challenges are excluded from the key-mismatch branch only.
bool isIosChannelSecurityFailure({
  required Object? failureReason,
  required Object? text,
}) {
  if (failureReason == 'key_mismatch') {
    return true;
  }
  final err = (text ?? '').toString();
  return _isIosSecurityVerificationError(err) || _isIosKeyMismatchError(err);
}

/// Message-box types whose failure can terminate or restart the iOS
/// connection attempt. Only these messages may use the text-based security
/// classifier; ordinary dialogs keep their dynamic error text.
bool isIosConnectionFailureOrReconnectControlMsgBox({
  required String type,
  required String title,
  required bool reportedHasRetry,
}) {
  return type == 'restarting' ||
      type == 'restarting-show' ||
      type == 'relay-hint' ||
      type == 'relay-hint2' ||
      (type == 'error' && title == 'Connection Error') ||
      reportedHasRetry;
}

/// Classifies an iOS message-box event as a terminal security failure.
/// A structured `key_mismatch` is always terminal; body keywords are only
/// consulted for connection-failure and reconnect-control messages.
bool isIosMsgBoxSecurityFailure({
  required Object? failureReason,
  required String type,
  required String title,
  required String text,
  required bool reportedHasRetry,
}) {
  if (failureReason == 'key_mismatch') {
    return true;
  }
  if (!isIosConnectionFailureOrReconnectControlMsgBox(
    type: type,
    title: title,
    reportedHasRetry: reportedHasRetry,
  )) {
    return false;
  }
  return isIosChannelSecurityFailure(
    failureReason: null,
    text: text,
  );
}

/// Resolves `hasRetry` for a message-box event with the same precedence as
/// Rust: a terminal security failure wins over both the producer flag and the
/// offline auto-retry heuristic.
bool resolveIosMsgBoxHasRetry({
  required Object? failureReason,
  required String type,
  required String title,
  required String text,
  required bool reportedHasRetry,
  required bool Function(String type, String title, String text)
      shouldAutoRetryOnOffline,
}) {
  if (isIosMsgBoxSecurityFailure(
    failureReason: failureReason,
    type: type,
    title: title,
    text: text,
    reportedHasRetry: reportedHasRetry,
  )) {
    return false;
  }
  return reportedHasRetry || shouldAutoRetryOnOffline(type, title, text);
}

enum IosChannelFallbackPhase {
  idle,
  dialing,
  awaitingManual,
  closingPrevious,
  connected,
  exhausted,
  stopped,
}

enum IosChannelFallbackTransition {
  none,
  closePrevious,
  stop,
}

class IosChannelFallbackDecision<T> {
  const IosChannelFallbackDecision({
    required this.transition,
    required this.phase,
    this.nextCandidate,
    this.reason,
    this.stale = false,
  });

  final IosChannelFallbackTransition transition;
  final IosChannelFallbackPhase phase;
  final T? nextCandidate;
  final IosChannelFailureReason? reason;
  final bool stale;

  bool get shouldClosePrevious =>
      transition == IosChannelFallbackTransition.closePrevious &&
      nextCandidate != null;

  bool get stopped =>
      phase == IosChannelFallbackPhase.stopped ||
      phase == IosChannelFallbackPhase.exhausted;
}

/// A plan walks its candidates strictly in order. Every candidate is attempted
/// at most once, and the next candidate may only be dialed after
/// [completeClose] is called, which the caller does once the previous session
/// token has settled. This keeps at most one real session dialing or running.
class IosChannelFallbackPlan<T> {
  IosChannelFallbackPlan({
    required List<T> candidates,
    this.totalBudget = const Duration(seconds: 30),
    this.autoFallback = true,
    this.initialRound = 1,
    DateTime Function()? clock,
  })  : candidates = List<T>.unmodifiable(candidates),
        _clock = clock ?? DateTime.now;

  final List<T> candidates;
  final Duration totalBudget;
  final bool autoFallback;
  final int initialRound;
  final DateTime Function() _clock;

  final Set<int> _attempted = <int>{};
  IosChannelFallbackPhase _phase = IosChannelFallbackPhase.idle;
  int _index = -1;
  int? _round;
  DateTime? _deadline;
  int? _pendingIndex;
  IosChannelFailureReason? _lastReason;

  IosChannelFallbackPhase get phase => _phase;
  int get currentIndex => _index;
  T? get currentCandidate =>
      _index >= 0 && _index < candidates.length ? candidates[_index] : null;
  int? get currentRound => _round;
  IosChannelFailureReason? get lastReason => _lastReason;
  bool get isDialing => _phase == IosChannelFallbackPhase.dialing;
  bool get isAwaitingManual => _phase == IosChannelFallbackPhase.awaitingManual;
  bool get isClosingPrevious =>
      _phase == IosChannelFallbackPhase.closingPrevious;
  bool get isFinished =>
      _phase == IosChannelFallbackPhase.connected ||
      _phase == IosChannelFallbackPhase.exhausted ||
      _phase == IosChannelFallbackPhase.stopped;
  int get attemptedCount => _attempted.length;

  T? get pendingCandidate {
    final index = _pendingIndex;
    if (index == null || index < 0 || index >= candidates.length) return null;
    return candidates[index];
  }

  Duration? remainingBudget({DateTime? now}) {
    final deadline = _deadline;
    if (deadline == null) return null;
    final remaining = deadline.difference(now ?? _clock());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  bool isCurrentRound(int? round) =>
      _phase == IosChannelFallbackPhase.dialing &&
      round != null &&
      round == _round;

  T? start({DateTime? now}) {
    if (_phase != IosChannelFallbackPhase.idle || candidates.isEmpty) {
      return null;
    }
    _deadline = (now ?? _clock()).add(totalBudget);
    _index = 0;
    _attempted.add(0);
    _round = initialRound;
    _phase = IosChannelFallbackPhase.dialing;
    return candidates[0];
  }

  IosChannelFallbackDecision<T> onFailure({
    required int? round,
    required Object? reason,
    DateTime? now,
  }) {
    if (_phase == IosChannelFallbackPhase.idle || isFinished) {
      return IosChannelFallbackDecision<T>(
        transition: IosChannelFallbackTransition.none,
        phase: _phase,
        reason: _lastReason,
      );
    }
    final parsed = classifyIosChannelFailure(reason);
    _lastReason = parsed;
    // Missing or mismatched round means the event cannot be tied to the
    // attempt in flight; never start another candidate from it.
    if (round == null || round != _round) {
      _phase = IosChannelFallbackPhase.stopped;
      return IosChannelFallbackDecision<T>(
        transition: IosChannelFallbackTransition.stop,
        phase: _phase,
        reason: parsed,
        stale: round != null,
      );
    }
    if (!iosChannelFailureAllowsFallback(parsed)) {
      _phase = IosChannelFallbackPhase.stopped;
      return IosChannelFallbackDecision<T>(
        transition: IosChannelFallbackTransition.stop,
        phase: _phase,
        reason: parsed,
      );
    }
    // Terminal and unknown events already stopped the plan above. A retryable
    // event that arrives while waiting for the user or while the previous
    // session is closing must not reopen or skip the pending decision.
    if (_phase != IosChannelFallbackPhase.dialing) {
      return IosChannelFallbackDecision<T>(
        transition: IosChannelFallbackTransition.none,
        phase: _phase,
        nextCandidate: pendingCandidate,
        reason: parsed,
      );
    }
    final currentTime = now ?? _clock();
    final deadline = _deadline;
    if (deadline != null && !currentTime.isBefore(deadline)) {
      _phase = IosChannelFallbackPhase.exhausted;
      return IosChannelFallbackDecision<T>(
        transition: IosChannelFallbackTransition.stop,
        phase: _phase,
        reason: parsed,
      );
    }
    final next = _index + 1;
    if (next >= candidates.length || _attempted.contains(next)) {
      _phase = IosChannelFallbackPhase.exhausted;
      return IosChannelFallbackDecision<T>(
        transition: IosChannelFallbackTransition.stop,
        phase: _phase,
        reason: parsed,
      );
    }
    _pendingIndex = next;
    if (autoFallback) {
      _phase = IosChannelFallbackPhase.closingPrevious;
      return IosChannelFallbackDecision<T>(
        transition: IosChannelFallbackTransition.closePrevious,
        phase: _phase,
        nextCandidate: candidates[next],
        reason: parsed,
      );
    }
    _phase = IosChannelFallbackPhase.awaitingManual;
    return IosChannelFallbackDecision<T>(
      transition: IosChannelFallbackTransition.none,
      phase: _phase,
      nextCandidate: candidates[next],
      reason: parsed,
    );
  }

  /// Moves an awaiting plan to the closing phase. Returns false on repeated
  /// taps or when the plan is not waiting for a manual decision.
  bool requestManualNext({DateTime? now}) {
    if (_phase != IosChannelFallbackPhase.awaitingManual) return false;
    final deadline = _deadline;
    if (deadline != null && !(now ?? _clock()).isBefore(deadline)) {
      _phase = IosChannelFallbackPhase.exhausted;
      return false;
    }
    _phase = IosChannelFallbackPhase.closingPrevious;
    return true;
  }

  /// Call only after the previous session token has settled. Returns the next
  /// candidate to dial, or null when the plan stopped or budget ran out.
  T? completeClose({DateTime? now}) {
    if (_phase != IosChannelFallbackPhase.closingPrevious) return null;
    final next = _pendingIndex;
    if (next == null ||
        next >= candidates.length ||
        _attempted.contains(next)) {
      _pendingIndex = null;
      _phase = IosChannelFallbackPhase.exhausted;
      return null;
    }
    final deadline = _deadline;
    if (deadline != null && !(now ?? _clock()).isBefore(deadline)) {
      _pendingIndex = null;
      _phase = IosChannelFallbackPhase.exhausted;
      return null;
    }
    _pendingIndex = null;
    _index = next;
    _attempted.add(next);
    _round = initialRound;
    _phase = IosChannelFallbackPhase.dialing;
    return candidates[next];
  }

  void onConnected() {
    if (isFinished) return;
    _pendingIndex = null;
    _phase = IosChannelFallbackPhase.connected;
  }

  void cancel() {
    if (isFinished) return;
    _pendingIndex = null;
    _phase = IosChannelFallbackPhase.stopped;
  }

  /// Stops the plan when the next route could not even be opened.
  void stop({bool exhausted = false}) {
    if (isFinished) return;
    _pendingIndex = null;
    _phase = exhausted
        ? IosChannelFallbackPhase.exhausted
        : IosChannelFallbackPhase.stopped;
  }
}
