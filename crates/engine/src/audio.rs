//! Real-time audio output: mixes both decks through their isolator EQs, the
//! constant-power crossfader, master gain, and a soft clipper.
//!
//! The callback only touches atomics and `ArcSwap` loads — no locks, no
//! allocations, no blocking. All filter state (EQ biquads, parameter smoothers)
//! is owned by the callback itself; the control plane only writes targets.

use std::sync::atomic::Ordering::Relaxed;
use std::sync::Arc;

use anyhow::{anyhow, Result};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SizedSample, SupportedStreamConfig};
use tracing::{error, info};

use crate::deck::Track;
use crate::mixer::{soft_clip, xfade_gains, Isolator, KeyShifter, Smoother};
use crate::EngineState;

/// Output preferences from the CLI.
#[derive(Debug, Clone, Default)]
pub struct AudioPrefs {
    /// Case-insensitive substring match against output device names.
    pub device: Option<String>,
    /// Preferred sample rate (falls back to the device default).
    pub sample_rate: u32,
}

/// Plain output-device names (for the device-switch API).
pub fn device_names() -> Result<Vec<String>> {
    let host = cpal::default_host();
    Ok(host
        .output_devices()?
        .filter_map(|d| d.name().ok())
        .collect())
}

/// Human-readable list of output devices (for `--list-devices`).
pub fn list_devices() -> Result<Vec<String>> {
    let host = cpal::default_host();
    let default_name = host
        .default_output_device()
        .and_then(|d| d.name().ok())
        .unwrap_or_default();
    let mut lines = Vec::new();
    for device in host.output_devices()? {
        let name = device.name().unwrap_or_else(|_| "?".into());
        let marker = if name == default_name { "* " } else { "  " };
        let desc = device
            .default_output_config()
            .map(|c| {
                format!(
                    "{} Hz, {} ch, {:?}",
                    c.sample_rate().0,
                    c.channels(),
                    c.sample_format()
                )
            })
            .unwrap_or_else(|_| "unavailable".into());
        lines.push(format!("{marker}{name}  ({desc})"));
    }
    Ok(lines)
}

/// Open the requested (or default) output device and start the mixing stream.
/// Returns the live stream, which the caller must keep alive.
pub fn start(state: Arc<EngineState>, prefs: &AudioPrefs) -> Result<cpal::Stream> {
    let host = cpal::default_host();
    let device = pick_device(&host, prefs.device.as_deref())?;
    let config = choose_config(&device, prefs.sample_rate)?;

    let device_name = device.name().unwrap_or_else(|_| "?".into());
    info!(
        device = %device_name,
        sample_rate = config.sample_rate().0,
        channels = config.channels(),
        format = ?config.sample_format(),
        "audio output open"
    );
    state.sample_rate.store(config.sample_rate().0, Relaxed);
    if let Ok(mut name) = state.device_name.lock() {
        *name = device_name;
    }

    let stream = match config.sample_format() {
        SampleFormat::F32 => build::<f32>(&device, &config.into(), state)?,
        SampleFormat::I16 => build::<i16>(&device, &config.into(), state)?,
        SampleFormat::U16 => build::<u16>(&device, &config.into(), state)?,
        other => return Err(anyhow!("unsupported sample format: {other:?}")),
    };
    stream.play()?;
    Ok(stream)
}

fn pick_device(host: &cpal::Host, wanted: Option<&str>) -> Result<cpal::Device> {
    if let Some(needle) = wanted {
        let needle = needle.to_lowercase();
        for device in host.output_devices()? {
            if device
                .name()
                .map(|n| n.to_lowercase().contains(&needle))
                .unwrap_or(false)
            {
                return Ok(device);
            }
        }
        return Err(anyhow!(
            "no output device matching {needle:?} (try --list-devices)"
        ));
    }
    host.default_output_device()
        .ok_or_else(|| anyhow!("no default output device"))
}

/// Prefer `wanted_sr` stereo (music-native, avoids resampling on the master
/// path); fall back to the device default otherwise.
fn choose_config(device: &cpal::Device, wanted_sr: u32) -> Result<SupportedStreamConfig> {
    if let Ok(ranges) = device.supported_output_configs() {
        let want = cpal::SampleRate(wanted_sr);
        for range in ranges {
            if range.channels() >= 2
                && range.min_sample_rate() <= want
                && want <= range.max_sample_rate()
            {
                return Ok(range.with_sample_rate(want));
            }
        }
    }
    device
        .default_output_config()
        .map_err(|e| anyhow!("default_output_config: {e}"))
}

