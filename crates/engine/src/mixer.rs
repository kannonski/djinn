//! Mixing DSP: 3-band isolator EQ, constant-power crossfade, parameter
//! smoothing, and a soft clipper. Everything here is allocation-free and
//! designed to run inside the real-time audio callback.
//!
//! The EQ is a proper DJ *isolator*: a Linkwitz-Riley 4th-order band split
//! (low | mid | high) with a per-band gain multiplier, so `0.0` is a full
//! kill and `1.0` reconstructs the input flat (the low branch carries a
//! matching allpass so the bands stay phase-aligned when summed).

/// Low/mid crossover frequency (Hz) — classic DJ isolator territory.
pub const XOVER_LOW_HZ: f32 = 250.0;
/// Mid/high crossover frequency (Hz).
pub const XOVER_HIGH_HZ: f32 = 2500.0;

const BUTTERWORTH_Q: f32 = std::f32::consts::FRAC_1_SQRT_2;

// ───────────────────────────── biquads ─────────────────────────────

#[derive(Clone, Copy, Default)]
struct Coeffs {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
}

impl Coeffs {
    fn normalized(b0: f32, b1: f32, b2: f32, a0: f32, a1: f32, a2: f32) -> Self {
        Self {
            b0: b0 / a0,
            b1: b1 / a0,
            b2: b2 / a0,
            a1: a1 / a0,
            a2: a2 / a0,
        }
    }

    /// RBJ audio-EQ-cookbook 2nd-order lowpass.
    fn lowpass(sr: f32, freq: f32, q: f32) -> Self {
        let w0 = std::f32::consts::TAU * freq / sr;
        let (sw, cw) = w0.sin_cos();
        let alpha = sw / (2.0 * q);
        Self::normalized(
            (1.0 - cw) / 2.0,
            1.0 - cw,
            (1.0 - cw) / 2.0,
            1.0 + alpha,
            -2.0 * cw,
            1.0 - alpha,
        )
    }

    /// RBJ 2nd-order highpass.
    fn highpass(sr: f32, freq: f32, q: f32) -> Self {
        let w0 = std::f32::consts::TAU * freq / sr;
        let (sw, cw) = w0.sin_cos();
        let alpha = sw / (2.0 * q);
        Self::normalized(
            (1.0 + cw) / 2.0,
            -(1.0 + cw),
            (1.0 + cw) / 2.0,
            1.0 + alpha,
            -2.0 * cw,
            1.0 - alpha,
        )
    }

    /// RBJ 2nd-order allpass (phase compensation for the band split).
    fn allpass(sr: f32, freq: f32, q: f32) -> Self {
        let w0 = std::f32::consts::TAU * freq / sr;
        let (sw, cw) = w0.sin_cos();
        let alpha = sw / (2.0 * q);
        Self::normalized(
            1.0 - alpha,
            -2.0 * cw,
            1.0 + alpha,
            1.0 + alpha,
            -2.0 * cw,
            1.0 - alpha,
        )
    }
}

/// Transposed direct-form-II biquad — good numerical behavior in f32.
#[derive(Clone, Copy, Default)]
struct Biquad {
    c: Coeffs,
    z1: f32,
    z2: f32,
}

impl Biquad {
    fn new(c: Coeffs) -> Self {
        Self {
            c,
            z1: 0.0,
            z2: 0.0,
        }
    }

    #[inline]
    fn process(&mut self, x: f32) -> f32 {
        let y = self.c.b0 * x + self.z1;
        self.z1 = self.c.b1 * x - self.c.a1 * y + self.z2;
        self.z2 = self.c.b2 * x - self.c.a2 * y;
        y
    }
}

// ───────────────────────────── isolator ─────────────────────────────

/// One channel of a 3-band Linkwitz-Riley isolator.
///
/// Topology (LR4 = two cascaded Butterworth-Q biquads):
/// ```text
/// x ─┬─ LP4(f1) ─ AP4(f2) ──────────► low   × g_low  ─┐
///    └─ HP4(f1) ─┬─ LP4(f2) ───────► mid   × g_mid  ─┼─► Σ
///                └─ HP4(f2) ───────► high  × g_high ─┘
/// ```
/// The AP4 on the low branch mirrors the phase of the second crossover so the
/// three bands sum flat when all gains are 1.
pub struct Isolator {
    lp1: [Biquad; 2],
    ap2: [Biquad; 2],
    hp1: [Biquad; 2],
    lp2: [Biquad; 2],
    hp2: [Biquad; 2],
}

impl Isolator {
    pub fn new(sample_rate: f32) -> Self {
        let lp1 = Biquad::new(Coeffs::lowpass(sample_rate, XOVER_LOW_HZ, BUTTERWORTH_Q));
        let hp1 = Biquad::new(Coeffs::highpass(sample_rate, XOVER_LOW_HZ, BUTTERWORTH_Q));
        let lp2 = Biquad::new(Coeffs::lowpass(sample_rate, XOVER_HIGH_HZ, BUTTERWORTH_Q));
        let hp2 = Biquad::new(Coeffs::highpass(sample_rate, XOVER_HIGH_HZ, BUTTERWORTH_Q));
        let ap2 = Biquad::new(Coeffs::allpass(sample_rate, XOVER_HIGH_HZ, BUTTERWORTH_Q));
        Self {
            lp1: [lp1; 2],
            ap2: [ap2; 2],
            hp1: [hp1; 2],
            lp2: [lp2; 2],
            hp2: [hp2; 2],
        }
    }

