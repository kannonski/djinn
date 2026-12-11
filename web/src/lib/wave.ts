// Waveforms: a track's loudness over time, by frequency band or by stem,
// as layers of heights painted on a canvas.
import type { DeckState } from './protocol';
import type { Track } from './track.svelte';

// Frequency: lows red, mids green, highs blue, added up as light (white
// where all three are loud). Stems: drums inside, then bass, the rest and
// vocals; a stem turned off stays, grey.
/** Bars djinn is unsure of, and the DJ's bar 1s. */
export const DOUBT = '#ff6b5c', ONE = '#ffb020', LOOP = '#34d399';
/** zig/rane.zig cue_colours, brighter: a hot cue's pad and its marks. */
export const CUE_INK = ['#ff5c5c', '#ff9f40', '#4f8cff', '#ffd84a', '#34d399', '#ff5ccf', '#3ddbe8', '#a78bfa'];
export const COL = { low: '#ff3b3b', mid: '#2cf06a', high: '#3d7dff', drums: '#ffcf5c', bass: '#4d7dff', other: '#3fe0a0', vocals: '#ff5c9d', muted: '#3a3c44' };
export const BANDS = ['low', 'mid', 'high'] as const;
export const STEMS = ['drums', 'bass', 'other', 'vocals'] as const;
// Highs carry less power than lows in most music.
const WEIGHT = [1, 1.6, 2.6];

export type Mode = 'freq' | 'stems';
export type Envelopes = { rate: number; n: number; norm: number; [name: string]: Float32Array | number };
/** `pre`: painted first, where the stems are not split yet. */
type Layers = { hs: Float32Array[]; colors: string[]; op: GlobalCompositeOperation; ghost?: Float32Array; pre?: Layers };

/** Base64 bytes per point → squared 0..1. */
export function envelopes(j: { rate: number } & Record<string, unknown>, names: readonly string[]): Envelopes {
  const e: Envelopes = { rate: j.rate, n: 0, norm: 1 };
  for (const k of names) {
    const s = atob((j[k] as string) || ''), f = new Float32Array(s.length);
    for (let i = 0; i < s.length; i++) {
      const v = s.charCodeAt(i) / 255;
      f[i] = v * v;
    }
    e[k] = f;
    e.n = f.length;
  }
  e.norm = normOf(e, names, null);
  return e;
}

/** What fills the height: nearly the loudest point, of those `mask` has if any. */
export function normOf(e: Envelopes, names: readonly string[], mask: Uint8Array | null): number {
  const top = new Float32Array(e.n);
  let m = 0;
  for (let i = 0; i < e.n; i++) {
    if (mask && !mask[i]) continue;
    let v = 0;
    if (names === BANDS) for (let b = 0; b < 3; b++) v = Math.max(v, series(e, BANDS[b])[i] * WEIGHT[b]);
    else for (const k of names) v += series(e, k)[i];
    top[m++] = v;
  }
  const sorted = top.subarray(0, m).sort();
  return sorted[Math.floor(m * 0.995)] || 1;
}
const series = (e: Envelopes, k: string) => e[k] as Float32Array;

/** A series over [t, t + dt): its peak (its mean if `mean`), or between two points, the line through them. */
export function at(s: Float32Array, rate: number, t: number, dt: number, mean = false): number {
  const n = s.length;
  if (dt * rate < 2) {
    const x = (t + dt / 2) * rate - 0.5, i = Math.floor(x), f = x - i;
    const a = i >= 0 && i < n ? s[i] : 0, b = i + 1 >= 0 && i + 1 < n ? s[i + 1] : 0;
    return a + (b - a) * f;
  }
  let m = 0, sum = 0;
  const i0 = Math.max(0, Math.floor(t * rate)), e = Math.min(n, Math.ceil((t + dt) * rate));
  for (let i = i0; i < e; i++) {
    if (s[i] > m) m = s[i];
    sum += s[i];
  }
  return mean ? (e > i0 ? sum / (e - i0) : 0) : m;
}
export const gam = (x: number) => Math.pow(Math.min(1, Math.max(0, x)), 0.75);

export const shownMode = (t: Track | null, mode: Mode): Mode => (mode === 'stems' && t?.stems ? 'stems' : 'freq');

/**
 * The heights (0 to 1) of each layer at each of `w` columns from time t0,
 * `dt` seconds a column. `live`: as the deck plays it now (its stem levels
 * and EQ), peaks; else means.
 */
