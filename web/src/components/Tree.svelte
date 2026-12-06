<script lang="ts">
  import { S } from '../lib/live.svelte';
  import { LIB, TREE, deleteTap, listChange, listName, showList, toggleFolder } from '../lib/library.svelte';
  import { toast } from '../lib/ui.svelte';
  import { pop } from '../lib/motion';
  import { JY, jyShow } from '../lib/journey.svelte';
  import type { List, ListKind } from '../lib/protocol';

  const of = (k: ListKind) => TREE.lists.filter((x) => x.kind === k);
  const folders = $derived([
    { kind: 'history' as const, title: '◷ History', items: of('history').reverse(), add: false },
    { kind: 'gig' as const, title: 'Gigs', items: of('gig'), add: true },
    { kind: 'crate' as const, title: 'Crates', items: of('crate'), add: true },
  ]);
  let draft = $state('');
  // Right-click on a gig or crate.
  let menu = $state<{ x: List; left: number; top: number } | null>(null);
  const STEMS = 'M3 6h18M3 10h14M3 14h10M3 18h6';
  const OUT = 'M12 15V3 M7 8l5-5 5 5 M5 13v7h14v-7';
  async function toSerato(x: List) {
    menu = null;
    const r = await listChange({ op: 'serato', list: x.id });
    if (r.ok || r.status === 409) toast(await r.text(), r.ok);
  }

  function edit(kind: string, id: number | null, value: string) {
    TREE.edit = { kind, id };
    draft = value;
  }
  async function finish(keep: boolean, value: string) {
    const e = TREE.edit;
    if (!e) return;
    TREE.edit = null;
    const name = draft.trim();
    if (keep && name && name !== value) await listChange(e.id == null ? { op: 'new', kind: e.kind, name } : { op: 'rename', list: e.id, name });
  }
  const focus = (el: HTMLInputElement) => {
    el.focus();
    el.select();
  };
  const choose = (id: number | null) => {
    if (JY.on) jyShow(false);
    showList(id);
  };
</script>

{#snippet input(kind: string, value: string)}
  <input
    class="ti-in"
    maxlength="80"
    placeholder={kind === 'gig' ? 'Venue 19/12' : 'Name'}
    bind:value={draft}
    use:focus
    onkeydown={(e) => {
      e.stopPropagation();
      if (e.key === 'Enter') finish(true, value);
      else if (e.key === 'Escape') finish(false, value);
    }}
    onblur={() => finish(true, value)}
    onclick={(e) => e.stopPropagation()}
  />
{/snippet}

{#snippet item(x: List)}
  {@const arm = TREE.arm === x.id}
  <div
    class="ti"
    class:on={LIB.list === x.id && !JY.on}
    class:arm
    data-l={x.id}
    data-kind={x.kind}
    role="button"
    tabindex="0"
    onclick={() => choose(x.id)}
    onkeydown={(e) => e.key === 'Enter' && choose(x.id)}
    ondblclick={() => x.kind !== 'history' && TREE.keeps && edit(x.kind, x.id, x.name)}
    oncontextmenu={(e) => {
      if (x.kind === 'history' || !TREE.keeps) return;
      e.preventDefault();
      menu = { x, left: Math.min(e.clientX, innerWidth - 220), top: Math.min(e.clientY, innerHeight - 100) };
    }}
  >
    {#if TREE.edit?.id === x.id}
      {@render input(x.kind, x.name)}
    {:else}
      <span class="nm">{arm ? 'delete?' : listName(x)}</span>
      {#if x.stems != null}
        {@const all = x.stems >= x.n}
        <span class="tst" class:all title="Stems {x.stems} / {x.n}"><svg viewBox="0 0 24 24" aria-hidden="true"><path d={STEMS} /></svg>{all ? '' : `${x.stems}/`}</span>
      {/if}
      <span class="n">{x.n}</span>
      {#if TREE.keeps}<button class="x" title="Delete" onclick={(e) => (e.stopPropagation(), deleteTap(x.id))}>×</button>{/if}
    {/if}
  </div>
{/snippet}

{#snippet folder(f: (typeof folders)[number])}
  {@const shut = TREE.shut[f.kind]}
  <div class="tf" role="button" tabindex="0" onclick={() => toggleFolder(f.kind)} onkeydown={(e) => e.key === 'Enter' && toggleFolder(f.kind)}>{shut ? '▸' : '▾'} {f.title}</div>
  {#if !shut}
    {#each f.items as x (x.id)}{@render item(x)}{/each}
    {#if f.add && TREE.keeps}
      {#if TREE.edit && TREE.edit.id == null && TREE.edit.kind === f.kind}
        <div class="ti new">{@render input(f.kind, '')}</div>
      {:else}
        <div class="ti new" role="button" tabindex="0" onclick={() => edit(f.kind, null, '')} onkeydown={(e) => e.key === 'Enter' && edit(f.kind, null, '')}>+ {f.kind}</div>
      {/if}
    {/if}
  {/if}
{/snippet}

<svelte:window
  onpointerdown={(e) => menu && !(e.target as Element).closest('.cmenu') && (menu = null)}
  onkeydown={(e) => e.key === 'Escape' && (menu = null)}
  onblur={() => (menu = null)}
/>

{#if menu}
  {@const x = menu.x}
  <div class="cmenu" role="menu" style:left="{menu.left}px" style:top="{menu.top}px" transition:pop>
    <button
      role="menuitem"
      onclick={() => {
        listChange({ op: 'stems', list: x.id, on: x.stems == null });
        menu = null;
      }}><svg viewBox="0 0 24 24" aria-hidden="true"><path d={STEMS} /></svg>{x.stems == null ? 'Separate stems' : 'Stop separating stems'}</button
    >
    <button role="menuitem" onclick={() => toSerato(x)}><svg viewBox="0 0 24 24" aria-hidden="true"><path d={OUT} /></svg>Send to Serato</button>
  </div>
{/if}

<aside class="tree">
  {@render folder(folders[0])}
  <div class="ti" class:on={JY.on} role="button" tabindex="0" onclick={() => jyShow(true)} onkeydown={(e) => e.key === 'Enter' && jyShow(true)}><span class="nm">⇢ Journey</span></div>
  <div class="ti" class:on={LIB.list == null && !JY.on} data-l="" role="button" tabindex="0" onclick={() => choose(null)} onkeydown={(e) => e.key === 'Enter' && choose(null)}>
    <span class="nm">♫ Library</span><span class="n">{S()?.library?.total ?? ''}</span>
  </div>
  {#each folders.slice(1) as f (f.kind)}{@render folder(f)}{/each}
</aside>
