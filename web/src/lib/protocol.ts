// What seyir sends and takes (zig/server.zig): the state over /ws at 30 Hz,
// the commands back, and the JSON of each GET the page asks for.

export type DeckId = 'a' | 'b';
export const DECKS: DeckId[] = ['a', 'b'];
export const other = (d: DeckId): DeckId => (d === 'a' ? 'b' : 'a');

export type Fx = { on: boolean; amount: number; beats: number };
export const FX_KINDS = ['echo', 'ping', 'dub', 'spiral', 'reverb', 'flanger', 'phaser', 'chorus', 'sweep', 'gate', 'pan', 'roll', 'reverse', 'brake', 'pitch', 'crush', 'drive', 'noise'] as const;
export type FxKind = (typeof FX_KINDS)[number];
/** A scratch sound's file as the page names it. */
export const soundName = (file: string) => file.replace(/\.[^.]+$/, '');
/** The effects by family, as the menu and Settings show them. */
export const FX_GROUPS: [string, FxKind[]][] = [
  ['Delay', ['echo', 'ping', 'dub', 'spiral', 'reverb']],
  ['Mod', ['flanger', 'phaser', 'chorus', 'sweep']],
  ['Rhythm', ['gate', 'pan', 'roll', 'reverse']],
  ['Colour', ['brake', 'pitch', 'crush', 'drive', 'noise']],
];
/** Effects whose `beats` mean nothing. */
export const FX_BEATLESS: FxKind[] = ['pitch', 'crush', 'drive'];
/** Six effects both decks share (zig/rack.zig): a paddle turns the armed ones on for its deck. */
export interface RackState {
  kinds: FxKind[];
  armed: boolean[];
  paddle: [boolean, boolean];
  /** The favourites the menu and PARAMETER keep to: bit k for FX_KINDS[k]. */
  fav: number;
}
export const isFav = (r: RackState, k: FxKind) => ((r.fav >> FX_KINDS.indexOf(k)) & 1) === 1;
/** `scratch`: the scratch sounds to load; `techniques`: the pads scratch. */
export type PadMode = 'cues' | 'sections' | 'stems' | 'scratch' | 'techniques';
export type StemName = 'drums' | 'bass' | 'other' | 'vocals';
export type StemPreset = 'all' | 'acapella' | 'instrumental' | 'beat';
export type Progress = 'none' | 'waiting' | 'splitting' | 'ready' | string;

export interface DeckState {
  playing: boolean;
  gain: number;
  trim: number;
  /** Its track's loudness, LUFS, once measured. */
  lufs: number | null;
  pitch: number;
  keylock: boolean;
  sync: boolean;
  eq: [number, number, number];
  filter: number;
  fx: Record<FxKind, Fx>;
  stems: Progress;
  sections: Progress;
  /** Changes when the sections do. */
  sections_gen: number;
  stem_levels: Record<StemName, number>;
  /** Its pads play its stems, not its cues (here and on the Rane). */
  /** What the pads play, the page's and the Rane's alike. */
  pads: PadMode;
  /** The scratch pad whose sound the deck has loaded. */
  sound: number | null;
  /** The scratch technique held for it, and how it plays: 1 as written. */
  scratch: string | null;
  scratch_velocity: number;
  scratch_length: number;
  technique_page: number;
  loaded: boolean;
  /** The engine's number for the track on the deck: changes with each load and once analysed. */
  track: number;
  name: string;
  position_secs: number;
  rate: number;
  duration_secs: number;
  bpm: number;
  key: string;
  camelot: string;
  cue_secs: number;
  hotcues_secs: (number | null)[];
  loop_in_secs: number | null;
  loop_out_secs: number | null;
  looping: boolean;
  bar_shift: number;
  /** The DJ's bar 1s, as grid beats. */
  bar_one: (number | null)[];
  meter: number;
  jump_to: number | null;
  /** A server's track on its way: bytes so far of how many, or why it did not come. */
  fetch: { name: string; got: number; total: number; failed: string } | null;
  /** Where its track plays from (`Reach`). */
  reach: Reach;
}

export type PlanKind = 'cut' | 'blend' | 'echo' | 'stems' | 'custom' | 'roll' | 'scratch';

export interface PlanState {
  state: 'armed' | 'running';
  kind: PlanKind;
  to: DeckId;
  /** The outgoing deck's grid beat it starts on; null: the next bar. */
  at: number | null;
  /** The incoming deck's grid beat heard first. */
  entry: number;
  beats: number;
  /** Beats into it, once running. */
  beat: number;
  taken: Record<DeckId, string[]>;
  /** dB the incoming deck is matched by: its trim, lows, mids, highs. */
  match: [number, number, number, number] | null;
  /** Kind custom: the id of the transition from Settings. */
  transition: string | null;
  /** Kind scratch: its techniques, in turn. */
  session: string[] | null;
  /** Where the DJ's hand has it, 0 to 1; null while its beats run it. */
  ride: number | null;
}

export type Pass = 'analysis' | 'styles' | 'beats' | 'sections';

