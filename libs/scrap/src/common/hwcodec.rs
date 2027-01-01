use crate::{
    codec::{base_bitrate, codec_thread_num, enable_hwcodec_option, EncoderApi, EncoderCfg},
    convert::*,
    CodecFormat, EncodeInput, ImageFormat, ImageRgb, Pixfmt, HW_STRIDE_ALIGN,
};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use hbb_common::{
    anyhow::{anyhow, bail, Context},
    bytes::Bytes,
    log,
    serde_derive::{Deserialize, Serialize},
    serde_json, ResultType,
};
use hwcodec::{
    common::{
        DataFormat, HwcodecErrno,
        Quality::{self, *},
        RateControl::{self, *},
    },
    ffmpeg::AVPixelFormat,
    ffmpeg_ram::{
        decode::{DecodeContext, DecodeFrame, Decoder},
        encode::{EncodeContext, EncodeFrame, Encoder},
        ffmpeg_linesize_offset_length, CodecInfo,
    },
};
use std::{
    sync::{
        atomic::{AtomicU64, Ordering},
        OnceLock,
    },
    time::{Duration, Instant},
};

#[cfg(all(test, windows, feature = "vram"))]
mod tests;

const DEFAULT_PIXFMT: AVPixelFormat = AVPixelFormat::AV_PIX_FMT_NV12;
pub const DEFAULT_FPS: i32 = 30;
const DEFAULT_GOP: i32 = i32::MAX;
const DEFAULT_HW_QUALITY: Quality = Quality_Default;
pub const ERR_HEVC_POC: i32 = HwcodecErrno::HWCODEC_ERR_HEVC_COULD_NOT_FIND_POC as i32;

const ENC_DIAG_MAX_SAMPLES: usize = 256;
const ENC_DIAG_WINDOW: Duration = Duration::from_secs(2);

static ENCODER_GEN: AtomicU64 = AtomicU64::new(0);

fn enc_diag_enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    *ENABLED.get_or_init(|| std::env::var("RUSTDESK_VIDEO_TIMING").as_deref() == Ok("1"))
}

fn next_encoder_gen() -> u64 {
    ENCODER_GEN.fetch_add(1, Ordering::Relaxed) + 1
}

fn percentile_us(samples: &[u32], percentile: f64) -> u32 {
    if samples.is_empty() {
        return 0;
    }
    let mut sorted = samples.to_vec();
    sorted.sort_unstable();
    let rank = ((percentile * sorted.len() as f64).ceil() as usize)
        .max(1)
        .min(sorted.len());
    sorted[rank - 1]
}

struct SampleRing {
    buf: [u32; ENC_DIAG_MAX_SAMPLES],
    next: usize,
    len: usize,
}

impl SampleRing {
    fn new() -> Self {
        Self {
            buf: [0; ENC_DIAG_MAX_SAMPLES],
            next: 0,
            len: 0,
        }
    }

    fn push(&mut self, value: u32) {
        self.buf[self.next] = value;
        self.next = (self.next + 1) % ENC_DIAG_MAX_SAMPLES;
        if self.len < ENC_DIAG_MAX_SAMPLES {
            self.len += 1;
        }
    }

    fn values(&self) -> &[u32] {
        &self.buf[..self.len]
    }
}

struct HwEncDiag {
    window_started: Instant,
    samples: u32,
    total_us: u64,
    max_us: u32,
    key_frames: u32,
    pkts: u32,
    bytes: u64,
    ring: SampleRing,
}

#[derive(Debug)]
struct EncDiagSummary {
    samples: u32,
    mean_ms: f64,
    max_ms: f64,
    p50_ms: f64,
    p95_ms: f64,
    key_frames: u32,
    pkts: u32,
    payload_kbps: f64,
}

impl HwEncDiag {
    fn new(now: Instant) -> Self {
        Self {
            window_started: now,
            samples: 0,
            total_us: 0,
            max_us: 0,
            key_frames: 0,
            pkts: 0,
            bytes: 0,
            ring: SampleRing::new(),
        }
    }

