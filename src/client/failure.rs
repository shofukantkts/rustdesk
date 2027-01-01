use hbb_common::anyhow;
use std::fmt;

pub const FAILURE_DIAL_TIMEOUT: &str = "dial_timeout";
pub const FAILURE_UNREACHABLE: &str = "unreachable";
pub const FAILURE_REFUSED: &str = "refused";
pub const FAILURE_OFFLINE: &str = "offline";
pub const FAILURE_RENDEZVOUS_FAILED: &str = "rendezvous_failed";
pub const FAILURE_CONNECT_TIMEOUT: &str = "connect_timeout";
pub const FAILURE_AUTH_REQUIRED: &str = "auth_required";
pub const FAILURE_PASSWORD_WRONG: &str = "password_wrong";
pub const FAILURE_TWO_FACTOR_REQUIRED: &str = "two_factor_required";
pub const FAILURE_PERMISSION_DENIED: &str = "permission_denied";
pub const FAILURE_KEY_MISMATCH: &str = "key_mismatch";
pub const FAILURE_INSECURE_REJECTED: &str = "insecure_rejected";
pub const FAILURE_USER_CANCELLED: &str = "user_cancelled";
pub const FAILURE_CONNECTED: &str = "connected";
pub const FAILURE_UNKNOWN: &str = "unknown";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionFailureStage {
    Dial,
    Signaling,
    Transport,
    Auth,
}

/// Tags an error with the stage it came from so the exit classifier does not
/// have to guess whether a bare timeout happened while dialing the rendezvous
/// server or while establishing the transport. The Display output stays the
/// original message.
#[derive(Debug)]
pub struct StagedFailure {
    pub stage: ConnectionFailureStage,
    source: anyhow::Error,
}

impl fmt::Display for StagedFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.source)
    }
}

impl std::error::Error for StagedFailure {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(self.source.as_ref())
    }
}

pub fn tag_stage(
    stage: ConnectionFailureStage,
    err: anyhow::Error,
) -> anyhow::Error {
    if err.downcast_ref::<StagedFailure>().is_some() {
        return err;
    }
    anyhow::Error::new(StagedFailure {
        stage,
        source: err,
    })
}

pub fn classify_anyhow(err: &anyhow::Error) -> &'static str {
    if let Some(staged) = err.downcast_ref::<StagedFailure>() {
        classify_connection_failure(staged.stage, &err.to_string())
    } else {
        classify_connection_error(&err.to_string())
    }
}

pub fn stage_of(err: &anyhow::Error) -> Option<ConnectionFailureStage> {
    err.downcast_ref::<StagedFailure>().map(|staged| staged.stage)
}

/// Re-wraps an error with a different message while keeping its stage tag.
pub fn rewrap(err: &anyhow::Error, message: String) -> anyhow::Error {
    let wrapped = anyhow::anyhow!(message);
    match stage_of(err) {
        Some(stage) => tag_stage(stage, wrapped),
        None => wrapped,
    }
}

/// Stage inference for exits that only carry the error text.
pub fn classify_connection_error(err: &str) -> &'static str {
    let lower = err.trim().to_ascii_lowercase();
    let stage = if lower.contains("rendezvous")
        || lower.contains("punch hole")
        || lower.contains("id does not exist")
    {
        ConnectionFailureStage::Signaling
    } else if lower.contains("dial") {
        ConnectionFailureStage::Dial
    } else {
        ConnectionFailureStage::Transport
    };
    classify_connection_failure(stage, err)
}

fn contains_any(lower: &str, needles: &[&str]) -> bool {
    needles.iter().any(|needle| lower.contains(needle))
}

pub fn is_legacy_incomplete_key_exchange(err: &str) -> bool {
    err.trim()
        .to_ascii_lowercase()
        .contains("did not complete the key exchange")
}

