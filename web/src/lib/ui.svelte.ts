// The page's own settings and its one animation frame for every canvas.
import { moving, onState } from './live.svelte';
import { store, stored } from './util';
import type { Mode } from './wave';

export const SECS = ['audio', 'ctrl', 'lib', 'look', 'phones'] as const;
export type Sec = (typeof SECS)[number];
/** How Live shows the picks above the library. */
export type PicksLook = 'rows' | 'chips' | 'sections';
const LOOKS: PicksLook[] = ['rows', 'chips', 'sections'];
/** How the top bar shows deck B's beats against deck A's. */
export type PhaseLook = 'rows' | 'boxes' | 'needle';
const PHASES: PhaseLook[] = ['rows', 'boxes', 'needle'];
/** What the picks are like the track playing on (Library.Aspect). */
export const ASPECTS = ['sound', 'bpm', 'key', 'beats', 'style', 'mood', 'energy'] as const;
export type Aspect = (typeof ASPECTS)[number];

export const ui = $state({
  wave: stored<Mode>('djinn-wave', 'stems', (s) => (s === 'freq' ? 'freq' : 'stems')),
  phase: stored<PhaseLook>('djinn-phase', 'rows', (s) => (PHASES.includes(s as PhaseLook) ? (s as PhaseLook) : 'rows')),
  picks: stored<PicksLook>('djinn-picks', 'chips', (s) => (LOOKS.includes(s as PicksLook) ? (s as PicksLook) : 'chips')),
  match: stored<Aspect[]>('djinn-match', ['sound', 'key'], (s) => {
    const a = s.split(',').filter((x): x is Aspect => ASPECTS.includes(x as Aspect));
    return a.length ? a : ['sound', 'key'];
  }),
  toast: '',
  toastOk: false,
  /** The settings open, on this section. */
  settings: false,
  sec: stored<Sec>('djinn-sec', 'audio', (s) => (SECS.includes(s as Sec) ? (s as Sec) : 'audio')),
  /** The window is wide enough for the Mac layout. */
  wide: false,
});

const wideQuery = window.matchMedia('(min-width: 940px)');
ui.wide = wideQuery.matches;
wideQuery.addEventListener('change', (e) => (ui.wide = e.matches));

export function setWave(m: Mode) {
  ui.wave = m;
  store('djinn-wave', m);
  redraw();
}

export function setPhase(p: PhaseLook) {
  ui.phase = p;
  store('djinn-phase', p);
  redraw();
}

export function setPicks(p: PicksLook) {
  ui.picks = p;
  store('djinn-picks', p);
}

/** Aspect `a` in or out of what the picks match on; one stays. */
export function toggleMatch(a: Aspect) {
  const m = ui.match.includes(a) ? ui.match.filter((x) => x !== a) : ASPECTS.filter((x) => x === a || ui.match.includes(x));
  if (!m.length) return;
  ui.match = m;
  store('djinn-match', m.join(','));
}

export function setSec(s: Sec) {
  ui.sec = s;
  store('djinn-sec', s);
}

let toastTimer = 0;
/** `ok`: news, not a failure. */
export function toast(msg: string, ok = false) {
  ui.toast = msg;
  ui.toastOk = ok;
  clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => (ui.toast = ''), 2500);
}

// Canvases draw in one animation frame: when something changed, and every
// frame while a deck moves.
const painters = new Set<() => void>();
/** Bumped each frame drawn: what shows the time reads it. */
export const tick = $state({ n: 0 });
let dirty = true;
export const redraw = () => (dirty = true);
/** Draws `f` each frame it is needed, until the returned function is called. */
export function painter(f: () => void) {
  painters.add(f);
  dirty = true;
  return () => painters.delete(f);
}
onState(() => (dirty = true));
addEventListener('resize', redraw);
function frame() {
  requestAnimationFrame(frame);
  if (!dirty && !moving()) return;
  dirty = false;
  tick.n++;
  for (const f of painters) f();
}
requestAnimationFrame(frame);
