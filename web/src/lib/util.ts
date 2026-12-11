export const clamp = (v: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, v));

export const mmss = (s: number): string => {
  if (s < 0) return '-' + mmss(Math.ceil(-s));
  s |= 0;
  return `${(s / 60) | 0}:${String(s % 60).padStart(2, '0')}`;
};

/** The index of the last of sorted `xs` at or below `v`; -1 if none. */
export function lastAtOrBelow(xs: ArrayLike<number>, v: number): number {
  let lo = 0, hi = xs.length;
  while (lo < hi) {
    const m = (lo + hi) >> 1;
    if (xs[m] <= v) lo = m + 1;
    else hi = m;
  }
  return lo - 1;
}

/** Camelot wheel → hue, so key chips get meaningful colours. */
export function keyColor(camelot: string | undefined): string {
  const n = parseInt(camelot ?? '', 10);
  return Number.isFinite(n) ? `hsl(${(n - 1) * 30} 75% 65%)` : 'var(--ink)';
}

// Camelot: "8A" → [8, 'A']. Compatible: same, ±1 same letter, same number other letter.
const cam = (k: string | undefined): [number, string] | null => {
  const m = /^(\d+)([AB])$/.exec(k || '');
  return m ? [+m[1], m[2]] : null;
};
export function keyMatch(a: string | undefined, b: string | undefined): boolean {
  const x = cam(a), y = cam(b);
  if (!x || !y) return false;
  if (x[1] === y[1]) {
    const d = (x[0] - y[0] + 12) % 12;
    return d === 0 || d === 1 || d === 11;
  }
  return x[0] === y[0];
}

/** Off by this share, counting half and double time. */
export function bpmOff(bpm: number, ref: number): number {
  let best = Infinity;
  for (const m of [0.5, 1, 2]) {
    const o = (bpm * m) / ref - 1;
    if (Math.abs(o) < Math.abs(best)) best = o;
  }
  return best;
}
/** 'ok' within 3%, 'near' within 8%. */
export const bpmClass = (off: number | null) => (off == null ? '' : Math.abs(off) <= 0.03 ? 'ok' : Math.abs(off) <= 0.08 ? 'near' : '');

export const bare = (name: string) => name.replace(/\.[^.]+$/, '');
/** "digx1_25_fm_-_tempomatic" → "fm - tempomatic": the catalogue number off. */
export const shortName = (n: string) => n.replace(/^[a-z]*\d*[-_ ]?\d+[-_ ]+/i, '').replace(/_/g, ' ');

export type Style = { label: string; name: string; score: number };
/** "Category---Style:score;…" → the styles scored 0.2 or more, at most three. */
export const styles = (s: string | undefined): Style[] =>
  (s || '')
    .split(';')
    .filter(Boolean)
    .map((x) => {
      const c = x.lastIndexOf(':'), label = x.slice(0, c);
      return { label, name: label.slice(label.indexOf('---') + 3), score: +x.slice(c + 1) };
    })
    .filter((x) => x.score >= 0.2)
    .slice(0, 3);

/** A value kept in localStorage, read once; storage may be missing. */
export function stored<T>(key: string, fallback: T, parse: (s: string) => T = (s) => JSON.parse(s) as T): T {
  try {
    // Or as djinn kept it, before the rename.
    const v = localStorage.getItem(key) ?? localStorage.getItem(key.replace(/^seyir/, 'djinn'));
    return v == null ? fallback : parse(v);
  } catch {
    return fallback;
  }
}
export function store(key: string, v: string) {
  try {
    localStorage.setItem(key, v);
  } catch {}
}