fn is_key_mismatch_error(lower: &str) -> bool {
    let lower = strip_non_security_transport_phrases(lower);
    // Auth challenges are terminal too, but they are not key mismatches even
    // when their wording talks about verification codes or password mismatch.
    if contains_any(
        &lower,
        &[
            "2fa",
            "two-factor",
            "two factor",
            "verification code",
            "password mismatch",
        ],
    ) {
        return false;
    }
    contains_any(
        &lower,
        &[
            "mismatch",
            "mitm",
            "signature",
            "handshake",
            "key exchange",
            "key_exchange",
            "verif",
            "dtls fingerprint unavailable",
            "key overuse",
            "invalid public key",
            "invalid key",
            "wrong their public length",
        ],
    )
}

fn strip_ws_reset_without_closing_handshake(err: &str) -> String {
    err.to_ascii_lowercase().replace(
        "connection reset without closing handshake",
        "",
    )
}

fn strip_non_security_transport_phrases(err: &str) -> String {
    strip_ws_reset_without_closing_handshake(err)
        .replace("did not complete the key exchange", "")
}

/// True when the error reports a failed security verification (bad
/// signature, identity or fingerprint mismatch, unverifiable handshake).
/// Callers use this before degrading to an unencrypted or unbound transport.
/// The explicit legacy-server outcome, where no key exchange took place at
/// all, is not a security failure and keeps its old fallback behavior.
pub fn is_security_verification_error(err: &str) -> bool {
    let lower = strip_non_security_transport_phrases(err.trim());
    contains_any(
        &lower,
        &[
            "mismatch",
            "mitm",
            "signature",
            "handshake",
            "key exchange",
            "key_exchange",
            "verif",
            "dtls fingerprint unavailable",
            "invalid public key",
            "invalid key",
            "wrong their public",
        ],
    )
}

/// True when `err` is terminal for the current attempt: retrying, hinting a
/// relay, or automatically reconnecting would rerun the same security check
/// against the same unverified peer or channel.
pub fn is_terminal_security_error(err: &str) -> bool {
    is_security_verification_error(err)
        || classify_connection_error(err) == FAILURE_KEY_MISMATCH
}

/// Like [`is_terminal_security_error`], but also honors an explicit
/// structured failure classification.
pub fn is_terminal_security_failure(err: &str, failure_reason: &str) -> bool {
    failure_reason == FAILURE_KEY_MISMATCH || is_terminal_security_error(err)
}

fn is_security_handshake_error(lower: &str) -> bool {
    contains_any(
        lower,
        &[
            "secure tcp",
            "handshake",
            "public key",
            "certificate",
            "signature",
            "verify",
            "encrypt",
            "tls",
            "invalid key",
        ],
    )
}

fn is_explicit_network_error(lower: &str) -> bool {
    contains_any(
        lower,
        &[
            "timed out",
            "timeout",
            "deadline",
            "elapsed",
            "refused",
            "os error 111",
            "os error 10061",
            "10061",
            "unreachable",
            "no route to host",
            "network is down",
            "host is down",
            "os error 101",
            "os error 113",
            "10051",
            "10065",
            "offline",
            "not online",
            "reset by peer",
            "connection reset",
            "broken pipe",
            "connection aborted",
            "network error",
            "io error",
            "name resolution",
            "failed to connect",
            "dns",
        ],
    )
}

