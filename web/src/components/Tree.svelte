<script lang="ts">
  import { S } from '../lib/live.svelte';
  import { LIB, TREE, deleteTap, listChange, listName, showList, toggleFolder } from '../lib/library.svelte';
  import { JY, jyShow } from '../lib/journey.svelte';
  import type { List, ListKind } from '../lib/protocol';
  import { ui } from '../lib/ui.svelte';
  import ViewSeg from './ViewSeg.svelte';

  const of = (k: ListKind) => TREE.lists.filter((x) => x.kind === k);
  const folders = $derived([
    { kind: 'history' as const, title: '◷ History', items: of('history').reverse(), add: false },
    { kind: 'gig' as const, title: 'Gigs', items: of('gig'), add: true },
    { kind: 'crate' as const, title: 'Crates', items: of('crate'), add: true },
  ]);
  let draft = $state('');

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
  >
    {#if TREE.edit?.id === x.id}
      {@render input(x.kind, x.name)}
    {:else}
      <span class="nm">{arm ? 'delete?' : listName(x)}</span><span class="n">{x.n}</span>
      {#if TREE.keeps}<button class="x" title="Delete" onclick={(e) => (e.stopPropagation(), deleteTap(x.id))}>×</button>{/if}
    {/if}
  </div>
{/snippet}

<aside class="tree">
  {#if ui.wide}<ViewSeg tree />{/if}
  <div class="ti" class:on={JY.on} role="button" tabindex="0" onclick={() => jyShow(true)} onkeydown={(e) => e.key === 'Enter' && jyShow(true)}><span class="nm">⇢ Journey</span></div>
  <div class="ti" class:on={LIB.list == null && !JY.on} data-l="" role="button" tabindex="0" onclick={() => choose(null)} onkeydown={(e) => e.key === 'Enter' && choose(null)}>
    <span class="nm">♫ Library</span><span class="n">{S()?.library?.total ?? ''}</span>
  </div>
  {#each folders as f (f.kind)}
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
  {/each}
</aside>
