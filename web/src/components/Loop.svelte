<script lang="ts">
  // A deck's loop: IN, then OUT loops back to it (whole beats with quantize);
  // reloop ends it or takes it up again; the auto loop plays its length from
  // the beat just played, its button lit and showing the loop's length while
  // one plays, which a press ends. ½ and ×2 resize a loop that plays.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { beatAt, decks } from '../lib/track.svelte';
  import { autoLoop, loopSize as size, resizeLoop } from '../lib/loop.svelte';
  import Icon from './Icon.svelte';

  // block: 3 × 2 beside the pads; row: one line; mini: the loop's state alone.
  let { d, look = 'block' }: { d: DeckId; look?: 'block' | 'row' | 'mini' } = $props();
  const k = $derived(S()?.decks[d]);
  const t = $derived(decks[d]);
  const on = $derived(!!k?.loaded);
  const grid = $derived(on && !!t?.gridOk);
  const inAt = $derived(on ? (k?.loop_in_secs ?? null) : null);
  const outAt = $derived(on ? (k?.loop_out_secs ?? null) : null);
  const looping = $derived(on && !!k?.looping);
  const waiting = $derived(inAt != null && outAt == null);
  // The loop's length in beats, from the grid.
  const beats = $derived.by(() => {
    if (!grid || inAt == null || outAt == null || !t) return null;
    const a = beatAt(t, inAt), b = beatAt(t, outAt);
    return a == null || b == null ? null : b - a;
  });
  const FR: Record<number, string> = { 0.5: '½', 0.25: '¼', 0.125: '⅛', 0.0625: '1/16', 0.03125: '1/32' };
  function label(n: number): string {
    const r = Math.round(n);
    if (r >= 1 && Math.abs(n - r) < 0.02) return `${r}`;
    for (const [v, s] of Object.entries(FR)) if (Math.abs(n - +v) < 0.005) return s;
    return n.toFixed(1);
  }
  const shown = $derived(looping && beats != null ? label(beats) : label(size[d]));
</script>

{#if look === 'mini'}
  {#if inAt != null && outAt != null}
    <button class="lpb lmini" class:lit={looping} aria-pressed={looping} title={looping ? 'Exit the loop' : 'Reloop'} onclick={() => send({ type: 'reloop', deck: d })}
      ><Icon name="repeat" />{beats != null ? label(beats) : ''}</button
    >
  {/if}
{:else if on || look === 'row'}
  <div class="loop {look}" role="group" aria-label="Loop, deck {d.toUpperCase()}">
    <button class="lpb" class:wait={waiting} disabled={!on} title="Loop in" onclick={() => send({ type: 'loop_in', deck: d })}>IN</button>
    <button class="lpb" disabled={!on || inAt == null} title="Loop out: loops back to IN" onclick={() => send({ type: 'loop_out', deck: d })}>OUT</button>
    <button
      class="lpb"
      class:lit={looping}
      aria-pressed={looping}
      disabled={!on || inAt == null || outAt == null}
      title={looping ? 'Exit the loop' : 'Reloop'}
      onclick={() => send({ type: 'reloop', deck: d })}>{#if looping}EXIT{:else}<Icon name="repeat" />{/if}</button
    >
    <button class="lpb" disabled={!grid} title="Halve the loop" onclick={() => resizeLoop(d, 0.5)}>½</button>
    <button class="lpb n" class:lit={looping} aria-pressed={looping} disabled={!grid} title={looping ? 'Exit the loop' : `Loop ${shown} beats`} onclick={() => autoLoop(d)}>{shown}</button>
    <button class="lpb" disabled={!grid} title="Double the loop" onclick={() => resizeLoop(d, 2)}>×2</button>
  </div>
{/if}