pub fn classify_connection_failure(
    stage: ConnectionFailureStage,
    err: &str,
) -> &'static str {
    let lower = err.trim().to_ascii_lowercase();
    if lower.is_empty() || lower == "connected" || lower == "success" {
        return FAILURE_CONNECTED;
    }
    // Terminal classes first: none of them may advance the candidate list.
    if is_key_mismatch_error(&lower) {
        return FAILURE_KEY_MISMATCH;
    }
    // Unknown security handshake failures are terminal: never mistake them
    // for a retryable network problem. Explicit network errors wrapped by a
    // security stage (for example a key exchange timeout) still fall through.
    if is_security_handshake_error(&lower) && !is_explicit_network_error(&lower) {
        return FAILURE_UNKNOWN;
    }
    if lower.contains("insecure") || lower.contains("e2ee unavailable") {
        return FAILURE_INSECURE_REJECTED;
    }
    if lower.contains("cancel")
        || lower.contains("user closed")
        || lower.contains("rejected by user")
        || lower.contains("aborted by user")
    {
        return FAILURE_USER_CANCELLED;
    }
    if lower.contains("2fa")
        || lower.contains("two-factor")
        || lower.contains("two factor")
        || lower.contains("verification code")
    {
        return FAILURE_TWO_FACTOR_REQUIRED;
    }
    if lower.contains("wrong password")
        || lower.contains("password wrong")
        || lower.contains("invalid password")
        || lower.contains("password mismatch")
    {
        return FAILURE_PASSWORD_WRONG;
    }
    if stage == ConnectionFailureStage::Auth {
        if lower.contains("password") {
            return FAILURE_AUTH_REQUIRED;
        }
        return FAILURE_PERMISSION_DENIED;
    }
    if lower.contains("auth required")
        || lower.contains("authentication required")
        || lower.contains("password required")
    {
        return FAILURE_AUTH_REQUIRED;
    }
    if lower.contains("permission denied")
        || lower.contains("not permitted")
        || lower.contains("not allowed")
        || lower.contains("access denied")
        || lower.contains("unauthorized")
        || lower.contains("incoming only mode")
        || lower.contains("banned")
        || lower.contains("blocked")
        || lower.contains("login screen using wayland")
    {
        return FAILURE_PERMISSION_DENIED;
    }
    if lower.contains("offline") || lower.contains("not online") {
        return FAILURE_OFFLINE;
    }
    if lower.contains("refused")
        || lower.contains("os error 111")
        || lower.contains("os error 10061")
        || lower.contains("10061")
    {
        return FAILURE_REFUSED;
    }
    if lower.contains("unreachable")
        || lower.contains("no route to host")
        || lower.contains("network is down")
        || lower.contains("host is down")
        || lower.contains("os error 101")
        || lower.contains("os error 113")
        || lower.contains("10051")
        || lower.contains("10065")
    {
        return FAILURE_UNREACHABLE;
    }
    let timed_out = lower.contains("timed out")
        || lower.contains("timeout")
        || lower.contains("deadline")
        || lower.contains("os error 110")
        || lower.contains("elapsed");
    match stage {
        ConnectionFailureStage::Dial => {
            if timed_out {
                FAILURE_DIAL_TIMEOUT
            } else {
                FAILURE_UNKNOWN
            }
        }
        ConnectionFailureStage::Signaling => {
            if lower.contains("id does not exist")
                || lower.contains("rendezvous")
                || lower.contains("punch")
                || timed_out
            {
                FAILURE_RENDEZVOUS_FAILED
            } else {
                FAILURE_UNKNOWN
            }
        }
        ConnectionFailureStage::Transport => {
            if timed_out {
                FAILURE_CONNECT_TIMEOUT
            } else {
                FAILURE_UNKNOWN
            }
        }
        ConnectionFailureStage::Auth => FAILURE_PERMISSION_DENIED,
    }
}

