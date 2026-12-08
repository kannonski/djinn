<script lang="ts">
  // The library's rows: only those in view are drawn, fetched as it scrolls.
  import { DECKS, other } from '../lib/protocol';
  import type { LibRow } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { LIB, keepCrate, leavePlan, libFetch, libQuery, listChange, loadTrack, reference, shown, wordsCrate } from '../lib/library.svelte';
  import { JY, jyShow } from '../lib/journey.svelte';
  import { DRAG, dragArm } from '../lib/drag';
  import { PK, likes, rowsShown } from '../lib/next.svelte';
  import { setDig, ui } from '../lib/ui.svelte';
  import { bpmClass, bpmOff, keyMatch, store, stored, styles } from '../lib/util';
  import Picks from './Picks.svelte';
  import Filters from './Filters.svelte';
  import { openInfo } from '../lib/info.svelte';
  import { dim, fold } from '../lib/motion';
  import Icon from './Icon.svelte';

  let box = $state<HTMLDivElement>();
  let body = $state<HTMLTableSectionElement>();
  let boxH = $state(0), headH = $state(0);
  $effect(() => void (LIB.viewH = boxH - headH));

  const range = $derived.by(() => {
    const w = LIB.win;
    if (!w) return null;
    const [first, n] = shown();
    return { lo: Math.max(0, first - 10), hi: Math.min(w.count, first + n + 10) };
  });
  const ref = $derived(reference());
  // Live, picks as rows: the first two pinned atop the list (sections fall
  // back to them while the other deck plays).
  const pinFrom = $derived(
    PK.from && (ui.picks === 'rows' || (ui.picks === 'sections' && !rowsShown(PK.from))) ? PK.from : null,
  );
  const pins = $derived(pinFrom ? likes[pinFrom].picks.slice(0, 2).map(([id, name, bpm, camelot, , st]): LibRow => [id, null, name, bpm, camelot, '', st, '', '', 0]) : []);
  const refStyles = $derived(new Set(styles(ref ? LIB.deckRows[ref.j]?.[6] : '').map((s) => s.name)));
  const progress = $derived.by(() => {
    const L = S()?.library;
    if (!L) return 'no library: pick a folder in Settings';
    const n = L.total, c = LIB.win?.count ?? n;
    return (
      (L.scanning ? 'scanning · ' : '') +
      (L.analysed < n ? `analysing ${L.analysed}/${n}` : L.styled < n ? `styles ${L.styled}/${n}` :
        L.beats != null && L.beats < n ? `beats ${L.beats}/${n}` : L.sections != null && L.sections < n ? `sections ${L.sections}/${n}` :
        LIB.list != null || LIB.plan || c === n ? `${c} track${c === 1 ? '' : 's'}` : `${c} of ${n}`) +
      (L.missing ? ` · ${L.missing} missing` : '')
    );
  });

  // Rows outside what was fetched: fetch.
  $effect(() => {
    const w = LIB.win, r = range;
    if (w && r && (r.lo < w.from || r.hi > w.from + w.rows.length)) libFetch();
  });
  // Every row as tall as the tallest, so that rows and pixels line up.
  $effect(() => {
    if (LIB.sized || !LIB.win?.rows.length || !body) return;
    void range;
    queueMicrotask(() => {
      const hs = [...body!.querySelectorAll('tr[data-i]')].map((r) => r.getBoundingClientRect().height);
      const h = Math.ceil(Math.max(0, ...hs));
      if (h > 0) {
        LIB.sized = true;
        LIB.H = h;
        document.documentElement.style.setProperty('--rh', h + 'px');
      }
    });
  });
  // Scrolls just enough to show a row.
  $effect(() => {
    const row = LIB.reveal;
    if (row == null || !box) return;
    LIB.reveal = null;
    const top = row * LIB.H, view = LIB.viewH;
    if (top < box.scrollTop) box.scrollTop = top;
    else if (top + LIB.H > box.scrollTop + view) box.scrollTop = top + LIB.H - view;
  });

  const decksOn = (id: number) => DECKS.filter((_, j) => S()?.library?.decks[j] === id);
  function cells(r: LibRow) {
    const [, , , bpm, camelot] = r;
    const off = ref && bpm ? bpmOff(bpm, ref.bpm) : null;
    return { off, bc: bpmClass(off), kc: ref && keyMatch(camelot, ref.camelot) ? 'ok' : '' };
  }
  async function tap(e: MouseEvent, id: number, d?: 'a' | 'b') {
    if (DRAG.dropped) return;
    LIB.cursor = id;
    await loadTrack(id, d);
  }
  function filterStyle(name: string) {
    const f = `"${name}"`;
    LIB.q = LIB.q === f ? '' : f;
    libQuery();
  }
  const GO = { hold: '', lift: ' ↗', peak: ' ▲', ease: ' ↘', switch: ' ⇄' };
  /** A part's search words as said: "dark", "1990s", "126 bpm". */
  const said = (q: string) =>
    q.split(' ').filter(Boolean).map((w) => {
      const [k, v] = w.split(':');
      if (k === 'year') return /^\d{4}-\d{4}$/.test(v) && v.slice(3, 4) === '0' && +v.slice(5) - +v.slice(0, 4) === 9 ? v.slice(0, 4) + 's' : v;
      if (k === 'bpm') return v + ' bpm';
      return v ?? w;
    });
  const SW = 90, SH = 18;
  const spark = $derived.by(() => {
    const e = LIB.plan?.energy.filter((x) => x > 0) ?? [];
    if (e.length < 2) return '';
    return e.map((v, k) => `${(2 + (k * (SW - 4)) / (e.length - 1)).toFixed(1)},${(SH - 2 - ((v - 1) * (SH - 4)) / 9).toFixed(1)}`).join(' ');
  });
  function make() {
    if (JY.on) jyShow(false);
    wordsCrate();
  }

  // Column widths the DJ dragged, on the Mac layout; none: as the rows make them.
  const COLS = 7;
  let widths = $state<number[] | null>(stored('djinn.cols', null, (s) => {
    const w = JSON.parse(s);
    return Array.isArray(w) && w.length === COLS && w.every((x) => typeof x === 'number' && x > 0) ? w : null;
  }));
  // Side: a narrow column with one hidden, as the rows make them.
  const sizable = $derived(ui.wide && ui.layout !== 'side');
  const W = $derived(sizable ? widths : null);
  let head = $state<HTMLTableRowElement>();
  function grab(e: PointerEvent, k: number) {
    e.preventDefault();
    e.stopPropagation();
    const ths = [...head!.querySelectorAll('th')].slice(0, COLS);
    const w = W ? [...W] : ths.map((th) => Math.ceil(th.getBoundingClientRect().width) + 1);
    const x0 = e.clientX, w0 = w[k];
    const grip = e.currentTarget as HTMLElement;
    grip.setPointerCapture(e.pointerId);
    widths = w;
    const move = (m: PointerEvent) => (widths = w.map((v, j) => (j === k ? Math.max(28, Math.round(w0 + m.clientX - x0)) : v)));
    const up = () => {
      grip.removeEventListener('pointermove', move);
      store('djinn.cols', JSON.stringify(widths));
    };
    grip.addEventListener('pointermove', move);
    grip.addEventListener('pointerup', up, { once: true });
    grip.addEventListener('pointercancel', up, { once: true });
  }
  function unsize(e: MouseEvent) {
    e.stopPropagation();
    widths = null;
    store('djinn.cols', 'null');
  }

  function sortBy(s: string) {
    LIB.desc = LIB.sort === s ? !LIB.desc : false;
    LIB.sort = s;
    libQuery();
  }
