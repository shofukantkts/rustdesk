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
    let layers: Vec<String> = err
        .chain()
        .map(|cause| cause.to_string())
        .filter(|part| !part.trim().is_empty())
        .collect();
    let stage = match stage_in_chain(err) {
        Some(stage) => stage,
        None => {
            let text = error_chain_text(err).trim().to_ascii_lowercase();
            infer_stage(&text)
        }
    };
    classify_error_layers(stage, &layers)
}

fn stage_in_chain(err: &anyhow::Error) -> Option<ConnectionFailureStage> {
    err.chain().find_map(|cause| {
        cause
            .downcast_ref::<StagedFailure>()
            .map(|staged| staged.stage)
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum LayerFailure {
    None,
    Terminal(&'static str),
    Fallback(&'static str),
}

fn classify_error_layers(
    stage: ConnectionFailureStage,
    layers: &[String],
) -> &'static str {
    let lowers: Vec<String> = layers
        .iter()
        .map(|layer| layer.trim().to_ascii_lowercase())
        .filter(|lower| !lower.is_empty())
        .collect();
    // Security terminal classes outrank every other layer's auth or timeout
    // wording, including a context string produced by the caller.
    if lowers
        .iter()
        .any(|lower| !has_failed_to_connect_addr(lower) && is_key_mismatch_error(lower))
    {
        return FAILURE_KEY_MISMATCH;
    }
    if lowers.iter().any(|lower| {
        !has_failed_to_connect_addr(lower)
            && (lower.contains("insecure") || lower.contains("e2ee unavailable"))
    })
    {
        return FAILURE_INSECURE_REJECTED;
    }
    let mut fallback = None;
    for lower in &lowers {
        match classify_layer_failure(stage, lower) {
            LayerFailure::Terminal(FAILURE_CONNECTED) => {}
            LayerFailure::Terminal(reason) => return reason,
            LayerFailure::Fallback(reason) => {
                if fallback.is_none() {
                    fallback = Some(reason);
                }
            }
            LayerFailure::None => {}
        }
    }
    fallback.unwrap_or(FAILURE_UNKNOWN)
}

fn error_chain_text(err: &anyhow::Error) -> String {
    let mut text = String::new();
    for cause in err.chain() {
        let part = cause.to_string();
        if part.is_empty() {
            continue;
        }
        if !text.is_empty() {
            text.push_str(": ");
        }
        text.push_str(&part);
    }
    text
}

pub fn stage_of(err: &anyhow::Error) -> Option<ConnectionFailureStage> {
    err.downcast_ref::<StagedFailure>().map(|staged| staged.stage)
}

/// Re-wraps an error with a different message while keeping its stage tag and
/// underlying cause chain for the exit classifier.
pub fn rewrap(err: anyhow::Error, message: String) -> anyhow::Error {
    let stage = stage_of(&err);
    let wrapped = err.context(message);
    match stage {
        Some(stage) => tag_stage(stage, wrapped),
        None => wrapped,
    }
}

/// Stage inference for exits that only carry the error text.
pub fn classify_connection_error(err: &str) -> &'static str {
    let lower = err.trim().to_ascii_lowercase();
    classify_connection_failure(infer_stage(&lower), err)
}

fn infer_stage(lower: &str) -> ConnectionFailureStage {
    if lower.contains("rendezvous")
        || lower.contains("punch hole")
        || lower.contains("id does not exist")
    {
        ConnectionFailureStage::Signaling
    } else if lower.contains("dial") {
        ConnectionFailureStage::Dial
    } else {
        ConnectionFailureStage::Transport
    }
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

/// Context strings that `connect()`/`create_relay()` add around a lower-level
/// error. They name the failed step but are not themselves a dial failure.
fn is_pure_wrapper_layer(lower: &str) -> bool {
    let mut rest = lower.to_owned();
    for phrase in [
        "failed to connect via relay server",
        "failed to connect to relay server",
        "failed to make direct connection to remote desktop",
        "please try later",
    ] {
        rest = rest.replace(phrase, "");
    }
    !rest.chars().any(|c| c.is_ascii_alphanumeric())
}

/// `connect_tcp` in hbb_common collapses a dial timeout, refusal or routing
/// error into `Failed to connect to <host:port>`. Only an actual address-like
/// suffix is dial evidence; the plain "failed to connect to relay server"
/// wrapper must never qualify.
const FAILED_TO_CONNECT_PREFIX: &str = "failed to connect to ";

fn is_valid_connect_host(host: &str) -> bool {
    if host.is_empty() {
        return false;
    }
    if host.parse::<std::net::Ipv4Addr>().is_ok() {
        return true;
    }
    let host = host.strip_suffix('.').unwrap_or(host);
    if host.is_empty() || host.len() > 253 {
        return false;
    }
    host.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-')
    })
}

fn is_valid_connect_port(port: &str) -> bool {
    !port.is_empty() && matches!(port.parse::<u16>(), Ok(port) if port > 0)
}

/// Length in bytes of a strict `<host>:<port>` or `[<ipv6>]:<port>` target at
/// the start of `input`, or `None` when the text is not a target address.
fn failed_to_connect_addr_len(input: &str) -> Option<usize> {
    let len = if let Some(rest) = input.strip_prefix('[') {
        let close = rest.find(']')?;
        let ipv6 = &rest[..close];
        if ipv6.parse::<std::net::Ipv6Addr>().is_err() {
            return None;
        }
        let port_part = rest[close + 1..].strip_prefix(':')?;
        let port_len = port_part
            .bytes()
            .take_while(|byte| byte.is_ascii_digit())
            .count();
        if !is_valid_connect_port(&port_part[..port_len]) {
            return None;
        }
        1 + close + 1 + 1 + port_len
    } else {
        let colon = input.find(':')?;
        let host = &input[..colon];
        if !is_valid_connect_host(host) {
            return None;
        }
        let port_part = &input[colon + 1..];
        let port_len = port_part
            .bytes()
            .take_while(|byte| byte.is_ascii_digit())
            .count();
        if !is_valid_connect_port(&port_part[..port_len]) {
            return None;
        }
        colon + 1 + port_len
    };
    let mut rest = input[len..].chars();
    let boundary_ok = match rest.next() {
        None => true,
        Some(c) if c.is_whitespace() => true,
        Some('.' | ',' | ':' | ';') => {
            rest.next().map_or(true, char::is_whitespace)
        }
        Some(')') => match rest.next() {
            None => true,
            Some(c) if c.is_whitespace() => true,
            Some('.' | ',' | ':' | ';') => {
                rest.next().map_or(true, char::is_whitespace)
            }
            Some(_) => false,
        },
        Some(_) => false,
    };
    if !boundary_ok {
        return None;
    }
    Some(len)
}

fn has_failed_to_connect_addr(lower: &str) -> bool {
    let mut rest = lower;
    while let Some(index) = rest.find(FAILED_TO_CONNECT_PREFIX) {
        let after = &rest[index + FAILED_TO_CONNECT_PREFIX.len()..];
        if failed_to_connect_addr_len(after).is_some() {
            return true;
        }
        rest = after;
    }
    false
}

/// Removes every valid `Failed to connect to <host:port>` target so the
/// address is never evidence of a security failure even when its hostname
/// contains words like `tls` or `ssl`.
fn scrub_failed_to_connect_addrs(lower: &str) -> String {
    let mut scrubbed = String::with_capacity(lower.len());
    let mut rest = lower;
    while let Some(index) = rest.find(FAILED_TO_CONNECT_PREFIX) {
        scrubbed.push_str(&rest[..index + FAILED_TO_CONNECT_PREFIX.len()]);
        let after = &rest[index + FAILED_TO_CONNECT_PREFIX.len()..];
        rest = match failed_to_connect_addr_len(after) {
            Some(len) => &after[len..],
            None => after,
        };
    }
    scrubbed.push_str(rest);
    scrubbed
}

fn classify_connect_security(lower: &str) -> Option<LayerFailure> {
    // A generic "handshake failed" reason is an unknown security failure, not
    // a proven key mismatch; explicit mismatch evidence still wins.
    if is_key_mismatch_error(&lower.replace("handshake", "")) {
        return Some(LayerFailure::Terminal(FAILURE_KEY_MISMATCH));
    }
    if lower.contains("insecure") || lower.contains("e2ee unavailable") {
        return Some(LayerFailure::Terminal(FAILURE_INSECURE_REJECTED));
    }
    let stripped = strip_non_security_transport_phrases(lower);
    if is_security_handshake_error(&stripped) {
        return Some(LayerFailure::Terminal(FAILURE_UNKNOWN));
    }
    None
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
            "decrypt",
            "tls",
            "ssl",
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
            "dns",
        ],
    )
}

