<script lang="ts">
  // What comes next, under each deck in Plan and above the library in Live
  // (sections). Under the deck going out, while the other is free: each
  // pick's sections, a tap picks track B and B's section, and the dock loads
  // it or opens Plan. Else compact chips that load a track onto the other deck.
  import type { DeckId } from '../lib/protocol';
  import { DECKS, other } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { JY } from '../lib/journey.svelte';
  import { loadTrack } from '../lib/library.svelte';
  import { likes, nextGo, nextOf, choose, rowsShown } from '../lib/next.svelte';
  import { PL, planShown } from '../lib/plan.svelte';
  import { LABEL_INK, peeks } from '../lib/track.svelte';
  import { setView, ui } from '../lib/ui.svelte';
  import { bare, bpmClass, bpmOff, clamp, keyMatch, shortName } from '../lib/util';

  let { d, max = 5 }: { d: DeckId; max?: number } = $props();
  const o = $derived(other(d));
  const k = $derived(S()?.decks[d]);
  const rows = $derived(rowsShown(d));
  const tempo = $derived(k?.loaded && k.bpm ? k.bpm * (1 + k.pitch) : 0);
  let w = $state(340);

  const P = $derived(rows ? planShown() : null);
  const onO = $derived(S()?.library?.decks[DECKS.indexOf(o)]);
  const chosen = $derived(PL.chosen ? (PL.pick ?? onO) : null);

  const blocks = (id: number) => {
    const t = peeks.get(id)?.track, secs = t?.pads, last = t ? Math.floor(t.barsIn) : 0;
    if (!secs || last <= 0) return null;
    return secs.map((sc, i) => {
      const end = i + 1 < secs.length ? secs[i + 1].bar : last + 1;
      const left = (sc.bar - 1) / last, width = Math.max(0, end - sc.bar) / last, px = width * w;
      return { ...sc, left, width, ink: sc.name ? LABEL_INK[sc.name] : '', text: sc.name && px >= 62 ? `${sc.name} ${sc.bar}` : px >= 28 ? String(sc.bar) : '' };
    });
  };

  // The dock: the pick and where it comes in; when and how belong to Plan.
  const armed = $derived(S()?.plan?.state === 'armed' && S()?.plan?.to === o);
  const dock = $derived.by(() => {
    if (!rows || !P || (!PL.chosen && !armed)) return null;
    const list = nextOf(d), s = S()!;
    const name = PL.pick != null ? (list.find((c) => c.id === PL.pick)?.name ?? peeks.get(PL.pick)?.track.name ?? '…') : s.decks[o].loaded ? bare(s.decks[o].name) : '';
    if (!name) return null;
    const sec = P.inOk ? P.B?.pads?.find((x) => x.bar === P.entry) : null;
    return { name, sec, how: P.kind === 'cut' ? 'cut' : `${P.kind} ${P.len}` };
  });

  // Compact: the tracks that sound like it, or the journey's next ones.
  const chips = $derived.by(() => {
    if (rows) return [];
    if (JY.on) {
      const L = S()?.library, id = L?.decks[DECKS.indexOf(d)];
      const at = id == null ? -1 : JY.trail.indexOf(id);
      return (at >= 0 ? JY.trail.slice(at + 1, at + 6) : []).map((pid, n) => {
        const r = JY.rows[pid], bpm = r?.[2] ?? null, off = bpm && tempo ? Math.abs(bpmOff(bpm, tempo)) : null;
        return { id: pid, name: JY.names[pid] || '…', bpm, camelot: r?.[3] ?? '', cls: !n && off != null ? (off <= 0.03 ? 'ok' : 'near') : '', then: n > 0, on: DECKS.filter((_, m) => L?.decks[m] === pid), bars: 0 };
      });
    }
    return likes[d].picks.slice(0, 5).map(([id, name, bpm, camelot, s]) => ({
      id, name: shortName(name), bpm, camelot, cls: Math.abs(bpmOff(bpm, tempo)) <= 0.03 ? 'ok' : 'near', then: false, on: [] as DeckId[], bars: clamp(Math.floor(s * 10) - 1, 1, 5),
    }));
  });
