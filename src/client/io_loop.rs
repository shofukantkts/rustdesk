#[cfg(not(any(target_os = "android", target_os = "ios")))]
use crate::clipboard::{update_clipboard, ClipboardSide};
#[cfg(not(any(target_os = "ios")))]
use crate::{audio_service, clipboard::CLIPBOARD_INTERVAL, ConnInner, CLIENT_SERVER};
use crate::{
    client::{
        self, new_voice_call_request, Client, Data, Interface, MediaData, MediaSender,
        QualityStatus, MILLI1, SEC30,
    },
    common::get_default_sound_input,
    ui_session_interface::{InvokeUiSession, Session},
};

// Empirical no-data window before exposing the restart reconnect state to the UI.
// Restart msgbox text is kept as a legacy UI fallback; Flutter handles the type as a control event.
const RESTART_REMOTE_DEVICE_NO_DATA_TIMEOUT: Duration = Duration::from_secs(5);
const KCP_CLOSE_REASON_FLUSH_DELAY: Duration = Duration::from_millis(30);
// Deadline for the parting close-reason send once the peer is presumed gone; KCP waits for send
// capacity with no deadline of its own.
const KCP_CLOSE_REASON_GONE_DEADLINE: Duration = Duration::from_millis(500);
// Grace after ICE reports Disconnected, which it does ~5s after it stops hearing from the peer,
// for ~8s in total. Disconnected is transient by design, so this waits out a Wi-Fi roam or a
// sleep/wake rather than acting on the first hint.
const WEBRTC_SUSPECT_GRACE: Duration = Duration::from_secs(3);
// KCP gets no such hint, only how long since a packet arrived; its endpoint pings an idle peer
// about every 2s, so this is several missed pings, and matches the 8s WebRTC arrives at.
const KCP_PEER_SILENCE_LIMIT: Duration = Duration::from_secs(8);
// Do not let a stalled peer stream hold up local transfer cleanup or the cancel ack.
const CANCEL_SEND_TIMEOUT: Duration = Duration::from_secs(1);
// How often a dial in flight re-checks that its connection round is still current.
const DIAL_CANCEL_POLL: Duration = Duration::from_millis(100);

fn is_reconnect_control_msgbox(msgtype: &str, title: &str) -> bool {
    matches!(
        msgtype,
        "restarting" | "restarting-show" | "relay-hint" | "relay-hint2"
    ) || (msgtype == "error" && title == "Connection Error")
}

#[cfg(any(target_os = "ios", test))]
pub(crate) const REMOTE_DISPLAY_SCALE_PRESETS: &[u32] = &[100, 125, 150, 175, 200];
#[cfg(any(target_os = "ios", test))]
pub(crate) const REMOTE_DISPLAY_SCALE_PLATFORM_KEY: &str = "remote_display_scale_presets";

#[cfg(any(target_os = "ios", test))]
pub(crate) fn parse_remote_display_scale_presets(platform_additions: &str) -> Vec<u32> {
    let Ok(root) = serde_json::from_str::<serde_json::Value>(platform_additions) else {
        return Vec::new();
    };
    let Some(values) = root
        .as_object()
        .and_then(|obj| obj.get(REMOTE_DISPLAY_SCALE_PLATFORM_KEY))
        .and_then(|value| value.as_array())
    else {
        return Vec::new();
    };
    let mut presets = Vec::new();
    for value in values {
        if let Some(raw) = value.as_u64() {
            if let Some(preset) = REMOTE_DISPLAY_SCALE_PRESETS
                .iter()
                .copied()
                .find(|preset| *preset as u64 == raw)
            {
                presets.push(preset);
            }
        }
    }
    presets.sort_unstable();
    presets.dedup();
    presets
}

#[cfg(any(target_os = "ios", test))]
pub(crate) fn parse_auto_remote_display_scale_pref(raw: &str) -> Option<(bool, u32)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "inherit" {
        return None;
    }
    let mut parts = trimmed.split(':');
    let mode = parts.next()?;
    let percent_text = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let enabled = match mode {
        "on" => true,
        "off" => false,
        _ => return None,
    };
    if percent_text.is_empty() || !percent_text.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let percent = percent_text.parse::<u32>().ok()?;
    if !REMOTE_DISPLAY_SCALE_PRESETS.contains(&percent) {
        return None;
    }
    Some((enabled, percent))
}

#[cfg(any(target_os = "ios", test))]
pub(crate) fn resolve_auto_remote_display_scale_target(
    peer_pref: &str,
    local_pref: &str,
    supported_presets: &[u32],
    is_default_conn: bool,
    keyboard_enabled: bool,
    view_only: bool,
) -> Option<u32> {
    if !is_default_conn || supported_presets.is_empty() || !keyboard_enabled {
        return None;
    }
    let (enabled, percent) = parse_auto_remote_display_scale_pref(peer_pref)
        .or_else(|| parse_auto_remote_display_scale_pref(local_pref))
        .unwrap_or((false, 150));
    if !enabled {
        return Some(0);
    }
    if view_only {
        return None;
    }
    if supported_presets.contains(&percent) {
        Some(percent)
    } else {
        None
    }
}

pub(crate) fn is_display_scale_msgbox(msgtype: &str, title: &str) -> bool {
    msgtype == "custom-nook-nocancel-hasclose" && title == "Display scale"
}

#[cfg(any(target_os = "ios", test))]
pub(crate) fn build_remote_display_scale_msg(percent: u32) -> Message {
    let mut misc = Misc::new();
    misc.set_remote_display_scale_percent(percent);
    let mut msg = Message::new();
    msg.set_misc(misc);
    msg
}

#[cfg(feature = "unix-file-copy-paste")]
use crate::{clipboard::try_empty_clipboard_files, clipboard_file::unix_file_clip};
use base::{
    config::keys,
    fs::{
        self, can_enable_overwrite_detection, get_job, get_string, new_send_confirm,
        DigestCheckResult, RemoveJobMeta,
    },
    message_proto::{permission_info::Permission, *},
};
#[cfg(any(
    target_os = "windows",
    all(target_os = "macos", feature = "unix-file-copy-paste")
))]
use clipboard::ContextSend;
use crossbeam_queue::ArrayQueue;
#[cfg(not(target_os = "ios"))]
use hbb_common::tokio::sync::mpsc::error::TryRecvError;
use hbb_common::{
    allow_err,
    config::{self, LocalConfig, TransferSerde},
    get_time, log,
    protobuf::Message as _,
    rendezvous_proto::ConnType,
    timeout,
    tokio::{
        self,
        sync::mpsc,
        time::{self, Duration, Instant},
    },
    Stream,
};
#[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
use hbb_common::{tokio::sync::Mutex as TokioMutex, ResultType};
use scrap::{video_diag, CodecFormat};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    ffi::c_void,
    num::NonZeroI64,
    path::PathBuf,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, RwLock,
    },
};

pub struct Remote<T: InvokeUiSession> {
    handler: Session<T>,
    round: u32,
    audio_sender: MediaSender,
    receiver: mpsc::UnboundedReceiver<Data>,
    pending_ui_data: VecDeque<Data>,
    sender: mpsc::UnboundedSender<Data>,
    // Stop sending local audio to remote client.
    stop_voice_call_sender: Option<std::sync::mpsc::Sender<()>>,
    voice_call_request_timestamp: Option<NonZeroI64>,
    read_jobs: Vec<fs::TransferJob>,
    write_jobs: Vec<fs::TransferJob>,
    remove_jobs: HashMap<i32, RemoveJob>,
    timer: crate::RustDeskInterval,
    last_update_jobs_status: (Instant, HashMap<i32, u64>),
    is_connected: bool,
    established: bool,
    first_frame: bool,
    #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
    client_conn_id: i32, // used for file clipboard
    data_count: Arc<AtomicUsize>,
    video_format: CodecFormat,
    elevation_requested: bool,
    peer_info: ParsedPeerInfo,
    #[cfg(target_os = "ios")]
    peer_info_received: bool,
    #[cfg(target_os = "ios")]
    last_sent_remote_display_scale: Option<u32>,
    video_threads: HashMap<usize, VideoThread>,
    chroma: Arc<RwLock<Option<Chroma>>>,
    last_record_state: bool,
    sent_close_reason: bool,
    stream_aborted: bool,
    terminated_jobs: HashSet<i32>,
    exit_acked_jobs: HashSet<i32>,
}

enum DialWait<T> {
    Completed(T),
    Cancelled,
}

/// Waits for a dial future while also watching the UI channel for `Data::Close`
/// and the connection round for invalidation, so closing or timing out a
/// session interrupts the dial instead of waiting for it to finish. UI
/// messages other than `Close` are preserved for the caller to replay.
async fn wait_for_dial_cancellation<T, F>(
    dial: F,
    receiver: &mut mpsc::UnboundedReceiver<Data>,
    pending_ui: &mut VecDeque<Data>,
    is_round_current: impl Fn() -> bool,
) -> DialWait<T>
where
    F: std::future::Future<Output = T>,
{
    tokio::pin!(dial);
    loop {
        if !is_round_current() {
            return DialWait::Cancelled;
        }
        tokio::select! {
            biased;
            data = receiver.recv() => match data {
                Some(Data::Close) | None => return DialWait::Cancelled,
                Some(other) => pending_ui.push_back(other),
            },
            _ = tokio::time::sleep(DIAL_CANCEL_POLL) => {}
            res = &mut dial => {
                if is_round_current() {
                    return DialWait::Completed(res);
                }
                return DialWait::Cancelled;
            }
        }
    }
}

#[derive(Default)]
struct ParsedPeerInfo {
    platform: String,
    is_installed: bool,
    idd_impl: String,
    support_view_camera: bool,
    support_terminal: bool,
    #[cfg(target_os = "ios")]
    remote_display_scale_presets: Vec<u32>,
}

impl ParsedPeerInfo {
    fn is_support_virtual_display(&self) -> bool {
        self.is_installed
            && self.platform == "Windows"
            && (self.idd_impl == "rustdesk_idd" || self.idd_impl == "amyuni_idd")
    }
}

impl<T: InvokeUiSession> Remote<T> {
    pub fn new(
        handler: Session<T>,
        receiver: mpsc::UnboundedReceiver<Data>,
        sender: mpsc::UnboundedSender<Data>,
        round: u32,
    ) -> Self {
        handler.ui_handler.set_connection_round(round);
        *handler.server_file_transfer_enabled.write().unwrap() = true;
        *handler.server_keyboard_enabled.write().unwrap() = true;
        handler.ui_handler.set_permission("file", true);
        Self {
            handler,
            round,
            audio_sender: crate::client::start_audio_thread(),
            receiver,
            pending_ui_data: VecDeque::new(),
            sender,
            read_jobs: Vec::new(),
            write_jobs: Vec::new(),
            remove_jobs: Default::default(),
            timer: crate::rustdesk_interval(time::interval(SEC30)),
            last_update_jobs_status: (Instant::now(), Default::default()),
            is_connected: false,
            established: false,
            first_frame: false,
            #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
            client_conn_id: 0,
            data_count: Arc::new(AtomicUsize::new(0)),
            video_format: CodecFormat::Unknown,
            stop_voice_call_sender: None,
            voice_call_request_timestamp: None,
            elevation_requested: false,
            peer_info: Default::default(),
            #[cfg(target_os = "ios")]
            peer_info_received: false,
            #[cfg(target_os = "ios")]
            last_sent_remote_display_scale: None,
            video_threads: Default::default(),
            chroma: Default::default(),
            last_record_state: false,
            sent_close_reason: false,
            stream_aborted: false,
            terminated_jobs: HashSet::new(),
            exit_acked_jobs: HashSet::new(),
        }
    }

    pub(crate) fn is_round_current(&self) -> bool {
        self.handler.is_round_current(self.round)
    }

    #[cfg(target_os = "ios")]
    async fn maybe_send_remote_display_scale(&mut self, peer: &mut Stream, force: bool) {
        if !self.is_round_current() || !self.peer_info_received || !self.handler.is_default() {
            return;
        }
        let peer_pref = self
            .handler
            .get_option(keys::OPTION_AUTO_REMOTE_DISPLAY_SCALE.to_owned());
        let local_pref = config::LocalConfig::get_option(keys::OPTION_AUTO_REMOTE_DISPLAY_SCALE);
        let keyboard_enabled = *self.handler.server_keyboard_enabled.read().unwrap();
        let view_only = self.handler.lc.read().unwrap().view_only.v;
        let Some(percent) = resolve_auto_remote_display_scale_target(
            &peer_pref,
            &local_pref,
            &self.peer_info.remote_display_scale_presets,
            self.handler.is_default(),
            keyboard_enabled,
            view_only,
        ) else {
            return;
        };
        if !force && self.last_sent_remote_display_scale == Some(percent) {
            return;
        }
        if !self.is_round_current() {
            return;
        }
        let msg = build_remote_display_scale_msg(percent);
        if let Err(err) = peer.send(&msg).await {
            log::warn!(
                "Failed to send remote display scale {}% for peer {}: {}",
                percent,
                self.handler.get_id(),
                err
            );
        } else {
            self.last_sent_remote_display_scale = Some(percent);
        }
    }

    fn forward_msgbox(&self, msgbox: MessageBox) {
        let mut link = msgbox.link;
        if let Some(v) = config::HELPER_URL.get(&link as &str) {
            link = v.to_string();
        } else {
            log::warn!("Message box ignore link {} for security", &link);
            link = "".to_string();
        }
        if is_reconnect_control_msgbox(&msgbox.msgtype, &msgbox.title)
            || is_display_scale_msgbox(&msgbox.msgtype, &msgbox.title)
        {
            self.handler.msgbox_with_failure_for_round(
                self.round,
                &msgbox.msgtype,
                &msgbox.title,
                &msgbox.text,
                &link,
                "",
            );
        } else {
            self.handler
                .msgbox(&msgbox.msgtype, &msgbox.title, &msgbox.text, &link);
        }
    }

    fn is_terminated_job(&self, id: i32) -> bool {
        self.terminated_jobs.contains(&id)
    }

    fn ack_exiting_job_ids(&mut self, ids: impl IntoIterator<Item = i32>) {
        let mut ids: Vec<i32> = ids.into_iter().collect();
        ids.sort_unstable();
        ids.dedup();
        for id in ids {
            if self.is_terminated_job(id) || !self.exit_acked_jobs.insert(id) {
                continue;
            }
            self.handler.job_cancel_ack(id, self.round);
        }
    }

