<script lang="ts">
  // A deck's sections along the track, over its overview: a click goes to a
  // section's start at once; right-click or a long press edits them. Under
  // them, the mix: where the deck playing goes out, where the other comes
  // in; dragged, it snaps to section starts and every 8 bars.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { barBeat, barNow, barOf, beatAt, decks, phraseOf, secOf, LABEL_INK } from '../lib/track.svelte';
  import { planShown, playsBefore, setAt } from '../lib/plan.svelte';
  import { trOf } from '../lib/transitions.svelte';
  import { tick } from '../lib/ui.svelte';
  import { openSecMenu } from '../lib/secmenu.svelte';

  let { d }: { d: DeckId } = $props();
  const k = $derived(S()?.decks[d]);
  const t = $derived(decks[d]);

  const blocks = $derived.by(() => {
    const tr = t, ps = k?.loaded ? tr?.pads : null;
    if (!tr || !ps?.length || !tr.gridOk || !(tr.duration > 0)) return [];
    const at = ps.map((p) => Math.max(0, secOf(tr, barBeat(tr, p.bar))));
    return ps.map((p, i) => ({ ...p, i, l: (at[i] / tr.duration) * 100, w: (((at[i + 1] ?? tr.duration) - at[i]) / tr.duration) * 100 }));
  });
  const now = $derived((void tick.n, blocks.length ? barNow(d) : 0));
  const cur = $derived(blocks.filter((b) => b.bar <= now + 0.001).at(-1)?.bar ?? null);

  function go(bar: number) {
    if (t?.gridOk) send({ type: 'jump', deck: d, at: barBeat(t, bar), now: true });
  }
  let held = 0;
  let touched: number | null = null;
  function down(e: PointerEvent, b: (typeof blocks)[number]) {
    if (e.button > 0) return;
    if (e.pointerType !== 'touch') return go(b.bar);
    touched = b.bar;
    clearTimeout(held);
    const el = e.currentTarget as HTMLElement;
    held = window.setTimeout(() => ((touched = null), openSecMenu(d, b.i, el, b.name)), 500);
  }
  function up(b: (typeof blocks)[number]) {
    clearTimeout(held);
    if (touched === b.bar) go(b.bar);
    touched = null;
  }

  // ── the mix on this track ──
  const xOf = (bar: number) => (t && t.duration > 0 ? (Math.max(0, secOf(t, barBeat(t, bar))) / t.duration) * 100 : 0);
  let dragBar = $state<number | null>(null);
  const band = $derived.by(() => {
    void tick.n;
    const tr = t;
    if (!tr?.gridOk || !k?.loaded || !(tr.duration > 0)) return null;
    const P = planShown();
    if (!P || !(P.inOk || P.peek || P.state !== 'plan')) return null;
    const end = Math.floor(tr.barsIn) + 1;
    const len = Math.max(P.len, 1), overlap = P.kind !== 'cut' && P.kind !== 'echo' && !playsBefore(P.kind);
    // A roll plays on A before its bar; a scratch, B over A's.
    const pre = d === P.out && playsBefore(P.kind) ? P.len : 0;
    const name = P.kind === 'custom' ? (trOf(P.tr)?.name ?? 'custom') : P.kind;
    let from: number, out: boolean, lo: number, hi: number;
    if (d === P.out) {
      out = true;
      from = P.at;
      lo = Math.floor(barNow(d)) + 2;
      hi = end - (overlap ? P.len : 0);
    } else if (d === P.to && !P.peek) {
      out = false;
      from = P.entry;
      lo = 1;
      hi = end - 1;
    } else return null;
    // Moved by the DJ: the deck going out while not running, the one coming in while cued.
    const can = P.state !== 'running' && (out || !k.playing) && lo <= hi;
    const bar = dragBar ?? from;
    return { out, bar, from, len, label: out ? (P.kind === 'cut' ? 'cut' : `${name} ${P.len}`) : 'in', l: xOf(bar - pre), w: Math.max(0.6, pre ? xOf(bar) - xOf(bar - pre) : xOf(Math.min(bar + len, end)) - xOf(bar)), can, lo, hi, armed: P.state !== 'plan' };
  });

  /** Where bars can go: section starts and phrases, in [lo, hi]. */
  function snaps(lo: number, hi: number) {
    const s = new Set<number>((t?.pads ?? []).map((p) => p.bar));
    for (let b = phraseOf(lo); b <= hi; b += 8) s.add(b);
    return [...s].filter((b) => b >= lo && b <= hi).sort((x, y) => x - y);
  }
  let grab: { lo: number; hi: number; el: HTMLElement } | null = null;
  function bandDown(e: PointerEvent) {
    const b = band;
    if (!b?.can || e.button > 0) return;
    e.preventDefault();
    const el = (e.currentTarget as HTMLElement).parentElement!;
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    grab = { lo: b.lo, hi: b.hi, el };
  }
  function bandMove(e: PointerEvent) {
    const g = grab, tr = t;
    if (!g || !tr) return;
    const box = g.el.getBoundingClientRect();
    const beat = beatAt(tr, ((e.clientX - box.left) / box.width) * tr.duration);
    if (beat == null) return;
    const want = barOf(tr, beat), list = snaps(g.lo, g.hi);
    if (list.length) dragBar = list.reduce((a, b) => (Math.abs(b - want) < Math.abs(a - want) ? b : a));
  }
  function bandUp() {
    const b = band, bar = dragBar, tr = t;
    grab = null;
    dragBar = null;
    if (!b || bar == null || !tr || bar === b.from) return;
    if (b.out) setAt(bar);
    else send({ type: 'jump', deck: d, at: barBeat(tr, bar) });
  }
</script>

<div class="slw">
  <div class="slane" aria-label="Sections">
    {#each blocks as b (b.bar)}
      <button
        class="slb"
        class:on={cur === b.bar}
        class:past={cur != null && b.bar < cur}
        style:left="{b.l}%"
        style:width="{b.w}%"
        style:--lab={b.name ? LABEL_INK[b.name] : '#ffffff59'}
        title="{b.name || 'bar'} {b.bar}"
        onpointerdown={(e) => down(e, b)}
        onpointerup={() => up(b)}
        onpointercancel={() => (clearTimeout(held), (touched = null))}
        oncontextmenu={(e) => {
          e.preventDefault();
          openSecMenu(d, b.i, e.currentTarget, b.name);
        }}><span>{b.name || b.bar}</span></button
      >
    {/each}
  </div>
  {#if band}
    <div class="sband">
      <div
        class="sbd"
        class:in={!band.out}
        class:armed={band.armed}
        class:can={band.can}
        class:dragging={dragBar != null}
        style:left="{band.l}%"
        style:width="{band.w}%"
        role="slider"
        tabindex="-1"
        aria-label={band.out ? `The mix starts on bar ${band.bar}` : `${d.toUpperCase()} comes in on bar ${band.bar}`}
        aria-valuenow={band.bar}
        onpointerdown={bandDown}
        onpointermove={bandMove}
        onpointerup={bandUp}
        onpointercancel={() => ((grab = null), (dragBar = null))}
      >
        <span>{band.label}{dragBar != null ? ` · bar ${dragBar}` : ''}</span>
      </div>
    </div>
  {/if}
</div>
