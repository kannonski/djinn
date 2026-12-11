// A track as the page knows it, whether on a deck or not loaded yet: its
// pieces, filled in as they come, and its bars and sections as counted
// from them. Everything that draws or counts takes a Track, not a deck.
import type { DeckId, DeckState, PeekJson, Section, TrackJson } from './protocol';
import { DECKS, STEMS_PIECE, STEMS_WIRE } from './protocol';
import { onPiece, onState, pos } from './live.svelte';
import { clamp, lastAtOrBelow } from './util';
import { SvelteMap } from 'svelte/reactivity';
import { BANDS, STEMS, envelopes, normOf, type Envelopes } from './wave';

export const LABEL_INK: Record<string, string> = {
  intro: '#8fbcff', verse: '#c9a6ff', chorus: '#ffc65c', inst: '#5fe8b4', outro: '#8fbcff', break: '#ff8cb8',
  bridge: '#ff9b7a', solo: '#ffd98a', buildup: '#c9a6ff', drop: '#ffc65c', breakdown: '#ff8cb8', cooldown: '#5fe8b4',
};
// allin1's big changes only, each on its nearest bar; a name only where it is sure.
const SEC_BIG = 0.1, SEC_SURE = 0.6;

export type Pad = { bar: number; name: string };

export class Track {
  /** 'a:12' (deck a, engine track 12) or 'lib:5' (library track 5, not loaded). */
  readonly key: string;
  name = $state('');
  duration = $state(0);
  bpm = $state(0);
  camelot = $state('');
  beats = $state.raw<number[] | null>(null);
  /** Grid beats each bar starts on, as analysed. */
  analysedDowns = $state.raw<number[] | null>(null);
  bands = $state.raw<Envelopes | null>(null);
  stems = $state.raw<Envelopes | null>(null);
  /** Per point of `stems`, 1 once split; null once all are. */
  stemsIn: Uint8Array | null = null;
  #stemsLeft = 0;
  #normAt = 0;
  found = $state.raw<Section[] | null>(null);
  // How the DJ counts its bars: the deck's, or kept with the track.
  meter = $state(4);
  barShift = $state(0);
  /** The DJ's bar 1s, sorted grid beats. */
  ones = $state.raw<number[]>([]);
  /** Bumped as pieces come: what draws it from them keys on this. */
  gen = $state(0);

  constructor(key: string) {
    this.key = key;
  }

  /** Bars as the engine counts them (Track.inBar), as the grid beats they start on. */
  downs = $derived.by(() => {
    const ones = this.ones, m = this.meter, n = this.beats?.length || 0;
    if (!ones.length) return (this.analysedDowns || []).map((k) => k + this.barShift);
    // Of the meter from each bar 1 to the next, the first back to the start too.
    const list: number[] = [];
    ones.forEach((f, i) => {
      const hi = i + 1 < ones.length ? ones[i + 1] : n;
      for (let k = i ? f : ((f % m) + m) % m; k < hi; k += m) list.push(k);
    });
    return list;
  });

  gridOk = $derived((this.beats?.length ?? 0) > 1 && this.downs.length > 1);
  barsIn = $derived(this.gridOk ? barOf(this, beatAt(this, this.duration) ?? 0) : 0);

  /** Its sections as pads: bar 1, then allin1's big changes. */
  pads = $derived.by((): Pad[] | null => {
    if (!this.found || !this.gridOk) return null;
    const last = Math.floor(this.barsIn), list: Pad[] = [{ bar: 1, name: '' }];
    for (const s of this.found) {
      const sure = s.p >= SEC_SURE && LABEL_INK[s.label];
      const bar = Math.round(barOf(this, beatAt(this, s.start) ?? 0));
      if (bar <= 1) {
        if (sure) list[0].name = s.label;
        continue;
      }
      if (s.strength < SEC_BIG || bar > last || (s.label === 'end' && s.p >= SEC_SURE) || list.some((x) => x.bar === bar)) continue;
      list.push({ bar, name: sure ? s.label : '' });
    }
    return list.sort((x, y) => x.bar - y.bar);
  });

  /** seyir's bars not of the meter, in seconds. */
  oddBars = $derived.by(() => {
    const dn = this.downs, m = this.meter, n = (this.beats?.length || 0) - 1, list: [number, number][] = [];
    if (!this.gridOk) return list;
    for (let j = 0; j + 1 < dn.length; j++)
      if (dn[j + 1] - dn[j] !== m && dn[j] >= 0 && dn[j + 1] <= n) list.push([secOf(this, dn[j]), secOf(this, dn[j + 1])]);
    return list;
  });

  /** For canvas caches: what the counted bars depend on. */
  barKey = $derived(`${this.barShift}|${this.ones.join(',')}|${this.meter}`);

