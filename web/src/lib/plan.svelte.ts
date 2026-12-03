// The plan: what gets mixed and how. A's section (`at`, a bar of the deck
// going out), track B (the incoming deck's, or a pick not loaded yet), B's
// section (`entry`) and the transition (kind and length). The engine runs
// it once armed (zig/plan.zig).
import type { DeckId, PlanKind } from './protocol';
import { DECKS, other } from './protocol';
import { S, onState, send } from './live.svelte';
import { barBeat, barNow, barOf, decks, peeks, phraseOf, secOf, Track } from './track.svelte';
import { at as seriesAt, BANDS, STEMS, type Envelopes } from './wave';
import { redraw } from './ui.svelte';

export const KINDS: { id: PlanKind; icon: string; lens: number[]; len: number }[] = [
  { id: 'cut', icon: 'M4 12h5M15 12h5M12 4v16', lens: [], len: 0 },
  { id: 'blend', icon: 'M3 17C9 17 15 7 21 7M3 7C9 7 15 17 21 17', lens: [8, 16, 32], len: 32 },
  { id: 'echo', icon: 'M5 6v12M10 8v8M15 10v4M20 11v2', lens: [1, 2, 4], len: 2 },
  { id: 'stems', icon: 'M4 6h16M4 10h11M4 14h14M4 18h8', lens: [8, 16, 32], len: 32 },
];
export const VIEW_BARS = 96;

type Pend = { id: number; to: DeckId; entry: number; arm: boolean; t: number };
type Drag = { what: 'at' | 'entry'; x: number; from: number; ppb: number; v0: number };

export const PL = $state({
  kind: 'blend' as PlanKind,
  len: 32,
  /** The outgoing deck's bar it starts on; null: as late as the track lets it play out. */
  at: null as number | null,
  /** The incoming track's bar heard first. */
  entry: 1,
  out: 'a' as DeckId,
  /** The engine's track number on the incoming deck, last seen. */
  inTrack: null as number | null,
  /** The library track chosen to come in, not on the incoming deck yet (null: the deck's own). */
  pick: null as number | null,
  /** Picked off the rows under the deck: the dock shows. */
  chosen: false,
  /** The pick on its way onto the incoming deck. */
  pend: null as Pend | null,
  /** The engine picked the next bar to start on. */
  follow: false,
  drag: null as Drag | null,
});
// What this page last sent, so the engine's echo of it is not taken back in.
let sent = '', sentAt = 0;

export type Shown = {
  out: DeckId;
  to: DeckId;
  /** The track going out, and the one coming in (a pick, or the incoming deck's). */
  A: Track;
  B: Track | null;
  /** B is a pick, not loaded yet. */
  peek: boolean;
  state: 'plan' | 'armed' | 'running';
  kind: PlanKind;
  len: number;
  at: number;
  entry: number;
  inOk: boolean;
  /** The lanes' first bar. */
  v0: number;
};

/** The plan shown: the engine's once armed, else the one being made. */
export function planShown(): Shown | null {
  const out = PL.out, to = other(out), A = decks[out];
  if (!A?.gridOk) return null;
  const p = S()?.plan, kind = PL.kind, len = kind === 'cut' ? 0 : PL.len;
  let at: number;
  // The engine's start once running, or when it picked the next bar.
  if (p?.at != null && (p.state === 'running' || PL.follow)) at = Math.round(barOf(A, p.at));
  // A bar chosen: while it is still ahead.
  else if (PL.at != null && PL.at >= nearest(out)) at = PL.at;
  else {
    // Not before the phrase after the next bar; as set, else as late as fits.
    const lo = phraseOf(barNow(out) + 1) + 8;
    at = Math.max(PL.at ?? phraseOf(Math.floor(A.barsIn) + 1 - Math.max(len, 1)), lo);
  }
  const v0 = PL.drag?.what === 'at' ? PL.drag.v0 : at - 32;
  const B = PL.pick != null ? (peeks.get(PL.pick)?.track ?? null) : decks[to];
  return { out, to, A, B, peek: PL.pick != null, state: p ? p.state : 'plan', kind, len, at, entry: PL.entry, inOk: !!B?.gridOk, v0 };
}

/** The first bar of deck `d` a plan can still start on. */
const nearest = (d: DeckId) => Math.floor(barNow(d)) + 2;

/** A's sections still ahead that the transition fits in before A ends. */
export function aSections(P: Shown): { bar: number; name: string }[] {
  const A = P.A, end = Math.floor(A.barsIn) + 1, near = nearest(P.out);
  // A cut or an echo stops A where it starts.
  const need = P.kind === 'blend' || P.kind === 'stems' ? P.len : 0;
  return (A.pads ?? []).filter((s) => s.bar >= near && s.bar + need <= end);
}

