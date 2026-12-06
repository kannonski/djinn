<script lang="ts">
  // A deck's section menu: its name, merged with a neighbour, split at the
  // playhead, or back to the analysis.
  import { untrack } from 'svelte';
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { barBeat, barNow, decks, secOf, LABEL_INK, type Pad } from '../lib/track.svelte';
  import { toast } from '../lib/ui.svelte';
  import { pop } from '../lib/motion';
  import { SM, SONG, closeSecMenu } from '../lib/secmenu.svelte';

  let { d }: { d: DeckId } = $props();
  const CLUB = ['intro', 'buildup', 'drop', 'breakdown', 'cooldown', 'outro'];

  const k = $derived(S()?.decks[d]);
  const t = $derived(decks[d]);
  const pads = $derived(k?.loaded ? (t?.pads ?? null) : null);
  const menu = $derived(SM.menu?.d === d ? SM.menu : null);

  const shownAs = $derived(`${k?.track}:${k?.sections_gen}`);
  $effect(() => {
    void shownAs;
    untrack(() => SM.menu?.d === d && closeSecMenu());
  });

  const barsOf = (i: number) => {
    if (!pads || !t) return 0;
    const end = i + 1 < pads.length ? pads[i + 1].bar : Math.floor(t.barsIn) + 1;
    return end - pads[i].bar;
  };
  const nameOf = (p: Pad) => p.name || `bar ${p.bar}`;

  // A refused edit gets no answer: no new sections in time.
  function saving() {
    const track = k?.track, gen = k?.sections_gen;
    setTimeout(() => {
      const s = S()?.decks[d];
      if (s?.track === track && s?.sections_gen === gen) toast('sections not saved');
    }, 2000);
  }

  function edit(change: (list: { bar: number; label: string }[]) => void) {
    const tr = t;
    if (!pads || !tr?.gridOk || !k) return;
    const list = pads.map((p) => ({ bar: p.bar, label: p.name }));
    change(list);
    send({ type: 'sections', deck: d, track: k.track, list: list.map((x) => ({ start: secOf(tr, barBeat(tr, x.bar)), label: x.label })) });
    saving();
    closeSecMenu();
  }
  const rename = (i: number, name: string) => edit((l) => (l[i].label = l[i].label === name ? '' : name));
  const merge = (i: number) => edit((l) => l.splice(i, 1));
  function split() {
    const bar = Math.round(barNow(d));
    if (!t || bar <= 1 || bar > Math.floor(t.barsIn) || pads?.some((p) => p.bar === bar)) return closeSecMenu();
    edit((l) => {
      const at = l.findIndex((x) => x.bar > bar);
      l.splice(at < 0 ? l.length : at, 0, { bar, label: '' });
    });
  }
  function reset() {
    if (k) send({ type: 'sections', deck: d, track: k.track });
    saving();
    closeSecMenu();
  }
</script>

<svelte:window
  onpointerdown={(e) => menu && !(e.target as Element).closest('.cmenu') && closeSecMenu()}
  onkeydown={(e) => menu && e.key === 'Escape' && closeSecMenu()}
  onblur={() => menu && closeSecMenu()}
/>

{#if menu && pads?.[menu.i]}
  {@const i = menu.i}
  {@const p = pads[i]}
  <div class="cmenu smenu" role="menu" transition:pop style:left="{menu.left}px" style:top={menu.top == null ? null : `${menu.top}px`} style:bottom={menu.bottom == null ? null : `${menu.bottom}px`}>
    <div class="smh">Section at bar {p.bar} · {barsOf(i)} bars</div>
    <div class="snames">
      {#each menu.songs ? SONG : CLUB as name (name)}
        <button class="sname" class:on={p.name === name} style:--lab={LABEL_INK[name]} onclick={() => rename(i, name)}>{name}</button>
      {/each}
      <button class="sname more" onclick={() => SM.menu && (SM.menu.songs = !SM.menu.songs)}>{menu.songs ? 'intro, drop…' : 'verse, chorus…'}</button>
    </div>
    <hr />
    {#if i > 0}
      <button role="menuitem" onclick={() => merge(i)}>Merge with previous<small>{nameOf(pads[i - 1])} · {barsOf(i - 1)} bars</small></button>
    {/if}
    {#if i + 1 < pads.length}
      <button role="menuitem" onclick={() => merge(i + 1)}>Merge with next<small>{nameOf(pads[i + 1])} · {barsOf(i + 1)} bars</small></button>
    {/if}
    <button role="menuitem" onclick={split}>Split at the playhead</button>
    <hr />
    <button role="menuitem" class="dim" onclick={reset}>Back to the analysis</button>
  </div>
{/if}
