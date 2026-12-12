<script lang="ts">
  // A deck's scratch bank: a pad loads its sound onto the deck as its track,
  // to scratch on the platter or with the rack; lit, the one loaded. Not
  // over a track playing. An empty pad adds sounds; right-click or a long
  // press takes one out.
  import { soundName, type DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { addSounds, forgetSound } from '../lib/sounds';
  import { pop } from '../lib/motion';

  let { d }: { d: DeckId } = $props();

  const sounds = $derived(Array.from({ length: 8 }, (_, i) => S()?.sounds[i] ?? null));
  const on = $derived(S()?.decks[d].sound ?? null);
  const busy = $derived(!!S()?.decks[d].playing && on == null);
  let failed = $state('');
  let input: HTMLInputElement;

  function fire(i: number) {
    if (sounds[i] == null) return input.click();
    if (!busy) send({ type: 'sound', deck: d, slot: i });
  }
  async function add() {
    if (input.files) failed = await addSounds(input.files);
    input.value = '';
  }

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
      if (sounds[i] != null) open(el, i);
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
    if (menu) forgetSound(menu.i);
    menu = null;
  }
</script>

<svelte:window
  onpointerdown={(e) => menu && !(e.target as Element).closest('.cmenu') && (menu = null)}
  onkeydown={(e) => menu && e.key === 'Escape' && (menu = null)}
/>

<div class="spads" title={failed || (busy ? 'stop the deck to load a sound' : '')}>
  {#each sounds as n, i (i)}
    <button
      class="pbtn sp hc sbank"
      class:set={n != null}
      class:on={on === i}
      disabled={n != null && busy}
      style:--hc="var(--acc)"
      aria-pressed={on === i}
      aria-label={n != null ? `load ${soundName(n)} on deck ${d.toUpperCase()}` : 'add a scratch sound'}
      onpointerdown={(e) => down(e, i)}
      onpointerup={() => up(i)}
      onpointercancel={() => (clearTimeout(held), (touched = null))}
      oncontextmenu={(e) => {
        e.preventDefault();
        if (n != null) open(e.currentTarget, i);
      }}
    >
      <b class="pn">{i + 1}</b>
      {#if n != null}<i>{soundName(n)}</i>{:else}<span class="hplus">+</span>{/if}
    </button>
  {/each}
  <input bind:this={input} type="file" accept="audio/*" multiple hidden onchange={add} />
</div>

{#if menu}
  <div class="cmenu" role="menu" style:left="{menu.left}px" style:top="{menu.top}px" transition:pop>
    <button role="menuitem" onclick={drop}>Take {soundName(sounds[menu.i] ?? '')} out</button>
  </div>
{/if}