    pub async fn io_loop(&mut self, key: &str, token: &str, round: u32) {
        #[cfg(target_os = "windows")]
        let _file_clip_context_holder = {
            // `is_port_forward()` will not reach here, but we still check it for clarity.
            if self.handler.is_default() {
                // It is ok to call this function multiple times.
                ContextSend::enable(true);
                Some(crate::SimpleCallOnReturn {
                    b: true,
                    f: Box::new(|| {
                        // No need to call `enable(false)` for sciter version, because each client of sciter version is a new process.
                        // It's better to check if the peers are windows(support file copy&paste), but it's not necessary.
                        #[cfg(feature = "flutter")]
                        if !crate::flutter::sessions::has_sessions_running(ConnType::DEFAULT_CONN) {
                            ContextSend::enable(false);
                        };
                    }),
                })
            } else {
                None
            }
        };

        let mut received = false;
        let conn_type = if self.handler.is_file_transfer() {
            ConnType::FILE_TRANSFER
        } else if self.handler.is_view_camera() {
            ConnType::VIEW_CAMERA
        } else if self.handler.is_terminal() {
            ConnType::TERMINAL
        } else {
            ConnType::default()
        };

        if !self.is_round_current() {
            log::info!(
                "Session {} skip cancelled round {} before dialing",
                self.handler.get_id(),
                round
            );
            self.finish_local_jobs_on_exit().await;
            return;
        }
        let handler = self.handler.clone();
        let dial_wait = wait_for_dial_cancellation(
            Client::start(
                &handler.get_id(),
                key,
                token,
                conn_type,
                handler.clone(),
            ),
            &mut self.receiver,
            &mut self.pending_ui_data,
            || handler.is_round_current(round),
        )
        .await;
        let start_result = match dial_wait {
            DialWait::Completed(result) => result,
            DialWait::Cancelled => {
                log::info!(
                    "Session {} cancelled round {} while dialing",
                    self.handler.get_id(),
                    round
                );
                self.finish_local_jobs_on_exit().await;
                self.handle_disconnected(round);
                return;
            }
        };
        match start_result {
            Ok(((mut peer, direct, pk, kcp, stream_type), (feedback, rendezvous_server))) => {
                let is_secured = peer.is_secured();
                // Only WebRTC needs refining: its label names the transport that won the race,
                // not the family ICE ended up nominating, and it is the one path where the two
                // can disagree with the address the rendezvous observed.
                let stream_type = if peer.webrtc_remote_ipv6().await.unwrap_or(false) {
                    "WebRTC/IPv6"
                } else {
                    stream_type
                };
                if !self.is_round_current() {
                    log::info!(
                        "Session {} drop stale round {} connection",
                        self.handler.lc.read().unwrap().session_id,
                        round
                    );
                    self.finish_local_jobs_on_exit().await;
                    self.handle_disconnected(round);
                    return;
                }
                self.established = true;
                if !self
                    .handler
                    .connection_round_state
                    .lock()
                    .unwrap()
                    .set_connected(round)
                {
                    self.finish_local_jobs_on_exit().await;
                    self.handle_disconnected(round);
                    return;
                }
                self.handler.publish_connection_ready_for_round(
                    self.round,
                    is_secured,
                    direct,
                    stream_type,
                ); // flutter -> connection_ready
                log::info!(
                    "P2P connection established: peer={}, round={}, stream_type={}, direct={}, secure={}, server_signed_pk_verified={}",
                    self.handler.get_id(),
                    round,
                    stream_type,
                    direct,
                    is_secured,
                    pk.is_some()
                );
                if !is_secured
                    && !crate::common::is_direct_ip_access(&self.handler.get_id())
                    && !client::confirm_insecure_connection(&self.handler, &mut self.receiver).await
                {
                    log::warn!(
                        "Closing connection {}: insecure connection rejected (stream_type={}, direct={})",
                        self.handler.get_id(),
                        stream_type,
                        direct
                    );
                    self.send_close_reason(&mut peer, "insecure_rejected").await;
                    if kcp.is_some() {
                        tokio::time::sleep(KCP_CLOSE_REASON_FLUSH_DELAY).await;
                    }
                    self.finish_local_jobs_on_exit().await;
                    self.handle_disconnected(round);
                    return;
                }
                if !self.is_round_current() {
                    self.finish_local_jobs_on_exit().await;
                    self.handle_disconnected(round);
                    return;
                }
                self.handler.update_direct(Some(direct));
                if conn_type == ConnType::DEFAULT_CONN || conn_type == ConnType::VIEW_CAMERA {
                    self.handler
                        .set_fingerprint(crate::common::pk_to_fingerprint(pk.unwrap_or_default()));
                }

                // just build for now
                #[cfg(not(any(target_os = "windows", feature = "unix-file-copy-paste")))]
                let (_tx_holder, mut rx_clip_client) = mpsc::unbounded_channel::<i32>();

                #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
                let (_tx_holder, rx) = mpsc::unbounded_channel();
                #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
                let mut rx_clip_client_holder = (Arc::new(TokioMutex::new(rx)), None);
                #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
                {
                    if self.handler.is_default() {
                        (self.client_conn_id, rx_clip_client_holder.0) =
                            clipboard::get_rx_cliprdr_client(&self.handler.get_id());
                        log::debug!("get cliprdr client for conn_id {}", self.client_conn_id);
                        let client_conn_id = self.client_conn_id;
                        rx_clip_client_holder.1 = Some(crate::SimpleCallOnReturn {
                            b: true,
                            f: Box::new(move || {
                                clipboard::remove_channel_by_conn_id(client_conn_id);
                            }),
                        });
                    };
                }
                #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
                let mut rx_clip_client = rx_clip_client_holder.0.lock().await;

                let mut status_timer =
                    crate::rustdesk_interval(time::interval(Duration::new(1, 0)));
                let mut fps_instant = Instant::now();

                let _keep_it = client::hc_connection(feedback, rendezvous_server, token).await;
                let mut last_recv_time = Instant::now();
                let mut webrtc_suspect_since: Option<Instant> = None;
                let mut last_rx_progress = peer.rx_progress();
                let mut peer_gone = false;

                loop {
                    if !self.is_round_current() {
                        break;
                    }
                    if let Some(d) = self.pending_ui_data.pop_front() {
                        if !self.handle_msg_from_ui(d, &mut peer, round).await {
                            break;
                        }
                        continue;
                    }
                    tokio::select! {
                        res = peer.next() => {
                            if !self.is_round_current() {
                                break;
                            }
                            if let Some(res) = res {
                                match res {
                                    Err(err) => {
                                        self.handler.on_establish_connection_error_for_round(
                                            self.round,
                                            err.to_string(),
                                        );
                                        break;
                                    }
                                    Ok(ref bytes) => {
                                        last_recv_time = Instant::now();
                                        if !received {
                                            received = true;
                                            self.handler.update_received(true);
                                        }
                                        self.data_count.fetch_add(bytes.len(), Ordering::Relaxed);
                                        if !self.handle_msg_from_peer(bytes, &mut peer).await {
                                            break
                                        }
                                    }
                                }
                            } else {
                                if self.handler.is_restarting_remote_device() {
                                    log::info!("Restart remote device");
                                    self.handler.msgbox_with_failure_for_round(
                                        self.round,
                                        "restarting",
                                        "Restarting remote device",
                                        "Connection in progress. Please wait.",
                                        "",
                                        "",
                                    );
                                } else {
                                    log::info!("Reset by the peer");
                                    self.handler.msgbox_with_failure_for_round(
                                        self.round,
                                        "error",
                                        "Connection Error",
                                        "Reset by the peer",
                                        "",
                                        "",
                                    );
                                }
                                break;
                            }
                        }
                        d = self.receiver.recv() => {
                            if let Some(d) = d {
                                if !self.handle_msg_from_ui(d, &mut peer, round).await {
                                    break;
                                }
                            }
                        }
                        _msg = rx_clip_client.recv() => {
                            if !self.is_round_current() {
                                break;
                            }
                            #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
                            self.handle_local_clipboard_msg(&mut peer, _msg).await;
                        }
                        _ = self.timer.tick() => {
                            if !self.is_round_current() {
                                break;
                            }
                            if last_recv_time.elapsed() >= SEC30 {
                                self.handler.msgbox_with_failure_for_round(
                                    self.round,
                                    "error",
                                    "Connection Error",
                                    "Timeout",
                                    "",
                                    client::failure::FAILURE_CONNECT_TIMEOUT,
                                );
                                break;
                            }
                            if !self.read_jobs.is_empty() {
                                if let Err(err) = fs::handle_read_jobs(&mut self.read_jobs, &mut peer).await {
                                    self.handler.msgbox_with_failure_for_round(
                                        self.round,
                                        "error",
                                        "Connection Error",
                                        &err.to_string(),
                                        "",
                                        "",
                                    );
                                    break;
                                }
                                self.update_jobs_status();
                            } else {
                                self.timer = crate::rustdesk_interval(time::interval_at(Instant::now() + SEC30, SEC30));
                            }
                        }
                        _ = status_timer.tick() => {
                            if !self.is_round_current() {
                                break;
                            }
                            if self.handler.is_restarting_remote_device()
                                && last_recv_time.elapsed() >= RESTART_REMOTE_DEVICE_NO_DATA_TIMEOUT
                            {
                                self.handler.msgbox_with_failure_for_round(
                                    self.round,
                                    "restarting-show",
                                    "Restarting remote device",
                                    "Connection in progress. Please wait.",
                                    "",
                                    "",
                                );
                                break;
                            }
                            let rx_progress = peer.rx_progress();
                            // `None` for transports that report none, and it never changes for a
                            // given one, so they are inert here.
                            let progressed = rx_progress != last_rx_progress;
                            last_rx_progress = rx_progress;
                            if peer.webrtc_disconnected() && !progressed {
                                webrtc_suspect_since.get_or_insert_with(Instant::now);
                            } else {
                                webrtc_suspect_since = None;
                            }
                            // Neither limit is a hard upper bound. A send is awaited inline in
                            // this loop, so one in progress delays this tick - bounded on WebRTC
                            // by the timeout the stream was built with, not bounded at all on
                            // KCP. The 30s watchdog above shares the loop and the same delay.
                            peer_gone = webrtc_suspect_since
                                .map_or(false, |since| since.elapsed() >= WEBRTC_SUSPECT_GRACE)
                                || kcp
                                    .as_ref()
                                    .and_then(|k| k.peer_silent_for())
                                    .map_or(false, |silent| silent >= KCP_PEER_SILENCE_LIMIT);
                            if peer_gone {
                                log::info!("Peer stopped answering, reconnecting");
                                if self.is_connected {
                                    #[cfg(feature = "flutter")]
                                    self.handler.msgbox_with_failure_for_round(
                                        self.round,
                                        "restarting-show",
                                        "Connecting...",
                                        "Connection in progress. Please wait.",
                                        "",
                                        "",
                                    );
                                    // Sciter knows no `restarting-show` and would show a dialog that
                                    // waits for a click, where the timeout this arrives ahead of is
                                    // retryable and reconnects on its own. Keep that message for it.
                                    #[cfg(not(feature = "flutter"))]
                                    self.handler.msgbox("error", "Connection Error", "Timeout", "");
                                } else {
                                    // Silence before login is a connection timeout, not a
                                    // post-login reconnect: the round-scoped failure lets the
                                    // caller abandon this candidate instead of redialing it.
                                    self.handler.msgbox_with_failure_for_round(
                                        self.round,
                                        "error",
                                        "Connection Error",
                                        "Timeout",
                                        "",
                                        client::failure::FAILURE_CONNECT_TIMEOUT,
                                    );
                                }
                                break;
                            }
                            let elapsed = fps_instant.elapsed().as_millis();
                            if elapsed < 1000 {
                                continue;
                            }
                            fps_instant = Instant::now();
                            let raw_bytes = self.data_count.swap(0, Ordering::Relaxed);
                            let speed = raw_bytes * 1000 / elapsed as usize;
                            let speed = format!("{:.2}Mbps", speed as f32 * 8.0 / 1_000_000.0);

                            let fps = self.video_threads.iter().map(|(k, v)| {
                                // Correcting the inaccuracy of status_timer
                                (k.clone(), (*v.frame_count.read().unwrap() as i32) * 1000 / elapsed as i32)
                            }).collect::<HashMap<usize, i32>>();
                            let mut recv_total = 0usize;
                            let mut drop_total = 0usize;
                            self.video_threads.iter().for_each(|(_, v)| {
                                *v.frame_count.write().unwrap() = 0;
                                recv_total += v.recv_frame_count.swap(0, Ordering::Relaxed);
                                drop_total += v.drop_frame_count.swap(0, Ordering::Relaxed);
                            });
                            let loss = if recv_total > 0 {
                                Some(format!(
                                    "{:.1}%",
                                    (drop_total as f32 * 100.0 / recv_total as f32).clamp(0.0, 100.0)
                                ))
                            } else {
                                None
                            };
                            self.fps_control(direct, fps.clone());
                            let chroma = self.chroma.read().unwrap().clone();
                            let chroma = match chroma {
                                Some(Chroma::I444) => "4:4:4",
                                Some(Chroma::I420) => "4:2:0",
                                None => "-",
                            };
                            let chroma = Some(chroma.to_string());
                            let codec_format = if self.video_format == CodecFormat::Unknown {
                                None
                            } else {
                                Some(self.video_format.clone())
                            };
                            self.handler.update_quality_status(QualityStatus {
                                speed: Some(speed),
                                rx_bytes: Some(raw_bytes as u64),
                                fps,
                                chroma,
                                codec_format,
                                loss,
                                round: Some(self.round),
                                ..Default::default()
                            });
                        }
                    }
                }
                log::debug!("Exit io_loop of id={}", self.handler.get_id());
                // Stop client audio server.
                if let Some(s) = self.stop_voice_call_sender.take() {
                    s.send(()).ok();
                }
                if !self.sent_close_reason && !self.stream_aborted {
                    let send_ui_close = {
                        let state = self.handler.connection_round_state.lock().unwrap();
                        self.established && state.is_round_gt(round)
                    };
                    if send_ui_close {
                        self.send_close_reason(&mut peer, "ui_data_close").await;
                    }
                }
                if kcp.is_some() && !self.stream_aborted {
                    // Attempted rather than skipped even here: if the loss was one-way the peer
                    // does get it, and drops its side instead of waiting out its own timeout.
                    if peer_gone {
                        peer.set_send_timeout(KCP_CLOSE_REASON_GONE_DEADLINE.as_millis() as u64);
                    }
                    // Send the close reason if it hasn't been sent yet, as KCP cannot detect the socket close event.
                    self.send_close_reason(&mut peer, "kcp").await;
                    // KCP does not send messages immediately, so wait to ensure the last message is sent.
                    // 1ms works in my test, but 30ms is more reliable.
                    tokio::time::sleep(KCP_CLOSE_REASON_FLUSH_DELAY).await;
                }
            }
            Err(err) => {
                if self.is_round_current() {
                    let reason = client::failure::classify_anyhow(&err);
                    self.handler.on_establish_connection_error_for_round_classified(
                        self.round,
                        err.to_string(),
                        reason,
                    );
                }
            }
        }
        self.finish_local_jobs_on_exit().await;
        let _ = self.sync_jobs_status_to_local().await;
        self.handle_disconnected(round);
    }

    /// Drains and closes the remaining write streams before announcing that
    /// every local job tracked by this round has stopped.
    async fn finish_local_jobs_on_exit(&mut self) {
        self.receiver.close();
        let pending_ui_data = std::mem::take(&mut self.pending_ui_data);
        for data in pending_ui_data {
            if let Data::SendFiles((id, ..)) = data {
                self.ack_exiting_job_ids(std::iter::once(id));
            }
        }
        for job in self.write_jobs.iter_mut() {
            if let Err(err) = job.close_write_stream().await {
                log::warn!(
                    "Failed to close write stream for job {} on exit: {}",
                    job.id(),
                    err
                );
            }
        }
        let mut ids: Vec<i32> = self
            .write_jobs
            .iter()
            .chain(self.read_jobs.iter())
            .map(|job| job.id())
            .collect();
        ids.extend(self.remove_jobs.keys().copied());
        while let Some(data) = self.receiver.recv().await {
            if let Data::SendFiles((id, ..)) = data {
                ids.push(id);
            }
        }
        self.ack_exiting_job_ids(ids);
        self.handler.ui_handler.finish_closing_event_streams();
    }

    /// Returns false after terminating a bounded job whose pending writes could
    /// not be drained, so partial files are never published as successful.
    async fn close_bounded_write_job_for_done(&mut self, id: i32, file_num: i32) -> bool {
        let Some(job) = fs::get_job(id, &mut self.write_jobs) else {
            return true;
        };
        if job.max_bytes.is_none() {
            return true;
        }
        let Err(err) = job.close_write_stream().await else {
            return true;
        };
        let error = err.to_string();
        log::warn!(
            "Failed to close bounded write job {} on Done: {}",
            id,
            error
        );
        let _ = self.terminate_write_job(id, file_num, error).await;
        false
    }

    fn handle_disconnected(&self, round: u32) {
        // set_disconnected_ok is used to check if new connection round is started.
        let _set_disconnected_ok = self
            .handler
            .connection_round_state
            .lock()
            .unwrap()
            .set_disconnected(round);

        #[cfg(not(target_os = "ios"))]
        if self.handler.is_default() && _set_disconnected_ok {
            Client::try_stop_clipboard();
        }

        #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
        if self.handler.is_default() && _set_disconnected_ok {
            // Linux client cleanup runs synchronously in try_stop_clipboard() before FUSE is
            // unmounted. Keep this async path for other file-clipboard platforms.
            crate::clipboard::try_empty_clipboard_files(ClipboardSide::Client, self.client_conn_id);
        }
    }

