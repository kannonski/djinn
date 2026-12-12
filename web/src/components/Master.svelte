<script lang="ts">
  // The master: its volume over its level, on one scale in dB, so the level
  // stays under the volume until it clips.
  import { untrack } from 'svelte';
  import { S, send } from '../lib/live.svelte';

  const FLOOR = -40, TOP = 3;
  const db = (g: number) => 20 * Math.log10(Math.max(g, 1e-6));
  const at = (g: number) => Math.min(1, Math.max(0, (db(g) - FLOOR) / (TOP - FLOOR)));
  // Full volume, 0 dB, on that scale.
  const UNITY = -FLOOR / (TOP - FLOOR);
  const gainAt = (x: number) => (x <= 0 ? 0 : 10 ** ((x * (TOP - FLOOR) + FLOOR) / 20));

  const level = $derived(at(S()?.levels.master ?? 0));
  const clip = $derived((S()?.levels.hot ?? 0) > 1);
  const vol = $derived(S()?.master ?? 0.9);
  // The highest level, held 1.5 s.
  let peak = $state(0);
  let peakAt = 0;
  $effect(() => {
    const l = level, now = performance.now();
    if (l >= untrack(() => peak) || now - peakAt > 1500) {
      peak = l;
      peakAt = now;
    }
  });
</script>

<div class="vmaster" class:clip title="Master volume · double-click for −0.9 dB">
  <span class="vmlab">MASTER</span>
  <span class="vmtrack">
    <span class="vmlevel" style:--l={level}></span>
    <span class="vmpeak" style:left="{peak * 100}%"></span>
    <input
      type="range"
      min="0"
      max={UNITY}
      step="0.005"
      value={at(vol)}
      style:width="{UNITY * 100}%"
      aria-label="Master volume"
      oninput={(e) => send({ type: 'master', value: gainAt(+e.currentTarget.value) })}
      ondblclick={() => send({ type: 'master', value: 0.9 })}
    />
  </span>
  <b>{vol > 0 ? db(vol).toFixed(1).replace('-', '−') : '−∞'}</b>
</div>