export function layers(t: Track, mode: Mode, t0: number, dt: number, w: number, live: DeckState | null): Layers | null {
  if (mode === 'stems' && t.stems) {
    const split = splitCols(t, t0, dt, w), L = stemLayers(t, t0, dt, w, live, split);
    if (split && t.bands) L.pre = freqLayers(t, t0, dt, w, live, split);
    return L;
  }
  return t.bands ? freqLayers(t, t0, dt, w, live, null) : null;
}

/** Per column, 1 where the stems are split; null when they all are. */
function splitCols(t: Track, t0: number, dt: number, w: number): Uint8Array | null {
  const s = t.stemsIn;
  if (!s || !t.stems) return null;
  const m = new Uint8Array(w), r = t.stems.rate;
  for (let x = 0; x < w; x++) {
    const i = Math.floor((t0 + (x + 0.5) * dt) * r);
    m[x] = i >= 0 && i < s.length ? s[i] : 0;
  }
  return m;
}

function stemLayers(t: Track, t0: number, dt: number, w: number, live: DeckState | null, split: Uint8Array | null): Layers {
  const dur = t.duration, E = t.stems!, lv = live?.stem_levels, eq = live?.eq ?? [1, 1, 1];
  const off = STEMS.map((n) => (lv?.[n] ?? 1) < 0.05 || (!!live && n === 'bass' && eq[0] < 0.25));
  const hs = STEMS.map(() => new Float32Array(w));
  const g = STEMS.map((n, i) => (live && !off[i] ? (lv?.[n] ?? 1) : 1) / E.norm);
  const v = new Float32Array(4);
  for (let x = 0; x < w; x++) {
    const tt = t0 + x * dt;
    if (tt < 0 || tt >= dur || (split && !split[x])) continue;
    let sum = 0;
    for (let i = 0; i < 4; i++) {
      v[i] = at(series(E, STEMS[i]), E.rate, tt, dt, !live) * g[i] * (live ? 1 : 1.4);
      sum += v[i];
    }
    const f = sum > 0 ? gam(sum * 0.9) / sum : 0;
    let c = 0;
    for (let i = 0; i < 4; i++) {
      c += v[i] * f;
      hs[i][x] = c;
    }
  }
  // Outermost first: each layer covers the one outside it.
  return { hs: hs.reverse(), colors: STEMS.map((n, i) => (live && off[i] ? COL.muted : COL[n])).reverse(), op: 'source-over' };
}

/** Skipping the columns `split` has. */
function freqLayers(t: Track, t0: number, dt: number, w: number, live: DeckState | null, split: Uint8Array | null): Layers {
  const dur = t.duration, B = t.bands!, eq = live?.eq ?? [1, 1, 1];
  const hs = BANDS.map(() => new Float32Array(w));
  for (let x = 0; x < w; x++) {
    const tt = t0 + x * dt;
    if (tt < 0 || tt >= dur || split?.[x]) continue;
    for (let b = 0; b < 3; b++) hs[b][x] = gam((at(series(B, BANDS[b]), B.rate, tt, dt, !live) * WEIGHT[b]) / B.norm * eq[b] * (live ? 1 : 1.4));
  }
  return { hs, colors: BANDS.map((n) => COL[n]), op: 'screen' };
}

export function paint(ctx: CanvasRenderingContext2D, L: Layers, w: number, mid: number, half: number) {
  if (L.pre) paint(ctx, L.pre, w, mid, half);
  ctx.globalCompositeOperation = L.op;
  L.hs.forEach((a, i) => {
    ctx.beginPath();
    ctx.moveTo(0, mid);
    for (let x = 0; x < w; x++) ctx.lineTo(x + 0.5, mid - a[x] * half);
    ctx.lineTo(w, mid);
    for (let x = w - 1; x >= 0; x--) ctx.lineTo(x + 0.5, mid + a[x] * half);
    ctx.closePath();
    ctx.fillStyle = L.colors[i];
    ctx.fill();
  });
  ctx.globalCompositeOperation = 'source-over';
}

// ═══ canvas ════════════════════════════════════════
/** The canvas sized to its box at the screen's density: [ctx, css width, css height]. */
export function ctx2d(canvas: HTMLCanvasElement): [CanvasRenderingContext2D, number, number] {
  const dpr = window.devicePixelRatio || 1;
  const w = canvas.clientWidth, h = canvas.clientHeight;
  if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
    canvas.width = Math.round(w * dpr);
    canvas.height = Math.round(h * dpr);
  }
  const ctx = canvas.getContext('2d')!;
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  return [ctx, w, h];
}