    #[inline]
    pub fn process(&mut self, x: f32, g_low: f32, g_mid: f32, g_high: f32) -> f32 {
        let mut low = x;
        for b in &mut self.lp1 {
            low = b.process(low);
        }
        for b in &mut self.ap2 {
            low = b.process(low);
        }
        let mut rest = x;
        for b in &mut self.hp1 {
            rest = b.process(rest);
        }
        let mut mid = rest;
        for b in &mut self.lp2 {
            mid = b.process(mid);
        }
        let mut high = rest;
        for b in &mut self.hp2 {
            high = b.process(high);
        }
        low * g_low + mid * g_mid + high * g_high
    }
}

// ───────────────────────────── key lock ─────────────────────────────

/// Window length (samples) for the key-lock pitch shifter.
const KEY_WINDOW: f32 = 2048.0;

/// Real-time pitch shifter used for key lock (a.k.a. master tempo).
///
/// Varispeed playback at rate `r` shifts both tempo and pitch; feeding the
/// deck through this shifter at `s = 1/r` brings the pitch back while the
/// tempo change remains. Classic DJ-keylock topology: two read taps sweep a
/// delay line, each amplitude-windowed by a half-sine, offset half a period —
/// `sin²+cos²=1`, so the rotation is equal-power. Stereo, allocation-free
/// after construction, and cheap enough to run per deck in the callback.
pub struct KeyShifter {
    bufs: [Vec<f32>; 2],
    mask: usize,
    write: usize,
    phase: f32,
}

impl KeyShifter {
    pub fn new() -> Self {
        let n = 8192usize; // power of two ≥ 2×window
        Self {
            bufs: [vec![0.0; n], vec![0.0; n]],
            mask: n - 1,
            write: 0,
            phase: 0.0,
        }
    }

    #[inline]
    fn read(&self, ch: usize, delay: f32) -> f32 {
        let pos = self.write as f32 - delay;
        let i = pos.floor();
        let frac = pos - i;
        let i0 = (i as isize).rem_euclid(self.bufs[ch].len() as isize) as usize;
        let i1 = (i0 + 1) & self.mask;
        let buf = &self.bufs[ch];
        buf[i0] + (buf[i1] - buf[i0]) * frac
    }

    /// Push one stereo frame and pull the pitch-shifted frame (`s` = frequency
    /// ratio; 1.0 = no shift).
    #[inline]
    pub fn process(&mut self, l: f32, r: f32, s: f32) -> (f32, f32) {
        self.bufs[0][self.write] = l;
        self.bufs[1][self.write] = r;

        let mut out = (0.0f32, 0.0f32);
        for v in 0..2 {
            let ph = (self.phase + 0.5 * v as f32).fract();
            let delay = ph * KEY_WINDOW;
            let g = (std::f32::consts::PI * ph).sin();
            out.0 += g * self.read(0, delay);
            out.1 += g * self.read(1, delay);
        }

        self.phase = (self.phase + (1.0 - s) / KEY_WINDOW).rem_euclid(1.0);
        self.write = (self.write + 1) & self.mask;
        out
    }
}

impl Default for KeyShifter {
    fn default() -> Self {
        Self::new()
    }
}

// ─────────────────────── smoothing / laws / clip ───────────────────────

/// One-pole parameter smoother (~`time_ms` to settle) — kills zipper noise on
/// gain/EQ/crossfader moves without any allocation.
pub struct Smoother {
    current: f32,
    coeff: f32,
}

impl Smoother {
    pub fn new(initial: f32, sample_rate: f32, time_ms: f32) -> Self {
        let coeff = 1.0 - (-1.0 / (sample_rate * time_ms * 1e-3)).exp();
        Self {
            current: initial,
            coeff,
        }
    }

    #[inline]
    pub fn next(&mut self, target: f32) -> f32 {
        self.current += self.coeff * (target - self.current);
        self.current
    }
}

/// Constant-power crossfade law: returns (gain_a, gain_b) for `x` in [0, 1].
/// `gain_a² + gain_b² == 1` everywhere, so perceived level stays constant.
#[inline]
pub fn xfade_gains(x: f32) -> (f32, f32) {
    let t = x.clamp(0.0, 1.0) * std::f32::consts::FRAC_PI_2;
    (t.cos(), t.sin())
}

/// Transparent below the threshold, smooth tanh knee above it, hard-bounded at
/// ±1.0 — protects the DAC from inter-deck summing without audible pumping.
#[inline]
pub fn soft_clip(x: f32) -> f32 {
    const T: f32 = 0.95;
    let a = x.abs();
    if a <= T {
        x
    } else {
        x.signum() * (T + (1.0 - T) * ((a - T) / (1.0 - T)).tanh())
    }
}

