# djinn engine in Zig

Port of `crates/engine` (mixer, decks, realtime render) and `crates/dsp`
(analysis), plus rubato's sinc resampler.

```sh
zig build test     # unit tests
zig build bench    # load and mix timings (ReleaseFast) next to the Rust engine's
zig build          # zig-out/bin/djinn (host) and djinn-play
zig build run -- --device NAME   # host: open http://<hostname>.local:8080 on the phone
zig build -Dtarget=aarch64-linux-gnu   # same for a Raspberry Pi 4 (64-bit OS)
```

`djinn-play --list-devices`, then `djinn-play [--device NAME] [--period
FRAMES] [--exclusive] track.flac`. It prints the callback's render load, the
longest gap between callbacks, gaps longer than the device buffer, and on
Linux the ALSA underrun count and the audio thread's scheduling policy.

`djinn` is the engine host: same control plane as the Rust engine
(`zig/server.zig`, on `std.http` and `std.Io`), so `web/` works unchanged and
is embedded in the binary.

Differences from the Rust engine:

- FFTs use [PFFFT](https://github.com/marton78/pffft) (real transforms, NEON/SSE),
  pinned in `build.zig.zon` and compiled from C by `zig build`.
- Loading runs analysis and resampling concurrently: key detection beside
  onset/tempo, each stereo channel resampled on its own task.
- The mixer processes both decks' left and right channels as one 4-lane
  vector, and skips the key-lock taps while no deck uses them.
- Seek, load and play/pause go through a command queue; the audio thread owns
  the playhead. The Rust callback writes its playhead back after each block,
  losing a seek or load that arrives mid-block.
- A replaced track goes back to the control side to be freed; the Rust
  callback can drop the last `Arc<Track>` and free it on the audio thread.
- Output goes through [miniaudio](https://miniaud.io) (`zig/ma_out.c`) instead
  of cpal: ALSA directly on Linux (no PulseAudio/PipeWire), realtime thread
  priority requested, the device's own rate by default (`--rate` lets miniaudio
  resample, which the player flags).
- Decoding: WAV, FLAC and MP3 with miniaudio's decoders (dr_libs; MP3 gapless),
  everything else through `ffmpeg` if it is on PATH, instead of symphonia;
  ffmpeg's output is read from the pipe as it comes, so a long AAC or Opus
  file costs its decoded size once. NaN and infinite samples decode as silence.
- Resampling keeps timing: djinn trimmed rubato's `output_delay` from output
  that has none, so tracks resampled at load (e.g. 48 kHz files on a
  44.1 kHz device) played early, by 1.3 ms from 48 kHz.

The port was first checked bit-identical to the Rust engine. It now uses
Zig's own math and the changes above, so outputs differ in the last bits
(mixer within 4e-5, about one 16-bit step).

- The control plane runs on `std.Io` tasks (one per connection, plus one
  pushing state per WebSocket) instead of tokio. Uploads decode from memory.
  JSON numbers are f32 in their shortest form, NaN/inf as null, like
  serde_json. A device switch keeps the decks playing and resamples loaded
  tracks if the rate changes; the Rust engine reopens with the old tracks.
  The page's build stamp is a hash of the embedded web files, not a build
  timestamp.

Not ported yet: mDNS (the host prints `<hostname>.local`, which macOS and
Avahi already answer), WASM build.

## Stems (macOS)

`djinn-stems` splits a track into drums, bass, other and vocals with
HTDemucs on the GPU, through Apple's MLX C API (`zig/stems/`). It needs
`brew install mlx-c` and Meta's checkpoint, read as is (`zig/stems/torch.zig`
reads torch.save's zip and pickle; the SHA-256 prefix in the file name is
checked). It is looked for in `~/.cache/djinn`, then in torch's cache, where
demucs puts it:

```sh
curl -fL --create-dirs -o ~/.cache/djinn/955717e8-8726e21a.th \
  https://dl.fbaipublicfiles.com/demucs/hybrid_transformer/955717e8-8726e21a.th
```

```sh
zig build stems                        # zig-out/bin/djinn-stems
djinn-stems [--out DIR] track.mp3      # DIR/<source>.wav, float32 stereo 44.1 kHz
```

- float16 by default; a batch that overflows (none seen so far) makes it
  start again in float32. `--float32` forces float32.
- Output is streamed: each block is written once no later segment overlaps
  it, and the files are renamed into place only when complete. Memory does
  not grow with the track beyond the decoded input.
- `--overlap` (default 0.25, as upstream) trades speed for a different
  segmentation: 0.1 changes the stems by 17-28 dB SNR, exactly as it does in
  PyTorch; whether that is worse is unmeasured.

M5 Pro, 7.3-minute track: 112x real time (4.1 s end to end), 0.5 GB of RAM,
1.3 GB on the GPU; `--float32` 73x. A 58-minute file: 111x, 1.6 GB of RAM.
Against Meta's PyTorch model (float32, MPS) the stems differ by 43-59 dB
(float16) and 49-61 dB (float32) below the signal, and the four stems sum
back to the input within about -40 dB.
