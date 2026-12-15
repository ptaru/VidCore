//! One streaming decoder per playback worker. Output order is Core Audio Atmos 7.1.4.
use std::{
    collections::VecDeque,
    panic::{catch_unwind, AssertUnwindSafe},
};
mod dts;
mod limiter;
mod panner;
use limiter::Limiter;
use panner::{Gains, Layout, Panner};
use truehd::{process::stream::StreamDecoder, structs::oamd::ObjectAudioMetadataPayload};
type Mix = [Gains; 16];

struct Update {
    at: u64,
    ramp: u16,
    target: Mix,
    beds: usize,
    channels: usize,
}
#[derive(Default)]
struct Scene {
    pending: VecDeque<Update>,
    gains: Mix,
    target: Mix,
    remaining: u32,
    beds: usize,
    channels: usize,
    initialised: bool,
}
impl Scene {
    fn schedule(
        &mut self,
        panner: &Panner,
        time: u64,
        channels: usize,
        md: &ObjectAudioMetadataPayload,
    ) -> Option<()> {
        let assignment = &md.program_assignment;
        if md.object_count != channels
            || assignment.num_isf_objects != 0
            || assignment.b_bed_chan_distribute
            || assignment.bed_assignment.len() > 1
            || md.bed_object_element.is_some()
            || md
                .trim_element
                .as_ref()
                .is_some_and(|t| t.warp_mode > 1 || t.global_trim_mode == 3)
        {
            return None;
        }
        let beds: Vec<_> = assignment
            .bed_assignment
            .iter()
            .flat_map(|b| b.to_index_vec())
            .collect();
        let element = md.object_element.as_ref()?;
        let positions = md.get_damf_pos();
        for (k, block) in element.md_update_info.block_update_info.iter().enumerate() {
            let at = time
                + md.evo_sample_offset
                + element.md_update_info.sample_offset as u64
                + 32 * u64::from(block.block_offset_factor_bits);
            if at > time + 4800 || self.pending.len() >= 64 {
                return None;
            }
            let mut target = [[0.; 16]; 16];
            for (i, row) in target.iter_mut().enumerate().take(channels) {
                let info = element.object_data.get(i)?.get(k)?;
                let db = info.object_basic_info.object_gain;
                if info.b_object_not_active || db == i8::MIN {
                    continue;
                }
                let gain = 10f32.powf(db as f32 / 20.);
                let direction = if let Some(&label) = beds.get(i) {
                    panner.layout.bed(label)?
                } else {
                    let render = &info.object_render_info;
                    if render.b_object_distance_specified
                        && render.distance_factor.is_some_and(|d| d > 1.)
                    {
                        return None;
                    }
                    let divergence = md
                        .extended_object_element
                        .as_ref()
                        .and_then(|ext| ext.object_div_block.get(i))
                        .and_then(|blocks| blocks.get(k))
                        .map_or(0., |b| b.object_divergence);
                    panner.object(
                        *positions.get(i)?.get(k)?,
                        render,
                        divergence,
                        md.trim_element.as_ref(),
                        i,
                    )
                };
                *row = direction.map(|v| v * gain);
            }
            let index = self.pending.partition_point(|u| u.at <= at);
            self.pending.insert(
                index,
                Update {
                    at,
                    ramp: block.ramp_duration,
                    beds: beds.len(),
                    channels,
                    target,
                },
            );
        }
        Some(())
    }

    fn render(&mut self, time: u64, pcm: &[i32], out: &mut Gains) {
        while self.pending.front().is_some_and(|u| u.at <= time) {
            let u = self.pending.pop_front().unwrap();
            self.target = u.target;
            self.beds = u.beds;
            self.channels = u.channels;
            self.remaining = if self.initialised {
                u32::from(u.ramp) + 1
            } else {
                0
            };
            if self.remaining == 0 {
                self.gains = u.target
            }
            self.initialised = true;
        }
        out.fill(0.);
        for (i, &sample) in pcm.iter().enumerate() {
            let s = sample as f32 / 8388608.;
            for (j, value) in out.iter_mut().enumerate() {
                let gain = &mut self.gains[i][j];
                if self.remaining > 0 {
                    *gain += (self.target[i][j] - *gain) / self.remaining as f32;
                }
                *value += s * *gain;
            }
        }
        self.remaining = self.remaining.saturating_sub(1);
    }
}

