//! A playback deck: a track decoded into a RAM buffer plus lock-free controls.
//!
//! The whole track is held in memory as stereo interleaved `f32` at the engine
//! (device) sample rate, so the audio callback reads it 1:1 with sample-accurate
//! random access — exactly what cue/loop/scratch need later. Sample-rate
//! conversion happens once at load time with a windowed-sinc resampler
//! (`rubato`), keeping the realtime path untouched.

use std::path::Path;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64};
use std::sync::Arc;

use arc_swap::ArcSwapOption;

/// EQ band indices into [`Deck::eq`].
pub const EQ_LOW: usize = 0;
pub const EQ_MID: usize = 1;
pub const EQ_HIGH: usize = 2;

/// A fully decoded, engine-rate, stereo track ready for sample-accurate playback.
pub struct Track {
    /// Interleaved stereo samples at `sample_rate`.
    pub samples: Vec<f32>,
    /// Frame count (samples.len() / 2).
    pub frames: u64,
    /// Engine/device sample rate the samples are stored at.
    pub sample_rate: u32,
    pub name: String,
    pub analysis: djinn_dsp::Analysis,
}

impl Track {
    pub fn duration_secs(&self) -> f32 {
        self.frames as f32 / self.sample_rate as f32
    }
}

/// Playhead fixed-point format: Q32.32 (integer frame . fractional position).
/// Fractional precision is what makes varispeed (pitch) playback possible while
/// keeping the playhead a single atomic u64.
pub const FP_SHIFT: u32 = 32;
pub const FP_ONE: u64 = 1 << FP_SHIFT;

/// One deck. Cheap to read from the audio thread; writes come from control.
pub struct Deck {
    track: ArcSwapOption<Track>,
    pub playing: AtomicBool,
    gain_bits: AtomicU32,
    /// Input trim (pre-EQ gain), 0..=2 where 1 is unity.
    trim_bits: AtomicU32,
    /// Pitch as a playback-rate offset: rate = 1 + pitch. ±0.5 hard bounds.
    pitch_bits: AtomicU32,
    /// Key lock (master tempo): keep musical key constant under pitch changes.
    pub keylock: AtomicBool,
    /// Isolator band gains (low/mid/high), each 0..=2 where 1 is flat.
    eq_bits: [AtomicU32; 3],
    /// Current playhead as a Q32.32 frame index into the loaded track.
    playhead: AtomicU64,
}

impl Deck {
    pub fn new() -> Self {
        Self {
            track: ArcSwapOption::from(None),
            playing: AtomicBool::new(false),
            gain_bits: AtomicU32::new(0.8f32.to_bits()),
            trim_bits: AtomicU32::new(1.0f32.to_bits()),
            pitch_bits: AtomicU32::new(0.0f32.to_bits()),
            keylock: AtomicBool::new(false),
            eq_bits: std::array::from_fn(|_| AtomicU32::new(1.0f32.to_bits())),
            playhead: AtomicU64::new(0),
        }
    }

    pub fn load(&self, track: Arc<Track>) {
        self.playhead.store(0, Relaxed);
        self.track.store(Some(track));
    }

    /// Snapshot of the loaded track (a cheap Arc clone), or None.
    pub fn track(&self) -> Option<Arc<Track>> {
        self.track.load_full()
    }

    pub fn gain(&self) -> f32 {
        f32::from_bits(self.gain_bits.load(Relaxed))
    }
    pub fn set_gain(&self, g: f32) {
        self.gain_bits.store(g.clamp(0.0, 1.0).to_bits(), Relaxed);
    }

    /// Input trim (pre-EQ), 1 = unity.
    pub fn trim(&self) -> f32 {
        f32::from_bits(self.trim_bits.load(Relaxed))
    }
    pub fn set_trim(&self, t: f32) {
        self.trim_bits.store(t.clamp(0.0, 2.0).to_bits(), Relaxed);
    }

    /// Pitch offset: playback rate = 1 + pitch.
    pub fn pitch(&self) -> f32 {
        f32::from_bits(self.pitch_bits.load(Relaxed))
    }
    pub fn set_pitch(&self, p: f32) {
        self.pitch_bits.store(p.clamp(-0.5, 0.5).to_bits(), Relaxed);
    }