</script>

{#snippet meta(r: LibRow)}
  {@const c = cells(r)}
  <td class={c.bc}
    >{r[3] == null ? '…' : r[3] === 0 ? '–' : r[3].toFixed(1)}{#if c.bc && c.off != null}<small>{c.off >= 0 ? '+' : ''}{(c.off * 100).toFixed(1)}%</small>{/if}</td
  >
  <td class={c.kc} title={r[5]}>{r[4]}</td>
  <td class="md">{r[7]}{#if r[8]}{r[7] ? ' ' : ''}<em>{r[8]}</em>{/if}</td>
  <td>
    {#each styles(r[6]) as s}
      <span
        class="st s{s.score >= 0.6 ? 3 : s.score >= 0.4 ? 2 : 1}"
        class:ok={refStyles.has(s.name)}
        title="{s.label} {s.score.toFixed(2)}"
        role="button"
        tabindex="-1"
        onclick={(e) => (e.stopPropagation(), filterStyle(s.name))}
        onkeydown={() => {}}>{s.name}</span
      >
    {/each}
  </td>
{/snippet}

<div class="lib-main" in:dim|global>
  <Picks />
  <div class="lib-head">
    <input
      placeholder="Filter: words, a key like 8a, or a style"
      autocomplete="off"
      spellcheck="false"
      bind:value={LIB.q}
      oninput={() => (setDig(true), libQuery())}
      onkeydown={(e) => {
        if (e.key === 'Escape') {
          if (LIB.plan) return leavePlan();
          LIB.q = '';
          libQuery();
        }
      }}
    />
    {#if LIB.q.trim()}<button class="wmake" class:on={!!LIB.plan} aria-label="A crate from these words" title="A crate from these words" onclick={make}>✦</button>{/if}
    <Filters />
    <span class="lib-prog">{progress}</span>
  </div>
  {#if LIB.plan}
    {@const P = LIB.plan}
    <div class="wbar" transition:fold>
      {#each P.parts as p, k}
        {#if k}<span class="wto">→</span>{/if}
        <span class="wpart" title="{p.picks} of {p.pool}">{p.styles.join(' · ') || '♫'}{GO[p.go]}</span>
        {#each said(p.query) as q}<span class="wq" class:loose={p.loose}>{q}</span>{/each}
      {/each}
      {#if P.vocals !== 'any'}<span class="wq">{P.vocals === 'inst' ? 'instrumental' : 'vocal'}</span>{/if}
      {#if P.key === 'mix'}<span class="wq">keys mix</span>{/if}
      {#each P.unread as u}<span class="wun">{u}</span>{/each}
      <span class="tgap"></span>
      {#if spark}<svg class="wspark" viewBox="0 0 {SW} {SH}" width={SW} height={SH} aria-hidden="true"><polyline points={spark} /></svg>{/if}
      <button class="wkeep" onclick={keepCrate}>Keep</button>
      <button class="wx" aria-label="Back to the library" onclick={leavePlan}><Icon name="x" /></button>
    </div>
  {/if}
  <div class="lib-list" bind:this={box} bind:clientHeight={boxH} onscroll={() => (LIB.scrollTop = box!.scrollTop)}>
    <table class:sized={!!W}>
      {#if W}<colgroup>{#each W as w, k (k)}<col style:width="{w}px" />{/each}<col /></colgroup>{/if}
      <thead bind:offsetHeight={headH}>
        <tr bind:this={head}>
          {#each [['i', '#', 'n'], ['name', 'Track', ''], ['bpm', 'BPM', ''], ['key', 'Key', ''], ['', 'Mood', 'md'], ['style', 'Styles', ''], ['', 'Load', '']] as [s, label, cls], k (k)}
            <th class={cls} class:sorted={s && LIB.sort === s} onclick={() => s && sortBy(s)}
              >{label}{#if sizable}<span class="grip" role="button" tabindex="-1" aria-label="Column width" onpointerdown={(e) => grab(e, k)} onclick={(e) => e.stopPropagation()} ondblclick={unsize} onkeydown={() => {}}></span>{/if}</th
            >
          {/each}
          {#if W}<th class="fill"></th>{/if}
        </tr>
        {#if pinFrom}
          {@const to = other(pinFrom)}
          {#each pins as r, j (r[0])}
            <tr class="pin" onclick={() => loadTrack(r[0], to)} onpointerdown={(e) => !(e.target as Element).closest('button, .st') && dragArm(e, r[0], r[2])}>
              <td class="n">{j ? '' : `≈ ${pinFrom.toUpperCase()}`}</td>
              <td class="t">{r[2]}</td>
              {@render meta(r)}
              <td><button class="ibtn" aria-label="About this track" onclick={(e) => (e.stopPropagation(), openInfo(r[0]))}>i</button><button class="ld {to}" onclick={(e) => (e.stopPropagation(), loadTrack(r[0], to))}>{to.toUpperCase()}</button></td>
            </tr>
          {/each}
        {/if}
      </thead>
      <tbody bind:this={body}>
        {#if LIB.win && range}
          {@const w = LIB.win}
          {#if range.lo > 0}<tr class="pad"><td colspan="7" style:height="{range.lo * LIB.H}px"></td></tr>{/if}
          {#each Array.from({ length: range.hi - range.lo }, (_, i) => range.lo + i) as i (i)}
            {@const r = w.rows[i - w.from]}
            {#if r}
              <tr data-i={r[0]} class:cur={r[0] === LIB.cursor} class:off={r[9] === 2} title={r[9] === 2 ? 'Its server is offline' : undefined} onclick={(e) => tap(e, r[0])} onpointerdown={(e) => !(e.target as Element).closest('button, .st') && dragArm(e, r[0], r[2])}>
                <td class="n">{r[1] ?? ''}</td>
                <td class="t">{#each decksOn(r[0]) as d}<span class="tag {d}">{d.toUpperCase()}</span>{/each}{#if r[9]}<span class="cl" class:ok={r[9] === 3} title={r[9] === 3 ? 'Downloaded' : 'On a server'}><Icon name={r[9] === 3 ? 'cloud-check' : 'cloud'} /></span>{/if}{r[2]}</td>
                {@render meta(r)}
                <td>
                  <button class="ibtn" aria-label="About this track" onclick={(e) => (e.stopPropagation(), openInfo(r[0]))}>i</button>
                  <button class="ld a" onclick={(e) => (e.stopPropagation(), tap(e, r[0], 'a'))}>A</button>
                  <button class="ld b" onclick={(e) => (e.stopPropagation(), tap(e, r[0], 'b'))}>B</button>
                  {#if LIB.list != null}<button class="ld rm" title="Take out of this list" onclick={(e) => (e.stopPropagation(), listChange({ op: 'remove', list: LIB.list, track: r[0] }))}>×</button>{/if}
                </td>
              </tr>
            {:else}
              <tr class="ph"><td colspan="7"></td></tr>
            {/if}
          {/each}
          {#if range.hi < w.count}<tr class="pad"><td colspan="7" style:height="{(w.count - range.hi) * LIB.H}px"></td></tr>{/if}
        {/if}
      </tbody>
    </table>
  </div>
</div>
