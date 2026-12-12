// Knobs and arcs: dragged up and down or wheeled, 0 to 1.
import { clamp } from './util';

/** Up and down drags an amount, a full range over 150 px. */
export function drag(e: PointerEvent, from: number, set: (v: number) => void) {
  if (e.button !== 0) return;
  const el = e.currentTarget as HTMLElement, y0 = e.clientY;
  el.setPointerCapture(e.pointerId);
  let last = from;
  const move = (m: PointerEvent) => {
    const v = Math.round(clamp(from + (y0 - m.clientY) / 150, 0, 1) * 100) / 100;
    if (v !== last) set((last = v));
  };
  el.addEventListener('pointermove', move);
  el.addEventListener('pointerup', () => el.removeEventListener('pointermove', move), { once: true });
}

export function wheel(e: WheelEvent, from: number, set: (v: number) => void, step = 0.05) {
  e.preventDefault();
  set(Math.round(clamp(from - Math.sign(e.deltaY) * step, 0, 1) * 100) / 100);
}

// Arcs over 3/4 of a turn, from the bottom left.
const ARC = 0.75;
export const arc = (rad: number, v: number) => `${(2 * Math.PI * rad * ARC * clamp(v, 0, 1)).toFixed(1)} ${(2 * Math.PI * rad).toFixed(1)}`;