    /// Current (low, mid, high) isolator gains.
    pub fn eq(&self) -> [f32; 3] {
        std::array::from_fn(|i| f32::from_bits(self.eq_bits[i].load(Relaxed)))
    }
    pub fn set_eq(&self, band: usize, value: f32) {
        if let Some(bits) = self.eq_bits.get(band) {
            bits.store(value.clamp(0.0, 2.0).to_bits(), Relaxed);
        }
    }

    /// Playhead as a whole frame index.
    pub fn playhead(&self) -> u64 {
        self.playhead.load(Relaxed) >> FP_SHIFT
    }
    pub fn set_playhead(&self, frame: u64) {
        self.playhead.store(frame << FP_SHIFT, Relaxed);
    }
    /// Raw Q32.32 playhead — audio-thread use.
    pub fn playhead_fp(&self) -> u64 {
        self.playhead.load(Relaxed)
    }
    pub fn set_playhead_fp(&self, fp: u64) {
        self.playhead.store(fp, Relaxed);
    }

    pub fn position_secs(&self) -> f32 {
        match self.track() {
            Some(t) => self.playhead() as f32 / t.sample_rate as f32,
            None => 0.0,
        }
    }

    pub fn seek_secs(&self, secs: f32) {
        if let Some(t) = self.track() {
            let frame = (secs.max(0.0) * t.sample_rate as f32) as u64;
            self.set_playhead(frame.min(t.frames));
        }
    }
}

impl Default for Deck {
    fn default() -> Self {
        Self::new()
    }
}

/// Decode a file, analyze it, and convert to engine-rate stereo. CPU-heavy —
/// call from a blocking task, not the audio thread.
pub fn build_track(path: impl AsRef<Path>, name: String, engine_sr: u32) -> Result<Track, String> {
    let decoded = djinn_dsp::decode::decode_file(path)?;

    // Analyze on the *original* decoded audio (any rate/layout).
    let analysis = djinn_dsp::analyze_interleaved(
        &decoded.samples,
        decoded.channels,
        decoded.sample_rate,
        &djinn_dsp::Options::default(),
    );

    // To engine rate + stereo.
    let stereo = to_stereo(&decoded.samples, decoded.channels);
    let samples = if decoded.sample_rate == engine_sr {
        stereo
    } else {
        resample_stereo(&stereo, decoded.sample_rate, engine_sr)?
    };
    let frames = (samples.len() / 2) as u64;

    Ok(Track {
        samples,
        frames,
        sample_rate: engine_sr,
        name,
        analysis,
    })
}

/// Collapse any channel layout to interleaved stereo.
fn to_stereo(interleaved: &[f32], channels: u16) -> Vec<f32> {
    let ch = channels.max(1) as usize;
    if ch == 2 {
        return interleaved.to_vec();
    }
    let frames = interleaved.len() / ch;
    let mut out = Vec::with_capacity(frames * 2);
    for f in 0..frames {
        let base = f * ch;
        let l = interleaved[base];
        let r = if ch >= 2 { interleaved[base + 1] } else { l };
        out.push(l);
        out.push(r);
    }
    out
}

