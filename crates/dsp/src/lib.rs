//! djinn-dsp — fast, WASM-deployable audio perception.
//!
//! The core operates on **mono `f32` samples** and knows nothing about files or
//! I/O, so it compiles identically for the Pi (native) and the phone (wasm32).
//! Decoding lives behind the optional `decode` feature (native only) — in the
//! browser you pass PCM straight from `AudioContext.decodeAudioData`.
//!
//! v1 extracts: BPM, beat grid, musical key (Camelot), waveform peaks, loudness.
//! Everything here is classic DSP — no models, no allocations in hot loops
//! beyond a few reused scratch buffers — so it stays fast on a phone.

use std::sync::Arc;

use rustfft::num_complex::Complex;
use rustfft::{Fft, FftPlanner};
use serde::Serialize;

#[cfg(feature = "decode")]
pub mod decode;
#[cfg(feature = "wasm")]
mod wasm;

const NOTE_NAMES: [&str; 12] = [
    "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B",
];

// ─────────────────────────────── public API ───────────────────────────────

/// The full perception result for one track.
#[derive(Debug, Clone, Serialize)]
pub struct Analysis {
    pub sample_rate: u32,
    pub duration_secs: f32,
    /// Estimated tempo in beats per minute.
    pub bpm: f32,
    /// Time of the first detected beat, in seconds.
    pub beat_offset_secs: f32,
    /// Beat times across the whole track, in seconds.
    pub beats: Vec<f32>,
    pub key: KeyResult,
    /// Integrated RMS level in dBFS (<= 0).
    pub loudness_dbfs: f32,
    /// Peak sample level in dBFS (<= 0).
    pub peak_dbfs: f32,
    /// Downsampled envelope for waveform display.
    pub waveform: Vec<WavePoint>,
}

#[derive(Debug, Clone, Serialize)]
pub struct KeyResult {
    /// Tonic note, e.g. "C" or "F#".
    pub tonic: String,
    /// "major" or "minor".
    pub mode: String,
    /// Camelot wheel code, e.g. "8B" (C major) or "8A" (A minor).
    pub camelot: String,
    /// 0..1, gap between the best and second-best key correlation.
    pub confidence: f32,
}

/// One bucket of the display waveform.
#[derive(Debug, Clone, Copy, Serialize)]
pub struct WavePoint {
    pub min: f32,
    pub max: f32,
    pub rms: f32,
}

#[derive(Debug, Clone)]
pub struct Options {
    /// Number of waveform buckets to emit.
    pub waveform_buckets: usize,
    /// Tempo search bounds (bpm).
    pub bpm_min: f32,
    pub bpm_max: f32,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            // Enough resolution for a zoomed scrolling view (~45 ms/bucket on a
            // 5-minute track) while keeping the JSON payload LAN-friendly.
            waveform_buckets: 6000,
            bpm_min: 70.0,
            bpm_max: 180.0,
        }
    }
}

/// Analyze interleaved multi-channel PCM by downmixing to mono first.
pub fn analyze_interleaved(
    interleaved: &[f32],
    channels: u16,
    sample_rate: u32,
    opts: &Options,
) -> Analysis {
    let mono = downmix(interleaved, channels);
    analyze_mono(&mono, sample_rate, opts)
}

/// Analyze a mono `f32` buffer. This is the one entry point shared by native
/// and WASM.
pub fn analyze_mono(mono: &[f32], sample_rate: u32, opts: &Options) -> Analysis {
    let sr = sample_rate as f32;
    let duration_secs = mono.len() as f32 / sr;

    let mut planner = FftPlanner::<f32>::new();

    // Tempo: fine-grained STFT for a responsive onset envelope.
    let (env, onset_rate) = onset_envelope(mono, sr, 1024, 256, &mut planner);
    let bpm = estimate_tempo(&env, onset_rate, opts.bpm_min, opts.bpm_max);
    let (beat_offset_secs, beats) = beat_grid(&env, onset_rate, bpm, duration_secs);

    // Key: coarse-hop, high-resolution STFT for clean pitch bins.
    let key = estimate_key(mono, sr, 8192, 4096, &mut planner);

    let (loudness_dbfs, peak_dbfs) = loudness(mono);
    let waveform = waveform_peaks(mono, opts.waveform_buckets);

    Analysis {
        sample_rate,
        duration_secs,
        bpm,
        beat_offset_secs,
        beats,
        key,
        loudness_dbfs,
        peak_dbfs,
        waveform,
    }
}