#[repr(C)]
#[derive(Default)]
pub struct SpatialMetrics {
    peak: f64,
    reduction: f64,
    energy: f64,
    height_energy: f64,
    active_objects: usize,
    objects: usize,
}

pub struct Session {
    dts: Option<Box<dts::Decoder>>,
    decoder: StreamDecoder,
    panner: Panner,
    scene: Scene,
    limiter: Limiter,
    // After a random entry, retain PCM until the first metadata update.
    startup: VecDeque<[i32; 16]>,
    ready: VecDeque<Gains>,
    lost: usize,
    concealed: usize,
    recovery_events: usize,
    longest_loss: usize,
    normalise_dialogue: bool,
    dialogue_gain: f32,
    metrics: SpatialMetrics,
    meter_frames: usize,
}

const UNIT: usize = 40;
const MAX_LOSS: usize = 128;
impl Session {
    fn new(layout: Layout) -> Self {
        Self {
            dts: None,
            decoder: StreamDecoder::new(Default::default()),
            panner: Panner::new(layout),
            scene: Scene::default(),
            limiter: Limiter::default(),
            startup: VecDeque::new(),
            ready: VecDeque::with_capacity(UNIT),
            lost: 0,
            concealed: 0,
            recovery_events: 0,
            longest_loss: 0,
            normalise_dialogue: false,
            dialogue_gain: 1.,
            metrics: SpatialMetrics::default(),
            meter_frames: 0,
        }
    }

    fn mix(&mut self, time: u64, pcm: &[i32]) {
        let mut output = [0.; 16];
        self.scene.render(time, pcm, &mut output);
        for sample in &mut output {
            *sample *= self.dialogue_gain;
        }
        self.ready.extend(self.limiter.push(output));
    }

    fn conceal(&mut self) -> Option<()> {
        if !self.scene.initialised || self.lost >= MAX_LOSS {
            return None;
        }
        self.recovery_events += usize::from(self.lost == 0);
        self.lost += 1;
        self.longest_loss = self.longest_loss.max(self.lost * UNIT);
        self.concealed += UNIT;
        for _ in 0..UNIT {
            self.ready.extend(self.limiter.push([0.; 16]));
        }
        Some(())
    }

    fn decode(&mut self, bytes: &[u8]) -> Option<()> {
        let major = bytes.get(4..8) == Some(&[0xf8, 0x72, 0x6f, 0xba]);
        if self.lost > 0 {
            if !major {
                return self.conceal();
            }
            self.decoder.reset();
            self.scene = Scene::default();
            self.lost = 0;
        }
        let length = bytes
            .get(..2)
            .map(|b| (usize::from(b[0] & 15) * 256 + usize::from(b[1])) * 2);
        if length != Some(bytes.len()) || bytes.len() < 8 {
            return self.conceal();
        }
        let Ok(frames) = self.decoder.push_bytes(bytes) else {
            return self.conceal();
        };
        let [frame] = frames.as_slice() else {
            return self.conceal();
        };
        let p = frame.presentations.get(3)?;
        let a = p.decoded;
        if a.is_duplicate {
            return Some(());
        }
        if a.sampling_frequency != 48000
            || a.sample_length > UNIT
            || !(1..=16).contains(&a.channel_count)
        {
            return None;
        }
        if major && self.normalise_dialogue {
            use truehd::{
                process::parse::ParserState, structs::sync::MajorSyncInfo,
                utils::bitstream_io::BsIoSliceReader,
            };
            let mut reader = BsIoSliceReader::from_slice(&bytes[4..]);
            let sync = MajorSyncInfo::read(&mut ParserState::default(), &mut reader).ok();
            let level = sync
                .as_ref()
                .and_then(|sync| sync.channel_meaning.fba())
                .and_then(|meaning| meaning.extra_channel_meaning.as_ref())
                .map_or(0, |extra| extra.sixteench_dialogue_norm);
            self.dialogue_gain = if level == 0 {
                1.
            } else {
                10f32.powf((f32::from(level) - 31.) / 20.)
            };
        }
        // A TrueHD terminator can mark trailing samples as padding.
        let samples = a.pcm_data.get(..a.sample_length)?;
        let start = p.position.absolute_sample;
        for md in &a.oamd {
            self.scene
                .schedule(&self.panner, start, a.channel_count, md)?;
        }
        if !self.scene.initialised {
            let Some(first) = self.scene.pending.front() else {
                if self.startup.len() >= UNIT * MAX_LOSS {
                    return None;
                }
                self.startup.extend(samples);
                return Some(());
            };
            self.scene.gains = first.target;
            self.scene.initialised = true;
            let mut at = start.saturating_sub(self.startup.len() as u64);
            while let Some(row) = self.startup.pop_front() {
                self.mix(at, &row[..a.channel_count]);
                at += 1;
            }
        }
        for (i, row) in samples.iter().enumerate() {
            self.mix(start + i as u64, &row[..a.channel_count]);
        }
        Some(())
    }

