<script lang="ts">
  import { S } from '../lib/live.svelte';
  import { LIB, SRC, TREE, deleteTap, listChange, listName, showList, showServer, showSource, toggleFolder } from '../lib/library.svelte';
  import { toast } from '../lib/ui.svelte';
  import { pop } from '../lib/motion';
  import { JY, jyShow } from '../lib/journey.svelte';
  import type { List, ListKind, Server } from '../lib/protocol';
  import Icon from './Icon.svelte';
  import ServerForm from './ServerForm.svelte';

  const of = (k: ListKind) => TREE.lists.filter((x) => x.kind === k);
  const folders = $derived([
    { kind: 'history' as const, title: 'History', icon: 'history' as const, items: of('history').reverse(), add: false },
    { kind: 'gig' as const, title: 'Gigs', icon: null, items: of('gig'), add: true },
    { kind: 'crate' as const, title: 'Crates', icon: null, items: of('crate'), add: true },
  ]);
  let draft = $state('');
  // Right-click on a gig or crate.
  let menu = $state<{ x: List; left: number; top: number } | null>(null);
  // Right-click on a server.
  let srvMenu = $state<{ x: Server; left: number; top: number } | null>(null);
  let adding = $state(false);
  // A server lets its tracks be downloaded.
  const downloadable = (x: List) => x.down != null || (x.streams > 0 && SRC.servers.some((s) => s.download));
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
  const chooseSrc = (src: string) => {
    if (JY.on) jyShow(false);
    showSource(src);
  };
  const srvTitle = (x: Server) =>
    `${x.url.replace(/^https:\/\//, '')} · ${x.state === 'refused' ? 'wrong password' : x.state === 'online' && x.read < x.end ? `reading ${Math.floor((100 * x.read) / x.end)}%` : x.state}${x.shown ? '' : ' · hidden'}`;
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
      menu = { x, left: Math.min(e.clientX, innerWidth - 220), top: Math.min(e.clientY, innerHeight - 140) };
    }}
  >
    {#if TREE.edit?.id === x.id}
      {@render input(x.kind, x.name)}
    {:else}
      <span class="nm">{arm ? 'delete?' : listName(x)}</span>
      {#if x.stems != null}
        {@const all = x.stems >= x.n}
        <span class="tst" class:all title="Stems {x.stems} / {x.n}"><Icon name="stems" />{all ? '' : `${x.stems}/`}</span>
      {/if}
      {#if x.down != null}
        {@const all = x.down >= x.n}
        <span class="tst" class:all title="Without a server {x.down} / {x.n}"><Icon name="cloud-check" />{all ? '' : `${x.down}/`}</span>
      {/if}
      <span class="n">{x.n}</span>
      {#if TREE.keeps}<button class="x" title="Delete" onclick={(e) => (e.stopPropagation(), deleteTap(x.id))}><Icon name="x" /></button>{/if}
    {/if}
  </div>
{/snippet}

{#snippet folder(f: (typeof folders)[number])}
  {@const shut = TREE.shut[f.kind]}
  <div class="tf" role="button" tabindex="0" onclick={() => toggleFolder(f.kind)} onkeydown={(e) => e.key === 'Enter' && toggleFolder(f.kind)}><Icon name={shut ? 'chevron-right' : 'chevron-down'} />{#if f.icon}<Icon name={f.icon} />{/if}{f.title}</div>
  {#if !shut}
    {#each f.items as x (x.id)}{@render item(x)}{/each}
    {#if f.add && TREE.keeps}
      {#if TREE.edit && TREE.edit.id == null && TREE.edit.kind === f.kind}
        <div class="ti new">{@render input(f.kind, '')}</div>
      {:else}
        <div class="ti new" role="button" tabindex="0" onclick={() => edit(f.kind, null, '')} onkeydown={(e) => e.key === 'Enter' && edit(f.kind, null, '')}><Icon name="plus" />{f.kind}</div>
      {/if}
    {/if}
  {/if}
{/snippet}

<svelte:window
  onpointerdown={(e) => (menu || srvMenu) && !(e.target as Element).closest('.cmenu') && ((menu = null), (srvMenu = null))}
  onkeydown={(e) => e.key === 'Escape' && ((menu = null), (srvMenu = null))}
  onblur={() => ((menu = null), (srvMenu = null))}
/>

{#if srvMenu}
  {@const x = srvMenu.x}
  <div class="cmenu" role="menu" style:left="{srvMenu.left}px" style:top="{srvMenu.top}px" transition:pop>
    <button
      role="menuitem"
      onclick={() => {
        showServer(x.name, !x.shown);
        srvMenu = null;
      }}><Icon name={x.shown ? 'eye-off' : 'eye'} />{x.shown ? 'Hide' : 'Show'}</button
    >
  </div>
{/if}

{#if menu}
  {@const x = menu.x}
  <div class="cmenu" role="menu" style:left="{menu.left}px" style:top="{menu.top}px" transition:pop>
    <button
      role="menuitem"
      onclick={() => {
        listChange({ op: 'stems', list: x.id, on: x.stems == null });
        menu = null;
      }}><Icon name="stems" />{x.stems == null ? 'Separate stems' : 'Stop separating stems'}</button
    >
    {#if downloadable(x)}
      <button
        role="menuitem"
        onclick={() => {
          listChange({ op: 'download', list: x.id, on: x.down == null });
          menu = null;
        }}><Icon name={x.down == null ? 'cloud-check' : 'cloud-off'} />{x.down == null ? 'Download' : 'Remove download'}</button
      >
    {/if}
    <button role="menuitem" onclick={() => toSerato(x)}><Icon name="share" />Send to Serato</button>
  </div>
{/if}

<aside class="tree">
  {@render folder(folders[0])}
  <div class="ti" class:on={JY.on} role="button" tabindex="0" onclick={() => jyShow(true)} onkeydown={(e) => e.key === 'Enter' && jyShow(true)}><Icon name="route" /><span class="nm">Journey</span></div>
  <div class="ti" class:on={LIB.list == null && LIB.src == null && !JY.on} data-l="" role="button" tabindex="0" onclick={() => choose(null)} onkeydown={(e) => e.key === 'Enter' && choose(null)}>
    <Icon name="library" /><span class="nm">Library</span><span class="n">{S()?.library?.total ?? ''}</span>
    {#if TREE.keeps}<button class="x" title="Add a server" onclick={(e) => (e.stopPropagation(), (adding = !adding))}><Icon name="plus" /></button>{/if}
  </div>
  {#if SRC.servers.length && SRC.folder}
    {@const f = SRC.folder}
    <div class="ti src" class:on={LIB.src === '' && !JY.on} role="button" tabindex="0" onclick={() => chooseSrc('')} onkeydown={(e) => e.key === 'Enter' && chooseSrc('')}>
      <Icon name={f.drive ? 'hard-drive' : 'folder'} /><span class="nm">{f.name}</span><span class="n">{f.tracks}</span>
    </div>
  {/if}
  {#each SRC.servers as x (x.name)}
    <div
      class="ti src"
      class:on={LIB.src === x.name && !JY.on}
      class:dim={!x.shown || x.state === 'offline' || x.state === 'refused'}
      title={srvTitle(x)}
      role="button"
      tabindex="0"
      onclick={() => chooseSrc(x.name)}
      onkeydown={(e) => e.key === 'Enter' && chooseSrc(x.name)}
      oncontextmenu={(e) => {
        e.preventDefault();
        srvMenu = { x, left: Math.min(e.clientX, innerWidth - 220), top: Math.min(e.clientY, innerHeight - 60) };
      }}
    >
      <Icon name={x.state === 'offline' || x.state === 'refused' ? 'cloud-off' : 'cloud'} /><span class="nm">{x.name}</span>
      {#if x.shown}<span class="n">{x.tracks}</span>{:else}<Icon name="eye-off" />{/if}
    </div>
  {/each}
  {#if adding}<div class="ti src new"><ServerForm onDone={() => (adding = false)} /></div>{/if}
  {#each folders.slice(1) as f (f.kind)}{@render folder(f)}{/each}
</aside>