    fn record(
        &mut self,
        encode_us: u32,
        pkt_count: u32,
        key_count: u32,
        pkt_bytes: u64,
        now: Instant,
    ) -> Option<EncDiagSummary> {
        self.samples += 1;
        self.total_us += u64::from(encode_us);
        self.max_us = self.max_us.max(encode_us);
        self.key_frames += key_count;
        self.pkts += pkt_count;
        self.bytes += pkt_bytes;
        self.ring.push(encode_us);
        let elapsed = now.duration_since(self.window_started);
        if elapsed < ENC_DIAG_WINDOW {
            return None;
        }
        let secs = elapsed.as_secs_f64();
        let summary = EncDiagSummary {
            samples: self.samples,
            mean_ms: self.total_us as f64 / 1000.0 / f64::from(self.samples),
            max_ms: f64::from(self.max_us) / 1000.0,
            p50_ms: f64::from(percentile_us(self.ring.values(), 0.50)) / 1000.0,
            p95_ms: f64::from(percentile_us(self.ring.values(), 0.95)) / 1000.0,
            key_frames: self.key_frames,
            pkts: self.pkts,
            payload_kbps: if secs > 0.0 {
                self.bytes as f64 * 8.0 / 1000.0 / secs
            } else {
                0.0
            },
        };
        *self = Self::new(now);
        Some(summary)
    }
}

fn format_keys(frames: &[EncodeFrame]) -> String {
    frames
        .iter()
        .map(|frame| if frame.key == 1 { '1' } else { '0' })
        .collect()
}

crate::generate_call_macro!(call_yuv, false);

#[cfg(not(target_os = "android"))]
lazy_static::lazy_static! {
    static ref CONFIG: std::sync::Arc<std::sync::Mutex<Option<HwCodecConfig>>> = Default::default();
    static ref CONFIG_SET_BY_IPC: std::sync::Arc<std::sync::Mutex<bool>> = Default::default();
}

#[derive(Debug, Clone)]
pub struct HwRamEncoderConfig {
    pub name: String,
    pub mc_name: Option<String>,
    pub width: usize,
    pub height: usize,
    pub quality: f32,
    pub keyframe_interval: Option<usize>,
}

pub struct HwRamEncoder {
    encoder: Encoder,
    pub format: DataFormat,
    pub pixfmt: AVPixelFormat,
    bitrate: u32, //kbs
    config: HwRamEncoderConfig,
    gen: u64,
    enc_diag: Option<Box<HwEncDiag>>,
}

