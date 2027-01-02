use dbus::{
    arg::{IterAppend, RefArg},
    blocking::{BlockingSender, Connection},
    channel::Channel,
    Message, Signature,
};
use hbb_common::{libc, log, tokio::sync::OwnedMutexGuard};
use serde_derive::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    ffi::OsStr,
    fs::{File, OpenOptions},
    io::{ErrorKind, Read, Write},
    os::unix::{
        ffi::OsStrExt,
        fs::{MetadataExt, OpenOptionsExt},
        io::{AsRawFd, FromRawFd},
        net::UnixStream,
    },
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU8, Ordering},
        mpsc::{Receiver, Sender, SyncSender},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

pub const PRESETS: &[u32] = &[100, 125, 150, 175, 200];

const DISPLAYCONFIG_SERVICE: &str = "org.gnome.Mutter.DisplayConfig";
const DISPLAYCONFIG_PATH: &str = "/org/gnome/Mutter/DisplayConfig";
const DISPLAYCONFIG_INTERFACE: &str = "org.gnome.Mutter.DisplayConfig";
const DBUS_DAEMON_SERVICE: &str = "org.freedesktop.DBus";
const DBUS_DAEMON_PATH: &str = "/org/freedesktop/DBus";
const DBUS_DAEMON_INTERFACE: &str = "org.freedesktop.DBus";
const DBUS_TIMEOUT: Duration = Duration::from_secs(2);
const LOGINCTL_TIMEOUT: Duration = Duration::from_secs(2);
const NO_REPLY_BARRIER_ATTEMPTS: u32 = 2;
const RECORD_VERSION: u32 = 2;
const RECORD_FILE: &str = "rustdesk-display-scale.json";
const LOCK_FILE: &str = "rustdesk-display-scale.lock";

const STARTUP_PENDING: u8 = 0;
const STARTUP_COMMITTING: u8 = 1;
const STARTUP_CANCELLED: u8 = 2;
const STARTUP_DONE: u8 = 3;

struct StartupGate {
    state: AtomicU8,
}

impl StartupGate {
    fn new() -> Self {
        Self {
            state: AtomicU8::new(STARTUP_PENDING),
        }
    }

    fn is_cancelled(&self) -> bool {
        self.state.load(Ordering::SeqCst) == STARTUP_CANCELLED
    }

    fn try_commit(&self) -> bool {
        self.state
            .compare_exchange(
                STARTUP_PENDING,
                STARTUP_COMMITTING,
                Ordering::SeqCst,
                Ordering::SeqCst,
            )
            .is_ok()
    }

    fn cancel_if_pending(&self) -> bool {
        self.state
            .compare_exchange(
                STARTUP_PENDING,
                STARTUP_CANCELLED,
                Ordering::SeqCst,
                Ordering::SeqCst,
            )
            .is_ok()
    }

