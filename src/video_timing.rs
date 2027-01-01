use std::{
    sync::OnceLock,
    time::{Duration, Instant},
};

pub(crate) const ENV_KEY: &str = "RUSTDESK_VIDEO_TIMING";
const MAX_SAMPLES: usize = 256;

pub(crate) fn enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    *ENABLED.get_or_init(|| std::env::var(ENV_KEY).as_deref() == Ok("1"))
}

pub(crate) fn begin() -> Option<Instant> {
    enabled().then(Instant::now)
}

#[derive(Clone, Default)]
pub(crate) struct Stage {
    started: Option<Instant>,
    samples: u32,
    total: Duration,
    max: Duration,
    ring: SampleRing,
}

#[derive(Clone)]
struct SampleRing {
    buf: [u32; MAX_SAMPLES],
    next: usize,
    len: usize,
}

impl Default for SampleRing {
    fn default() -> Self {
        Self {
            buf: [0; MAX_SAMPLES],
            next: 0,
            len: 0,
        }
    }
}

impl SampleRing {
    fn push(&mut self, value: u32) {
        self.buf[self.next] = value;
        self.next = (self.next + 1) % MAX_SAMPLES;
        if self.len < MAX_SAMPLES {
            self.len += 1;
        }
    }

    fn values(&self) -> &[u32] {
        &self.buf[..self.len]
    }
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

impl Stage {
    pub(crate) fn finish(&mut self, name: &str, id: usize, started: Option<Instant>) {
        if let Some(started) = started {
            self.record(name, id, started.elapsed());
        }
    }

    pub(crate) fn record(&mut self, name: &str, id: usize, elapsed: Duration) {
        let now = Instant::now();
        let started = *self.started.get_or_insert(now);
        self.samples += 1;
        self.total += elapsed;
        self.max = self.max.max(elapsed);
        self.ring
            .push(elapsed.as_micros().min(u32::MAX as u128) as u32);
        if now.duration_since(started) >= Duration::from_secs(2) {
            let p50_ms = f64::from(percentile_us(self.ring.values(), 0.50)) / 1000.0;
            let p95_ms = f64::from(percentile_us(self.ring.values(), 0.95)) / 1000.0;
            hbb_common::log::info!(
                "video_timing stage={name} id={id} samples={} mean_ms={:.3} max_ms={:.3} p50_ms={:.3} p95_ms={:.3}",
                self.samples,
                self.total.as_secs_f64() * 1000.0 / f64::from(self.samples),
                self.max.as_secs_f64() * 1000.0,
                p50_ms,
                p95_ms,
            );
            *self = Self::default();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn percentile_us_empty_returns_zero() {
        assert_eq!(percentile_us(&[], 0.50), 0);
        assert_eq!(percentile_us(&[], 0.95), 0);
    }

    #[test]
    fn percentile_us_single_sample() {
        assert_eq!(percentile_us(&[4200], 0.50), 4200);
        assert_eq!(percentile_us(&[4200], 0.95), 4200);
    }

    #[test]
    fn percentile_us_multiple_samples() {
        let samples = [50_000, 1000, 30_000, 10_000, 20_000];
        assert_eq!(percentile_us(&samples, 0.50), 20_000);
        assert_eq!(percentile_us(&samples, 0.95), 50_000);
    }

    #[test]
    fn sample_ring_caps_at_256_and_overwrites_oldest() {
        let mut ring = SampleRing::default();
        for value in 1..=300u32 {
            ring.push(value);
        }
        assert_eq!(ring.values().len(), MAX_SAMPLES);
        assert!(ring.values().contains(&45));
        assert!(ring.values().contains(&256));
        assert!(ring.values().contains(&300));
        assert!(!ring.values().contains(&44));
        assert_eq!(percentile_us(ring.values(), 0.50), 172);
        assert_eq!(percentile_us(ring.values(), 0.95), 288);
    }
}