impl EncoderApi for HwRamEncoder {
    fn new(cfg: EncoderCfg, _i444: bool) -> ResultType<Self>
    where
        Self: Sized,
    {
        match cfg {
            EncoderCfg::HWRAM(config) => {
                let gen = next_encoder_gen();
                let rc = Self::rate_control(&config);
                let mut bitrate =
                    Self::bitrate(&config.name, config.width, config.height, config.quality);
                bitrate = Self::check_bitrate_range(&config, bitrate);
                let gop = config.keyframe_interval.unwrap_or(DEFAULT_GOP as _) as i32;
                let thread_count = codec_thread_num(16) as i32;
                let ctx = EncodeContext {
                    name: config.name.clone(),
                    mc_name: config.mc_name.clone(),
                    width: config.width as _,
                    height: config.height as _,
                    pixfmt: DEFAULT_PIXFMT,
                    align: HW_STRIDE_ALIGN as _,
                    kbs: bitrate as i32,
                    fps: DEFAULT_FPS,
                    gop,
                    quality: DEFAULT_HW_QUALITY,
                    rc,
                    q: -1,
                    thread_count, // ffmpeg's thread_count is used for cpu
                };
                let format = match Encoder::format_from_name(config.name.clone()) {
                    Ok(format) => format,
                    Err(_) => {
                        if enc_diag_enabled() {
                            log::warn!(
                                "hwcodec_encoder new failed gen={gen} name={} width={} height={} pixfmt={:?} quality={} bitrate={bitrate} fps={} gop={gop} keyframe_interval={:?} rc={:?} thread_count={thread_count} reason=format_from_name",
                                config.name,
                                config.width,
                                config.height,
                                ctx.pixfmt,
                                config.quality,
                                ctx.fps,
                                config.keyframe_interval,
                                ctx.rc,
                            );
                        }
                        return Err(anyhow!(format!(
                            "failed to get format from name:{}",
                            config.name
                        )))
                    }
                };
                match Encoder::new(ctx.clone()) {
                    Ok(encoder) => {
                        if enc_diag_enabled() {
                            log::info!(
                                "hwcodec_encoder new gen={gen} name={} width={} height={} pixfmt={:?} quality={} bitrate={bitrate} fps={} gop={gop} keyframe_interval={:?} rc={:?} thread_count={thread_count} format={format:?}",
                                config.name,
                                config.width,
                                config.height,
                                ctx.pixfmt,
                                config.quality,
                                ctx.fps,
                                config.keyframe_interval,
                                ctx.rc,
                            );
                        }
                        Ok(HwRamEncoder {
                            encoder,
                            format,
                            pixfmt: ctx.pixfmt,
                            bitrate,
                            config,
                            gen,
                            enc_diag: enc_diag_enabled()
                                .then(|| Box::new(HwEncDiag::new(Instant::now()))),
                        })
                    }
                    Err(_) => {
                        if enc_diag_enabled() {
                            log::warn!(
                                "hwcodec_encoder new failed gen={gen} name={} width={} height={} pixfmt={:?} quality={} bitrate={bitrate} fps={} gop={gop} keyframe_interval={:?} rc={:?} thread_count={thread_count} format={format:?} reason=encoder_new",
                                config.name,
                                config.width,
                                config.height,
                                ctx.pixfmt,
                                config.quality,
                                ctx.fps,
                                config.keyframe_interval,
                                ctx.rc,
                            );
                        }
                        Err(anyhow!(format!("Failed to create encoder")))
                    }
                }
            }
            _ => Err(anyhow!("encoder type mismatch")),
        }
    }

    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        let mut vf = VideoFrame::new();
        let mut frames = Vec::new();
        for frame in self
            .encode(input.yuv()?, ms)
            .with_context(|| "Failed to encode")?
        {
            frames.push(EncodedVideoFrame {
                data: Bytes::from(frame.data),
                pts: frame.pts,
                key: frame.key == 1,
                ..Default::default()
            });
        }
        if frames.len() > 0 {
            let frames = EncodedVideoFrames {
                frames: frames.into(),
                ..Default::default()
            };
            match self.format {
                DataFormat::H264 => vf.set_h264s(frames),
                DataFormat::H265 => vf.set_h265s(frames),
                _ => bail!("unsupported format: {:?}", self.format),
            }
            Ok(vf)
        } else {
            Err(anyhow!("no valid frame"))
        }
    }

    fn yuvfmt(&self) -> crate::EncodeYuvFormat {
        let pixfmt = if self.pixfmt == AVPixelFormat::AV_PIX_FMT_NV12 {
            Pixfmt::NV12
        } else {
            Pixfmt::I420
        };
        let stride = self
            .encoder
            .linesize
            .clone()
            .drain(..)
            .map(|i| i as usize)
            .collect();
        crate::EncodeYuvFormat {
            pixfmt,
            w: self.encoder.ctx.width as _,
            h: self.encoder.ctx.height as _,
            stride,
            u: self.encoder.offset[0] as _,
            v: if pixfmt == Pixfmt::NV12 {
                0
            } else {
                self.encoder.offset[1] as _
            },
        }
    }

    #[cfg(feature = "vram")]
    fn input_texture(&self) -> bool {
        false
    }

    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let old_ratio = self.config.quality;
        let old_bitrate = self.bitrate;
        let mut requested_bitrate = Self::bitrate(
            &self.config.name,
            self.config.width,
            self.config.height,
            ratio,
        );
        let mut set_bitrate_ok = false;
        if requested_bitrate > 0 {
            requested_bitrate = Self::check_bitrate_range(&self.config, requested_bitrate);
            set_bitrate_ok = self.encoder.set_bitrate(requested_bitrate as _).is_ok();
            self.bitrate = requested_bitrate;
        }
        if enc_diag_enabled() && (old_ratio != ratio || old_bitrate != self.bitrate) {
            log::info!(
                "hwcodec_set_quality gen={} name={} old_ratio={} new_ratio={} old_bitrate={} requested_bitrate={} cached_bitrate={} set_bitrate_ok={}",
                self.gen,
                self.config.name,
                old_ratio,
                ratio,
                old_bitrate,
                requested_bitrate,
                self.bitrate,
                set_bitrate_ok,
            );
        }
        self.config.quality = ratio;
        Ok(())
    }

    fn bitrate(&self) -> u32 {
        self.bitrate
    }

    fn support_changing_quality(&self) -> bool {
        ["vaapi"].iter().all(|&x| !self.config.name.contains(x))
    }

    fn latency_free(&self) -> bool {
        ["mediacodec", "videotoolbox"]
            .iter()
            .all(|&x| !self.config.name.contains(x))
    }

    fn is_hardware(&self) -> bool {
        true
    }

    fn disable(&self) {
        HwCodecConfig::clear(false, true);
    }
}

