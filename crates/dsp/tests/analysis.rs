//! Perception correctness tests on synthetic signals with known ground truth.

use djinn_dsp::{analyze_interleaved, analyze_mono, Options};

const SR: u32 = 44_100;

/// A sustained chord + a sharp percussive click on every beat.
fn synth(bpm: f32, chord_hz: &[f32], dur_secs: f32) -> Vec<f32> {
    let sr = SR as f32;
    let n = (sr * dur_secs) as usize;
    let beat = sr * 60.0 / bpm;
    let mut mono = Vec::with_capacity(n);
    for i in 0..n {
        let t = i as f32 / sr;
        let mut s = chord_hz
            .iter()
            .map(|f| (std::f32::consts::TAU * f * t).sin())
            .sum::<f32>()
            / chord_hz.len() as f32
            * 0.25;
        let phase = i as f32 % beat;
        if phase < sr * 0.01 {
            let env = (-phase / (sr * 0.002)).exp();
            s += (std::f32::consts::TAU * 3000.0 * t).sin() * env * 0.6;
        }
        mono.push(s.clamp(-1.0, 1.0));
    }
    mono
}

const C_MAJOR: [f32; 3] = [261.63, 329.63, 392.00]; // C4 E4 G4
const G_MAJOR: [f32; 3] = [392.00, 493.88, 587.33]; // G4 B4 D5
const A_MINOR: [f32; 3] = [440.00, 523.25, 659.25]; // A4 C5 E5

#[test]
fn tempo_within_half_bpm() {
    for bpm in [90.0f32, 120.0, 128.0, 140.0] {
        let a = analyze_mono(&synth(bpm, &C_MAJOR, 12.0), SR, &Options::default());
        assert!(
            (a.bpm - bpm).abs() < 0.5,
            "expected {bpm} bpm, got {:.2}",
            a.bpm
        );
    }
}

#[test]
fn beat_grid_is_phase_locked() {
    let a = analyze_mono(&synth(120.0, &C_MAJOR, 12.0), SR, &Options::default());
    // 120 bpm over 12 s from the first click → 24 beats, 0.5 s apart.
    assert!(
        (23..=25).contains(&a.beats.len()),
        "got {} beats",
        a.beats.len()
    );
    for pair in a.beats.windows(2) {
        assert!(((pair[1] - pair[0]) - 0.5).abs() < 0.02);
    }
}

#[test]
fn key_detection_major_minor_camelot() {
    let cases: [(&[f32], &str, &str, &str); 3] = [
        (&C_MAJOR, "C", "major", "8B"),
        (&G_MAJOR, "G", "major", "9B"),
        (&A_MINOR, "A", "minor", "8A"),
    ];
    for (chord, tonic, mode, camelot) in cases {
        let a = analyze_mono(&synth(120.0, chord, 8.0), SR, &Options::default());
        assert_eq!(a.key.tonic, tonic, "tonic for {camelot}");
        assert_eq!(a.key.mode, mode, "mode for {camelot}");
        assert_eq!(a.key.camelot, camelot);
    }
}

#[test]
fn loudness_of_full_scale_sine() {
    let n = SR as usize;
    let mono: Vec<f32> = (0..n)
        .map(|i| (std::f32::consts::TAU * 440.0 * i as f32 / SR as f32).sin())
        .collect();
    let a = analyze_mono(&mono, SR, &Options::default());
    assert!((a.peak_dbfs - 0.0).abs() < 0.1, "peak {:.2}", a.peak_dbfs);
    assert!(
        (a.loudness_dbfs - (-3.01)).abs() < 0.2,
        "rms {:.2}",
        a.loudness_dbfs
    );
}

#[test]
fn waveform_buckets_and_ordering() {
    let a = analyze_mono(&synth(120.0, &C_MAJOR, 5.0), SR, &Options::default());
    assert_eq!(a.waveform.len(), Options::default().waveform_buckets);
    for p in &a.waveform {
        assert!(p.min <= p.max);
        assert!(p.rms >= 0.0 && p.rms <= 1.0);
    }
}

#[test]
fn interleaved_stereo_downmix_matches_mono() {
    let mono = synth(120.0, &C_MAJOR, 6.0);
    let mut stereo = Vec::with_capacity(mono.len() * 2);
    for s in &mono {
        stereo.push(*s);
        stereo.push(*s);
    }
    let am = analyze_mono(&mono, SR, &Options::default());
    let ai = analyze_interleaved(&stereo, 2, SR, &Options::default());
    assert!((am.bpm - ai.bpm).abs() < 0.01);
    assert_eq!(am.key.camelot, ai.key.camelot);
}

#[test]
fn empty_and_tiny_inputs_do_not_panic() {
    let _ = analyze_mono(&[], SR, &Options::default());
    let _ = analyze_mono(&[0.0; 64], SR, &Options::default());
    let _ = analyze_interleaved(&[0.1, 0.2, 0.3], 2, SR, &Options::default());
}