    #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
    async fn handle_local_clipboard_msg(
        &self,
        peer: &mut Stream,
        msg: Option<clipboard::ClipboardFile>,
    ) {
        match msg {
            Some(clip) => match clip {
                clipboard::ClipboardFile::NotifyCallback {
                    r#type,
                    title,
                    text,
                } => {
                    self.handler.msgbox(&r#type, &title, &text, "");
                }
                _ => {
                    let is_stopping_allowed = clip.is_stopping_allowed();
                    let server_file_transfer_enabled =
                        *self.handler.server_file_transfer_enabled.read().unwrap();
                    let file_transfer_enabled =
                        self.handler.lc.read().unwrap().enable_file_copy_paste.v;
                    let view_only = self.handler.lc.read().unwrap().view_only.v;
                    let stop = is_stopping_allowed
                        && (view_only
                            || !self.is_connected
                            || !(server_file_transfer_enabled && file_transfer_enabled));
                    log::debug!(
                        "Process clipboard message from system, view_only: {}, stop: {}, is_stopping_allowed: {}, server_file_transfer_enabled: {}, file_transfer_enabled: {}",
                        view_only, stop, is_stopping_allowed, server_file_transfer_enabled, file_transfer_enabled
                    );
                    if stop {
                        #[cfg(target_os = "windows")]
                        {
                            ContextSend::set_is_stopped();
                        }
                    } else {
                        #[cfg(target_os = "windows")]
                        if let Err(e) = ContextSend::make_sure_enabled() {
                            log::error!("failed to restart clipboard context: {}", e);
                            // to-do: Show msgbox with "Don't show again" option
                        };
                        log::debug!("Send system clipboard message to remote");
                        let msg = crate::clipboard_file::clip_2_msg(clip);
                        allow_err!(peer.send(&msg).await);
                    }
                }
            },
            None => {
                // unreachable!()
            }
        }
    }

    fn handle_job_status(&mut self, id: i32, file_num: i32, err: Option<String>) {
        if let Some(job) = self.remove_jobs.get_mut(&id) {
            if job.no_confirm {
                let file_num = (file_num + 1) as usize;
                if file_num < job.files.len() {
                    let path = format!("{}{}{}", job.path, job.sep, job.files[file_num].name);
                    self.sender
                        .send(Data::RemoveFile((id, path, file_num as i32, job.is_remote)))
                        .ok();
                    let elapsed = job.last_update_job_status.elapsed().as_millis() as i32;
                    if elapsed >= 1000 {
                        job.last_update_job_status = Instant::now();
                    } else {
                        return;
                    }
                } else {
                    self.remove_jobs.remove(&id);
                }
            }
        }
        if let Some(err) = err {
            self.handler.job_error(id, err, file_num);
        } else {
            self.handler.job_done(id, file_num);
        }
    }

    fn stop_voice_call(&mut self) {
        let voice_call_sender = std::mem::replace(&mut self.stop_voice_call_sender, None);
        if let Some(stopper) = voice_call_sender {
            let _ = stopper.send(());
        }
    }

    // Start a voice call recorder, records audio and send to remote
    fn start_voice_call(&mut self) -> Option<std::sync::mpsc::Sender<()>> {
        if self.handler.is_file_transfer()
            || self.handler.is_port_forward()
            || self.handler.is_terminal()
        {
            return None;
        }
        // iOS does not have this server.
        #[cfg(not(any(target_os = "ios")))]
        {
            // NOTE:
            // The client server and --server both use the same sound input device.
            // It's better to distinguish the server side and client side.
            // But it' not necessary for now, because it's not a common case.
            // And it is immediately known when the input device is changed.
            crate::audio_service::set_voice_call_input_device(get_default_sound_input(), false);
            // Create a channel to receive error or closed message
            let (tx, rx) = std::sync::mpsc::channel();
            let (tx_audio_data, mut rx_audio_data) =
                hbb_common::tokio::sync::mpsc::unbounded_channel();
            // Create a stand-alone inner, add subscribe to audio service
            let conn_id = CLIENT_SERVER.write().unwrap().get_new_id();
            let client_conn_inner = ConnInner::new(conn_id.clone(), Some(tx_audio_data), None);
            // now we subscribe
            CLIENT_SERVER.write().unwrap().subscribe(
                audio_service::NAME,
                client_conn_inner.clone(),
                true,
            );
            let tx_audio = self.sender.clone();
            std::thread::spawn(move || {
                loop {
                    // check if client is closed
                    match rx.try_recv() {
                        Ok(_) | Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                            log::debug!("Exit voice call audio service of client");
                            // unsubscribe
                            CLIENT_SERVER.write().unwrap().subscribe(
                                audio_service::NAME,
                                client_conn_inner,
                                false,
                            );
                            crate::audio_service::set_voice_call_input_device(None, true);
                            break;
                        }
                        _ => {}
                    }
                    match rx_audio_data.try_recv() {
                        Ok((_instant, msg)) => match &msg.union {
                            Some(message::Union::AudioFrame(frame)) => {
                                let mut msg = Message::new();
                                msg.set_audio_frame(frame.clone());
                                tx_audio.send(Data::Message(msg)).ok();
                            }
                            Some(message::Union::Misc(misc)) => {
                                let mut msg = Message::new();
                                msg.set_misc(misc.clone());
                                tx_audio.send(Data::Message(msg)).ok();
                            }
                            _ => {}
                        },
                        Err(err) => {
                            if err == TryRecvError::Empty {
                                // ignore
                            } else {
                                log::debug!("Failed to record local audio channel: {}", err);
                            }
                            // Both arms fall through with nothing else in this loop blocking, so
                            // without a pause the thread spun a core for the whole voice call.
                            std::thread::sleep(std::time::Duration::from_millis(1));
                        }
                    }
                }
            });
            return Some(tx);
        }
        #[cfg(target_os = "ios")]
        {
            None
        }
    }

    async fn send_close_reason(&mut self, peer: &mut Stream, reason: &str) {
        if self.sent_close_reason {
            return;
        }
        let mut misc = Misc::new();
        misc.set_close_reason(reason.to_owned());
        let mut msg = Message::new();
        msg.set_misc(misc);
        allow_err!(peer.send(&msg).await);
        self.sent_close_reason = true;
    }

