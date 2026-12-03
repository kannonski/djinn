// Dragging a track onto a deck, a gig or a crate. A mouse drags at once; a
// finger holds still first, so that it can scroll.
import { listChange, listName, listOf, loadTrack } from './library.svelte';
import { toast } from './ui.svelte';

type Drag = { id: number; name: string; x: number; y: number; touch: boolean; on: boolean; over: Element | null; timer?: number; ghost?: HTMLDivElement };
let drag: Drag | null = null;
/** A drag just ended: the click that follows is not a tap. */
export const DRAG = { dropped: false };

const target = (x: number, y: number) => document.elementFromPoint(x, y)?.closest('#panelA, #panelB, .ti[data-kind=gig], .ti[data-kind=crate]') ?? null;

/** A press on track `id`: a drag, if it moves (a mouse) or holds still (a finger). */
export function dragArm(e: PointerEvent, id: number, name: string) {
  if (e.button > 0) return;
  drag = { id, name, x: e.clientX, y: e.clientY, touch: e.pointerType !== 'mouse', on: false, over: null };
  if (drag.touch) drag.timer = window.setTimeout(() => drag && start(drag.x, drag.y), 350);
}
function start(x: number, y: number) {
  const d = drag;
  if (!d || d.on) return;
  d.on = true;
  d.ghost = document.createElement('div');
  d.ghost.className = 'ghost';
  d.ghost.textContent = d.name;
  document.body.append(d.ghost);
  document.body.classList.add('dragging');
  if (d.touch) navigator.vibrate?.(15);
  move(x, y);
}
function move(x: number, y: number) {
  const d = drag!;
  d.ghost!.style.left = x + 'px';
  d.ghost!.style.top = y + 'px';
  const t = target(x, y);
  if (t !== d.over) {
    d.over?.classList.remove('over');
    t?.classList.add('over');
    d.over = t;
  }
}
function end() {
  const d = drag;
  if (!d) return;
  clearTimeout(d.timer);
  d.ghost?.remove();
  d.over?.classList.remove('over');
  document.body.classList.remove('dragging');
  drag = null;
  if (d.on) {
    DRAG.dropped = true;
    setTimeout(() => (DRAG.dropped = false));
  }
}
async function drop(id: number, t: Element) {
  if (t.id === 'panelA' || t.id === 'panelB') return void loadTrack(id, t.id === 'panelA' ? 'a' : 'b');
  const x = listOf(+(t as HTMLElement).dataset.l!);
  if (!x) return;
  const r = await listChange({ op: 'add', list: x.id, track: id });
  if (r.status === 409) return toast(`already in ${listName(x)}`);
  t.classList.remove('got');
  void (t as HTMLElement).offsetWidth;
  t.classList.add('got');
}
addEventListener('pointermove', (e) => {
  const d = drag;
  if (!d) return;
  if (!d.on) {
    const far = Math.hypot(e.clientX - d.x, e.clientY - d.y) > 6;
    if (d.touch) return void (far && end());
    if (!far) return;
    start(e.clientX, e.clientY);
  }
  move(e.clientX, e.clientY);
});
addEventListener('pointerup', (e) => {
  const d = drag;
  if (!d) return;
  const t = d.on && target(e.clientX, e.clientY);
  end();
  if (t) drop(d.id, t);
});
addEventListener('pointercancel', end);
document.addEventListener('touchmove', (e) => drag?.on && e.preventDefault(), { passive: false });
