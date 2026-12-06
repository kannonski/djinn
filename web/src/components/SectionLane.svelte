<script lang="ts">
  // A deck's sections along the track, over its overview: a click goes to a
  // section's start at once; right-click or a long press edits them.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { barBeat, barNow, decks, secOf, LABEL_INK } from '../lib/track.svelte';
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
</script>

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
