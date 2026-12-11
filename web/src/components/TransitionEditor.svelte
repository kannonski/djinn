<script lang="ts">
  // Settings → Transitions: the four built in, to look at and copy, and the
  // DJ's own as lanes: each control of each deck ramps once, its ends
  // dragged along the bars and up or down; an effect over a stretch.
  import { FX_BEATLESS, FX_GROUPS, type FxKind } from '../lib/protocol';
  import { BARS, BUILT_IN, EQ_LANES, FX_STEPS, STEM_LANES, TR, beatsName, copyOf, download, saveSoon, stretch, upload, type Effect, type Lane, type Ramp, type Tr } from '../lib/transitions.svelte';
  import { COL } from '../lib/wave';
  import { pop } from '../lib/motion';

  type Side = 'a' | 'b';
  const BUILT = Object.keys(BUILT_IN) as (keyof typeof BUILT_IN)[];
  const NAME: Record<Lane, string> = { gain: 'Vol', low: 'Low', mid: 'Mid', high: 'High', drums: 'Drums', bass: 'Bass', vocals: 'Vox', other: 'Rest' };
  const INK: Record<Lane, string> = { gain: '#ececf0', low: COL.low, mid: COL.mid, high: COL.high, drums: COL.drums, bass: COL.bass, vocals: COL.vocals, other: COL.other };
  const DECK: Record<Side, string> = { a: '#ffb020', b: '#4f8cff' };

  let sel = $state<string>('blend');
  const own = $derived(TR.list.find((x) => x.id === sel) ?? null);
  const shared = $derived(TR.shared.find((x) => x.id === sel) ?? null);
  const t = $derived<Tr>(own ?? shared ?? BUILT_IN[sel as keyof typeof BUILT_IN] ?? BUILT_IN.blend);
  const lanes = $derived(t.stems ? STEM_LANES : EQ_LANES);
  let sure = $state(false);
  let menu = $state<{ side: Side; x: number; y: number } | null>(null);

  // Geometry: a label column, then the bars; per lane an A row over a B row.
  let w = $state(520);
  const X0 = 52, RH = 20, GAP = 2, LG = 9, TOP = 16;
  const x1 = $derived(Math.max(X0 + 100, w - 8));
  const X = (bar: number) => X0 + (bar / t.bars) * (x1 - X0);
  const rowY = (i: number, s: Side) => TOP + i * (2 * RH + GAP + LG) + (s === 'b' ? RH + GAP : 0);
  const Y = (y: number, v: number) => y + RH - 1 - v * (RH - 2);
  const height = $derived(rowY(lanes.length, 'a') + 2 * RH + GAP + 4);
  const step = $derived(t.bars <= 4 ? 0.25 : 1);
  const tick = $derived(t.bars <= 8 ? 1 : t.bars <= 32 ? 4 : 8);
  const ticks = $derived(Array.from({ length: Math.floor(t.bars / tick) + 1 }, (_, i) => i * tick));

  const ease = (x: number) => x * x * (3 - 2 * x);
  /** A swap lasts a beat. */
  const endOf = (r: Ramp) => (r[1] > r[0] ? r[1] : Math.min(t.bars, r[0] + 0.25));
  function curve(r: Ramp, y: number) {
    const e = endOf(r), pts = [`${X0},${Y(y, r[2])}`, `${X(r[0])},${Y(y, r[2])}`];
    for (let k = 1; k <= 12; k++) pts.push(`${X(r[0] + ((e - r[0]) * k) / 12)},${Y(y, r[2] + (r[3] - r[2]) * ease(k / 12))}`);
    pts.push(`${x1},${Y(y, r[3])}`);
    return pts;
  }
  const area = (r: Ramp, y: number) => `M${curve(r, y).join('L')}L${x1},${y + RH}L${X0},${y + RH}Z`;
  const line = (r: Ramp, y: number) => `M${curve(r, y).join('L')}`;

  // A drag: which end (or both), locked to one axis once it moves.
  type Drag = { r: Ramp | Effect; end: 's' | 'e' | 'both'; y: number; px: number; py: number; start: number[]; axis: 'x' | 'y' | null; svg: SVGSVGElement };
  let drag: Drag | null = null;
  const pos = (r: Ramp | Effect) => (Array.isArray(r) ? [r[0], r[1], r[2], r[3]] : [r.s, r.e, r.amount, r.amount]);
  function down(e: PointerEvent, r: Ramp | Effect, end: Drag['end'], y: number) {
    if (!own) return;
    e.preventDefault();
    e.stopPropagation();
    const svg = (e.currentTarget as SVGElement).ownerSVGElement!;
    svg.setPointerCapture(e.pointerId);
    drag = { r, end, y, px: e.clientX, py: e.clientY, start: pos(r), axis: end === 'both' ? 'x' : null, svg };
  }
  function move(e: PointerEvent) {
    const d = drag;
    if (!d) return;
    const dx = e.clientX - d.px, dy = e.clientY - d.py;
    if (!d.axis) {
      if (Math.hypot(dx, dy) < 4) return;
      d.axis = Math.abs(dx) >= Math.abs(dy) ? 'x' : 'y';
    }
    const box = d.svg.getBoundingClientRect();
    const [s0, e0, f0, t0] = d.start;
    let s = s0, en = e0, from = f0, to = t0;
    if (d.axis === 'x') {
      const bar = Math.round((((e.clientX - box.left - X0) / (x1 - X0)) * t.bars) / step) * step;
      if (d.end === 's') s = Math.max(0, Math.min(bar, e0));
      else if (d.end === 'e') en = Math.min(t.bars, Math.max(bar, s0));
      else {
        const by = Math.round(((dx / (x1 - X0)) * t.bars) / step) * step;
        const k = Math.max(-s0, Math.min(t.bars - e0, by));
        (s = s0 + k), (en = e0 + k);
      }
    } else {
      const v = Math.round(Math.max(0, Math.min(1, (d.y + RH - 1 - (e.clientY - box.top)) / (RH - 2))) * 20) / 20;
      if (d.end === 's') from = v;
      else to = v;
    }
    if (Array.isArray(d.r)) (d.r[0] = s), (d.r[1] = en), (d.r[2] = from), (d.r[3] = to);
    else (d.r.s = s), (d.r.e = en), (d.r.amount = d.end === 's' ? from : to);
  }
  function up() {
    if (drag) saveSoon();
    drag = null;
  }

  function create() {
    const c = copyOf(BUILT_IN.blend, 'My transition');
    stretch(c, 16);
    TR.list.push(c);
    sel = c.id;
    saveSoon();
  }
  function duplicate() {
    const c = copyOf(t, own ? `${t.name} 2` : `My ${t.name}`);
    TR.list.push(c);
    sel = c.id;
    saveSoon();
  }
  async function pickFile(e: Event) {
    const input = e.currentTarget as HTMLInputElement;
    const f = input.files?.[0];
    input.value = '';
    const c = f ? await upload(f) : null;
    if (c) sel = c.id;
  }
  function remove() {
    if (!own) return;
    if (!sure) return void (sure = true);
    TR.list.splice(TR.list.indexOf(own), 1);
    sel = 'blend';
    sure = false;
    saveSoon();
  }
  function setBars(b: number) {
    if (!own || b === own.bars) return;
    stretch(own, b);
    saveSoon();
  }
  function setEffect(side: Side, kind: FxKind | null) {
    if (!own) return;
    const x = own.fx[side];
    if (!kind) own.fx[side] = null;
    else if (x) x.kind = kind;
    else own.fx[side] = side === 'a' ? { kind, s: own.bars * 0.75, e: own.bars, amount: 0.5 } : { kind, s: 0, e: own.bars * 0.25, amount: 0.5 };
    menu = null;
    saveSoon();
  }
  /** The effect's beats; null: the deck's own. */
  function setBeats(side: Side, b: number | null) {
    const x = own?.fx[side];
    if (!x) return;
    if (b == null) delete x.beats;
    else x.beats = b;
    saveSoon();
  }
  function openMenu(e: MouseEvent, side: Side) {
    if (!own) return;
    const r = (e.currentTarget as Element).getBoundingClientRect(), box = (e.currentTarget as Element).closest('.tred')!.getBoundingClientRect();
    menu = { side, x: Math.min(r.left - box.left, box.width - 250), y: r.bottom - box.top + 4 };
  }
  $effect(() => {
    void sel;
    sure = false;
    menu = null;
  });