// ─────────────────────────────── helpers ──────────────────────────────────

fn downmix(interleaved: &[f32], channels: u16) -> Vec<f32> {
    let ch = channels.max(1) as usize;
    if ch == 1 {
        return interleaved.to_vec();
    }
    let frames = interleaved.len() / ch;
    let mut mono = Vec::with_capacity(frames);
    for f in 0..frames {
        let mut acc = 0.0f32;
        for c in 0..ch {
            acc += interleaved[f * ch + c];
        }
        mono.push(acc / ch as f32);
    }
    mono
}

fn hann(n: usize) -> Vec<f32> {
    (0..n)
        .map(|i| {
            let x = std::f32::consts::PI * i as f32 / (n - 1) as f32;
            let s = x.sin();
            s * s
        })
        .collect()
}

/// Spectral-flux onset envelope. Returns the envelope and its frame rate (Hz).
///
/// Streams frame-by-frame keeping only the previous magnitude spectrum, so
/// memory stays tiny even for long tracks (a phone can run this).
fn onset_envelope(
    mono: &[f32],
    sr: f32,
    fft_size: usize,
    hop: usize,
    planner: &mut FftPlanner<f32>,
) -> (Vec<f32>, f32) {
    let fft: Arc<dyn Fft<f32>> = planner.plan_fft_forward(fft_size);
    let window = hann(fft_size);
    let bins = fft_size / 2 + 1;

    let mut buf = vec![Complex::<f32>::new(0.0, 0.0); fft_size];
    let mut prev = vec![0.0f32; bins];
    let mut env = Vec::new();

    if mono.len() < fft_size {
        return (env, sr / hop as f32);
    }

    let mut pos = 0;
    while pos + fft_size <= mono.len() {
        for i in 0..fft_size {
            buf[i] = Complex::new(mono[pos + i] * window[i], 0.0);
        }
        fft.process(&mut buf);

        let mut flux = 0.0f32;
        for k in 0..bins {
            let mag = buf[k].norm();
            let d = mag - prev[k];
            if d > 0.0 {
                flux += d; // half-wave rectified: only rising energy = onsets
            }
            prev[k] = mag;
        }
        env.push(flux);
        pos += hop;
    }

    // Remove DC so autocorrelation reflects periodicity, not average energy.
    let mean = env.iter().sum::<f32>() / env.len().max(1) as f32;
    for v in &mut env {
        *v = (*v - mean).max(0.0);
    }
    (env, sr / hop as f32)
}

/// Biased autocorrelation tempo estimate. The log-tempo bias toward ~120 bpm
/// suppresses the classic half/double-time octave errors.
fn estimate_tempo(env: &[f32], onset_rate: f32, bpm_min: f32, bpm_max: f32) -> f32 {
    if env.len() < 16 {
        return 0.0;
    }
    let lag_min = (60.0 * onset_rate / bpm_max).floor().max(1.0) as usize;
    let lag_max = ((60.0 * onset_rate / bpm_min).ceil() as usize).min(env.len() - 1);

    let mut best_lag = lag_min;
    let mut best_score = f32::MIN;
    for lag in lag_min..=lag_max {
        let mut acc = 0.0f32;
        for i in 0..(env.len() - lag) {
            acc += env[i] * env[i + lag];
        }
        let bpm = 60.0 * onset_rate / lag as f32;
        // Gaussian prior in log-tempo, centred on 120 bpm.
        let z = (bpm / 120.0).log2() / 0.9;
        let weight = (-0.5 * z * z).exp();
        let score = acc * weight;
        if score > best_score {
            best_score = score;
            best_lag = lag;
        }
    }

    // Parabolic interpolation around the peak for sub-lag precision.
    let refined = parabolic_peak(env, onset_rate, best_lag);
    60.0 * onset_rate / refined
}

