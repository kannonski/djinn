<script lang="ts">
  // A deck's sections as pads: lit where it plays, dashed while a jump waits
  // for the next beat (Settings › Display › Pads). A pad fires on press; a scroll that starts on one takes
  // its jump back.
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
  const waits = (bar: number) => !!t && k?.jump_to != null && Math.abs(barBeat(t, bar) - k.jump_to) < 0.01;

  let pressed: { bar: number; sent: boolean } | null = null;
  function press(e: PointerEvent, bar: number) {
    if (e.button > 0 || !t?.gridOk) return;
    const wait = waits(bar);
    send(wait ? { type: 'jump', deck: d } : { type: 'jump', deck: d, at: barBeat(t, bar), now: ui.jump === 'now' });
    pressed = { bar, sent: !wait };
  }
  function scrolled() {
    if (pressed?.sent) send({ type: 'jump', deck: d });
    pressed = null;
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
      {@const wait = waits(p.bar)}
      <button
        class="pbtn sp"
        class:wait
        class:on={cur === p.bar && !wait}
        aria-label="{p.name || 'section'} at bar {p.bar}"
        onpointerdown={(e) => press(e, p.bar)}
        onpointerup={() => (pressed = null)}
        onpointercancel={scrolled}
      >
        <canvas use:chip={p.bar}></canvas><i style:color={p.name ? LABEL_INK[p.name] : null}>{p.name || 'bar'}</i>{p.bar}
      </button>
    {/each}
  {/if}
</div>
