# djinn task runner — https://github.com/casey/just
# `just` with no args lists recipes.

set shell := ["bash", "-uc"]

# List available recipes.
default:
    @just --list

# Build the WASM cue bindings into web/pkg (needed before `run`).
wasm:
    ./scripts/build-wasm.sh

# Run the host engine (dev). Builds the cue WASM first, then serves on :8080.
run: wasm
    cargo run -p djinn-engine
    # phone on the same Wi-Fi → http://djinn.local:8080

# Run the engine without rebuilding WASM (fast iteration on Rust only).
engine:
    cargo run -p djinn-engine

# Analyze an audio file with the perception CLI. Usage: just analyze track.flac
analyze FILE *ARGS:
    cargo run -q -p djinn-analyze --release -- "{{FILE}}" {{ARGS}}

# Debug build of the whole workspace.
build:
    cargo build

# Optimized release build (engine embeds the PWA + WASM at compile time).
release: wasm
    cargo build --release -p djinn-engine

# Format, lint, test.
fmt:
    cargo fmt --all

clippy:
    cargo clippy --all-targets -- -D warnings

test:
    cargo test

# Everything CI runs: format check, clippy (deny warnings), full test suite.
check:
    cargo fmt --all --check
    cargo clippy --all-targets -- -D warnings
    cargo test

# Generate the synthetic 120 BPM / C-major validation WAV into ~/claude/tmp.
gen-test:
    #!/usr/bin/env python3
    import wave, struct, math, os
    sr, dur, bpm = 44100, 12.0, 120.0
    n, beat = int(sr*dur), sr*60.0/bpm
    freqs = [261.63, 329.63, 392.00]  # C major triad
    frames = bytearray()
    for i in range(n):
        t = i/sr
        s = sum(math.sin(2*math.pi*f*t) for f in freqs)/len(freqs)*0.25
        ph = i % beat
        if ph < sr*0.01:
            s += math.sin(2*math.pi*3000*t)*math.exp(-ph/(sr*0.002))*0.6
        frames += struct.pack('<h', int(max(-1, min(1, s))*32767))
    out = os.path.expanduser('~/claude/tmp/test_120_Cmaj.wav')
    os.makedirs(os.path.dirname(out), exist_ok=True)
    w = wave.open(out, 'wb'); w.setnchannels(1); w.setsampwidth(2); w.setframerate(sr)
    w.writeframes(bytes(frames)); w.close()
    print("wrote", out)

# Remove build artifacts (keeps generated web/pkg — use `just clean-all` for that).
clean:
    cargo clean

clean-all: clean
    rm -rf web/pkg

# Headless-browser UI smoke test (needs the engine running with a track on deck A).
# First run bootstraps playwright + chromium into scripts/.uitest.
smoke:
    #!/usr/bin/env bash
    set -euo pipefail
    cd scripts/.uitest 2>/dev/null || { mkdir -p scripts/.uitest && cd scripts/.uitest && npm init -y >/dev/null && npm i playwright >/dev/null && npx playwright install chromium; }
    cp ../ui-smoke.mjs .
    node ui-smoke.mjs
