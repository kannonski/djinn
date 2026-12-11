// The desk's keyboard: deck A under the left hand, deck B under the right,
// mirrored. Keys go by where they are (KeyboardEvent.code), so the map
// stays put on AZERTY and other layouts; they are shown as the layout names them.
import { DECKS, type DeckId } from './protocol';
import { S, send } from './live.svelte';
import { autoLoop, resizeLoop } from './loop.svelte';
import { setSec, ui } from './ui.svelte';

type Act = 'play' | 'cue' | 'sync' | 'loop_in' | 'loop_out' | 'reloop' | 'auto' | 'half' | 'double';

export const KEYS: Record<DeckId, Record<Act, string> & { hot: string[] }> = {
  a: { play: 'KeyS', cue: 'KeyA', sync: 'KeyD', loop_in: 'KeyQ', loop_out: 'KeyW', reloop: 'KeyE', auto: 'KeyR', half: 'KeyZ', double: 'KeyX', hot: ['Digit1', 'Digit2', 'Digit3', 'Digit4'] },
  b: { play: 'KeyK', cue: 'KeyJ', sync: 'KeyL', loop_in: 'KeyU', loop_out: 'KeyI', reloop: 'KeyO', auto: 'KeyP', half: 'KeyN', double: 'KeyM', hot: ['Digit7', 'Digit8', 'Digit9', 'Digit0'] },
};

/** For Settings › Controls: what, and its keys per deck. */
export const KEY_ROWS: [string, (d: DeckId) => string[]][] = [
  ['Play · pause', (d) => [KEYS[d].play]],
  ['Cue: held, plays from it', (d) => [KEYS[d].cue]],
  ['Sync', (d) => [KEYS[d].sync]],
  ['Hot cues 1–4 · with Shift 5–8', (d) => KEYS[d].hot],
  ['Loop in · out', (d) => [KEYS[d].loop_in, KEYS[d].loop_out]],
  ['Reloop · exit', (d) => [KEYS[d].reloop]],
  ['Auto loop', (d) => [KEYS[d].auto]],
  ['Loop ½ · ×2', (d) => [KEYS[d].half, KEYS[d].double]],
];

const layout = $state<{ names: Map<string, string> | null }>({ names: null });
type KeyboardApi = { getLayoutMap(): Promise<Map<string, string>> };
(navigator as Navigator & { keyboard?: KeyboardApi }).keyboard
  ?.getLayoutMap()
  .then((m) => (layout.names = m))
  .catch(() => {});

/** The key's name on this keyboard's layout; the number row by its digits, which AZERTY's keys show too. */
export const keyName = (code: string) => (code.startsWith('Digit') ? code.slice(5) : (layout.names?.get(code) ?? code.replace(/^Key/, ''))).toUpperCase();

const found = new Map<string, [DeckId, Act | number]>();
for (const d of DECKS) {
  for (const [act, code] of Object.entries(KEYS[d])) if (typeof code === 'string') found.set(code, [d, act as Act]);
  KEYS[d].hot.forEach((code, i) => found.set(code, [d, i]));
}

/** Cue keys held down, to let go of on blur. */
const held = new Set<DeckId>();

function typing(e: KeyboardEvent): boolean {
  const el = e.target as HTMLElement | null;
  return !!el && (el.isContentEditable || ['INPUT', 'TEXTAREA', 'SELECT'].includes(el.tagName));
}

export function keyDown(e: KeyboardEvent) {
  if (e.metaKey || e.ctrlKey || e.altKey || typing(e)) return;
  if (e.key === '?') {
    setSec('ctrl');
    ui.settings = true;
    return e.preventDefault();
  }
  const hit = found.get(e.code);
  if (!hit) return;
  e.preventDefault();
  if (e.repeat) return;
  const [d, act] = hit;
  const k = S()?.decks[d];
  if (typeof act === 'number') return void send({ type: 'hotcue', deck: d, value: act + 1 + (e.shiftKey ? 4 : 0) });
  switch (act) {
    case 'play':
      return void send({ type: k?.playing ? 'pause' : 'play', deck: d });
    case 'cue':
      held.add(d);
      return void send({ type: 'cue', deck: d, on: true });
    case 'sync':
      return void send({ type: 'sync', deck: d, on: !k?.sync });
    case 'auto':
      return autoLoop(d);
    case 'half':
      return resizeLoop(d, 0.5);
    case 'double':
      return resizeLoop(d, 2);
    default:
      return void send({ type: act, deck: d });
  }
}

export function keyUp(e: KeyboardEvent) {
  const hit = found.get(e.code);
  if (hit?.[1] === 'cue' && held.delete(hit[0])) send({ type: 'cue', deck: hit[0], on: false });
}

export function letGo() {
  for (const d of held) send({ type: 'cue', deck: d, on: false });
  held.clear();
}
