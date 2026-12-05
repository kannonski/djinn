# djinn

A headless, **cross-platform**, AI-driven DJ platform. A Rust engine owns the
soundcard on *any* machine (macOS / Windows / Linux; mobile-as-host later) and
runs completely headless; a phone PWA drives it over the LAN. No hardware
controller — the destination is a full auto-DJ.

> **djinn** = DJ + a headless spirit doing the mixing. Rename freely.

## Core architectural principle

**The entire real-time DJ path is local to the host. Nothing latency- or
quality-critical ever crosses the network.**

| Path | Transport | Why |
|---|---|---|
| Mix → soundcard (the room hears this) | Local: RAM decks → DSP → DAC | Bit-perfect, small buffers. Never networked. |
| Phone as a music source | File **transfer** (not stream) → decoded & analyzed → played from RAM | Lossless, zero jitter. You can't beatmatch a jittery stream. |
| Line-in / other gear | Into the soundcard | Local, lossless. |
| Control (transport, EQ, crossfader, AI triggers) | WebSocket over LAN | Tiny JSON, 1–5 ms on LAN. |
| Broadcast to *remote* listeners (optional, later) | FLAC-over-WS (lossless) or WebRTC (opt-in lossy) | Only place a lossy codec is ever acceptable. |

LiveKit/WebRTC were considered and **rejected for the core path** — Opus is
lossy and WebRTC adds jitter/latency the DAC path must not have.

## Hardware

Output is a **class-compliant USB-C DAC dongle** (USB Audio Class 2.0 = no
drivers, works on every OS; pick one that does **native 44.1 kHz**, not fixed
48k). The dongle carries the **stereo master** to the PA. **Cue / pre-listen
lives on the phone** — the PWA decodes the next track with the WASM build of
`djinn-dsp` and plays it through the phone's own headphone out. Master and cue
are separate devices: no bleed, and the host only needs a stereo out.

## What works today

- **Two-deck mixing engine** — decks decoded into RAM (sample-accurate seek),
  3-band **isolator EQ** per deck (true Linkwitz-Riley band split — EQ at zero
  is a full kill, flat at 1), per-deck **trim** (pre-EQ) and **±8% pitch**
  (varispeed via fractional Q32.32 playhead, interpolated reads) with
  **key lock** (master tempo — equal-power dual-tap shifter counter-rotates
  pitch by 1/rate, smoothed engage/disengage),
  **constant-power crossfader**, master gain,
  **soft-clip limiter**, per-deck + master **peak meters**, parameter smoothing
  (no zipper noise). The realtime callback is lock-free: atomics and `ArcSwap`
  only — no locks, no allocations, no blocking.
- **Perception** (`djinn-dsp`) — BPM (±0.5), beat grid, musical key → Camelot,
  waveform peaks, loudness. Pure Rust DSP, ~1300× realtime, compiled **native
  and WASM** from the same source, verified bit-identical.
- **Load-time windowed-sinc resampling** (`rubato`) — sample-exact duration,
  the realtime path never resamples.
- **Phone PWA** — deck A/B panels (waveform + playhead, tap-to-seek, upload),
  mixer (EQ, meters, crossfader, master), and an **on-device cue player** that
  decodes/analyzes locally via WASM. Installable (manifest + service worker).
- **Ops** — mDNS discovery (`http://djinn.local:8080`), embedded UI (one
  self-contained binary), CLI flags, structured logs, graceful shutdown, CI.

## Layout

```
djinn/
├─ crates/
│  ├─ engine/             # headless audio engine — library + thin binary
│  │  └─ src/
│  │     ├─ lib.rs        # EngineState: decks, mixer params, meters (lock-free)
│  │     ├─ main.rs       # CLI (clap), tracing, graceful shutdown
│  │     ├─ deck.rs       # Track (RAM buffer) + Deck; rubato SRC at load
│  │     ├─ mixer.rs      # isolator EQ, crossfade law, soft clip, smoothing
│  │     ├─ audio.rs      # cpal stream + the real-time mixing callback
│  │     ├─ control.rs    # axum: /ws, /upload/:deck, /track/:deck, /api/status
│  │     ├─ assets.rs     # PWA embedded into the binary (rust-embed)
│  │     └─ discovery.rs  # mDNS: djinn.local / _djinn._tcp
│  ├─ dsp/                # perception: BPM, beat grid, key, waveform, loudness
│  │  └─ src/             # lib.rs (pure DSP, native+wasm) · decode.rs · wasm.rs
│  └─ analyze/            # CLI: decode a file → analysis JSON
├─ web/                   # the PWA (index.html, manifest, sw.js, icon, pkg/)
├─ scripts/build-wasm.sh  # dsp → WASM + JS bindings (web/pkg)
├─ justfile               # task runner (`just` lists recipes)
└─ .github/workflows/ci.yml
```

## Run

```sh
just run                  # build cue WASM + start the host on :8080
# phone on the same Wi-Fi → http://djinn.local:8080
```

Useful flags: `--list-devices`, `--device <substring>`, `--port`,
`--sample-rate`, `--no-mdns`. Logs via `RUST_LOG` (e.g. `RUST_LOG=debug`).

```sh
just analyze track.flac   # perception CLI on any audio file
just check                # what CI runs: fmt + clippy -D warnings + tests
just release              # optimized self-contained binary
```

> PWA install / service worker need a secure context: `localhost` works out of
> the box; over the LAN the app still runs fine in the browser, but offline
> install requires HTTPS (planned: local-CA cert helper).

## Control protocol (WebSocket `/ws`)

Commands (JSON): `{"type":"play","deck":"a"}` · `pause` · `seek{secs}` ·
`gain{value 0..1}` · `trim{value 0..2}` (pre-EQ) ·
`pitch{value ±0.5}` (varispeed rate offset; the Rane's tempo fader) ·
`keylock{on: bool}` (master tempo) ·
`eq{band:"low|mid|high", value 0..2}` (0 = kill, 1 = flat) ·
`xfade{value 0..1}` (A→B) · `master{value 0..1}` · `load{path}` ·
`unload` (not while the deck plays).
State pushes at 10 Hz: per-deck transport/analysis + mixer + peak levels.
Same snapshot at `GET /api/status`; full waveform at `GET /track/:deck`.

## Quality gates

- `cargo test` — 16 tests: DSP ground truth (tempo ±0.5 BPM at 4 tempi, key
  major/minor→Camelot, beat-grid phase lock, loudness math), EQ flatness
  (±1 dB) & kill depth (>20 dB), constant-power law, resampler sample-exactness,
  deck edge cases.
- `cargo clippy -D warnings`, `cargo fmt --check`, wasm32 build — all in CI.

## Roadmap

- [x] M1 — audio spine → real playback (upload → RAM deck → stereo out)
- [x] Perception core, native + WASM (bit-identical)
- [x] M2 — two decks, isolator EQ, crossfader, limiter, meters
- [x] Cross-platform packaging (lib+bin, embedded UI, mDNS, CLI)
- [ ] M3 — library: persistent track store, playlists, multi-track waveform cache
- [ ] M4 — beat sync + timestretch (tempo match without pitch shift)
- [ ] Perception v2 — downbeats, song structure, LUFS, energy embeddings
- [ ] M5 — AI co-pilot: next-track suggestion, cue points, assisted transitions
- [ ] M6 — full auto-DJ from a vibe/energy target
- [ ] (opt) Broadcast: lossless FLAC-over-WS monitor for remote listeners
