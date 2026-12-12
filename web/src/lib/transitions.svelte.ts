// The transitions made in Settings (zig/transitions.zig): a name, a length
// in bars, EQ or stems, one ramp per control of each deck and an effect.
// Points are in bars from the start; levels 0-1 of where the plan takes a
// control (the incoming deck's gain: the outgoing deck's level).
import type { FxKind, PlanKind } from './protocol';
import { onState } from './live.svelte';

export type Lane = 'gain' | 'low' | 'mid' | 'high' | 'drums' | 'bass' | 'vocals' | 'other';
export const EQ_LANES: Lane[] = ['gain', 'low', 'mid', 'high'];
export const STEM_LANES: Lane[] = ['gain', 'drums', 'bass', 'vocals', 'other'];
/** Start and end, in bars; the level there. Start = end: a swap over a beat. */
export type Ramp = [number, number, number, number];
/** `beats`: none, the deck's own. */
export type Effect = { kind: FxKind; s: number; e: number; amount: number; beats?: number };
export type Tr = {
  id: string;
  name: string;
  bars: number;
  stems: boolean;
  /** The outgoing deck's ramps, then the incoming one's. */
  a: Partial<Record<Lane, Ramp>>;
  b: Partial<Record<Lane, Ramp>>;
  fx: { a: Effect | null; b: Effect | null };
};
export const BARS = [1, 2, 4, 8, 16, 32, 64];

const flat = (): Partial<Record<Lane, Ramp>> => Object.fromEntries((['gain', 'low', 'mid', 'high', 'drums', 'bass', 'vocals', 'other'] as Lane[]).map((l) => [l, [0, 0, 1, 1]]));

/** Those built in, drawn as lanes; what a duplicate starts from. */
export const BUILT_IN: Record<Exclude<PlanKind, 'custom'>, Tr> = {
  cut: { id: 'cut', name: 'cut', bars: 1, stems: false, a: { ...flat(), gain: [0, 0, 1, 0] }, b: flat(), fx: { a: null, b: null } },
  blend: {
    id: 'blend',
    name: 'blend',
    bars: 32,
    stems: false,
    a: { ...flat(), gain: [16, 32, 1, 0], low: [16, 16, 1, 0] },
    b: { ...flat(), gain: [0, 16, 0, 1], low: [16, 16, 0, 1] },
    fx: { a: null, b: null },
  },
  echo: { id: 'echo', name: 'echo', bars: 2, stems: false, a: { ...flat(), gain: [0.25, 0.25, 1, 0] }, b: { ...flat(), gain: [0.25, 0.25, 0, 1] }, fx: { a: { kind: 'echo', s: 0, e: 0.25, amount: 0.7 }, b: null } },
  stems: {
    id: 'stems',
    name: 'stems',
    bars: 32,
    stems: true,
    a: { ...flat(), drums: [0, 8, 1, 0], bass: [8, 8, 1, 0], other: [8, 24, 1, 0], vocals: [8, 24, 1, 0] },
    b: { ...flat(), drums: [0, 8, 0, 1], bass: [8, 8, 0, 1], other: [8, 24, 0, 1], vocals: [24, 32, 0, 1] },
    fx: { a: null, b: null },
  },
  // Drawn with B in a bar after: in a transition made from it both decks start with it.
  roll: { id: 'roll', name: 'roll', bars: 2, stems: false, a: { ...flat(), gain: [1, 1, 1, 0] }, b: { ...flat(), gain: [1, 1, 0, 1] }, fx: { a: { kind: 'roll', s: 0, e: 1, amount: 1, beats: 0.75 }, b: null } },
  // B's own sound scratched over A's bar, let go on the next.
  scratch: { id: 'scratch', name: 'scratch', bars: 2, stems: false, a: { ...flat(), gain: [1, 1, 1, 0] }, b: { ...flat(), gain: [0, 0, 0.8, 1] }, fx: { a: null, b: null } },
};
/** What an effect's beats step through in a transition (zig/rack.zig's, to 4). */
export const FX_STEPS = [1 / 16, 1 / 8, 1 / 4, 1 / 2, 3 / 4, 1, 2, 4];
export const beatsName = (b: number) => (b >= 1 ? String(b) : `${Math.round(b * 16) / gcd(Math.round(b * 16), 16)}/${16 / gcd(Math.round(b * 16), 16)}`);
const gcd = (a: number, b: number): number => (b ? gcd(b, a % b) : a);

