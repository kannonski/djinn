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
| The models | `zig/stems/*.zig` | MLX, on Apple GPUs (below). |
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

Stems, sections, beats and downbeats, styles and moods run on MLX, which uses
Apple's GPU. Without them djinn still finds the beat grid and the key itself
(`zig/analysis.zig`, `zig/keynet.zig`); there are no stems, sections or
styles.

MLX also runs on Linux with CUDA or on the CPU, so the first step there is
building `zig/bundle/mlx.zig` without Metal. Windows would need another
runtime under the same tools (`zig/stems/main.zig` and the others), such as
ONNX Runtime.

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
