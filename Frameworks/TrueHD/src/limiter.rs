//! A single gain for the whole speaker array preserves localisation.
//! Delay by 96 frames at 48 kHz. Every peak schedules a linear
//! attack. Overlapping attacks use their minimum so a later, larger peak
//! cannot hide a nearer peak while the gain is still falling.
use crate::panner::Gains;
use std::collections::VecDeque;

const DELAY: usize = 96;
const CEILING: f32 = 0.9772372; // -0.2 dBFS including headroom for APAC overshoot
const TAPS: usize = 24;
const HALF: usize = TAPS / 2;

// Three fractional phases plus the original samples give a 4x peak estimate.
// Renormalise each Blackman-windowed sinc to preserve DC.
fn phases() -> [[f32; TAPS]; 3] {
    use std::f64::consts::PI;
    std::array::from_fn(|phase| {
        let mut taps = std::array::from_fn(|i| {
            let x = i as f64 - (HALF - 1) as f64 - (phase + 1) as f64 / 4.;
            let w = PI * x / HALF as f64;
            let window = 0.42 + 0.5 * w.cos() + 0.08 * (2. * w).cos();
            (window * (PI * x).sin() / (PI * x)) as f32
        });
        let sum: f32 = taps.iter().sum();
        for tap in &mut taps {
            *tap /= sum;
        }
        taps
    })
}

pub struct Limiter {
    filters: [[f32; TAPS]; 3],
    safe: f32,
    inspect: usize,
    finished: bool,
    pub peak: f32,
    pub minimum_gain: f64,
    queue: VecDeque<(Gains, f64)>,
    gain: f64,
    release: f64,
}
impl Default for Limiter {
    fn default() -> Self {
        let filters = phases();
        // Triangle inequality bounds every reconstructed value when all
        // samples in the support are below this threshold.
        let bound = filters
            .iter()
            .map(|phase| phase.iter().map(|v| v.abs()).sum::<f32>())
            .fold(1., f32::max);
        Self {
            filters,
            safe: CEILING / bound,
            inspect: 0,
            finished: false,
            peak: 0.,
            minimum_gain: 1.,
            queue: VecDeque::with_capacity(DELAY + 1),
            gain: 1.,
            release: (-1f64 / 4800.).exp(),
        }
    }
}
impl Limiter {
    pub fn push(&mut self, row: Gains) -> Option<Gains> {
        let peak = row.iter().fold(0f32, |m, s| m.max(s.abs()));
        self.peak = self.peak.max(peak);
        self.queue.push_back((row, 1.));
        if peak > CEILING {
            self.attack(peak, 0);
        }
        if peak > self.safe {
            self.inspect = TAPS;
        }
        if self.inspect > 0 {
            self.interpolate(0);
            self.inspect -= 1;
        }
        if self.queue.len() > DELAY {
            self.emit()
        } else {
            None
        }
    }

    fn attack(&mut self, peak: f32, hold: usize) {
        let ceiling = f64::from(CEILING) / f64::from(peak);
        let delta = (1. - ceiling) / (DELAY - hold) as f64;
        for (i, (_, limit)) in self.queue.iter_mut().rev().enumerate() {
            *limit = limit.min(ceiling + delta * i.saturating_sub(hold) as f64);
        }
    }

    fn interpolate(&mut self, zeros: usize) {
        let mut sums = [[0f32; 16]; 3];
        for (k, (row, _)) in self.queue.iter().rev().take(TAPS - zeros).enumerate() {
            for (sum, filter) in sums.iter_mut().zip(&self.filters) {
                let tap = filter[TAPS - 1 - zeros - k];
                for (value, sample) in sum.iter_mut().zip(row) {
                    *value += tap * sample;
                }
            }
        }
        let peak = sums.iter().flatten().fold(0f32, |m, s| m.max(s.abs()));
        // Keep both endpoints of the reconstructed interval at the same limit.
        if peak > CEILING {
            self.attack(peak, HALF - zeros);
        }
    }

    pub fn drain(&mut self) -> Option<Gains> {
        if !self.finished {
            for zeros in 1..=HALF.min(self.inspect) {
                self.interpolate(zeros);
            }
            self.finished = true;
        }
        self.emit()
    }

    fn emit(&mut self) -> Option<Gains> {
        let (row, ceiling) = self.queue.pop_front()?;
        let released = 1. - (1. - self.gain) * self.release;
        self.gain = ceiling.min(if released > 1. - 1e-8 { 1. } else { released });
        self.minimum_gain = self.minimum_gain.min(self.gain);
        if self.gain == 1. {
            return Some(row);
        }
        Some(row.map(|v| (v as f64 * self.gain) as f32))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn catches_intersample_overload_and_preserves_quiet_audio() {
        let mut limiter = Limiter::default();
        let mut output = Vec::new();
        for i in 0..4800 {
            // 8 kHz. The sample peak is below the limit, the sine peak is 1.12.
            let value = 1.12 * (std::f64::consts::PI * i as f64 / 3.).sin() as f32;
            assert!(value.abs() < CEILING);
            output.extend(limiter.push([value; 16]));
        }
        output.extend(std::iter::from_fn(|| limiter.drain()));
        assert_eq!(output.len(), 4800);
        for row in &output[100..4700] {
            assert!(row[0].abs() / 0.8660254 < 0.99);
        }
        let mut quiet = Limiter::default();
        for _ in 0..200 {
            if let Some(row) = quiet.push([0.25; 16]) {
                assert_eq!(row, [0.25; 16]);
            }
        }
    }

    #[test]
    fn larger_peak_does_not_mask_nearer_overload() {
        let mut limiter = Limiter::default();
        for i in 0..240 {
            let peak = match i {
                100 => 2.,
                180 => 4.,
                _ => 0.1,
            };
            if let Some(row) = limiter.push([peak; 16]) {
                assert!(row[0] <= CEILING);
            }
        }
    }
    #[test]
    fn linked_attack_and_tail() {
        let mut limiter = Limiter::default();
        let mut out = Vec::new();
        for i in 0..400 {
            let mut row = [0.125; 16];
            if i == 150 || i == 399 {
                row[15] = 4.;
                row[0] = -2.;
            }
            out.extend(limiter.push(row));
        }
        assert_eq!(out.len(), 400 - DELAY);
        while let Some(row) = limiter.drain() {
            out.push(row);
        }
        assert_eq!(out.len(), 400);
        assert_eq!(out[0][0], 0.125);
        assert!(out[149][1] < out[100][1]);
        assert!(out[200][1] > out[150][1]);
        for i in [150, 399] {
            assert_eq!(out[i][15], CEILING);
            assert_eq!(out[i][0] * (-2.), out[i][15]);
        }
    }
}