    async fn handle_msg_from_ui(
        &mut self,
        data: Data,
        peer: &mut Stream,
        round: u32,
    ) -> bool {
        if !matches!(data, Data::Close) && !self.is_round_current() {
            if let Data::SendFiles((id, ..)) = data {
                self.ack_exiting_job_ids([id]);
            }
            return false;
        }
        match data {
            Data::Close => {
                let session_id = self.handler.lc.read().unwrap().session_id;
                let round_kind = if round <= 1 { "first" } else { "reconnect" };
                let thread_is_some = self.handler.thread.lock().unwrap().is_some();
                log::info!(
                    "Session {} round {} ({}) Data::Close from UI: peer={}, thread={}",
                    session_id,
                    round,
                    round_kind,
                    self.handler.get_id(),
                    thread_is_some
                );
                self.send_close_reason(peer, "ui_data_close").await;
                return false;
            }
            Data::Login((os_username, os_password, password, remember)) => {
                self.handler
                    .handle_login_from_ui(os_username, os_password, password, remember, peer)
                    .await;
            }
            #[cfg(all(target_os = "windows", not(feature = "flutter")))]
            Data::ToggleClipboardFile => {
                self.check_clipboard_file_context();
            }
            Data::Message(msg) => {
                match &msg.union {
                    Some(message::Union::Misc(misc)) => match misc.union {
                        Some(misc::Union::RefreshVideo(_)) => {
                            self.video_threads.iter().for_each(|(_, v)| {
                                *v.discard_queue.write().unwrap() = true;
                            });
                        }
                        Some(misc::Union::RefreshVideoDisplay(display)) => {
                            if let Some(v) = self.video_threads.get_mut(&(display as usize)) {
                                *v.discard_queue.write().unwrap() = true;
                            }
                        }
                        _ => {}
                    },
                    _ => {}
                }
                allow_err!(peer.send(&msg).await);
            }
            Data::SendFiles((
                id,
                r#type,
                path,
                to,
                file_num,
                include_hidden,
                is_remote,
                max_bytes,
            )) => {
                log::info!("send files, is remote {}", is_remote);
                let od = can_enable_overwrite_detection(self.handler.lc.read().unwrap().version);
                if is_remote {
                    log::debug!("New job {}, write to {} from remote {}", id, to, path);
                    let to = match r#type {
                        fs::JobType::Generic => fs::DataSource::FilePath(PathBuf::from(&to)),
                        fs::JobType::Printer => {
                            fs::DataSource::MemoryCursor(std::io::Cursor::new(Vec::new()))
                        }
                    };
                    let mut job = fs::TransferJob::new_write(
                        id,
                        r#type,
                        path.clone(),
                        to,
                        file_num,
                        include_hidden,
                        is_remote,
                        od,
                    );
                    job.max_bytes = max_bytes;
                    self.write_jobs.push(job);
                    allow_err!(
                        peer.send(&fs::new_send(id, r#type, path, file_num, include_hidden))
                            .await
                    );
                } else {
                    match fs::TransferJob::new_read(
                        id,
                        r#type,
                        to.clone(),
                        fs::DataSource::FilePath(PathBuf::from(&path)),
                        file_num,
                        include_hidden,
                        is_remote,
                        od,
                    ) {
                        Err(err) => {
                            self.handle_job_status(id, -1, Some(err.to_string()));
                        }
                        Ok(job) => {
                            log::debug!(
                                "New job {}, read {} to remote {}, {} files",
                                id,
                                path,
                                to,
                                job.files().len()
                            );
                            self.handler.update_folder_files_with_round(
                                self.round,
                                job.id(),
                                job.files(),
                                path,
                                !is_remote,
                                true,
                            );
                            #[cfg(not(windows))]
                            let files = job.files().clone();
                            #[cfg(windows)]
                            let mut files = job.files().clone();
                            #[cfg(windows)]
                            if self.handler.peer_platform() != "Windows" {
                                // peer is not windows, need transform \ to /
                                fs::transform_windows_path(&mut files);
                            }
                            let total_size = job.total_size();
                            self.read_jobs.push(job);
                            self.timer = crate::rustdesk_interval(time::interval(MILLI1));
                            allow_err!(
                                peer.send(&fs::new_receive(id, to, file_num, files, total_size))
                                    .await
                            );
                        }
                    }
                }
            }
            Data::AddJob((id, r#type, path, to, file_num, include_hidden, is_remote)) => {
                let od = can_enable_overwrite_detection(self.handler.lc.read().unwrap().version);
                if is_remote {
                    log::debug!(
                        "new write waiting job {}, write to {} from remote {}",
                        id,
                        to,
                        path
                    );
                    let mut job = fs::TransferJob::new_write(
                        id,
                        r#type,
                        path.clone(),
                        fs::DataSource::FilePath(PathBuf::from(&to)),
                        file_num,
                        include_hidden,
                        is_remote,
                        od,
                    );
                    job.is_last_job = true;
                    self.write_jobs.push(job);
                } else {
                    match fs::TransferJob::new_read(
                        id,
                        r#type,
                        to.clone(),
                        fs::DataSource::FilePath(PathBuf::from(&path)),
                        file_num,
                        include_hidden,
                        is_remote,
                        od,
                    ) {
                        Err(err) => {
                            self.handle_job_status(id, -1, Some(err.to_string()));
                        }
                        Ok(mut job) => {
                            log::debug!(
                                "new read waiting job {}, read {} to remote {}, {} files",
                                id,
                                path,
                                to,
                                job.files().len()
                            );
                            self.handler.update_folder_files_with_round(
                                self.round,
                                job.id(),
                                job.files(),
                                path,
                                !is_remote,
                                true,
                            );
                            job.is_last_job = true;
                            self.read_jobs.push(job);
                            self.timer = crate::rustdesk_interval(time::interval(MILLI1));
                        }
                    }
                }
            }
            Data::ResumeJob((id, is_remote)) => {
                if is_remote {
                    if let Some(job) = get_job(id, &mut self.write_jobs) {
                        job.is_last_job = false;
                        job.is_resume = true;
                        allow_err!(
                            peer.send(&fs::new_send(
                                id,
                                fs::JobType::Generic,
                                job.remote.clone(),
                                job.file_num,
                                job.show_hidden
                            ))
                            .await
                        );
                    }
                } else {
                    if let Some(job) = get_job(id, &mut self.read_jobs) {
                        match &job.data_source {
                            fs::DataSource::FilePath(_p) => {
                                job.is_last_job = false;
                                job.is_resume = true;
                                job.set_finished_size_on_resume();
                                #[cfg(not(windows))]
                                let files = job.files().clone();
                                #[cfg(windows)]
                                let mut files = job.files().clone();
                                #[cfg(windows)]
                                if self.handler.peer_platform() != "Windows" {
                                    // peer is not windows, need transform \ to /
                                    fs::transform_windows_path(&mut files);
                                }
                                allow_err!(
                                    peer.send(&fs::new_receive(
                                        id,
                                        job.remote.clone(),
                                        job.file_num,
                                        files,
                                        job.total_size(),
                                    ))
                                    .await
                                );
                            }
                            fs::DataSource::MemoryCursor(_) => {
                                // unreachable!()
                                log::error!("Resume job with memory cursor");
                            }
                        }
                    }
                }
            }
            Data::SetNoConfirm(id) => {
                if let Some(job) = self.remove_jobs.get_mut(&id) {
                    job.no_confirm = true;
                }
            }
            Data::ConfirmDeleteFiles((id, file_num)) => {
                if let Some(job) = self.remove_jobs.get_mut(&id) {
                    let i = file_num as usize;
                    if i < job.files.len() {
                        self.handler.ui_handler.confirm_delete_files(
                            id,
                            file_num,
                            job.files[i].name.clone(),
                        );
                    }
                }
            }
            Data::SetConfirmOverrideFile((id, file_num, need_override, remember, is_upload)) => {
                if is_upload {
                    if let Some(job) = fs::get_job(id, &mut self.read_jobs) {
                        if remember {
                            job.set_overwrite_strategy(Some(need_override));
                        }
                        job.confirm(&FileTransferSendConfirmRequest {
                            id,
                            file_num,
                            union: if need_override {
                                Some(file_transfer_send_confirm_request::Union::OffsetBlk(0))
                            } else {
                                Some(file_transfer_send_confirm_request::Union::Skip(true))
                            },
                            ..Default::default()
                        })
                        .await;
                    }
                } else {
                    if let Some(job) = fs::get_job(id, &mut self.write_jobs) {
                        if remember {
                            job.set_overwrite_strategy(Some(need_override));
                        }
                        let mut msg = Message::new();
                        let mut file_action = FileAction::new();
                        let req = FileTransferSendConfirmRequest {
                            id,
                            file_num,
                            union: if need_override {
                                Some(file_transfer_send_confirm_request::Union::OffsetBlk(0))
                            } else {
                                Some(file_transfer_send_confirm_request::Union::Skip(true))
                            },
                            ..Default::default()
                        };
                        job.confirm(&req).await;
                        file_action.set_send_confirm(req);
                        msg.set_file_action(file_action);
                        allow_err!(peer.send(&msg).await);
                    }
                }
            }
            Data::RemoveDirAll((id, path, is_remote, include_hidden)) => {
                let sep = self.handler.get_path_sep(is_remote);
                if is_remote {
                    let mut msg_out = Message::new();
                    let mut file_action = FileAction::new();
                    file_action.set_all_files(ReadAllFiles {
                        id,
                        path: path.clone(),
                        include_hidden,
                        ..Default::default()
                    });
                    msg_out.set_file_action(file_action);
                    allow_err!(peer.send(&msg_out).await);
                    self.remove_jobs
                        .insert(id, RemoveJob::new(Vec::new(), path, sep, is_remote));
                } else {
                    match fs::get_recursive_files(&path, include_hidden) {
                        Ok(entries) => {
                            self.handler.update_folder_files_with_round(
                                self.round,
                                id,
                                &entries,
                                path.clone(),
                                !is_remote,
                                false,
                            );
                            self.remove_jobs
                                .insert(id, RemoveJob::new(entries, path, sep, is_remote));
                        }
                        Err(err) => {
                            self.handle_job_status(id, -1, Some(err.to_string()));
                        }
                    }
                }
            }
            Data::CancelJob(id) => {
                let cancel_sent = self.cancel_transfer_job(id, peer).await;
                self.handler.job_cancel_ack(id, self.round);
                if !cancel_sent {
                    return false;
                }
            }
            Data::RemoveDir((id, path)) => {
                let mut msg_out = Message::new();
                let mut file_action = FileAction::new();
                file_action.set_remove_dir(FileRemoveDir {
                    id,
                    path,
                    recursive: true,
                    ..Default::default()
                });
                msg_out.set_file_action(file_action);
                allow_err!(peer.send(&msg_out).await);
            }
            Data::RemoveFile((id, path, file_num, is_remote)) => {
                if is_remote {
                    let mut msg_out = Message::new();
                    let mut file_action = FileAction::new();
                    file_action.set_remove_file(FileRemoveFile {
                        id,
                        path,
                        file_num,
                        ..Default::default()
                    });
                    msg_out.set_file_action(file_action);
                    allow_err!(peer.send(&msg_out).await);
                } else {
                    match fs::remove_file(&path) {
                        Err(err) => {
                            self.handle_job_status(id, file_num, Some(err.to_string()));
                        }
                        Ok(()) => {
                            self.handle_job_status(id, file_num, None);
                        }
                    }
                }
            }
            Data::CreateDir((id, path, is_remote)) => {
                if is_remote {
                    let mut msg_out = Message::new();
                    let mut file_action = FileAction::new();
                    file_action.set_create(FileDirCreate {
                        id,
                        path,
                        ..Default::default()
                    });
                    msg_out.set_file_action(file_action);
                    allow_err!(peer.send(&msg_out).await);
                } else {
                    match fs::create_dir(&path) {
                        Err(err) => {
                            self.handle_job_status(id, -1, Some(err.to_string()));
                        }
                        Ok(()) => {
                            self.handle_job_status(id, -1, None);
                        }
                    }
                }
            }
            Data::RenameFile((id, path, new_name, is_remote)) => {
                if is_remote {
                    let mut msg_out = Message::new();
                    let mut file_action = FileAction::new();
                    file_action.set_rename(FileRename {
                        id,
                        path,
                        new_name,
                        ..Default::default()
                    });
                    msg_out.set_file_action(file_action);
                    allow_err!(peer.send(&msg_out).await);
                } else {
                    let err = fs::rename_file(&path, &new_name)
                        .err()
                        .map(|e| e.to_string());
                    self.handle_job_status(id, -1, err);
                }
            }
            Data::RecordScreen(start) => {
                self.handler.lc.write().unwrap().record_state = start;
                self.update_record_state();
            }
            Data::ElevateDirect => {
                let mut request = ElevationRequest::new();
                request.set_direct(true);
                let mut misc = Misc::new();
                misc.set_elevation_request(request);
                let mut msg = Message::new();
                msg.set_misc(misc);
                allow_err!(peer.send(&msg).await);
                self.elevation_requested = true;
            }
            Data::ElevateWithLogon(username, password) => {
                let mut request = ElevationRequest::new();
                request.set_logon(ElevationRequestWithLogon {
                    username,
                    password,
                    ..Default::default()
                });
                let mut misc = Misc::new();
                misc.set_elevation_request(request);
                let mut msg = Message::new();
                msg.set_misc(misc);
                allow_err!(peer.send(&msg).await);
                self.elevation_requested = true;
            }
            Data::NewVoiceCall => {
                let msg = new_voice_call_request(true);
                // Save the voice call request timestamp for the further validation.
                self.voice_call_request_timestamp = Some(
                    NonZeroI64::new(msg.voice_call_request().req_timestamp)
                        .unwrap_or(NonZeroI64::new(get_time()).unwrap()),
                );
                allow_err!(peer.send(&msg).await);
                self.handler.on_voice_call_waiting();
            }
            Data::CloseVoiceCall => {
                self.stop_voice_call();
                let msg = new_voice_call_request(false);
                self.handler
                    .on_voice_call_closed("Closed manually by the peer");
                allow_err!(peer.send(&msg).await);
            }
            Data::ResetDecoder(display) => match display {
                Some(display) => {
                    if let Some(v) = self.video_threads.get_mut(&display) {
                        v.video_sender.send(MediaData::Reset).ok();
                    }
                }
                None => {
                    for (_, v) in self.video_threads.iter_mut() {
                        v.video_sender.send(MediaData::Reset).ok();
                    }
                }
            },
            Data::ResetAudio => {
                self.audio_sender.send(MediaData::ResetAudio).ok();
            }
            Data::TakeScreenshot((display, sid)) => {
                let mut msg = Message::new();
                msg.set_screenshot_request(ScreenshotRequest {
                    display,
                    sid,
                    ..Default::default()
                });
                allow_err!(peer.send(&msg).await);
            }
            #[cfg(target_os = "ios")]
            Data::SyncRemoteDisplayScale(force) => {
                self.maybe_send_remote_display_scale(peer, force).await;
            }
            _ => {}
        }
        true
    }

    #[inline]
    fn update_job_status(
        job: &fs::TransferJob,
        elapsed: i32,
        last_update_jobs_status: &mut (Instant, HashMap<i32, u64>),
        handler: &Session<T>,
    ) {
        if elapsed <= 0 {
            return;
        }
        let transferred = job.transferred();
        let last_transferred = {
            if let Some(v) = last_update_jobs_status.1.get(&job.id()) {
                v.to_owned()
            } else {
                0
            }
        };
        last_update_jobs_status.1.insert(job.id(), transferred);
        let speed = (transferred - last_transferred) as f64 / (elapsed as f64 / 1000.);
        let file_num = job.file_num() - 1;
        handler.job_progress(job.id(), file_num, speed, job.finished_size() as f64);
    }

    fn update_jobs_status(&mut self) {
        let elapsed = self.last_update_jobs_status.0.elapsed().as_millis() as i32;
        if elapsed >= 1000 {
            for job in self.read_jobs.iter() {
                Self::update_job_status(
                    job,
                    elapsed,
                    &mut self.last_update_jobs_status,
                    &self.handler,
                );
            }
            for job in self.write_jobs.iter() {
                Self::update_job_status(
                    job,
                    elapsed,
                    &mut self.last_update_jobs_status,
                    &mut self.handler,
                );
            }
            self.last_update_jobs_status.0 = Instant::now();
        }
    }

    async fn cancel_transfer_job(&mut self, id: i32, peer: &mut Stream) -> bool {
        if let Some(mut job) = fs::remove_job(id, &mut self.write_jobs) {
            if let Err(err) = job.close_write_stream().await {
                log::warn!(
                    "Failed to close write stream for cancelled job {}: {}",
                    id,
                    err
                );
            }
            job.remove_download_file();
        }
        let _ = fs::remove_job(id, &mut self.read_jobs);
        self.remove_jobs.remove(&id);
        let sent = Self::send_cancel_job(peer, id).await;
        if !sent {
            self.stream_aborted = true;
        }
        sent
    }

    /// Returns false when the send was cancelled by the timeout; the transport
    /// stream is then in an unknown state and the caller must exit the I/O loop.
    async fn send_cancel_job(peer: &mut Stream, id: i32) -> bool {
        let mut msg_out = Message::new();
        let mut file_action = FileAction::new();
        file_action.set_cancel(FileTransferCancel {
            id,
            ..Default::default()
        });
        msg_out.set_file_action(file_action);
        match time::timeout(CANCEL_SEND_TIMEOUT, peer.send(&msg_out)).await {
            Ok(Ok(())) => true,
            Ok(Err(err)) => {
                log::warn!("Failed to send cancel for job {}: {}", id, err);
                true
            }
            Err(_) => {
                log::warn!(
                    "Timed out sending cancel for job {}; closing connection",
                    id
                );
                false
            }
        }
    }

    /// Drops a job whose stream can no longer be trusted, removes its partial
    /// download, blocks late Done/Error events and reports the error once.
    async fn terminate_write_job(&mut self, id: i32, file_num: i32, error: String) -> bool {
        if let Some(mut job) = fs::remove_job(id, &mut self.write_jobs) {
            if let Err(err) = job.close_write_stream().await {
                log::warn!(
                    "Failed to close write stream for terminated job {}: {}",
                    id,
                    err
                );
            }
            job.remove_download_file();
        }
        let _ = fs::remove_job(id, &mut self.read_jobs);
        self.remove_jobs.remove(&id);
        if self.terminated_jobs.insert(id) {
            self.handler.job_error(id, error, file_num);
            true
        } else {
            false
        }
    }

    async fn handle_file_transfer_terminated(
        &mut self,
        id: i32,
        file_num: i32,
        error: String,
        peer: &mut Stream,
    ) -> bool {
        let _ = self.terminate_write_job(id, file_num, error).await;
        let sent = Self::send_cancel_job(peer, id).await;
        if !sent {
            self.stream_aborted = true;
        }
        sent
    }

    pub async fn sync_jobs_status_to_local(&mut self) -> bool {
        if !self.is_connected {
            return false;
        }
        let mut transfer_metas = TransferSerde::default();
        for job in self.read_jobs.iter() {
            let json_str = serde_json::to_string(&job.gen_meta()).unwrap_or_default();
            transfer_metas.read_jobs.push(json_str);
        }
        for job in self.write_jobs.iter() {
            let json_str = serde_json::to_string(&job.gen_meta()).unwrap_or_default();
            transfer_metas.write_jobs.push(json_str);
        }
        log::info!("meta: {:?}", transfer_metas);
        let _connection_round_state = self.handler.connection_round_state.lock().unwrap();
        if self
            .handler
            .last_transfer_snapshot_round
            .load(Ordering::SeqCst)
            > self.round
        {
            return false;
        }
        let mut lc = self.handler.lc.write().unwrap();
        let saved = lc.save_transfer(transfer_metas);
        self.handler
            .last_transfer_snapshot_round
            .store(self.round, Ordering::SeqCst);
        saved
    }

    async fn send_toggle_virtual_display_msg(&self, peer: &mut Stream) {
        if self.handler.is_view_camera() {
            return;
        }
        if !self.peer_info.is_support_virtual_display() {
            return;
        }
        let lc = self.handler.lc.read().unwrap();
        let displays = lc.get_option("virtual-display");
        for d in displays.split(',') {
            if let Ok(index) = d.parse::<i32>() {
                let mut misc = Misc::new();
                misc.set_toggle_virtual_display(ToggleVirtualDisplay {
                    display: index,
                    on: true,
                    ..Default::default()
                });
                let mut msg_out = Message::new();
                msg_out.set_misc(misc);
                allow_err!(peer.send(&msg_out).await);
            }
        }
    }

    async fn send_toggle_privacy_mode_msg(&self, peer: &mut Stream) {
        if self.handler.is_view_camera() {
            return;
        }
        let lc = self.handler.lc.read().unwrap();
        if lc.version >= hbb_common::get_version_number("1.2.4")
            && lc.get_toggle_option("privacy-mode")
        {
            let impl_key = lc.get_option("privacy-mode-impl-key");
            if impl_key == crate::privacy_mode::PRIVACY_MODE_IMPL_WIN_VIRTUAL_DISPLAY
                && !self.peer_info.is_support_virtual_display()
            {
                return;
            }
            let mut misc = Misc::new();
            misc.set_toggle_privacy_mode(TogglePrivacyMode {
                impl_key,
                on: true,
                ..Default::default()
            });
            let mut msg_out = Message::new();
            msg_out.set_misc(misc);
            allow_err!(peer.send(&msg_out).await);
        }
    }

    fn contains_key_frame(vf: &VideoFrame) -> bool {
        use video_frame::Union::*;
        match &vf.union {
            Some(vf) => match vf {
                Vp8s(f) | Vp9s(f) | Av1s(f) | H264s(f) | H265s(f) => f.frames.iter().any(|e| e.key),
                _ => false,
            },
            None => false,
        }
    }

    // Currently, this function only considers decoding speed and queue length, not network delay.
    // The controlled end can consider auto fps as the maximum decoding fps.
    #[inline]
    fn fps_control(&mut self, direct: bool, real_fps_map: HashMap<usize, i32>) {
        self.video_threads.iter_mut().for_each(|(k, v)| {
            let real_fps = real_fps_map.get(k).cloned().unwrap_or_default();
            if real_fps == 0 {
                v.fps_control.inactive_counter += 1;
            } else {
                v.fps_control.inactive_counter = 0;
            }
        });
        let custom_fps = self.handler.lc.read().unwrap().get_effective_custom_fps();
        let mut custom_fps = custom_fps.unwrap_or(30);
        if custom_fps < 5 || custom_fps > 120 {
            custom_fps = 30;
        }
        let candidate_limit = custom_fps;
        let inactive_threshold = 15;
        let max_queue_len = self
            .video_threads
            .iter()
            .map(|v| v.1.video_queue.read().unwrap().len())
            .max()
            .unwrap_or_default();
        let min_decode_fps = self
            .video_threads
            .iter()
            .filter(|v| v.1.fps_control.inactive_counter < inactive_threshold)
            .map(|v| *v.1.decode_fps.read().unwrap())
            .min()
            .flatten();
        let Some(min_decode_fps) = min_decode_fps else {
            return;
        };
        let mut limited_fps = if direct {
            min_decode_fps * 9 / 10 // 30 got 27
        } else {
            min_decode_fps * 4 / 5 // 30 got 24
        };
        if limited_fps > custom_fps {
            limited_fps = custom_fps;
        }
        let last_auto_fps = self.handler.lc.read().unwrap().last_auto_fps.clone();
        let displays = self.video_threads.keys().cloned().collect::<Vec<_>>();
        let mut fps_trending = |display: usize| {
            let thread = self.video_threads.get_mut(&display)?;
            let ctl = &mut thread.fps_control;
            let len = thread.video_queue.read().unwrap().len();
            let decode_fps = thread.decode_fps.read().unwrap().clone()?;
            let last_auto_fps = last_auto_fps.clone().unwrap_or(custom_fps as _);
            if ctl.inactive_counter > inactive_threshold {
                return None;
            }
            if len > 1 && last_auto_fps > limited_fps || len > std::cmp::max(1, decode_fps / 2) {
                ctl.idle_counter = 0;
                return Some(false);
            }
            if len <= 1 {
                ctl.idle_counter += 1;
                if ctl.idle_counter > 3 && last_auto_fps + 3 <= limited_fps {
                    return Some(true);
                }
            }
            if len > 1 {
                ctl.idle_counter = 0;
            }
            None
        };
        let trendings: Vec<_> = displays.iter().map(|k| fps_trending(*k)).collect();
        let should_decrease = trendings.iter().any(|v| *v == Some(false));
        let should_increase = !should_decrease && trendings.iter().any(|v| *v == Some(true));
        if last_auto_fps.is_none() || should_decrease || should_increase {
            // limited_fps to ensure decoding is faster than encoding
            let mut auto_fps = limited_fps;
            if should_decrease && limited_fps < max_queue_len {
                auto_fps = limited_fps / 2;
            }
            if auto_fps < 1 {
                auto_fps = 1;
            }
            // Re-check the effective upper limit and enqueue under the same lc
            // lock used by manual quality/FPS updates so stale values cannot
            // overtake newer ones.
            let connection_round_state = self.handler.connection_round_state.lock().unwrap();
            if connection_round_state.is_round_gt(self.round) {
                log::info!(
                    "Drop stale auto fps candidate {}: round {} is no longer current",
                    auto_fps,
                    self.round
                );
            } else {
                let mut lc = self.handler.lc.write().unwrap();
                let effective_limit = lc.get_effective_custom_fps().unwrap_or(30);
                let effective_limit = if (5..=120).contains(&effective_limit) {
                    effective_limit
                } else {
                    30
                };
                if effective_limit != candidate_limit {
                    log::info!(
                        "Drop stale auto fps candidate {}: limit changed from {} to {}",
                        auto_fps,
                        candidate_limit,
                        effective_limit
                    );
                } else {
                    if auto_fps > effective_limit {
                        auto_fps = effective_limit;
                    }
                    if auto_fps < 1 {
                        auto_fps = 1;
                    }
                    if Some(auto_fps) != lc.last_auto_fps {
                        let mut misc = Misc::new();
                        misc.set_option(OptionMessage {
                            custom_fps: auto_fps as _,
                            ..Default::default()
                        });
                        let mut msg = Message::new();
                        msg.set_misc(misc);
                        if self.sender.send(Data::Message(msg)).is_ok() {
                            log::info!("Set fps to {}", auto_fps);
                            lc.last_auto_fps = Some(auto_fps);
                        }
                    }
                }
            }
        }
        // send refresh
        let round = self.round;
        for (display, thread) in self.video_threads.iter_mut() {
            let ctl = &mut thread.fps_control;
            let video_queue = thread.video_queue.read().unwrap();
            let tolerable = std::cmp::min(min_decode_fps, video_queue.capacity() / 2);
            if ctl.refresh_times < 20 // enough
                    && (video_queue.len() > tolerable
                            && (ctl.refresh_times == 0 || ctl.last_refresh_instant.map(|t|t.elapsed().as_secs() > 10).unwrap_or(false)))
            {
                // Refresh causes client set_display, left frames cause flickering.
                drop(video_queue);
                self.handler.refresh_video(*display as _);
                log::info!("Refresh display {} to reduce delay", display);
                ctl.refresh_times += 1;
                ctl.last_refresh_instant = Some(Instant::now());
                if let Some(d) = thread.diag.as_mut() {
                    d.refresh_requests += 1;
                    d.roll_if_due(*display, round);
                }
            }
        }
    }

    fn check_view_camera_support(&self, peer_version: &str, peer_platform: &str) -> bool {
        if self.peer_info.support_view_camera {
            return true;
        }
        if hbb_common::get_version_number(&peer_version) < hbb_common::get_version_number("1.3.9")
            && (peer_platform == "Windows" || peer_platform == "Linux")
        {
            self.handler.msgbox(
                "error",
                "Download new version",
                "upgrade_remote_rustdesk_client_to_{1.3.9}_tip",
                "",
            );
        } else {
            self.handler.on_error("view_camera_unsupported_tip");
        }
        return false;
    }

    fn check_terminal_support(&self, peer_version: &str) -> bool {
        if self.peer_info.support_terminal {
            return true;
        }
        if hbb_common::get_version_number(&peer_version) < hbb_common::get_version_number("1.4.1") {
            self.handler.msgbox(
                "error",
                "Remote terminal not supported",
                "Remote terminal is not supported by the remote side. Please upgrade to version 1.4.1 or higher.",
                "",
            );
        } else {
            self.handler
                .on_error("Remote terminal is not supported by the remote side");
        }
        return false;
    }

    async fn handle_msg_from_peer(&mut self, data: &[u8], peer: &mut Stream) -> bool {
        if !self.is_round_current() {
            return false;
        }
        if let Ok(msg_in) = Message::parse_from_bytes(&data) {
            match msg_in.union {
                Some(message::Union::VideoFrame(vf)) => {
                    if !self.first_frame {
                        self.first_frame = true;
                        self.handler.close_success();
                        self.handler.adapt_size();
                        self.send_toggle_virtual_display_msg(peer).await;
                        self.send_toggle_privacy_mode_msg(peer).await;
                    }
                    self.video_format = CodecFormat::from(&vf);

                    let display = vf.display as usize;
                    if !self.video_threads.contains_key(&display) {
                        self.new_video_thread(display);
                    }
                    let Some(thread) = self.video_threads.get_mut(&display) else {
                        return true;
                    };
                    thread.recv_frame_count.fetch_add(1, Ordering::Relaxed);
                    if let Some(d) = thread.diag.as_mut() {
                        d.recv_pkts += 1;
                    }
                    if Self::contains_key_frame(&vf) {
                        thread
                            .video_sender
                            .send(MediaData::VideoFrame(Box::new(vf)))
                            .ok();
                        if let Some(d) = thread.diag.as_mut() {
                            d.roll_if_due(display, self.round);
                        }
                    } else {
                        let video_queue = thread.video_queue.read().unwrap();
                        if video_queue.force_push(vf).is_some() {
                            thread.drop_frame_count.fetch_add(1, Ordering::Relaxed);
                            if let Some(d) = thread.diag.as_mut() {
                                d.queue_hwm = d.queue_hwm.max(video_queue.len());
                                d.overwrite_drops += 1;
                            }
                            drop(video_queue);
                            self.handler.refresh_video(display as _);
                            if let Some(d) = thread.diag.as_mut() {
                                d.refresh_requests += 1;
                                d.roll_if_due(display, self.round);
                            }
                        } else {
                            if let Some(d) = thread.diag.as_mut() {
                                d.queue_hwm = d.queue_hwm.max(video_queue.len());
                            }
                            thread.video_sender.send(MediaData::VideoQueue).ok();
                            drop(video_queue);
                            if let Some(d) = thread.diag.as_mut() {
                                d.roll_if_due(display, self.round);
                            }
                        }
                    }
                }
                Some(message::Union::Hash(hash)) => {
                    if !self
                        .handler
                        .handle_hash(&self.handler.password.clone(), hash, peer)
                        .await
                        || !self.is_round_current()
                    {
                        return false;
                    }
                }
                Some(message::Union::LoginResponse(lr)) => match lr.union {
                    Some(login_response::Union::Error(err)) => {
                        if err == client::REQUIRE_2FA {
                            self.handler.lc.write().unwrap().enable_trusted_devices =
                                lr.enable_trusted_devices;
                        }
                        if !self
                            .handler
                            .handle_login_error_for_round(&err, self.round)
                        {
                            return false;
                        }
                    }
                    Some(login_response::Union::PeerInfo(pi)) => {
                        let peer_version = pi.version.clone();
                        let peer_platform = pi.platform.clone();
                        self.set_peer_info(&pi);
                        if self.handler.is_view_camera() {
                            if !self.check_view_camera_support(&peer_version, &peer_platform) {
                                self.handler.lc.write().unwrap().handle_peer_info(&pi);
                                return false;
                            }
                        }
                        if self.handler.is_terminal() {
                            if !self.check_terminal_support(&peer_version) {
                                self.handler.lc.write().unwrap().handle_peer_info(&pi);
                                return false;
                            }
                        }
                        #[cfg(target_os = "ios")]
                        let has_displays = !pi.displays.is_empty();
                        #[cfg(target_os = "ios")]
                        if self.handler.is_default() && has_displays {
                            if !self.peer_info.remote_display_scale_presets.is_empty() {
                                let kb_enabled =
                                    *self.handler.server_keyboard_enabled.read().unwrap();
                                self.handler.set_permission_with_round(
                                    self.round,
                                    "keyboard",
                                    kb_enabled,
                                );
                            }
                        }
                        self.handler.handle_peer_info_for_round(self.round, pi);
                        #[cfg(target_os = "ios")]
                        if self.handler.is_default() && has_displays {
                            self.peer_info_received = true;
                            self.sender.send(Data::SyncRemoteDisplayScale(false)).ok();
                        }
                        #[cfg(all(target_os = "windows", not(feature = "flutter")))]
                        self.check_clipboard_file_context();
                        if self.handler.is_default() {
                            #[cfg(feature = "flutter")]
                            #[cfg(not(target_os = "ios"))]
                            let rx = Client::try_start_clipboard(None);
                            #[cfg(not(feature = "flutter"))]
                            #[cfg(not(any(target_os = "android", target_os = "ios")))]
                            let rx = Client::try_start_clipboard(Some(
                                crate::client::ClientClipboardContext {
                                    cfg: self.handler.get_permission_config(),
                                    tx: self.sender.clone(),
                                    #[cfg(feature = "unix-file-copy-paste")]
                                    is_file_supported: crate::is_support_file_copy_paste(
                                        &peer_version,
                                    ),
                                },
                            ));
                            // To make sure current text clipboard data is updated.
                            #[cfg(not(target_os = "ios"))]
                            if let Some(mut rx) = rx {
                                timeout(CLIPBOARD_INTERVAL, rx.recv()).await.ok();
                            }

                            #[cfg(not(any(target_os = "android", target_os = "ios")))]
                            if self.handler.lc.read().unwrap().sync_init_clipboard.v {
                                if let Some(msg_out) = crate::clipboard::get_current_clipboard_msg(
                                    &peer_version,
                                    &peer_platform,
                                    crate::clipboard::ClipboardSide::Client,
                                ) {
                                    let sender = self.sender.clone();
                                    let permission_config = self.handler.get_permission_config();
                                    tokio::spawn(async move {
                                        if permission_config.is_text_clipboard_required() {
                                            sender.send(Data::Message(msg_out)).ok();
                                        }
                                    });
                                }
                            }
                            // to-do: Android, is `sync_init_clipboard` really needed?
                            // https://github.com/rustdesk/rustdesk/discussions/9010

                            #[cfg(feature = "flutter")]
                            #[cfg(not(target_os = "ios"))]
                            crate::flutter::update_text_clipboard_required();

                            #[cfg(all(feature = "flutter", feature = "unix-file-copy-paste"))]
                            crate::flutter::update_file_clipboard_required();
                        }

                        if self.handler.is_file_transfer() {
                            self.handler.load_last_jobs();
                        }

                        self.is_connected = true;
                    }
                    _ => {}
                },
                Some(message::Union::CursorData(cd)) => {
                    self.handler.set_cursor_data(cd);
                }
                Some(message::Union::CursorId(id)) => {
                    self.handler.set_cursor_id(id.to_string());
                }
                Some(message::Union::CursorPosition(cp)) => {
                    self.handler.set_cursor_position(cp);
                }
                Some(message::Union::Clipboard(cb)) => {
                    let clipboard_allowed = {
                        let lc = self.handler.lc.read().unwrap();
                        !lc.disable_clipboard.v && !lc.view_only.v
                    };
                    if clipboard_allowed {
                        #[cfg(all(
                            feature = "flutter",
                            not(any(target_os = "android", target_os = "ios"))
                        ))]
                        if self.handler.is_text_clipboard_required()
                            && crate::clipboard::is_sync_clipboard_between_sessions_enabled()
                        {
                            let mut msg = Message::new();
                            msg.set_clipboard(cb.clone());
                            let session_id = self.handler.lc.read().unwrap().session_id;
                            crate::flutter::send_clipboard_msg_to_other_sessions(msg, session_id);
                        }
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        update_clipboard(vec![cb], ClipboardSide::Client);
                        #[cfg(target_os = "ios")]
                        {
                            let content = if cb.compress {
                                hbb_common::compress::decompress(&cb.content)
                            } else {
                                cb.content.into()
                            };
                            if let Ok(content) = String::from_utf8(content) {
                                self.handler.clipboard(content);
                            }
                        }
                        #[cfg(target_os = "android")]
                        crate::clipboard::handle_msg_clipboard(cb);
                    }
                }
                Some(message::Union::MultiClipboards(_mcb)) => {
                    let clipboard_allowed = {
                        let lc = self.handler.lc.read().unwrap();
                        !lc.disable_clipboard.v && !lc.view_only.v
                    };
                    if clipboard_allowed {
                        #[cfg(all(
                            feature = "flutter",
                            not(any(target_os = "android", target_os = "ios"))
                        ))]
                        if self.handler.is_text_clipboard_required()
                            && crate::clipboard::is_sync_clipboard_between_sessions_enabled()
                        {
                            let mut msg = Message::new();
                            msg.set_multi_clipboards(_mcb.clone());
                            let session_id = self.handler.lc.read().unwrap().session_id;
                            crate::flutter::send_clipboard_msg_to_other_sessions(msg, session_id);
                        }
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        update_clipboard(_mcb.clipboards, ClipboardSide::Client);
                        #[cfg(target_os = "ios")]
                        {
                            if let Some(cb) = _mcb
                                .clipboards
                                .iter()
                                .find(|c| c.format.enum_value() == Ok(ClipboardFormat::Text))
                            {
                                let content = if cb.compress {
                                    hbb_common::compress::decompress(&cb.content)
                                } else {
                                    cb.content.to_vec()
                                };
                                if let Ok(content) = String::from_utf8(content) {
                                    self.handler.clipboard(content);
                                }
                            }
                        }
                        #[cfg(target_os = "android")]
                        crate::clipboard::handle_msg_multi_clipboards(_mcb);
                    }
                }
                #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
                Some(message::Union::Cliprdr(clip)) => {
                    self.handle_cliprdr_msg(clip, peer).await;
                }
                Some(message::Union::FileResponse(fr)) => {
                    match fr.union {
                        Some(file_response::Union::EmptyDirs(res)) => {
                            self.handler.update_empty_dirs_with_round(self.round, res);
                        }
                        Some(file_response::Union::Dir(fd)) => {
                            if !self.is_round_current() {
                                return false;
                            }
                            #[cfg(windows)]
                            let entries = fd.entries.to_vec();
                            #[cfg(not(windows))]
                            let mut entries = fd.entries.to_vec();
                            #[cfg(not(windows))]
                            {
                                if self.handler.peer_platform() == "Windows" {
                                    fs::transform_windows_path(&mut entries);
                                }
                            }
                            // We cannot call cancel_transfer_job/handle_job_status while holding
                            // a mutable borrow from fs::get_job(&mut self.write_jobs), so defer
                            // the error handling until after the borrow scope ends.
                            let mut set_files_err = None;
                            if let Some(job) = fs::get_job(fd.id, &mut self.write_jobs) {
                                log::info!("job set_files: {:?}", entries);
                                if let Err(err) = job.set_files(entries) {
                                    set_files_err = Some(err.to_string());
                                } else {
                                    job.set_finished_size_on_resume();
                                    self.handler.update_folder_files_with_round(
                                        self.round,
                                        fd.id,
                                        job.files(),
                                        fd.path,
                                        false,
                                        false,
                                    );
                                }
                            } else if let Some(job) = self.remove_jobs.get_mut(&fd.id) {
                                // Intentionally keep raw entries here:
                                // - remote remove flow executes deletions on peer side;
                                // - local remove flow is populated from local get_recursive_files().
                                job.files = entries;
                                self.handler.update_folder_files_with_round(
                                    self.round,
                                    fd.id,
                                    &job.files,
                                    fd.path,
                                    false,
                                    false,
                                );
                            } else {
                                self.handler.update_folder_files_with_round(
                                    self.round,
                                    fd.id,
                                    &entries,
                                    fd.path,
                                    false,
                                    false,
                                );
                            }
                            if let Some(err) = set_files_err {
                                log::warn!(
                                    "Rejected unsafe file list from remote peer for job {}: {}",
                                    fd.id,
                                    err
                                );
                                let cancel_sent = self.cancel_transfer_job(fd.id, peer).await;
                                self.handle_job_status(fd.id, -1, Some(err));
                                if !cancel_sent {
                                    return false;
                                }
                            }
                        }
                        Some(file_response::Union::Digest(digest)) => {
                            if digest.is_upload {
                                if let Some(job) = fs::get_job(digest.id, &mut self.read_jobs) {
                                    if let Some(file) = job.files().get(digest.file_num as usize) {
                                        if let fs::DataSource::FilePath(p) = &job.data_source {
                                            let read_path =
                                                get_string(&fs::TransferJob::join(p, &file.name));
                                            let mut overwrite_strategy =
                                                job.default_overwrite_strategy();
                                            let mut offset = 0;
                                            if digest.is_identical && job.is_resume {
                                                if digest.transferred_size > 0 {
                                                    overwrite_strategy = Some(true);
                                                    offset = digest.transferred_size as _;
                                                }
                                            }
                                            if let Some(overwrite) = overwrite_strategy {
                                                let req = FileTransferSendConfirmRequest {
                                                    id: digest.id,
                                                    file_num: digest.file_num,
                                                    union: Some(if overwrite {
                                                        file_transfer_send_confirm_request::Union::OffsetBlk(offset)
                                                    } else {
                                                        file_transfer_send_confirm_request::Union::Skip(
                                                            true,
                                                        )
                                                    }),
                                                    ..Default::default()
                                                };
                                                job.confirm(&req).await;
                                                let msg = new_send_confirm(req);
                                                allow_err!(peer.send(&msg).await);
                                            } else {
                                                self.handler.override_file_confirm(
                                                    digest.id,
                                                    digest.file_num,
                                                    read_path,
                                                    true,
                                                    digest.is_identical,
                                                );
                                            }
                                        }
                                    }
                                }
                            } else {
                                if let Some(job) = fs::get_job(digest.id, &mut self.write_jobs) {
                                    if let Some(file) = job.files().get(digest.file_num as usize) {
                                        if let fs::DataSource::FilePath(p) = &job.data_source {
                                            let write_path =
                                                get_string(&fs::TransferJob::join(p, &file.name));
                                            job.set_digest(digest.file_size, digest.last_modified);
                                            let peer_ver = self.handler.lc.read().unwrap().version;
                                            let is_support_resume =
                                                crate::is_support_file_transfer_resume_num(
                                                    peer_ver,
                                                );
                                            match fs::is_write_need_confirmation(
                                                is_support_resume && job.is_resume,
                                                &write_path,
                                                &digest,
                                            ) {
                                                Ok(res) => match res {
                                                    DigestCheckResult::IsSame => {
                                                        let req = FileTransferSendConfirmRequest {
                                                            id: digest.id,
                                                            file_num: digest.file_num,
                                                            union: Some(file_transfer_send_confirm_request::Union::Skip(true)),
                                                            ..Default::default()
                                                        };
                                                        job.confirm(&req).await;
                                                        let msg = new_send_confirm(req);
                                                        allow_err!(peer.send(&msg).await);
                                                    }
                                                    DigestCheckResult::NeedConfirm(digest) => {
                                                        let mut overwrite_strategy =
                                                            job.default_overwrite_strategy();
                                                        let mut offset = 0;
                                                        if digest.is_identical
                                                            && job.is_resume
                                                            && digest.transferred_size > 0
                                                        {
                                                            overwrite_strategy = Some(true);
                                                            offset = digest.transferred_size as _;
                                                        }
                                                        if let Some(overwrite) = overwrite_strategy
                                                        {
                                                            let req =
                                                                FileTransferSendConfirmRequest {
                                                                    id: digest.id,
                                                                    file_num: digest.file_num,
                                                                    union: Some(if overwrite {
                                                                        file_transfer_send_confirm_request::Union::OffsetBlk(offset)
                                                                    } else {
                                                                        file_transfer_send_confirm_request::Union::Skip(true)
                                                                    }),
                                                                    ..Default::default()
                                                                };
                                                            job.confirm(&req).await;
                                                            let msg = new_send_confirm(req);
                                                            allow_err!(peer.send(&msg).await);
                                                        } else {
                                                            self.handler.override_file_confirm(
                                                                digest.id,
                                                                digest.file_num,
                                                                write_path,
                                                                false,
                                                                digest.is_identical,
                                                            );
                                                        }
                                                    }
                                                    DigestCheckResult::NoSuchFile => {
                                                        let req = FileTransferSendConfirmRequest {
                                                        id: digest.id,
                                                        file_num: digest.file_num,
                                                        union: Some(file_transfer_send_confirm_request::Union::OffsetBlk(0)),
                                                        ..Default::default()
                                                    };
                                                        job.confirm(&req).await;
                                                        let msg = new_send_confirm(req);
                                                        allow_err!(peer.send(&msg).await);
                                                    }
                                                },
                                                Err(err) => {
                                                    println!("error receiving digest: {}", err);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        Some(file_response::Union::Block(block)) => {
                            let id = block.id;
                            let file_num = block.file_num;
                            let mut terminal_error: Option<String> = None;
                            if let Some(job) = fs::get_job(id, &mut self.write_jobs) {
                                match job.write(block).await {
                                    Ok(()) => {
                                        if job.r#type == fs::JobType::Generic {
                                            self.update_jobs_status();
                                        }
                                    }
                                    Err(err) => {
                                        let message = err.to_string();
                                        if job.max_bytes.is_some()
                                            || message == "size_limit_exceeded"
                                        {
                                            terminal_error = Some(message);
                                        } else if job.r#type == fs::JobType::Generic {
                                            self.update_jobs_status();
                                        }
                                    }
                                }
                            }
                            if let Some(error) = terminal_error {
                                if !self
                                    .handle_file_transfer_terminated(id, file_num, error, peer)
                                    .await
                                {
                                    return false;
                                }
                            }
                        }
                        Some(file_response::Union::Done(d)) => {
                            if self.is_terminated_job(d.id) {
                                return true;
                            }
                            if !self
                                .close_bounded_write_job_for_done(d.id, d.file_num)
                                .await
                            {
                                return true;
                            }
                            let mut err: Option<String> = None;
                            let mut job_type = fs::JobType::Generic;
                            let mut printer_data = None;
                            if let Some(job) = fs::remove_job(d.id, &mut self.write_jobs) {
                                job.modify_time();
                                err = job.job_error();
                                job_type = job.r#type;
                                printer_data = match job.get_buf_data().await {
                                    Ok(d) => d,
                                    Err(e) => {
                                        log::error!("Failed to get the printer data: {}", e);
                                        None
                                    }
                                };
                            }
                            match job_type {
                                fs::JobType::Generic => {
                                    self.handle_job_status(d.id, d.file_num, err);
                                }
                                fs::JobType::Printer => {
                                    if let Some(err) = err {
                                        log::error!("Receive print job failed, error {err}");
                                    } else {
                                        log::info!(
                                            "Receive print job done, data len: {:?}",
                                            printer_data.as_ref().map(|d| d.len()).unwrap_or(0)
                                        );
                                        #[cfg(target_os = "windows")]
                                        if let Some(data) = printer_data {
                                            let printer_name = self
                                                .handler
                                                .printer_names
                                                .write()
                                                .unwrap()
                                                .remove(&d.id);
                                            // Spawn a new thread to handle the print job.
                                            // Or print job will block the ui thread.
                                            std::thread::spawn(move || {
                                                if let Err(e) =
                                                    crate::platform::send_raw_data_to_printer(
                                                        printer_name,
                                                        data,
                                                    )
                                                {
                                                    log::error!("Print job error: {}", e);
                                                }
                                            });
                                        }
                                    }
                                }
                            }
                        }
                        Some(file_response::Union::Error(e)) => {
                            if self.is_terminated_job(e.id) {
                                return true;
                            }
                            let job_type = fs::remove_job(e.id, &mut self.write_jobs)
                                .or_else(|| fs::remove_job(e.id, &mut self.read_jobs))
                                .map(|j| j.r#type)
                                .unwrap_or(fs::JobType::Generic);
                            match job_type {
                                fs::JobType::Generic => {
                                    self.handle_job_status(e.id, e.file_num, Some(e.error));
                                }
                                fs::JobType::Printer => {
                                    log::error!("Printer job error: {}", e.error);
                                }
                            }
                        }
                        _ => {}
                    }
                }
                Some(message::Union::Misc(misc)) => match misc.union {
                    Some(misc::Union::AudioFormat(f)) => {
                        self.audio_sender.send(MediaData::AudioFormat(f)).ok();
                    }
                    Some(misc::Union::ChatMessage(c)) => {
                        self.handler.new_message(c.text);
                    }
                    Some(misc::Union::PermissionInfo(p)) => {
                        log::info!("Change permission {:?} -> {}", p.permission, p.enabled);
                        // https://github.com/rustdesk/rustdesk/issues/3703#issuecomment-1474734754
                        match p.permission.enum_value() {
                            Ok(Permission::Keyboard) => {
                                {
                                    let connection_round_state =
                                        self.handler.connection_round_state.lock().unwrap();
                                    if connection_round_state.is_round_gt(self.round) {
                                        log::info!(
                                            "Drop stale keyboard permission {} for round {}",
                                            p.enabled,
                                            self.round
                                        );
                                        return false;
                                    }
                                    *self.handler.server_keyboard_enabled.write().unwrap() =
                                        p.enabled;
                                }
                                #[cfg(feature = "flutter")]
                                #[cfg(not(target_os = "ios"))]
                                crate::flutter::update_text_clipboard_required();
                                #[cfg(all(feature = "flutter", feature = "unix-file-copy-paste"))]
                                crate::flutter::update_file_clipboard_required();
                                self.handler
                                    .set_permission_with_round(self.round, "keyboard", p.enabled);
                                #[cfg(target_os = "ios")]
                                if p.enabled {
                                    if self.peer_info_received {
                                        self.sender.send(Data::SyncRemoteDisplayScale(false)).ok();
                                    }
                                } else {
                                    self.last_sent_remote_display_scale = None;
                                }
                            }
                            Ok(Permission::Clipboard) => {
                                *self.handler.server_clipboard_enabled.write().unwrap() = p.enabled;
                                #[cfg(feature = "flutter")]
                                #[cfg(not(target_os = "ios"))]
                                crate::flutter::update_text_clipboard_required();
                                self.handler.set_permission("clipboard", p.enabled);
                            }
                            Ok(Permission::Audio) => {
                                self.handler.set_permission("audio", p.enabled);
                            }
                            Ok(Permission::File) => {
                                {
                                    let connection_round_state =
                                        self.handler.connection_round_state.lock().unwrap();
                                    if connection_round_state.is_round_gt(self.round) {
                                        log::info!(
                                            "Drop stale file permission {} for round {}",
                                            p.enabled,
                                            self.round
                                        );
                                        return false;
                                    }
                                    *self.handler.server_file_transfer_enabled.write().unwrap() =
                                        p.enabled;
                                }
                                if !p.enabled && self.handler.is_file_transfer() {
                                    return true;
                                }
                                #[cfg(all(feature = "flutter", feature = "unix-file-copy-paste"))]
                                crate::flutter::update_file_clipboard_required();
                                self.handler
                                    .set_permission_with_round(self.round, "file", p.enabled);
                                #[cfg(feature = "unix-file-copy-paste")]
                                if !p.enabled {
                                    try_empty_clipboard_files(
                                        ClipboardSide::Client,
                                        self.client_conn_id,
                                    );
                                }
                            }
                            Ok(Permission::Restart) => {
                                self.handler.set_permission("restart", p.enabled);
                            }
                            Ok(Permission::Recording) => {
                                self.handler.lc.write().unwrap().record_permission = p.enabled;
                                self.update_record_state();
                                self.handler.set_permission("recording", p.enabled);
                            }
                            Ok(Permission::BlockInput) => {
                                self.handler.set_permission("block_input", p.enabled);
                            }
                            Ok(Permission::PrivacyMode) => {
                                self.handler.set_permission("privacy_mode", p.enabled);
                            }
                            _ => {}
                        }
                    }
                    Some(misc::Union::SwitchDisplay(s)) => {
                        self.handler.handle_peer_switch_display(&s);
                        if let Some(thread) = self.video_threads.get_mut(&(s.display as usize)) {
                            thread.video_sender.send(MediaData::Reset).ok();
                        }

                        let mut scale = 1.0;
                        if let Some(pi) = &self.handler.lc.read().unwrap().peer_info {
                            if let Some(d) = pi.displays.get(s.display as usize) {
                                scale = d.scale;
                            }
                        }

                        if s.width > 0 && s.height > 0 {
                            self.handler.set_display(
                                s.x,
                                s.y,
                                s.width,
                                s.height,
                                s.cursor_embedded,
                                scale,
                            );
                        }
                    }
                    Some(misc::Union::CloseReason(c)) => {
                        self.sent_close_reason = true; // The controlled end will close, no need to send close reason
                        self.handler.msgbox_with_failure_for_round(
                            self.round,
                            "error",
                            "Connection Error",
                            &c,
                            "",
                            "",
                        );
                        return false;
                    }
                    Some(misc::Union::BackNotification(notification)) => {
                        if !self.handle_back_notification(notification).await {
                            return false;
                        }
                    }
                    Some(misc::Union::Uac(uac)) => {
                        let keyboard = self.handler.server_keyboard_enabled.read().unwrap().clone();
                        #[cfg(feature = "flutter")]
                        {
                            if uac && keyboard {
                                self.handler.msgbox(
                                    "on-uac",
                                    "Prompt",
                                    "Please wait for confirmation of UAC...",
                                    "",
                                );
                            } else {
                                self.handler.cancel_msgbox("on-uac");
                                self.handler.cancel_msgbox("wait-uac");
                                self.handler.cancel_msgbox("elevation-error");
                            }
                        }
                        #[cfg(not(feature = "flutter"))]
                        {
                            let msgtype = "custom-uac-nocancel";
                            let title = "Prompt";
                            let text = "Please wait for confirmation of UAC...";
                            let link = "";
                            if uac && keyboard {
                                self.handler.msgbox(msgtype, title, text, link);
                            } else {
                                self.handler.cancel_msgbox(&format!(
                                    "{}-{}-{}-{}",
                                    msgtype, title, text, link,
                                ));
                            }
                        }
                    }
                    Some(misc::Union::ForegroundWindowElevated(elevated)) => {
                        let keyboard = self.handler.server_keyboard_enabled.read().unwrap().clone();
                        #[cfg(feature = "flutter")]
                        {
                            if elevated && keyboard {
                                self.handler.msgbox(
                                    "on-foreground-elevated",
                                    "Prompt",
                                    "elevated_foreground_window_tip",
                                    "",
                                );
                            } else {
                                self.handler.cancel_msgbox("on-foreground-elevated");
                                self.handler.cancel_msgbox("wait-uac");
                                self.handler.cancel_msgbox("elevation-error");
                            }
                        }
                        #[cfg(not(feature = "flutter"))]
                        {
                            let msgtype = "custom-elevated-foreground-nocancel";
                            let title = "Prompt";
                            let text = "elevated_foreground_window_tip";
                            let link = "";
                            if elevated && keyboard {
                                self.handler.msgbox(msgtype, title, text, link);
                            } else {
                                self.handler.cancel_msgbox(&format!(
                                    "{}-{}-{}-{}",
                                    msgtype, title, text, link,
                                ));
                            }
                        }
                    }
                    Some(misc::Union::ElevationResponse(err)) => {
                        if err.is_empty() {
                            self.handler.msgbox("wait-uac", "", "", "");
                        } else {
                            self.handler.cancel_msgbox("wait-uac");
                            self.handler
                                .msgbox("elevation-error", "Elevation Error", &err, "");
                        }
                    }
                    Some(misc::Union::PortableServiceRunning(b)) => {
                        self.handler.portable_service_running(b);
                        if self.elevation_requested && b {
                            self.handler.msgbox(
                                "custom-nocancel-success",
                                "Successful",
                                "Elevate successfully",
                                "",
                            );
                        }
                    }
                    #[cfg(feature = "flutter")]
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    Some(misc::Union::SwitchBack(_)) => {
                        let allow_switch_back = self
                            .handler
                            .lc
                            .write()
                            .unwrap()
                            .consume_switch_back_permission();
                        if allow_switch_back {
                            self.handler.switch_back(&self.handler.get_id());
                        } else {
                            log::warn!(
                                "Ignored unsolicited SwitchBack from {}",
                                self.handler.get_id()
                            );
                        }
                    }
                    Some(misc::Union::SupportedEncoding(e)) => {
                        log::info!("update supported encoding:{:?}", e);
                        self.handler.lc.write().unwrap().supported_encoding = e;
                    }
                    Some(misc::Union::FollowCurrentDisplay(d_idx)) => {
                        self.handler.set_current_display(d_idx);
                    }
                    _ => {}
                },
                Some(message::Union::TestDelay(t)) => {
                    self.handler
                        .handle_test_delay_for_round(t, peer, self.round)
                        .await;
                }
                Some(message::Union::AudioFrame(frame)) => {
                    if !self.handler.lc.read().unwrap().disable_audio.v {
                        self.audio_sender
                            .send(MediaData::AudioFrame(Box::new(frame)))
                            .ok();
                    }
                }
                Some(message::Union::FileAction(action)) => match action.union {
                    Some(file_action::Union::Send(_s)) => match _s.file_type.enum_value() {
                        #[cfg(target_os = "windows")]
                        Ok(file_transfer_send_request::FileType::Printer) => {
                            #[cfg(feature = "flutter")]
                            let action =
                                LocalConfig::get_option(keys::OPTION_PRINTER_INCOMING_JOB_ACTION);
                            #[cfg(not(feature = "flutter"))]
                            let action = "";
                            if action == "dismiss" {
                                // Just ignore the incoming print job.
                            } else {
                                let id = fs::get_next_job_id();
                                #[cfg(feature = "flutter")]
                                let allow_auto_print = LocalConfig::get_bool_option(
                                    keys::OPTION_PRINTER_ALLOW_AUTO_PRINT,
                                );
                                #[cfg(not(feature = "flutter"))]
                                let allow_auto_print = false;
                                if allow_auto_print {
                                    let printer_name = if action == "" {
                                        "".to_string()
                                    } else {
                                        LocalConfig::get_option(keys::OPTION_PRINTER_SELECTED_NAME)
                                    };
                                    self.handler.printer_response(id, _s.path, printer_name);
                                } else {
                                    self.handler.printer_request(id, _s.path);
                                }
                            }
                        }
                        _ => {}
                    },
                    Some(file_action::Union::SendConfirm(c)) => {
                        if let Some(job) = fs::get_job(c.id, &mut self.read_jobs) {
                            job.confirm(&c).await;
                        }
                    }
                    _ => {}
                },
                Some(message::Union::MessageBox(msgbox)) => self.forward_msgbox(msgbox),
                Some(message::Union::VoiceCallRequest(request)) => {
                    if request.is_connect {
                        // TODO: maybe we will do a voice call from the peer in the future.
                    } else {
                        log::debug!("The remote has requested to close the voice call");
                        if let Some(sender) = self.stop_voice_call_sender.take() {
                            allow_err!(sender.send(()));
                            self.handler.on_voice_call_closed("");
                        }
                    }
                }
                Some(message::Union::VoiceCallResponse(response)) => {
                    let ts = std::mem::replace(&mut self.voice_call_request_timestamp, None);
                    if let Some(ts) = ts {
                        if response.req_timestamp != ts.get() {
                            log::debug!("Possible encountering a voice call attack.");
                        } else {
                            if response.accepted {
                                // The peer accepted the voice call.
                                self.handler.on_voice_call_started();
                                self.stop_voice_call_sender = self.start_voice_call();
                            } else {
                                // The peer refused the voice call.
                                self.handler.on_voice_call_closed("");
                            }
                        }
                    }
                }
                Some(message::Union::PeerInfo(pi)) => {
                    self.handler.set_displays(&pi.displays);
                    self.handler.set_platform_additions(&pi.platform_additions);
                }
                Some(message::Union::ScreenshotResponse(response)) => {
                    crate::client::screenshot::set_screenshot(response.data);
                    self.handler
                        .handle_screenshot_resp(response.sid, response.msg);
                }
                Some(message::Union::TerminalResponse(response)) => {
                    use base::message_proto::terminal_response::Union;
                    if let Some(Union::Opened(opened)) = &response.union {
                        if opened.success && !opened.service_id.is_empty() {
                            let mut lc = self.handler.lc.write().unwrap();
                            let key = lc.get_key_terminal_service_id().to_owned();
                            lc.set_option(key, opened.service_id.clone());
                        }
                    }
                    self.handler.handle_terminal_response(response);
                }
                _ => {}
            }
        }
        true
    }

    fn set_peer_info(&mut self, pi: &PeerInfo) {
        self.peer_info.platform = pi.platform.clone();
        #[cfg(target_os = "ios")]
        {
            self.peer_info.remote_display_scale_presets.clear();
            self.peer_info.remote_display_scale_presets =
                parse_remote_display_scale_presets(&pi.platform_additions);
        }

        // Check features field for terminal support
        if let Some(features) = pi.features.as_ref() {
            self.peer_info.support_terminal = features.terminal;
        }

        if let Ok(platform_additions) =
            serde_json::from_str::<HashMap<String, serde_json::Value>>(&pi.platform_additions)
        {
            self.peer_info.is_installed = platform_additions
                .get("is_installed")
                .map(|v| v.as_bool())
                .flatten()
                .unwrap_or(false);
            self.peer_info.idd_impl = platform_additions
                .get("idd_impl")
                .map(|v| v.as_str())
                .flatten()
                .unwrap_or_default()
                .to_string();
            self.peer_info.support_view_camera = platform_additions
                .get("support_view_camera")
                .map(|v| v.as_bool())
                .flatten()
                .unwrap_or(false);
        }
    }

    async fn handle_back_notification(&mut self, notification: BackNotification) -> bool {
        match notification.union {
            Some(back_notification::Union::BlockInputState(state)) => {
                self.handle_back_msg_block_input(
                    state.enum_value_or(back_notification::BlockInputState::BlkStateUnknown),
                    notification.details,
                )
                .await;
            }
            Some(back_notification::Union::PrivacyModeState(state)) => {
                if !self
                    .handle_back_msg_privacy_mode(
                        state.enum_value_or(back_notification::PrivacyModeState::PrvStateUnknown),
                        notification.details,
                        notification.impl_key,
                    )
                    .await
                {
                    return false;
                }
            }
            _ => {}
        }
        true
    }

    #[inline(always)]
    fn update_block_input_state(&mut self, on: bool) {
        self.handler.update_block_input_state(on);
    }

    async fn handle_back_msg_block_input(
        &mut self,
        state: back_notification::BlockInputState,
        details: String,
    ) {
        match state {
            back_notification::BlockInputState::BlkOnSucceeded => {
                self.update_block_input_state(true);
            }
            back_notification::BlockInputState::BlkOnFailed => {
                self.handler.msgbox(
                    "custom-error",
                    "Block user input",
                    if details.is_empty() {
                        "Failed"
                    } else {
                        &details
                    },
                    "",
                );
                self.update_block_input_state(false);
            }
            back_notification::BlockInputState::BlkOffSucceeded => {
                self.update_block_input_state(false);
            }
            back_notification::BlockInputState::BlkOffFailed => {
                self.handler.msgbox(
                    "custom-error",
                    "Unblock user input",
                    if details.is_empty() {
                        "Failed"
                    } else {
                        &details
                    },
                    "",
                );
            }
            _ => {}
        }
    }

    #[inline(always)]
    fn update_privacy_mode(&mut self, impl_key: String, on: bool) {
        let mut config = self.handler.load_config();
        config.privacy_mode.v = on;
        if on {
            // For compatibility, version < 1.2.4, the default value is 'privacy_mode_impl_mag'.
            let impl_key = if impl_key.is_empty() {
                "privacy_mode_impl_mag".to_string()
            } else {
                impl_key
            };
            config
                .options
                .insert("privacy-mode-impl-key".to_string(), impl_key);
        }
        self.handler.save_config(config);

        self.handler.update_privacy_mode();
    }

    async fn handle_back_msg_privacy_mode(
        &mut self,
        state: back_notification::PrivacyModeState,
        details: String,
        impl_key: String,
    ) -> bool {
        match state {
            back_notification::PrivacyModeState::PrvOnByOther => {
                self.handler.msgbox(
                    "error",
                    "Connecting...",
                    "Someone turns on privacy mode, exit",
                    "",
                );
                return false;
            }
            back_notification::PrivacyModeState::PrvNotSupported => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Unsupported", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOnSucceeded => {
                self.handler
                    .msgbox("custom-nocancel", "Privacy mode", "Enter privacy mode", "");
                self.update_privacy_mode(impl_key, true);
            }
            back_notification::PrivacyModeState::PrvOnFailedDenied => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Peer denied", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOnFailedPlugin
            | back_notification::PrivacyModeState::PrvOnFailed => {
                self.handler.msgbox(
                    "custom-error",
                    "Privacy mode",
                    if details.is_empty() {
                        "Failed"
                    } else {
                        &details
                    },
                    "",
                );
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffSucceeded => {
                self.handler
                    .msgbox("custom-nocancel", "Privacy mode", "Exit privacy mode", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffByPeer => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Peer exit", "");
                self.update_privacy_mode(impl_key, false);
            }
            back_notification::PrivacyModeState::PrvOffFailed => {
                self.handler.msgbox(
                    "custom-error",
                    "Privacy mode",
                    if details.is_empty() {
                        "Failed to turn off"
                    } else {
                        &details
                    },
                    "",
                );
            }
            back_notification::PrivacyModeState::PrvOffUnknown => {
                self.handler
                    .msgbox("custom-error", "Privacy mode", "Turned off", "");
                // log::error!("Privacy mode is turned off with unknown reason");
                self.update_privacy_mode(impl_key, false);
            }
            _ => {}
        }
        true
    }

    #[cfg(all(target_os = "windows", not(feature = "flutter")))]
    fn check_clipboard_file_context(&self) {
        let enabled = *self.handler.server_file_transfer_enabled.read().unwrap()
            && self.handler.lc.read().unwrap().enable_file_copy_paste.v;
        ContextSend::enable(enabled);
    }

    #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
    async fn handle_cliprdr_msg(&mut self, clip: base::message_proto::Cliprdr, _peer: &mut Stream) {
        log::debug!("handling cliprdr msg from server peer");
        #[cfg(feature = "flutter")]
        if let Some(base::message_proto::cliprdr::Union::FormatList(_)) = &clip.union {
            if self.client_conn_id
                != clipboard::get_client_conn_id(&crate::flutter::get_cur_peer_id()).unwrap_or(0)
            {
                return;
            }
        }

        let Some(clip) = crate::clipboard_file::msg_2_clip(clip) else {
            log::warn!("failed to decode cliprdr msg from server peer");
            return;
        };

        let is_stopping_allowed = clip.is_beginning_message();
        let file_transfer_enabled = self.handler.is_file_clipboard_required();
        let stop = is_stopping_allowed && !file_transfer_enabled;
        log::debug!(
                "Process clipboard message from server peer, stop: {}, is_stopping_allowed: {}, file_transfer_enabled: {}",
                stop, is_stopping_allowed, file_transfer_enabled);
        if !stop {
            #[cfg(any(
                target_os = "windows",
                all(target_os = "macos", feature = "unix-file-copy-paste")
            ))]
            if let Err(e) = ContextSend::make_sure_enabled() {
                log::error!("failed to restart clipboard context: {}", e);
            };
            #[cfg(target_os = "windows")]
            {
                let _ = ContextSend::proc(|context| -> ResultType<()> {
                    context
                        .server_clip_file(self.client_conn_id, clip)
                        .map_err(|e| e.into())
                });
            }
            #[cfg(feature = "unix-file-copy-paste")]
            if crate::is_support_file_copy_paste_num(self.handler.lc.read().unwrap().version) {
                let mut out_msgs = vec![];

                #[cfg(target_os = "macos")]
                if clipboard::platform::unix::macos::should_handle_msg(&clip) {
                    if let Err(e) = ContextSend::proc(|context| -> ResultType<()> {
                        context
                            .server_clip_file(self.client_conn_id, clip)
                            .map_err(|e| e.into())
                    }) {
                        log::error!("failed to handle cliprdr msg: {}", e);
                    }
                } else {
                    out_msgs = unix_file_clip::serve_clip_messages(
                        ClipboardSide::Client,
                        clip,
                        self.client_conn_id,
                    );
                }

                #[cfg(not(target_os = "macos"))]
                {
                    out_msgs = unix_file_clip::serve_clip_messages(
                        ClipboardSide::Client,
                        clip,
                        self.client_conn_id,
                    );
                }

                for msg in out_msgs.into_iter() {
                    allow_err!(_peer.send(&msg).await);
                }
            }
        }
    }

    fn new_video_thread(&mut self, display: usize) {
        let diag_enabled = video_diag::enabled();
        if diag_enabled {
            log::info!(
                "video_thread_create display={} round={} queue_capacity={}",
                display,
                self.round,
                client::VIDEO_QUEUE_SIZE
            );
        }
        let video_queue = Arc::new(RwLock::new(ArrayQueue::new(client::VIDEO_QUEUE_SIZE)));
        let (video_sender, video_receiver) = std::sync::mpsc::channel::<MediaData>();
        let decode_fps = Arc::new(RwLock::new(None));
        let frame_count = Arc::new(RwLock::new(0));
        let recv_frame_count = Arc::new(AtomicUsize::new(0));
        let drop_frame_count = Arc::new(AtomicUsize::new(0));
        let discard_queue = Arc::new(RwLock::new(false));
        let video_thread = VideoThread {
            video_queue: video_queue.clone(),
            video_sender,
            decode_fps: decode_fps.clone(),
            frame_count: frame_count.clone(),
            recv_frame_count,
            drop_frame_count,
            fps_control: Default::default(),
            discard_queue: discard_queue.clone(),
            diag: if diag_enabled {
                Some(VideoThreadDiag::new())
            } else {
                None
            },
        };
        let handler = self.handler.ui_handler.clone();
        let round = self.round;
        crate::client::start_video_thread(
            self.handler.clone(),
            display,
            round,
            video_receiver,
            video_queue,
            decode_fps,
            self.chroma.clone(),
            discard_queue,
            move |display: usize,
                  data: &mut scrap::ImageRgb,
                  _texture: *mut c_void,
                  pixelbuffer: bool| {
                *frame_count.write().unwrap() += 1;
                if pixelbuffer {
                    handler.on_rgba_with_round(display, data, round);
                } else {
                    #[cfg(all(feature = "vram", feature = "flutter"))]
                    handler.on_texture(display, _texture);
                }
            },
        );
        self.video_threads.insert(display, video_thread);
        if self.video_threads.len() == 1 {
            let auto_record = LocalConfig::get_bool_option(keys::OPTION_ALLOW_AUTO_RECORD_OUTGOING);
            self.handler.lc.write().unwrap().record_state = auto_record;
            self.update_record_state();
        }
    }

    fn update_record_state(&mut self) {
        // state
        let permission = self.handler.lc.read().unwrap().record_permission;
        if !permission {
            self.handler.lc.write().unwrap().record_state = false;
        }
        let state = self.handler.lc.read().unwrap().record_state;
        let start = state && permission;
        if self.last_record_state == start {
            return;
        }
        self.last_record_state = start;
        log::info!("record screen start: {start}");
        // update local
        for (_, v) in self.video_threads.iter_mut() {
            v.video_sender.send(MediaData::RecordScreen(start)).ok();
        }
        self.handler.update_record_status(start);
        // update remote
        let mut misc = Misc::new();
        misc.set_client_record_status(start);
        let mut msg = Message::new();
        msg.set_misc(misc);
        self.sender.send(Data::Message(msg)).ok();
    }
}