/// Windowed-sinc resampling (rubato) for interleaved stereo — done once at
/// load time, so the master path never resamples in realtime.
fn resample_stereo(stereo: &[f32], src_sr: u32, dst_sr: u32) -> Result<Vec<f32>, String> {
    use rubato::{
        Resampler, SincFixedIn, SincInterpolationParameters, SincInterpolationType, WindowFunction,
    };

    if src_sr == dst_sr || stereo.is_empty() {
        return Ok(stereo.to_vec());
    }

    let frames = stereo.len() / 2;
    let mut left = Vec::with_capacity(frames);
    let mut right = Vec::with_capacity(frames);
    for f in stereo.chunks_exact(2) {
        left.push(f[0]);
        right.push(f[1]);
    }

    let params = SincInterpolationParameters {
        sinc_len: 128,
        f_cutoff: 0.95,
        interpolation: SincInterpolationType::Linear,
        oversampling_factor: 128,
        window: WindowFunction::BlackmanHarris2,
    };
    let ratio = dst_sr as f64 / src_sr as f64;
    let mut rs = SincFixedIn::<f32>::new(ratio, 1.1, params, 1024, 2)
        .map_err(|e| format!("resampler init: {e}"))?;

    // The sinc filter adds a fixed leading delay and needs flushing at the end;
    // trim both so output duration matches the source exactly.
    let delay = rs.output_delay();
    let expected = (frames as f64 * ratio).round() as usize;

    let mut out_l: Vec<f32> = Vec::with_capacity(delay + expected + 4096);
    let mut out_r: Vec<f32> = Vec::with_capacity(delay + expected + 4096);
    let mut pos = 0usize;

    loop {
        let need = rs.input_frames_next();
        if pos + need > frames {
            break;
        }
        let chunk = [&left[pos..pos + need], &right[pos..pos + need]];
        let out = rs
            .process(&chunk, None)
            .map_err(|e| format!("resample: {e}"))?;
        out_l.extend_from_slice(&out[0]);
        out_r.extend_from_slice(&out[1]);
        pos += need;
    }
    if pos < frames {
        let chunk = [&left[pos..], &right[pos..]];
        let out = rs
            .process_partial(Some(&chunk), None)
            .map_err(|e| format!("resample tail: {e}"))?;
        out_l.extend_from_slice(&out[0]);
        out_r.extend_from_slice(&out[1]);
    }
    // Flush the filter's delay line until we have delay + expected frames.
    while out_l.len() < delay + expected {
        let out = rs
            .process_partial(Option::<&[&[f32]]>::None, None)
            .map_err(|e| format!("resample flush: {e}"))?;
        if out[0].is_empty() {
            break;
        }
        out_l.extend_from_slice(&out[0]);
        out_r.extend_from_slice(&out[1]);
    }

    let start = delay.min(out_l.len());
    let end = (start + expected).min(out_l.len());
    let mut interleaved = Vec::with_capacity((end - start) * 2);
    for (l, r) in out_l[start..end].iter().zip(&out_r[start..end]) {
        interleaved.push(*l);
        interleaved.push(*r);
    }
    Ok(interleaved)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_track(frames: u64, sr: u32) -> Track {
        Track {
            samples: vec![0.0; (frames * 2) as usize],
            frames,
            sample_rate: sr,
            name: "test".into(),
            analysis: djinn_dsp::analyze_mono(&[0.0f32; 512], sr, &djinn_dsp::Options::default()),
        }
    }

    #[test]
    fn seek_clamps_to_track_bounds() {
        let deck = Deck::new();
        deck.load(Arc::new(test_track(44_100, 44_100))); // 1 s
        deck.seek_secs(0.5);
        assert_eq!(deck.playhead(), 22_050);
        deck.seek_secs(99.0);
        assert_eq!(deck.playhead(), 44_100);
        deck.seek_secs(-3.0);
        assert_eq!(deck.playhead(), 0);
    }

    #[test]
    fn eq_gains_clamp() {
        let deck = Deck::new();
        assert_eq!(deck.eq(), [1.0, 1.0, 1.0]);
        deck.set_eq(EQ_LOW, -1.0);
        deck.set_eq(EQ_HIGH, 5.0);
        let eq = deck.eq();
        assert_eq!(eq[EQ_LOW], 0.0);
        assert_eq!(eq[EQ_MID], 1.0);
        assert_eq!(eq[EQ_HIGH], 2.0);
    }

    #[test]
    fn resample_preserves_duration_and_level() {
        // 100 ms, 440 Hz sine @ 48 kHz → 44.1 kHz.
        let src_sr = 48_000u32;
        let dst_sr = 44_100u32;
        let frames = src_sr as usize / 10;
        let mut stereo = Vec::with_capacity(frames * 2);
        for i in 0..frames {
            let s = (std::f32::consts::TAU * 440.0 * i as f32 / src_sr as f32).sin() * 0.5;
            stereo.push(s);
            stereo.push(s);
        }
        let out = resample_stereo(&stereo, src_sr, dst_sr).unwrap();
        let out_frames = out.len() / 2;
        let expect = frames as f64 * dst_sr as f64 / src_sr as f64;
        assert!(
            (out_frames as f64 - expect).abs() <= 2.0,
            "got {out_frames} frames, expected ≈{expect:.0}"
        );
        // RMS should be ≈ 0.5/√2 ≈ 0.3536 (ignore filter edges).
        let mid = &out[out.len() / 4..out.len() * 3 / 4];
        let rms =
            (mid.iter().map(|s| (*s as f64) * (*s as f64)).sum::<f64>() / mid.len() as f64).sqrt();
        assert!((rms - 0.3536).abs() < 0.01, "rms {rms:.4}");
    }
}
