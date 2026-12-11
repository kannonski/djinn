# Contributing

Thanks for helping. The most useful things right now are controller
mappings, transitions, effects, and the Linux and Windows ports.

## Set up

- [Zig 0.17.1](https://ziglang.org/download/) and Node.js 22 or later.
- `cd web && npm ci`, once.
- `zig build test` for the engine, `cd web && npm run check` for the page.
  CI runs both on macOS and Linux and builds for Windows.

`zig build run` starts the host on http://localhost:8080. `zig build` builds
the page too, with Vite, so there is nothing else to start.

To try a change without touching your own library, settings or controller,
give seyir another home and port:

```sh
mkdir -p /tmp/seyir-home/Music && cp some-tracks/*.mp3 /tmp/seyir-home/Music/
HOME=/tmp/seyir-home zig build run -- --port 8094 --no-controllers
```

## Where things go

### A MIDI controller

A JSON file in [controllers/](controllers/), no code:
[docs/controllers.md](docs/controllers.md). Say in the pull request which
controller you tested it on. A controller that needs code (jog wheels,
displays, motors) is a native one, like `zig/rane.zig`.

### A transition

Draw it in Settings → Transitions, then **Save file**, and add the file to
[transitions/](transitions/). Shared transitions show up for everyone next to
the four built in. Give it a name a DJ would say ("Reverb wash"), and say in
the pull request on what kind of tracks it works.

### An effect

Effects are in `zig/fx.zig`; each one is a type with `begin` and `run`, run
on the audio thread.

1. Add it to `Kind`, at the end.
2. Put it in `order`: repeats and pitch first, delays and reverb last.
3. Add its `Spec` at the same place as in `Kind`: what `amount` and `beats`
   mean, their defaults, the range of `beats`.
4. Add a field of its type to `Chain` (and its buffers to `Part` if it
   keeps any). `begin` says whether it sounds in the next frames, `run`
   changes them in place. Nothing on the audio thread may allocate, lock or
   wait.
5. Add it to `FX_KINDS` and a group of `FX_GROUPS` in
   `web/src/lib/protocol.ts`.
6. A test that it does what it says (see the others), and `zig build bench`
   before and after: the `fx` lines must not move.

### Linux or Windows

[docs/porting.md](docs/porting.md) lists what is missing, file by file.

### The page

`web/src`: Svelte 5 and TypeScript. `components/` are the parts of the
screen, `lib/` the state and the protocol, `app.css` the colours and sizes.
The page talks to the host over one WebSocket (`lib/protocol.ts`, `Command`
in `zig/server.zig`). For a change you can see, put a screenshot in the pull
request. A look that DJs would disagree on goes in as a choice in Settings.

Icons are `<Icon name="…" />`, from `lib/icons.ts`: Lucide's, plus a few of
seyir's own drawn the same way (24 units, a 2-unit round stroke).
`scripts/lucide-icon.py <name>` prints a Lucide icon's line for it. The logo
is `web/public/icon.svg`, `favicon.svg` below 32 px, and `zig/app/icon-*.svg`
for the Mac app (`scripts/app-icon.sh` makes `seyir.icns`).

## How the code is written

- The words on screen and in code are in [docs/domain.md](docs/domain.md);
  use them, and add one there when you need a new one.
- Comments say what the code can't: why, a measurement, a trap. Not what the
  next line does.
- On the audio path, measure: `zig build bench` prints nanoseconds per frame.
- [zig/README.md](zig/README.md) explains each part; change it with the part.

## Pull requests

- One thing per pull request, with its tests.
- `zig build test` and `npm run check` pass.
- Nothing you can't share: no audio files, no model weights, no keys.

By contributing you agree that your contribution is under the MIT licence.