impl HwRamEncoder {
    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let best = CodecInfo::prioritized(HwCodecConfig::get().ram_encode);
        match format {
            CodecFormat::H264 => {
                if let Some(v) = best.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = best.h265 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        info
    }

    pub fn encode(&mut self, yuv: &[u8], ms: i64) -> ResultType<Vec<EncodeFrame>> {
        let diag_started = self.enc_diag.as_ref().map(|_| Instant::now());
        match self.encoder.encode(yuv, ms) {
            Ok(v) => {
                let mut data = Vec::<EncodeFrame>::new();
                data.append(v);
                if let Some(started) = diag_started {
                    self.record_encode_diag(started, ms, &data);
                }
                Ok(data)
            }
            Err(code) => {
                if let Some(started) = diag_started {
                    self.record_encode_diag(started, ms, &[]);
                }
                Err(anyhow!("RAM encode failed: {}", code))
            }
        }
    }

    fn record_encode_diag(&mut self, started: Instant, ms: i64, frames: &[EncodeFrame]) {
        let encode_us = started.elapsed().as_micros().min(u32::MAX as u128) as u32;
        let pkt_count = frames.len() as u32;
        let key_count = frames.iter().filter(|frame| frame.key == 1).count() as u32;
        let pkt_bytes: u64 = frames.iter().map(|frame| frame.data.len() as u64).sum();
        let summary = match self.enc_diag.as_mut() {
            Some(diag) => diag.record(encode_us, pkt_count, key_count, pkt_bytes, Instant::now()),
            None => return,
        };
        log::trace!(
            "hwcodec_enc gen={} name={} encode_us={} ms={} pkt_count={} key_first={} keys={} pkt_bytes={}",
            self.gen,
            self.config.name,
            encode_us,
            ms,
            pkt_count,
            frames.first().map(|frame| frame.key == 1).unwrap_or(false),
            format_keys(frames),
            pkt_bytes,
        );
        if let Some(summary) = summary {
            log::info!(
                "hwcodec_enc_diag gen={} name={} samples={} mean_ms={:.3} max_ms={:.3} p50_ms={:.3} p95_ms={:.3} key_frames={} pkts={} payload_kbps={:.1}",
                self.gen,
                self.config.name,
                summary.samples,
                summary.mean_ms,
                summary.max_ms,
                summary.p50_ms,
                summary.p95_ms,
                summary.key_frames,
                summary.pkts,
                summary.payload_kbps,
            );
        }
    }

    fn rate_control(_config: &HwRamEncoderConfig) -> RateControl {
        #[cfg(target_os = "android")]
        if _config.name.contains("mediacodec") {
            return RC_VBR;
        }
        RC_CBR
    }

    pub fn bitrate(name: &str, width: usize, height: usize, ratio: f32) -> u32 {
        Self::calc_bitrate(width, height, ratio, name.contains("h264"))
    }

    pub fn calc_bitrate(width: usize, height: usize, ratio: f32, h264: bool) -> u32 {
        let base = base_bitrate(width as _, height as _) as f32 * ratio;
        let threshold = 2000.0;
        let decay_rate = 0.001; // 1000 * 0.001 = 1
        let factor: f32 = if cfg!(target_os = "android") {
            // https://stackoverflow.com/questions/26110337/what-are-valid-bit-rates-to-set-for-mediacodec?rq=3
            if base > threshold {
                1.0 + 4.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                5.0
            }
        } else if h264 {
            if base > threshold {
                1.0 + 1.0 / (1.0 + (base - threshold) * decay_rate)
            } else {
                2.0
            }
        } else {
            if base > threshold {
                1.0 + 0.5 / (1.0 + (base - threshold) * decay_rate)
            } else {
                1.5
            }
        };
        (base * factor) as u32
    }

    pub fn check_bitrate_range(_config: &HwRamEncoderConfig, bitrate: u32) -> u32 {
        #[cfg(target_os = "android")]
        if _config.name.contains("mediacodec") {
            let info = crate::android::ffi::get_codec_info();
            if let Some(info) = info {
                if let Some(codec) = info
                    .codecs
                    .iter()
                    .find(|c| Some(c.name.clone()) == _config.mc_name && c.is_encoder)
                {
                    if codec.max_bitrate > codec.min_bitrate {
                        if bitrate > codec.max_bitrate {
                            return codec.max_bitrate;
                        }
                        if bitrate < codec.min_bitrate {
                            return codec.min_bitrate;
                        }
                    }
                }
            }
        }
        bitrate
    }
}

pub struct HwRamDecoder {
    decoder: Decoder,
    pub info: CodecInfo,
}

impl HwRamDecoder {
    pub fn try_get(format: CodecFormat) -> Option<CodecInfo> {
        let mut info = None;
        let soft = CodecInfo::soft();
        match format {
            CodecFormat::H264 => {
                if let Some(v) = soft.h264 {
                    info = Some(v);
                }
            }
            CodecFormat::H265 => {
                if let Some(v) = soft.h265 {
                    info = Some(v);
                }
            }
            _ => {}
        }
        if enable_hwcodec_option() {
            let best = CodecInfo::prioritized(HwCodecConfig::get().ram_decode);
            match format {
                CodecFormat::H264 => {
                    if let Some(v) = best.h264 {
                        info = Some(v);
                    }
                }
                CodecFormat::H265 => {
                    if let Some(v) = best.h265 {
                        info = Some(v);
                    }
                }
                _ => {}
            }
        }
        info
    }

