//! djinn-analyze — decode a file and print its perception analysis as JSON.
//!
//! Usage: djinn-analyze <audio-file> [--full]
//!   --full  include the (large) beat list and waveform arrays

use std::time::Instant;

fn main() {
    let mut args = std::env::args().skip(1);
    let path = match args.next() {
        Some(p) => p,
        None => {
            eprintln!("usage: djinn-analyze <audio-file> [--full]");
            std::process::exit(2);
        }
    };
    let full = args.any(|a| a == "--full");

    let t0 = Instant::now();
    let decoded = match djinn_dsp::decode::decode_file(&path) {
        Ok(d) => d,
        Err(e) => {
            eprintln!("decode error: {e}");
            std::process::exit(1);
        }
    };
    let decode_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t1 = Instant::now();
    let analysis = djinn_dsp::analyze_interleaved(
        &decoded.samples,
        decoded.channels,
        decoded.sample_rate,
        &djinn_dsp::Options::default(),
    );
    let analyze_ms = t1.elapsed().as_secs_f64() * 1000.0;

    // Summary to stderr so stdout stays clean JSON.
    eprintln!(
        "decoded {:.1}s in {:.0}ms · analyzed in {:.0}ms · {:.0}x realtime",
        analysis.duration_secs,
        decode_ms,
        analyze_ms,
        analysis.duration_secs as f64 / (analyze_ms / 1000.0),
    );
    eprintln!(
        "  bpm={:.1}  key={} {} ({})  loudness={:.1} dBFS  peak={:.1} dBFS  beats={}",
        analysis.bpm,
        analysis.key.tonic,
        analysis.key.mode,
        analysis.key.camelot,
        analysis.loudness_dbfs,
        analysis.peak_dbfs,
        analysis.beats.len(),
    );

    let json = if full {
        serde_json::to_string_pretty(&analysis)
    } else {
        // Compact view: drop the big arrays.
        serde_json::to_string_pretty(&serde_json::json!({
            "sample_rate": analysis.sample_rate,
            "duration_secs": analysis.duration_secs,
            "bpm": analysis.bpm,
            "beat_offset_secs": analysis.beat_offset_secs,
            "beat_count": analysis.beats.len(),
            "key": analysis.key,
            "loudness_dbfs": analysis.loudness_dbfs,
            "peak_dbfs": analysis.peak_dbfs,
            "waveform_buckets": analysis.waveform.len(),
        }))
    };
    println!("{}", json.unwrap());
}