export const TR = $state({ list: [] as Tr[], shared: [] as Tr[] });

let gen = -1, saving = 0, savedAt = -Infinity, sharedAsked = false;

/** transitions/ in the repo, built in: to copy from, like the four. */
function loadShared() {
  sharedAsked = true;
  fetch('/api/transitions/shared')
    .then((r) => (r.ok ? r.json() : []))
    .then((l: Tr[]) => (TR.shared = l))
    .catch(() => {});
}

async function load() {
  const r = await fetch('/api/transitions').catch(() => null);
  if (r?.ok && !saving) TR.list = await r.json();
}

// Kept again when they change elsewhere; not while this page saves its own.
onState((s) => {
  // Once seyir answers: a phone not yet paired is refused.
  if (!sharedAsked) loadShared();
  if (s.transitions === gen) return;
  gen = s.transitions;
  if (!saving && performance.now() - savedAt > 1500) load();
});

let timer = 0;
/** Keeps the list, a moment after the last change. */
export function saveSoon() {
  saving++;
  clearTimeout(timer);
  timer = window.setTimeout(async () => {
    await fetch('/api/transitions', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(TR.list) }).catch(() => null);
    savedAt = performance.now();
    saving = 0;
  }, 400);
}

export const trOf = (id: string | null) => (id ? (TR.list.find((t) => t.id === id) ?? null) : null);

/** A copy of `t` under a new id and name, every lane with a ramp. */
export function copyOf(t: Tr, name: string): Tr {
  const c: Tr = JSON.parse(JSON.stringify(t));
  c.id = Math.random().toString(36).slice(2, 10);
  c.name = name;
  c.a = { ...flat(), ...c.a };
  c.b = { ...flat(), ...c.b };
  return c;
}

/** `t` as a file for transitions/ in the repo. */
export function download(t: Tr) {
  const { id: _, ...rest } = t;
  const slug = t.name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'transition';
  const a = document.createElement('a');
  a.href = URL.createObjectURL(new Blob([JSON.stringify({ id: `shared-${slug}`, ...rest }, null, 2) + '\n'], { type: 'application/json' }));
  a.download = `${slug}.json`;
  a.click();
  URL.revokeObjectURL(a.href);
}

/** A file made by `download`, as one of the DJ's own. */
export async function upload(f: File): Promise<Tr | null> {
  try {
    const t = JSON.parse(await f.text()) as Tr;
    if (typeof t.bars !== 'number' || !t.a || !t.b) return null;
    const c = copyOf({ ...t, fx: t.fx ?? { a: null, b: null }, stems: !!t.stems }, t.name || f.name.replace(/\.json$/, ''));
    TR.list.push(c);
    saveSoon();
    return c;
  } catch {
    return null;
  }
}

/** `t` stretched to `bars`, its ramps and effects with it. */
export function stretch(t: Tr, bars: number) {
  const k = bars / t.bars;
  for (const side of [t.a, t.b]) for (const r of Object.values(side)) if (r) (r[0] *= k), (r[1] *= k);
  for (const x of [t.fx.a, t.fx.b]) if (x) (x.s *= k), (x.e *= k);
  t.bars = bars;
}

/** The lengths the transition row offers for `t`. */
export const lensOf = (t: { bars: number }) => [...new Set([t.bars / 2, t.bars, t.bars * 2])].filter((v) => v >= 1 && v <= 64);
