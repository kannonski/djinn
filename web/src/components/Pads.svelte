<script lang="ts">
  // A deck's sections as pads, lit where it plays: a pad goes to its
  // section's start at once, as a hot cue does (stopped, it cues there). A
  // mouse fires on press; a finger on lifting, so a scroll of the row that
  // starts on a pad jumps nowhere. The first eight are numbered as the
  // controller's pads; one with the DJ's own hot cue plays that instead, and
  // its section moves after the eighth.
  // Right-click or a long press edits the sections.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { barBeat, barNow, decks, secOf, LABEL_INK, type Pad } from '../lib/track.svelte';
  import { drawChip } from '../lib/wave';
  import { tick, toast, ui } from '../lib/ui.svelte';
  import { pop } from '../lib/motion';

  let { d }: { d: DeckId } = $props();
  const SLOTS = 8;
  const CLUB = ['intro', 'buildup', 'drop', 'breakdown', 'cooldown', 'outro'];
  const SONG = ['verse', 'chorus', 'inst', 'bridge', 'solo', 'break'];

  const k = $derived(S()?.decks[d]);
  const t = $derived(decks[d]);
  const pads = $derived(k?.loaded ? (t?.pads ?? null) : null);
  const now = $derived((void tick.n, pads && t ? barNow(d) : 0));
  const cur = $derived(pads ? (pads.filter((p) => p.bar <= now + 0.001).at(-1)?.bar ?? null) : null);

  type Slot = { n: number | null; pad: Pad | null; i: number; cue: boolean };
  const slots = $derived.by((): Slot[] => {
    if (!pads) return [];
    const hot = k?.hotcues_secs ?? [];
    const list: Slot[] = [];
    const rest: number[] = [];
    for (let s = 0; s < SLOTS; s++) {
      if (hot[s] != null) {
        list.push({ n: s + 1, pad: null, i: s, cue: true });
        if (s < pads.length) rest.push(s);
      } else if (s < pads.length) list.push({ n: s + 1, pad: pads[s], i: s, cue: false });
    }
    for (let i = SLOTS; i < pads.length; i++) rest.push(i);
    for (const i of rest) list.push({ n: null, pad: pads[i], i, cue: false });
    return list;
  });

  function fire(x: Slot) {
    if (x.cue) return send({ type: 'hotcue', deck: d, value: x.i + 1 });
    if (t?.gridOk && x.pad) send({ type: 'jump', deck: d, at: barBeat(t, x.pad.bar), now: true });
  }

  // By key: the slots are made anew with each state message.
  const keyOf = (x: Slot) => (x.cue ? `c${x.i}` : `p${x.pad?.bar}`);
  let touched: string | null = null;
  let held = 0;
  function down(e: PointerEvent, x: Slot) {
    if (e.button > 0) return;
    if (e.pointerType !== 'touch') return fire(x);
    touched = keyOf(x);
    clearTimeout(held);
    const el = e.currentTarget as HTMLElement;
    held = window.setTimeout(() => {
      touched = null;
      if (x.pad) open(el, x.i);
    }, 500);
  }
  function up(x: Slot) {
    clearTimeout(held);
    if (touched === keyOf(x)) fire(x);
    touched = null;
  }

  // ═══ editing ═══
  // Under the pad, or over it in the lower half of the window.
  let menu = $state<{ i: number; left: number; top: number | null; bottom: number | null; songs: boolean } | null>(null);
  const shownAs = $derived(`${k?.track}:${k?.sections_gen}`);
  $effect(() => {
    void shownAs;
    menu = null;
  });

  function open(el: HTMLElement, i: number) {
    const r = el.getBoundingClientRect(), w = Math.min(320, innerWidth - 16), low = r.top > innerHeight / 2;
    menu = {
      i,
      left: Math.max(8, Math.min(r.left, innerWidth - w - 8)),
      top: low ? null : r.bottom + 8,
      bottom: low ? innerHeight - r.top + 8 : null,
      songs: SONG.includes(pads?.[i]?.name ?? ''),
    };
  }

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
    menu = null;
  }
  const rename = (i: number, name: string) => edit((l) => (l[i].label = l[i].label === name ? '' : name));
  const merge = (i: number) => edit((l) => l.splice(i, 1));
  function split() {
    const bar = Math.round(barNow(d));
    if (!t || bar <= 1 || bar > Math.floor(t.barsIn) || pads?.some((p) => p.bar === bar)) return void (menu = null);
    edit((l) => {
      const at = l.findIndex((x) => x.bar > bar);
      l.splice(at < 0 ? l.length : at, 0, { bar, label: '' });
    });
  }
  function reset() {
    if (k) send({ type: 'sections', deck: d, track: k.track });
    saving();
    menu = null;
  }

  function chip(cv: HTMLCanvasElement, bar: number) {
    $effect(() => {
      const tr = decks[d];
      void tr?.gen, tr?.barKey, ui.wave;
      if (tr?.gridOk) drawChip(cv, tr, ui.wave, secOf(tr, barBeat(tr, bar)), secOf(tr, barBeat(tr, bar + 8)));
    });
  }
</script>

<svelte:window
  onpointerdown={(e) => menu && !(e.target as Element).closest('.cmenu') && (menu = null)}
  onkeydown={(e) => e.key === 'Escape' && (menu = null)}
  onblur={() => (menu = null)}
/>

<div class="spads">
  {#each slots as x (keyOf(x))}
    {@const p = x.pad}
    <button
      class="pbtn sp"
      class:on={!!p && cur === p.bar}
      class:cue={x.cue}
      aria-label={x.cue ? `hot cue ${x.n}` : `${p?.name || 'section'} at bar ${p?.bar}`}
      onpointerdown={(e) => down(e, x)}
      onpointerup={() => up(x)}
      onpointercancel={() => (clearTimeout(held), (touched = null))}
      oncontextmenu={(e) => {
        e.preventDefault();
        if (p) open(e.currentTarget, x.i);
      }}
    >
      {#if x.n}<b class="pn">{x.n}</b>{/if}
      {#if p}
        <canvas use:chip={p.bar}></canvas><i style:color={p.name ? LABEL_INK[p.name] : null}>{p.name || 'bar'}</i>{p.bar}
      {:else}
        <i>cue</i>{x.n}
      {/if}
    </button>
  {/each}
</div>

{#if menu && pads?.[menu.i]}
  {@const i = menu.i}
  {@const p = pads[i]}
  <div class="cmenu smenu" role="menu" transition:pop style:left="{menu.left}px" style:top={menu.top == null ? null : `${menu.top}px`} style:bottom={menu.bottom == null ? null : `${menu.bottom}px`}>
    <div class="smh">Section at bar {p.bar} · {barsOf(i)} bars</div>
    <div class="snames">
      {#each menu.songs ? SONG : CLUB as name (name)}
        <button class="sname" class:on={p.name === name} style:--lab={LABEL_INK[name]} onclick={() => rename(i, name)}>{name}</button>
      {/each}
      <button class="sname more" onclick={() => menu && (menu.songs = !menu.songs)}>{menu.songs ? 'intro, drop…' : 'verse, chorus…'}</button>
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