/// Per-block parameter snapshot (one atomics read per callback).
struct BlockParams {
    playing: [bool; 2],
    gain: [f32; 2],
    trim: [f32; 2],
    pitch: [f32; 2],
    keylock: [bool; 2],
    eq: [[f32; 3]; 2],
    xfade: f32,
    master: f32,
}

impl BlockParams {
    #[inline]
    fn read(state: &EngineState) -> Self {
        Self {
            playing: [
                state.decks[0].playing.load(Relaxed),
                state.decks[1].playing.load(Relaxed),
            ],
            gain: [state.decks[0].gain(), state.decks[1].gain()],
            trim: [state.decks[0].trim(), state.decks[1].trim()],
            pitch: [state.decks[0].pitch(), state.decks[1].pitch()],
            keylock: [
                state.decks[0].keylock.load(Relaxed),
                state.decks[1].keylock.load(Relaxed),
            ],
            eq: [state.decks[0].eq(), state.decks[1].eq()],
            xfade: state.mixer.xfade(),
            master: state.mixer.master(),
        }
    }
}

/// All mutable DSP state owned by the audio callback: EQ filters and parameter
/// smoothers. Allocated once, before the stream starts.
struct MixProc {
    /// [deck][channel]
    iso: [[Isolator; 2]; 2],
    key: [KeyShifter; 2],
    s_keymix: [Smoother; 2],
    s_gain: [Smoother; 2],
    s_trim: [Smoother; 2],
    s_pitch: [Smoother; 2],
    s_eq: [[Smoother; 3]; 2],
    s_xfade: Smoother,
    s_master: Smoother,
}

impl MixProc {
    fn new(sr: f32) -> Self {
        const SMOOTH_MS: f32 = 8.0;
        Self {
            iso: std::array::from_fn(|_| std::array::from_fn(|_| Isolator::new(sr))),
            key: std::array::from_fn(|_| KeyShifter::new()),
            // Wet/dry ride for key lock engage/disengage — slow enough to be a
            // blend, not a click.
            s_keymix: std::array::from_fn(|_| Smoother::new(0.0, sr, 50.0)),
            s_gain: std::array::from_fn(|_| Smoother::new(0.8, sr, SMOOTH_MS)),
            s_trim: std::array::from_fn(|_| Smoother::new(1.0, sr, SMOOTH_MS)),
            // Pitch rides slower so nudges sound like vinyl, not a glitch.
            s_pitch: std::array::from_fn(|_| Smoother::new(0.0, sr, 30.0)),
            s_eq: std::array::from_fn(|_| {
                std::array::from_fn(|_| Smoother::new(1.0, sr, SMOOTH_MS))
            }),
            s_xfade: Smoother::new(0.5, sr, SMOOTH_MS),
            s_master: Smoother::new(0.9, sr, SMOOTH_MS),
        }
    }
}

/// Read a stereo frame at a fractional (Q32.32) playhead with linear
/// interpolation between neighboring frames — the varispeed core.
#[inline]
fn read_frame_fp(t: &Track, fp: u64) -> (f32, f32) {
    let idx = (fp >> crate::deck::FP_SHIFT) as usize;
    let frac = (fp & (crate::deck::FP_ONE - 1)) as f32 / crate::deck::FP_ONE as f32;
    let base = idx * 2;
    let (l0, r0) = (t.samples[base], t.samples[base + 1]);
    if idx + 1 < t.frames as usize {
        let (l1, r1) = (t.samples[base + 2], t.samples[base + 3]);
        (l0 + (l1 - l0) * frac, r0 + (r1 - r0) * frac)
    } else {
        (l0, r0)
    }
}

