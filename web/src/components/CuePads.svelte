<script lang="ts">
  // A deck's eight hot cues, coloured as the Rane lights them: a pad plays
  // from its cue, or sets one at the playhead when empty. Right-click or a
  // long press deletes it. A mouse fires on press; a finger on lifting.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { decks } from '../lib/track.svelte';
  import { drawChip } from '../lib/wave';
  import { ui } from '../lib/ui.svelte';
  import { mmss } from '../lib/util';
  import { pop } from '../lib/motion';

  let { d }: { d: DeckId } = $props();
  // zig/rane.zig cue_colours, brighter.
  const INK = ['#ff5c5c', '#ff9f40', '#4f8cff', '#ffd84a', '#34d399', '#ff5ccf', '#3ddbe8', '#a78bfa'];

  const k = $derived(S()?.decks[d]);
  const cues = $derived(k?.loaded ? Array.from({ length: 8 }, (_, i) => k.hotcues_secs[i] ?? null) : []);

  const fire = (i: number) => send({ type: 'hotcue', deck: d, value: i + 1 });

  let touched: number | null = null;
  let held = 0;
  function down(e: PointerEvent, i: number) {
    if (e.button > 0) return;
    if (e.pointerType !== 'touch') return fire(i);
    touched = i;
    clearTimeout(held);
    const el = e.currentTarget as HTMLElement;
    held = window.setTimeout(() => {
      touched = null;
      if (cues[i] != null) open(el, i);
    }, 500);
  }
  function up(i: number) {
    clearTimeout(held);
    if (touched === i) fire(i);
    touched = null;
  }

  let menu = $state<{ i: number; left: number; top: number } | null>(null);
  function open(el: Element, i: number) {
    const r = el.getBoundingClientRect();
    menu = { i, left: Math.max(8, Math.min(r.left, innerWidth - 208)), top: r.bottom + 6 };
  }
  function drop() {
    if (menu) send({ type: 'hotcue_clear', deck: d, value: menu.i + 1 });
    menu = null;
  }

  // Eight bars from the cue, or eight seconds without a grid.
  function chip(cv: HTMLCanvasElement, at: number) {
    $effect(() => {
      const tr = decks[d];
      void tr?.gen, ui.wave;
      if (!tr) return;
      const span = tr.gridOk && tr.bpm ? (8 * tr.meter * 60) / tr.bpm : 8;
      drawChip(cv, tr, ui.wave, at, at + span);
    });
  }
</script>

<svelte:window
  onpointerdown={(e) => menu && !(e.target as Element).closest('.cmenu') && (menu = null)}
  onkeydown={(e) => menu && e.key === 'Escape' && (menu = null)}
/>

<div class="spads">
  {#each cues as at, i (i)}
    <button
      class="pbtn sp hc"
      class:set={at != null}
      style:--hc={INK[i]}
      aria-label={at != null ? `hot cue ${i + 1} at ${mmss(at)}` : `set hot cue ${i + 1}`}
      onpointerdown={(e) => down(e, i)}
      onpointerup={() => up(i)}
      onpointercancel={() => (clearTimeout(held), (touched = null))}
      oncontextmenu={(e) => {
        e.preventDefault();
        if (at != null) open(e.currentTarget, i);
      }}
    >
      <b class="pn">{i + 1}</b>
      {#if at != null}
        {#key at}<canvas use:chip={at}></canvas>{/key}<i>{mmss(at)}</i>
      {:else}
        <span class="hplus">+</span>
      {/if}
    </button>
  {/each}
</div>

{#if menu}
  <div class="cmenu" role="menu" style:left="{menu.left}px" style:top="{menu.top}px" transition:pop>
    <button role="menuitem" onclick={drop}>Delete cue {menu.i + 1}</button>
  </div>
{/if}
