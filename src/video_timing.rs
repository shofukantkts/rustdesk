use std::{
    sync::OnceLock,
    time::{Duration, Instant},
};

pub(crate) const ENV_KEY: &str = "RUSTDESK_VIDEO_TIMING";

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
        if now.duration_since(started) >= Duration::from_secs(2) {
            hbb_common::log::info!(
                "video_timing stage={name} id={id} samples={} mean_ms={:.3} max_ms={:.3}",
                self.samples,
                self.total.as_secs_f64() * 1000.0 / f64::from(self.samples),
                self.max.as_secs_f64() * 1000.0,
            );
            *self = Self::default();
        }
    }
}