    pub fn new(format: CodecFormat) -> ResultType<Self> {
        let info = HwRamDecoder::try_get(format);
        log::info!("try create {info:?} ram decoder");
        let Some(info) = info else {
            bail!("unsupported format: {:?}", format);
        };
        let ctx = DecodeContext {
            name: info.name.clone(),
            device_type: info.hwdevice.clone(),
            thread_count: codec_thread_num(16) as _,
        };
        match Decoder::new(ctx) {
            Ok(decoder) => Ok(HwRamDecoder { decoder, info }),
            Err(_) => {
                HwCodecConfig::clear(false, false);
                Err(anyhow!(format!("Failed to create decoder")))
            }
        }
    }
    pub fn decode<'a>(&'a mut self, data: &[u8]) -> ResultType<Vec<HwRamDecoderImage<'a>>> {
        match self.decoder.decode(data) {
            Ok(v) => Ok(v.iter().map(|f| HwRamDecoderImage { frame: f }).collect()),
            Err(e) => Err(anyhow!(e)),
        }
    }
}

pub struct HwRamDecoderImage<'a> {
    frame: &'a DecodeFrame,
}

impl HwRamDecoderImage<'_> {
    // rgb [in/out] fmt and stride must be set in ImageRgb
    pub fn to_fmt(&self, rgb: &mut ImageRgb, i420: &mut Vec<u8>) -> ResultType<()> {
        let frame = self.frame;
        let width = frame.width;
        let height = frame.height;
        rgb.w = width as _;
        rgb.h = height as _;
        let dst_align = rgb.align();
        let bytes_per_row = (rgb.w * 4 + dst_align - 1) & !(dst_align - 1);
        rgb.raw.resize(rgb.h * bytes_per_row, 0);
        match frame.pixfmt {
            AVPixelFormat::AV_PIX_FMT_NV12 => {
                // I420ToARGB is much faster than NV12ToARGB in tests on Windows
                if cfg!(windows) {
                    let Ok((linesize_i420, offset_i420, len_i420)) = ffmpeg_linesize_offset_length(
                        AVPixelFormat::AV_PIX_FMT_YUV420P,
                        width as _,
                        height as _,
                        HW_STRIDE_ALIGN,
                    ) else {
                        bail!("failed to get i420 linesize, offset, length");
                    };
                    i420.resize(len_i420 as _, 0);
                    let i420_offset_y = unsafe { i420.as_ptr().add(0) as _ };
                    let i420_offset_u = unsafe { i420.as_ptr().add(offset_i420[0] as _) as _ };
                    let i420_offset_v = unsafe { i420.as_ptr().add(offset_i420[1] as _) as _ };
                    call_yuv!(NV12ToI420(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        width,
                        height,
                    ));
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => I420ToARGB,
                        ImageFormat::ABGR => I420ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        i420_offset_y,
                        linesize_i420[0],
                        i420_offset_u,
                        linesize_i420[1],
                        i420_offset_v,
                        linesize_i420[2],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                } else {
                    let f = match rgb.fmt() {
                        ImageFormat::ARGB => NV12ToARGB,
                        ImageFormat::ABGR => NV12ToABGR,
                        _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                    };
                    call_yuv!(f(
                        frame.data[0].as_ptr(),
                        frame.linesize[0],
                        frame.data[1].as_ptr(),
                        frame.linesize[1],
                        rgb.raw.as_mut_ptr(),
                        bytes_per_row as _,
                        width,
                        height,
                    ));
                }
            }
            AVPixelFormat::AV_PIX_FMT_YUV420P => {
                let f = match rgb.fmt() {
                    ImageFormat::ARGB => I420ToARGB,
                    ImageFormat::ABGR => I420ToABGR,
                    _ => bail!("unsupported format: {:?} -> {:?}", frame.pixfmt, rgb.fmt()),
                };
                call_yuv!(f(
                    frame.data[0].as_ptr(),
                    frame.linesize[0],
                    frame.data[1].as_ptr(),
                    frame.linesize[1],
                    frame.data[2].as_ptr(),
                    frame.linesize[2],
                    rgb.raw.as_mut_ptr(),
                    bytes_per_row as _,
                    width,
                    height,
                ));
            }
        }
        Ok(())
    }
}