pub fn failure_allows_fallback(reason: &str) -> bool {
    matches!(
        reason,
        FAILURE_DIAL_TIMEOUT
            | FAILURE_UNREACHABLE
            | FAILURE_REFUSED
            | FAILURE_OFFLINE
            | FAILURE_RENDEZVOUS_FAILED
            | FAILURE_CONNECT_TIMEOUT
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allowed_dial_failures_map_to_explicit_codes() {
        let cases = [
            (
                ConnectionFailureStage::Dial,
                "Connection timed out",
                FAILURE_DIAL_TIMEOUT,
            ),
            (
                ConnectionFailureStage::Dial,
                "connect_tcp timeout",
                FAILURE_DIAL_TIMEOUT,
            ),
            (
                ConnectionFailureStage::Transport,
                "Network is unreachable",
                FAILURE_UNREACHABLE,
            ),
            (
                ConnectionFailureStage::Transport,
                "No route to host",
                FAILURE_UNREACHABLE,
            ),
            (
                ConnectionFailureStage::Transport,
                "Connection refused (os error 111)",
                FAILURE_REFUSED,
            ),
            (
                ConnectionFailureStage::Transport,
                "Connection refused (os error 10061)",
                FAILURE_REFUSED,
            ),
            (
                ConnectionFailureStage::Signaling,
                "Remote desktop is offline",
                FAILURE_OFFLINE,
            ),
            (
                ConnectionFailureStage::Signaling,
                "ID does not exist",
                FAILURE_RENDEZVOUS_FAILED,
            ),
            (
                ConnectionFailureStage::Signaling,
                "other punch hole failure",
                FAILURE_RENDEZVOUS_FAILED,
            ),
            (
                ConnectionFailureStage::Signaling,
                "Failed to connect via rendezvous server",
                FAILURE_RENDEZVOUS_FAILED,
            ),
            (
                ConnectionFailureStage::Transport,
                "Connection timed out",
                FAILURE_CONNECT_TIMEOUT,
            ),
            (
                ConnectionFailureStage::Transport,
                "deadline has elapsed",
                FAILURE_CONNECT_TIMEOUT,
            ),
        ];
        for (stage, err, expected) in cases {
            assert_eq!(
                classify_connection_failure(stage, err),
                expected,
                "{stage:?}: {err}"
            );
            assert!(failure_allows_fallback(expected), "{expected}");
        }
    }

    #[test]
    fn terminal_failures_never_allow_fallback() {
        let cases = [
            (
                ConnectionFailureStage::Auth,
                "Password Required",
                FAILURE_AUTH_REQUIRED,
            ),
            (
                ConnectionFailureStage::Auth,
                "Wrong password",
                FAILURE_PASSWORD_WRONG,
            ),
            (
                ConnectionFailureStage::Auth,
                "2FA required",
                FAILURE_TWO_FACTOR_REQUIRED,
            ),
            (
                ConnectionFailureStage::Auth,
                "verification code invalid",
                FAILURE_TWO_FACTOR_REQUIRED,
            ),
            (
                ConnectionFailureStage::Auth,
                "Permission denied",
                FAILURE_PERMISSION_DENIED,
            ),
            (
                ConnectionFailureStage::Transport,
                "Incoming only mode",
                FAILURE_PERMISSION_DENIED,
            ),
            (
                ConnectionFailureStage::Signaling,
                "Key mismatch",
                FAILURE_KEY_MISMATCH,
            ),
            (
                ConnectionFailureStage::Transport,
                "insecure connection rejected",
                FAILURE_INSECURE_REJECTED,
            ),
            (
                ConnectionFailureStage::Transport,
                "user cancelled",
                FAILURE_USER_CANCELLED,
            ),
            (
                ConnectionFailureStage::Transport,
                "connected",
                FAILURE_CONNECTED,
            ),
            (
                ConnectionFailureStage::Transport,
                "Connection reset by peer",
                FAILURE_UNKNOWN,
            ),
            (
                ConnectionFailureStage::Transport,
                "",
                FAILURE_CONNECTED,
            ),
        ];
        for (stage, err, expected) in cases {
            assert_eq!(
                classify_connection_failure(stage, err),
                expected,
                "{stage:?}: {err}"
            );
            assert!(!failure_allows_fallback(expected), "{expected}");
        }
    }

    #[test]
    fn stage_inference_for_text_only_exits() {
        assert_eq!(
            classify_connection_error("Failed to connect via rendezvous server"),
            FAILURE_RENDEZVOUS_FAILED
        );
        assert_eq!(
            classify_connection_error("ID does not exist"),
            FAILURE_RENDEZVOUS_FAILED
        );
        assert_eq!(
            classify_connection_error("Connection timed out"),
            FAILURE_CONNECT_TIMEOUT
        );
        assert_eq!(
            classify_connection_error("dial timed out"),
            FAILURE_DIAL_TIMEOUT
        );
        assert_eq!(
            classify_connection_error("Remote desktop is offline"),
            FAILURE_OFFLINE
        );
        assert_eq!(
            classify_connection_error("Connection refused"),
            FAILURE_REFUSED
        );
        assert_eq!(classify_connection_error("Unexpected"), FAILURE_UNKNOWN);
    }

    #[test]
    fn key_exchange_and_signature_mismatch_are_terminal_key_mismatch() {
        let cases = [
            "Signature mismatch in key exchange",
            "Failed to secure tcp: Signature mismatch in key exchange",
            "Failed to secure tcp: Handshake failed: invalid public key from rendezvous server",
            "Handshake failed: invalid key exchange message",
            "Handshake failed: Wrong their public length in key exchange",
            "Failed to verify peer signature",
        ];
        for err in cases {
            for stage in [
                ConnectionFailureStage::Dial,
                ConnectionFailureStage::Signaling,
                ConnectionFailureStage::Transport,
                ConnectionFailureStage::Auth,
            ] {
                let reason = classify_connection_failure(stage, err);
                assert_eq!(reason, FAILURE_KEY_MISMATCH, "{stage:?}: {err}");
                assert!(!failure_allows_fallback(reason), "{err}");
            }
            let reason = classify_connection_error(err);
            assert_eq!(reason, FAILURE_KEY_MISMATCH, "{err}");
            assert!(!failure_allows_fallback(reason), "{err}");
            let err = tag_stage(
                ConnectionFailureStage::Signaling,
                anyhow::anyhow!("{err}"),
            );
            assert_eq!(classify_anyhow(&err), FAILURE_KEY_MISMATCH);
        }
    }

    #[test]
    fn unknown_security_handshake_errors_never_fall_back() {
        let cases = [
            ("Failed to secure tcp: unexpected handshake state", FAILURE_KEY_MISMATCH),
            ("Failed to secure tcp: unsupported cipher suite", FAILURE_UNKNOWN),
            ("Handshake failed: unknown security protocol error", FAILURE_KEY_MISMATCH),
            ("Failed to secure tcp: certificate issue", FAILURE_UNKNOWN),
            ("Failed to secure tcp: decryption failed", FAILURE_UNKNOWN),
        ];
        for (err, expected) in cases {
            for stage in [
                ConnectionFailureStage::Signaling,
                ConnectionFailureStage::Transport,
            ] {
                let reason = classify_connection_failure(stage, err);
                assert_eq!(reason, expected, "{stage:?}: {err}");
                assert!(!failure_allows_fallback(reason), "{err}");
            }
            let reason = classify_connection_error(err);
            assert_eq!(reason, expected, "{err}");
            assert!(!failure_allows_fallback(reason), "{err}");
        }
    }

    #[test]
    fn key_exchange_timeout_is_still_a_network_failure() {
        let reason = classify_connection_error("Failed to secure tcp: Connection timed out");
        assert_eq!(reason, FAILURE_CONNECT_TIMEOUT);
        assert!(failure_allows_fallback(reason));
        let reason = classify_connection_failure(
            ConnectionFailureStage::Signaling,
            "Failed to secure tcp: deadline has elapsed",
        );
        assert_eq!(reason, FAILURE_RENDEZVOUS_FAILED);
        assert!(failure_allows_fallback(reason));
    }

    #[test]
    fn security_handshake_failure_wins_over_a_trailing_timeout() {
        let cases = [
            "WebRTC handshake id mismatch (possible MITM); relay fallback also failed: Connection timed out",
            "Failed to secure tcp: Signature mismatch in key exchange; deadline has elapsed",
            "WebRTC DTLS fingerprint not bound to peer identity (possible MITM): timed out",
            "failed to verify peer signature: timed out",
        ];
        for err in cases {
            for stage in [
                ConnectionFailureStage::Dial,
                ConnectionFailureStage::Signaling,
                ConnectionFailureStage::Transport,
                ConnectionFailureStage::Auth,
            ] {
                let reason = classify_connection_failure(stage, err);
                assert_eq!(reason, FAILURE_KEY_MISMATCH, "{stage:?}: {err}");
                assert!(!failure_allows_fallback(reason), "{err}");
            }
            assert_eq!(classify_connection_error(err), FAILURE_KEY_MISMATCH, "{err}");
        }
    }

    #[test]
    fn only_real_security_failures_block_legacy_degradation() {
        assert!(!is_security_verification_error(
            "the rendezvous server did not complete the key exchange"
        ));
        assert!(!is_security_verification_error("deadline has elapsed"));
        assert!(!is_security_verification_error(
            "Failed to secure tcp: Connection timed out"
        ));
        for err in [
            "Signature mismatch in key exchange",
            "WebRTC handshake id mismatch (possible MITM)",
            "WebRTC DTLS fingerprint not bound to peer identity (possible MITM)",
            "WebRTC peer identity could not be verified (refusing unbound channel)",
            "WebRTC DTLS fingerprint unavailable",
        ] {
            assert!(is_security_verification_error(err), "{err}");
        }
    }

    #[test]
    fn dtls_fingerprint_unavailable_is_terminal_key_mismatch() {
        let err = "WebRTC DTLS fingerprint unavailable";
        assert!(is_security_verification_error(err));
        assert!(is_terminal_security_error(err));
        assert!(is_terminal_security_failure(err, FAILURE_UNKNOWN));
        assert!(is_terminal_security_failure("deadline has elapsed", FAILURE_KEY_MISMATCH));
        assert!(!is_terminal_security_failure(
            "the rendezvous server did not complete the key exchange",
            FAILURE_RENDEZVOUS_FAILED
        ));
        for stage in [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
            ConnectionFailureStage::Auth,
        ] {
            let reason = classify_connection_failure(stage, err);
            assert_eq!(reason, FAILURE_KEY_MISMATCH, "{stage:?}");
            assert!(!failure_allows_fallback(reason));
        }
        assert_eq!(classify_connection_error(err), FAILURE_KEY_MISMATCH);
    }

    #[test]
    fn incomplete_legacy_key_exchange_is_not_classified_as_key_mismatch() {
        let err = "the rendezvous server did not complete the key exchange";
        assert!(is_legacy_incomplete_key_exchange(err));
        assert!(!is_security_verification_error(err));
        let reason = classify_connection_error(err);
        assert_ne!(reason, FAILURE_KEY_MISMATCH);
        assert!(failure_allows_fallback(reason));
        assert_eq!(
            classify_connection_failure(ConnectionFailureStage::Signaling, err),
            FAILURE_RENDEZVOUS_FAILED
        );
    }

    #[test]
    fn websocket_closing_handshake_is_not_a_security_failure() {
        let err = "Connection reset without closing handshake";
        assert!(!is_security_verification_error(err));
        assert!(!is_terminal_security_error(err));
        assert!(!is_terminal_security_failure(err, FAILURE_UNKNOWN));
        assert!(is_terminal_security_failure(err, FAILURE_KEY_MISMATCH));
        assert_ne!(classify_connection_error(err), FAILURE_KEY_MISMATCH);
    }

    #[test]
    fn websocket_reset_does_not_hide_a_remaining_security_failure() {
        let err = "WebSocket protocol error: \
                   connection reset without closing handshake; \
                   WebRTC DTLS fingerprint unavailable";
        assert!(is_security_verification_error(err));
        assert!(is_terminal_security_error(err));
        assert_eq!(classify_connection_error(err), FAILURE_KEY_MISMATCH);
    }

    #[test]
    fn legacy_incomplete_key_exchange_does_not_hide_a_remaining_security_failure() {
        let err = "WebSocket protocol error: \
                   connection reset without closing handshake; \
                   did not complete the key exchange; \
                   WebRTC DTLS fingerprint unavailable";
        assert!(is_security_verification_error(err));
        assert!(is_terminal_security_error(err));
        assert_eq!(classify_connection_error(err), FAILURE_KEY_MISMATCH);
    }

    #[test]
    fn staged_anyhow_error_keeps_original_message_and_stage() {
        let err = tag_stage(
            ConnectionFailureStage::Dial,
            anyhow::anyhow!("Connection timed out"),
        );
        assert_eq!(err.to_string(), "Connection timed out");
        assert_eq!(classify_anyhow(&err), FAILURE_DIAL_TIMEOUT);
        let transport = tag_stage(
            ConnectionFailureStage::Transport,
            anyhow::anyhow!("Connection timed out"),
        );
        assert_eq!(classify_anyhow(&transport), FAILURE_CONNECT_TIMEOUT);
        let tagged_twice = tag_stage(ConnectionFailureStage::Transport, transport);
        assert_eq!(classify_anyhow(&tagged_twice), FAILURE_CONNECT_TIMEOUT);
    }
}