fn autocorr_at(env: &[f32], lag: usize) -> f32 {
    if lag == 0 || lag >= env.len() {
        return 0.0;
    }
    let mut acc = 0.0f32;
    for i in 0..(env.len() - lag) {
        acc += env[i] * env[i + lag];
    }
    acc
}

fn parabolic_peak(env: &[f32], _onset_rate: f32, lag: usize) -> f32 {
    if lag == 0 || lag + 1 >= env.len() {
        return lag as f32;
    }
    let ym1 = autocorr_at(env, lag - 1);
    let y0 = autocorr_at(env, lag);
    let yp1 = autocorr_at(env, lag + 1);
    let denom = ym1 - 2.0 * y0 + yp1;
    if denom.abs() < 1e-9 {
        return lag as f32;
    }
    lag as f32 + 0.5 * (ym1 - yp1) / denom
}

/// Given the tempo, find the beat phase that best aligns an impulse train with
/// the onset envelope, then emit beat times across the track.
fn beat_grid(env: &[f32], onset_rate: f32, bpm: f32, duration_secs: f32) -> (f32, Vec<f32>) {
    if bpm <= 0.0 || env.is_empty() {
        return (0.0, Vec::new());
    }
    let period = (60.0 * onset_rate / bpm).max(1.0);
    let period_i = period.round() as usize;

    // Choose the phase in [0, period) maximizing summed onset energy on-beat.
    let mut best_phase = 0usize;
    let mut best_energy = f32::MIN;
    for phase in 0..period_i {
        let mut acc = 0.0f32;
        let mut idx = phase as f32;
        while (idx as usize) < env.len() {
            acc += env[idx as usize];
            idx += period;
        }
        if acc > best_energy {
            best_energy = acc;
            best_phase = phase;
        }
    }

    let beat_offset_secs = best_phase as f32 / onset_rate;
    let beat_period_secs = 60.0 / bpm;
    let mut beats = Vec::new();
    let mut t = beat_offset_secs;
    while t <= duration_secs {
        beats.push(t);
        t += beat_period_secs;
    }
    (beat_offset_secs, beats)
}

// Krumhansl-Schmuckler key profiles (major / natural minor).
const KS_MAJOR: [f32; 12] = [
    6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88,
];
const KS_MINOR: [f32; 12] = [
    6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17,
];

