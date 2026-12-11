<script lang="ts">
  // Library: any track by name, in the whole library or a gig or crate; a tap
  // lines it up on the next deck. The first rows only: a search narrows.
  import type { LibRow, LibWindow } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { TREE } from '../lib/library.svelte';
  import { PL } from '../lib/plan.svelte';
  import { lineUp, onDeck, split } from '../lib/conduct.svelte';
  import { keyColor, keyMatch, styles } from '../lib/util';
  import Icon from './Icon.svelte';

  const N = 80;
  let q = $state('');
  let list = $state<number | null>(null);
  let rows = $state.raw<LibRow[]>([]);
  let count = $state(0);
  let busy = $state(false);
  const lists = $derived(TREE.lists.filter((x) => x.kind !== 'history'));
  const playing = $derived(S()?.decks[PL.out]);

  // The knobs keep walking what the desk shows (walk=0).
  let seq = 0;
  async function fetchRows(query: string, l: number | null) {
    const n = ++seq;
    busy = true;
    const r = await fetch(`/api/library?q=${encodeURIComponent(query)}&sort=i&desc=0&from=0&n=${N}${l != null ? '&list=' + l : ''}&walk=0`).catch(() => null);
    const j = r?.ok ? ((await r.json()) as LibWindow) : null;
    if (n !== seq) return;
    busy = false;
    if (j) (rows = j.rows), (count = j.count);
  }
  $effect(() => {
    const query = q.trim(), l = list;
    const t = setTimeout(() => fetchRows(query, l), query ? 220 : 0);
    return () => clearTimeout(t);
  });
</script>

<div class="pl-search">
  <label>
    <Icon name="search" />
    <input type="search" placeholder="Artist, title, a key like 8A…" bind:value={q} enterkeyhint="search" autocomplete="off" />
    {#if q}<button aria-label="Clear" onclick={() => (q = '')}><Icon name="x" /></button>{/if}
  </label>
  {#if lists.length}
    <div class="pl-lists">
      <button class:on={list == null} onclick={() => (list = null)}>All</button>
      {#each lists as x (x.id)}<button class:on={list === x.id} onclick={() => (list = x.id)}>{x.name}<em>{x.n}</em></button>{/each}
    </div>
  {/if}
</div>

<ul class="pl-rows" class:busy>
  {#each rows as r (r[0])}
    {@const [artist, title] = split(r[2])}
    {@const d = onDeck(r[0])}
    {@const st = styles(r[6])[0]?.name}
    <li>
      <button class="px-pick" class:on={!!d} onclick={() => lineUp(r[0], title)}>
        <span class="px-t">
          <b>{#if d}<span class="deck-tag">{d.toUpperCase()}</span>{/if}{title}</b>
          <small>{[artist, st].filter(Boolean).join(' · ')}</small>
        </span>
        <span class="px-m">
          <span>{r[3] != null ? r[3].toFixed(1) : '…'}</span>
          <span class:ok={!!playing?.loaded && keyMatch(r[4], playing.camelot)} style:color={playing?.loaded ? null : keyColor(r[4])}>{r[4] || '–'}</span>
        </span>
      </button>
    </li>
  {:else}
    {#if !busy}<li class="px-none">{q ? 'No track has those words.' : 'The library is empty.'}</li>{/if}
  {/each}
  {#if count > rows.length}<li class="px-none">{rows.length} of {count.toLocaleString()} · search to narrow</li>{/if}
</ul>
