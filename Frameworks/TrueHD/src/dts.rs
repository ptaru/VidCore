//! DTS:X uses spherical coordinates and a backwards-compatible downmix.
//! Remove the encoded folds before adding spatial feeds in Core Audio order.
use crate::{
    limiter::Limiter,
    panner::{Gains, Layout},
};
use dca::{
    FoldPlan, FoldRenderer, HdDecoder, HdError, HdFrame, SourceRole, SpatialChannel,
    SphericalPosition, XMetadata, XPresentation,
};
use std::collections::VecDeque;

// Physical angles in ascending order, with Core Audio slot numbers.
const BED: [(i32, usize); 7] = [
    (-135, 6),
    (-90, 4),
    (-30, 0),
    (0, 2),
    (30, 1),
    (90, 5),
    (135, 7),
];
const WIDE: [(i32, usize); 9] = [
    (-135, 6),
    (-90, 4),
    (-60, 8),
    (-30, 0),
    (0, 2),
    (30, 1),
    (60, 9),
    (90, 5),
    (135, 7),
];
const TOP: [(i32, usize); 4] = [(-135, 10), (-45, 8), (45, 9), (135, 11)];
const SIX_TOP: [(i32, usize); 6] = [
    (-135, 14),
    (-90, 12),
    (-45, 10),
    (45, 11),
    (90, 13),
    (135, 15),
];

fn ring(out: &mut Gains, speakers: &[(i32, usize)], azimuth: f64, level: f64, spread: f64) {
    let start = speakers[0].0 as f64;
    let angle = start + (azimuth - start).rem_euclid(360.);
    let upper = speakers.partition_point(|&(a, _)| a as f64 <= angle);
    let (lo, left) = speakers[upper - 1];
    let (hi, right) = speakers[upper % speakers.len()];
    let span = (hi - lo).rem_euclid(360) as f64;
    let phase = (angle - lo as f64) / span * std::f64::consts::FRAC_PI_2;
    for &(_, slot) in speakers {
        let direct = if slot == left {
            phase.cos()
        } else if slot == right {
            phase.sin()
        } else {
            0.
        };
        let power = (1. - spread) * direct * direct + spread / speakers.len() as f64;
        out[slot] = (level * power.sqrt()) as f32;
    }
}

fn object(layout: Layout, position: SphericalPosition) -> Gains {
    let (lower, upper): (&[_], &[_]) = match layout {
        Layout::Seven => (&BED, &TOP),
        Layout::Nine => (&WIDE, &SIX_TOP),
    };
    let mut gains = [0.; 16];
    let elevation = position.elevation_degrees().clamp(0., 90.);
    let angle = position.azimuth_degrees();
    let distance = position.distance().clamp(0., 1.);
    let height = (elevation.min(45.) * 2.).to_radians().sin() * distance.sqrt();
    let floor = (1. - height * height).max(0.);
    let diffuse = if floor > 0. {
        ((1. - distance) / floor).min(1.)
    } else {
        0.
    };
    ring(&mut gains, lower, angle, floor.sqrt(), diffuse);
    ring(
        &mut gains,
        upper,
        angle,
        height,
        ((elevation - 45.) / 45.).max(0.),
    );
    gains
}

fn fixed(layout: Layout, channel: SpatialChannel) -> Option<Gains> {
    use SpatialChannel::*;
    let index = match channel {
        TopFrontLeft => layout.count() - if layout == Layout::Seven { 4 } else { 6 },
        TopFrontRight => layout.count() - if layout == Layout::Seven { 3 } else { 5 },
        TopBackLeft => layout.count() - 2,
        TopBackRight => layout.count() - 1,
        _ => return None,
    };
    let mut gains = [0.; 16];
    gains[index] = 1.;
    Some(gains)
}

#[derive(Default)]
pub struct Decoder {
    decoder: HdDecoder,
    frame: HdFrame,
    folds: FoldRenderer,
    pub profile: Option<XPresentation>,
    previous: Vec<Gains>,
    warmup: usize,
    pending: usize,
}