</script>

<div class="next" class:rows>
  {#if rows && P}
    {#each nextOf(d, max) as c (c.id)}
      {@const bs = blocks(c.id)}
      {@const x = peeks.get(c.id)}
      {@const mine = chosen === c.id}
      <div class="nxr" class:on={mine}>
        <button class="nxh" onclick={() => choose(d, c.id, 1)}>
          <span class="nn">{c.name}</span>
          <span class="nb {bpmClass(c.bpm && tempo ? bpmOff(c.bpm, tempo) : null)}">{c.bpm ? Number(c.bpm).toFixed(1) : '…'}</span>
          <span class="nk" class:ok={keyMatch(c.camelot, k?.camelot)}>{c.camelot || '–'}</span>
        </button>
        <div class="nxs" bind:clientWidth={w}>
          {#if bs}
            {#each bs as b (b.bar)}
              <button
                class="sb"
                class:on={mine && P.entry === b.bar}
                aria-label="{b.name || 'section'} at bar {b.bar}"
                style="left:{(b.left * 100).toFixed(2)}%;width:calc({(b.width * 100).toFixed(2)}% - 2px){b.ink ? `;color:${b.ink};background:${b.ink}2b` : ''}"
                onclick={() => choose(d, c.id, b.bar)}>{b.text}</button
              >
            {/each}
          {:else}
            <button class="sb wide" class:on={mine} aria-label="from the start" onclick={() => choose(d, c.id, 1)}>{x?.busy || !x || x.failed < 0 ? '' : '1'}</button>
          {/if}
        </div>
      </div>
    {/each}
    {#if dock}
      <div class="nxd" class:armed>
        <span class="deck-tag">{o.toUpperCase()}</span>
        <div class="nxdt">
          <b>{dock.name}</b>
          <span
            ><i style:color={dock.sec?.name ? LABEL_INK[dock.sec.name] : null}>{dock.sec ? dock.sec.name || 'bar' : 'bar'}</i> <b>{P.entry}</b>{armed ? ` · ${d.toUpperCase()} ${P.at} · ${dock.how}` : ''}</span
          >
        </div>
        {#if armed}
          <button class="pbtn nxx" aria-label="Cancel the plan" onclick={() => send({ type: 'plan_cancel' })}
            ><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18" /></svg></button
          ><span class="nxarm on">ARMED</span>
        {:else}
          {#if PL.pick != null}
            <button class="pbtn nxld" disabled={!!PL.pend} onclick={() => nextGo(false)}>{PL.pend ? '…' : 'load'}</button>
          {/if}
          {#if ui.view !== 'plan'}
            <button class="pbtn nxld nxpl" onclick={() => setView('plan')}>Plan</button>
          {/if}
        {/if}
      </div>
    {/if}
  {:else if chips.length}
    <span class="nl" class:w={JY.on}>{JY.on ? 'next' : '≈'}</span>
    {#each chips as c (c.id)}
      <button class="nx" class:then={c.then} title="{c.name} → deck {o.toUpperCase()}" onclick={() => loadTrack(c.id, o)}>
        <span class="nn">{#each c.on as x}<span class="tag {x}">{x.toUpperCase()}</span>{/each}{c.name}</span>
        <span class="nm">
          {#if c.bpm}<span class={c.cls}>{Number(c.bpm).toFixed(1)}</span>{/if}
          <span class:ok={!JY.on}>{c.camelot}</span>
          {#if !JY.on}<span class="lk">{#each [1, 2, 3, 4, 5] as n}<i class:on={n <= c.bars}></i>{/each}</span>{/if}
        </span>
      </button>
    {/each}
  {/if}
</div>