export interface LibraryState {
  cursor: number | null;
  row: number | null;
  count: number;
  total: number;
  analysed: number;
  styled: number;
  embedded: number;
  beats: number | null;
  sections: number | null;
  missing: number;
  scanning: boolean;
  /** The passes stopped in Settings. */
  off: Record<Pass, boolean>;
  gen: number;
  /** The tempos the library shows, whole BPM: others halved or doubled into them. */
  bpm: [number, number];
  /** The library track on each deck. */
  decks: [number | null, number | null];
  lists: number;
}

export interface State {
  version: string;
  build: string;
  sample_rate: number;
  device: string;
  xfade: number;
  master: number;
  quantize: boolean;
  /** Stem presets echo out the stems they turn off, or cut them. */
  stem_echo: boolean;
  /** Armed mixes match the incoming track's loudness and tone. */
  level_match: boolean;
  /** Changes when the transitions kept do: ask /api/transitions again. */
  transitions: number;
  rack: RackState;
  /** The scratch bank's sounds by slot, null where empty. */
  sounds: (string | null)[];
  /** Peaks since the last state; `hot`: the master's before its soft clip, held 3 s (over 1, it clips). */
  levels: { a: number; b: number; master: number; hot: number };
  decks: Record<DeckId, DeckState>;
  plan: PlanState | null;
  library: LibraryState | null;
  computer: Computer;
  record: RecordState;
}

/** The set recorded into ~/Music/seyir Recordings: the master as heard, with
 * a tracklist. Not `can` while the decks go to a mixer in hardware. */
export interface RecordState {
  can: boolean;
  on: boolean;
  secs: number;
  /** The recording's file name, or the last one's. */
  file: string | null;
  /** Seconds of silence where the disk fell behind. */
  gaps: number;
  /** Why the last one stopped, if it was not asked to. */
  failed: string | null;
}

/** Which models run while a deck plays. Where seyir-stems splits `need`
 * times faster than playback: stems and beats with `light_gb` of memory,
 * sections, styles and moods too with `need_gb`. The rest runs only while
 * nothing plays; what is already analysed is used everywhere. */
export interface Computer {
  tier: 'measuring' | 'live' | 'stems' | 'offline';
  speed: number | null;
  /** The engine seyir-stems picked: mlx, cuda, directml, coreml or cpu. */
  engine: string;
  memory_gb: number;
  need: number;
  need_gb: number;
  light_gb: number;
  live_stems: 'deciding' | 'on' | 'offline' | 'off' | null;
}

export type Command =
  | { type: 'master'; value: number }
  | { type: 'play' | 'pause'; deck: DeckId }
  | { type: 'seek'; deck: DeckId; secs: number }
  | { type: 'pitch'; deck: DeckId; value: number }
  | { type: 'keylock'; deck: DeckId; on: boolean }
  | { type: 'trim'; deck: DeckId; value: number }
  /** The mixer on screen: the channel fader, an EQ band (1 flat, 0 cut, 2 +6 dB), the filter (−1 low-pass to 1 high-pass), the crossfader. */
  | { type: 'gain'; deck: DeckId; value: number }
  | { type: 'eq'; deck: DeckId; band: 'low' | 'mid' | 'high'; value: number }
  | { type: 'filter'; deck: DeckId; value: number }
  | { type: 'xfade'; value: number }
  | { type: 'sync'; deck: DeckId; on: boolean }
  /** The CDJ cue button: `on` pressed, then released. */
  | { type: 'cue'; deck: DeckId; on: boolean }
  | { type: 'bar_one'; deck: DeckId; at: number; on?: false }
  | { type: 'jump'; deck: DeckId; at?: number; now?: boolean }
  | { type: 'hotcue'; deck: DeckId; value: number }
  | { type: 'hotcue_clear'; deck: DeckId; value: number }
  /** `value` beats from the beat just played; resizes a loop that plays, or ends it when it is that long. */
  | { type: 'loop'; deck: DeckId; value: number }
  /** The loop that plays, `value` times as long from its start. */
  | { type: 'loop_scale'; deck: DeckId; value: number }
  | { type: 'loop_in' | 'loop_out' | 'reloop'; deck: DeckId }
  | { type: 'stem'; deck: DeckId; stem: StemName; value: number }
  /** A second press of the same preset gives all the stems back. */
  | { type: 'stem_preset'; deck: DeckId; preset: StemPreset }
  | { type: 'pad_mode'; deck: DeckId; pads: PadMode }
  | { type: 'stem_echo'; on: boolean }
  | { type: 'level_match'; on: boolean }
  | { type: 'fx'; deck: DeckId; fx: FxKind; on?: boolean; value?: number; beats?: number }
  /** A slot's effect, armed, amount or beats; without a slot, every armed one's. */
  | { type: 'rack'; slot?: number; fx?: FxKind; on?: boolean; value?: number; beats?: number; step?: number; fav?: boolean }
  | { type: 'sound'; slot: number; deck: DeckId }
  /** A technique held for the deck; null lets go. */
  | { type: 'scratch'; deck: DeckId; technique: string | null }
  | { type: 'technique_page'; deck: DeckId; step: number }
  | { type: 'scratch_feel'; deck: DeckId; velocity?: number; length?: number }
  | { type: 'paddle'; deck: DeckId; on: boolean }
  /** The DJ's sections, kept with the track; no list goes back to the analysis'. */
  | { type: 'sections'; deck: DeckId; track: number; list?: { start: number; label: string }[] }
  | { type: 'bpm_range'; range: [number, number] }
  | { type: 'unload'; deck: DeckId }
  | { type: 'analysis'; pass: Pass; on: boolean }
  /** Blend, stems or custom by hand, 0 to 1 of the way; no value: on by its beats from there. */
  | { type: 'plan_ride'; value?: number }
  | { type: 'plan'; kind: PlanKind; deck: DeckId; at?: number; entry: number; beats: number; transition?: string; session?: string[] }
  | { type: 'plan_cancel' }
  /** `name`: the file's, without its extension. */
  | { type: 'record'; on: boolean; name?: string };