</script>

<svelte:window onpointerdown={(e) => menu && !(e.target as Element).closest('.trmenu, .trfx') && (menu = null)} />

<div class="tred">
  <div class="spc">
    {#each BUILT as k (k)}
      <button class="sty trb" class:on={sel === k} onclick={() => (sel = k)}>{k}</button>
    {/each}
    {#each TR.shared as x (x.id)}
      <button class="sty trb" class:on={sel === x.id} onclick={() => (sel = x.id)}>{x.name}</button>
    {/each}
    {#each TR.list as x (x.id)}
      <button class="sty" class:on={sel === x.id} onclick={() => (sel = x.id)}>{x.name || 'untitled'}</button>
    {/each}
    <button class="sty tradd" aria-label="New transition" onclick={create}>+</button>
    <label class="sty tradd" title="Open a transition file">Open<input type="file" accept=".json,application/json" hidden onchange={pickFile} /></label>
  </div>

  <div class="trhead">
    {#if own}
      <input class="trname" aria-label="Name" maxlength="24" bind:value={own.name} oninput={saveSoon} />
    {:else}
      <b class="trname">{t.name}<small>{shared ? 'shared' : 'built in'}</small></b>
    {/if}
    <button class="sty" onclick={duplicate}>Duplicate</button>
    {#if own}<button class="sty" title="Save as a file for transitions/ in the repo" onclick={() => download(own)}>Save file</button>{/if}
    {#if own}<button class="sty trdel" class:on={sure} onclick={remove}>{sure ? 'Delete it?' : 'Delete'}</button>{/if}
  </div>

  <div class="trrow">
    <span class="cl">Bars</span>
    <div class="spc">
      {#each BARS as b (b)}
        <button class="sty" class:on={t.bars === b} disabled={!own && t.bars !== b} onclick={() => setBars(b)}>{b}</button>
      {/each}
    </div>
    <span class="cl">Sound</span>
    <div class="spc">
      {#each [false, true] as st}
        <button class="sty" class:on={t.stems === st} disabled={!own && t.stems !== st} onclick={() => own && own.stems !== st && ((own.stems = st), saveSoon())}>{st ? 'Stems' : 'EQ'}</button>
      {/each}
    </div>
  </div>

  <div class="trlanes" bind:clientWidth={w}>
    <svg width={w} {height} class:edit={!!own} onpointermove={move} onpointerup={up} onpointercancel={up} role="presentation">
      {#each ticks as b (b)}
        <line class="trtick" x1={X(b)} x2={X(b)} y1={TOP - 3} y2={height - 4} />
        {#if b < t.bars}<text class="trbar" x={X(b) + 3} y={TOP - 6}>{b + 1}</text>{/if}
      {/each}
      {#each lanes as l, i (l)}
        <text class="trlab" x="0" y={rowY(i, 'a') + RH + 4} fill={INK[l]}>{NAME[l]}</text>
        {#each ['a', 'b'] as const as s (s)}
          {@const y = rowY(i, s)}
          {@const r = t[s][l] ?? [0, 0, 1, 1]}
          <text class="trdk" x="38" y={y + RH - 6}>{s.toUpperCase()}</text>
          <rect class="trwell" x={X0} {y} width={x1 - X0} height={RH} rx="3" />
          <path d={area(r, y)} fill={DECK[s]} fill-opacity=".38" />
          <path d={line(r, y)} stroke={DECK[s]} class="trline" />
          {#if own}
            <path d={line(r, y)} class="trgrab" role="presentation" onpointerdown={(e) => down(e, r, 'both', y)} />
            {#each ['s', 'e'] as const as end (end)}
              {@const cx = X(end === 's' ? r[0] : endOf(r))}
              {@const cy = Y(y, end === 's' ? r[2] : r[3])}
              <circle class="trh" {cx} {cy} r="4.5" stroke={DECK[s]} />
              <circle class="trhit" {cx} {cy} r="11" role="presentation" onpointerdown={(e) => down(e, r, end, y)} />
            {/each}
          {/if}
        {/each}
      {/each}
      {#each ['a', 'b'] as const as s (s)}
        {@const y = rowY(lanes.length, s)}
        {@const x = t.fx[s]}
        {#if s === 'a'}<text class="trlab" x="0" y={y + RH + 4}>FX</text>{/if}
        <text class="trdk" x="38" y={y + RH - 6}>{s.toUpperCase()}</text>
        <rect class="trwell" x={X0} {y} width={x1 - X0} height={RH} rx="3" />
        {#if x}
          {@const top = Y(y, x.amount)}
          <rect x={X(x.s)} y={top} width={Math.max(2, X(x.e) - X(x.s))} height={y + RH - top} rx="2" fill={DECK[s]} fill-opacity=".38" stroke={DECK[s]} />
          {#if own}
            <rect class="trgrab" x={X(x.s)} {y} width={Math.max(2, X(x.e) - X(x.s))} height={RH} role="presentation" onpointerdown={(e) => down(e, x, 'both', y)} />
            {#each ['s', 'e'] as const as end (end)}
              {@const cx = X(end === 's' ? x.s : x.e)}
              <circle class="trh" {cx} cy={top} r="4.5" stroke={DECK[s]} />
              <circle class="trhit" {cx} cy={top} r="11" role="presentation" onpointerdown={(e) => down(e, x, end, y)} />
            {/each}
          {/if}
        {/if}
      {/each}
    </svg>
    {#each ['a', 'b'] as const as s (s)}
      {@const x = t.fx[s]}
      {@const y = rowY(lanes.length, s)}
      <button
        class="trfx"
        class:set={!!x}
        disabled={!own}
        style:top="{y + 1}px"
        style:left="{x ? (X(x.e) + 106 <= x1 ? X(x.e) + 6 : X(x.s) - 106 >= X0 ? X(x.s) - 100 : X(x.s) + 4) : X0 + 6}px"
        onclick={(e) => openMenu(e, s)}>{x ? `${x.kind}${x.beats ? ' ' + beatsName(x.beats) : ''} ${Math.round(x.amount * 100)}%` : own ? '+ effect' : ''}</button
      >
    {/each}
  </div>

  {#if menu}
    {@const m = menu}
    {@const cur = own?.fx[m.side]}
    <div class="trmenu" transition:pop style:left="{m.x}px" style:top="{m.y}px">
      {#each FX_GROUPS as [g, ks] (g)}
        <div class="spc">
          {#each ks as k (k)}<button class="sty" class:on={own?.fx[m.side]?.kind === k} onclick={() => setEffect(m.side, k)}>{k}</button>{/each}
        </div>
      {/each}
      {#if cur && !FX_BEATLESS.includes(cur.kind)}
        <div class="spc" role="group" aria-label="Beats">
          <button class="sty" class:on={!cur.beats} onclick={() => setBeats(m.side, null)}>deck's</button>
          {#each FX_STEPS as b (b)}<button class="sty" class:on={cur.beats === b} onclick={() => setBeats(m.side, b)}>{beatsName(b)}</button>{/each}
        </div>
      {/if}
      {#if cur}<button class="sty trdel" onclick={() => setEffect(m.side, null)}>No effect</button>{/if}
    </div>
  {/if}
</div>