fn classify_layer_failure(
    stage: ConnectionFailureStage,
    lower: &str,
) -> LayerFailure {
    if lower.is_empty() || lower == "connected" || lower == "success" {
        return LayerFailure::Terminal(FAILURE_CONNECTED);
    }
    if is_pure_wrapper_layer(lower) {
        return LayerFailure::None;
    }
    let mut scrubbed = String::new();
    let connect_failed = has_failed_to_connect_addr(lower);
    let mut lower = lower;
    if connect_failed {
        scrubbed = scrub_failed_to_connect_addrs(lower);
        lower = scrubbed.as_str();
        if let Some(failure) = classify_connect_security(lower) {
            return failure;
        }
    }
    // Terminal classes first: none of them may advance the candidate list.
    if !connect_failed {
        if is_key_mismatch_error(lower) {
            return LayerFailure::Terminal(FAILURE_KEY_MISMATCH);
        }
        // Unknown security handshake failures are terminal: never mistake them
        // for a retryable network problem. Explicit network errors wrapped by a
        // security stage (for example a key exchange timeout) still fall through.
        if is_security_handshake_error(lower) && !is_explicit_network_error(lower) {
            return LayerFailure::Terminal(FAILURE_UNKNOWN);
        }
        if lower.contains("insecure") || lower.contains("e2ee unavailable") {
            return LayerFailure::Terminal(FAILURE_INSECURE_REJECTED);
        }
    }
    if lower.contains("cancel")
        || lower.contains("user closed")
        || lower.contains("rejected by user")
        || lower.contains("aborted by user")
    {
        return LayerFailure::Terminal(FAILURE_USER_CANCELLED);
    }
    if lower.contains("2fa")
        || lower.contains("two-factor")
        || lower.contains("two factor")
        || lower.contains("verification code")
    {
        return LayerFailure::Terminal(FAILURE_TWO_FACTOR_REQUIRED);
    }
    if lower.contains("wrong password")
        || lower.contains("password wrong")
        || lower.contains("invalid password")
        || lower.contains("password mismatch")
    {
        return LayerFailure::Terminal(FAILURE_PASSWORD_WRONG);
    }
    if stage == ConnectionFailureStage::Auth {
        if lower.contains("password") {
            return LayerFailure::Terminal(FAILURE_AUTH_REQUIRED);
        }
        return LayerFailure::Terminal(FAILURE_PERMISSION_DENIED);
    }
    if lower.contains("auth required")
        || lower.contains("authentication required")
        || lower.contains("password required")
    {
        return LayerFailure::Terminal(FAILURE_AUTH_REQUIRED);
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
        return LayerFailure::Terminal(FAILURE_PERMISSION_DENIED);
    }
    if lower.contains("offline") || lower.contains("not online") {
        return LayerFailure::Fallback(FAILURE_OFFLINE);
    }
    if lower.contains("refused")
        || lower.contains("os error 111")
        || lower.contains("os error 10061")
        || lower.contains("10061")
    {
        return LayerFailure::Fallback(FAILURE_REFUSED);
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
        return LayerFailure::Fallback(FAILURE_UNREACHABLE);
    }
    let timed_out = lower.contains("timed out")
        || lower.contains("timeout")
        || lower.contains("deadline")
        || lower.contains("os error 110")
        || lower.contains("elapsed");
    match stage {
        ConnectionFailureStage::Dial => {
            if timed_out || connect_failed {
                LayerFailure::Fallback(FAILURE_DIAL_TIMEOUT)
            } else {
                LayerFailure::None
            }
        }
        ConnectionFailureStage::Signaling => {
            if lower.contains("id does not exist")
                || lower.contains("rendezvous")
                || lower.contains("punch")
                || timed_out
                || connect_failed
            {
                LayerFailure::Fallback(FAILURE_RENDEZVOUS_FAILED)
            } else {
                LayerFailure::None
            }
        }
        ConnectionFailureStage::Transport => {
            if timed_out || connect_failed {
                LayerFailure::Fallback(FAILURE_CONNECT_TIMEOUT)
            } else {
                LayerFailure::None
            }
        }
        ConnectionFailureStage::Auth => {
            LayerFailure::Terminal(FAILURE_PERMISSION_DENIED)
        }
    }
}