#[cfg(target_os = "android")]
fn get_mime_type(codec: DataFormat) -> &'static str {
    match codec {
        DataFormat::VP8 => "video/x-vnd.on2.vp8",
        DataFormat::VP9 => "video/x-vnd.on2.vp9",
        DataFormat::AV1 => "video/av01",
        DataFormat::H264 => "video/avc",
        DataFormat::H265 => "video/hevc",
    }
}

#[derive(Debug, Default, Serialize, Deserialize, Clone)]
pub struct HwCodecConfig {
    #[serde(default)]
    pub signature: u64,
    #[serde(default)]
    pub ram_encode: Vec<CodecInfo>,
    #[serde(default)]
    pub ram_decode: Vec<CodecInfo>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_encode: Vec<hwcodec::vram::FeatureContext>,
    #[cfg(feature = "vram")]
    #[serde(default)]
    pub vram_decode: Vec<hwcodec::vram::DecodeContext>,
}

// HwCodecConfig2 is used to store the config in json format,
// confy can't serde HwCodecConfig successfully if the non-first struct Vec is empty due to old toml version.
// struct T { a: Vec<A>, b: Vec<String>} will fail if b is empty, but struct T { a: Vec<String>, b: Vec<String>} is ok.
#[derive(Debug, Default, Serialize, Deserialize, Clone)]
struct HwCodecConfig2 {
    #[serde(default)]
    pub config: String,
}

// ipc server process start check process once, other process get from ipc server once
// install: --server start check process, check process send to --server,  ui get from --server
// portable: ui start check process, check process send to ui
// sciter and unilink: get from ipc server
fn format_codec_candidates(codecs: &[CodecInfo]) -> String {
    codecs
        .iter()
        .map(|codec| {
            format!(
                "{}(format={:?},mc={:?},priority={},hwdevice={:?})",
                codec.name, codec.format, codec.mc_name, codec.priority, codec.hwdevice
            )
        })
        .collect::<Vec<_>>()
        .join(",")
}

fn log_codec_probe_report(context: &str, config: &HwCodecConfig) {
    let has_h264_enc = config
        .ram_encode
        .iter()
        .any(|codec| codec.format == DataFormat::H264);
    let has_h265_enc = config
        .ram_encode
        .iter()
        .any(|codec| codec.format == DataFormat::H265);
    #[cfg(target_os = "linux")]
    let has_hevc_vaapi = config
        .ram_encode
        .iter()
        .any(|codec| codec.name == "hevc_vaapi");
    log::info!(
        "hwcodec_probe {context} ram_encode=[{}] ram_decode=[{}] has_h264_enc={has_h264_enc} has_h265_enc={has_h265_enc}",
        format_codec_candidates(&config.ram_encode),
        format_codec_candidates(&config.ram_decode),
    );
    #[cfg(target_os = "linux")]
    if !has_hevc_vaapi {
        log::info!(
            "hevc_vaapi absent from hwcodec probe report (commented out in hwcodec@ec38eba Linux candidate list)"
        );
    }
}

impl HwCodecConfig {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn set(config: &str) -> ResultType<()> {
        let config: Self = serde_json::from_str(config).context("Invalid hardware codec report")?;
        log::info!(
            "Accepted hardware codec probe report: {} RAM encoder(s), {} RAM decoder(s)",
            config.ram_encode.len(),
            config.ram_decode.len()
        );
        log_codec_probe_report("accepted", &config);
        log::debug!("{config:?}");
        #[cfg(any(windows, target_os = "macos"))]
        hbb_common::config::common_store(
            &HwCodecConfig2 {
                config: serde_json::to_string_pretty(&config).unwrap_or_default(),
            },
            "_hwcodec",
        );
        *CONFIG.lock().unwrap() = Some(config);
        *CONFIG_SET_BY_IPC.lock().unwrap() = true;
        Ok(())
    }

