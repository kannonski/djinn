<script lang="ts">
  // Live, above the library: the picks for the deck playing, as chips or
  // with their sections (rows sit in the list itself, LibList).
  import { other } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { loadTrack } from '../lib/library.svelte';
  import { PK, likes, rowsShown } from '../lib/next.svelte';
  import { ui } from '../lib/ui.svelte';
  import { bpmOff, clamp, shortName } from '../lib/util';
  import Next from './Next.svelte';

  const from = $derived(PK.from);
  const k = $derived(from ? S()?.decks[from] : null);
  const tempo = $derived(k?.loaded && k.bpm ? k.bpm * (1 + k.pitch) : 0);
  const chips = $derived(
    from && ui.picks === 'chips'
      ? likes[from].picks.map(([id, name, bpm, camelot, s]) => ({
          id, name: shortName(name), bpm, camelot, near: tempo && Math.abs(bpmOff(bpm, tempo)) > 0.03, bars: clamp(Math.floor(s * 10) - 1, 1, 5),
        }))
      : [],
  );
  // Two lines of as many as fit.
  let w = $state(0);
  const cols = $derived(Math.max(1, Math.floor((w - 36) / 136)));
</script>

{#if from && ui.picks === 'sections' && rowsShown(from)}
  <div class="picks secs"><Next d={from} max={2} /></div>
{:else if from && chips.length}
  {@const to = other(from)}
  <div class="picks chips" bind:clientWidth={w} style:grid-template-columns="auto repeat({cols}, minmax(0, 1fr))">
    <span class="pkf">≈ {from.toUpperCase()}</span>
    {#each chips.slice(0, 2 * cols) as c (c.id)}
      <button class="nx" title="{c.name} → deck {to.toUpperCase()}" onclick={() => loadTrack(c.id, to)}>
        <span class="nn">{c.name}</span>
        <span class="nm">
          <span class={c.near ? 'near' : 'ok'}>{Number(c.bpm).toFixed(1)}</span>
          <span class="ok">{c.camelot}</span>
          <span class="lk">{#each [1, 2, 3, 4, 5] as n}<i class:on={n <= c.bars}></i>{/each}</span>
        </span>
      </button>
    {/each}
  </div>
{/if}