/// Estimate musical key by accumulating a chromagram over the whole track and
/// correlating it against the 24 rotated KS profiles.
fn estimate_key(
    mono: &[f32],
    sr: f32,
    fft_size: usize,
    hop: usize,
    planner: &mut FftPlanner<f32>,
) -> KeyResult {
    let fft: Arc<dyn Fft<f32>> = planner.plan_fft_forward(fft_size);
    let window = hann(fft_size);
    let bins = fft_size / 2 + 1;

    // Precompute each bin's pitch class (only the tonal range 55 Hz–2 kHz).
    let mut bin_pc = vec![-1i32; bins];
    for (k, pc) in bin_pc.iter_mut().enumerate() {
        let freq = k as f32 * sr / fft_size as f32;
        if (55.0..=2000.0).contains(&freq) {
            // MIDI-style: semitones above C, folded to a pitch class.
            let midi = 69.0 + 12.0 * (freq / 440.0).log2();
            *pc = ((midi.round() as i64).rem_euclid(12)) as i32;
        }
    }

    let mut chroma = [0.0f32; 12];
    let mut buf = vec![Complex::<f32>::new(0.0, 0.0); fft_size];

    if mono.len() >= fft_size {
        let mut pos = 0;
        while pos + fft_size <= mono.len() {
            for i in 0..fft_size {
                buf[i] = Complex::new(mono[pos + i] * window[i], 0.0);
            }
            fft.process(&mut buf);
            for k in 0..bins {
                let pc = bin_pc[k];
                if pc >= 0 {
                    chroma[pc as usize] += buf[k].norm();
                }
            }
            pos += hop;
        }
    }

    // Correlate the chroma against every major/minor rotation.
    let mut best = (0usize, true, f32::MIN); // (tonic pc, is_major, corr)
    let mut second = f32::MIN;
    for tonic in 0..12 {
        for (is_major, profile) in [(true, &KS_MAJOR), (false, &KS_MINOR)] {
            let mut rotated = [0.0f32; 12];
            for i in 0..12 {
                rotated[i] = profile[(i + 12 - tonic) % 12];
            }
            let corr = pearson(&chroma, &rotated);
            if corr > best.2 {
                second = best.2;
                best = (tonic, is_major, corr);
            } else if corr > second {
                second = corr;
            }
        }
    }

    let (tonic, is_major, corr) = best;
    let confidence = if corr.is_finite() && second.is_finite() {
        (corr - second).clamp(0.0, 1.0)
    } else {
        0.0
    };

    KeyResult {
        tonic: NOTE_NAMES[tonic].to_string(),
        mode: if is_major { "major" } else { "minor" }.to_string(),
        camelot: camelot(tonic, is_major),
        confidence,
    }
}

fn pearson(a: &[f32; 12], b: &[f32; 12]) -> f32 {
    let ma = a.iter().sum::<f32>() / 12.0;
    let mb = b.iter().sum::<f32>() / 12.0;
    let mut num = 0.0f32;
    let mut da = 0.0f32;
    let mut db = 0.0f32;
    for i in 0..12 {
        let x = a[i] - ma;
        let y = b[i] - mb;
        num += x * y;
        da += x * x;
        db += y * y;
    }
    let denom = (da * db).sqrt();
    if denom < 1e-9 {
        0.0
    } else {
        num / denom
    }
}

/// Map a (pitch class, mode) to its Camelot wheel code. Indexed by pitch class
/// C..B.
fn camelot(tonic: usize, is_major: bool) -> String {
    const MAJOR: [u8; 12] = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1];
    const MINOR: [u8; 12] = [5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10];
    let (n, letter) = if is_major {
        (MAJOR[tonic], 'B')
    } else {
        (MINOR[tonic], 'A')
    };
    format!("{n}{letter}")
}

fn loudness(mono: &[f32]) -> (f32, f32) {
    if mono.is_empty() {
        return (-f32::INFINITY, -f32::INFINITY);
    }
    let mut sum_sq = 0.0f64;
    let mut peak = 0.0f32;
    for &s in mono {
        sum_sq += (s as f64) * (s as f64);
        let a = s.abs();
        if a > peak {
            peak = a;
        }
    }
    let rms = (sum_sq / mono.len() as f64).sqrt() as f32;
    let to_db = |x: f32| if x > 0.0 { 20.0 * x.log10() } else { -120.0 };
    (to_db(rms), to_db(peak))
}

fn waveform_peaks(mono: &[f32], buckets: usize) -> Vec<WavePoint> {
    if mono.is_empty() || buckets == 0 {
        return Vec::new();
    }
    let buckets = buckets.min(mono.len());
    let mut out = Vec::with_capacity(buckets);
    let per = mono.len() as f64 / buckets as f64;
    for b in 0..buckets {
        let start = (b as f64 * per) as usize;
        let end = (((b + 1) as f64 * per) as usize)
            .min(mono.len())
            .max(start + 1);
        let slice = &mono[start..end];
        let mut mn = f32::MAX;
        let mut mx = f32::MIN;
        let mut sq = 0.0f32;
        for &s in slice {
            mn = mn.min(s);
            mx = mx.max(s);
            sq += s * s;
        }
        out.push(WavePoint {
            min: mn,
            max: mx,
            rms: (sq / slice.len() as f32).sqrt(),
        });
    }
    out
}