    pub fn get() -> HwCodecConfig {
        #[cfg(target_os = "android")]
        {
            let info = crate::android::ffi::get_codec_info();
            log::info!("all codec info: {info:?}");
            struct T {
                name_prefix: &'static str,
                data_format: DataFormat,
            }
            let ts = vec![
                T {
                    name_prefix: "h264",
                    data_format: DataFormat::H264,
                },
                T {
                    name_prefix: "hevc",
                    data_format: DataFormat::H265,
                },
            ];
            let mut e = vec![];
            if let Some(info) = info {
                ts.iter().for_each(|t| {
                    let codecs: Vec<_> = info
                        .codecs
                        .iter()
                        .filter(|c| {
                            c.is_encoder
                                && c.mime_type.as_str() == get_mime_type(t.data_format)
                                && c.nv12
                                && c.hw == Some(true) //only use hardware codec
                        })
                        .collect();
                    let screen_wh = std::cmp::max(info.w, info.h);
                    let mut best = None;
                    if let Some(codec) = codecs
                        .iter()
                        .find(|c| c.max_width >= screen_wh && c.max_height >= screen_wh)
                    {
                        best = Some(codec.name.clone());
                    } else {
                        // find the max resolution
                        let mut max_area = 0;
                        for codec in codecs.iter() {
                            if codec.max_width * codec.max_height > max_area {
                                best = Some(codec.name.clone());
                                max_area = codec.max_width * codec.max_height;
                            }
                        }
                    }
                    if let Some(best) = best {
                        e.push(CodecInfo {
                            name: format!("{}_mediacodec", t.name_prefix),
                            mc_name: Some(best),
                            format: t.data_format,
                            hwdevice: hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE,
                            priority: 0,
                        });
                    }
                });
            }
            log::debug!("e: {e:?}");
            HwCodecConfig {
                ram_encode: e,
                ..Default::default()
            }
        }
        #[cfg(any(windows, target_os = "macos"))]
        {
            let config = CONFIG.lock().unwrap().clone();
            match config {
                Some(c) => c,
                None => {
                    log::info!("try load cached hwcodec config");
                    let c = hbb_common::config::common_load::<HwCodecConfig2>("_hwcodec");
                    let c: HwCodecConfig = serde_json::from_str(&c.config).unwrap_or_default();
                    let new_signature = hwcodec::common::get_gpu_signature();
                    if c.signature == new_signature {
                        log::debug!("load cached hwcodec config: {c:?}");
                        *CONFIG.lock().unwrap() = Some(c.clone());
                        c
                    } else {
                        log::info!(
                            "gpu signature changed, {} -> {}",
                            c.signature,
                            new_signature
                        );
                        HwCodecConfig::default()
                    }
                }
            }
        }
        #[cfg(target_os = "linux")]
        {
            CONFIG.lock().unwrap().clone().unwrap_or_default()
        }
        #[cfg(target_os = "ios")]
        {
            HwCodecConfig::default()
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn get_set_value() -> Option<HwCodecConfig> {
        let set = CONFIG_SET_BY_IPC.lock().unwrap().clone();
        if set {
            CONFIG.lock().unwrap().clone()
        } else {
            None
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn already_set() -> bool {
        CONFIG_SET_BY_IPC.lock().unwrap().clone()
    }

    pub fn clear(vram: bool, encode: bool) {
        log::info!("clear hwcodec config, vram: {vram}, encode: {encode}");
        #[cfg(target_os = "android")]
        crate::android::ffi::clear_codec_info();
        #[cfg(not(target_os = "android"))]
        {
            let mut c = CONFIG.lock().unwrap();
            if let Some(c) = c.as_mut() {
                if vram {
                    #[cfg(feature = "vram")]
                    if encode {
                        c.vram_encode = vec![];
                    } else {
                        c.vram_decode = vec![];
                    }
                } else {
                    if encode {
                        c.ram_encode = vec![];
                    } else {
                        c.ram_decode = vec![];
                    }
                }
            }
        }
        crate::codec::Encoder::update(crate::codec::EncodingUpdate::Check);
    }
}

pub fn check_available_hwcodec() -> String {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    hwcodec::common::setup_parent_death_signal();
    let ctx = EncodeContext {
        name: String::from(""),
        mc_name: None,
        width: 1280,
        height: 720,
        pixfmt: DEFAULT_PIXFMT,
        align: HW_STRIDE_ALIGN as _,
        kbs: 1000,
        fps: DEFAULT_FPS,
        gop: DEFAULT_GOP,
        quality: DEFAULT_HW_QUALITY,
        rc: RC_CBR,
        q: -1,
        thread_count: 4,
    };
    #[cfg(feature = "vram")]
    let vram = crate::vram::check_available_vram();
    #[cfg(feature = "vram")]
    let vram_string = vram.2;
    #[cfg(not(feature = "vram"))]
    let vram_string = "".to_owned();
    let c = HwCodecConfig {
        ram_encode: Encoder::available_encoders(ctx, Some(vram_string)),
        ram_decode: Decoder::available_decoders(),
        #[cfg(feature = "vram")]
        vram_encode: vram.0,
        #[cfg(feature = "vram")]
        vram_decode: vram.1,
        signature: hwcodec::common::get_gpu_signature(),
    };
    log_codec_probe_report("probe result", &c);
    log::debug!("{c:?}");
    serde_json::to_string(&c).unwrap_or_default()
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn start_check_process() {
    if !enable_hwcodec_option() || HwCodecConfig::already_set() {
        return;
    }
    use hbb_common::allow_err;
    use std::sync::Once;
    let f = || {
        if let Ok(exe) = std::env::current_exe() {
            if let Some(_) = exe.file_name().to_owned() {
                let arg = "--check-hwcodec-config";
                if let Ok(mut child) = std::process::Command::new(exe).arg(arg).spawn() {
                    #[cfg(windows)]
                    hwcodec::common::child_exit_when_parent_exit(child.id());
                    // wait up to 30 seconds, it maybe slow on windows startup for poorly performing machines
                    for _ in 0..30 {
                        std::thread::sleep(std::time::Duration::from_secs(1));
                        if let Ok(Some(_)) = child.try_wait() {
                            break;
                        }
                    }
                    allow_err!(child.kill());
                    std::thread::sleep(std::time::Duration::from_millis(30));
                    match child.try_wait() {
                        Ok(Some(status)) => {
                            log::info!("Check hwcodec config, exit with: {status}")
                        }
                        Ok(None) => {
                            log::info!(
                                "Check hwcodec config, status not ready yet, let's really wait"
                            );
                            let res = child.wait();
                            log::info!("Check hwcodec config, wait result: {res:?}");
                        }
                        Err(e) => {
                            log::error!("Check hwcodec config, error attempting to wait: {e}")
                        }
                    }
                    if let Some(config) = HwCodecConfig::get_set_value() {
                        log_codec_probe_report("config_snapshot", &config);
                    }
                    #[cfg(target_os = "linux")]
                    if !HwCodecConfig::already_set() {
                        log::warn!("Hardware codec probe exited without a report");
                    }
                } else {
                    log::warn!("Could not start hardware codec probe");
                }
            }
        };
    };
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        std::thread::spawn(f);
    });
}

#[cfg(test)]
mod diag_tests {
    use super::*;

    #[test]
    fn percentile_us_empty_single_and_multiple() {
        assert_eq!(percentile_us(&[], 0.50), 0);
        assert_eq!(percentile_us(&[1234], 0.50), 1234);
        assert_eq!(percentile_us(&[1234], 0.95), 1234);
        let samples = [50_000, 1000, 30_000, 10_000, 20_000];
        assert_eq!(percentile_us(&samples, 0.50), 20_000);
        assert_eq!(percentile_us(&samples, 0.95), 50_000);
    }

    #[test]
    fn sample_ring_keeps_last_256_samples() {
        let mut ring = SampleRing::new();
        for value in 1..=300u32 {
            ring.push(value);
        }
        assert_eq!(ring.values().len(), ENC_DIAG_MAX_SAMPLES);
        assert!(ring.values().contains(&45));
        assert!(ring.values().contains(&300));
        assert!(!ring.values().contains(&44));
        assert_eq!(percentile_us(ring.values(), 0.50), 172);
        assert_eq!(percentile_us(ring.values(), 0.95), 288);
    }

    #[test]
    fn enc_diag_window_flushes_after_two_seconds() {
        let start = Instant::now();
        let mut diag = HwEncDiag::new(start);
        assert!(diag
            .record(1000, 1, 1, 1000, start + Duration::from_millis(500))
            .is_none());
        assert!(diag
            .record(3000, 2, 0, 3000, start + Duration::from_millis(1500))
            .is_none());
        let summary = diag
            .record(2000, 1, 0, 2000, start + Duration::from_millis(2000))
            .unwrap();
        assert_eq!(summary.samples, 3);
        assert_eq!(summary.pkts, 4);
        assert_eq!(summary.key_frames, 1);
        assert!((summary.mean_ms - 2.0).abs() < 1e-9);
        assert!((summary.max_ms - 3.0).abs() < 1e-9);
        assert!((summary.p50_ms - 2.0).abs() < 1e-9);
        assert!((summary.p95_ms - 3.0).abs() < 1e-9);
        assert!((summary.payload_kbps - 24.0).abs() < 1e-9);
        assert!(diag
            .record(1000, 1, 0, 0, start + Duration::from_millis(2100))
            .is_none());
        let summary = diag
            .record(1000, 2, 1, 2000, start + Duration::from_millis(4100))
            .unwrap();
        assert_eq!(summary.samples, 2);
        assert_eq!(summary.pkts, 3);
        assert_eq!(summary.key_frames, 1);
        assert!((summary.mean_ms - 1.0).abs() < 1e-9);
        assert!((summary.max_ms - 1.0).abs() < 1e-9);
        assert!((summary.p50_ms - 1.0).abs() < 1e-9);
        assert!((summary.p95_ms - 1.0).abs() < 1e-9);
        assert!((summary.payload_kbps - 16.0 / 2.1).abs() < 1e-9);
    }
}