pub fn classify_connection_failure(
    stage: ConnectionFailureStage,
    err: &str,
) -> &'static str {
    let lower = err.trim().to_ascii_lowercase();
    match classify_layer_failure(stage, &lower) {
        LayerFailure::Terminal(reason) | LayerFailure::Fallback(reason) => reason,
        LayerFailure::None => FAILURE_UNKNOWN,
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
    use hbb_common::anyhow::Context as _;

    fn relay_connect_error(
        stage: ConnectionFailureStage,
        kind: std::io::ErrorKind,
        message: &str,
    ) -> anyhow::Error {
        let err = Result::<(), std::io::Error>::Err(std::io::Error::new(kind, message))
            .with_context(|| "Failed to connect to relay server")
            .unwrap_err();
        tag_stage(stage, err)
    }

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

    #[test]
    fn relay_connect_context_keeps_refused_timeout_and_unreachable_reasons() {
        let cases = [
            (
                std::io::ErrorKind::ConnectionRefused,
                "Connection refused (os error 111)",
                [FAILURE_REFUSED, FAILURE_REFUSED, FAILURE_REFUSED],
            ),
            (
                std::io::ErrorKind::TimedOut,
                "Connection timed out",
                [
                    FAILURE_DIAL_TIMEOUT,
                    FAILURE_RENDEZVOUS_FAILED,
                    FAILURE_CONNECT_TIMEOUT,
                ],
            ),
            (
                std::io::ErrorKind::Other,
                "Network is unreachable",
                [FAILURE_UNREACHABLE, FAILURE_UNREACHABLE, FAILURE_UNREACHABLE],
            ),
        ];
        let stages = [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
        ];
        for (kind, message, expected_by_stage) in cases {
            for (stage, expected) in stages.into_iter().zip(expected_by_stage) {
                let err = relay_connect_error(stage, kind, message);
                assert_eq!(err.to_string(), "Failed to connect to relay server");
                assert_eq!(classify_anyhow(&err), expected, "{stage:?}: {message}");
                assert!(failure_allows_fallback(expected), "{stage:?}: {message}");
                assert_eq!(stage_of(&err), Some(stage));
            }
        }
    }

    #[test]
    fn relay_connect_generic_connect_failure_is_retryable() {
        let cases = [
            (ConnectionFailureStage::Dial, FAILURE_DIAL_TIMEOUT),
            (
                ConnectionFailureStage::Signaling,
                FAILURE_RENDEZVOUS_FAILED,
            ),
            (
                ConnectionFailureStage::Transport,
                FAILURE_CONNECT_TIMEOUT,
            ),
        ];
        for (stage, expected) in cases {
            let err = Result::<(), anyhow::Error>::Err(anyhow::anyhow!(
                "Failed to connect to 1.2.3.4:21116"
            ))
            .with_context(|| "Failed to connect to relay server")
            .unwrap_err();
            let err = tag_stage(stage, err);
            assert_eq!(
                classify_anyhow(&err),
                expected,
                "hbb_common connect_tcp collapses refusal/timeout/unreachable into this message"
            );
            assert!(failure_allows_fallback(expected));
        }
    }

    #[test]
    fn failed_to_connect_requires_valid_host_and_port() {
        for message in [
            "Failed to connect to relay:forbidden",
            "Failed to connect to relay:0",
            "Failed to connect to relay:21117.5",
            "Failed to connect to [2001:db8::1]:21117.5",
            "Failed to connect to relay:21117,5",
            "Failed to connect to [2001:db8::1]:21117:5",
            "Failed to connect to relay:21117;5",
            "Failed to connect to -.:21117",
            "Failed to connect to .foo:21117",
            "Failed to connect to foo..:21117",
            "Failed to connect to .:21117",
            "Failed to connect to -foo:21117",
            "Failed to connect to foo-:21117",
            "Failed to connect to foo..bar:21117",
            "Failed to connect to relay:21117):5",
            "Failed to connect to aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.example.com:21117",
        ] {
            for stage in [
                ConnectionFailureStage::Dial,
                ConnectionFailureStage::Signaling,
                ConnectionFailureStage::Transport,
            ] {
                let reason = classify_connection_failure(stage, message);
                assert_eq!(reason, FAILURE_UNKNOWN, "{stage:?}: {message}");
                assert!(!failure_allows_fallback(reason), "{message}");
            }
            let reason = classify_connection_error(message);
            assert_eq!(reason, FAILURE_UNKNOWN, "{message}");
            assert!(!failure_allows_fallback(reason), "{message}");
        }
    }

    #[test]
    fn failed_to_connect_accepts_sentence_final_dot() {
        let message = "Failed to connect to 1.2.3.4:21117.";
        for (stage, expected) in [
            (ConnectionFailureStage::Dial, FAILURE_DIAL_TIMEOUT),
            (ConnectionFailureStage::Signaling, FAILURE_RENDEZVOUS_FAILED),
            (ConnectionFailureStage::Transport, FAILURE_CONNECT_TIMEOUT),
        ] {
            let reason = classify_connection_failure(stage, message);
            assert_eq!(reason, expected, "{stage:?}: {message}");
            assert!(failure_allows_fallback(reason), "{stage:?}: {message}");
        }
        let reason = classify_connection_error(message);
        assert_eq!(reason, FAILURE_CONNECT_TIMEOUT, "{message}");
        assert!(failure_allows_fallback(reason), "{message}");

        let with_reason = "Failed to connect to 1.2.3.4:21117. Connection refused";
        let reason = classify_connection_failure(ConnectionFailureStage::Transport, with_reason);
        assert_eq!(reason, FAILURE_REFUSED, "{with_reason}");
        assert!(failure_allows_fallback(reason), "{with_reason}");
    }

    #[test]
    fn failed_to_connect_hostname_does_not_trigger_security_classification() {
        let stages = [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
        ];
        let expected_by_stage = [
            FAILURE_DIAL_TIMEOUT,
            FAILURE_RENDEZVOUS_FAILED,
            FAILURE_CONNECT_TIMEOUT,
        ];
        for message in [
            "Failed to connect to tls-relay.example.com:21117",
            "Failed to connect to ssl-relay.example.com:21117",
            "Failed to connect to [2001:db8::1]:21117",
            "Failed to connect to relay:21117",
            "Failed to connect to localhost:21117",
            "Failed to connect to 1.2.3.4:21117",
            "Failed to connect to relay.example.:21117",
            "Failed to connect to foo.:21117",
        ] {
            for (stage, expected) in stages.iter().zip(expected_by_stage) {
                let reason = classify_connection_failure(*stage, message);
                assert_eq!(reason, expected, "{stage:?}: {message}");
                assert!(failure_allows_fallback(reason), "{stage:?}: {message}");
            }
            let reason = classify_connection_error(message);
            assert_ne!(reason, FAILURE_UNKNOWN, "{message}");
            assert!(failure_allows_fallback(reason), "{message}");
        }
    }

    #[test]
    fn failed_to_connect_trailing_reason_controls_classification() {
        for message in [
            "Failed to connect to tls-relay.example.com:21117: tls handshake failed",
            "Failed to connect to relay.example:21117: SSL negotiation failed",
            "Failed to connect to relay.example:21117: TLS handshake failed: Connection refused",
        ] {
            for stage in [
                ConnectionFailureStage::Dial,
                ConnectionFailureStage::Signaling,
                ConnectionFailureStage::Transport,
            ] {
                let reason = classify_connection_failure(stage, message);
                assert_eq!(reason, FAILURE_UNKNOWN, "{stage:?}: {message}");
                assert!(!failure_allows_fallback(reason), "{stage:?}: {message}");
            }
            let reason = classify_connection_error(message);
            assert_eq!(reason, FAILURE_UNKNOWN, "{message}");
            assert!(!failure_allows_fallback(reason), "{message}");
            let err = tag_stage(
                ConnectionFailureStage::Transport,
                anyhow::anyhow!("{message}"),
            );
            assert_eq!(classify_anyhow(&err), FAILURE_UNKNOWN, "{message}");
        }

        let refused =
            "Failed to connect to relay.example.com:21117: Connection refused";
        for stage in [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
        ] {
            let reason = classify_connection_failure(stage, refused);
            assert_eq!(reason, FAILURE_REFUSED, "{stage:?}");
            assert!(failure_allows_fallback(reason));
        }
        assert_eq!(classify_connection_error(refused), FAILURE_REFUSED);
    }

    #[test]
    fn failed_to_connect_decryption_error_is_terminal_unknown() {
        let message = "Failed to connect to relay.example:21117: decryption error";
        for stage in [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
        ] {
            let reason = classify_connection_failure(stage, message);
            assert_eq!(reason, FAILURE_UNKNOWN, "{stage:?}: {message}");
            assert!(!failure_allows_fallback(reason), "{stage:?}: {message}");
        }
        let reason = classify_connection_error(message);
        assert_eq!(reason, FAILURE_UNKNOWN, "{message}");
        assert!(!failure_allows_fallback(reason), "{message}");
        let err = tag_stage(
            ConnectionFailureStage::Transport,
            anyhow::anyhow!("{message}"),
        );
        assert_eq!(classify_anyhow(&err), FAILURE_UNKNOWN, "{message}");
    }

    #[test]
    fn failed_to_connect_with_prefix_key_mismatch_is_terminal() {
        let message = "Key mismatch: Failed to connect to relay.example:21117";
        for stage in [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
        ] {
            let reason = classify_connection_failure(stage, message);
            assert_eq!(reason, FAILURE_KEY_MISMATCH, "{stage:?}: {message}");
            assert!(!failure_allows_fallback(reason), "{stage:?}: {message}");
        }
        let reason = classify_connection_error(message);
        assert_eq!(reason, FAILURE_KEY_MISMATCH, "{message}");
        assert!(!failure_allows_fallback(reason), "{message}");
        let err = tag_stage(
            ConnectionFailureStage::Transport,
            anyhow::anyhow!("{message}"),
        );
        assert_eq!(classify_anyhow(&err), FAILURE_KEY_MISMATCH, "{message}");
    }

    #[test]
    fn failed_to_connect_scrubs_all_addresses_before_security_checks() {
        let message = "Failed to connect to relay.example:21117: Connection refused; \
                       Failed to connect to ssl-relay.example.com:21117";
        for stage in [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
        ] {
            let reason = classify_connection_failure(stage, message);
            assert_eq!(reason, FAILURE_REFUSED, "{stage:?}: {message}");
            assert!(failure_allows_fallback(reason), "{stage:?}: {message}");
        }
        let reason = classify_connection_error(message);
        assert_eq!(reason, FAILURE_REFUSED, "{message}");
        assert!(failure_allows_fallback(reason), "{message}");

        let insecure = "Failed to connect to relay.example:21117: insecure";
        for stage in [
            ConnectionFailureStage::Dial,
            ConnectionFailureStage::Signaling,
            ConnectionFailureStage::Transport,
        ] {
            let reason = classify_connection_failure(stage, insecure);
            assert_eq!(reason, FAILURE_INSECURE_REJECTED, "{stage:?}: {insecure}");
            assert!(!failure_allows_fallback(reason), "{stage:?}: {insecure}");
        }
    }

    #[test]
    fn relay_connect_context_never_hides_terminal_security_failures() {
        for (message, expected) in [
            ("Key mismatch", FAILURE_KEY_MISMATCH),
            ("insecure connection rejected", FAILURE_INSECURE_REJECTED),
            ("Password Required", FAILURE_AUTH_REQUIRED),
            (
                "Failed to secure tcp: unsupported cipher suite",
                FAILURE_UNKNOWN,
            ),
        ] {
            let err = Result::<(), anyhow::Error>::Err(anyhow::anyhow!("{message}"))
                .with_context(|| "Failed to connect to relay server")
                .unwrap_err();
            let err = tag_stage(ConnectionFailureStage::Transport, err);
            assert_eq!(classify_anyhow(&err), expected, "{message}");
            assert!(!failure_allows_fallback(expected), "{message}");
        }
    }

    #[test]
    fn relay_connect_wrapper_keeps_unknown_security_error_terminal() {
        let err = Result::<(), anyhow::Error>::Err(anyhow::anyhow!(
            "Failed to secure tcp: unsupported cipher suite"
        ))
        .with_context(|| "Failed to connect to relay server")
        .unwrap_err();
        let message = format!("Failed to connect via relay server: {}", err);
        let err = err.context(message);
        let err = tag_stage(ConnectionFailureStage::Transport, err);
        let message = format!("{}: Please try later", err);
        let err = rewrap(err, message);
        assert_eq!(classify_anyhow(&err), FAILURE_UNKNOWN);
        assert!(!failure_allows_fallback(FAILURE_UNKNOWN));
    }

    #[test]
    fn rewrap_preserves_display_and_cause_chain() {
        let err = relay_connect_error(
            ConnectionFailureStage::Transport,
            std::io::ErrorKind::ConnectionRefused,
            "Connection refused (os error 111)",
        );
        let wrapped = rewrap(
            err,
            "Failed to connect to relay server: Please try later".to_owned(),
        );
        assert_eq!(
            wrapped.to_string(),
            "Failed to connect to relay server: Please try later"
        );
        assert_eq!(classify_anyhow(&wrapped), FAILURE_REFUSED);
        assert_eq!(
            stage_of(&wrapped),
            Some(ConnectionFailureStage::Transport)
        );
    }

    #[test]
    fn staged_failure_source_is_the_inner_error() {
        let err = tag_stage(
            ConnectionFailureStage::Transport,
            anyhow::anyhow!("Connection refused (os error 111)"),
        );
        assert_eq!(err.to_string(), "Connection refused (os error 111)");
        let staged = err
            .downcast_ref::<StagedFailure>()
            .expect("outer error is StagedFailure");
        let source = std::error::Error::source(staged).expect("inner source");
        assert_eq!(source.to_string(), "Connection refused (os error 111)");
    }

    #[test]
    fn relay_http_error_wrapped_by_connect_context_is_unknown() {
        for context in [
            "Failed to connect to relay server",
            "Failed to connect via relay server",
        ] {
            let untagged = Result::<(), anyhow::Error>::Err(anyhow::anyhow!(
                "WebSocket error: HTTP error: 403 Forbidden"
            ))
            .with_context(|| context)
            .unwrap_err();
            assert_eq!(classify_anyhow(&untagged), FAILURE_UNKNOWN, "{context}");
            let err = tag_stage(ConnectionFailureStage::Transport, untagged);
            assert_eq!(classify_anyhow(&err), FAILURE_UNKNOWN, "{context}");
            assert!(!failure_allows_fallback(FAILURE_UNKNOWN), "{context}");
            let combined =
                format!("{context}: WebSocket error: HTTP error: 403 Forbidden");
            assert_eq!(
                classify_connection_error(&combined),
                FAILURE_UNKNOWN,
                "{combined}"
            );
        }
    }

    #[test]
    fn relay_context_keeps_generic_unknown_error_terminal() {
        for context in [
            "Failed to connect to relay server",
            "Failed to connect via relay server",
            "Failed to make direct connection to remote desktop",
        ] {
            let err = Result::<(), anyhow::Error>::Err(anyhow::anyhow!(
                "something unexpected happened"
            ))
            .with_context(|| context)
            .unwrap_err();
            let err = tag_stage(ConnectionFailureStage::Transport, err);
            assert_eq!(classify_anyhow(&err), FAILURE_UNKNOWN, "{context}");
            assert!(!failure_allows_fallback(FAILURE_UNKNOWN), "{context}");
        }
    }

    #[test]
    fn connect_wrappers_alone_never_allow_fallback() {
        for wrapper in [
            "Failed to connect via relay server",
            "Failed to connect to relay server",
            "Failed to make direct connection to remote desktop",
            "Failed to connect via relay server: Please try later",
        ] {
            assert_eq!(
                classify_connection_error(wrapper),
                FAILURE_UNKNOWN,
                "{wrapper}"
            );
            assert!(!failure_allows_fallback(FAILURE_UNKNOWN), "{wrapper}");
        }
    }

    #[test]
    fn outer_auth_challenge_does_not_mask_inner_key_mismatch() {
        for outer in ["2FA required", "verification code required"] {
            let err = Result::<(), anyhow::Error>::Err(anyhow::anyhow!("Key mismatch"))
                .with_context(|| outer)
                .unwrap_err();
            let err = tag_stage(ConnectionFailureStage::Auth, err);
            assert_eq!(classify_anyhow(&err), FAILURE_KEY_MISMATCH, "{outer}");
            assert!(!failure_allows_fallback(FAILURE_KEY_MISMATCH), "{outer}");
        }
    }

    #[test]
    fn create_relay_style_tcp_errors_stay_retryable() {
        for (message, expected) in [
            ("Connection refused (os error 111)", FAILURE_REFUSED),
            ("Connection timed out", FAILURE_CONNECT_TIMEOUT),
            ("Network is unreachable", FAILURE_UNREACHABLE),
        ] {
            let err = Result::<(), anyhow::Error>::Err(anyhow::anyhow!("{message}"))
                .with_context(|| "Failed to connect to relay server")
                .unwrap_err();
            let err = err.context("Failed to connect via relay server: Please try later");
            let err = tag_stage(ConnectionFailureStage::Transport, err);
            assert_eq!(classify_anyhow(&err), expected, "{message}");
            assert!(failure_allows_fallback(expected), "{message}");
        }
    }
}
