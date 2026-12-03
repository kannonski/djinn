<script lang="ts">
  // A vertical fader: 0..1 of its travel; held, the engine's value does not move it.
  import { clamp } from '../lib/util';

  let { value, label, oninput }: { value: number; label: (v: number) => string; oninput: (v: number) => void } = $props();
  let el = $state<HTMLDivElement>();
  let held = $state<number | null>(null);
  let h = $state(0);
  const TOP = 12, BOT = 12;
  const shown = $derived(clamp(held ?? value, 0, 1));
  const fromY = (y: number) => {
    const r = el!.getBoundingClientRect();
    return clamp((r.bottom - BOT - y) / (r.height - TOP - BOT), 0, 1);
  };
  const set = (v: number) => {
    held = v;
    oninput(v);
  };
</script>

<div
  class="vfader"
  data-accent="p"
  bind:this={el}
  bind:clientHeight={h}
  role="slider"
  tabindex="-1"
  aria-valuenow={shown}
  onpointerdown={(e) => {
    el!.setPointerCapture(e.pointerId);
    set(fromY(e.clientY));
  }}
  onpointermove={(e) => held !== null && set(fromY(e.clientY))}
  onpointerup={() => (held = null)}
  onpointercancel={() => (held = null)}
  ondblclick={() => {
    oninput(0.5);
  }}
>
  <div class="rail"></div>
  <div class="vnotch"></div>
  <div class="cap" style:bottom="{BOT + shown * (h - TOP - BOT) - 11}px"></div>
</div>
<div class="flabel">{label(shown)}</div>
