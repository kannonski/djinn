// The scratch techniques the engine plays (zig/scratch.zig), each drawn as
// turntablists write it (TTM): the record's place over time, gaps where the
// fader cuts it.

import { send } from './live.svelte';
import type { DeckId } from './protocol';

export type Move = { beats: number; to: number; curve: 'ease' | 'line' | 'decel'; hz: number; amp: number };
export type Technique = { name: string; moves: Move[]; open: [number, number][]; out: boolean };

export const SCR = $state({ list: [] as Technique[] });

let asked = false;
/** The techniques, from the engine once. */
export function loadTechniques() {
  if (asked) return;
  asked = true;
  fetch('/api/scratches')
    .then((r) => (r.ok ? r.json() : []))
    .then((x: Technique[]) => (SCR.list = x))
    .catch(() => (asked = false));
}

/** The eight a deck's pads play first, the Rane's too (zig/scratch.zig pads). */
export const PAD_TECHNIQUES = ['baby', 'forward', 'backward', 'chirp', 'transformer', 'flare', 'crab', 'scribble'];
/** Every technique a hand can hold, eight a page, as zig/scratch.zig pad_order. */
export const padOrder = (): Technique[] => [
  ...PAD_TECHNIQUES.map((n) => SCR.list.find((t) => t.name === n)).filter((t) => t != null),
  ...SCR.list.filter((t) => !t.out && !PAD_TECHNIQUES.includes(t.name)),
];

// The technique a pad here holds, and for which deck: another pressed takes over.
let held: { t: string; d: DeckId } | null = null;
/** Deck `d` scratched with `t` while the pointer is down. */
export function holdTechnique(e: PointerEvent, d: DeckId, t: string) {
  if (e.button > 0) return;
  (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
  held = { t, d };
  send({ type: 'scratch', deck: d, technique: t });
}
/** Lets go of `t`, or of whatever is held. */
export function releaseTechnique(t?: string) {
  if (!held || (t && held.t !== t)) return;
  send({ type: 'scratch', deck: held.d, technique: null });
  held = null;
}

/** Techniques that bring the record back, to scratch in with. */
export const scratchIn = () => SCR.list.filter((t) => !t.out);

const beatsOf = (t: Technique) => t.moves.reduce((n, m) => n + m.beats, 0);

function placeAt(t: Technique, b: number): number {
  let from = 0, start = 0;
  for (const m of t.moves) {
    if (b <= start + m.beats) {
      const u = Math.min(Math.max((b - start) / m.beats, 0), 1), d = m.to - from;
      const p = m.curve === 'line' ? from + d * u : m.curve === 'decel' ? from + d * (1 - (1 - u) ** 2) : from + (d * (1 - Math.cos(Math.PI * u))) / 2;
      // The shake at a beat of half a second, drawn.
      return p + (m.hz ? m.amp * Math.sin(Math.PI * u) * Math.sin(2 * Math.PI * m.hz * (b - start) * 0.5) : 0);
    }
    start += m.beats;
    from = m.to;
  }
  return from;
}

/** SVG paths for `t` in a `w`×`h` box: where the fader lets it through, and where it cuts it. */
export function ttm(t: Technique, w: number, h: number): { on: string; off: string } {
  const n = beatsOf(t), steps = Math.max(48, Math.round(w * 2));
  let lo = 0, hi = 0;
  const pts: [number, number, boolean][] = [];
  for (let i = 0; i <= steps; i++) {
    const b = (n * i) / steps, p = placeAt(t, b);
    lo = Math.min(lo, p);
    hi = Math.max(hi, p);
    pts.push([b, p, t.open.some(([s, e]) => b >= s && b < e)]);
  }
  const span = hi - lo || 1, pad = 1.5;
  const xy = ([b, p]: [number, number, boolean]) => `${((b / n) * (w - 2 * pad) + pad).toFixed(1)} ${(h - pad - ((p - lo) / span) * (h - 2 * pad)).toFixed(1)}`;
  let on = '', off = '';
  for (let i = 1; i < pts.length; i++) {
    const seg = `M${xy(pts[i - 1])}L${xy(pts[i])}`;
    if (pts[i][2]) on += seg;
    else off += seg;
  }
  return { on, off };
}