    fn finish(&self) {
        match self.state.load(Ordering::SeqCst) {
            STARTUP_PENDING => {
                let _ = self.state.compare_exchange(
                    STARTUP_PENDING,
                    STARTUP_DONE,
                    Ordering::SeqCst,
                    Ordering::SeqCst,
                );
            }
            STARTUP_COMMITTING => {
                let _ = self.state.compare_exchange(
                    STARTUP_COMMITTING,
                    STARTUP_DONE,
                    Ordering::SeqCst,
                    Ordering::SeqCst,
                );
            }
            _ => {}
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ApplyOutcome {
    Applied,
    AlreadyApplied,
    Released,
    Noop,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Mode {
    pub mode_id: String,
    pub width: i32,
    pub height: i32,
    pub refresh_rate: f64,
    pub supported_scales: Vec<f64>,
    pub is_current: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PhysicalMonitor {
    pub connector: String,
    pub vendor: String,
    pub product: String,
    pub serial: String,
    pub modes: Vec<Mode>,
    pub underscanning: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MonitorKey {
    pub connector: String,
    pub vendor: String,
    pub product: String,
    pub serial: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct LogicalMonitor {
    pub x: i32,
    pub y: i32,
    pub scale: f64,
    pub transform: u32,
    pub primary: bool,
    pub monitors: Vec<MonitorKey>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct DisplayState {
    pub serial: u32,
    pub monitors: Vec<PhysicalMonitor>,
    pub logical_monitors: Vec<LogicalMonitor>,
    pub global_scale_required: bool,
    pub supports_changing_layout_mode: bool,
    pub layout_mode: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MonitorLayout {
    pub connector: String,
    pub vendor: String,
    pub product: String,
    pub serial: String,
    pub mode_id: String,
    pub underscanning: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LogicalLayout {
    pub x: i32,
    pub y: i32,
    #[serde(with = "scale_bits")]
    pub scale: f64,
    pub transform: u32,
    pub primary: bool,
    pub monitors: Vec<MonitorLayout>,
}

mod scale_bits {
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S>(value: &f64, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        serializer.serialize_u64(value.to_bits())
    }

    pub fn deserialize<'de, D>(deserializer: D) -> Result<f64, D::Error>
    where
        D: Deserializer<'de>,
    {
        let bits = u64::deserialize(deserializer)?;
        Ok(f64::from_bits(bits))
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LayoutFingerprint {
    pub logical_monitors: Vec<LogicalLayout>,
    #[serde(default)]
    pub layout_mode: Option<u32>,
}

#[derive(Clone, Debug, PartialEq)]
struct ApplyMonitor {
    connector: String,
    vendor: String,
    product: String,
    serial: String,
    mode_id: String,
    underscanning: Option<bool>,
}

#[derive(Clone, Debug, PartialEq)]
struct ApplyLogicalMonitor {
    x: i32,
    y: i32,
    scale: f64,
    transform: u32,
    primary: bool,
    monitors: Vec<ApplyMonitor>,
}

#[derive(Clone, Debug)]
struct ApplyPlan {
    logical_monitors: Vec<ApplyLogicalMonitor>,
    include_layout_mode: bool,
    layout_mode: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EndpointIdentity {
    pub uid: u32,
    pub bus_id: String,
    pub mutter_owner: String,
    pub logind_session: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct AppliedScale {
    pub layout: LayoutFingerprint,
    pub target_pct: u32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PendingScale {
    pub layout: LayoutFingerprint,
    pub target_pct: u32,
    #[serde(default)]
    pub owner: Option<Owner>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Owner {
    pub conn_id: i32,
    pub session_key: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum OwnerRelation {
    Current,
    Takeover,
    Stale,
    Other,
}

impl Owner {
    fn relation(&self, conn_id: i32, session_key: Option<&str>) -> OwnerRelation {
        if conn_id == self.conn_id {
            return OwnerRelation::Current;
        }
        let same_session = match (self.session_key.as_deref(), session_key) {
            (Some(owner_key), Some(caller_key)) => {
                !owner_key.is_empty() && owner_key == caller_key
            }
            _ => false,
        };
        if same_session {
            if conn_id > self.conn_id {
                OwnerRelation::Takeover
            } else {
                OwnerRelation::Stale
            }
        } else {
            OwnerRelation::Other
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum RestoreTarget {
    Restore(LayoutFingerprint),
    AlreadyBaseline,
    SkipExternalChange,
    NoBaseline,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ScaleState {
    pub baseline: Option<LayoutFingerprint>,
    pub last_confirmed: Option<AppliedScale>,
    pub pending: Option<PendingScale>,
    pub owner: Option<Owner>,
}

impl ScaleState {
    pub fn is_empty(&self) -> bool {
        self.baseline.is_none()
            && self.last_confirmed.is_none()
            && self.pending.is_none()
            && self.owner.is_none()
    }

    fn next_owner(&self, conn_id: i32, session_key: Option<String>) -> Owner {
        Owner {
            conn_id,
            session_key,
        }
    }

    pub fn check_set_allowed(
        &self,
        conn_id: i32,
        session_key: Option<&str>,
    ) -> Result<(), String> {
        if let Some(owner) = &self.owner {
            if owner.relation(conn_id, session_key) == OwnerRelation::Stale {
                return Err(
                    "a newer connection for this session owns the display scale".to_owned(),
                );
            }
        }
        Ok(())
    }

    pub fn owner_can_release(&self, conn_id: i32, session_key: Option<&str>) -> bool {
        match &self.owner {
            Some(owner) => matches!(
                owner.relation(conn_id, session_key),
                OwnerRelation::Current | OwnerRelation::Takeover
            ),
            None => false,
        }
    }

    pub fn matches_applied_or_pending(&self, current: &LayoutFingerprint) -> bool {
        self.last_confirmed
            .as_ref()
            .map_or(false, |confirmed| &confirmed.layout == current)
            || self
                .pending
                .as_ref()
                .map_or(false, |pending| &pending.layout == current)
    }

    pub fn reconcile_current(&mut self, current: &LayoutFingerprint) -> bool {
        let matches_baseline = self.baseline.as_ref().map_or(false, |b| b == current);
        let matches_confirmed = self
            .last_confirmed
            .as_ref()
            .map_or(false, |confirmed| &confirmed.layout == current);
        let matches_pending = self
            .pending
            .as_ref()
            .map_or(false, |pending| &pending.layout == current);

        if matches_pending {
            if let Some(pending) = self.pending.take() {
                self.last_confirmed = Some(AppliedScale {
                    layout: pending.layout,
                    target_pct: pending.target_pct,
                });
                if let Some(owner) = pending.owner {
                    self.owner = Some(owner);
                }
            }
            return true;
        }
        if matches_confirmed {
            return self.pending.take().is_some();
        }
        if matches_baseline {
            if !self.is_empty() {
                self.clear();
                return true;
            }
            return false;
        }
        if !self.is_empty() {
            self.clear();
            return true;
        }
        false
    }

    pub fn is_at_confirmed(&self, target_pct: u32, current: &LayoutFingerprint) -> bool {
        self.pending.is_none()
            && self
                .last_confirmed
                .as_ref()
                .map_or(false, |confirmed| {
                    confirmed.target_pct == target_pct && &confirmed.layout == current
                })
    }

    pub fn record_idempotent_owner(&mut self, conn_id: i32, session_key: Option<String>) {
        self.owner = Some(self.next_owner(conn_id, session_key));
        self.pending = None;
    }

    pub fn live_matches_apply_target(
        &mut self,
        conn_id: i32,
        session_key: Option<String>,
        current: &LayoutFingerprint,
        intended: &LayoutFingerprint,
    ) -> Option<ApplyOutcome> {
        if intended != current {
            return None;
        }
        if self.matches_applied_or_pending(current) {
            self.record_idempotent_owner(conn_id, session_key);
            Some(ApplyOutcome::AlreadyApplied)
        } else {
            Some(ApplyOutcome::Noop)
        }
    }

    pub fn release_plan(
        &self,
        conn_id: i32,
        session_key: Option<&str>,
        current: &LayoutFingerprint,
    ) -> Option<RestoreTarget> {
        if !self.owner_can_release(conn_id, session_key) {
            return None;
        }
        Some(self.restore_target(current, true))
    }

    pub fn prepare_pending(
        &mut self,
        conn_id: i32,
        session_key: Option<String>,
        target_pct: u32,
        current: &LayoutFingerprint,
        intended: &LayoutFingerprint,
    ) {
        if self.baseline.is_none() {
            self.baseline = Some(current.clone());
        }
        let owner = self.next_owner(conn_id, session_key);
        self.pending = Some(PendingScale {
            layout: intended.clone(),
            target_pct,
            owner: Some(owner),
        });
    }

    pub fn confirm_pending(&mut self, conn_id: i32, session_key: Option<String>) {
        if let Some(pending) = self.pending.take() {
            self.owner = pending
                .owner
                .or_else(|| Some(self.next_owner(conn_id, session_key)));
            self.last_confirmed = Some(AppliedScale {
                layout: pending.layout,
                target_pct: pending.target_pct,
            });
        } else {
            self.owner = Some(self.next_owner(conn_id, session_key));
        }
    }

    pub fn fail_pending(&mut self) {
        self.pending = None;
        if self.last_confirmed.is_none() {
            self.baseline = None;
            self.owner = None;
        }
    }

    pub fn restore_target(
        &self,
        current: &LayoutFingerprint,
        endpoint_matches: bool,
    ) -> RestoreTarget {
        let Some(baseline) = self.baseline.clone() else {
            return RestoreTarget::NoBaseline;
        };
        if !endpoint_matches {
            return RestoreTarget::SkipExternalChange;
        }
        if baseline == *current {
            return RestoreTarget::AlreadyBaseline;
        }
        if self.matches_applied_or_pending(current) {
            RestoreTarget::Restore(baseline)
        } else {
            RestoreTarget::SkipExternalChange
        }
    }

    pub fn clear(&mut self) {
        self.baseline = None;
        self.last_confirmed = None;
        self.pending = None;
        self.owner = None;
    }

    pub fn drop_cross_process_owner_conn_id(&mut self) {
        if let Some(owner) = &mut self.owner {
            owner.conn_id = 0;
        }
        if let Some(pending) = &mut self.pending {
            if let Some(owner) = &mut pending.owner {
                owner.conn_id = 0;
            }
        }
    }
}

fn match_supported_scale_in_sets(target_pct: u32, scale_sets: &[&[f64]]) -> Option<f64> {
    if !PRESETS.contains(&target_pct) {
        return None;
    }
    let (first, rest) = scale_sets.split_first()?;
    let target_quarter = (target_pct / 25) as i32;
    let target = target_pct as f64;
    let mut best: Option<(f64, f64)> = None;
    for &scale in *first {
        if !scale.is_finite() || scale <= 0.0 {
            continue;
        }
        if (scale * 4.0).round() as i32 != target_quarter {
            continue;
        }
        let distance = (scale * 100.0 - target).abs();
        if distance > 10.0 {
            continue;
        }
        if !rest
            .iter()
            .all(|set| set.iter().any(|&other| other.to_bits() == scale.to_bits()))
        {
            continue;
        }
        let replace = match best {
            None => true,
            Some((best_distance, _)) => distance < best_distance,
        };
        if replace {
            best = Some((distance, scale));
        }
    }
    best.map(|(_, scale)| scale)
}

pub fn match_supported_scale(target_pct: u32, supported_scales: &[f64]) -> Option<f64> {
    match_supported_scale_in_sets(target_pct, &[supported_scales])
}

pub fn supported_presets_for_state(state: &DisplayState) -> Vec<u32> {
    let groups: Vec<&LogicalMonitor> = if state.global_scale_required {
        state.logical_monitors.iter().collect()
    } else {
        let primaries: Vec<&LogicalMonitor> = state
            .logical_monitors
            .iter()
            .filter(|logical| logical.primary)
            .collect();
        if primaries.len() != 1 {
            return Vec::new();
        }
        primaries
    };
    if groups.is_empty() {
        return Vec::new();
    }
    let mut scale_sets: Vec<&[f64]> = Vec::new();
    for group in &groups {
        if group.monitors.is_empty() {
            return Vec::new();
        }
        for key in &group.monitors {
            let Ok((_, mode)) = current_mode_for(state, key) else {
                return Vec::new();
            };
            scale_sets.push(mode.supported_scales.as_slice());
        }
    }
    let mut presets: Vec<u32> = Vec::new();
    for &percent in PRESETS {
        if match_supported_scale_in_sets(percent, &scale_sets).is_some() {
            presets.push(percent);
        }
    }
    presets
}

fn current_mode_for<'a>(
    state: &'a DisplayState,
    key: &MonitorKey,
) -> Result<(&'a PhysicalMonitor, &'a Mode), String> {
    let mut matched_monitors = state.monitors.iter().filter(|monitor| {
        monitor.connector == key.connector
            && monitor.vendor == key.vendor
            && monitor.product == key.product
            && monitor.serial == key.serial
    });
    let monitor = matched_monitors.next().ok_or_else(|| {
        format!(
            "physical monitor {} is missing from the current state",
            key.connector
        )
    })?;
    if matched_monitors.next().is_some() {
        return Err(format!(
            "physical monitor {} is ambiguous in the current state",
            key.connector
        ));
    }
    let mut current_modes = monitor.modes.iter().filter(|mode| mode.is_current);
    let mode = current_modes.next().ok_or_else(|| {
        format!(
            "physical monitor {} has no current mode",
            monitor.connector
        )
    })?;
    if current_modes.next().is_some() {
        return Err(format!(
            "physical monitor {} has multiple current modes",
            monitor.connector
        ));
    }
    Ok((monitor, mode))
}

fn canonicalize_monitors(monitors: &mut [MonitorLayout]) {
    monitors.sort_by(|a, b| {
        (
            a.connector.as_str(),
            a.vendor.as_str(),
            a.product.as_str(),
            a.serial.as_str(),
            a.mode_id.as_str(),
        )
            .cmp(&(
                b.connector.as_str(),
                b.vendor.as_str(),
                b.product.as_str(),
                b.serial.as_str(),
                b.mode_id.as_str(),
            ))
    });
}

fn canonicalize_logical_monitors(logical_monitors: &mut [LogicalLayout]) {
    logical_monitors.sort_by(|a, b| {
        let a_first = a
            .monitors
            .first()
            .map(|monitor| monitor.connector.as_str())
            .unwrap_or("");
        let b_first = b
            .monitors
            .first()
            .map(|monitor| monitor.connector.as_str())
            .unwrap_or("");
        (a.x, a.y, a.primary, a_first).cmp(&(b.x, b.y, b.primary, b_first))
    });
}

impl LayoutFingerprint {
    pub fn from_state(state: &DisplayState) -> Result<Self, String> {
        let mut logical_monitors = Vec::with_capacity(state.logical_monitors.len());
        for logical in &state.logical_monitors {
            if logical.monitors.is_empty() {
                return Err("logical monitor has no physical monitors".to_owned());
            }
            let mut monitors = Vec::with_capacity(logical.monitors.len());
            for key in &logical.monitors {
                let (monitor, mode) = current_mode_for(state, key)?;
                monitors.push(MonitorLayout {
                    connector: monitor.connector.clone(),
                    vendor: monitor.vendor.clone(),
                    product: monitor.product.clone(),
                    serial: monitor.serial.clone(),
                    mode_id: mode.mode_id.clone(),
                    underscanning: monitor.underscanning,
                });
            }
            canonicalize_monitors(&mut monitors);
            logical_monitors.push(LogicalLayout {
                x: logical.x,
                y: logical.y,
                scale: logical.scale,
                transform: logical.transform,
                primary: logical.primary,
                monitors,
            });
        }
        canonicalize_logical_monitors(&mut logical_monitors);
        Ok(Self {
            logical_monitors,
            layout_mode: state.layout_mode,
        })
    }
}

fn build_apply_config(state: &DisplayState, target_pct: u32) -> Result<ApplyPlan, String> {
    if !PRESETS.contains(&target_pct) {
        return Err(format!("unsupported display scale preset: {target_pct}%"));
    }
    if !supported_presets_for_state(state).contains(&target_pct) {
        return Err(format!(
            "display scale {target_pct}% is not supported by the current mode"
        ));
    }
    let global = state.global_scale_required;
    let mut matched_per_logical = Vec::with_capacity(state.logical_monitors.len());
    for logical in &state.logical_monitors {
        if logical.monitors.is_empty() {
            return Err("logical monitor has no physical monitors".to_owned());
        }
        let mut matched = Vec::with_capacity(logical.monitors.len());
        for key in &logical.monitors {
            matched.push(current_mode_for(state, key)?);
        }
        matched_per_logical.push(matched);
    }
    let global_scale = if global {
        let scale_sets: Vec<&[f64]> = matched_per_logical
            .iter()
            .flatten()
            .map(|(_, mode)| mode.supported_scales.as_slice())
            .collect();
        Some(
            match_supported_scale_in_sets(target_pct, &scale_sets).ok_or_else(|| {
                format!(
                    "display scale {target_pct}% is not supported by all active monitors"
                )
            })?,
        )
    } else {
        None
    };
    let mut logical_monitors = Vec::with_capacity(state.logical_monitors.len());
    for (logical, matched) in state.logical_monitors.iter().zip(matched_per_logical.iter()) {
        let scale = if let Some(scale) = global_scale {
            scale
        } else if logical.primary {
            let scale_sets: Vec<&[f64]> = matched
                .iter()
                .map(|(_, mode)| mode.supported_scales.as_slice())
                .collect();
            match_supported_scale_in_sets(target_pct, &scale_sets).ok_or_else(|| {
                format!(
                    "display scale {target_pct}% is not supported for this monitor group"
                )
            })?
        } else {
            logical.scale
        };
        let monitors = matched
            .iter()
            .map(|(monitor, mode)| ApplyMonitor {
                connector: monitor.connector.clone(),
                vendor: monitor.vendor.clone(),
                product: monitor.product.clone(),
                serial: monitor.serial.clone(),
                mode_id: mode.mode_id.clone(),
                underscanning: monitor.underscanning,
            })
            .collect();
        logical_monitors.push(ApplyLogicalMonitor {
            x: logical.x,
            y: logical.y,
            scale,
            transform: logical.transform,
            primary: logical.primary,
            monitors,
        });
    }
    Ok(ApplyPlan {
        logical_monitors,
        include_layout_mode: state.supports_changing_layout_mode,
        layout_mode: state.layout_mode,
    })
}

impl ApplyPlan {
    fn fingerprint(&self) -> LayoutFingerprint {
        let mut logical_monitors: Vec<LogicalLayout> = self
            .logical_monitors
            .iter()
            .map(|logical| {
                let mut monitors: Vec<MonitorLayout> = logical
                    .monitors
                    .iter()
                    .map(|monitor| MonitorLayout {
                        connector: monitor.connector.clone(),
                        vendor: monitor.vendor.clone(),
                        product: monitor.product.clone(),
                        serial: monitor.serial.clone(),
                        mode_id: monitor.mode_id.clone(),
                        underscanning: monitor.underscanning,
                    })
                    .collect();
                canonicalize_monitors(&mut monitors);
                LogicalLayout {
                    x: logical.x,
                    y: logical.y,
                    scale: logical.scale,
                    transform: logical.transform,
                    primary: logical.primary,
                    monitors,
                }
            })
            .collect();
        canonicalize_logical_monitors(&mut logical_monitors);
        LayoutFingerprint {
            logical_monitors,
            layout_mode: self.layout_mode,
        }
    }
}

fn plan_from_fingerprint(fingerprint: &LayoutFingerprint, state: &DisplayState) -> ApplyPlan {
    let logical_monitors = fingerprint
        .logical_monitors
        .iter()
        .map(|logical| ApplyLogicalMonitor {
            x: logical.x,
            y: logical.y,
            scale: logical.scale,
            transform: logical.transform,
            primary: logical.primary,
            monitors: logical
                .monitors
                .iter()
                .map(|monitor| ApplyMonitor {
                    connector: monitor.connector.clone(),
                    vendor: monitor.vendor.clone(),
                    product: monitor.product.clone(),
                    serial: monitor.serial.clone(),
                    mode_id: monitor.mode_id.clone(),
                    underscanning: monitor.underscanning,
                })
                .collect(),
        })
        .collect();
    ApplyPlan {
        logical_monitors,
        include_layout_mode: state.supports_changing_layout_mode,
        layout_mode: fingerprint.layout_mode.or(state.layout_mode),
    }
}

fn euid() -> u32 {
    unsafe { libc::geteuid() }
}

fn is_root_process() -> bool {
    crate::platform::is_root() || euid() == 0
}

fn verify_private_dir(path: &Path, euid: u32) -> bool {
    match std::fs::symlink_metadata(path) {
        Ok(metadata) => {
            metadata.file_type().is_dir()
                && metadata.uid() == euid
                && (metadata.mode() & 0o077) == 0
        }
        Err(_) => false,
    }
}

fn runtime_dir(euid: u32) -> Option<PathBuf> {
    if let Some(dir) = std::env::var_os("XDG_RUNTIME_DIR") {
        let path = PathBuf::from(dir);
        if verify_private_dir(&path, euid) {
            return Some(path);
        }
    }
    let fallback = PathBuf::from(format!("/run/user/{euid}"));
    if verify_private_dir(&fallback, euid) {
        Some(fallback)
    } else {
        None
    }
}

fn open_session_bus(euid: u32) -> Result<Connection, String> {
    let address = match std::env::var("DBUS_SESSION_BUS_ADDRESS") {
        Ok(address) if !address.trim().is_empty() => address,
        _ => {
            let dir = PathBuf::from(format!("/run/user/{euid}"));
            if !verify_private_dir(&dir, euid) {
                return Err(
                    "cannot verify the user runtime directory for the session bus".to_owned(),
                );
            }
            format!("unix:path=/run/user/{euid}/bus")
        }
    };
    let mut channel = Channel::open_private(&address)
        .map_err(|err| format!("failed to open the session bus: {err}"))?;
    channel
        .register()
        .map_err(|err| format!("failed to register with the session bus: {err}"))?;
    Ok(Connection::from(channel))
}

fn dbus_call<F>(
    conn: &Connection,
    destination: &str,
    path: &str,
    interface: &str,
    method: &str,
    append: F,
) -> Result<Message, String>
where
    F: FnOnce(&mut IterAppend<'_>),
{
    let mut message = Message::new_method_call(destination, path, interface, method)
        .map_err(|err| format!("failed to create {interface}.{method}: {err}"))?;
    {
        let mut iter = IterAppend::new(&mut message);
        append(&mut iter);
    }
    conn.send_with_reply_and_block(message, DBUS_TIMEOUT)
        .map_err(|err| format!("{interface}.{method} failed: {err}"))
}

fn read_string_reply(reply: &Message, method: &str) -> Result<String, String> {
    reply
        .iter_init()
        .read::<String>()
        .map_err(|err| format!("invalid {method} reply: {err}"))
}

fn read_path_reply(reply: &Message, method: &str) -> Result<dbus::Path<'static>, String> {
    reply
        .iter_init()
        .read::<dbus::Path<'static>>()
        .map_err(|err| format!("invalid {method} reply: {err}"))
}

fn get_bus_id(conn: &Connection) -> Result<String, String> {
    let reply = dbus_call(
        conn,
        DBUS_DAEMON_SERVICE,
        DBUS_DAEMON_PATH,
        DBUS_DAEMON_INTERFACE,
        "GetId",
        |_| {},
    )?;
    read_string_reply(&reply, "GetId")
}

fn get_name_owner(conn: &Connection, name: &str) -> Result<String, String> {
    let reply = dbus_call(
        conn,
        DBUS_DAEMON_SERVICE,
        DBUS_DAEMON_PATH,
        DBUS_DAEMON_INTERFACE,
        "GetNameOwner",
        |iter| {
            iter.append(name);
        },
    )?;
    read_string_reply(&reply, "GetNameOwner")
}

fn name_has_owner(conn: &Connection, name: &str) -> Result<bool, String> {
    let reply = dbus_call(
        conn,
        DBUS_DAEMON_SERVICE,
        DBUS_DAEMON_PATH,
        DBUS_DAEMON_INTERFACE,
        "NameHasOwner",
        |iter| {
            iter.append(name);
        },
    )?;
    reply
        .iter_init()
        .read::<bool>()
        .map_err(|err| format!("invalid NameHasOwner reply: {err}"))
}

fn get_connection_unix_user(conn: &Connection, name: &str) -> Result<u32, String> {
    let reply = dbus_call(
        conn,
        DBUS_DAEMON_SERVICE,
        DBUS_DAEMON_PATH,
        DBUS_DAEMON_INTERFACE,
        "GetConnectionUnixUser",
        |iter| {
            iter.append(name);
        },
    )?;
    reply
        .iter_init()
        .read::<u32>()
        .map_err(|err| format!("invalid GetConnectionUnixUser reply: {err}"))
}

fn get_connection_unix_process_id(conn: &Connection, name: &str) -> Result<u32, String> {
    let reply = dbus_call(
        conn,
        DBUS_DAEMON_SERVICE,
        DBUS_DAEMON_PATH,
        DBUS_DAEMON_INTERFACE,
        "GetConnectionUnixProcessID",
        |iter| {
            iter.append(name);
        },
    )?;
    reply
        .iter_init()
        .read::<u32>()
        .map_err(|err| format!("invalid GetConnectionUnixProcessID reply: {err}"))
}

fn run_loginctl(args: &[&str]) -> Result<std::process::Output, String> {
    let mut child = std::process::Command::new(super::CMD_LOGINCTL.as_str())
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|err| format!("failed to run loginctl: {err}"))?;
    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();
    let stdout_reader = match std::thread::Builder::new()
        .name("display-scale-stdout".to_owned())
        .spawn(move || {
            let mut buffer: Vec<u8> = Vec::new();
            if let Some(mut pipe) = stdout_pipe {
                pipe.read_to_end(&mut buffer).map(|_| buffer)
            } else {
                Ok(buffer)
            }
        }) {
        Ok(reader) => reader,
        Err(err) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!(
                "failed to spawn loginctl stdout reader: {err}"
            ));
        }
    };
    let stderr_reader = match std::thread::Builder::new()
        .name("display-scale-stderr".to_owned())
        .spawn(move || {
            let mut buffer: Vec<u8> = Vec::new();
            if let Some(mut pipe) = stderr_pipe {
                pipe.read_to_end(&mut buffer).map(|_| buffer)
            } else {
                Ok(buffer)
            }
        }) {
        Ok(reader) => reader,
        Err(err) => {
            let _ = child.kill();
            let _ = child.wait();
            let _ = stdout_reader.join();
            return Err(format!(
                "failed to spawn loginctl stderr reader: {err}"
            ));
        }
    };
    let deadline = Instant::now() + LOGINCTL_TIMEOUT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    let _ = stdout_reader.join();
                    let _ = stderr_reader.join();
                    return Err("loginctl timed out".to_owned());
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(err) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = stdout_reader.join();
                let _ = stderr_reader.join();
                return Err(format!("failed to wait for loginctl: {err}"));
            }
        }
    };
    let stdout = stdout_reader
        .join()
        .map_err(|_| "failed to join loginctl stdout reader".to_owned())?
        .map_err(|err| format!("failed to read loginctl stdout: {err}"))?;
    let stderr = stderr_reader
        .join()
        .map_err(|_| "failed to join loginctl stderr reader".to_owned())?
        .map_err(|err| format!("failed to read loginctl stderr: {err}"))?;
    Ok(std::process::Output {
        status,
        stdout,
        stderr,
    })
}

fn loginctl_show_session_args(session: &str) -> [&str; 12] {
    [
        "show-session",
        "--all",
        "-p",
        "Class",
        "-p",
        "Type",
        "-p",
        "User",
        "-p",
        "Display",
        "--",
        session,
    ]
}

fn parse_loginctl_properties(output: &[u8]) -> HashMap<String, String> {
    let mut properties = HashMap::new();
    for line in String::from_utf8_lossy(output).lines() {
        if let Some((key, value)) = line.split_once('=') {
            properties.insert(key.trim().to_owned(), value.trim().to_owned());
        }
    }
    properties
}

fn loginctl_show_session(session: &str) -> Result<HashMap<String, String>, String> {
    let output = run_loginctl(&loginctl_show_session_args(session))?;
    if !output.status.success() {
        return Err(format!(
            "loginctl show-session exited with {}",
            output.status
        ));
    }
    Ok(parse_loginctl_properties(&output.stdout))
}

fn list_logind_sessions() -> Result<Vec<(String, u32)>, String> {
    let output = run_loginctl(&["list-sessions", "--no-legend"])?;
    if !output.status.success() {
        return Err(format!(
            "loginctl list-sessions exited with {}",
            output.status
        ));
    }
    let mut sessions: Vec<(String, u32)> = Vec::new();
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        if line.trim().is_empty() {
            continue;
        }
        let mut parts = line.split_whitespace();
        let Some(session) = parts.next() else {
            continue;
        };
        let Some(uid) = parts.next() else {
            return Err("unexpected loginctl list-sessions output".to_owned());
        };
        let uid = uid.parse::<u32>().map_err(|_| {
            format!("invalid user id in loginctl list-sessions output: {uid}")
        })?;
        sessions.push((session.to_owned(), uid));
    }
    Ok(sessions)
}

fn session_is_greeter(properties: &HashMap<String, String>) -> bool {
    properties
        .get("Class")
        .map_or(false, |class| class == "greeter")
}

fn session_is_graphical(properties: &HashMap<String, String>) -> bool {
    matches!(
        properties.get("Type").map(String::as_str),
        Some("wayland") | Some("x11")
    )
}

fn session_user_uid(properties: &HashMap<String, String>) -> Option<u32> {
    properties
        .get("User")
        .and_then(|uid| uid.parse::<u32>().ok())
}

fn detect_logind_graphical_session(euid: u32) -> Result<String, String> {
    let explicit = std::env::args_os().skip(1).find_map(|arg| {
        arg.to_str()
            .and_then(|arg| arg.strip_prefix(super::LOGIND_SESSION_ARG))
            .map(str::to_owned)
    });
    if let Some(ref session) = explicit {
        if session.is_empty() {
            return Err("display scale is not available in a greeter session".to_owned());
        }
        let properties = loginctl_show_session(session)?;
        if session_is_greeter(&properties) {
            return Err("display scale is not available in a greeter session".to_owned());
        }
        if session_user_uid(&properties) != Some(euid) {
            return Err("logind session belongs to another user".to_owned());
        }
        if !session_is_graphical(&properties) {
            return Err("display scale requires a graphical logind session".to_owned());
        }
    }
    let sessions = list_logind_sessions()?;
    let mut graphical: Vec<String> = Vec::new();
    let mut saw_greeter = false;
    for (session, uid) in sessions {
        if uid != euid {
            continue;
        }
        let properties = loginctl_show_session(&session)?;
        if session_is_greeter(&properties) {
            saw_greeter = true;
            continue;
        }
        if session_user_uid(&properties) != Some(euid) {
            return Err(
                "logind session user does not match the display scale user".to_owned(),
            );
        }
        if session_is_graphical(&properties) {
            graphical.push(session);
        }
    }
    if let Some(session) = explicit {
        if !graphical.iter().any(|known| known == &session) {
            graphical.push(session);
        }
    } else if let Some(session) = env_utf8("XDG_SESSION_ID")? {
        if !session.is_empty() {
            let properties = loginctl_show_session(&session)?;
            if session_is_greeter(&properties) {
                return Err(
                    "display scale is not available in a greeter session".to_owned(),
                );
            }
            if session_user_uid(&properties) != Some(euid) {
                return Err("logind session belongs to another user".to_owned());
            }
            if session_is_graphical(&properties)
                && !graphical.iter().any(|known| known == &session)
            {
                graphical.push(session);
            }
        }
    }
    match graphical.len() {
        0 if saw_greeter => Err("display scale is not available in a greeter session".to_owned()),
        0 => Err("display scale requires a verified graphical logind session".to_owned()),
        1 => graphical.into_iter().next().ok_or_else(|| {
            "display scale requires a verified graphical logind session".to_owned()
        }),
        _ => Err(
            "multiple graphical sessions for this user; refusing ambiguous display scale ownership"
                .to_owned(),
        ),
    }
}

fn parse_proc_environ(contents: &[u8]) -> HashMap<String, String> {
    let mut env = HashMap::new();
    for entry in contents.split(|byte| *byte == 0) {
        if entry.is_empty() {
            continue;
        }
        if let Some(eq) = entry.iter().position(|byte| *byte == b'=') {
            if let (Ok(key), Ok(value)) = (
                std::str::from_utf8(&entry[..eq]),
                std::str::from_utf8(&entry[eq + 1..]),
            ) {
                let _ = env.insert(key.to_owned(), value.to_owned());
            }
        }
    }
    env
}

fn env_utf8(name: &str) -> Result<Option<String>, String> {
    match std::env::var_os(name) {
        None => Ok(None),
        Some(value) => value
            .into_string()
            .map(Some)
            .map_err(|_| format!("environment variable {name} is not valid UTF-8")),
    }
}

fn resolve_wayland_socket_path(
    wayland_display: Option<&OsStr>,
    runtime_dir: Option<&Path>,
) -> Result<PathBuf, String> {
    let display = wayland_display
        .ok_or_else(|| "WAYLAND_DISPLAY is not set".to_owned())?
        .to_str()
        .ok_or_else(|| "WAYLAND_DISPLAY is not valid UTF-8".to_owned())?;
    if display.is_empty() {
        return Err("WAYLAND_DISPLAY is empty".to_owned());
    }
    let path = PathBuf::from(display);
    if path.is_absolute() {
        Ok(path)
    } else {
        let dir = runtime_dir.ok_or_else(|| {
            "no verified user runtime directory is available for the Wayland socket".to_owned()
        })?;
        Ok(dir.join(path))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct SocketPeerCreds {
    pid: libc::pid_t,
    uid: u32,
}

fn read_socket_peer_creds(stream: &UnixStream) -> Result<SocketPeerCreds, String> {
    let mut cred = libc::ucred {
        pid: 0,
        uid: 0,
        gid: 0,
    };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            &mut cred as *mut libc::ucred as *mut libc::c_void,
            &mut len,
        )
    };
    if rc != 0 {
        return Err(format!(
            "failed to read Wayland socket peer credentials: {}",
            std::io::Error::last_os_error()
        ));
    }
    if len as usize != std::mem::size_of::<libc::ucred>() {
        return Err("unexpected Wayland socket peer credential size".to_owned());
    }
    Ok(SocketPeerCreds {
        pid: cred.pid,
        uid: cred.uid,
    })
}

fn parse_proc_cgroup_sessions(contents: &str) -> Vec<String> {
    let mut sessions: Vec<String> = Vec::new();
    for line in contents.lines() {
        for part in line.split('/') {
            if let Some(rest) = part.strip_prefix("session-") {
                if let Some(session) = rest.strip_suffix(".scope") {
                    if !session.is_empty()
                        && !sessions.iter().any(|known| known.as_str() == session)
                    {
                        sessions.push(session.to_owned());
                    }
                }
            }
        }
    }
    sessions
}

fn is_systemd_session_slice_user_service(cgroup_contents: &str, euid: u32) -> bool {
    let user_slice = format!("/user.slice/user-{euid}.slice/");
    let session_slice = format!("/user@{euid}.service/session.slice/");
    cgroup_contents.lines().any(|line| {
        let path = line.splitn(3, ':').nth(2).unwrap_or("");
        path.contains(user_slice.as_str())
            && path.contains(session_slice.as_str())
            && path.ends_with(".service")
    })
}

fn is_exact_gnome_shell_x11_user_service(cgroup_contents: &str, euid: u32) -> bool {
    let expected = format!(
        "/user.slice/user-{euid}.slice/user@{euid}.service/session.slice/org.gnome.Shell@x11.service"
    );
    cgroup_contents.lines().any(|line| {
        let path = line.splitn(3, ':').nth(2).unwrap_or("");
        path == expected
    })
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum LogindSessionLookup {
    Session(String),
    NoSessionForPid,
    Failed(String),
}

#[allow(clippy::too_many_arguments)]
fn verify_mutter_binding(
    euid: u32,
    expected_session: &str,
    session_type: &str,
    mutter_pid: u32,
    cgroup_contents: &str,
    mutter_environ: &[u8],
    current_display: Option<&str>,
    expected_session_display: Option<&str>,
    unique_x11_session: bool,
    logind_session: &LogindSessionLookup,
    peer_creds: Option<SocketPeerCreds>,
) -> Result<(), String> {
    if mutter_pid == 0 {
        return Err("invalid Mutter process id".to_owned());
    }
    if expected_session.is_empty() {
        return Err("display scale requires a verified graphical logind session".to_owned());
    }
    for session in parse_proc_cgroup_sessions(cgroup_contents) {
        if session.as_str() != expected_session {
            return Err("Mutter runs in a different logind session".to_owned());
        }
    }
    let mutter_env = parse_proc_environ(mutter_environ);
    if let Some(session) = mutter_env.get("XDG_SESSION_ID") {
        if !session.is_empty() && session.as_str() != expected_session {
            return Err("Mutter environment belongs to a different logind session".to_owned());
        }
    }
    match session_type {
        "wayland" => {
            let creds = peer_creds.ok_or_else(|| {
                "cannot verify the Wayland socket owner credentials".to_owned()
            })?;
            if creds.uid != euid {
                return Err("the Wayland socket is owned by another user".to_owned());
            }
            if creds.pid != mutter_pid as libc::pid_t {
                return Err(
                    "the Mutter display configuration owner does not own the Wayland socket"
                        .to_owned(),
                );
            }
            match logind_session {
                LogindSessionLookup::Session(session) => {
                    if session.as_str() != expected_session {
                        return Err(
                            "Mutter belongs to a different logind session".to_owned()
                        );
                    }
                }
                LogindSessionLookup::NoSessionForPid => {
                    if !is_systemd_session_slice_user_service(cgroup_contents, euid) {
                        return Err(
                            "Mutter has no logind session and is not a systemd session.slice user service"
                                .to_owned(),
                        );
                    }
                }
                LogindSessionLookup::Failed(err) => {
                    return Err(format!(
                        "cannot verify the Mutter logind session: {err}"
                    ));
                }
            }
            if current_display.map_or(true, |display| display.is_empty()) {
                return Err(
                    "cannot verify the managed desktop's WAYLAND_DISPLAY endpoint".to_owned(),
                );
            }
            Ok(())
        }
        "x11" => {
            match logind_session {
                LogindSessionLookup::Session(session) => {
                    if session.as_str() != expected_session {
                        return Err(
                            "cannot verify Mutter belongs to the managed logind session"
                                .to_owned(),
                        );
                    }
                }
                LogindSessionLookup::NoSessionForPid => {
                    if !is_exact_gnome_shell_x11_user_service(cgroup_contents, euid) {
                        return Err(
                            "Mutter has no logind session and is not the GNOME X11 session user service"
                                .to_owned(),
                        );
                    }
                    if !unique_x11_session {
                        return Err(
                            "cannot verify Mutter belongs to the managed logind session"
                                .to_owned(),
                        );
                    }
                }
                LogindSessionLookup::Failed(err) => {
                    return Err(format!(
                        "cannot verify the Mutter logind session: {err}"
                    ));
                }
            }
            let current_display = current_display.unwrap_or("");
            let mutter_display = mutter_env
                .get("DISPLAY")
                .map(String::as_str)
                .unwrap_or("");
            if current_display.is_empty() || mutter_display.is_empty() {
                return Err(
                    "cannot verify the managed desktop's DISPLAY endpoint".to_owned(),
                );
            }
            if current_display != mutter_display {
                return Err(
                    "Mutter's DISPLAY does not match the managed desktop".to_owned(),
                );
            }
            if matches!(logind_session, LogindSessionLookup::NoSessionForPid) {
                let expected_display = expected_session_display.unwrap_or("");
                if expected_display.is_empty() {
                    return Err(
                        "cannot verify the managed desktop's DISPLAY endpoint".to_owned(),
                    );
                }
                if current_display != expected_display {
                    return Err(
                        "Mutter's DISPLAY does not match the managed logind session"
                            .to_owned(),
                    );
                }
            } else if let Some(expected_display) = expected_session_display {
                if !expected_display.is_empty() && current_display != expected_display {
                    return Err(
                        "Mutter's DISPLAY does not match the managed logind session"
                            .to_owned(),
                    );
                }
            }
            Ok(())
        }
        _ => Err("display scale requires a graphical logind session".to_owned()),
    }
}

fn get_logind_session_for_pid(pid: u32) -> LogindSessionLookup {
    let conn = match Connection::new_system() {
        Ok(conn) => conn,
        Err(err) => {
            return LogindSessionLookup::Failed(format!(
                "failed to open the system bus for logind session verification: {err}"
            ))
        }
    };
    let mut message = match Message::new_method_call(
        "org.freedesktop.login1",
        "/org/freedesktop/login1",
        "org.freedesktop.login1.Manager",
        "GetSessionByPID",
    ) {
        Ok(message) => message,
        Err(err) => {
            return LogindSessionLookup::Failed(format!(
                "failed to create GetSessionByPID: {err}"
            ))
        }
    };
    {
        let mut iter = IterAppend::new(&mut message);
        iter.append(pid);
    }
    let reply = match conn.send_with_reply_and_block(message, DBUS_TIMEOUT) {
        Ok(reply) => reply,
        Err(err) => {
            if err.name() == Some("org.freedesktop.login1.NoSessionForPID") {
                return LogindSessionLookup::NoSessionForPid;
            }
            return LogindSessionLookup::Failed(format!(
                "org.freedesktop.login1.Manager.GetSessionByPID failed: {err}"
            ));
        }
    };
    let path = match read_path_reply(&reply, "GetSessionByPID") {
        Ok(path) => path,
        Err(err) => return LogindSessionLookup::Failed(err),
    };
    let reply = match dbus_call(
        &conn,
        "org.freedesktop.login1",
        &*path,
        "org.freedesktop.DBus.Properties",
        "Get",
        |iter| {
            iter.append("org.freedesktop.login1.Session");
            iter.append("Id");
        },
    ) {
        Ok(reply) => reply,
        Err(err) => return LogindSessionLookup::Failed(err),
    };
    let args: Vec<Box<dyn RefArg>> = reply.iter_init().collect();
    match args
        .first()
        .and_then(|value| value.as_str())
        .map(str::to_owned)
    {
        Some(id) if !id.is_empty() => LogindSessionLookup::Session(id),
        _ => LogindSessionLookup::Failed("invalid logind session Id reply".to_owned()),
    }
}

fn connect_unix_stream_nonblocking(path: &Path) -> Result<UnixStream, String> {
    let bytes = path.as_os_str().as_bytes();
    if bytes.is_empty() {
        return Err("the Wayland socket path is empty".to_owned());
    }
    if bytes.contains(&0) {
        return Err("the Wayland socket path contains a NUL byte".to_owned());
    }
    let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    if bytes.len() >= addr.sun_path.len() {
        return Err("the Wayland socket path is too long".to_owned());
    }
    addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
    for (dst, src) in addr.sun_path.iter_mut().zip(bytes.iter()) {
        *dst = *src as libc::c_char;
    }
    let path_offset = std::mem::size_of::<libc::sockaddr_un>() - addr.sun_path.len();
    let addr_len = (path_offset + bytes.len() + 1) as libc::socklen_t;
    let fd = unsafe {
        libc::socket(
            libc::AF_UNIX,
            libc::SOCK_STREAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
            0,
        )
    };
    if fd < 0 {
        return Err(format!(
            "failed to create the Wayland socket: {}",
            std::io::Error::last_os_error()
        ));
    }
    let rc = unsafe {
        libc::connect(
            fd,
            &addr as *const libc::sockaddr_un as *const libc::sockaddr,
            addr_len,
        )
    };
    if rc == 0 {
        return Ok(unsafe { UnixStream::from_raw_fd(fd) });
    }
    let err = std::io::Error::last_os_error();
    let errno = err.raw_os_error().unwrap_or(0);
    if errno == libc::EAGAIN || errno == libc::EWOULDBLOCK {
        unsafe { libc::close(fd) };
        return Err("the Wayland socket is temporarily unavailable".to_owned());
    }
    if errno == libc::EINPROGRESS {
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLOUT,
            revents: 0,
        };
        let poll_rc = unsafe { libc::poll(&mut pfd, 1, 200) };
        let mut so_error: libc::c_int = 0;
        let mut so_error_len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
        let opt_rc = if poll_rc > 0 {
            unsafe {
                libc::getsockopt(
                    fd,
                    libc::SOL_SOCKET,
                    libc::SO_ERROR,
                    &mut so_error as *mut libc::c_int as *mut libc::c_void,
                    &mut so_error_len,
                )
            }
        } else {
            -1
        };
        if poll_rc > 0 && opt_rc == 0 && so_error == 0 {
            return Ok(unsafe { UnixStream::from_raw_fd(fd) });
        }
        unsafe { libc::close(fd) };
        return Err(format!(
            "failed to connect to the Wayland socket: {}",
            if poll_rc <= 0 {
                "connection timed out".to_owned()
            } else if opt_rc == 0 && so_error != 0 {
                std::io::Error::from_raw_os_error(so_error).to_string()
            } else {
                std::io::Error::from_raw_os_error(libc::EIO).to_string()
            }
        ));
    }
    unsafe { libc::close(fd) };
    Err(format!("failed to connect to the Wayland socket: {err}"))
}

fn verify_mutter_process_binding(
    mutter_pid: u32,
    euid: u32,
    expected_session: &str,
    session_type: &str,
    expected_session_display: Option<&str>,
    unique_x11_session: bool,
) -> Result<(), String> {
    if mutter_pid == 0 {
        return Err("invalid Mutter process id".to_owned());
    }
    if expected_session.is_empty() {
        return Err("display scale requires a verified graphical logind session".to_owned());
    }
    let proc_dir = PathBuf::from(format!("/proc/{mutter_pid}"));
    let metadata = std::fs::metadata(&proc_dir)
        .map_err(|err| format!("cannot inspect the Mutter process: {err}"))?;
    if metadata.uid() != euid {
        return Err("the Mutter process belongs to another user".to_owned());
    }
    let cgroup = std::fs::read_to_string(proc_dir.join("cgroup"))
        .map_err(|err| format!("cannot read the Mutter process cgroup: {err}"))?;
    let environ = std::fs::read(proc_dir.join("environ"))
        .map_err(|err| format!("cannot read the Mutter process environment: {err}"))?;
    let logind_session = get_logind_session_for_pid(mutter_pid);
    match session_type {
        "wayland" => {
            let wayland_display = std::env::var_os("WAYLAND_DISPLAY");
            let runtime = runtime_dir(euid);
            let socket_path =
                resolve_wayland_socket_path(wayland_display.as_deref(), runtime.as_deref())?;
            let stream = connect_unix_stream_nonblocking(&socket_path)?;
            let peer = read_socket_peer_creds(&stream)?;
            drop(stream);
            let display = wayland_display.as_deref().and_then(|value| value.to_str());
            verify_mutter_binding(
                euid,
                expected_session,
                session_type,
                mutter_pid,
                &cgroup,
                &environ,
                display,
                expected_session_display,
                unique_x11_session,
                &logind_session,
                Some(peer),
            )
        }
        "x11" => {
            if std::env::var_os("WAYLAND_DISPLAY")
                .as_deref()
                .map_or(false, |value| !value.is_empty())
            {
                return Err(
                    "display scale X11 binding requires WAYLAND_DISPLAY to be unset"
                        .to_owned(),
                );
            }
            let display = env_utf8("DISPLAY")?;
            verify_mutter_binding(
                euid,
                expected_session,
                session_type,
                mutter_pid,
                &cgroup,
                &environ,
                display.as_deref(),
                expected_session_display,
                unique_x11_session,
                &logind_session,
                None,
            )
        }
        _ => Err("display scale requires a graphical logind session".to_owned()),
    }
}

fn verify_endpoint(conn: &Connection, euid: u32) -> Result<EndpointIdentity, String> {
    if is_root_process() {
        return Err("display scale is not available for the root server".to_owned());
    }
    if base::platform::linux::is_gdm_user(&crate::username()) {
        return Err("display scale is not available in a greeter session".to_owned());
    }
    let session = detect_logind_graphical_session(euid)?;
    let session_properties = loginctl_show_session(&session)?;
    if session_is_greeter(&session_properties)
        || session_user_uid(&session_properties) != Some(euid)
        || !session_is_graphical(&session_properties)
    {
        return Err("display scale requires a verified graphical logind session".to_owned());
    }
    let session_type = session_properties
        .get("Type")
        .map(String::as_str)
        .ok_or_else(|| "display scale requires a verified graphical logind session".to_owned())?;
    let logind_session = Some(session.clone());
    let bus_id = get_bus_id(conn)?;
    let mutter_owner = get_name_owner(conn, DISPLAYCONFIG_SERVICE)?;
    let owner_uid = get_connection_unix_user(conn, &mutter_owner)?;
    if owner_uid != euid {
        return Err(
            "the Mutter display configuration service is owned by another user".to_owned(),
        );
    }
    let mutter_pid = get_connection_unix_process_id(conn, &mutter_owner)?;
    let expected_session_display = session_properties.get("Display").map(String::as_str);
    verify_mutter_process_binding(
        mutter_pid,
        euid,
        &session,
        session_type,
        expected_session_display,
        true,
    )?;
    Ok(EndpointIdentity {
        uid: euid,
        bus_id,
        mutter_owner,
        logind_session,
    })
}

fn arg_bool(value: &dyn RefArg) -> Option<bool> {
    value.as_u64().map(|raw| raw != 0)
}

fn arg_u32(value: &dyn RefArg) -> Option<u32> {
    value.as_u64().and_then(|raw| u32::try_from(raw).ok())
}

fn arg_i32(value: &dyn RefArg) -> Option<i32> {
    value.as_i64().and_then(|raw| i32::try_from(raw).ok())
}

fn dict_pairs<'a>(dict: &'a dyn RefArg) -> Vec<(&'a str, &'a dyn RefArg)> {
    let mut pairs: Vec<(&'a str, &'a dyn RefArg)> = Vec::new();
    if let Some(mut iter) = dict.as_iter() {
        while let Some(key) = iter.next() {
            let Some(value) = iter.next() else {
                break;
            };
            if let Some(name) = key.as_str() {
                pairs.push((name, value));
            }
        }
    }
    pairs
}

fn dict_get<'a>(pairs: &[(&'a str, &'a dyn RefArg)], key: &str) -> Option<&'a dyn RefArg> {
    for (name, value) in pairs {
        if *name == key {
            return Some(*value);
        }
    }
    None
}

fn dict_bool(pairs: &[(&str, &dyn RefArg)], key: &str) -> Option<bool> {
    dict_get(pairs, key).and_then(arg_bool)
}

fn dict_u32(pairs: &[(&str, &dyn RefArg)], key: &str) -> Option<u32> {
    dict_get(pairs, key).and_then(arg_u32)
}

fn parse_modes(entry: &dyn RefArg) -> Result<Vec<Mode>, String> {
    let mut modes: Vec<Mode> = Vec::new();
    let iter = entry
        .as_iter()
        .ok_or_else(|| "invalid modes array".to_owned())?;
    for mode_entry in iter {
        let fields: Vec<&dyn RefArg> = mode_entry
            .as_iter()
            .ok_or_else(|| "invalid mode entry".to_owned())?
            .collect();
        if fields.len() != 7 {
            return Err(format!("unexpected mode field count {}", fields.len()));
        }
        let mode_id = fields[0]
            .as_str()
            .ok_or_else(|| "invalid mode id".to_owned())?
            .to_owned();
        let width = arg_i32(fields[1]).ok_or_else(|| "invalid mode width".to_owned())?;
        let height = arg_i32(fields[2]).ok_or_else(|| "invalid mode height".to_owned())?;
        let refresh_rate = fields[3]
            .as_f64()
            .ok_or_else(|| "invalid refresh rate".to_owned())?;
        let supported_scales = fields[5]
            .as_iter()
            .ok_or_else(|| "invalid supported scales".to_owned())?
            .filter_map(|scale| scale.as_f64())
            .collect();
        let properties = dict_pairs(fields[6]);
        let is_current = dict_bool(&properties, "is-current").unwrap_or(false);
        modes.push(Mode {
            mode_id,
            width,
            height,
            refresh_rate,
            supported_scales,
            is_current,
        });
    }
    Ok(modes)
}

fn parse_monitor(entry: &dyn RefArg) -> Result<PhysicalMonitor, String> {
    let fields: Vec<&dyn RefArg> = entry
        .as_iter()
        .ok_or_else(|| "invalid monitor entry".to_owned())?
        .collect();
    if fields.len() != 3 {
        return Err(format!(
            "unexpected monitor field count {}",
            fields.len()
        ));
    }
    let ids: Vec<&dyn RefArg> = fields[0]
        .as_iter()
        .ok_or_else(|| "invalid monitor id tuple".to_owned())?
        .collect();
    if ids.len() != 4 {
        return Err("invalid monitor id tuple length".to_owned());
    }
    let connector = ids[0]
        .as_str()
        .ok_or_else(|| "invalid monitor connector".to_owned())?
        .to_owned();
    let vendor = ids[1]
        .as_str()
        .ok_or_else(|| "invalid monitor vendor".to_owned())?
        .to_owned();
    let product = ids[2]
        .as_str()
        .ok_or_else(|| "invalid monitor product".to_owned())?
        .to_owned();
    let serial = ids[3]
        .as_str()
        .ok_or_else(|| "invalid monitor serial".to_owned())?
        .to_owned();
    let modes = parse_modes(fields[1])?;
    let properties = dict_pairs(fields[2]);
    let underscanning = dict_bool(&properties, "is-underscanning");
    Ok(PhysicalMonitor {
        connector,
        vendor,
        product,
        serial,
        modes,
        underscanning,
    })
}

fn parse_logical_monitor(entry: &dyn RefArg) -> Result<LogicalMonitor, String> {
    let fields: Vec<&dyn RefArg> = entry
        .as_iter()
        .ok_or_else(|| "invalid logical monitor entry".to_owned())?
        .collect();
    if fields.len() != 7 {
        return Err(format!(
            "unexpected logical monitor field count {}",
            fields.len()
        ));
    }
    let x = arg_i32(fields[0]).ok_or_else(|| "invalid logical monitor x".to_owned())?;
    let y = arg_i32(fields[1]).ok_or_else(|| "invalid logical monitor y".to_owned())?;
    let scale = fields[2]
        .as_f64()
        .ok_or_else(|| "invalid logical monitor scale".to_owned())?;
    let transform =
        arg_u32(fields[3]).ok_or_else(|| "invalid logical monitor transform".to_owned())?;
    let primary =
        arg_bool(fields[4]).ok_or_else(|| "invalid logical monitor primary flag".to_owned())?;
    let mut monitors: Vec<MonitorKey> = Vec::new();
    let member_iter = fields[5]
        .as_iter()
        .ok_or_else(|| "invalid logical monitor members".to_owned())?;
    for member in member_iter {
        let parts: Vec<&dyn RefArg> = member
            .as_iter()
            .ok_or_else(|| "invalid logical monitor member".to_owned())?
            .collect();
        if parts.len() != 4 {
            return Err("invalid logical monitor member tuple".to_owned());
        }
        monitors.push(MonitorKey {
            connector: parts[0]
                .as_str()
                .ok_or_else(|| "invalid monitor connector".to_owned())?
                .to_owned(),
            vendor: parts[1]
                .as_str()
                .ok_or_else(|| "invalid monitor vendor".to_owned())?
                .to_owned(),
            product: parts[2]
                .as_str()
                .ok_or_else(|| "invalid monitor product".to_owned())?
                .to_owned(),
            serial: parts[3]
                .as_str()
                .ok_or_else(|| "invalid monitor serial".to_owned())?
                .to_owned(),
        });
    }
    Ok(LogicalMonitor {
        x,
        y,
        scale,
        transform,
        primary,
        monitors,
    })
}

fn parse_current_state(reply: &Message) -> Result<DisplayState, String> {
    let args: Vec<Box<dyn RefArg>> = reply.iter_init().collect();
    if args.len() != 4 {
        return Err(format!(
            "GetCurrentState returned {} arguments instead of 4",
            args.len()
        ));
    }
    let serial = args[0]
        .as_u64()
        .and_then(|raw| u32::try_from(raw).ok())
        .ok_or_else(|| "invalid GetCurrentState serial".to_owned())?;
    let mut monitors: Vec<PhysicalMonitor> = Vec::new();
    let monitor_iter = args[1]
        .as_iter()
        .ok_or_else(|| "invalid monitors array".to_owned())?;
    for monitor in monitor_iter {
        monitors.push(parse_monitor(monitor)?);
    }
    let mut logical_monitors: Vec<LogicalMonitor> = Vec::new();
    let logical_iter = args[2]
        .as_iter()
        .ok_or_else(|| "invalid logical monitors array".to_owned())?;
    for logical in logical_iter {
        logical_monitors.push(parse_logical_monitor(logical)?);
    }
    let properties = dict_pairs(&args[3]);
    Ok(DisplayState {
        serial,
        monitors,
        logical_monitors,
        global_scale_required: dict_bool(&properties, "global-scale-required").unwrap_or(false),
        supports_changing_layout_mode: dict_bool(&properties, "supports-changing-layout-mode")
            .unwrap_or(false),
        layout_mode: dict_u32(&properties, "layout-mode"),
    })
}

fn get_current_state(conn: &Connection, destination: &str) -> Result<DisplayState, String> {
    let reply = dbus_call(
        conn,
        destination,
        DISPLAYCONFIG_PATH,
        DISPLAYCONFIG_INTERFACE,
        "GetCurrentState",
        |_| {},
    )?;
    parse_current_state(&reply)
}

fn get_apply_monitors_config_allowed(
    conn: &Connection,
    destination: &str,
) -> Result<bool, String> {
    let reply = dbus_call(
        conn,
        destination,
        DISPLAYCONFIG_PATH,
        "org.freedesktop.DBus.Properties",
        "Get",
        |iter| {
            iter.append(DISPLAYCONFIG_INTERFACE);
            iter.append("ApplyMonitorsConfigAllowed");
        },
    )?;
    let args: Vec<Box<dyn RefArg>> = reply.iter_init().collect();
    args.first()
        .and_then(|value| arg_bool(&**value))
        .ok_or_else(|| "invalid ApplyMonitorsConfigAllowed reply".to_owned())
}

#[derive(Debug)]
struct ApplyError {
    timeout: bool,
    stale_serial: bool,
    message: String,
}

fn is_stale_serial_error(name: &str, message: &str) -> bool {
    name == "org.freedesktop.DBus.Error.AccessDenied"
        && message.to_ascii_lowercase().contains("stale")
}

fn classify_dbus_error(err: dbus::Error) -> ApplyError {
    let name = err.name().unwrap_or("");
    let message = err.message().unwrap_or("");
    let lower = message.to_ascii_lowercase();
    let timeout = matches!(
        name,
        "org.freedesktop.DBus.Error.NoReply"
            | "org.freedesktop.DBus.Error.Timeout"
            | "org.freedesktop.DBus.Error.TimedOut"
            | "org.freedesktop.DBus.Error.Disconnected"
    ) || lower.contains("timeout")
        || lower.contains("timed out");
    let stale_serial = is_stale_serial_error(name, message);
    let detail = match (message.is_empty(), name.is_empty()) {
        (false, false) => format!("{message} ({name})"),
        (false, true) => message.to_owned(),
        (true, false) => name.to_owned(),
        (true, true) => "unknown D-Bus error".to_owned(),
    };
    ApplyError {
        timeout,
        stale_serial,
        message: detail,
    }
}

fn build_apply_message(
    destination: &str,
    serial: u32,
    method: u32,
    plan: &ApplyPlan,
) -> Result<Message, String> {
    let mut message = Message::new_method_call(
        destination,
        DISPLAYCONFIG_PATH,
        DISPLAYCONFIG_INTERFACE,
        "ApplyMonitorsConfig",
    )
    .map_err(|err| format!("failed to create ApplyMonitorsConfig: {err}"))?;
    {
        let mut iter = IterAppend::new(&mut message);
        iter.append(serial);
        iter.append(method);
        iter.append_array(&Signature::from("(iiduba(ssa{sv}))"), |iter| {
            for logical in &plan.logical_monitors {
                iter.append_struct(|iter| {
                    iter.append(logical.x);
                    iter.append(logical.y);
                    iter.append(logical.scale);
                    iter.append(logical.transform);
                    iter.append(logical.primary);
                    iter.append_array(&Signature::from("(ssa{sv})"), |iter| {
                        for monitor in &logical.monitors {
                            iter.append_struct(|iter| {
                                iter.append(monitor.connector.as_str());
                                iter.append(monitor.mode_id.as_str());
                                iter.append_dict(
                                    &Signature::from("s"),
                                    &Signature::from("v"),
                                    |iter| {
                                        if let Some(underscanning) = monitor.underscanning {
                                            iter.append_dict_entry(|iter| {
                                                iter.append("underscanning");
                                                iter.append_variant(
                                                    &Signature::from("b"),
                                                    |iter| {
                                                        iter.append(underscanning);
                                                    },
                                                );
                                            });
                                        }
                                    },
                                );
                            });
                        }
                    });
                });
            }
        });
        iter.append_dict(&Signature::from("s"), &Signature::from("v"), |iter| {
            if plan.include_layout_mode {
                if let Some(layout_mode) = plan.layout_mode {
                    iter.append_dict_entry(|iter| {
                        iter.append("layout-mode");
                        iter.append_variant(&Signature::from("u"), |iter| {
                            iter.append(layout_mode);
                        });
                    });
                }
            }
        });
    }
    Ok(message)
}

fn send_apply(
    conn: &Connection,
    destination: &str,
    serial: u32,
    method: u32,
    plan: &ApplyPlan,
) -> Result<(), ApplyError> {
    let message =
        build_apply_message(destination, serial, method, plan).map_err(|message| ApplyError {
            timeout: false,
            stale_serial: false,
            message,
        })?;
    conn.send_with_reply_and_block(message, DBUS_TIMEOUT)
        .map(|_| ())
        .map_err(classify_dbus_error)
}

enum BarrierResult {
    Confirmed(DisplayState),
    OwnerExited(String),
    Unconfirmed(String),
}

fn verify_owner_exited_on_fresh_bus<C, FOpen, FBusId, FHasOwner>(
    expected_bus_id: &str,
    destination: &str,
    open_bus: FOpen,
    get_id: FBusId,
    has_owner: FHasOwner,
) -> bool
where
    FOpen: FnOnce() -> Result<C, String>,
    FBusId: FnOnce(&C) -> Result<String, String>,
    FHasOwner: FnOnce(&C, &str) -> Result<bool, String>,
{
    if expected_bus_id.is_empty() || destination.is_empty() {
        return false;
    }
    let fresh = match open_bus() {
        Ok(fresh) => fresh,
        Err(_) => return false,
    };
    match get_id(&fresh) {
        Ok(id) if id == expected_bus_id => {}
        _ => return false,
    }
    matches!(has_owner(&fresh, destination), Ok(false))
}

fn owner_exited_via_fresh_bus(euid: u32, expected_bus_id: &str, destination: &str) -> bool {
    verify_owner_exited_on_fresh_bus(
        expected_bus_id,
        destination,
        || open_session_bus(euid),
        get_bus_id,
        name_has_owner,
    )
}

fn confirm_no_reply_barrier(
    conn: &Connection,
    destination: &str,
    euid: u32,
    expected_bus_id: &str,
) -> BarrierResult {
    let mut last_error = String::new();
    for _ in 0..NO_REPLY_BARRIER_ATTEMPTS {
        match get_current_state(conn, destination) {
            Ok(state) => return BarrierResult::Confirmed(state),
            Err(err) => last_error = err,
        }
    }
    match name_has_owner(conn, destination) {
        Ok(false) => {
            return BarrierResult::OwnerExited(format!(
                "Mutter unique owner {destination} exited after NoReply"
            ));
        }
        Ok(true) => {}
        Err(_) => {
            if owner_exited_via_fresh_bus(euid, expected_bus_id, destination) {
                return BarrierResult::OwnerExited(format!(
                    "Mutter unique owner {destination} exited after NoReply"
                ));
            }
        }
    }
    BarrierResult::Unconfirmed(last_error)
}

enum RestoreApplyOutcome {
    Restored,
    SkippedExternalChange,
    Cancelled,
    OwnerExitedNoReply(String),
    UnconfirmedNoReply {
        detail: String,
        guard: OwnedMutexGuard<()>,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PendingTimeoutObservation {
    Applied,
    NotApplied,
    Ambiguous,
    Unconfirmed,
}

fn classify_pending_timeout(
    state: &ScaleState,
    intended: &LayoutFingerprint,
    observed: Option<&LayoutFingerprint>,
) -> PendingTimeoutObservation {
    match observed {
        None => PendingTimeoutObservation::Unconfirmed,
        Some(observed) if observed == intended => PendingTimeoutObservation::Applied,
        Some(observed) => {
            let matches_prior = state
                .last_confirmed
                .as_ref()
                .map_or(false, |confirmed| &confirmed.layout == observed)
                || state
                    .baseline
                    .as_ref()
                    .map_or(false, |baseline| baseline == observed);
            if matches_prior {
                PendingTimeoutObservation::NotApplied
            } else {
                PendingTimeoutObservation::Ambiguous
            }
        }
    }
}

fn resolve_restore_no_reply(
    conn: &Connection,
    destination: &str,
    euid: u32,
    expected_bus_id: &str,
    target: &LayoutFingerprint,
    restore_state: &ScaleState,
    err: &ApplyError,
    guard: OwnedMutexGuard<()>,
) -> Result<RestoreApplyOutcome, String> {
    match confirm_no_reply_barrier(conn, destination, euid, expected_bus_id) {
        BarrierResult::Confirmed(state) => {
            let observed = LayoutFingerprint::from_state(&state)?;
            if observed == *target {
                Ok(RestoreApplyOutcome::Restored)
            } else if restore_state.matches_applied_or_pending(&observed) {
                Err(format!(
                    "display scale restore timed out without taking effect: {}",
                    err.message
                ))
            } else {
                Ok(RestoreApplyOutcome::SkippedExternalChange)
            }
        }
        BarrierResult::OwnerExited(detail) => {
            Ok(RestoreApplyOutcome::OwnerExitedNoReply(detail))
        }
        BarrierResult::Unconfirmed(detail) => Ok(RestoreApplyOutcome::UnconfirmedNoReply {
            detail,
            guard,
        }),
    }
}

enum CommitResult {
    Committed,
    Cancelled,
    Rejected(String),
    Failed(ApplyError),
    Timeout(ApplyError, OwnedMutexGuard<()>),
}

fn apply_layout_with_retry<G>(
    conn: &Connection,
    destination: &str,
    euid: u32,
    expected_bus_id: &str,
    mut state: DisplayState,
    target: &LayoutFingerprint,
    restore_state: &ScaleState,
    mut commit: G,
) -> Result<RestoreApplyOutcome, String>
where
    G: FnMut(&Connection, &str, u32, &ApplyPlan) -> CommitResult,
{
    let mut retried = false;
    loop {
        let plan = plan_from_fingerprint(target, &state);
        match send_apply(conn, destination, state.serial, 0, &plan) {
            Ok(()) => match commit(conn, destination, state.serial, &plan) {
                CommitResult::Committed => return Ok(RestoreApplyOutcome::Restored),
                CommitResult::Cancelled => return Ok(RestoreApplyOutcome::Cancelled),
                CommitResult::Rejected(message) => return Err(message),
                CommitResult::Timeout(err, guard) => {
                    return resolve_restore_no_reply(
                        conn,
                        destination,
                        euid,
                        expected_bus_id,
                        target,
                        restore_state,
                        &err,
                        guard,
                    );
                }
                CommitResult::Failed(err) if !retried && err.stale_serial => {
                    retried = true;
                    state = get_current_state(conn, destination)?;
                    let current = LayoutFingerprint::from_state(&state)?;
                    if !restore_state.matches_applied_or_pending(&current) {
                        return Ok(RestoreApplyOutcome::SkippedExternalChange);
                    }
                }
                CommitResult::Failed(err) => {
                    return Err(format!(
                        "display scale restore failed: {}",
                        err.message
                    ));
                }
            },
            Err(err) if !retried && err.stale_serial => {
                retried = true;
                state = get_current_state(conn, destination)?;
                let current = LayoutFingerprint::from_state(&state)?;
                if !restore_state.matches_applied_or_pending(&current) {
                    return Ok(RestoreApplyOutcome::SkippedExternalChange);
                }
            }
            Err(err) => {
                return Err(format!(
                    "display scale restore rejected: {}",
                    err.message
                ));
            }
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct RecoveryRecord {
    version: u32,
    endpoint: EndpointIdentity,
    state: ScaleState,
}

#[derive(Deserialize)]
struct RecoveryRecordHeader {
    version: u32,
}

struct RecordLock {
    _file: File,
}

fn acquire_record_lock(dir: &Path, euid: u32) -> Result<RecordLock, String> {
    let path = dir.join(LOCK_FILE);
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(&path)
        .map_err(|err| format!("failed to open the display scale lock file: {err}"))?;
    let metadata = file
        .metadata()
        .map_err(|err| format!("failed to inspect the display scale lock file: {err}"))?;
    if !metadata.is_file() || metadata.uid() != euid || (metadata.mode() & 0o077) != 0 {
        return Err("display scale lock file has unsafe ownership or permissions".to_owned());
    }
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        let err = std::io::Error::last_os_error();
        if err.kind() == ErrorKind::WouldBlock
            || err.raw_os_error() == Some(libc::EAGAIN)
            || err.raw_os_error() == Some(libc::EWOULDBLOCK)
        {
            return Err("display scale is owned by another process".to_owned());
        }
        return Err(format!("failed to lock the display scale record: {err}"));
    }
    Ok(RecordLock { _file: file })
}

fn read_record(dir: &Path, euid: u32) -> Result<Option<RecoveryRecord>, String> {
    let path = dir.join(RECORD_FILE);
    let mut file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(&path)
    {
        Ok(file) => file,
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(format!("failed to open the display scale record: {err}")),
    };
    let metadata = file
        .metadata()
        .map_err(|err| format!("failed to inspect the display scale record: {err}"))?;
    if !metadata.is_file() || metadata.uid() != euid || (metadata.mode() & 0o077) != 0 {
        return Err("display scale record has unsafe ownership or permissions".to_owned());
    }
    let mut contents = String::new();
    file.read_to_string(&mut contents)
        .map_err(|err| format!("failed to read the display scale record: {err}"))?;
    let header: RecoveryRecordHeader = serde_json::from_str(&contents)
        .map_err(|err| format!("failed to parse the display scale record: {err}"))?;
    if header.version != RECORD_VERSION {
        hbb_common::throttled_log!(
            Duration::from_secs(60),
            warn,
            "ignoring display scale recovery record with unsupported version {}",
            header.version
        );
        return Ok(None);
    }
    let mut record: RecoveryRecord = serde_json::from_str(&contents)
        .map_err(|err| format!("failed to parse the display scale record: {err}"))?;
    record.state.drop_cross_process_owner_conn_id();
    Ok(Some(record))
}

fn write_record(dir: &Path, record: &RecoveryRecord) -> Result<(), String> {
    let payload = serde_json::to_vec(record)
        .map_err(|err| format!("failed to serialize the display scale record: {err}"))?;
    let final_path = dir.join(RECORD_FILE);
    let temp_path = dir.join(format!("{RECORD_FILE}.tmp.{}", std::process::id()));
    let write_result = (|| -> std::io::Result<()> {
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(&temp_path)?;
        file.write_all(&payload)?;
        file.sync_all()?;
        std::fs::rename(&temp_path, &final_path)?;
        Ok(())
    })();
    if let Err(err) = write_result {
        let _ = std::fs::remove_file(&temp_path);
        return Err(format!("failed to write the display scale record: {err}"));
    }
    if let Ok(dir_file) = File::open(dir) {
        let _ = dir_file.sync_all();
    }
    Ok(())
}

fn clear_record(dir: &Path) -> Result<(), String> {
    let path = dir.join(RECORD_FILE);
    match std::fs::remove_file(&path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == ErrorKind::NotFound => Ok(()),
        Err(err) => Err(format!("failed to clear the display scale record: {err}")),
    }
}

fn query_presets(euid: u32) -> Vec<u32> {
    let conn = match open_session_bus(euid) {
        Ok(conn) => conn,
        Err(err) => {
            log::trace!("display scale probe failed: {err}");
            return Vec::new();
        }
    };
    let endpoint = match verify_endpoint(&conn, euid) {
        Ok(endpoint) => endpoint,
        Err(err) => {
            log::trace!("display scale probe unavailable: {err}");
            return Vec::new();
        }
    };
    match get_apply_monitors_config_allowed(&conn, &endpoint.mutter_owner) {
        Ok(true) => {}
        Ok(false) => {
            log::trace!(
                "display scale probe unavailable: ApplyMonitorsConfig is not allowed"
            );
            return Vec::new();
        }
        Err(err) => {
            log::trace!("display scale probe failed: {err}");
            return Vec::new();
        }
    }
    match get_current_state(&conn, &endpoint.mutter_owner) {
        Ok(state) => supported_presets_for_state(&state),
        Err(err) => {
            log::trace!("display scale probe failed: {err}");
            Vec::new()
        }
    }
}

struct UnresolvedPending {
    guard: OwnedMutexGuard<()>,
    conn: Connection,
    destination: String,
    euid: u32,
    bus_id: String,
}

struct Worker {
    state: ScaleState,
    endpoint: Option<EndpointIdentity>,
    initialized: bool,
    poisoned: bool,
    record_lock: Option<RecordLock>,
    unresolved_pending: Option<UnresolvedPending>,
}

impl Worker {
    fn new() -> Self {
        Self {
            state: ScaleState::default(),
            endpoint: None,
            initialized: false,
            poisoned: false,
            record_lock: None,
            unresolved_pending: None,
        }
    }

    fn handle(&mut self, command: Command) {
        match command {
            Command::ProbePresets { reply } => {
                let presets = if reply.is_closed() {
                    Vec::new()
                } else {
                    self.probe_presets()
                };
                let _ = reply.send(presets);
            }
            Command::StartupRecover { gate, done } => {
                if let Err(err) = self.startup_recover(&gate) {
                    log::warn!("display scale startup recovery failed: {err}");
                }
                gate.finish();
                let _ = done.send(());
            }
            Command::Apply {
                conn_id,
                session_key,
                percent,
                reply,
            } => {
                let result = self.apply(conn_id, session_key, percent);
                let _ = reply.send(result);
            }
            Command::RestoreIfIdle { generation } => {
                if let Err(err) = self.restore_if_idle(generation) {
                    hbb_common::throttled_log!(
                        Duration::from_secs(60),
                        warn,
                        "display scale idle restore failed: {err}"
                    );
                }
            }
            Command::RecheckPending => {
                self.recheck_unresolved_pending();
            }
        }
    }

    fn store_unresolved_pending(
        &mut self,
        guard: OwnedMutexGuard<()>,
        conn: Connection,
        destination: String,
        euid: u32,
        bus_id: String,
    ) {
        self.poisoned = true;
        self.unresolved_pending = Some(UnresolvedPending {
            guard,
            conn,
            destination,
            euid,
            bus_id,
        });
        crate::server::display_scale_latch::set_unresolved_no_reply(true);
    }

    fn recheck_unresolved_pending(&mut self) {
        let Some(pending) = self.unresolved_pending.as_ref() else {
            return;
        };
        let confirmed = get_current_state(&pending.conn, &pending.destination).is_ok();
        let owner_exited = if confirmed {
            false
        } else {
            match name_has_owner(&pending.conn, &pending.destination) {
                Ok(false) => true,
                Ok(true) => false,
                Err(_) => owner_exited_via_fresh_bus(
                    pending.euid,
                    &pending.bus_id,
                    &pending.destination,
                ),
            }
        };
        if confirmed || owner_exited {
            self.unresolved_pending = None;
            crate::server::display_scale_latch::set_unresolved_no_reply(false);
        }
    }

    fn ensure_record_lock(&mut self, dir: &Path, euid: u32) -> Result<(), String> {
        if self.record_lock.is_some() {
            return Ok(());
        }
        self.record_lock = Some(acquire_record_lock(dir, euid)?);
        Ok(())
    }

    fn release_record_lock_if_empty(&mut self) {
        if !self.poisoned && self.state.is_empty() {
            self.release_record_lock();
        }
    }

    fn release_record_lock(&mut self) {
        self.record_lock = None;
        self.initialized = false;
        self.state.clear();
        self.endpoint = None;
    }

    fn probe_presets(&mut self) -> Vec<u32> {
        if self.poisoned || is_root_process() {
            return Vec::new();
        }
        let euid = euid();
        let Some(dir) = runtime_dir(euid) else {
            return Vec::new();
        };
        if let Err(err) = self.ensure_record_lock(&dir, euid) {
            log::trace!("display scale probe unavailable: {err}");
            return Vec::new();
        }
        let presets = query_presets(euid);
        self.release_record_lock_if_empty();
        presets
    }

    fn ensure_record_loaded(
        &mut self,
        dir: &Path,
        euid: u32,
        endpoint: &EndpointIdentity,
    ) -> Result<(), String> {
        if self.record_lock.is_none() {
            return Err("display scale record lock is not held".to_owned());
        }
        if let Some(existing) = &self.endpoint {
            if existing != endpoint {
                log::info!(
                    "display scale session endpoint changed; discarding stale restore state"
                );
                clear_record(dir)?;
                self.state.clear();
                self.endpoint = None;
            }
        }
        if !self.initialized {
            if let Some(record) = read_record(dir, euid)? {
                if record.endpoint == *endpoint {
                    self.state = record.state;
                    self.endpoint = Some(endpoint.clone());
                } else {
                    clear_record(dir)?;
                    self.state.clear();
                }
            } else {
                self.state.clear();
            }
            self.initialized = true;
        }
        if self.endpoint.is_none() {
            self.endpoint = Some(endpoint.clone());
        }
        Ok(())
    }

    fn persist_state(&self, dir: &Path, endpoint: &EndpointIdentity) -> Result<(), String> {
        if self.state.is_empty() {
            clear_record(dir)
        } else {
            write_record(
                dir,
                &RecoveryRecord {
                    version: RECORD_VERSION,
                    endpoint: endpoint.clone(),
                    state: self.state.clone(),
                },
            )
        }
    }

    fn takeover_owner(
        &mut self,
        conn_id: i32,
        session_key: Option<String>,
    ) -> Result<(), String> {
        let _commit = crate::server::display_scale_latch::blocking_acquire_commit();
        if crate::server::display_scale_latch::is_stale_connection(
            conn_id,
            session_key.as_deref(),
        ) {
            return Err(
                "display scale request rejected: a newer connection for this session was registered"
                    .to_owned(),
            );
        }
        self.state.record_idempotent_owner(conn_id, session_key);
        Ok(())
    }

    fn startup_recover(&mut self, gate: &StartupGate) -> Result<(), String> {
        if self.poisoned || is_root_process() {
            return Ok(());
        }
        if gate.is_cancelled() {
            return Ok(());
        }
        let euid = euid();
        let Some(dir) = runtime_dir(euid) else {
            return Ok(());
        };
        if let Err(err) = self.ensure_record_lock(&dir, euid) {
            log::trace!("skipping display scale startup recovery: {err}");
            return Ok(());
        }
        let result = self.startup_recover_locked(&dir, euid, gate);
        self.release_record_lock_if_empty();
        result
    }

    fn startup_recover_locked(
        &mut self,
        dir: &Path,
        euid: u32,
        gate: &StartupGate,
    ) -> Result<(), String> {
        if read_record(dir, euid)?.is_none() {
            return Ok(());
        }
        let conn = open_session_bus(euid)?;
        let endpoint = verify_endpoint(&conn, euid)?;
        let current_state = get_current_state(&conn, &endpoint.mutter_owner)?;
        let current_layout = LayoutFingerprint::from_state(&current_state)?;
        self.ensure_record_loaded(dir, euid, &endpoint)?;
        match self.state.restore_target(&current_layout, true) {
            RestoreTarget::Restore(baseline) => {
                if gate.is_cancelled() {
                    return Ok(());
                }
                let mut committed = false;
                match apply_layout_with_retry(
                    &conn,
                    &endpoint.mutter_owner,
                    euid,
                    &endpoint.bus_id,
                    current_state,
                    &baseline,
                    &self.state,
                    |conn: &Connection,
                     destination: &str,
                     serial: u32,
                     plan: &ApplyPlan| {
                        let guard =
                            crate::server::display_scale_latch::blocking_acquire_commit();
                        if !committed {
                            if !gate.try_commit() {
                                return CommitResult::Cancelled;
                            }
                            committed = true;
                        }
                        match send_apply(conn, destination, serial, 1, plan) {
                            Ok(()) => CommitResult::Committed,
                            Err(err) if err.timeout => CommitResult::Timeout(err, guard),
                            Err(err) => CommitResult::Failed(err),
                        }
                    },
                )
                .map_err(|err| format!("startup display scale restore failed: {err}"))?
                {
                    RestoreApplyOutcome::Restored => {
                        self.state.clear();
                        clear_record(dir)?;
                        log::info!("restored the display scale after a previous server exit");
                    }
                    RestoreApplyOutcome::SkippedExternalChange => {
                        log::info!(
                            "skipping display scale recovery because the display layout changed"
                        );
                        self.state.clear();
                        clear_record(dir)?;
                    }
                    RestoreApplyOutcome::Cancelled => {
                        log::info!("display scale startup recovery was cancelled");
                    }
                    RestoreApplyOutcome::OwnerExitedNoReply(detail) => {
                        self.poisoned = true;
                        return Err(format!(
                            "display scale startup recovery could not confirm the queued display change after a D-Bus NoReply; disabling display scale until restart: {detail}"
                        ));
                    }
                    RestoreApplyOutcome::UnconfirmedNoReply { detail, guard } => {
                        self.store_unresolved_pending(
                            guard,
                            conn,
                            endpoint.mutter_owner.clone(),
                            endpoint.uid,
                            endpoint.bus_id.clone(),
                        );
                        return Err(format!(
                            "display scale startup recovery could not confirm the queued display change after a D-Bus NoReply; disabling display scale until restart: {detail}"
                        ));
                    }
                }
                Ok(())
            }
            RestoreTarget::AlreadyBaseline | RestoreTarget::NoBaseline => {
                self.state.clear();
                clear_record(dir)?;
                Ok(())
            }
            RestoreTarget::SkipExternalChange => {
                log::info!(
                    "skipping display scale recovery because the display layout changed"
                );
                self.state.clear();
                clear_record(dir)?;
                Ok(())
            }
        }
    }

    fn apply(
        &mut self,
        conn_id: i32,
        session_key: Option<String>,
        percent: u32,
    ) -> Result<ApplyOutcome, String> {
        if percent != 0 && !PRESETS.contains(&percent) {
            return Err(format!("unsupported display scale preset: {percent}%"));
        }
        if self.poisoned {
            return Err(
                "display scale is disabled until restart after an unconfirmed display configuration change"
                    .to_owned(),
            );
        }
        if is_root_process() {
            return Err("display scale control is unavailable for the root server".to_owned());
        }
        if crate::server::display_scale_latch::is_stale_connection(
            conn_id,
            session_key.as_deref(),
        ) {
            return Err(
                "display scale request rejected: a newer connection for this session was registered"
                    .to_owned(),
            );
        }
        let euid = euid();
        let Some(dir) = runtime_dir(euid) else {
            return Err(
                "no verified user runtime directory is available for display scale control"
                    .to_owned(),
            );
        };
        self.ensure_record_lock(&dir, euid)?;
        let result = self.apply_locked(&dir, euid, conn_id, session_key, percent);
        self.release_record_lock_if_empty();
        result
    }

    fn apply_locked(
        &mut self,
        dir: &Path,
        euid: u32,
        conn_id: i32,
        session_key: Option<String>,
        percent: u32,
    ) -> Result<ApplyOutcome, String> {
        let conn = open_session_bus(euid)?;
        let endpoint = verify_endpoint(&conn, euid)?;
        let mut current_state = get_current_state(&conn, &endpoint.mutter_owner)?;
        let mut current_layout = LayoutFingerprint::from_state(&current_state)?;
        self.ensure_record_loaded(dir, euid, &endpoint)?;
        if self.state.reconcile_current(&current_layout) {
            self.persist_state(dir, &endpoint)?;
        }

        if percent == 0 {
            let Some(target) =
                self.state
                    .release_plan(conn_id, session_key.as_deref(), &current_layout)
            else {
                return Ok(ApplyOutcome::Noop);
            };
            match target {
                RestoreTarget::Restore(baseline) => {
                    let outcome = apply_layout_with_retry(
                        &conn,
                        &endpoint.mutter_owner,
                        euid,
                        &endpoint.bus_id,
                        current_state,
                        &baseline,
                        &self.state,
                        |conn: &Connection,
                         destination: &str,
                         serial: u32,
                         plan: &ApplyPlan| {
                            let guard =
                                crate::server::display_scale_latch::blocking_acquire_commit();
                            if crate::server::display_scale_latch::is_stale_connection(
                                conn_id,
                                session_key.as_deref(),
                            ) {
                                return CommitResult::Rejected(
                                    "display scale request rejected: a newer connection for this session was registered"
                                        .to_owned(),
                                );
                            }
                            match send_apply(conn, destination, serial, 1, plan) {
                                Ok(()) => CommitResult::Committed,
                                Err(err) if err.timeout => {
                                    CommitResult::Timeout(err, guard)
                                }
                                Err(err) => CommitResult::Failed(err),
                            }
                        },
                    )?;
                    match outcome {
                        RestoreApplyOutcome::Restored => {}
                        RestoreApplyOutcome::SkippedExternalChange => {
                            log::trace!(
                                "display layout changed outside RustDesk; skipping display scale restore"
                            );
                        }
                        RestoreApplyOutcome::Cancelled => return Ok(ApplyOutcome::Noop),
                        RestoreApplyOutcome::OwnerExitedNoReply(detail) => {
                            self.poisoned = true;
                            return Err(format!(
                                "display scale release could not confirm the queued display change after a D-Bus NoReply; disabling display scale until restart: {detail}"
                            ));
                        }
                        RestoreApplyOutcome::UnconfirmedNoReply { detail, guard } => {
                            self.store_unresolved_pending(
                                guard,
                                conn,
                                endpoint.mutter_owner.clone(),
                                endpoint.uid,
                                endpoint.bus_id.clone(),
                            );
                            return Err(format!(
                                "display scale release could not confirm the queued display change after a D-Bus NoReply; disabling display scale until restart: {detail}"
                            ));
                        }
                    }
                    self.state.clear();
                    clear_record(dir)?;
                    Ok(ApplyOutcome::Released)
                }
                RestoreTarget::AlreadyBaseline | RestoreTarget::NoBaseline => {
                    self.state.clear();
                    clear_record(dir)?;
                    Ok(ApplyOutcome::Released)
                }
                RestoreTarget::SkipExternalChange => {
                    log::trace!(
                        "display layout changed outside RustDesk; skipping display scale restore"
                    );
                    self.state.clear();
                    clear_record(dir)?;
                    Ok(ApplyOutcome::Released)
                }
            }
        } else {
            self.state
                .check_set_allowed(conn_id, session_key.as_deref())?;
            if self.state.is_at_confirmed(percent, &current_layout) {
                self.takeover_owner(conn_id, session_key)?;
                return Ok(ApplyOutcome::AlreadyApplied);
            }
            let mut attempts = 0;
            loop {
                let plan = build_apply_config(&current_state, percent)?;
                let intended = plan.fingerprint();
                if intended == current_layout {
                    if self.state.matches_applied_or_pending(&current_layout) {
                        self.takeover_owner(conn_id, session_key.clone())?;
                        return Ok(ApplyOutcome::AlreadyApplied);
                    } else {
                        return Ok(ApplyOutcome::Noop);
                    }
                }
                match send_apply(
                    &conn,
                    &endpoint.mutter_owner,
                    current_state.serial,
                    0,
                    &plan,
                ) {
                    Ok(()) => {
                        self.state.prepare_pending(
                            conn_id,
                            session_key.clone(),
                            percent,
                            &current_layout,
                            &intended,
                        );
                        self.persist_state(dir, &endpoint)?;
                        let guard =
                            crate::server::display_scale_latch::blocking_acquire_commit();
                        if crate::server::display_scale_latch::is_stale_connection(
                            conn_id,
                            session_key.as_deref(),
                        ) {
                            drop(guard);
                            self.state.fail_pending();
                            self.persist_state(dir, &endpoint)?;
                            return Err(
                                "display scale request rejected: a newer connection for this session was registered"
                                    .to_owned(),
                            );
                        }
                        match send_apply(
                            &conn,
                            &endpoint.mutter_owner,
                            current_state.serial,
                            1,
                            &plan,
                        ) {
                            Ok(()) => {
                                self.state.confirm_pending(conn_id, session_key.clone());
                                self.persist_state(dir, &endpoint)?;
                                drop(guard);
                                return Ok(ApplyOutcome::Applied);
                            }
                            Err(err) if err.timeout => {
                                return self.resolve_timeout(
                                    err,
                                    guard,
                                    conn,
                                    dir,
                                    &endpoint,
                                    conn_id,
                                    session_key,
                                    intended,
                                );
                            }
                            Err(err) if err.stale_serial && attempts == 0 => {
                                drop(guard);
                                self.state.fail_pending();
                                self.persist_state(dir, &endpoint)?;
                                attempts += 1;
                                current_state = get_current_state(&conn, &endpoint.mutter_owner)?;
                                current_layout = LayoutFingerprint::from_state(&current_state)?;
                                self.state.reconcile_current(&current_layout);
                            }
                            Err(err) => {
                                drop(guard);
                                self.state.fail_pending();
                                self.persist_state(dir, &endpoint)?;
                                return Err(format!(
                                    "display scale change rejected: {}",
                                    err.message
                                ));
                            }
                        }
                    }
                    Err(err) if err.stale_serial && attempts == 0 => {
                        attempts += 1;
                        current_state = get_current_state(&conn, &endpoint.mutter_owner)?;
                        current_layout = LayoutFingerprint::from_state(&current_state)?;
                        self.state.reconcile_current(&current_layout);
                    }
                    Err(err) => {
                        return Err(format!(
                            "display scale change could not be verified: {}",
                            err.message
                        ));
                    }
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn resolve_timeout(
        &mut self,
        err: ApplyError,
        guard: OwnedMutexGuard<()>,
        conn: Connection,
        dir: &Path,
        endpoint: &EndpointIdentity,
        conn_id: i32,
        session_key: Option<String>,
        intended: LayoutFingerprint,
    ) -> Result<ApplyOutcome, String> {
        let observed = match confirm_no_reply_barrier(
            &conn,
            &endpoint.mutter_owner,
            endpoint.uid,
            &endpoint.bus_id,
        ) {
            BarrierResult::Confirmed(state) => match LayoutFingerprint::from_state(&state) {
                Ok(layout) => Some(layout),
                Err(parse_err) => {
                    self.poisoned = true;
                    drop(guard);
                    log::warn!(
                        "display scale change could not be parsed after a D-Bus NoReply; disabling display scale until restart: {parse_err}"
                    );
                    return Err(format!(
                        "display scale change timed out and the display state could not be parsed: {}; {parse_err}",
                        err.message
                    ));
                }
            },
            BarrierResult::OwnerExited(detail) => {
                self.poisoned = true;
                drop(guard);
                log::warn!(
                    "display scale change could not be confirmed after the Mutter owner exited following a D-Bus NoReply; disabling display scale until restart: {detail}"
                );
                return Err(format!(
                    "display scale change timed out and the display owner exited: {}; {detail}",
                    err.message
                ));
            }
            BarrierResult::Unconfirmed(detail) => {
                self.store_unresolved_pending(
                    guard,
                    conn,
                    endpoint.mutter_owner.clone(),
                    endpoint.uid,
                    endpoint.bus_id.clone(),
                );
                log::warn!(
                    "display scale change remained unconfirmed after a D-Bus NoReply; disabling display scale until restart: {detail}"
                );
                return Err(format!(
                    "display scale change timed out and the display state remained unconfirmed: {}; {detail}",
                    err.message
                ));
            }
        };
        let (result, persist) = self.resolve_timeout_observation(
            &err.message,
            observed.as_ref(),
            &intended,
            conn_id,
            session_key,
        );
        let persist_result = if persist {
            self.persist_state(dir, endpoint)
        } else {
            Ok(())
        };
        drop(guard);
        persist_result?;
        if result.is_ok() {
            log::info!("display scale change took effect despite a D-Bus timeout");
        }
        result
    }

    fn resolve_timeout_observation(
        &mut self,
        err_message: &str,
        observed: Option<&LayoutFingerprint>,
        intended: &LayoutFingerprint,
        conn_id: i32,
        session_key: Option<String>,
    ) -> (Result<ApplyOutcome, String>, bool) {
        match classify_pending_timeout(&self.state, intended, observed) {
            PendingTimeoutObservation::Applied => {
                if crate::server::display_scale_latch::is_stale_connection(
                    conn_id,
                    session_key.as_deref(),
                ) {
                    return (
                        Err(
                            "display scale change took effect but a newer connection for this session was registered"
                                .to_owned(),
                        ),
                        false,
                    );
                }
                self.state.confirm_pending(conn_id, session_key);
                (Ok(ApplyOutcome::Applied), true)
            }
            PendingTimeoutObservation::NotApplied => {
                self.state.fail_pending();
                (
                    Err(format!(
                        "display scale change timed out without taking effect: {err_message}"
                    )),
                    true,
                )
            }
            PendingTimeoutObservation::Ambiguous => (
                Err(format!(
                    "display scale change timed out with an ambiguous layout: {err_message}"
                )),
                false,
            ),
            PendingTimeoutObservation::Unconfirmed => {
                self.poisoned = true;
                (
                    Err(format!(
                        "display scale change timed out and the display state remained unconfirmed: {err_message}"
                    )),
                    false,
                )
            }
        }
    }

    fn restore_if_idle(&mut self, generation: u64) -> Result<(), String> {
        if self.poisoned || is_root_process() {
            return Ok(());
        }
        if crate::server::display_scale_latch::has_active_remote()
            || crate::server::display_scale_latch::current_generation() != generation
        {
            log::trace!("skipping display scale idle restore: a remote connection is active");
            return Ok(());
        }
        let euid = euid();
        let Some(dir) = runtime_dir(euid) else {
            return Ok(());
        };
        if let Err(err) = self.ensure_record_lock(&dir, euid) {
            log::trace!("skipping display scale idle restore: {err}");
            return Ok(());
        }
        let result = self.restore_if_idle_locked(&dir, euid, generation);
        self.release_record_lock_if_empty();
        result
    }

    fn restore_if_idle_locked(
        &mut self,
        dir: &Path,
        euid: u32,
        generation: u64,
    ) -> Result<(), String> {
        if !self.initialized && read_record(dir, euid)?.is_none() {
            return Ok(());
        }
        if self.initialized && self.state.is_empty() {
            return Ok(());
        }
        let conn = open_session_bus(euid)?;
        let endpoint = verify_endpoint(&conn, euid)?;
        let current_state = get_current_state(&conn, &endpoint.mutter_owner)?;
        let current_layout = LayoutFingerprint::from_state(&current_state)?;
        self.ensure_record_loaded(dir, euid, &endpoint)?;
        match self.state.restore_target(&current_layout, true) {
            RestoreTarget::Restore(baseline) => {
                let outcome = apply_layout_with_retry(
                    &conn,
                    &endpoint.mutter_owner,
                    euid,
                    &endpoint.bus_id,
                    current_state,
                    &baseline,
                    &self.state,
                    |conn: &Connection,
                     destination: &str,
                     serial: u32,
                     plan: &ApplyPlan| {
                        let guard =
                            crate::server::display_scale_latch::blocking_acquire_commit();
                        if crate::server::display_scale_latch::current_generation() != generation
                            || crate::server::display_scale_latch::has_active_remote()
                        {
                            return CommitResult::Cancelled;
                        }
                        match send_apply(conn, destination, serial, 1, plan) {
                            Ok(()) => CommitResult::Committed,
                            Err(err) if err.timeout => CommitResult::Timeout(err, guard),
                            Err(err) => CommitResult::Failed(err),
                        }
                    },
                )?;
                match outcome {
                    RestoreApplyOutcome::Restored => {
                        log::trace!(
                            "restored the display scale after the last remote connection closed"
                        );
                    }
                    RestoreApplyOutcome::SkippedExternalChange => {
                        log::trace!(
                            "display layout changed outside RustDesk; skipping display scale restore"
                        );
                    }
                    RestoreApplyOutcome::Cancelled => return Ok(()),
                    RestoreApplyOutcome::OwnerExitedNoReply(detail) => {
                        self.poisoned = true;
                        return Err(format!(
                            "display scale idle restore could not confirm the queued display change after a D-Bus NoReply; disabling display scale until restart: {detail}"
                        ));
                    }
                    RestoreApplyOutcome::UnconfirmedNoReply { detail, guard } => {
                        self.store_unresolved_pending(
                            guard,
                            conn,
                            endpoint.mutter_owner.clone(),
                            endpoint.uid,
                            endpoint.bus_id.clone(),
                        );
                        return Err(format!(
                            "display scale idle restore could not confirm the queued display change after a D-Bus NoReply; disabling display scale until restart: {detail}"
                        ));
                    }
                }
                self.state.clear();
                clear_record(dir)?;
                Ok(())
            }
            RestoreTarget::AlreadyBaseline | RestoreTarget::NoBaseline => {
                self.state.clear();
                clear_record(dir)?;
                Ok(())
            }
            RestoreTarget::SkipExternalChange => {
                log::trace!(
                    "display layout changed outside RustDesk; skipping display scale restore"
                );
                self.state.clear();
                clear_record(dir)?;
                Ok(())
            }
        }
    }
}

enum Command {
    ProbePresets {
        reply: hbb_common::tokio::sync::oneshot::Sender<Vec<u32>>,
    },
    StartupRecover {
        gate: Arc<StartupGate>,
        done: SyncSender<()>,
    },
    Apply {
        conn_id: i32,
        session_key: Option<String>,
        percent: u32,
        reply: hbb_common::tokio::sync::oneshot::Sender<Result<ApplyOutcome, String>>,
    },
    RestoreIfIdle {
        generation: u64,
    },
    RecheckPending,
}

static WORKER: Mutex<Option<Sender<Command>>> = Mutex::new(None);

fn worker_loop(receiver: Receiver<Command>) {
    let mut worker = Worker::new();
    while let Ok(command) = receiver.recv() {
        worker.handle(command);
    }
}

fn send_command(command: Command) -> Result<(), String> {
    let mut slot = WORKER.lock().unwrap_or_else(|err| err.into_inner());
    if slot.is_none() {
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::Builder::new()
            .name("display-scale".to_owned())
            .spawn(move || worker_loop(rx))
            .map_err(|err| format!("failed to spawn the display scale worker: {err}"))?;
        *slot = Some(tx);
    }
    let sender = slot
        .as_ref()
        .ok_or_else(|| "display scale worker is unavailable".to_owned())?;
    match sender.send(command) {
        Ok(()) => Ok(()),
        Err(_) => {
            *slot = None;
            Err("display scale worker is unavailable".to_owned())
        }
    }
}

pub async fn advertised_presets_async() -> Vec<u32> {
    let (reply, response) = hbb_common::tokio::sync::oneshot::channel();
    if send_command(Command::ProbePresets { reply }).is_err() {
        return Vec::new();
    }
    match hbb_common::tokio::time::timeout(Duration::from_secs(5), response).await {
        Ok(Ok(presets)) => presets,
        _ => Vec::new(),
    }
}

pub fn startup_recover_if_needed() {
    if is_root_process() {
        return;
    }
    let euid = euid();
    let Some(dir) = runtime_dir(euid) else {
        return;
    };
    if !dir.join(RECORD_FILE).exists() {
        return;
    }
    let gate = Arc::new(StartupGate::new());
    let (done, finished) = std::sync::mpsc::sync_channel(1);
    if send_command(Command::StartupRecover {
        gate: gate.clone(),
        done,
    })
    .is_err()
    {
        return;
    }
    match finished.recv_timeout(Duration::from_secs(15)) {
        Ok(()) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {}
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
            if !gate.cancel_if_pending() {
                let _ = finished.recv();
            }
        }
    }
}

pub async fn apply_request(
    conn_id: i32,
    session_key: Option<String>,
    percent: u32,
) -> Result<ApplyOutcome, String> {
    let (reply, response) = hbb_common::tokio::sync::oneshot::channel();
    send_command(Command::Apply {
        conn_id,
        session_key,
        percent,
        reply,
    })?;
    response
        .await
        .map_err(|_| "display scale worker stopped unexpectedly".to_owned())?
}

pub fn schedule_restore_if_idle() {
    let slot = WORKER.lock().unwrap_or_else(|err| err.into_inner());
    let Some(sender) = slot.as_ref() else {
        return;
    };
    let generation = crate::server::display_scale_latch::current_generation();
    let _ = sender.send(Command::RestoreIfIdle { generation });
}

pub fn request_pending_recheck() {
    let slot = WORKER.lock().unwrap_or_else(|err| err.into_inner());
    let Some(sender) = slot.as_ref() else {
        return;
    };
    let _ = sender.send(Command::RecheckPending);
}

#[cfg(test)]
mod tests {
    use super::*;
    use base::message_proto::{misc::Union, Misc};
    use hbb_common::protobuf::Message as _;

    fn monitor(
        connector: &str,
        scales: &[f64],
        underscanning: Option<bool>,
    ) -> PhysicalMonitor {
        PhysicalMonitor {
            connector: connector.to_owned(),
            vendor: "V".to_owned(),
            product: "P".to_owned(),
            serial: "S".to_owned(),
            modes: vec![Mode {
                mode_id: format!("{connector}-mode"),
                width: 2560,
                height: 1440,
                refresh_rate: 60.0,
                supported_scales: scales.to_vec(),
                is_current: true,
            }],
            underscanning,
        }
    }

    fn key(connector: &str) -> MonitorKey {
        MonitorKey {
            connector: connector.to_owned(),
            vendor: "V".to_owned(),
            product: "P".to_owned(),
            serial: "S".to_owned(),
        }
    }

    fn state(
        monitors: Vec<PhysicalMonitor>,
        logical_monitors: Vec<LogicalMonitor>,
        global_scale_required: bool,
    ) -> DisplayState {
        DisplayState {
            serial: 7,
            monitors,
            logical_monitors,
            global_scale_required,
            supports_changing_layout_mode: false,
            layout_mode: None,
        }
    }

    fn logical(
        connector: &str,
        scale: f64,
        primary: bool,
        x: i32,
    ) -> LogicalMonitor {
        LogicalMonitor {
            x,
            y: 0,
            scale,
            transform: 0,
            primary,
            monitors: vec![key(connector)],
        }
    }

    #[test]
    fn preset_matching_preserves_raw_f64_and_rejects_integer_only_fractional() {
        let fractional = 1.7518248558044434;
        assert_eq!(
            match_supported_scale(175, &[1.0, 1.25, 1.5, fractional, 2.0]),
            Some(fractional)
        );
        assert_eq!(match_supported_scale(125, &[1.0, 2.0]), None);
        assert_eq!(match_supported_scale(150, &[1.0, 2.0]), None);
        assert_eq!(match_supported_scale(175, &[1.0, 2.0]), None);
        assert_eq!(match_supported_scale(100, &[1.0, 2.0]), Some(1.0));
        assert_eq!(match_supported_scale(200, &[1.0, 2.0]), Some(2.0));
        assert_eq!(match_supported_scale(125, &[1.25]), Some(1.25));
        assert_eq!(match_supported_scale(125, &[f64::NAN, -1.25, 1.25]), Some(1.25));
        assert_eq!(match_supported_scale(133, &[1.33]), None);
    }

    #[test]
    fn mirrored_and_global_presets_intersect() {
        let fractional = 1.7518248558044434;
        let mirrored = state(
            vec![
                monitor("DP-1", &[1.0, 1.25, 1.5, fractional, 2.0], None),
                monitor("DP-2", &[1.0, 1.5, 2.0], None),
            ],
            vec![LogicalMonitor {
                x: 0,
                y: 0,
                scale: 1.0,
                transform: 0,
                primary: true,
                monitors: vec![key("DP-1"), key("DP-2")],
            }],
            false,
        );
        assert_eq!(supported_presets_for_state(&mirrored), vec![100, 150, 200]);

        let global = state(
            vec![
                monitor("DP-1", &[1.0, 1.25, 1.5, fractional, 2.0], None),
                monitor("DP-2", &[1.0, 1.5, 2.0], None),
            ],
            vec![
                logical("DP-1", 1.0, true, 0),
                logical("DP-2", 1.0, false, 2560),
            ],
            true,
        );
        assert_eq!(supported_presets_for_state(&global), vec![100, 150, 200]);

        let normal_two_monitor = state(
            vec![
                monitor("DP-1", &[1.0, 1.25, 1.5, fractional, 2.0], None),
                monitor("DP-2", &[1.0, 1.5, 2.0], None),
            ],
            vec![
                logical("DP-1", 1.0, true, 0),
                logical("DP-2", 1.0, false, 2560),
            ],
            false,
        );
        assert_eq!(
            supported_presets_for_state(&normal_two_monitor),
            vec![100, 125, 150, 175, 200]
        );
    }

    #[test]
    fn apply_plan_changes_only_scale_and_preserves_layout_and_properties() {
        let fractional = 1.7518248558044434;
        let mut current = state(
            vec![
                monitor("eDP-1", &[1.0, 1.5, fractional], Some(true)),
                monitor("DP-1", &[1.0, 1.5, fractional], None),
            ],
            vec![
                LogicalMonitor {
                    x: 0,
                    y: 0,
                    scale: 1.0,
                    transform: 1,
                    primary: true,
                    monitors: vec![key("eDP-1")],
                },
                LogicalMonitor {
                    x: 2560,
                    y: 100,
                    scale: 1.5,
                    transform: 0,
                    primary: false,
                    monitors: vec![key("DP-1")],
                },
            ],
            false,
        );
        current.supports_changing_layout_mode = true;
        current.layout_mode = Some(3);
        let plan = build_apply_config(&current, 175).unwrap();
        assert!(plan.include_layout_mode);
        assert_eq!(plan.layout_mode, Some(3));
        assert_eq!(plan.logical_monitors[0].scale, fractional);
        assert_eq!(plan.logical_monitors[0].x, 0);
        assert_eq!(plan.logical_monitors[0].y, 0);
        assert_eq!(plan.logical_monitors[0].transform, 1);
        assert!(plan.logical_monitors[0].primary);
        assert_eq!(plan.logical_monitors[0].monitors[0].mode_id, "eDP-1-mode");
        assert_eq!(plan.logical_monitors[0].monitors[0].underscanning, Some(true));
        assert_eq!(plan.logical_monitors[1].scale, 1.5);
        assert_eq!(plan.logical_monitors[1].x, 2560);
        assert_eq!(plan.logical_monitors[1].y, 100);
        assert!(!plan.logical_monitors[1].primary);
    }

    #[test]
    fn misc_tag_40_roundtrips_positive_and_explicit_zero() {
        for value in [150u32, 0] {
            let mut misc = Misc::new();
            misc.set_remote_display_scale_percent(value);
            assert_eq!(
                misc.union,
                Some(Union::RemoteDisplayScalePercent(value))
            );
            let bytes = misc.write_to_bytes().unwrap();
            let decoded = Misc::parse_from_bytes(&bytes).unwrap();
            assert_eq!(
                decoded.union,
                Some(Union::RemoteDisplayScalePercent(value))
            );
        }
    }

    fn layout_100() -> LayoutFingerprint {
        LayoutFingerprint {
            logical_monitors: vec![LogicalLayout {
                x: 0,
                y: 0,
                scale: 1.0,
                transform: 0,
                primary: true,
                monitors: vec![MonitorLayout {
                    connector: "eDP-1".to_owned(),
                    vendor: "V".to_owned(),
                    product: "P".to_owned(),
                    serial: "S".to_owned(),
                    mode_id: "eDP-1-mode".to_owned(),
                    underscanning: Some(true),
                }],
            }],
            layout_mode: None,
        }
    }

    fn layout_with_scale(scale: f64) -> LayoutFingerprint {
        let mut layout = layout_100();
        layout.logical_monitors[0].scale = scale;
        layout
    }

    #[test]
    fn lifecycle_keeps_baseline_across_clients_and_restores_only_on_owner() {
        let mut state = ScaleState::default();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        let s175 = layout_with_scale(1.75);
        let s200 = layout_with_scale(2.0);

        state.prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        state.confirm_pending(1, Some("s1".to_owned()));
        assert_eq!(state.baseline, Some(base.clone()));
        assert_eq!(state.last_confirmed.as_ref().unwrap().target_pct, 150);

        state.prepare_pending(1, Some("s1".to_owned()), 175, &s150, &s175);
        state.confirm_pending(1, Some("s1".to_owned()));
        assert_eq!(state.baseline, Some(base.clone()));

        state.check_set_allowed(2, Some("s2")).unwrap();
        state.prepare_pending(2, Some("s2".to_owned()), 200, &s175, &s200);
        state.confirm_pending(2, Some("s2".to_owned()));
        assert_eq!(state.baseline, Some(base.clone()));
        assert_eq!(state.owner.as_ref().unwrap().conn_id, 2);

        assert!(!state.owner_can_release(1, Some("s1")));
        assert!(!state.owner_can_release(3, None));
        assert!(state.owner_can_release(2, Some("s2")));

        assert_eq!(
            state.restore_target(&s200, true),
            RestoreTarget::Restore(base.clone())
        );
        state.clear();
        assert!(state.is_empty());
    }

    #[test]
    fn repeated_idempotent_request_keeps_baseline_and_updates_owner() {
        let mut state = ScaleState::default();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        state.prepare_pending(10, Some("s1".to_owned()), 150, &base, &s150);
        state.confirm_pending(10, Some("s1".to_owned()));

        state.reconcile_current(&s150);
        assert_eq!(state.baseline, Some(base.clone()));
        assert!(state.is_at_confirmed(150, &s150));
        state.record_idempotent_owner(20, Some("s2".to_owned()));
        assert_eq!(state.baseline, Some(base.clone()));
        assert_eq!(state.owner.as_ref().unwrap().conn_id, 20);
        assert_eq!(state.last_confirmed.as_ref().unwrap().target_pct, 150);

        assert!(!state.owner_can_release(10, Some("s1")));
        assert!(state.owner_can_release(20, Some("s2")));
    }

    #[test]
    fn reconnect_takeover_uses_session_key_and_rejects_stale_connection() {
        let mut state = ScaleState::default();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        state.prepare_pending(10, Some("peer|name|7".to_owned()), 150, &base, &s150);
        state.confirm_pending(10, Some("peer|name|7".to_owned()));

        assert!(state.check_set_allowed(12, Some("peer|name|7")).is_ok());
        state.reconcile_current(&s150);
        state.record_idempotent_owner(12, Some("peer|name|7".to_owned()));
        assert_eq!(state.owner.as_ref().unwrap().conn_id, 12);

        assert!(state.check_set_allowed(10, Some("peer|name|7")).is_err());
        assert!(!state.owner_can_release(10, Some("peer|name|7")));
        assert!(state.owner_can_release(12, Some("peer|name|7")));

        let mut older = ScaleState::default();
        older.prepare_pending(20, Some("peer|name|7".to_owned()), 150, &base, &s150);
        older.confirm_pending(20, Some("peer|name|7".to_owned()));
        assert!(!older.owner_can_release(10, Some("peer|name|7")));
    }

    #[test]
    fn external_layout_change_skips_restore_instead_of_clobbering() {
        let mut state = ScaleState::default();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        let manual = layout_with_scale(1.25);
        state.prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        state.confirm_pending(1, Some("s1".to_owned()));

        assert_eq!(
            state.restore_target(&manual, true),
            RestoreTarget::SkipExternalChange
        );
        state.reconcile_current(&manual);
        assert!(state.is_empty());
    }

    #[test]
    fn apply_failure_before_effect_clears_pending_and_keeps_prior_confirmed() {
        let mut state = ScaleState::default();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        let s175 = layout_with_scale(1.75);
        state.prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        state.confirm_pending(1, Some("s1".to_owned()));

        state.prepare_pending(1, Some("s1".to_owned()), 175, &s150, &s175);
        state.fail_pending();
        assert!(state.pending.is_none());
        assert_eq!(state.last_confirmed.as_ref().unwrap().target_pct, 150);
        assert_eq!(state.baseline, Some(base.clone()));
        assert_eq!(state.owner.as_ref().unwrap().conn_id, 1);

        let mut first = ScaleState::default();
        first.prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        first.fail_pending();
        assert!(first.is_empty());
    }

    #[test]
    fn ambiguous_timeout_keeps_record_until_resolved() {
        let mut state = ScaleState::default();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        let s175 = layout_with_scale(1.75);
        state.prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        state.confirm_pending(1, Some("s1".to_owned()));
        state.prepare_pending(2, Some("s2".to_owned()), 175, &s150, &s175);

        let record = RecoveryRecord {
            version: RECORD_VERSION,
            endpoint: EndpointIdentity {
                uid: 1000,
                bus_id: "bus".to_owned(),
                mutter_owner: ":1.5".to_owned(),
                logind_session: Some("2".to_owned()),
            },
            state: state.clone(),
        };
        let json = serde_json::to_string(&record).unwrap();
        let restored: RecoveryRecord = serde_json::from_str(&json).unwrap();
        assert_eq!(restored.state.pending.as_ref().unwrap().target_pct, 175);
        assert_eq!(restored.state.baseline, Some(base.clone()));

        let mut applied = restored.state.clone();
        applied.reconcile_current(&s175);
        assert!(applied.pending.is_none());
        assert_eq!(applied.last_confirmed.as_ref().unwrap().target_pct, 175);
        assert_eq!(applied.baseline, Some(base.clone()));
        assert_eq!(applied.owner.as_ref().unwrap().conn_id, 2);
        assert_eq!(
            applied.owner.as_ref().unwrap().session_key.as_deref(),
            Some("s2")
        );

        let mut not_applied = restored.state;
        not_applied.reconcile_current(&s150);
        assert!(not_applied.pending.is_none());
        assert_eq!(not_applied.last_confirmed.as_ref().unwrap().target_pct, 150);
        assert_eq!(not_applied.baseline, Some(base.clone()));
        assert_eq!(not_applied.owner.as_ref().unwrap().conn_id, 1);
    }

    #[test]
    fn recovery_record_roundtrips_fractional_scales_bit_exactly() {
        for (scale, target_pct) in [
            (1.5094339847564697_f64, 150_u32),
            (1.7518248558044434_f64, 175_u32),
        ] {
            let layout = layout_with_scale(scale);
            let state = ScaleState {
                baseline: Some(layout_100()),
                last_confirmed: Some(AppliedScale {
                    layout: layout.clone(),
                    target_pct,
                }),
                pending: None,
                owner: Some(Owner {
                    conn_id: 7,
                    session_key: Some("s".to_owned()),
                }),
            };
            let record = RecoveryRecord {
                version: RECORD_VERSION,
                endpoint: EndpointIdentity {
                    uid: 1000,
                    bus_id: "bus".to_owned(),
                    mutter_owner: ":1.5".to_owned(),
                    logind_session: Some("2".to_owned()),
                },
                state,
            };
            let json = serde_json::to_string(&record).unwrap();
            let restored: RecoveryRecord = serde_json::from_str(&json).unwrap();
            let restored_layout = &restored.state.last_confirmed.as_ref().unwrap().layout;
            assert_eq!(
                restored_layout.logical_monitors[0].scale.to_bits(),
                scale.to_bits()
            );
            assert_eq!(restored_layout, &layout);
            assert_eq!(
                restored.state.restore_target(&layout, true),
                RestoreTarget::Restore(layout_100())
            );
        }
    }

    #[test]
    fn stale_serial_error_requires_access_denied_and_stale_message() {
        assert!(is_stale_serial_error(
            "org.freedesktop.DBus.Error.AccessDenied",
            "The requested configuration is stale information"
        ));
        assert!(is_stale_serial_error(
            "org.freedesktop.DBus.Error.AccessDenied",
            "STALE information"
        ));
        assert!(!is_stale_serial_error(
            "org.freedesktop.DBus.Error.InvalidArgs",
            "Invalid arguments"
        ));
        assert!(!is_stale_serial_error(
            "org.freedesktop.DBus.Error.InvalidArgs",
            "stale information"
        ));
        assert!(!is_stale_serial_error(
            "org.freedesktop.DBus.Error.AccessDenied",
            "not permitted"
        ));
    }

    #[test]
    fn layout_mode_change_invalidates_fingerprint_for_single_monitor() {
        let mut current = state(
            vec![monitor("eDP-1", &[1.0, 1.5, 1.75], None)],
            vec![logical("eDP-1", 1.0, true, 0)],
            false,
        );
        current.supports_changing_layout_mode = true;
        current.layout_mode = Some(0);
        let base = LayoutFingerprint::from_state(&current).unwrap();
        current.logical_monitors[0].scale = 1.5;
        let intended = LayoutFingerprint::from_state(&current).unwrap();

        let mut restore = ScaleState::default();
        restore.prepare_pending(1, Some("s1".to_owned()), 150, &base, &intended);
        restore.confirm_pending(1, Some("s1".to_owned()));

        let mut changed = current;
        changed.layout_mode = Some(1);
        let changed_layout = LayoutFingerprint::from_state(&changed).unwrap();
        assert_ne!(intended, changed_layout);
        assert_eq!(
            restore.restore_target(&changed_layout, true),
            RestoreTarget::SkipExternalChange
        );
    }

    #[test]
    fn live_target_match_is_noop_without_transaction_and_updates_owner_for_active_scale() {
        let current_state = state(
            vec![monitor("eDP-1", &[1.0, 1.5, 1.75], None)],
            vec![logical("eDP-1", 1.5, true, 0)],
            false,
        );
        let current_layout = LayoutFingerprint::from_state(&current_state).unwrap();
        let intended = build_apply_config(&current_state, 150).unwrap().fingerprint();
        assert_eq!(intended, current_layout);

        let mut fresh = ScaleState::default();
        assert_eq!(
            fresh.live_matches_apply_target(
                1,
                Some("s1".to_owned()),
                &current_layout,
                &intended
            ),
            Some(ApplyOutcome::Noop)
        );
        assert!(fresh.is_empty());

        let base = layout_100();
        let s175 = layout_with_scale(1.7518248558044434);
        let mut active = ScaleState::default();
        active.prepare_pending(1, Some("s1".to_owned()), 175, &base, &s175);
        active.confirm_pending(1, Some("s1".to_owned()));
        assert_eq!(
            active.live_matches_apply_target(
                2,
                Some("s2".to_owned()),
                &s175,
                &s175
            ),
            Some(ApplyOutcome::AlreadyApplied)
        );
        assert_eq!(active.baseline, Some(base));
        assert_eq!(active.owner.as_ref().unwrap().conn_id, 2);
        assert_eq!(active.last_confirmed.as_ref().unwrap().target_pct, 175);
        assert!(active.pending.is_none());
    }

    #[test]
    fn restore_failure_keeps_owner_so_retry_release_works() {
        let mut state = ScaleState::default();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        state.prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        state.confirm_pending(1, Some("s1".to_owned()));

        assert_eq!(
            state.release_plan(1, Some("s1"), &s150),
            Some(RestoreTarget::Restore(base.clone()))
        );
        assert!(state.owner_can_release(1, Some("s1")));
        assert_eq!(
            state.release_plan(1, Some("s1"), &s150),
            Some(RestoreTarget::Restore(base))
        );
        assert_eq!(state.last_confirmed.as_ref().unwrap().target_pct, 150);

        state.clear();
        assert!(state.is_empty());
    }

    #[test]
    fn mirror_and_global_raw_scale_intersection_rejects_label_only_matches() {
        let exact = 1.7518248558044434;
        let other = 1.7500000000000002;
        let mismatched = state(
            vec![
                monitor("DP-1", &[1.0, exact], None),
                monitor("DP-2", &[1.0, other], None),
            ],
            vec![LogicalMonitor {
                x: 0,
                y: 0,
                scale: 1.0,
                transform: 0,
                primary: true,
                monitors: vec![key("DP-1"), key("DP-2")],
            }],
            false,
        );
        assert_eq!(supported_presets_for_state(&mismatched), vec![100]);
        assert!(build_apply_config(&mismatched, 175).is_err());

        let global_mismatch = state(
            vec![
                monitor("DP-1", &[1.0, 1.5], None),
                monitor("DP-2", &[1.0, 1.5000000000000002], None),
            ],
            vec![
                logical("DP-1", 1.0, true, 0),
                logical("DP-2", 1.0, false, 2560),
            ],
            true,
        );
        assert_eq!(supported_presets_for_state(&global_mismatch), vec![100]);
        assert!(build_apply_config(&global_mismatch, 150).is_err());

        let global_match = state(
            vec![
                monitor("DP-1", &[1.0, 1.5, exact], None),
                monitor("DP-2", &[1.0, 1.5, exact], None),
            ],
            vec![
                logical("DP-1", 1.0, true, 0),
                logical("DP-2", 1.0, false, 2560),
            ],
            true,
        );
        assert!(supported_presets_for_state(&global_match).contains(&175));
        let plan = build_apply_config(&global_match, 175).unwrap();
        assert_eq!(plan.logical_monitors[0].scale.to_bits(), exact.to_bits());
        assert_eq!(plan.logical_monitors[1].scale.to_bits(), exact.to_bits());
    }

    #[test]
    fn startup_cancel_wins_prevents_commit() {
        let gate = StartupGate::new();
        assert!(gate.cancel_if_pending());
        assert!(!gate.try_commit());
        assert_eq!(gate.state.load(Ordering::SeqCst), STARTUP_CANCELLED);
        gate.finish();
        assert_eq!(gate.state.load(Ordering::SeqCst), STARTUP_CANCELLED);
    }

    #[test]
    fn startup_commit_wins_makes_caller_wait_until_done() {
        let gate = StartupGate::new();
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        assert!(gate.try_commit());
        assert!(!gate.cancel_if_pending());
        assert_eq!(gate.state.load(Ordering::SeqCst), STARTUP_COMMITTING);
        let _ = tx.send(());
        gate.finish();
        assert_eq!(gate.state.load(Ordering::SeqCst), STARTUP_DONE);
        rx.recv_timeout(Duration::from_secs(1)).unwrap();
    }

    #[test]
    fn layout_mode_is_in_fingerprint_even_when_mode_change_is_unsupported() {
        let mut current = state(
            vec![monitor("eDP-1", &[1.0, 1.5], None)],
            vec![logical("eDP-1", 1.0, true, 0)],
            false,
        );
        current.supports_changing_layout_mode = false;
        current.layout_mode = Some(0);
        let first = LayoutFingerprint::from_state(&current).unwrap();
        let first_plan = build_apply_config(&current, 150).unwrap();
        assert!(!first_plan.include_layout_mode);
        assert_eq!(first.layout_mode, Some(0));
        assert_eq!(first_plan.fingerprint().layout_mode, Some(0));

        current.layout_mode = Some(1);
        let second = LayoutFingerprint::from_state(&current).unwrap();
        let second_plan = build_apply_config(&current, 150).unwrap();
        assert_ne!(first, second);
        assert_ne!(first_plan.fingerprint(), second_plan.fingerprint());
    }

    fn temp_test_dir(name: &str) -> PathBuf {
        use std::sync::atomic::{AtomicU32, Ordering as AtomicOrdering};
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let id = COUNTER.fetch_add(1, AtomicOrdering::SeqCst);
        let dir = std::env::temp_dir().join(format!(
            "rustdesk-display-scale-{}-{}-{}",
            name,
            std::process::id(),
            id
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn test_endpoint() -> EndpointIdentity {
        EndpointIdentity {
            uid: 1000,
            bus_id: "bus".to_owned(),
            mutter_owner: ":1.5".to_owned(),
            logind_session: Some("2".to_owned()),
        }
    }

    #[test]
    fn record_version_is_checked_first_and_load_drops_conn_id() {
        use std::os::unix::fs::OpenOptionsExt;

        let dir = temp_test_dir("record");
        let euid = euid();
        let endpoint = test_endpoint();
        let legacy_v1 = concat!(
            r#"{"version":1,"endpoint":{"uid":1000,"bus_id":"bus","#,
            r#""mutter_owner":":1.5","logind_session":"2"},"#,
            r#""state":{"baseline":{"logical_monitors":[{"x":0,"y":0,"#,
            r#""scale":1.5,"transform":0,"primary":true,"monitors":[]}]}}}"#
        );
        let mut legacy = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(dir.join(RECORD_FILE))
            .unwrap();
        legacy.write_all(legacy_v1.as_bytes()).unwrap();
        assert!(read_record(&dir, euid).unwrap().is_none());

        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        let state = ScaleState {
            baseline: Some(base.clone()),
            last_confirmed: Some(AppliedScale {
                layout: base,
                target_pct: 100,
            }),
            pending: Some(PendingScale {
                layout: s150,
                target_pct: 150,
                owner: Some(Owner {
                    conn_id: 12,
                    session_key: Some("pending".to_owned()),
                }),
            }),
            owner: Some(Owner {
                conn_id: 11,
                session_key: Some("owner".to_owned()),
            }),
        };
        write_record(
            &dir,
            &RecoveryRecord {
                version: RECORD_VERSION,
                endpoint,
                state,
            },
        )
        .unwrap();
        let loaded = read_record(&dir, euid).unwrap().unwrap();
        assert_eq!(loaded.version, 2);
        let owner = loaded.state.owner.as_ref().unwrap();
        assert_eq!(owner.conn_id, 0);
        assert_eq!(owner.session_key.as_deref(), Some("owner"));
        let pending_owner = loaded
            .state
            .pending
            .as_ref()
            .unwrap()
            .owner
            .as_ref()
            .unwrap();
        assert_eq!(pending_owner.conn_id, 0);
        assert_eq!(pending_owner.session_key.as_deref(), Some("pending"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn releasing_record_lock_clears_loaded_cache_and_reloads_new_record() {
        let dir = temp_test_dir("lock");
        let euid = euid();
        let endpoint = test_endpoint();
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        let s175 = layout_with_scale(1.75);
        let mut first = ScaleState::default();
        first.prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        first.confirm_pending(1, Some("s1".to_owned()));
        write_record(
            &dir,
            &RecoveryRecord {
                version: RECORD_VERSION,
                endpoint: endpoint.clone(),
                state: first,
            },
        )
        .unwrap();

        let mut worker = Worker::new();
        worker.ensure_record_lock(&dir, euid).unwrap();
        worker.ensure_record_loaded(&dir, euid, &endpoint).unwrap();
        assert!(worker.initialized);
        assert_eq!(
            worker.state.last_confirmed.as_ref().unwrap().target_pct,
            150
        );

        worker.state.clear();
        worker.release_record_lock_if_empty();
        assert!(worker.record_lock.is_none());
        assert!(!worker.initialized);
        assert!(worker.state.is_empty());
        assert!(worker.endpoint.is_none());

        let mut second = ScaleState::default();
        second.prepare_pending(2, Some("s2".to_owned()), 175, &base, &s175);
        second.confirm_pending(2, Some("s2".to_owned()));
        write_record(
            &dir,
            &RecoveryRecord {
                version: RECORD_VERSION,
                endpoint: endpoint.clone(),
                state: second,
            },
        )
        .unwrap();

        worker.ensure_record_lock(&dir, euid).unwrap();
        worker.ensure_record_loaded(&dir, euid, &endpoint).unwrap();
        assert!(worker.initialized);
        assert_eq!(
            worker.state.last_confirmed.as_ref().unwrap().target_pct,
            175
        );
        worker.release_record_lock();
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn session_object_path_reply_decodes_as_dbus_path() {
        let mut message = Message::new_method_call(
            "org.freedesktop.login1",
            "/org/freedesktop/login1",
            "org.freedesktop.login1.Manager",
            "GetSessionByPID",
        )
        .unwrap();
        {
            let mut iter = IterAppend::new(&mut message);
            iter.append(dbus::Path::from("/org/freedesktop/login1/session/_32"));
        }
        let path = read_path_reply(&message, "GetSessionByPID").unwrap();
        assert_eq!(&*path, "/org/freedesktop/login1/session/_32");
        assert!(read_string_reply(&message, "GetSessionByPID").is_err());
    }

    #[test]
    fn cgroup_session_parsing_and_session_slice_detection() {
        let sessions: Vec<String> = parse_proc_cgroup_sessions(
            "0::/user.slice/user-1000.slice/session-2.scope\n1:name=systemd:/user.slice/user-1000.slice/session-3.scope\n",
        );
        assert_eq!(sessions, vec!["2".to_owned(), "3".to_owned()]);
        assert!(is_systemd_session_slice_user_service(
            "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@wayland.service\n",
            1000
        ));
        assert!(!is_systemd_session_slice_user_service(
            "0::/user.slice/user-1000.slice/user@1000.service/app.slice/org.gnome.Shell@wayland.service\n",
            1000
        ));
        assert!(!is_systemd_session_slice_user_service(
            "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@wayland.service\n",
            1001
        ));
        assert!(!is_systemd_session_slice_user_service(
            "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@wayland.scope\n",
            1000
        ));
    }

    #[test]
    fn wayland_peer_creds_binding_accepts_session_slice_and_rejects_nested_shell() {
        let cgroup = "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@wayland.service\n";
        let matching = SocketPeerCreds { pid: 1234, uid: 1000 };
        assert!(verify_mutter_binding(
            1000,
            "2",
            "wayland",
            1234,
            cgroup,
            b"",
            Some("wayland-0"),
            None,
            false,
            &LogindSessionLookup::NoSessionForPid,
            Some(matching),
        )
        .is_ok());

        let nested = SocketPeerCreds { pid: 5678, uid: 1000 };
        assert!(verify_mutter_binding(
            1000,
            "2",
            "wayland",
            1234,
            "0::/user.slice/user-1000.slice/session-2.scope\n",
            b"XDG_SESSION_ID=2\0WAYLAND_DISPLAY=wayland-0\0",
            Some("wayland-0"),
            None,
            false,
            &LogindSessionLookup::Session("2".to_owned()),
            Some(nested),
        )
        .is_err());

        let other_uid = SocketPeerCreds { pid: 1234, uid: 1001 };
        assert!(verify_mutter_binding(
            1000,
            "2",
            "wayland",
            1234,
            cgroup,
            b"",
            Some("wayland-0"),
            None,
            false,
            &LogindSessionLookup::NoSessionForPid,
            Some(other_uid),
        )
        .is_err());

        assert!(verify_mutter_binding(
            1000,
            "2",
            "wayland",
            1234,
            "0::/user.slice/user-1000.slice/user@1000.service/app.slice/org.example.App.service\n",
            b"",
            Some("wayland-0"),
            None,
            false,
            &LogindSessionLookup::NoSessionForPid,
            Some(matching),
        )
        .is_err());

        assert!(verify_mutter_binding(
            1000,
            "2",
            "wayland",
            1234,
            "0::/user.slice/user-1000.slice/session-2.scope\n",
            b"",
            Some("wayland-0"),
            None,
            false,
            &LogindSessionLookup::Session("3".to_owned()),
            Some(matching),
        )
        .is_err());

        assert!(verify_mutter_binding(
            1000,
            "2",
            "wayland",
            1234,
            cgroup,
            b"",
            Some("wayland-0"),
            None,
            false,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());
    }

    #[test]
    fn x11_binding_requires_matching_logind_session_and_display() {
        let x11_cgroup = "0::/user.slice/user-1000.slice/session-2.scope\n";
        let environ = b"XDG_SESSION_ID=2\0DISPLAY=:0\0";
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            x11_cgroup,
            environ,
            Some(":0"),
            Some(":0"),
            true,
            &LogindSessionLookup::Session("2".to_owned()),
            None,
        )
        .is_ok());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            x11_cgroup,
            environ,
            Some(":0"),
            Some(":0"),
            true,
            &LogindSessionLookup::Session("3".to_owned()),
            None,
        )
        .is_err());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            x11_cgroup,
            environ,
            Some(":0"),
            Some(":0"),
            true,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            x11_cgroup,
            environ,
            Some(":1"),
            Some(":0"),
            true,
            &LogindSessionLookup::Session("2".to_owned()),
            None,
        )
        .is_err());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            x11_cgroup,
            b"XDG_SESSION_ID=3\0DISPLAY=:0\0",
            Some(":0"),
            Some(":0"),
            true,
            &LogindSessionLookup::Session("2".to_owned()),
            None,
        )
        .is_err());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            x11_cgroup,
            environ,
            Some(":0"),
            Some(":1"),
            true,
            &LogindSessionLookup::Session("2".to_owned()),
            None,
        )
        .is_err());
    }

    #[test]
    fn x11_binding_accepts_exact_gnome_shell_x11_user_service_without_logind_session() {
        let cgroup = "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@x11.service\n";
        let environ = b"DISPLAY=:0\0";
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            cgroup,
            environ,
            Some(":0"),
            Some(":0"),
            true,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_ok());

        for wrong in [
            "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@wayland.service\n",
            "0::/user.slice/user-1000.slice/user@1000.service/session.slice/evil-org.gnome.Shell@x11.service\n",
            "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@x11.service/child\n",
            "0::/user.slice/user-1000.slice/user@1000.service/session.slice/org.gnome.Shell@x11.service.d\n",
            "0::/user.slice/user-1000.slice/user@1000.service/app.slice/org.gnome.Shell@x11.service\n",
            "0::/user.slice/user-1000.slice/user@1001.service/session.slice/org.gnome.Shell@x11.service\n",
        ] {
            assert!(verify_mutter_binding(
                1000,
                "2",
                "x11",
                1234,
                wrong,
                environ,
                Some(":0"),
                Some(":0"),
                true,
                &LogindSessionLookup::NoSessionForPid,
                None,
            )
            .is_err());
        }

        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            cgroup,
            environ,
            Some(":0"),
            Some(":0"),
            false,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());

        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            cgroup,
            environ,
            Some(":0"),
            None,
            true,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            cgroup,
            environ,
            Some(":0"),
            Some(""),
            true,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());

        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            cgroup,
            environ,
            Some(":0"),
            Some(":1"),
            true,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            cgroup,
            b"DISPLAY=:1\0",
            Some(":1"),
            Some(":0"),
            true,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());
        assert!(verify_mutter_binding(
            1000,
            "2",
            "x11",
            1234,
            cgroup,
            b"DISPLAY=:1\0",
            Some(":0"),
            Some(":0"),
            true,
            &LogindSessionLookup::NoSessionForPid,
            None,
        )
        .is_err());
    }

    #[test]
    fn no_reply_barrier_resolves_pending_or_poisons_worker() {
        let base = layout_100();
        let s150 = layout_with_scale(1.5);
        let s175 = layout_with_scale(1.75);

        let mut worker = Worker::new();
        worker
            .state
            .prepare_pending(5, Some("s1".to_owned()), 150, &base, &s150);
        let (result, persist) = worker.resolve_timeout_observation(
            "NoReply",
            Some(&s150),
            &s150,
            5,
            Some("s1".to_owned()),
        );
        assert_eq!(result, Ok(ApplyOutcome::Applied));
        assert!(persist);
        assert!(!worker.poisoned);
        assert!(worker.state.pending.is_none());
        assert_eq!(
            worker.state.last_confirmed.as_ref().unwrap().target_pct,
            150
        );
        assert_eq!(worker.state.last_confirmed.as_ref().unwrap().layout, s150);
        assert_eq!(worker.state.owner.as_ref().unwrap().conn_id, 5);

        let mut worker = Worker::new();
        worker
            .state
            .prepare_pending(1, Some("s1".to_owned()), 150, &base, &s150);
        worker.state.confirm_pending(1, Some("s1".to_owned()));
        worker
            .state
            .prepare_pending(2, Some("s2".to_owned()), 175, &s150, &s175);
        let (result, persist) = worker.resolve_timeout_observation(
            "NoReply",
            Some(&s150),
            &s175,
            2,
            Some("s2".to_owned()),
        );
        assert!(result.is_err());
        assert!(persist);
        assert!(!worker.poisoned);
        assert!(worker.state.pending.is_none());
        assert_eq!(
            worker.state.last_confirmed.as_ref().unwrap().target_pct,
            150
        );
        assert_eq!(worker.state.owner.as_ref().unwrap().conn_id, 1);

        let mut worker = Worker::new();
        worker
            .state
            .prepare_pending(2, Some("s2".to_owned()), 175, &s150, &s175);
        let (result, persist) = worker.resolve_timeout_observation(
            "NoReply",
            None,
            &s175,
            2,
            Some("s2".to_owned()),
        );
        assert!(result.is_err());
        assert!(!persist);
        assert!(worker.poisoned);
        assert_eq!(worker.state.pending.as_ref().unwrap().target_pct, 175);
        assert_eq!(worker.state.baseline, Some(s150));
        assert!(!worker.state.is_empty());
        assert_eq!(
            classify_pending_timeout(&worker.state, &s175, None),
            PendingTimeoutObservation::Unconfirmed
        );
    }

    #[test]
    fn wayland_socket_path_handles_absolute_relative_and_non_utf8() {
        use std::ffi::OsString;
        use std::os::unix::ffi::OsStringExt;

        let runtime = Path::new("/run/user/1000");
        assert_eq!(
            resolve_wayland_socket_path(Some(OsStr::new("wayland-0")), Some(runtime)).unwrap(),
            PathBuf::from("/run/user/1000/wayland-0")
        );
        assert_eq!(
            resolve_wayland_socket_path(Some(OsStr::new("/tmp/wayland-9")), None).unwrap(),
            PathBuf::from("/tmp/wayland-9")
        );
        assert!(resolve_wayland_socket_path(None, Some(runtime)).is_err());
        assert!(resolve_wayland_socket_path(Some(OsStr::new("")), Some(runtime)).is_err());
        assert!(resolve_wayland_socket_path(Some(OsStr::new("wayland-0")), None).is_err());
        let non_utf8 = OsString::from_vec(vec![b'w', b'a', b'y', 0xff]);
        assert!(
            resolve_wayland_socket_path(Some(non_utf8.as_os_str()), Some(runtime)).is_err()
        );
    }

    #[test]
    fn loginctl_show_session_requests_display_and_parses_properties() {
        let args = loginctl_show_session_args("42");
        assert_eq!(
            args,
            [
                "show-session",
                "--all",
                "-p",
                "Class",
                "-p",
                "Type",
                "-p",
                "User",
                "-p",
                "Display",
                "--",
                "42",
            ]
        );

        let properties =
            parse_loginctl_properties(b"Class=user\nType=x11\nUser=1000\nDisplay=:0\n");
        assert_eq!(properties.get("Class").map(String::as_str), Some("user"));
        assert_eq!(properties.get("Type").map(String::as_str), Some("x11"));
        assert_eq!(properties.get("User").map(String::as_str), Some("1000"));
        assert_eq!(properties.get("Display").map(String::as_str), Some(":0"));
    }

    #[test]
    fn verify_owner_exited_on_fresh_bus_requires_matching_bus_and_missing_owner() {
        fn probe(
            expected_bus_id: &str,
            destination: &str,
            open: Result<(), &str>,
            bus_id: Result<&str, &str>,
            owner: Result<bool, &str>,
        ) -> bool {
            verify_owner_exited_on_fresh_bus(
                expected_bus_id,
                destination,
                || open.map_err(|err| err.to_owned()),
                |_| bus_id.map(|id| id.to_owned()).map_err(|err| err.to_owned()),
                |_, _| owner.map_err(|err| err.to_owned()),
            )
        }

        assert!(probe("bus-1", ":1.42", Ok(()), Ok("bus-1"), Ok(false)));
        assert!(!probe("bus-1", ":1.42", Ok(()), Ok("bus-1"), Ok(true)));
        assert!(!probe("bus-1", ":1.42", Ok(()), Ok("bus-2"), Ok(false)));
        assert!(!probe("", ":1.42", Ok(()), Ok("bus-1"), Ok(false)));
        assert!(!probe("bus-1", ":1.42", Err("open"), Ok("bus-1"), Ok(false)));
        assert!(!probe("bus-1", ":1.42", Ok(()), Err("id"), Ok(false)));
        assert!(!probe("bus-1", ":1.42", Ok(()), Ok("bus-1"), Err("owner")));
        assert!(!probe("bus-1", "", Ok(()), Ok("bus-1"), Ok(false)));
    }
}