struct RemoveJob {
    files: Vec<FileEntry>,
    path: String,
    sep: &'static str,
    is_remote: bool,
    no_confirm: bool,
    last_update_job_status: Instant,
}

impl RemoveJob {
    fn new(files: Vec<FileEntry>, path: String, sep: &'static str, is_remote: bool) -> Self {
        Self {
            files,
            path,
            sep,
            is_remote,
            no_confirm: false,
            last_update_job_status: Instant::now(),
        }
    }

    pub fn _gen_meta(&self) -> RemoveJobMeta {
        RemoveJobMeta {
            path: self.path.clone(),
            is_remote: self.is_remote,
            no_confirm: self.no_confirm,
        }
    }
}

#[derive(Debug, Default)]
struct FpsControl {
    refresh_times: usize,
    last_refresh_instant: Option<Instant>,
    idle_counter: usize,
    inactive_counter: usize,
}

struct VideoThread {
    video_queue: Arc<RwLock<ArrayQueue<VideoFrame>>>,
    video_sender: MediaSender,
    decode_fps: Arc<RwLock<Option<usize>>>,
    frame_count: Arc<RwLock<usize>>,
    recv_frame_count: Arc<AtomicUsize>,
    drop_frame_count: Arc<AtomicUsize>,
    discard_queue: Arc<RwLock<bool>>,
    fps_control: FpsControl,
    diag: Option<VideoThreadDiag>,
}