fn build<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    state: Arc<EngineState>,
) -> Result<cpal::Stream>
where
    T: SizedSample + FromSample<f32>,
{
    let out_channels = config.channels as usize;
    let mut proc = MixProc::new(config.sample_rate.0 as f32);
    let err_fn = |e| error!("audio stream error: {e}");

    let stream = device.build_output_stream(
        config,
        move |data: &mut [T], _: &cpal::OutputCallbackInfo| {
            let p = BlockParams::read(&state);
            let tracks: [Option<Arc<Track>>; 2] = [state.decks[0].track(), state.decks[1].track()];
            let mut heads = [state.decks[0].playhead_fp(), state.decks[1].playhead_fp()];
            let mut deck_peak = [0.0f32; 2];
            let mut master_peak = 0.0f32;

            for frame_out in data.chunks_mut(out_channels) {
                let xf = proc.s_xfade.next(p.xfade);
                let (xa, xb) = xfade_gains(xf);
                let xg = [xa, xb];
                let (mut mix_l, mut mix_r) = (0.0f32, 0.0f32);

                for d in 0..2 {
                    // Varispeed step for this sample: rate = 1 + pitch.
                    let rate = 1.0 + proc.s_pitch[d].next(p.pitch[d]);
                    // Pull an interpolated frame (silence if stopped/empty/ended).
                    let (mut l, mut r) = (0.0f32, 0.0f32);
                    if p.playing[d] {
                        if let Some(t) = tracks[d].as_deref() {
                            if heads[d] < t.frames << crate::deck::FP_SHIFT {
                                (l, r) = read_frame_fp(t, heads[d]);
                                heads[d] = heads[d]
                                    .saturating_add((rate * crate::deck::FP_ONE as f32) as u64);
                            }
                        }
                    }

                    // Key lock: counter-shift pitch by 1/rate so tempo moves
                    // but the musical key stays put. The shifter always runs
                    // (keeps its delay line warm); the wet/dry mix is smoothed
                    // so toggling blends instead of clicking.
                    let key_on = p.keylock[d] && (rate - 1.0).abs() > 1e-3;
                    let mix = proc.s_keymix[d].next(if key_on { 1.0 } else { 0.0 });
                    let (wl, wr) = proc.key[d].process(l, r, if key_on { 1.0 / rate } else { 1.0 });
                    if mix > 1e-4 {
                        l += (wl - l) * mix;
                        r += (wr - r) * mix;
                    }

                    // Trim (pre-EQ), then isolator EQ, channel fader, crossfader.
                    let trim = proc.s_trim[d].next(p.trim[d]);
                    l *= trim;
                    r *= trim;
                    let gl = proc.s_eq[d][0].next(p.eq[d][0]);
                    let gm = proc.s_eq[d][1].next(p.eq[d][1]);
                    let gh = proc.s_eq[d][2].next(p.eq[d][2]);
                    l = proc.iso[d][0].process(l, gl, gm, gh);
                    r = proc.iso[d][1].process(r, gl, gm, gh);

                    let g = proc.s_gain[d].next(p.gain[d]);
                    l *= g;
                    r *= g;
                    deck_peak[d] = deck_peak[d].max(l.abs()).max(r.abs());

                    mix_l += l * xg[d];
                    mix_r += r * xg[d];
                }

                let m = proc.s_master.next(p.master);
                let out_l = soft_clip(mix_l * m);
                let out_r = soft_clip(mix_r * m);
                master_peak = master_peak.max(out_l.abs()).max(out_r.abs());
                write_frame(frame_out, out_l, out_r);
            }

            // Publish playheads, stop decks that ran off the end, feed meters.
            for d in 0..2 {
                if let Some(t) = tracks[d].as_deref() {
                    let end = t.frames << crate::deck::FP_SHIFT;
                    if heads[d] >= end {
                        heads[d] = end;
                        if p.playing[d] {
                            state.decks[d].playing.store(false, Relaxed);
                        }
                    }
                }
                state.decks[d].set_playhead_fp(heads[d]);
                state.meters.deck[d].bump(deck_peak[d]);
            }
            state.meters.master.bump(master_peak);
        },
        err_fn,
        None,
    )?;
    Ok(stream)
}

/// Map a stereo (L,R) frame onto whatever channel count the device has.
#[inline]
fn write_frame<T: SizedSample + FromSample<f32>>(frame: &mut [T], l: f32, r: f32) {
    match frame.len() {
        0 => {}
        1 => frame[0] = T::from_sample((l + r) * 0.5), // mono device: downmix
        _ => {
            frame[0] = T::from_sample(l);
            frame[1] = T::from_sample(r);
            // Extra channels (surround) stay silent.
            let z = T::from_sample(0.0f32);
            for s in frame.iter_mut().skip(2) {
                *s = z;
            }
        }
    }
}
