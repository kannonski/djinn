//! djinn-engine — headless, cross-platform real-time DJ audio engine.
//!
//! Exposed as a library so the same core can back a desktop binary today and a
//! mobile app shell later. The audio path is entirely local (device soundcard);
//! nothing latency- or quality-critical crosses the network.
//!
//! The audio callback touches only atomics and lock-free `ArcSwap` loads — it
//! never allocates, locks, or blocks.

pub mod assets;
pub mod audio;
pub mod control;
pub mod deck;
pub mod discovery;
pub mod mixer;

use std::sync::atomic::AtomicU32;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::Arc;

use deck::Deck;

pub const DECK_A: usize = 0;
pub const DECK_B: usize = 1;

/// Requests from the control plane to the thread that owns the audio stream
/// (cpal streams aren't `Send`, so they can only be rebuilt where they live).
pub enum AudioCmd {
    /// Reopen the output on the given device (None = system default).
    SwitchDevice(Option<String>),
}

/// A peak meter: the audio thread records the max level since the control
/// plane last read it. Single-writer (audio) / single-reader (state tick).
#[derive(Default)]
pub struct Meter(AtomicU32);

impl Meter {
    /// Record a block peak (audio thread).
    pub fn bump(&self, peak: f32) {
        let current = f32::from_bits(self.0.load(Relaxed));
        if peak > current {
            self.0.store(peak.to_bits(), Relaxed);
        }
    }

    /// Read and reset (control plane).
    pub fn take(&self) -> f32 {
        f32::from_bits(self.0.swap(0, Relaxed))
    }
}

/// Mixer-level parameters (crossfader + master), lock-free.
pub struct MixerParams {
    xfade_bits: AtomicU32,
    master_bits: AtomicU32,
}

impl MixerParams {
    fn new() -> Self {
        Self {
            xfade_bits: AtomicU32::new(0.5f32.to_bits()),
            master_bits: AtomicU32::new(0.9f32.to_bits()),
        }
    }

    /// Crossfader position: 0 = full deck A, 1 = full deck B.
    pub fn xfade(&self) -> f32 {
        f32::from_bits(self.xfade_bits.load(Relaxed))
    }
    pub fn set_xfade(&self, x: f32) {
        self.xfade_bits.store(x.clamp(0.0, 1.0).to_bits(), Relaxed);
    }

    pub fn master(&self) -> f32 {
        f32::from_bits(self.master_bits.load(Relaxed))
    }
    pub fn set_master(&self, g: f32) {
        self.master_bits.store(g.clamp(0.0, 1.0).to_bits(), Relaxed);
    }
}

/// Peak meters exposed to the UI.
#[derive(Default)]
pub struct Meters {
    pub deck: [Meter; 2],
    pub master: Meter,
}

/// Shared engine state. Read by the audio thread, written by the control plane.
pub struct EngineState {
    pub decks: [Deck; 2],
    pub mixer: MixerParams,
    pub meters: Meters,
    /// Output device sample rate, published by the audio thread once it opens.
    pub sample_rate: AtomicU32,
    /// Name of the currently open output device (UI display / diagnostics).
    pub device_name: std::sync::Mutex<String>,
}

impl EngineState {
    pub fn new() -> Self {
        Self {
            decks: [Deck::new(), Deck::new()],
            mixer: MixerParams::new(),
            meters: Meters::default(),
            sample_rate: AtomicU32::new(0),
            device_name: std::sync::Mutex::new(String::new()),
        }
    }
}

impl Default for EngineState {
    fn default() -> Self {
        Self::new()
    }
}

/// Convenience constructor for embedders.
pub fn new_state() -> Arc<EngineState> {
    Arc::new(EngineState::new())
}
