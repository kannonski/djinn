// The page's own settings and its one animation frame for every canvas.
import { moving, onState } from './live.svelte';
import { store, stored } from './util';
import type { Mode } from './wave';
import type { DeckId } from './protocol';

export const SECS = ['audio', 'ctrl', 'lib', 'look', 'fx', 'mix', 'phones'] as const;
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
/** Lanes: each deck in its wave; Mix ⇄ Dig: lanes that fold into strips
 * while browsing; Side: the library in a column beside the decks. */
export const LAYOUTS = ['lanes', 'mixdig', 'side', 'mixer'] as const;
export type Layout = (typeof LAYOUTS)[number];
export const LAYOUT_NAME: Record<Layout, string> = { lanes: 'Lanes', mixdig: 'Mix ⇄ Dig', side: 'Side library', mixer: 'Mixer on screen' };

export const ui = $state({
  wave: stored<Mode>('seyir-wave', 'stems', (s) => (s === 'freq' ? 'freq' : 'stems')),
  phase: stored<PhaseLook>('seyir-phase', 'rows', (s) => (PHASES.includes(s as PhaseLook) ? (s as PhaseLook) : 'rows')),
  picks: stored<PicksLook>('seyir-picks', 'chips', (s) => (LOOKS.includes(s as PicksLook) ? (s as PicksLook) : 'chips')),
  match: stored<Aspect[]>('seyir-match', ['sound', 'key'], (s) => {
    const a = s.split(',').filter((x): x is Aspect => ASPECTS.includes(x as Aspect));
    return a.length ? a : ['sound', 'key'];
  }),
  toast: '',
  toastOk: false,
  /** The settings open, on this section. */
  settings: false,
  sec: stored<Sec>('seyir-sec', 'audio', (s) => (SECS.includes(s as Sec) ? (s as Sec) : 'audio')),
  /** The window is wide enough for the Mac layout. */
  wide: false,
  layout: stored<Layout>('seyir-layout', 'lanes', (s) => (LAYOUTS.includes(s as Layout) ? (s as Layout) : 'lanes')),
  /** Mix ⇄ Dig, digging: the decks folded into strips. */
  dig: false,
  /** The FX rack under the decks. */
  rack: stored<boolean>('seyir-rack', true, (s) => s !== 'false'),
  /** The scratch section in the rack's place; the deck its pads scratch. */
  scratch: stored<boolean>('seyir-scratch', false, (s) => s === 'true'),
  scratchDeck: stored<DeckId>('seyir-scratch-deck', 'b', (s) => (s === 'a' ? 'a' : 'b')),
  /** Side: the library column's width (px). */
  libW: stored<number>('seyir-libw', 540, (s) => (+s >= 320 && +s <= 1400 ? +s : 540)),
});

const wideQuery = window.matchMedia('(min-width: 940px)');
ui.wide = wideQuery.matches;
wideQuery.addEventListener('change', (e) => (ui.wide = e.matches));

// A phone conducts the set instead of showing the desk, unless asked for the desk.
const phoneQuery = window.matchMedia('(max-width: 599px), (pointer: coarse) and (max-height: 499px)');
export const PHONE = $state({
  narrow: phoneQuery.matches,
  desk: stored<boolean>('seyir-desk', false, (s) => s === 'true'),
});
phoneQuery.addEventListener('change', (e) => (PHONE.narrow = e.matches));
export const phoneView = () => PHONE.narrow && !PHONE.desk;
export function setDesk(on: boolean) {
  PHONE.desk = on;
  store('seyir-desk', String(on));
  settle();
}

export function setWave(m: Mode) {
  ui.wave = m;
  store('seyir-wave', m);
  redraw();
}

export function setPhase(p: PhaseLook) {
  ui.phase = p;
  store('seyir-phase', p);
  redraw();
}

export function setPicks(p: PicksLook) {
  ui.picks = p;
  store('seyir-picks', p);
}

/** Aspect `a` in or out of what the picks match on; one stays. */
export function toggleMatch(a: Aspect) {
  const m = ui.match.includes(a) ? ui.match.filter((x) => x !== a) : ASPECTS.filter((x) => x === a || ui.match.includes(x));
  if (!m.length) return;
  ui.match = m;
  store('seyir-match', m.join(','));
}

// Canvases change size with the layout, some over a transition.
const settle = () => (redraw(), setTimeout(redraw, 320));
export function setLayout(l: Layout) {
  ui.layout = l;
  store('seyir-layout', l);
  settle();
}
export const cycleLayout = () => setLayout(LAYOUTS[(LAYOUTS.indexOf(ui.layout) + 1) % LAYOUTS.length]);
export function setDig(on: boolean) {
  if (ui.dig === on) return;
  ui.dig = on;
  if (ui.layout === 'mixdig') settle();
}
export function setLibW(w: number) {
  ui.libW = Math.round(Math.min(1400, Math.max(320, w)));
  store('seyir-libw', String(ui.libW));
  redraw();
}

export function setRack(on: boolean) {
  ui.rack = on;
  store('seyir-rack', String(on));
}
export function setScratch(on: boolean) {
  ui.scratch = on;
  store('seyir-scratch', String(on));
}
export function setScratchDeck(d: DeckId) {
  ui.scratchDeck = d;
  store('seyir-scratch-deck', d);
}

export function setSec(s: Sec) {
  ui.sec = s;
  store('seyir-sec', s);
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
// Mix ⇄ Dig: a track loaded or a plan armed or started is mixing again.
let mixing = '';
onState((s) => {
  dirty = true;
  const m = `${s.decks.a.track}|${s.decks.b.track}|${s.plan?.state ?? ''}`;
  if (mixing && m !== mixing) setDig(false);
  mixing = m;
});
addEventListener('resize', redraw);
function frame() {
  requestAnimationFrame(frame);
  if (!dirty && !moving()) return;
  dirty = false;
  tick.n++;
  for (const f of painters) f();
}
requestAnimationFrame(frame);