struct VideoThreadDiag {
    window_start: std::time::Instant,
    recv_pkts: u64,
    queue_hwm: usize,
    overwrite_drops: u64,
    refresh_requests: u64,
}

impl VideoThreadDiag {
    fn new() -> Self {
        Self {
            window_start: std::time::Instant::now(),
            recv_pkts: 0,
            queue_hwm: 0,
            overwrite_drops: 0,
            refresh_requests: 0,
        }
    }

    fn roll_if_due(&mut self, display: usize, round: u32) {
        let elapsed = self.window_start.elapsed();
        if elapsed < std::time::Duration::from_secs(2) {
            return;
        }
        let recv_pkts = self.recv_pkts;
        let queue_hwm = self.queue_hwm;
        let overwrite_drops = self.overwrite_drops;
        let refresh_requests = self.refresh_requests;
        self.window_start = std::time::Instant::now();
        self.recv_pkts = 0;
        self.queue_hwm = 0;
        self.overwrite_drops = 0;
        self.refresh_requests = 0;
        log::info!(
            "ios_video_diag display={} round={} kind=recv recv_pkts={} queue_hwm={} \
             overwrite_drops={} refresh_requests={} window_ms={}",
            display,
            round,
            recv_pkts,
            queue_hwm,
            overwrite_drops,
            refresh_requests,
            elapsed.as_millis()
        );
    }
}