/** An offscreen canvas `w` × `h` at the screen's density. */
export function offscreen(w: number, h: number): [HTMLCanvasElement, CanvasRenderingContext2D] {
  const dpr = window.devicePixelRatio || 1;
  const c = document.createElement('canvas');
  c.width = Math.round(w * dpr);
  c.height = Math.round(h * dpr);
  const ctx = c.getContext('2d')!;
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  return [c, ctx];
}

export function drawIdle(ctx: CanvasRenderingContext2D, w: number, h: number) {
  ctx.strokeStyle = '#ffffff10';
  ctx.setLineDash([3, 5]);
  ctx.beginPath();
  ctx.moveTo(0, h / 2);
  ctx.lineTo(w, h / 2);
  ctx.stroke();
  ctx.setLineDash([]);
}

/**
 * A deck's loop over a wave, `X` mapping seconds to x: green while it plays,
 * grey when it is off but kept for reloop; with only IN set, from IN to
 * the playhead, dashed, as it would loop. `flags`: IN and OUT tabs at the foot, clear of bar 1's.
 */
export function drawLoop(ctx: CanvasRenderingContext2D, k: DeckState, p: number, X: (s: number) => number, h: number, flags: boolean) {
  const a = k.loop_in_secs, b = k.loop_out_secs;
  if (a == null) return;
  const col = k.looping || b == null ? LOOP : '#9b9ca6';
  const x0 = X(a);
  if (b == null) {
    const x1 = X(p);
    if (x1 > x0) {
      ctx.fillStyle = LOOP + '14';
      ctx.fillRect(x0, 0, x1 - x0, h);
      ctx.strokeStyle = LOOP + '99';
      ctx.setLineDash([3, 3]);
      ctx.beginPath();
      ctx.moveTo(x1 + 0.5, 0);
      ctx.lineTo(x1 + 0.5, h);
      ctx.stroke();
      ctx.setLineDash([]);
    }
  } else {
    const x1 = Math.max(X(b), x0 + 2);
    ctx.fillStyle = col + (k.looping ? '2e' : '18');
    ctx.fillRect(x0, 0, x1 - x0, h);
    ctx.fillStyle = col;
    ctx.fillRect(x0, 0, x1 - x0, flags ? 3 : 2);
    ctx.fillRect(x0, h - (flags ? 3 : 2), x1 - x0, flags ? 3 : 2);
    ctx.fillRect(x1 - 1, 0, 2, h);
    if (flags) tab(ctx, x1 - 1, h - 12, 'OUT', -1);
  }
  ctx.fillStyle = col;
  ctx.fillRect(x0 - 1, 0, 2, h);
  if (flags) tab(ctx, x0 + 1, h - 12, 'IN', 1);
}

/**
 * A deck's hot cues over a wave, a line each in its pad's colour. `flags`:
 * its number in a tab at the top, below a bar 1's flag at `ones` (their x).
 */
export function drawCues(ctx: CanvasRenderingContext2D, cues: (number | null)[], X: (s: number) => number, w: number, h: number, flags: boolean, ones: number[] = []) {
  cues.forEach((at, i) => {
    if (at == null) return;
    const x = Math.round(X(at));
    if (x < -16 || x > w + 1) return;
    ctx.fillStyle = CUE_INK[i];
    if (!flags) {
      ctx.fillRect(x - 1, 0, 2, h);
      ctx.fillRect(x - 1, 0, 5, 4);
      return;
    }
    ctx.globalAlpha = 0.8;
    ctx.fillRect(x, 0, 1, h);
    ctx.globalAlpha = 1;
    tab(ctx, x, ones.some((o) => Math.abs(o - x) < 12) ? 11 : 0, String(i + 1), 1);
  });
}

function tab(ctx: CanvasRenderingContext2D, x: number, y: number, text: string, dir: 1 | -1) {
  ctx.font = '700 9px system-ui, sans-serif';
  const w = ctx.measureText(text).width + 6;
  const x0 = dir > 0 ? x : x - w;
  ctx.fillRect(x0, y, w, 12);
  ctx.fillStyle = '#0b0c0f';
  ctx.textBaseline = 'middle';
  ctx.fillText(text, x0 + 3, y + 6.5);
}

/** A section's first 8 bars, for a pad or a chip. */
export function drawChip(cv: HTMLCanvasElement, t: Track, mode: Mode, from: number, to: number) {
  const [ctx, w, h] = ctx2d(cv);
  ctx.clearRect(0, 0, w, h);
  const L = layers(t, shownMode(t, mode), from, (to - from) / w, Math.ceil(w), null);
  if (L) paint(ctx, L, Math.ceil(w), h / 2, h / 2 - 1);
}
