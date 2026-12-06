<script lang="ts">
  import { slide } from 'svelte/transition';
  import { DECKS } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { JY } from '../lib/journey.svelte';
  import { planUseful } from '../lib/plan.svelte';
  import { setLibW, ui } from '../lib/ui.svelte';
  import ViewBar from './ViewBar.svelte';
  import Settings from './Settings.svelte';
  import TrackInfo from './TrackInfo.svelte';
  import Zoom from './Zoom.svelte';
  import Mix from './Mix.svelte';
  import Deck from './Deck.svelte';
  import Tree from './Tree.svelte';
  import LibList from './LibList.svelte';
  import Journey from './Journey.svelte';
  import Rack from './Rack.svelte';

  const L = $derived(ui.layout);
  const dig = $derived(L === 'mixdig' && ui.dig);
  const look = $derived(L === 'side' ? 'card' : dig ? 'strip' : 'lane');
  // Digging, a transition still shows while it runs.
  const plan = $derived(planUseful() && (!dig || S()?.plan?.state === 'running'));
  const rack = $derived(ui.rack && !dig);

  function grab(e: PointerEvent) {
    const el = e.currentTarget as HTMLElement, x0 = e.clientX, w0 = ui.libW;
    el.setPointerCapture(e.pointerId);
    const move = (m: PointerEvent) => setLibW(w0 + m.clientX - x0);
    el.addEventListener('pointermove', move);
    el.addEventListener('pointerup', () => el.removeEventListener('pointermove', move), { once: true });
  }
</script>

{#snippet library()}
  <section class="panel lib" style="grid-area:lib">
    <Tree />
    {#if JY.on}<Journey />{:else}<LibList />{/if}
    {#if L === 'side' && ui.wide}<span class="libgrip" role="separator" aria-label="Library width" onpointerdown={grab}></span>{/if}
  </section>
{/snippet}

<div class="board {L}" class:dig style:--libw="{ui.libW}px">
  {#if L === 'side'}
    {@render library()}
    <section class="panel waves" style="grid-area:w">
      <ViewBar />
      {#each DECKS as d}<Zoom {d} />{/each}
      {#if plan}<div transition:slide={{ duration: 200 }}><Mix /></div>{/if}
    </section>
    {#each DECKS as d}<Deck {d} />{/each}
    {#if rack}<Rack />{/if}
  {:else}
    <div class="vtop"><ViewBar /></div>
    {#each DECKS as d}<Deck {d} {look} />{/each}
    {#if rack}<Rack />{/if}
    {#if plan}<section class="panel planp" transition:slide={{ duration: 200 }}><Mix /></section>{/if}
    {@render library()}
  {/if}
</div>
<Settings />
<TrackInfo />
<div id="toast" class:ok={ui.toastOk} style:display={ui.toast ? 'block' : 'none'}>{ui.toast}</div>
