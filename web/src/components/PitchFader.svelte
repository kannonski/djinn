<script lang="ts">
  // A deck's pitch fader, as on a turntable: faster towards you, 0 at the
  // centre, which it snaps to; double-click back there. Its range steps
  // through ±8, 16 and 50%. Sync moves the pitch itself.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import Fader from './Fader.svelte';

  let { d }: { d: DeckId } = $props();
  const RANGES = [0.08, 0.16, 0.5];
  let r = $state(0);
  const k = $derived(S()?.decks[d]);
  const R = $derived(RANGES[r]);
  const pitch = $derived(k?.pitch ?? 0);
  const x = $derived(Math.min(1, Math.max(0, 0.5 - pitch / (2 * R))));
  function set(v: number) {
    const p = (0.5 - v) * 2 * R;
    send({ type: 'pitch', deck: d, value: Math.abs(p) < R * 0.02 ? 0 : p });
  }
  const pct = $derived(`${pitch < 0 ? '−' : '+'}${Math.abs(pitch * 100).toFixed(1)}`);
</script>

<div class="pf" style="grid-area:p{d}">
  <button class="pfr" aria-label="Pitch range" onclick={() => (r = (r + 1) % RANGES.length)}>±{R * 100}</button>
  <Fader label="Deck {d.toUpperCase()} pitch" {x} {set} disabled={!!k?.sync} />
  <b class:sync={k?.sync}>{k?.sync ? 'SYNC' : pct}</b>
</div>