impl Drop for VideoThread {
    fn drop(&mut self) {
        // since channels are buffered, messages sent before the disconnect will still be properly received.
        *self.discard_queue.write().unwrap() = true;
    }
}

#[cfg(all(test, feature = "flutter"))]
mod tests {
    use super::*;
    use crate::flutter::FlutterHandler;
    use crate::ui_session_interface::Session;

    fn new_terminated_test_remote() -> Remote<FlutterHandler> {
        let (_ui_sender, receiver) = mpsc::unbounded_channel();
        let (sender, _receiver) = mpsc::unbounded_channel();
        Remote::new(Session::default(), receiver, sender, 1)
    }

    fn new_test_write_job(
        id: i32,
        dir: &std::path::Path,
        name: &str,
        max_bytes: Option<u64>,
    ) -> fs::TransferJob {
        let mut job = fs::TransferJob::new_write(
            id,
            fs::JobType::Generic,
            "/remote".to_owned(),
            fs::DataSource::FilePath(dir.to_path_buf()),
            0,
            false,
            true,
            false,
        )
        .with_files(vec![FileEntry {
            name: name.to_owned(),
            ..Default::default()
        }])
        .expect("create write job");
        job.max_bytes = max_bytes;
        job
    }

    fn recorded_events(remote: &Remote<FlutterHandler>) -> Vec<serde_json::Value> {
        remote
            .handler
            .ui_handler
            .take_recorded_events()
            .iter()
            .filter_map(|event| serde_json::from_str::<serde_json::Value>(event).ok())
            .filter(|event| event["name"] == "job_cancel_ack" || event["name"] == "job_error")
            .collect()
    }

    fn send_files_data(id: i32, is_remote: bool) -> Data {
        Data::SendFiles((
            id,
            fs::JobType::Generic,
            "/local/source".to_owned(),
            "/remote/target".to_owned(),
            0,
            false,
            is_remote,
            Some(64),
        ))
    }

    #[tokio::test]
    async fn forwarded_reconnect_control_msgbox_carries_round() {
        let remote = new_terminated_test_remote();
        {
            let mut state = remote.handler.connection_round_state.lock().unwrap();
            assert_eq!(state.new_round(), remote.round);
        }
        let _ = remote.handler.ui_handler.take_recorded_events();

        for msgbox in [
            MessageBox {
                msgtype: "error".to_owned(),
                title: "Connection Error".to_owned(),
                text: "Reset by the peer".to_owned(),
                link: String::new(),
                ..Default::default()
            },
            MessageBox {
                msgtype: "relay-hint".to_owned(),
                title: "Relay hint".to_owned(),
                text: "hint".to_owned(),
                link: String::new(),
                ..Default::default()
            },
            MessageBox {
                msgtype: "custom-error".to_owned(),
                title: "Privacy mode".to_owned(),
                text: "signature verification failed".to_owned(),
                link: String::new(),
                ..Default::default()
            },
        ] {
            remote.forward_msgbox(msgbox);
        }

        let events: Vec<serde_json::Value> = remote
            .handler
            .ui_handler
            .take_recorded_events()
            .iter()
            .filter_map(|event| serde_json::from_str::<serde_json::Value>(event).ok())
            .filter(|event| event["name"] == "msgbox")
            .collect();
        assert_eq!(events.len(), 3, "{events:?}");
        assert_eq!(events[0]["type"], "error");
        assert_eq!(events[0]["round"], remote.round.to_string());
        assert_eq!(events[1]["type"], "relay-hint");
        assert_eq!(events[1]["round"], remote.round.to_string());
        assert_eq!(events[2]["type"], "custom-error");
        assert!(events[2].get("round").is_none(), "{events:?}");
    }

    #[tokio::test]
    async fn terminated_jobs_block_repeated_and_late_terminal_events() {
        let mut remote = new_terminated_test_remote();
        const JOB_ID: i32 = 4242;

        assert!(!remote.is_terminated_job(JOB_ID));
        assert!(remote.terminated_jobs.insert(JOB_ID));
        assert!(!remote.terminated_jobs.insert(JOB_ID));

        assert!(remote.is_terminated_job(JOB_ID));
        assert!(remote.is_terminated_job(JOB_ID));
        assert!(remote.terminated_jobs.contains(&JOB_ID));
        assert!(!remote.is_terminated_job(JOB_ID + 1));
    }

