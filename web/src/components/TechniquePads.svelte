<script lang="ts">
  // A deck's pads as the Rane's in its techniques mode: each scratches the
  // deck while held; ◂ ▸ page through the rest, as the Rane's PARAM.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { holdTechnique, loadTechniques, padOrder, releaseTechnique, ttm } from '../lib/scratch.svelte';
  import Icon from './Icon.svelte';

  let { d }: { d: DeckId } = $props();
  loadTechniques();
  const W = 34, H = 14;
  const k = $derived(S()?.decks[d]);
  const order = $derived(padOrder());
  const pages = $derived(Math.max(1, Math.ceil(order.length / 8)));
  const page = $derived(Math.min(k?.technique_page ?? 0, pages - 1));
  const pads = $derived(order.slice(page * 8, page * 8 + 8));
  const step = (by: number) => send({ type: 'technique_page', deck: d, step: by });
</script>

<svelte:window onblur={() => releaseTechnique()} />

<div class="spage" role="group" aria-label="Moves page">
  <button class="pbtn" aria-label="Previous moves" onclick={() => step(-1)}><Icon name="chevron-left" /></button>
  <b>{page + 1}/{pages}</b>
  <button class="pbtn" aria-label="Next moves" onclick={() => step(1)}><Icon name="chevron-right" /></button>
</div>
<div class="spads">
  {#each pads as t, i (t.name)}
    {@const g = ttm(t, W, H)}
    <button
      class="pbtn sp hc stech"
      class:on={k?.scratch === t.name}
      aria-pressed={k?.scratch === t.name}
      disabled={!k?.loaded}
      onpointerdown={(e) => holdTechnique(e, d, t.name)}
      onpointerup={() => releaseTechnique(t.name)}
      onpointercancel={() => releaseTechnique(t.name)}
      oncontextmenu={(e) => e.preventDefault()}
    >
      <b class="pn">{i + 1}</b>
      <svg viewBox="0 0 {W} {H}" width={W} height={H} aria-hidden="true"><path class="off" d={g.off} /><path d={g.on} /></svg>
      <i class:long={t.name.length > 8}>{t.name.replace('_', ' ')}</i>
    </button>
  {/each}
</div>