impl Decoder {
    pub fn has_pending(&self) -> bool {
        self.pending > 0
    }
    pub fn render(
        &mut self,
        bytes: &[u8],
        layout: Layout,
        limiter: &mut Limiter,
        ready: &mut VecDeque<Gains>,
    ) -> Option<usize> {
        let header = dca::parse_header(bytes).ok()?;
        let n = header.samples_per_channel();
        if header.sample_rate != 48000 || n != 512 {
            return None;
        }
        let core = bytes.get(..header.frame_size)?;
        let extension = bytes.get(header.frame_size.next_multiple_of(4)..)?;
        if dca::exss_substream_size(extension)? != extension.len() {
            return None;
        }
        let frame = &mut self.frame;
        match self.decoder.decode_into(core, extension, frame) {
            Ok(()) => (),
            Err(HdError::Pending) if self.pending < 2 => {
                self.pending += 1;
                return Some(n);
            }
            Err(_) => return None,
        }
        if !frame.lossless
            || frame.sample_rate != 48000
            || frame.bed_sample_count() != n
            || frame.x_decode_error.is_some()
        {
            return None;
        }
        let profile = XPresentation::detect(frame)?;
        if self.profile.is_some_and(|p| p != profile) {
            return None;
        }
        let metadata = XMetadata::parse(&frame.x_payload, profile.feed_count()).ok()?;
        let mut plan = FoldPlan::from_metadata(&metadata);
        self.folds.apply(&mut plan, &metadata, n);
        if plan.has_unknown() {
            return None;
        }
        let mut targets = [[0.; 16]; dca::MAX_SOURCES];
        for (i, source) in metadata.sources().enumerate() {
            targets[i] = match source.role {
                SourceRole::Object { position, .. } if profile.object_feeds().contains(&i) => {
                    object(layout, position)
                }
                SourceRole::Height(channel) if profile.fixed_feeds().contains(&i) => {
                    if profile.fixed_channels()[i - profile.fixed_feeds().start] != channel {
                        return None;
                    }
                    fixed(layout, channel)?
                }
                _ => return None,
            };
        }
        let targets = &targets[..profile.feed_count()];
        // Reject unhandled bed channels instead of silently losing them.
        let mut bed = Vec::new();
        for (speaker, samples) in frame.samples.iter().enumerate() {
            let Some(samples) = samples else { continue };
            if samples.len() != n {
                return None;
            }
            let slot = match speaker {
                0 => 2,
                1 => 0,
                2 => 1,
                3 => 4,
                4 => 5,
                5 => 3,
                7 => 6,
                8 => 7,
                _ => return None,
            };
            bed.push((speaker, slot, samples));
        }
        self.profile = Some(profile);
        // Lossless decoding needs two frames of core history after random entry.
        // Hold pending frames until the extension has actually been validated.
        for _ in 0..self.pending * n {
            ready.extend(limiter.push([0.; 16]));
        }
        self.pending = 0;
        if self.warmup < 2 {
            self.warmup += 1;
            for _ in 0..n {
                ready.extend(limiter.push([0.; 16]));
            }
        } else {
            for i in 0..n {
                let mut row = [0.; 16];
                for &(speaker, slot, samples) in &bed {
                    row[slot] = plan.clean(speaker, samples[i], i, &frame.x_samples);
                }
                let progress = (i + 1) as f32 / n as f32;
                for ((old, new), pcm) in self.previous.iter().zip(targets).zip(&frame.x_samples) {
                    for j in 0..layout.count() {
                        row[j] += pcm[i] * (old[j] + progress * (new[j] - old[j]));
                    }
                }
                ready.extend(limiter.push(row));
            }
        }
        self.previous.clear();
        self.previous.extend_from_slice(targets);
        Some(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    #[ignore = "set VIDCORE_DTS_FIXTURE to a raw DTS-HD MA stream"]
    fn full_stream() {
        let bytes = std::fs::read(std::env::var("VIDCORE_DTS_FIXTURE").unwrap()).unwrap();
        for layout in [Layout::Seven, Layout::Nine] {
            let mut session = crate::Session::new(layout);
            session.dts = Some(Box::default());
            let mut offset = 0;
            let mut frames = 0;
            let mut energy = [0f64; 16];
            let mut output = vec![0f32; layout.count() * 512];
            let mut packets = 0;
            loop {
                let (ptr, len) = if offset == bytes.len() {
                    (std::ptr::null(), 0)
                } else {
                    let input = &bytes[offset..];
                    let core = dca::parse_header(input)
                        .unwrap()
                        .frame_size
                        .next_multiple_of(4);
                    let size = core + dca::exss_substream_size(&input[core..]).unwrap();
                    assert!(size <= input.len());
                    offset += size;
                    packets += 1;
                    (input.as_ptr(), size)
                };
                let count = unsafe {
                    crate::vc_thd_render(&mut session, ptr, len, output.as_mut_ptr(), 512)
                };
                assert!(count >= 0, "packet {packets}");
                frames += count;
                for row in output[..count as usize * layout.count()].chunks_exact(layout.count()) {
                    for (power, value) in energy.iter_mut().zip(row) {
                        assert!(value.is_finite() && value.abs() <= 1.);
                        *power += f64::from(*value).powi(2);
                    }
                }
                if len == 0 && count == 0 {
                    break;
                }
            }
            assert_eq!(frames, packets * 512);
            let heights = if layout == Layout::Seven { 8 } else { 10 };
            assert!(energy[heights..].iter().sum::<f64>() > 0.);
            eprintln!(
                "{layout:?} {:?} {frames} frames {energy:?}",
                session.dts.unwrap().profile
            );
        }
    }

    #[test]
    fn angular_targets_and_power() {
        for layout in [Layout::Seven, Layout::Nine] {
            for az in -360..=360 {
                for elevation in [0, 45, 90, 135, 180] {
                    let gains = object(
                        layout,
                        SphericalPosition {
                            azimuth_half_degrees: az,
                            elevation_half_degrees: elevation,
                            distance_64ths: 64,
                        },
                    );
                    assert_eq!(gains[3], 0.);
                    assert!((gains.iter().map(|v| v * v).sum::<f32>() - 1.).abs() < 1e-5);
                }
            }
            let overhead = object(
                layout,
                SphericalPosition {
                    azimuth_half_degrees: 90,
                    elevation_half_degrees: 90,
                    distance_64ths: 64,
                },
            );
            assert_eq!(
                overhead,
                fixed(layout, SpatialChannel::TopFrontRight).unwrap()
            );
        }
    }
}
