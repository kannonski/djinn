<script lang="ts">
  // A deck's sections as pads, lit where it plays: a pad goes to its
  // section's start at once (stopped, it cues there). A mouse fires on
  // press; a finger on lifting, so a scroll of the row that starts on a pad
  // jumps nowhere. The first eight are numbered as the controller's pads.
  // Right-click or a long press edits the sections.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { barBeat, barNow, decks, secOf, LABEL_INK } from '../lib/track.svelte';
  import { drawChip } from '../lib/wave';
  import { tick, ui } from '../lib/ui.svelte';
  import { openSecMenu } from '../lib/secmenu.svelte';

  let { d }: { d: DeckId } = $props();
  const SLOTS = 8;

  const k = $derived(S()?.decks[d]);
  const t = $derived(decks[d]);
  const pads = $derived(k?.loaded ? (t?.pads ?? null) : null);
  const now = $derived((void tick.n, pads && t ? barNow(d) : 0));
  const cur = $derived(pads ? (pads.filter((p) => p.bar <= now + 0.001).at(-1)?.bar ?? null) : null);

  function fire(i: number) {
    const p = pads?.[i];
    if (t?.gridOk && p) send({ type: 'jump', deck: d, at: barBeat(t, p.bar), now: true });
  }

  let touched: number | null = null;
  let held = 0;
  function down(e: PointerEvent, i: number) {
    if (e.button > 0) return;
    if (e.pointerType !== 'touch') return fire(i);
    touched = pads?.[i]?.bar ?? null;
    clearTimeout(held);
    const el = e.currentTarget as HTMLElement;
    held = window.setTimeout(() => {
      touched = null;
      openSecMenu(d, i, el, pads?.[i]?.name ?? '');
    }, 500);
  }
  function up(i: number) {
    clearTimeout(held);
    if (touched != null && touched === pads?.[i]?.bar) fire(i);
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
  {#each pads ?? [] as p, i (p.bar)}
    <button
      class="pbtn sp"
      class:on={cur === p.bar}
      aria-label="{p.name || 'section'} at bar {p.bar}"
      onpointerdown={(e) => down(e, i)}
      onpointerup={() => up(i)}
      onpointercancel={() => (clearTimeout(held), (touched = null))}
      oncontextmenu={(e) => {
        e.preventDefault();
        openSecMenu(d, i, e.currentTarget, p.name);
      }}
    >
      {#if i < SLOTS}<b class="pn">{i + 1}</b>{/if}
      <canvas use:chip={p.bar}></canvas><i style:color={p.name ? LABEL_INK[p.name] : null}>{p.name || 'bar'}</i>{p.bar}
    </button>
  {/each}
</div>