  takeAnalysis(j: TrackJson | PeekJson) {
    const a = j.analysis;
    this.name = j.name;
    this.duration = j.duration_secs;
    this.bpm = j.bpm;
    this.beats = a.beats;
    this.analysedDowns = a.downbeats;
    this.meter = a.meter || 4;
    this.bands = a.bands?.low ? envelopes(a.bands, BANDS) : null;
    this.gen++;
  }
  /** Points [from, from + count) of the stems' waveform, each part's bytes one after another. */
  takeStems(points: number, rate: number, from: number, count: number, bytes: Uint8Array) {
    let E = this.stems;
    const fresh = !E || E.n !== points;
    if (fresh) {
      E = { rate, n: points, norm: 1 };
      for (const k of STEMS) E[k] = new Float32Array(points);
      this.stemsIn = new Uint8Array(points);
      this.#stemsLeft = points;
    }
    const mask = this.stemsIn;
    STEMS_WIRE.forEach((k, j) => {
      const f = E![k] as Float32Array, b = bytes.subarray(j * count, (j + 1) * count);
      for (let i = 0; i < count; i++) {
        const v = b[i] / 255;
        f[from + i] = v * v;
      }
    });
    if (mask) {
      for (let i = from; i < from + count; i++) if (!mask[i]) (mask[i] = 1), this.#stemsLeft--;
      if (this.#stemsLeft <= 0) this.stemsIn = null;
    }
    // Scaled on what is in so far, a few times a second.
    if (fresh || !this.stemsIn || performance.now() - this.#normAt > 300) {
      E!.norm = normOf(E!, STEMS, this.stemsIn);
      this.#normAt = performance.now();
    }
    if (fresh) this.stems = E;
    this.gen++;
  }
  takeSections(j: Section[]) {
    this.found = j.length ? j : null;
    this.gen++;
  }
  /** The deck's way of counting, when it changed. */
  takeCount(k: DeckState) {
    if (k.meter && k.meter !== this.meter) this.meter = k.meter;
    if ((k.bar_shift || 0) !== this.barShift) this.barShift = k.bar_shift || 0;
    const ones = k.bar_one.filter((x): x is number => x !== null).sort((x, y) => x - y);
    if (ones.join(',') !== this.ones.join(',')) this.ones = ones;
  }
}

// ═══ counting ══════════════════════════════════════
// Grid beats, bars (1 = bar 1, fractions between) and seconds.

/** The grid beat at `sec`, past either end at the nearest beat's length. */
export function beatAt(t: Track, sec: number): number | null {
  const bt = t.beats;
  if (!bt || bt.length < 2) return null;
  const n = bt.length - 1;
  if (sec <= bt[0]) return (sec - bt[0]) / (bt[1] - bt[0]);
  if (sec >= bt[n]) return n + (sec - bt[n]) / (bt[n] - bt[n - 1]);
  const i = lastAtOrBelow(bt, sec);
  return i + (sec - bt[i]) / (bt[i + 1] - bt[i]);
}

export function secOf(t: Track, beat: number): number {
  const bt = t.beats!, n = bt.length - 1;
  const i = clamp(Math.floor(beat), 0, n - 1);
  return bt[i] + (beat - i) * (bt[i + 1] - bt[i]);
}

/** The grid beat bar `k` starts on (between bars, in proportion), past either end at the nearest bar's length. */
export function barBeat(t: Track, k: number): number {
  const dn = t.downs, n = dn.length - 1;
  const at = (j: number) => (j < 0 ? dn[0] + j * (dn[1] - dn[0]) : j > n ? dn[n] + (j - n) * (dn[n] - dn[n - 1]) : dn[j]);
  const i = Math.floor(k) - 1, f = k - Math.floor(k);
  return at(i) + f * (at(i + 1) - at(i));
}

export function barOf(t: Track, beat: number): number {
  const dn = t.downs, n = dn.length - 1;
  const i = clamp(lastAtOrBelow(dn, beat), 0, n - 1);
  return i + 1 + (beat - dn[i]) / (dn[i + 1] - dn[i]);
}

/** Where a beat is in bars of the meter: in its bar, or in an odd one counted on from the last bar that was. */
export function inMeter(t: Track, beat: number): { at: number; odd: boolean } | null {
  const dn = t.downs;
  if (dn.length < 2) return null;
  const m = t.meter, i = clamp(lastAtOrBelow(dn, beat), 0, dn.length - 2);
  if (dn[i + 1] - dn[i] === m) return { at: beat - dn[i], odd: false };
  let j = i;
  while (j > 0 && dn[j + 1] - dn[j] !== m) j--;
  if (dn[j + 1] - dn[j] !== m) {
    j = i;
    while (j + 2 < dn.length && dn[j + 1] - dn[j] !== m) j++;
  }
  return { at: (((beat - dn[j]) % m) + m) % m, odd: true };
}

export const phraseOf = (bar: number) => Math.floor((bar - 1) / 8) * 8 + 1;

// ═══ the decks' tracks ═════════════════════════════
// Each deck's: fetched as the engine says its pieces are ready, the stems
// pushed as they are split.

// The sections_gen each deck's sections were asked for at.
const fetched: Record<DeckId, { sections: number }> = { a: { sections: -1 }, b: { sections: -1 } };
export const decks = $state<Record<DeckId, Track | null>>({ a: null, b: null });
// The engine's track number each record is for.
const engineTrack: Record<DeckId, number | null> = { a: null, b: null };

const json = <T>(url: string) => fetch(url).then((r) => (r.ok ? (r.json() as Promise<T>) : null));

onState((s) => {
  for (const d of DECKS) {
    const k = s.decks[d];
    if (!k.loaded) {
      if (decks[d]) decks[d] = null, engineTrack[d] = null;
      continue;
    }
    if (k.track !== engineTrack[d]) {
      const t = new Track(`${d}:${k.track}`), n = k.track;
      t.name = k.name;
      t.duration = k.duration_secs;
      t.bpm = k.bpm;
      t.camelot = k.camelot;
      engineTrack[d] = n;
      fetched[d] = { sections: -1 };
      decks[d] = t;
      json<TrackJson>(`/track/${d}`).then((j) => j && engineTrack[d] === n && t.takeAnalysis(j));
    }
    const t = decks[d]!;
    t.takeCount(k);
    if (k.camelot !== t.camelot) t.camelot = k.camelot;
    if (k.sections === 'ready' && fetched[d].sections !== k.sections_gen) {
      fetched[d].sections = k.sections_gen;
      const n = engineTrack[d];
      json<Section[]>(`/sections/${d}`).then((j) => j && engineTrack[d] === n && t.takeSections(j));
    }
  }
});

// The state showing the track comes first: a piece for another is late.
onPiece((b) => {
  const v = new DataView(b);
  if (v.getUint8(0) !== STEMS_PIECE) return;
  const d = DECKS[v.getUint8(1)], t = decks[d];
  if (!t || engineTrack[d] !== v.getUint32(4, true)) return;
  const parts = v.getUint8(2), count = v.getUint32(20, true);
  t.takeStems(v.getUint32(8, true), v.getFloat32(12, true), v.getUint32(16, true), count, new Uint8Array(b, 24, parts * count));
});

/** An upload's answer is the track's analysis. */
export function tookUpload(d: DeckId, j: TrackJson) {
  decks[d]?.takeAnalysis(j);
}

/** The bar deck `d` plays in. */
export function barNow(d: DeckId): number {
  const t = decks[d];
  if (!t?.gridOk) return 0;
  return barOf(t, beatAt(t, pos(d)) ?? 0);
}

// ═══ library tracks, looked at before they load ════
// Their beats, bar 1s and sections as a deck will find them, kept ahead.
type Peek = { track: Track; busy: boolean; full: boolean; failed: number };
export const peeks = new SvelteMap<number, Peek>();

/** Library track `id`, asked for once (again with its waveform, decoded for it, if `full`). */
export function peek(id: number, full = false, camelot = ''): Peek {
  let x = peeks.get(id);
  if (!x) {
    const t = new Track(`lib:${id}`);
    t.camelot = camelot;
    x = { track: t, busy: false, full: false, failed: -Infinity };
    peeks.set(id, x);
  }
  const loaded = !!x.track.beats;
  if (x.busy || (loaded && (x.full || !full)) || performance.now() - x.failed < 30000) return x;
  x.busy = true;
  const p = x;
  json<PeekJson>(`/api/library/peek?i=${id}${full ? '&wave=1' : ''}`)
    .then((j) => {
      if (!j || peeks.get(id) !== p) return void (p.failed = performance.now());
      const t = p.track;
      t.takeAnalysis(j);
      t.barShift = j.bar_shift || 0;
      // Kept in seconds; the decks count them in beats.
      t.ones = j.bar_one.filter((s): s is number => s != null).map((s) => Math.round(beatAt(t, s) ?? 0)).sort((a, b) => a - b);
      t.takeSections(j.sections);
      p.full = full;
    })
    .catch(() => void (p.failed = performance.now()))
    .finally(() => void (p.busy = false));
  return x;
}

/** At most 40 looked at, the oldest out first unless in use. */
export function peekTrim(keep: Set<number | null>) {
  if (peeks.size <= 40) return;
  for (const id of peeks.keys()) {
    if (peeks.size <= 40) break;
    if (!keep.has(id)) peeks.delete(id);
  }
}
