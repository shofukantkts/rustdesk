use std::sync::OnceLock;

const DIAG_WINDOW_CAPACITY: usize = 256;

pub fn enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    *ENABLED.get_or_init(|| {
        std::env::var("RUSTDESK_VIDEO_DIAG").as_deref() == Ok("1")
    })
}

#[derive(Clone)]
pub struct DiagWindow {
    samples: [f64; DIAG_WINDOW_CAPACITY],
    len: usize,
    next: usize,
}

impl Default for DiagWindow {
    fn default() -> Self {
        Self::new()
    }
}

impl DiagWindow {
    pub const CAPACITY: usize = DIAG_WINDOW_CAPACITY;

    pub const fn new() -> Self {
        Self {
            samples: [0.0; DIAG_WINDOW_CAPACITY],
            len: 0,
            next: 0,
        }
    }

    pub fn push(&mut self, value: f64) {
        self.samples[self.next] = value;
        self.next = (self.next + 1) % DIAG_WINDOW_CAPACITY;
        if self.len < DIAG_WINDOW_CAPACITY {
            self.len += 1;
        }
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn clear(&mut self) {
        self.len = 0;
        self.next = 0;
    }

    pub fn mean_ms(&self) -> f64 {
        if self.len == 0 {
            return 0.0;
        }
        let mut total = 0.0;
        for sample in &self.samples[..self.len] {
            total += *sample;
        }
        total / self.len as f64
    }

    pub fn max_ms(&self) -> f64 {
        let mut max = 0.0;
        for sample in &self.samples[..self.len] {
            if *sample > max {
                max = *sample;
            }
        }
        max
    }

    pub fn p50_ms(&self) -> f64 {
        self.percentile_ms(0.50)
    }

    pub fn p95_ms(&self) -> f64 {
        self.percentile_ms(0.95)
    }

    pub fn percentile_ms(&self, quantile: f64) -> f64 {
        if self.len == 0 {
            return 0.0;
        }
        let mut sorted = [0.0; DIAG_WINDOW_CAPACITY];
        sorted[..self.len].copy_from_slice(&self.samples[..self.len]);
        let sorted = &mut sorted[..self.len];
        sorted.sort_by(|a, b| a.total_cmp(b));
        let quantile = if quantile.is_finite() {
            quantile.clamp(0.0, 1.0)
        } else {
            0.0
        };
        let rank = (quantile * self.len as f64).ceil() as usize;
        let index = rank.saturating_sub(1).min(self.len - 1);
        sorted[index]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diag_window_empty_returns_zero() {
        let window = DiagWindow::new();
        assert!(window.is_empty());
        assert_eq!(window.len(), 0);
        assert_eq!(window.mean_ms(), 0.0);
        assert_eq!(window.max_ms(), 0.0);
        assert_eq!(window.p50_ms(), 0.0);
        assert_eq!(window.p95_ms(), 0.0);
    }

    #[test]
    fn diag_window_mean_and_max() {
        let mut window = DiagWindow::new();
        for value in [1.0, 2.0, 3.0, 4.0] {
            window.push(value);
        }
        assert_eq!(window.len(), 4);
        assert_eq!(window.mean_ms(), 2.5);
        assert_eq!(window.max_ms(), 4.0);
    }

    #[test]
    fn diag_window_percentiles_nearest_rank() {
        let mut window = DiagWindow::new();
        for value in 1..=100 {
            window.push(value as f64);
        }
        assert_eq!(window.p50_ms(), 50.0);
        assert_eq!(window.p95_ms(), 95.0);
        assert_eq!(window.percentile_ms(0.0), 1.0);
        assert_eq!(window.percentile_ms(1.0), 100.0);
    }

    #[test]
    fn diag_window_is_fixed_capacity_and_drops_oldest() {
        let mut window = DiagWindow::new();
        for value in 0..300 {
            window.push(value as f64);
        }
        assert_eq!(window.len(), DiagWindow::CAPACITY);
        assert_eq!(window.len(), 256);
        assert_eq!(window.max_ms(), 299.0);
        assert_eq!(window.mean_ms(), 171.5);
        assert_eq!(window.p50_ms(), 171.0);
        assert_eq!(window.p95_ms(), 287.0);
    }

    #[test]
    fn diag_window_clear_and_single_sample() {
        let mut window = DiagWindow::new();
        window.push(7.25);
        assert_eq!(window.mean_ms(), 7.25);
        assert_eq!(window.max_ms(), 7.25);
        assert_eq!(window.p50_ms(), 7.25);
        assert_eq!(window.p95_ms(), 7.25);
        window.clear();
        assert!(window.is_empty());
        assert_eq!(window.mean_ms(), 0.0);
        window.push(3.5);
        assert_eq!(window.len(), 1);
        assert_eq!(window.mean_ms(), 3.5);
        assert_eq!(window.max_ms(), 3.5);
        assert_eq!(window.p50_ms(), 3.5);
        assert_eq!(window.p95_ms(), 3.5);
    }
}