/** Base64 of one byte a point, `rate` points a second. */
export type Bands = { rate: number; low: string; mid: string; high: string };
/** The stems' waveform as the engine splits them: a binary message after the state (server.zig `stemPieces`). */
export const STEMS_PIECE = 1;
export const STEMS_WIRE: StemName[] = ['drums', 'bass', 'vocals', 'other'];

export interface Analysis {
  sample_rate: number;
  duration_secs: number;
  bpm: number;
  beat_offset_secs: number;
  steady: boolean;
  beats: number[];
  /** Grid beats each bar starts on. */
  downbeats: number[];
  meter: number;
  key: { tonic: string; mode: string; camelot: string; confidence: number };
  bands?: Bands;
}

/** GET /track/:deck, and an upload's answer. */
export interface TrackJson {
  name: string;
  duration_secs: number;
  bpm: number;
  key: string;
  camelot: string;
  analysis: Analysis;
}

/** allin1's sections (GET /sections/:deck), seconds in. */
export interface Section {
  start: number;
  label: string;
  p: number;
  strength: number;
}

/** GET /api/library/peek: a library track as a deck would find it. */
export interface PeekJson {
  name: string;
  duration_secs: number;
  bpm: number;
  bar_shift: number;
  /** Seconds, not beats: the decks count them in beats. */
  bar_one: (number | null)[];
  analysis: Analysis;
  sections: Section[];
}

/** id, number, name, bpm, camelot, key, styles, mood, tone, where it plays from (`Reach`) */
export type LibRow = [number, number | null, string, number | null, string, string, string, string, string, Reach];
/** 0 its folder, 1 its server (☁), 2 nowhere now: its server is offline and it is not in the cache, 3 downloaded into the home (☁✓). */
export type Reach = 0 | 1 | 2 | 3;
/** A crate from words (GET /api/words): what was read, and its picks' energies. */
export interface WordsPart {
  styles: string[];
  query: string;
  go: 'hold' | 'lift' | 'peak' | 'ease' | 'switch';
  pool: number;
  loose: boolean;
  picks: number;
}
export interface WordsJson {
  name: string;
  n: number;
  vocals: 'any' | 'vocal' | 'inst';
  key: 'any' | 'mix';
  unread: string[];
  parts: WordsPart[];
  picks: [number, string, number, string, number, ...unknown[]][];
}
export interface LibWindow {
  count: number;
  from: number;
  rows: LibRow[];
  decks: [LibRow | null, LibRow | null];
}

/** [id, name, bpm, camelot, likeness] */
/** id, name, bpm, camelot, likeness, styles */
export type AlikeRow = [number, string, number, string, number, string];

/** [id, name, bpm, camelot, energy 1-10 (0 unknown), style, title, artist, year, label, vocal, tone, mood] */
/** …, the tempo it starts and ends at (null: unknown). */
export type JourneyRow = [number, string, number | null, string, number, string, string, string, number | null, string, boolean | null, string, string, number | null, number | null];
export interface JourneyJson {
  root: JourneyRow;
  picks: JourneyRow[];
}

export type ListKind = 'history' | 'gig' | 'crate';
export interface List {
  id: number;
  kind: ListKind;
  name: string;
  n: number;
  first: number;
  /** How many of its tracks' stems are kept, when they are to be. */
  stems: number | null;
  /** How many are servers' tracks. */
  streams: number;
  /** How many play without a server (a folder's, or downloaded), when they are to be downloaded. */
  down: number | null;
}
export interface ListsJson {
  gen: number;
  keeps: boolean;
  lists: List[];
}

/** A server the library follows (GET /api/sources). */
export interface Server {
  name: string;
  url: string;
  shown: boolean;
  state: 'connecting' | 'online' | 'offline' | 'refused';
  /** Its journal: how much this home has read, and how much there is. */
  read: number;
  end: number;
  /** Its tracks shown. */
  tracks: number;
  download: boolean;
}
export interface SourcesJson {
  folder: { name: string; drive: boolean; tracks: number } | null;
  servers: Server[];
}