    fn copy(&mut self, output: &mut [f32]) -> i32 {
        let count = self.panner.layout.count();
        let mut written = 0;
        for dst in output.chunks_exact_mut(count) {
            let Some(row) = self.ready.pop_front() else {
                break;
            };
            dst.copy_from_slice(&row[..count]);
            if self.meter_frames > 0 {
                self.meter_frames -= 1;
                let height_start = if count == 12 { 8 } else { 10 };
                for (i, value) in dst.iter().enumerate() {
                    let energy = f64::from(*value).powi(2);
                    self.metrics.energy += energy;
                    if i >= height_start {
                        self.metrics.height_energy += energy;
                    }
                }
            }
            written += 1;
        }
        written
    }
}

#[no_mangle]
pub extern "C" fn vc_thd_create(channels: u32) -> *mut Session {
    create_session(channels, false)
}

#[no_mangle]
pub extern "C" fn vc_dts_create(channels: u32) -> *mut Session {
    create_session(channels, true)
}

fn create_session(channels: u32, dts: bool) -> *mut Session {
    let layout = match channels {
        12 => Layout::Seven,
        16 => Layout::Nine,
        _ => return std::ptr::null_mut(),
    };
    catch_unwind(|| {
        let mut session = Box::new(Session::new(layout));
        if dts {
            session.dts = Some(Box::default());
        }
        Box::into_raw(session)
    })
    .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// The worker owns the session exclusively. Read and rearm the meter on
/// demand. Stop measuring after half a second if polling ceases.
#[no_mangle]
pub unsafe extern "C" fn vc_thd_metrics(session: *mut Session) -> SpatialMetrics {
    let Some(s) = session.as_mut() else {
        return SpatialMetrics::default();
    };
    s.meter_frames = 24_000;
    let mut metrics = std::mem::take(&mut s.metrics);
    metrics.peak = f64::from(s.limiter.peak);
    metrics.reduction = -20. * s.limiter.minimum_gain.log10();
    if let Some(dts) = &s.dts {
        metrics.objects = dts.profile.map_or(0, |p| p.object_feeds().len());
        metrics.active_objects = metrics.objects;
        return metrics;
    }
    let scene = &s.scene;
    metrics.objects = scene.channels.saturating_sub(scene.beds);
    metrics.active_objects = scene
        .target
        .iter()
        .take(scene.channels)
        .skip(scene.beds)
        .filter(|row| row.iter().any(|g| *g != 0.))
        .count();
    metrics
}

/// # Safety
/// Exclusive live session before submitting any input.
#[no_mangle]
pub unsafe extern "C" fn vc_thd_normalise_dialogue(session: *mut Session) {
    if let Some(session) = session.as_mut() {
        session.normalise_dialogue = true;
    }
}

/// # Safety
/// The owning thread must provide a live session or null.
#[no_mangle]
pub unsafe extern "C" fn vc_thd_recovery_events(session: *const Session) -> usize {
    session.as_ref().map_or(0, |s| s.recovery_events)
}

/// # Safety
/// The owning thread must provide a live session or null.
#[no_mangle]
pub unsafe extern "C" fn vc_thd_longest_loss(session: *const Session) -> usize {
    session.as_ref().map_or(0, |s| s.longest_loss)
}

/// # Safety
/// Exclusive live handle, one access unit and space for capacity * channels floats.
/// Null input drains the tail. Discard the session after any error.
#[no_mangle]
pub unsafe extern "C" fn vc_thd_render(
    session: *mut Session,
    bytes: *const u8,
    len: usize,
    out: *mut f32,
    capacity: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let s = session.as_mut()?;
        if out.is_null()
            || !(UNIT..=8192).contains(&capacity)
            || len > if s.dts.is_some() { 65536 } else { 8190 }
        {
            return None;
        }
        if bytes.is_null() {
            if len != 0 || !s.scene.initialised || s.dts.as_ref().is_some_and(|d| d.has_pending()) {
                return None;
            }
            while let Some(row) = s.limiter.drain() {
                s.ready.push_back(row)
            }
        } else {
            let data = std::slice::from_raw_parts(bytes, len);
            if let Some(dts) = s.dts.as_mut() {
                if capacity < 512 {
                    return None;
                }
                dts.render(data, s.panner.layout, &mut s.limiter, &mut s.ready)?;
                s.scene.initialised = dts.profile.is_some();
            } else {
                s.decode(data)?;
            }
        }
        Some(s.copy(std::slice::from_raw_parts_mut(
            out,
            capacity * s.panner.layout.count(),
        )))
    }))
    .ok()
    .flatten()
    .unwrap_or(-1)
}

