# Porting djinn to Linux and Windows

djinn is played on macOS today. The host builds for Linux and Windows and CI
builds it for both on every push, so a port is about filling in what is
missing, not untangling it. This page lists what is missing and where it
goes.

## Build and test for another OS

From any computer, as Zig cross-compiles:

```sh
zig build -Dtarget=x86_64-linux-gnu      # zig-out/bin/djinn
zig build -Dtarget=aarch64-linux-gnu     # a Raspberry Pi 4 or 5, 64-bit
zig build -Dtarget=x86_64-windows-gnu    # zig-out/bin/djinn.exe
```

On the OS itself, `zig build test` and `zig build run`. `zig build play` plays
one file and prints how the sound card keeps up: the first thing to check on
a new machine.

## Where the differences live

| | File | |
|---|---|---|
| Sound output | `zig/ma_out.c`, `zig/output.zig` | miniaudio: Core Audio, ALSA, PulseAudio, JACK, WASAPI. Works everywhere. |
| Decoding | `zig/decode.zig` | miniaudio for MP3, FLAC and WAV everywhere; M4A and the rest through FFmpeg (built into the bundle, or `ffmpeg` on PATH). |
| MIDI | `zig/midi.zig`, `zig/midi/*.zig` | one backend per OS behind one interface (below). |
| Everything else | `zig/platform.zig` | mapping a file, ending a child process, the computer's name, Ctrl-C. |
| The models | `zig/stems/*.zig` | MLX on Apple GPUs, ONNX Runtime everywhere (below). |
| The app | `zig/app.zig`, `zig/bundle.zig` | the macOS app and its menu bar item. |

## What is missing

### MIDI on Linux and Windows

Without it, controllers are not seen; everything else works. `zig/midi.zig`
says what a backend provides: `Device` (open by a part of the name, send,
close) and `Watch` (devices plugged in and out). The bytes read go through
`midi.Parser`, which already handles running status and SysEx.

- **Linux**, `zig/midi/alsa.zig`: ALSA's sequencer, loaded with `dlopen`
  as miniaudio loads ALSA, so djinn still builds without the headers.
- **Windows**, `zig/midi/winmm.zig`: WinMM's `midiIn*` and `midiOut*`.

`zig/midi/coremidi.zig` is the one to read first. To test without a
controller, a virtual port works: `snd-virmidi` on Linux, loopMIDI on
Windows, and a mapping whose `match` is its name (docs/controllers.md).

### The models on Linux and Windows

Stems, sections, beats and downbeats, styles and moods run on MLX (Apple's
GPU, or the CPU on Linux) or on ONNX Runtime (`zig/stems/ort.zig`): CUDA,
DirectML, Core ML or the CPU. `zig build tools` builds the five tools on any
OS: on Linux with MLX for the CPU built in, unless `-Dmlx=PREFIX` links an
mlx-c instead (one built for CUDA, say); on Windows with ONNX Runtime alone.
Every tool takes `--backend` and `--threads`; `auto`, the default, is the
engine its own model ran fastest on here: where more than one can run it,
the tool times each once and keeps the pick in `~/.cache/djinn/<tool>-engine`
(`zig/stems/engine.zig`). On an 8-core x86 box, beats and styles went to ONNX
Runtime, moods and allin1 to MLX; `djinn-sections --split` splits on
djinn-stems' pick. The host reads `djinn-stems --engine`'s speed and the memory at
start (`zig/spec.zig`): at 3× playback and 16 GB everything runs while a deck
plays, with 8 GB stems and beats only, below that the models run only while
no deck plays. Analysis made ahead is used on any computer.

#### MLX on the CPU

The Linux tools take the same weights as the Mac, nothing exported, and
OpenBLAS at run time (`libopenblas0` on Debian and Ubuntu, or another CBLAS
named by `DJINN_BLAS`). `zig/bundle/mlx_cpu/blas.c` loads it at first use,
names its kernels from CPUID (OpenBLAS reads some virtual CPUs wrong and
crashes) and keeps it to one thread; `OPENBLAS_CORETYPE` and
`OPENBLAS_NUM_THREADS` win. On the CPU, SCNet runs in float32 (most CPUs
emulate float16) and MLX's compile is off (it would run a C++ compiler at
first use, for nothing).

MLX's CPU backend is written for Apple's; elsewhere its loops are scalar.
`zig/bundle/mlx_cpu/` changes that, applied by the build (which needs
`patch`):

- `vec_simd.h`: MLX's vector type on GCC and Clang vector extensions, as wide
  as the CPU the tools are built for;
