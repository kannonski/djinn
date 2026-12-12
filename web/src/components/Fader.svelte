<script lang="ts">
  // A fader, 0 at the bottom (or left) to 1: dragged from where it is, not
  // jumped to the pointer; wheeled; double-click back to its rest. A level
  // beside it, 0 to 1, if given.
  import { clamp } from '../lib/util';

  let {
    label,
    x,
    set,
    rest = 0.5,
    vertical = true,
    level = null,
    disabled = false,
  }: { label: string; x: number; set: (x: number) => void; rest?: number; vertical?: boolean; level?: number | null; disabled?: boolean } = $props();

  let el: HTMLElement;
  function down(e: PointerEvent) {
    if (e.button !== 0 || disabled) return;
    el.setPointerCapture(e.pointerId);
    const r = el.getBoundingClientRect(), from = x, p0 = vertical ? e.clientY : e.clientX;
    const span = vertical ? r.height : r.width;
    let last = from;
    const move = (m: PointerEvent) => {
      const d = vertical ? p0 - m.clientY : m.clientX - p0;
      const v = Math.round(clamp(from + d / span, 0, 1) * 1000) / 1000;
      if (v !== last) set((last = v));
    };
    el.addEventListener('pointermove', move);
    el.addEventListener('pointerup', () => el.removeEventListener('pointermove', move), { once: true });
  }
  function wheel(e: WheelEvent) {
    e.preventDefault();
    if (!disabled) set(clamp(x - Math.sign(e.deltaY) * 0.02, 0, 1));
  }
</script>

<div
  bind:this={el}
  class="fd"
  class:fdh={!vertical}
  class:off={disabled}
  role="slider"
  tabindex="-1"
  aria-label={label}
  aria-valuenow={Math.round(x * 100)}
  aria-disabled={disabled}
  onpointerdown={down}
  onwheel={wheel}
  ondblclick={() => !disabled && set(rest)}
>
  <span class="fdgroove"></span>
  {#if level != null}<span class="fdlevel" style:--l={level}></span>{/if}
  <span class="fdthumb" style={vertical ? `bottom:${x * 100}%` : `left:${x * 100}%`}></span>
</div>