    #[tokio::test]
    async fn terminated_write_job_cleans_partial_files_and_reports_error_once() {
        let mut remote = new_terminated_test_remote();
        const JOB_ID: i32 = 4243;
        let dir = std::env::temp_dir().join(format!(
            "rustdesk_io_loop_terminate_{}_{}",
            std::process::id(),
            JOB_ID
        ));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let download = dir.join("corrupt.bin.download");
        let digest = dir.join("corrupt.bin.digest");
        std::fs::write(&download, b"partial").expect("create partial download");
        std::fs::write(&digest, b"{}").expect("create digest");

        let mut job = fs::TransferJob::new_write(
            JOB_ID,
            fs::JobType::Generic,
            "/remote".to_owned(),
            fs::DataSource::FilePath(dir.clone()),
            0,
            false,
            true,
            false,
        )
        .with_files(vec![FileEntry {
            name: "corrupt.bin".to_owned(),
            ..Default::default()
        }])
        .expect("create write job");
        job.max_bytes = Some(64);
        remote.write_jobs.push(job);

        assert!(remote
            .terminate_write_job(JOB_ID, 0, "corrupt".to_owned())
            .await);
        assert!(remote.is_terminated_job(JOB_ID));
        assert!(remote.write_jobs.is_empty());
        assert!(!download.exists());
        assert!(!digest.exists());

        assert!(!remote
            .terminate_write_job(JOB_ID, 0, "corrupt".to_owned())
            .await);
        assert!(remote.is_terminated_job(JOB_ID));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn bounded_done_drains_write_stream_before_publish() {
        let mut remote = new_terminated_test_remote();
        const JOB_ID: i32 = 4244;
        let dir = std::env::temp_dir().join(format!(
            "rustdesk_io_loop_bounded_done_{}_{}",
            std::process::id(),
            JOB_ID
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let payload = vec![b'k'; 3 * 1024 * 1024];
        let mut job = new_test_write_job(JOB_ID, &dir, "bounded.bin", Some(payload.len() as u64));
        job.write(FileTransferBlock {
            id: JOB_ID,
            file_num: 0,
            data: payload.clone().into(),
            compressed: false,
            ..Default::default()
        })
        .await
        .expect("write bounded block");
        remote.write_jobs.push(job);

        assert!(
            remote
                .close_bounded_write_job_for_done(JOB_ID, 0)
                .await,
            "a job that drains cleanly must not be terminated"
        );
        assert!(!remote.is_terminated_job(JOB_ID));
        assert!(remote.write_jobs.iter().any(|job| job.id() == JOB_ID));
        assert_eq!(
            std::fs::read(dir.join("bounded.bin.download")).expect("read drained download"),
            payload
        );
        assert!(recorded_events(&remote).is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn io_loop_exit_sends_cancel_ack_for_remaining_local_jobs() {
        let mut remote = new_terminated_test_remote();
        let dir = std::env::temp_dir().join(format!(
            "rustdesk_io_loop_exit_ack_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp dir");
        let payload = b"pending download";
        let mut write_job = new_test_write_job(4251, &dir, "pending.bin", Some(64));
        write_job
            .write(FileTransferBlock {
                id: 4251,
                file_num: 0,
                data: payload.to_vec().into(),
                compressed: false,
                ..Default::default()
            })
            .await
            .expect("write pending block");
        remote.write_jobs.push(write_job);
        remote.write_jobs.push(new_test_write_job(4253, &dir, "done.bin", Some(64)));
        remote.terminated_jobs.insert(4253);
        remote
            .read_jobs
            .push(fs::TransferJob::new_write(
                4252,
                fs::JobType::Generic,
                "/remote".to_owned(),
                fs::DataSource::FilePath(dir.clone()),
                0,
                false,
                false,
                false,
            ));

        remote.finish_local_jobs_on_exit().await;

        assert_eq!(
            std::fs::read(dir.join("pending.bin.download")).expect("flushed download"),
            payload
        );
        let events = recorded_events(&remote);
        let mut acked: Vec<i32> = events
            .iter()
            .filter(|event| event["name"] == "job_cancel_ack")
            .filter(|event| event["round"] == remote.round.to_string())
            .filter_map(|event| event["id"].as_str()?.parse::<i32>().ok())
            .collect();
        acked.sort_unstable();
        assert_eq!(acked, vec![4251, 4252]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn session_close_retains_event_stream_and_acks_unstarted_send_files_on_exit() {
        use crate::flutter::sessions;
        use flutter_rust_bridge::{rust2dart::Rust2Dart, StreamSink};
        use hbb_common::rendezvous_proto::ConnType;

        let session_id = uuid::Uuid::new_v4();
        let (ui_sender, receiver) = mpsc::unbounded_channel();
        let (peer_sender, _peer_receiver) = mpsc::unbounded_channel();
        let session: Session<FlutterHandler> = Session::default();
        session.lc.write().unwrap().initialize(
            format!("close-retain-peer-{}", session_id),
            ConnType::DEFAULT_CONN,
            None,
            false,
            None,
            None,
            None,
        );
        *session.sender.write().unwrap() = Some(ui_sender.clone());
        {
            let mut state = session.connection_round_state.lock().unwrap();
            let round = state.new_round();
            assert_eq!(round, 1);
            assert!(state.set_connected(round));
        }
        let session = std::sync::Arc::new(session);
        sessions::insert_session(session_id, ConnType::DEFAULT_CONN, session.clone());
        session
            .ui_handler
            .set_test_event_stream(&session_id, StreamSink::new(Rust2Dart::new(0)));
        session.ui_handler.register_io_round(1);

        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("build runtime");
        let mut remote = {
            let _guard = runtime.enter();
            Remote::new((*session).clone(), receiver, peer_sender, 1)
        };
        const QUEUED_ACT_ID: i32 = 4301;
        ui_sender
            .send(Data::SendFiles((
                QUEUED_ACT_ID,
                fs::JobType::Generic,
                "/local/source".to_owned(),
                "/remote/target".to_owned(),
                0,
                false,
                true,
                Some(64),
            )))
            .expect("queue send files");

        crate::flutter_ffi::session_close(session_id);
        assert!(remote
            .handler
            .ui_handler
            .has_closing_event_stream(&session_id));
        assert!(recorded_events(&remote).is_empty());

        runtime.block_on(remote.finish_local_jobs_on_exit());

        let events = recorded_events(&remote);
        let mut acked: Vec<i32> = events
            .iter()
            .filter(|event| event["name"] == "job_cancel_ack")
            .filter(|event| event["round"] == remote.round.to_string())
            .filter_map(|event| event["id"].as_str()?.parse::<i32>().ok())
            .collect();
        acked.sort_unstable();
        assert_eq!(acked, vec![QUEUED_ACT_ID]);
        let delivered = remote
            .handler
            .ui_handler
            .take_closing_event_deliveries();
        assert_eq!(
            delivered.len(),
            1,
            "the exit ack must reach the retained event stream: {delivered:?}"
        );
        assert!(delivered[0].contains("job_cancel_ack"));
        assert!(delivered[0].contains(&QUEUED_ACT_ID.to_string()));
        assert!(remote
            .handler
            .ui_handler
            .has_closing_event_stream(&session_id));

        remote.handler.ui_handler.unregister_io_round(1);
        assert!(!remote
            .handler
            .ui_handler
            .has_closing_event_stream(&session_id));
    }

    #[tokio::test]
    async fn stale_round_send_files_from_ui_gets_cancel_ack_once() {
        let mut remote = new_terminated_test_remote();
        {
            let mut state = remote.handler.connection_round_state.lock().unwrap();
            assert_eq!(state.new_round(), 1);
            assert_eq!(state.new_round(), 2);
        }
        let (stream, _peer) = tokio::io::duplex(64);
        let mut peer = Stream::Tcp(hbb_common::tcp::FramedStream::from(
            stream,
            "127.0.0.1:21118".parse().unwrap(),
        ));
        const ACT_ID: i32 = 4401;

        assert!(!remote
            .handle_msg_from_ui(send_files_data(ACT_ID, true), &mut peer, 1)
            .await);

        let events = recorded_events(&remote);
        assert_eq!(
            events
                .iter()
                .filter(|event| event["name"] == "job_cancel_ack"
                    && event["id"] == ACT_ID.to_string()
                    && event["round"] == "1")
                .count(),
            1,
            "a SendFiles dequeued for a stale round must be acked: {events:?}"
        );

        remote.finish_local_jobs_on_exit().await;
        let events = recorded_events(&remote);
        assert_eq!(
            events
                .iter()
                .filter(|event| event["name"] == "job_cancel_ack"
                    && event["id"] == ACT_ID.to_string())
                .count(),
            0,
            "the exit settlement must not ack the dequeued job twice"
        );
    }

    #[tokio::test]
    async fn finish_local_jobs_closes_receiver_before_draining() {
        let (ui_sender, receiver) = mpsc::unbounded_channel();
        let (peer_sender, _peer_receiver) = mpsc::unbounded_channel();
        let mut remote = Remote::new(Session::default(), receiver, peer_sender, 1);
        const QUEUED_ID: i32 = 4501;
        const LATE_ID: i32 = 4502;
        ui_sender
            .send(send_files_data(QUEUED_ID, true))
            .expect("queue send files before exit");

        remote.finish_local_jobs_on_exit().await;

        let events = recorded_events(&remote);
        assert!(events.iter().any(|event| event["name"] == "job_cancel_ack"
            && event["id"] == QUEUED_ID.to_string()));
        assert!(
            ui_sender.send(send_files_data(LATE_ID, true)).is_err(),
            "a delivery after the exit drain must be rejected"
        );
        assert!(recorded_events(&remote)
            .iter()
            .all(|event| event["id"] != LATE_ID.to_string()));
    }

    #[test]
    fn overlapping_rounds_release_closing_stream_after_last_round_exits() {
        use crate::flutter::sessions;
        use flutter_rust_bridge::{rust2dart::Rust2Dart, StreamSink};
        use hbb_common::rendezvous_proto::ConnType;

        let session_id = uuid::Uuid::new_v4();
        let session: Session<FlutterHandler> = Session::default();
        session.lc.write().unwrap().initialize(
            format!("overlap-peer-{}", session_id),
            ConnType::DEFAULT_CONN,
            None,
            false,
            None,
            None,
            None,
        );
        {
            let mut state = session.connection_round_state.lock().unwrap();
            assert_eq!(state.new_round(), 1);
            assert_eq!(state.new_round(), 2);
        }
        let session = std::sync::Arc::new(session);
        sessions::insert_session(session_id, ConnType::DEFAULT_CONN, session.clone());
        session
            .ui_handler
            .set_test_event_stream(&session_id, StreamSink::new(Rust2Dart::new(0)));
        session.ui_handler.register_io_round(1);
        session.ui_handler.register_io_round(2);

        let (ui_sender1, receiver1) = mpsc::unbounded_channel();
        let (ui_sender2, receiver2) = mpsc::unbounded_channel();
        let (peer_sender1, _peer_receiver1) = mpsc::unbounded_channel();
        let (peer_sender2, _peer_receiver2) = mpsc::unbounded_channel();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("build runtime");
        let (mut remote1, mut remote2) = {
            let _guard = runtime.enter();
            (
                Remote::new((*session).clone(), receiver1, peer_sender1, 1),
                Remote::new((*session).clone(), receiver2, peer_sender2, 2),
            )
        };
        const ROUND1_ID: i32 = 4601;
        const ROUND2_ID: i32 = 4602;
        ui_sender1
            .send(send_files_data(ROUND1_ID, true))
            .expect("queue round 1 send files");
        ui_sender2
            .send(send_files_data(ROUND2_ID, true))
            .expect("queue round 2 send files");

        crate::flutter_ffi::session_close(session_id);
        assert!(session.ui_handler.has_closing_event_stream(&session_id));

        runtime.block_on(remote1.finish_local_jobs_on_exit());
        session.ui_handler.unregister_io_round(1);
        assert!(
            session.ui_handler.has_closing_event_stream(&session_id),
            "round 2 is still active and must keep the event stream"
        );

        runtime.block_on(remote2.finish_local_jobs_on_exit());
        let delivered = session.ui_handler.take_closing_event_deliveries();
        assert!(delivered.iter().any(|event| event.contains("job_cancel_ack")
            && event.contains(&ROUND2_ID.to_string())));
        assert!(session.ui_handler.has_closing_event_stream(&session_id));

        session.ui_handler.unregister_io_round(2);
        assert!(!session.ui_handler.has_closing_event_stream(&session_id));
    }

    #[tokio::test]
    async fn dial_wait_is_cancelled_by_ui_close() {
        let (sender, mut receiver) = mpsc::unbounded_channel::<Data>();
        sender.send(Data::Close).expect("queue close");
        let mut pending = VecDeque::new();
        let outcome = wait_for_dial_cancellation(
            std::future::pending::<()>(),
            &mut receiver,
            &mut pending,
            || true,
        )
        .await;
        assert!(matches!(outcome, DialWait::Cancelled));
    }

    #[tokio::test]
    async fn dial_wait_is_cancelled_when_round_is_invalidated() {
        let (_sender, mut receiver) = mpsc::unbounded_channel::<Data>();
        let mut pending = VecDeque::new();
        let outcome = wait_for_dial_cancellation(
            std::future::pending::<()>(),
            &mut receiver,
            &mut pending,
            || false,
        )
        .await;
        assert!(matches!(outcome, DialWait::Cancelled));
    }

    #[tokio::test]
    async fn dial_wait_returns_start_result_and_keeps_other_ui_messages() {
        let (sender, mut receiver) = mpsc::unbounded_channel::<Data>();
        sender.send(Data::ResetAudio).expect("queue ui message");
        let mut pending = VecDeque::new();
        let dial = async {
            tokio::time::sleep(Duration::from_millis(30)).await;
            Ok::<(), std::io::Error>(())
        };
        let outcome =
            wait_for_dial_cancellation(dial, &mut receiver, &mut pending, || true).await;
        assert!(matches!(outcome, DialWait::Completed(Ok(()))));
        assert!(matches!(pending.pop_front(), Some(Data::ResetAudio)));
        assert!(pending.is_empty());
    }

    #[tokio::test]
    async fn dial_wait_close_wins_over_a_simultaneously_ready_dial() {
        let (sender, mut receiver) = mpsc::unbounded_channel::<Data>();
        sender.send(Data::Close).expect("queue close");
        let mut pending = VecDeque::new();
        let outcome = wait_for_dial_cancellation(
            std::future::ready(Ok::<(), std::io::Error>(())),
            &mut receiver,
            &mut pending,
            || true,
        )
        .await;
        assert!(matches!(outcome, DialWait::Cancelled));
    }

    #[tokio::test]
    async fn buffered_ui_messages_stay_ahead_of_new_live_messages() {
        let (sender, mut receiver) = mpsc::unbounded_channel::<Data>();
        sender.send(Data::ResetAudio).expect("queue old audio reset");
        sender
            .send(Data::ResetDecoder(Some(1)))
            .expect("queue old decoder reset");
        let mut pending = VecDeque::new();
        let outcome = wait_for_dial_cancellation(
            async {
                tokio::task::yield_now().await;
                Ok::<(), std::io::Error>(())
            },
            &mut receiver,
            &mut pending,
            || true,
        )
        .await;
        assert!(matches!(outcome, DialWait::Completed(Ok(()))));
        sender
            .send(Data::ResetDecoder(Some(2)))
            .expect("queue new decoder reset");

        assert!(matches!(pending.pop_front(), Some(Data::ResetAudio)));
        assert!(matches!(
            pending.pop_front(),
            Some(Data::ResetDecoder(Some(1)))
        ));
        assert!(pending.is_empty());
        assert!(matches!(
            receiver.recv().await,
            Some(Data::ResetDecoder(Some(2)))
        ));
    }
}

#[cfg(test)]
mod remote_display_scale_tests {
    use super::*;

    fn encode_message(msg: &Message) -> Vec<u8> {
        <Message as hbb_common::protobuf::Message>::write_to_bytes(msg)
            .expect("encode protobuf message")
    }

    fn decode_message(data: &[u8]) -> Message {
        <Message as hbb_common::protobuf::Message>::parse_from_bytes(data)
            .expect("decode protobuf message")
    }

    #[test]
    fn remote_display_scale_proto_round_trips_zero_and_nonzero() {
        for percent in [0u32, 150u32] {
            let encoded = encode_message(&build_remote_display_scale_msg(percent));
            let decoded = decode_message(&encoded);
            let Some(message::Union::Misc(misc)) = decoded.union else {
                panic!("expected misc message");
            };
            assert!(misc.has_remote_display_scale_percent());
            assert_eq!(misc.remote_display_scale_percent(), percent);
            assert!(matches!(
                &misc.union,
                Some(misc::Union::RemoteDisplayScalePercent(value)) if *value == percent
            ));
        }
    }

    #[test]
    fn parse_remote_display_scale_presets_accepts_supported_integers() {
        assert_eq!(
            parse_remote_display_scale_presets(
                r#"{"remote_display_scale_presets":[150,100]}"#
            ),
            vec![100, 150]
        );
        assert_eq!(
            parse_remote_display_scale_presets(
                r#"{"remote_display_scale_presets":[200,125,200,100,175,150]}"#
            ),
            vec![100, 125, 150, 175, 200]
        );
        assert!(parse_remote_display_scale_presets("{}").is_empty());
        assert!(parse_remote_display_scale_presets("not json").is_empty());
        assert!(parse_remote_display_scale_presets("[]").is_empty());
        assert!(parse_remote_display_scale_presets(
            r#"{"remote_display_scale_presets":"150"}"#
        )
        .is_empty());
    }

    #[test]
    fn parse_remote_display_scale_presets_rejects_invalid_values() {
        let parsed = parse_remote_display_scale_presets(
            r#"{"remote_display_scale_presets":["150",150.0,150.5,true,-150,123,175,100,null]}"#,
        );
        assert_eq!(parsed, vec![100, 175]);
    }

    #[test]
    fn parse_auto_remote_display_scale_pref_accepts_valid_presets() {
        assert_eq!(
            parse_auto_remote_display_scale_pref("on:150"),
            Some((true, 150))
        );
        assert_eq!(
            parse_auto_remote_display_scale_pref(" off:125 "),
            Some((false, 125))
        );
    }

    #[test]
    fn parse_auto_remote_display_scale_pref_rejects_invalid_values() {
        for raw in [
            "",
            "   ",
            "inherit",
            " inherit ",
            "on",
            "on:",
            ":150",
            "on:150:1",
            "maybe:150",
            "ON:150",
            "on:-150",
            "on:+150",
            "on:150.0",
            "on:123",
            "on: 150",
        ] {
            assert_eq!(
                parse_auto_remote_display_scale_pref(raw),
                None,
                "expected {:?} to be rejected",
                raw
            );
        }
    }

    #[test]
    fn resolve_auto_remote_display_scale_target_requires_capability_and_permission() {
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "on:150",
                "",
                &[],
                true,
                true,
                false
            ),
            None
        );
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "on:150",
                "",
                &[150],
                false,
                true,
                false
            ),
            None
        );
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "on:150",
                "",
                &[150],
                true,
                false,
                false
            ),
            None
        );
    }

    #[test]
    fn resolve_auto_remote_display_scale_target_handles_view_only_and_disabled() {
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "on:150",
                "",
                &[150],
                true,
                true,
                true
            ),
            None
        );
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "off:150",
                "",
                &[150],
                true,
                true,
                true
            ),
            Some(0)
        );
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "off:150",
                "",
                &[150],
                true,
                true,
                false
            ),
            Some(0)
        );
    }

    #[test]
    fn resolve_auto_remote_display_scale_target_prefers_peer_then_local() {
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "on:125",
                "off:150",
                &[100, 125, 150],
                true,
                true,
                false
            ),
            Some(125)
        );
        for peer_pref in ["inherit", "", "invalid"] {
            assert_eq!(
                resolve_auto_remote_display_scale_target(
                    peer_pref,
                    "on:175",
                    &[100, 175],
                    true,
                    true,
                    false
                ),
                Some(175)
            );
        }
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "on:200",
                "",
                &[100, 150],
                true,
                true,
                false
            ),
            None
        );
        assert_eq!(
            resolve_auto_remote_display_scale_target(
                "",
                "invalid",
                &[100, 150],
                true,
                true,
                false
            ),
            Some(0)
        );
    }

    #[test]
    fn display_scale_msgbox_matches_exact_type_and_title() {
        assert!(is_display_scale_msgbox(
            "custom-nook-nocancel-hasclose",
            "Display scale"
        ));
        assert!(!is_display_scale_msgbox(
            "custom-nook-nocancel-hasclose",
            "Other"
        ));
        assert!(!is_display_scale_msgbox(
            "custom-nook-nocancel",
            "Display scale"
        ));
        assert!(!is_display_scale_msgbox(
            "custom-nook-nocancel-hasclose",
            "display scale"
        ));
    }
}