const planKey = (kind: string, to: DeckId, entry: number, beats: number) => `${kind}|${to}|${Math.round(entry * 4)}|${Math.round(beats)}`;

/** The plan to the engine, starting on A's bar `at` (null: the next bar). */
export function planSend(at: number | null) {
  const P = planShown(), B = P && decks[P.to];
  if (!P?.inOk || !B?.gridOk) return;
  const beats = P.kind === 'cut' ? 0 : P.len * 4, entry = barBeat(B, P.entry);
  send({ type: 'plan', kind: P.kind, deck: P.to, at: at === null ? undefined : barBeat(P.A, at), entry, beats });
  sent = planKey(P.kind, P.to, entry, beats);
  sentAt = performance.now();
  PL.follow = at === null;
  if (at !== null) PL.at = at;
}

/** A change to an armed plan goes to the engine at once. */
export function planChanged() {
  if (S()?.plan?.state === 'armed') planSend(planShown()!.at);
  redraw();
}

// What the engine has, taken in unless it is what this page just sent.
onState((s) => {
  const p = s.plan;
  if (p) {
    const to = p.to, out = other(to), A = decks[out], B = decks[to];
    const key = planKey(p.kind, to, p.entry, p.beats);
    if (!PL.pend) PL.pick = null;
    if (key !== sent && performance.now() - sentAt > 400 && A?.gridOk && B?.gridOk) {
      PL.out = out;
      PL.kind = p.kind;
      PL.len = p.kind === 'cut' ? 0 : p.beats / 4;
      PL.entry = Math.round(barOf(B, p.entry));
      PL.follow = p.at == null;
      if (p.at != null) PL.at = Math.round(barOf(A, p.at));
      PL.inTrack = s.decks[to].track;
      sent = key;
    }
    return;
  }
  sent = '';
  PL.follow = false;
  const pa = s.decks.a.playing, pb = s.decks.b.playing;
  if (pa !== pb && (pa ? 'a' : 'b') !== PL.out) {
    Object.assign(PL, { out: pa ? 'a' : 'b', at: null, entry: 1, pick: null, chosen: false, pend: null });
  }
  const to = other(PL.out), t = s.decks[to].track, x = PL.pend;
  if (x && (x.to !== to || performance.now() - x.t > 30000)) PL.pend = null;
  else if (x) {
    // The pick is on the deck, its grid in: it comes in where chosen.
    const B = decks[to];
    if (s.library?.decks[DECKS.indexOf(to)] === x.id && B?.gridOk && B.key === `${to}:${t}`) {
      Object.assign(PL, { pend: null, inTrack: t, pick: null, entry: x.entry });
      const P = planShown();
      if (x.arm && P) planSend(P.at);
    }
  } else if (t !== PL.inTrack) Object.assign(PL, { inTrack: t, entry: 1, pick: null, chosen: false });
});

export function setKind(id: PlanKind) {
  if (id === PL.kind) return;
  PL.kind = id;
  PL.len = KINDS.find((k) => k.id === id)!.len;
  planChanged();
}
export function setLen(v: number) {
  if (v === PL.len) return;
  PL.len = v;
  planChanged();
}
export function setAt(v: number) {
  if (v === PL.at && !PL.follow) return;
  PL.at = v;
  PL.follow = false;
  planChanged();
}
export function setEntry(v: number) {
  if (v === PL.entry) return;
  PL.entry = v;
  planChanged();
}

// Where a track's sound changes most, a phrase at a time: its first bar and
// up to four more, to come in on when it has no sections.
const chipCache = new WeakMap<Track, { key: string; bars: number[] }>();
export function entryChips(t: Track): number[] {
  const key = `${t.gen}|${t.barKey}|${!!t.stems}`, c = chipCache.get(t);
  if (c?.key === key) return c.bars;
  const E: Envelopes | null = t.stems || t.bands, names = t.stems ? STEMS : BANDS;
  let bars = [1];
  if (E && t.gridOk) {
    const last = Math.floor(t.barsIn);
    const prof: { b: number; v: number[] }[] = [];
    for (let b = 1; b + 8 <= last + 1; b += 8) {
      const t0 = secOf(t, barBeat(t, b)), t1 = secOf(t, barBeat(t, b + 8));
      prof.push({ b, v: names.map((n) => Math.sqrt(seriesAt(E[n] as Float32Array, E.rate, t0, t1 - t0, true) / E.norm)) });
    }
    bars = prof
      .map((x, i) => ({ b: x.b, s: i === 0 ? Infinity : x.v.reduce((s, v, j) => s + Math.abs(v - prof[i - 1].v[j]), 0) }))
      .filter((x) => x.b === 1 || x.b + 16 <= last + 1)
      .sort((x, y) => y.s - x.s)
      .slice(0, 5)
      .map((x) => x.b)
      .sort((x, y) => x - y);
  }
  chipCache.set(t, { key, bars });
  return bars;
}
