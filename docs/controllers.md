# Controllers

djinn watches for a controller to be plugged in and plays the decks from it.
Unplugged, the decks pause. One controller plays at a time.

There are two kinds:

- **Mapped**: a JSON file that says which message does what. Most
  controllers need nothing else. This page is about them.
- **Native**: code, for what a file can't say. The Rane ONE MKII is one
  (`zig/rane.zig`): its motor platters, its displays and Serato's protocol.
  `zig/controllers.zig` shows how a native one is plugged in.

## Add yours

1. Copy [controllers/_example.json](../controllers/_example.json) to
   `~/.config/djinn/controllers/<your controller>.json` (on Windows,
   `%APPDATA%\djinn\controllers\`).
2. Set `match` to a part of its MIDI port's name, as your OS shows it (on
   Linux, as `aseqdump -l` lists it, its client's name first when the port's
   name doesn't start with it).
3. Find what each control sends (below) and write one input per control.
4. Restart djinn and plug the controller in. The log says
   `<name>: plays the decks`, or why a file was left out.
5. When it works, send it as a pull request to [controllers/](../controllers/),
   so it is built in for everyone. Name the file after the controller, in
   lower case: `numark-party-mix-2.json`.

Your own files win over the built-in ones, so you can fix one locally first.

## The file

```json
{
  "name": "Example Controller",
  "match": "Example Controller MIDI",
  "audio": "Example Controller",
  "inputs": [
    { "midi": "90 0B", "do": { "type": "play", "deck": "a" }, "toggle": "playing" },
    { "midi": "90 0C", "do": { "type": "cue", "deck": "a" }, "hold": "on" },
    { "midi": "B0 13", "do": { "type": "gain", "deck": "a" }, "range": [0, 1] },
    { "midi": "90 3F", "is": "shift" },
    { "midi": "90 0B", "shift": true, "do": { "type": "jump", "deck": "a", "at": 0, "now": true } }
  ],
  "lights": [
    { "midi": "90 0B", "deck": "a", "when": "playing" }
  ]
}
```

| Field | |
|---|---|
| `name` | Shown in Settings and the log. |
| `match` | A part of the name of its MIDI ports, input and output. |
| `audio` | Optional: a part of its sound card's name. While it is plugged in, that card is the output; unplugged, the output goes back. |
| `inputs` | One per control. |
| `lights` | One per light djinn keeps up. |

### Inputs

`midi` is two bytes in hex, as controller manuals list them: the status, with
the channel in it, and the note or controller number. `90 0B` is note 11 on
channel 1; `B1 07` is controller 7 on channel 2. A note off (`8n`) and a note
on at velocity 0 both count as letting go.

`do` is a command, exactly the JSON the page sends djinn over its WebSocket
(see [Commands](#commands)). How the control fills it in:

| With | The control is | djinn sends `do`… |
|---|---|---|
| nothing | a button | when pressed |
| `"hold": "on"` | a button held | with `"on": true` when pressed, `"on": false` when let go |
| `"toggle": "<state>"` | a button that turns something on and off | with `"on"` the opposite of that state, when pressed |
| `"range": [lo, hi]` | a knob or fader | with `"value"` from `lo` (at 0) to `hi` (at 127), each time it moves |

`"is": "shift"` makes a button the shift: held, the inputs with
`"shift": true` count instead of the plain ones on the same message.

### Lights

| Field | |
|---|---|
| `midi` | What to send, as for inputs; the third byte is `on` or `off`. |
| `deck` | `"a"` or `"b"`. |
| `when` | The state it shows: `playing`, `sync`, `keylock`, `loop`, `loaded`, `hotcue` (with `"slot"`: 1 to 8), `stem` (with `"stem"`: `vocals`, `drums`, `bass` or `other`). |
| `on`, `off` | The values sent: 127 and 0 unless said. |

djinn sends every light when the controller is plugged in, then each one that
changes, and turns them off when it lets the controller go.

### Commands

The ones a controller uses most; `web/src/lib/protocol.ts` and `Command` in
`zig/server.zig` have them all.

| `type` | Fields | |
|---|---|---|
| `play` | `deck`, `on` | `on: false` pauses |
| `pause` | `deck` | |
| `cue` | `deck`, `on` | pressed, let go |
| `sync` | `deck`, `on` | |
| `keylock` | `deck`, `on` | |
| `gain` | `deck`, `value` 0–1 | the channel fader |
| `trim` | `deck`, `value` 0–2 | |
| `eq` | `deck`, `band` (`low`, `mid`, `high`), `value` 0–2 | 0 kills, 1 is flat |
| `filter` | `deck`, `value` −1–1 | |
| `pitch` | `deck`, `value` | the tempo fader, as a rate offset (±0.08 for ±8 %) |
| `xfade` | `value` 0–1 | A to B |
| `master` | `value` 0–1 | |
| `hotcue` | `deck`, `value` 1–8 | plays it, or sets it when empty |
| `hotcue_clear` | `deck`, `value` 1–8 | |
| `loop` | `deck`, `value` (beats) | from the beat just played; resizes a loop that plays, or ends it when it is that long |
| `loop_scale` | `deck`, `value` (0.5, 2) | the loop that plays, that many times as long from its start |
| `loop_in`, `loop_out`, `reloop` | `deck` | |
| `jump` | `deck`, `at` (beats), `now` | `now: true` lands at once, not on the next beat |
| `stem` | `deck`, `stem`, `value` 0–1 | |
| `fx` | `deck`, `fx` (an effect), `on`, `value` | |
| `plan` | `deck` (the one coming in), `kind`, `at`, `beats` | arms a transition; `plan_cancel` drops it |
| `plan_ride` | `value` 0–1, or none | a blend, stems or custom transition that far through by hand (armed, it starts on the next bar); no value lets its beats run it on |

## Finding what a control sends

- macOS: [MIDI Monitor](https://www.snoize.com/MIDIMonitor/).
- Linux: `aseqdump -l`, then `aseqdump -p <port>`.
- Windows: [MIDI-OX](http://www.midiox.com/).
- Or the controller's MIDI chart, often in its manual. Many publish one.

## Not yet in mappings

Jog wheels (scratch and nudge), 14-bit faders and displays need code for
now. A native controller can do them; so could new fields here.
