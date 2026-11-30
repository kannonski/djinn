//! WASM bindings — feature `wasm`.
//!
//! The browser decodes audio (`AudioContext.decodeAudioData`) and hands us a
//! `Float32Array` of PCM. We analyze it with the exact same code the Pi runs,
//! so the phone's waveform/BPM/key match the engine bit-for-bit.
//!
//! Build: `wasm-pack build crates/dsp --target web --features wasm`

use wasm_bindgen::prelude::*;

use crate::{analyze_interleaved, analyze_mono, Options};

/// Analyze a mono `Float32Array`. Returns the `Analysis` as a JS object.
#[wasm_bindgen]
pub fn analyze_mono_js(samples: &[f32], sample_rate: u32) -> Result<JsValue, JsValue> {
    let analysis = analyze_mono(samples, sample_rate, &Options::default());
    serde_wasm_bindgen::to_value(&analysis).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Analyze interleaved multi-channel PCM (downmixed to mono internally).
#[wasm_bindgen]
pub fn analyze_interleaved_js(
    samples: &[f32],
    channels: u16,
    sample_rate: u32,
) -> Result<JsValue, JsValue> {
    let analysis = analyze_interleaved(samples, channels, sample_rate, &Options::default());
    serde_wasm_bindgen::to_value(&analysis).map_err(|e| JsValue::from_str(&e.to_string()))
}