/// # Safety
/// The handle is live and no other call accesses it.
#[no_mangle]
pub unsafe extern "C" fn vc_thd_concealed(session: *const Session) -> usize {
    session.as_ref().map_or(0, |s| s.concealed)
}

/// # Safety
/// Called exactly once for a live handle after its final render.
#[no_mangle]
pub unsafe extern "C" fn vc_thd_destroy(session: *mut Session) {
    if !session.is_null() {
        drop(Box::from_raw(session))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounded_loss() {
        let mut stream = Session::new(Layout::Nine);
        assert!(stream.decode(&[0; 8]).is_none());
        stream.scene.initialised = true;
        for _ in 0..MAX_LOSS {
            stream.decode(&[0; 8]).unwrap();
        }
        assert_eq!(stream.concealed, MAX_LOSS * UNIT);
        assert_eq!(stream.recovery_events, 1);
        assert_eq!(stream.longest_loss, MAX_LOSS * UNIT);
        assert!(stream.decode(&[0; 8]).is_none());
        assert!(stream.ready.iter().flatten().all(|v| *v == 0.));
    }
    #[test]
    fn diagnostics_exclude_beds_and_reset_window_energy() {
        for layout in [Layout::Seven, Layout::Nine] {
            let mut stream = Session::new(layout);
            stream.scene.channels = 4;
            stream.scene.beds = 2;
            stream.scene.target[0][0] = 1.;
            stream.scene.target[2][1] = 1.;
            let initial = unsafe { vc_thd_metrics(&mut stream) };
            assert_eq!((initial.active_objects, initial.objects), (1, 2));
            let mut row = [0.; 16];
            row[0] = 0.5;
            row[layout.count() - 1] = 0.5;
            stream.ready.push_back(row);
            assert_eq!(stream.copy(&mut [0.; 16]), 1);
            let measured = unsafe { vc_thd_metrics(&mut stream) };
            assert_eq!(measured.energy, 0.5);
            assert_eq!(measured.height_energy, 0.25);
            assert_eq!(unsafe { vc_thd_metrics(&mut stream) }.energy, 0.);
        }
    }

    #[test]
    fn inclusive_ramp() {
        let mut scene = Scene::default();
        for (at, value) in [(0, 1.), (2, 0.)] {
            scene.pending.push_back(Update {
                at,
                ramp: 1,
                beds: 0,
                channels: 1,
                target: [[value; 16]; 16],
            });
        }
        let mut out = [0.; 16];
        for (t, expected) in [0.5, 0.5, 0.25, 0.].into_iter().enumerate() {
            scene.render(t as u64, &[4194304], &mut out);
            assert_eq!(out[0], expected);
        }
    }
}
