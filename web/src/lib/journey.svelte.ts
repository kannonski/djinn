// Journey: from the track playing, the tracks to go to next on the course
// set on top; picking one goes on from it. The trail is the way picked so far.
import type { JourneyJson, JourneyRow } from './protocol';
import { S, onState } from './live.svelte';
import { LIB, reference } from './library.svelte';
import { ui } from './ui.svelte';
import { shortName, store, stored } from './util';

export type Go = 'hold' | 'lift' | 'peak' | 'ease' | 'switch';
/** Where the night goes next: [intent, face, the energy's shape]. */
export const GOS: [Go, string, string][] = [
  ['hold', 'Hold', 'M4 17 L60 17'],
  ['lift', 'Lift', 'M4 26 C 24 25, 40 14, 60 5'],
  ['peak', 'Peak', 'M4 26 L22 22 L32 4 L42 22 L60 26'],
  ['ease', 'Ease', 'M4 5 C 24 6, 40 17, 60 26'],
  ['switch', 'Switch', 'M4 21 L26 21 L38 8 L60 8'],
];
/** What the next track should also be: [param, label, [value, face]]. */
export const ALSO: [string, string, [string, string][]][] = [
  ['tempo', 'Tempo', [['any', 'any'], ['near', '±4']]],
  ['key', 'Key', [['any', 'any'], ['mix', 'mix']]],
  ['vocals', 'Vocals', [['any', 'any'], ['inst', 'inst'], ['vocal', 'vocal']]],
  ['fresh', 'Fresh', [['any', 'any'], ['new', 'new'], ['known', 'played']]],
];
const COURSE0: Record<string, string> = { go: 'hold', tempo: 'any', key: 'any', vocals: 'any', fresh: 'any', style: '' };
const ok = (c: Record<string, string>) =>
  Object.fromEntries(
    Object.entries(c).filter(([p, v]) =>
      p === 'go' ? GOS.some((g) => g[0] === v) : p === 'style' ? typeof v === 'string' : ALSO.some(([q, , vs]) => q === p && vs.some((x) => x[0] === v)),
    ),
  );

export const JY = $state({
  on: stored('djinn.mode', false, (s) => s === 'journey'),
  trail: [] as number[],
  course: { ...COURSE0, ...ok(stored<Record<string, string>>('djinn.go', {})) },
  data: null as JourneyJson | null,
  /** Each track met: its title, and its row. */
  names: {} as Record<number, string>,
  rows: {} as Record<number, JourneyRow>,
  /** Styles picked lately, the last first. */
  recent: stored<string[]>('djinn.styles', [], (s) => [JSON.parse(s)].flat().filter((x) => typeof x === 'string')),
  /** The library's styles: [label, tracks], the most tracks first. */
  styles: [] as [string, number][],
});
LIB.journey = JY.on;
let busy = false, again = false, key = '', gen = -1, fetchedAt = 0, playing: number | null = null;

/** A row's [artist, title]: its tags', else from "Artist - Title". */
export function jyName(r: JourneyRow): [string, string] {
  if (r[6]) return [r[7] || '', r[6]];
  const s = shortName(r[1]), k = s.indexOf(' - ');
  return k > 0 ? [s.slice(0, k), s.slice(k + 3)] : ['', s];
}

export function jyShow(on: boolean) {
  JY.on = on;
  LIB.journey = on;
  store('djinn.mode', on ? 'journey' : 'library');
  if (on) jyState(true);
}

export function setCourse(p: string, v: string) {
  JY.course[p] = v;
  store('djinn.go', JSON.stringify(JY.course));
  jyState();
}

/** Only tracks with this style ("Family---Style"; '' any). */
export function setStyle(label: string) {
  if (label) {
    JY.recent = [label, ...JY.recent.filter((x) => x !== label)].slice(0, 6);
    store('djinn.styles', JSON.stringify(JY.recent));
  }
  setCourse('style', label);
}
export function loadStyles() {
  fetch('/api/styles')
    .then((r) => (r.ok ? r.json() : null))
    .then((j) => j && (JY.styles = j))
    .catch(() => {});
}

export function jyState(force = false) {
  const L = S()?.library;
  if (!JY.on || !L) return;
  const ref = reference(), now = ref ? L.decks[ref.j] : null;
  if (now != null && now !== playing) {
    const at = JY.trail.indexOf(now);
    JY.trail = at >= 0 ? JY.trail.slice(at) : [now];
  }
  playing = now ?? playing;
  if (!JY.trail.length) {
    const t = L.decks.find((x) => x != null) ?? LIB.cursor;
    if (t != null) JY.trail = [t];
  }
  const k = JSON.stringify([JY.trail, JY.course, L.decks, L.lists, ui.wide]);
  if (force || k !== key || (L.gen !== gen && performance.now() - fetchedAt > 3000)) {
    key = k;
    gen = L.gen;
    jyFetch();
  }
}

function jyFetch() {
  if (busy) return void (again = true);
  const root = JY.trail.at(-1);
  if (root == null) return void (JY.data = null);
  const k = key;
  busy = true;
  again = false;
  fetchedAt = performance.now();
  const c = Object.entries(JY.course).map(([p, v]) => `&${p}=${encodeURIComponent(v)}`).join('');
  fetch(`/api/journey?i=${root}${c}&n=${ui.wide ? 7 : 6}&walk=1&not=${JY.trail.slice(0, -1).join(',')}`)
    .then((r) => (r.ok ? (r.json() as Promise<JourneyJson>) : null))
    .then((j) => {
      if (k !== key) return;
      JY.data = j;
      for (const r of [j?.root, ...(j?.picks || [])]) if (r) (JY.names[r[0]] = jyName(r)[1]), (JY.rows[r[0]] = r);
    })
    .catch(() => {})
    .finally(() => {
      busy = false;
      if (again || k !== key) jyFetch();
    });
}

/** Back along the trail to its `k`th track. */
export function trailTo(k: number) {
  JY.trail = JY.trail.slice(0, k + 1);
  jyState(true);
}
export function trailPush(id: number) {
  JY.trail.push(id);
  jyState(true);
}

onState(() => jyState());