- `conv.patch`: depthwise and 1×1 convolutions (EffNet's) without MLX's
  naive loops;
- `copy.patch`: contiguous copies in one go.

Stems come out as MLX makes them on the Mac's CPU (within 99 dB); beats,
sections, styles and moods as ONNX Runtime makes them. On one core of a QEMU
VM with AVX2, for a 6-minute track:

| | MLX | ONNX Runtime |
|---|---|---|
| Beats | 26 s | 26 s |
| Styles | 45 s | 46 s |
| Moods | 5 s | 4 s |
| Sections, from kept stems | 90 s | 272 s |
| Stems | 9.5 s a segment (≈ 390 s) | 7.1 s (≈ 290 s) |

The vectors are as wide as the CPU the tools are built for:
`-Dcpu=x86_64_v3` (AVX2) takes moods from 8.5 s to 4.8 s against
`x86_64_v2`. `zig build tools -Dtarget=x86_64-linux-gnu -Dlevels` builds
them once a level, in `bin/x86-64-v2`, `-v3` and `-v4`; the host starts the
highest this CPU runs.

#### ONNX Runtime

ONNX Runtime is Microsoft's build (its releases, or the `onnxruntime` wheel's
library): beside the tool, in `~/.cache/djinn/onnxruntime/`, or named by
`DJINN_ORT`. djinn sets `ORT_DISABLE_TELEMETRY`: 1.32's builds
send usage events otherwise.

The graphs it runs, in `~/.cache/djinn`:

| Graph | Made by | From |
|---|---|---|
| `beat_this-final0.onnx` | `scripts/onnx/beatthis.py` | the Beat This! checkpoint |
| `allin1/<fold>.onnx` | `scripts/onnx/allin1.py` | the ten `.pth` folds |
| `maest-519l/model.onnx` | `scripts/onnx/maest.py` | `model.safetensors` (beside `config.json`) |
| `effnet/*.onnx` | Essentia's, as they are | |
| `scnet_roformer.onnx` | MSST's PyTorch model, STFT outside, FFTs as matrix products | the script is not in the repository yet |

The CPU front ends (spectrograms) are djinn's, the same as on MLX. On the
CPU the results are MLX's: beats identical on 30 tracks in 30, sections
identical (with TF32 off), the top five styles identical on 12 in 12, moods
within 0.001.

Still missing:

- the SCNet export script, and a place to download the graphs and ONNX
  Runtime from;
- on the CPU engine, a cap on the threads live work takes, and stems and
  beats at most while a deck plays: the models would compete with the sound.

#### On a server

`djinn --analyse DIR` opens no device and serves no page: it finds what the
decks would find ahead for the library in `DIR` (tags, bpm and key, styles
and moods, beats and sections), keeps it in `DIR/.djinn` and stops. It walks
the folder each time it starts, so run it again (from cron, say) for new
tracks. `scripts/image.sh IMAGE:TAG` builds and pushes it as a Linux x86-64
image: djinn, the tools once a CPU level, ONNX Runtime and OpenBLAS, no
weights; `/opt/djinn/fetch-weights.sh` gets them, and the ONNX Runtime
graphs above, put in `~/.cache/djinn` by hand, make each tool pick its
fastest engine.

`djinn --serve DIR` keeps it analysed instead of stopping, and serves it to
the djinns that add it as a source (docs/domain.md, Library): `GET /v1` (its
name, whether tracks may be downloaded), `GET /v1/sync` (its journal from an
offset, with the embeddings, beats and sections its lines speak of, as
`zig/pack.zig` parts; it waits for news up to `wait` seconds), `GET
/v1/audio?id=N` (with ranges) and `POST /v1/rescan`. All but `/healthz` want
`Authorization: Bearer $DJINN_TOKEN` when it is set. On Linux it watches the
folder (inotify), and walks it a few seconds after audio files land or
leave; elsewhere, and in case a watch was lost, every `--rescan` minutes.
What a walk adds is followed at once, even while older tracks are analysed.

### Windows details

- `platform.map` reads a file whole instead of mapping it (`MapViewOfFile`
  would save the memory).
- `platform.onQuit` does nothing (`SetConsoleCtrlHandler`).
- `platform.hostName` and `lan.zig` give no name or LAN address, so the
  phone's QR code needs one (`GetComputerNameExW`, `GetAdaptersAddresses`).
- The config folder is `%APPDATA%\djinn`; the caches still follow `HOME`
  or `USERPROFILE`.

### An app

On macOS, djinn.app runs without a Terminal and keeps an item in the menu bar
(`zig/app.zig`). Linux and Windows run the host from a terminal and open
`http://localhost:8080` in a browser; a tray icon or a desktop file would be
welcome.

## Tell us

Open an issue with the "Port" template: the OS, the machine, the sound card,
what `zig build play` printed, and what worked or didn't.
