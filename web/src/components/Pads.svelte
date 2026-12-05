<script lang="ts">
  // A deck's sections as pads, lit where it plays: a pad goes to its
  // section's start at once, as a hot cue does (stopped, it cues there). A
  // mouse fires on press; a finger on lifting, so a scroll of the row that
  // starts on a pad jumps nowhere.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { barBeat, barNow, decks, secOf, LABEL_INK } from '../lib/track.svelte';
  import { drawChip } from '../lib/wave';
  import { tick, ui } from '../lib/ui.svelte';

  let { d }: { d: DeckId } = $props();
  const k = $derived(S()?.decks[d]);
  const t = $derived(decks[d]);
  const pads = $derived(k?.loaded ? (t?.pads ?? null) : null);
  const now = $derived((void tick.n, pads && t ? barNow(d) : 0));
  const cur = $derived(pads ? (pads.filter((p) => p.bar <= now + 0.001).at(-1)?.bar ?? null) : null);

  let touched: number | null = null;
  function go(bar: number) {
    if (t?.gridOk) send({ type: 'jump', deck: d, at: barBeat(t, bar), now: true });
  }
  function down(e: PointerEvent, bar: number) {
    if (e.button > 0) return;
    if (e.pointerType === 'touch') touched = bar;
    else go(bar);
  }
  function up(bar: number) {
    if (touched === bar) go(bar);
    touched = null;
  }

  function chip(cv: HTMLCanvasElement, bar: number) {
    $effect(() => {
      const tr = decks[d];
      void tr?.gen, tr?.barKey, ui.wave;
      if (tr?.gridOk) drawChip(cv, tr, ui.wave, secOf(tr, barBeat(tr, bar)), secOf(tr, barBeat(tr, bar + 8)));
    });
  }
</script>

<div class="spads">
  {#if pads}
    {#each pads as p (p.bar)}
      <button
        class="pbtn sp"
        class:on={cur === p.bar}
        aria-label="{p.name || 'section'} at bar {p.bar}"
        onpointerdown={(e) => down(e, p.bar)}
        onpointerup={() => up(p.bar)}
        onpointercancel={() => (touched = null)}
      >
        <canvas use:chip={p.bar}></canvas><i style:color={p.name ? LABEL_INK[p.name] : null}>{p.name || 'bar'}</i>{p.bar}
      </button>
    {/each}
  {/if}
</div>