// ───────────────────────────── tests ─────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;

    const SR: f32 = 44_100.0;

    /// Run a steady sine through the isolator and return output/input RMS
    /// (measured after the filters settle).
    fn sine_gain(freq: f32, g: [f32; 3]) -> f32 {
        let mut iso = Isolator::new(SR);
        let n = SR as usize; // 1 s
        let mut in_sq = 0.0f64;
        let mut out_sq = 0.0f64;
        for i in 0..n {
            let x = (std::f32::consts::TAU * freq * i as f32 / SR).sin();
            let y = iso.process(x, g[0], g[1], g[2]);
            if i >= n / 2 {
                in_sq += (x as f64) * (x as f64);
                out_sq += (y as f64) * (y as f64);
            }
        }
        (out_sq / in_sq).sqrt() as f32
    }

    fn db(x: f32) -> f32 {
        20.0 * x.log10()
    }

    #[test]
    fn isolator_flat_when_gains_are_one() {
        for freq in [60.0, 150.0, 250.0, 440.0, 1000.0, 2500.0, 5000.0, 10000.0] {
            let g = sine_gain(freq, [1.0, 1.0, 1.0]);
            assert!(
                db(g).abs() < 1.0,
                "flat isolator deviated {:.2} dB at {freq} Hz",
                db(g)
            );
        }
    }

    #[test]
    fn isolator_kills_low_band() {
        // 60 Hz should die with the low band killed; 8 kHz should survive.
        let low = sine_gain(60.0, [0.0, 1.0, 1.0]);
        let high = sine_gain(8000.0, [0.0, 1.0, 1.0]);
        assert!(db(low) < -20.0, "low kill only reached {:.1} dB", db(low));
        assert!(db(high).abs() < 1.0, "high band moved {:.1} dB", db(high));
    }

    #[test]
    fn isolator_kills_high_band() {
        let high = sine_gain(8000.0, [1.0, 1.0, 0.0]);
        let low = sine_gain(60.0, [1.0, 1.0, 0.0]);
        assert!(
            db(high) < -20.0,
            "high kill only reached {:.1} dB",
            db(high)
        );
        assert!(db(low).abs() < 1.0, "low band moved {:.1} dB", db(low));
    }

    #[test]
    fn crossfade_is_constant_power() {
        for i in 0..=100 {
            let (a, b) = xfade_gains(i as f32 / 100.0);
            let power = a * a + b * b;
            assert!((power - 1.0).abs() < 1e-5, "power {power} at {i}%");
        }
        assert_eq!(xfade_gains(0.0).0, 1.0);
        assert!(xfade_gains(1.0).0.abs() < 1e-6);
    }

    #[test]
    fn soft_clip_is_transparent_then_bounded() {
        // Identity below the knee.
        for x in [-0.9f32, -0.3, 0.0, 0.5, 0.94] {
            assert_eq!(soft_clip(x), x);
        }
        // Bounded and monotonic above it.
        let mut prev = soft_clip(0.95);
        for i in 1..100 {
            let y = soft_clip(0.95 + i as f32 * 0.5);
            assert!(y <= 1.0 && y >= prev);
            prev = y;
        }
    }

    /// Measure a signal's dominant frequency by zero-crossing count.
    fn zc_freq(signal: &[f32], sr: f32) -> f32 {
        let mut crossings = 0u32;
        for w in signal.windows(2) {
            if (w[0] >= 0.0) != (w[1] >= 0.0) {
                crossings += 1;
            }
        }
        crossings as f32 / 2.0 / (signal.len() as f32 / sr)
    }

    #[test]
    fn key_shifter_shifts_frequency_by_s() {
        let mut ks = KeyShifter::new();
        let freq = 440.0;
        let s = 1.05;
        let n = (SR * 1.5) as usize;
        let mut out = Vec::with_capacity(n);
        for i in 0..n {
            let x = (std::f32::consts::TAU * freq * i as f32 / SR).sin() * 0.5;
            let (l, _) = ks.process(x, x, s);
            out.push(l);
        }
        let settled = &out[8192..];
        let measured = zc_freq(settled, SR);
        let expect = freq * s;
        assert!(
            (measured - expect).abs() / expect < 0.03,
            "measured {measured:.1} Hz, expected {expect:.1} Hz"
        );
        // Equal-power windows: long-run level stays in the right ballpark.
        let rms = (settled.iter().map(|x| (*x as f64).powi(2)).sum::<f64>() / settled.len() as f64)
            .sqrt() as f32;
        let in_rms = 0.5 / std::f32::consts::SQRT_2;
        assert!(
            rms > in_rms * 0.5 && rms < in_rms * 1.5,
            "rms {rms:.3} vs input {in_rms:.3}"
        );
    }

    #[test]
    fn smoother_settles_on_target() {
        let mut s = Smoother::new(0.0, SR, 5.0);
        let mut v = 0.0;
        for _ in 0..(SR as usize / 20) {
            v = s.next(1.0); // 50 ms >> 5 ms time constant
        }
        assert!((v - 1.0).abs() < 1e-3);
    }
}
