<script lang="ts">
  // Plan: the two tracks, their lanes, and the transition to arm.
  import { other } from '../lib/protocol';
  import { S, pos, send } from '../lib/live.svelte';
  import { KINDS, PL, VIEW_BARS, aSections, entryChips, planChanged, planSend, planShown, setAt, setEntry, setKind, setLen } from '../lib/plan.svelte';
  import { nextGo, nextOf, pickList, stepPick } from '../lib/next.svelte';
  import { barBeat, barNow, LABEL_INK, phraseOf, secOf, type Track } from '../lib/track.svelte';
  import { laneBox, lanesImage } from '../lib/lanes';
  import { ctx2d, drawChip } from '../lib/wave';
  import { painter, tick, ui } from '../lib/ui.svelte';
  import { bare, clamp, mmss } from '../lib/util';
  import ViewBar from './ViewBar.svelte';

  const HAND = 'M18 11V6a2 2 0 0 0-4 0M14 10V4a2 2 0 0 0-4 0v2M10 10.5V6a2 2 0 0 0-4 0v8M18 8a2 2 0 1 1 4 0v6a8 8 0 0 1-8 8h-2c-2.8 0-4.5-.86-6-2.34l-3.6-3.6a2 2 0 0 1 2.83-2.82L7 15';

  // Re-read with each state and frame: the plan moves with the decks.
  const P = $derived((void tick.n, S() ? planShown() : null));
  const running = $derived(P?.state === 'running');
  const armed = $derived(P?.state === 'armed');
  const out = $derived(P?.out ?? PL.out);
  const to = $derived(other(out));
  const ko = $derived(S()?.decks[out]);
  const ki = $derived(S()?.decks[to]);

  // The incoming track or the pick, and the picks to step through.
  const inRow = $derived.by(() => {
    if (!S()) return null;
    const list = pickList(out), own = PL.pick == null;
    const c = own ? null : nextOf(out).find((x) => x.id === PL.pick);
    const name = own ? (ki?.loaded ? bare(ki.name) : '') : (c?.name ?? P?.B?.name ?? '…');
    const bpm = own ? (ki?.bpm ? ki.bpm * (1 + ki.pitch) : 0) : (c?.bpm ?? P?.B?.bpm ?? 0);
    const at = list.indexOf(PL.pick);
    const steps = (!P || P.state === 'plan') && !PL.pend && list.length > 1 ? { at: at >= 0 ? at + 1 : '–', n: list.length } : null;
    return { own, name, bpm, camelot: (own ? ki?.camelot : c?.camelot) || '–', steps, dur: own && ki?.loaded ? mmss(ki.duration_secs) : '…' };
  });

  // B's sections to come in on, while long enough to; else its phrase changes.
  const chips = $derived.by(() => {
    if (running || !P?.inOk || !P.B) return { list: [] as { bar: number; name?: string }[], secs: false };
    const B = P.B, last = Math.floor(B.barsIn);
    const secs = B.pads?.filter((s) => s.bar === 1 || s.bar + 16 <= last + 1);
    const list: { bar: number; name?: string }[] = secs ?? entryChips(B).map((bar) => ({ bar }));
    return { list, secs: !!secs };
  });

  // A's sections to go out on, and how long until each.
  const aList = $derived.by(() => {
    if (running || !P || !ko) return [];
    return aSections(P).map((s) => ({ ...s, when: mmss(Math.max(0, (secOf(P.A, barBeat(P.A, s.bar)) - pos(out)) / (1 + ko.pitch))) }));
  });

  // Running: each control the plan moves, a hand where the DJ took it.
  const faders = $derived.by(() => {
    if (!running || !P) return [];
    const s = S()!, p = s.plan!;
    const ctl = (inc: boolean) => (P.kind === 'blend' ? ['gain', 'low'] : P.kind === 'stems' ? ['drums', 'bass', 'other', 'vocals'] : P.kind === 'echo' && !inc ? ['gain', 'echo'] : ['gain']);
    const NAME: Record<string, string> = { other: 'rest', vocals: 'vox' };
    return [out, to].map((d) => {
      const k = s.decks[d];
      const val = (c: string) => (c === 'gain' ? k.gain : c === 'low' ? k.eq[0] : c === 'echo' ? +k.fx.echo.on : k.stem_levels[c as 'drums']);
      return { d, ctls: ctl(d === to).map((c) => ({ c, name: NAME[c] || c, taken: p.taken[d].includes(c), v: clamp(val(c), 0, 1) })) };
    });
  });

  const arm = $derived.by(() => {
    let big = 'ARM', small = '', fill = 0;
    if (P && ko) {
      const left = P.at - barNow(out);
      const secs = (secOf(P.A, barBeat(P.A, P.at)) - pos(out)) / (1 + ko.pitch);
      small = (P.peek ? `loads ${to.toUpperCase()} · ` : '') + `in ${Math.max(0, Math.ceil(left))} bars · ${mmss(Math.max(0, secs))}`;
      big = armed ? `bar ${P.at}` : PL.pend ? `loading ${to.toUpperCase()}` : `ARM · bar ${P.at}`;
      if (running) {
        const len = P.kind === 'cut' ? 1 : P.len, b = S()!.plan!.beat / 4;
        big = `bar ${clamp(Math.floor(b) + 1, 1, len)} / ${len}`;
        small = '';
        fill = clamp(b / len, 0, 1);
      }
    }
    return { big, small, fill };
  });

  function chip(cv: HTMLCanvasElement, a: { t: Track; bar: number }) {
    $effect(() => {
      const { t, bar } = a;
      void t.gen, t.barKey, ui.wave;
      if (t.gridOk) drawChip(cv, t, ui.wave, secOf(t, barBeat(t, bar)), secOf(t, barBeat(t, bar + 8)));
    });
  }

  // ═══ lanes ═══
  let lanes = $state<HTMLCanvasElement>();
  let cache: { key: string; img: HTMLCanvasElement } | null = null;
  $effect(() =>
    painter(() => {
      if (!lanes || ui.view !== 'plan') return;
      const [ctx, w, h] = ctx2d(lanes);
      if (!w || !h) return;
      ctx.clearRect(0, 0, w, h);
      const P = S() ? planShown() : null;
      lanes.classList.toggle('fixed', !P || P.state === 'running');
      const { lh, ya, yb } = laneBox(h);
      if (!P) {
        ctx.fillStyle = '#0b0c0f';
        ctx.beginPath();
        ctx.roundRect(0, ya, w, lh, 6);
        ctx.roundRect(0, yb, w, lh, 6);
        ctx.fill();
        return;
      }
      const key = JSON.stringify([w, h, devicePixelRatio, { ...P, A: P.A.key, B: P.B?.key }, P.A.gen, P.B?.gen, P.A.barKey, P.B?.barKey, ui.wave, ui.wide]);
      if (cache?.key !== key) cache = { key, img: lanesImage(P, w, h, ui.wave, ui.wide) };
      ctx.drawImage(cache.img, 0, 0, w, h);
      const x = ((barNow(P.out) - P.v0) * w) / VIEW_BARS;
      if (x > 0) {
        ctx.fillStyle = '#0e0f128c';
        ctx.fillRect(0, ya, Math.min(x, w), yb + lh - ya);
      }
      if (x >= 0 && x <= w) {
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(x - 1, ya - 2, 2, yb + lh - ya + 4);
        ctx.beginPath();
        ctx.moveTo(x - 5, ya - 4);
        ctx.lineTo(x + 5, ya - 4);
        ctx.lineTo(x, ya + 2);
        ctx.fill();
      }
    }),
  );

  // Dragging the lanes moves the start a phrase at a time; on a Mac, the
  // incoming lane moves B's section.
  function down(e: PointerEvent) {
    const P = S() ? planShown() : null;
    if (!P || P.state === 'running') return;
    const r = lanes!.getBoundingClientRect(), y = e.clientY - r.top;
    const { yb } = laneBox(r.height);
    const what = ui.wide && P.inOk && y >= yb - 4 ? 'entry' : 'at';
    PL.drag = { what, x: e.clientX, from: what === 'entry' ? P.entry : P.at, ppb: r.width / VIEW_BARS, v0: P.v0 };
    lanes!.setPointerCapture(e.pointerId);
  }
  function move(e: PointerEvent) {
    const g = PL.drag, P = planShown();
    if (!g || !P) return;
    const dx = (e.clientX - g.x) / g.ppb;
    if (g.what === 'at') {
      const lo = phraseOf(barNow(PL.out) + 1) + 8;
      const v = clamp(phraseOf(g.from + dx + 4), lo, Math.max(lo, phraseOf(Math.floor(P.A.barsIn))));
      if (v !== P.at) {
        PL.at = v;
        PL.follow = false;
        planChanged();
      }
    } else if (P.B) {
      const v = clamp(phraseOf(g.from - dx + 4), 1, Math.max(1, phraseOf(Math.floor(P.B.barsIn) - 8)));
      if (v !== PL.entry) setEntry(v);
    }
  }
  const up = () => (PL.drag = null);
</script>

{#snippet aPick()}
  {#if P && aList.length}
    {@const A = P.A}
    <div class="pe pa">
      <span class="deck-tag">{out.toUpperCase()}</span>
      <div class="pchips" class:many={aList.length > 5}>
        {#each aList as s (s.bar)}
          <button class="pbtn pc" class:on={s.bar === P.at} aria-pressed={s.bar === P.at} aria-label="{out.toUpperCase()} goes out on {s.name ? s.name + ', ' : ''}bar {s.bar}, in {s.when}" onclick={() => setAt(s.bar)}
            ><canvas use:chip={{ t: A, bar: s.bar }}></canvas><i style:color={s.name ? LABEL_INK[s.name] : null}>{s.name || 'bar'}</i><span>{s.bar}<small>{s.when}</small></span></button
          >
        {/each}
      </div>
    </div>
  {/if}
{/snippet}

<section class="panel plan" style="grid-area:w">
  <ViewBar />
  <div class="plan-tracks">
    {#if S() && ko && ki && inRow}
      <div class="pt">
        <span class="deck-tag">{out.toUpperCase()}</span><span class="pn" class:empty={!ko.loaded}>{ko.loaded ? bare(ko.name) : 'load a track'}</span>
        {#if ko.loaded}<span class="pm"><b>{(void tick.n, mmss(-(ko.duration_secs - pos(out))))}</b>{ko.bpm ? (ko.bpm * (1 + ko.pitch)).toFixed(0) : '–'} · {ko.camelot || '–'}</span>{/if}
      </div>
      {#if !ui.wide}{@render aPick()}{/if}
      <div class="pt" class:peek={!inRow.own}>
        <span class="deck-tag">{to.toUpperCase()}</span><span class="pn" class:empty={!inRow.name}>{inRow.name || 'load a track'}</span>
        {#if inRow.name}<span class="pm">{#if !inRow.steps}<b>{inRow.dur}</b>{/if}{inRow.bpm ? Number(inRow.bpm).toFixed(0) : '–'} · {inRow.camelot}</span>{/if}
        {#if inRow.steps}
          <span class="pstep">{inRow.steps.at}/{inRow.steps.n}</span>
          <button class="pbtn pnx" aria-label="Previous pick" onclick={() => stepPick(-1)}>‹</button>
          <button class="pbtn pnx" aria-label="Next pick" onclick={() => stepPick(1)}>›</button>
        {/if}
      </div>
    {/if}
  </div>
  <canvas id="lanes" bind:this={lanes} onpointerdown={down} onpointermove={move} onpointerup={up} onpointercancel={up}></canvas>
  <div class="plan-bar">
    <div class="pkinds">
      {#each KINDS as k}
        <button class="pbtn pk" class:on={k.id === PL.kind} aria-pressed={k.id === PL.kind} disabled={running} onclick={() => setKind(k.id)}
          ><svg viewBox="0 0 24 24" aria-hidden="true"><path d={k.icon} /></svg>{k.id}</button
        >
      {/each}
    </div>
    <div class="plens">
      {#each KINDS.find((k) => k.id === PL.kind)?.lens ?? [] as v}
        <button class="pbtn pl" class:on={v === PL.len} aria-pressed={v === PL.len} disabled={running} onclick={() => setLen(v)}>{v === 1 ? '1 bar' : v + ' bars'}</button>
      {/each}
    </div>
    <span class="psep"></span>
    {#if ui.wide}{@render aPick()}{/if}
    <div class="pe" hidden={running}>
      <span class="deck-tag">{to.toUpperCase()}</span>
      <div class="pchips" class:many={chips.secs && chips.list.length > 5}>
        {#if P?.B}
          {@const B = P.B}
          {#each chips.list as s (s.bar)}
            <button class="pbtn pc" class:on={s.bar === PL.entry} aria-pressed={s.bar === PL.entry} aria-label="{to.toUpperCase()} comes in on {s.name ? s.name + ', ' : ''}bar {s.bar}" onclick={() => setEntry(s.bar)}
              ><canvas use:chip={{ t: B, bar: s.bar }}></canvas>{#if chips.secs}<i style:color={s.name ? LABEL_INK[s.name] : null}>{s.name || 'bar'}</i>{/if}{s.bar}</button
            >
          {/each}
        {/if}
      </div>
    </div>
    <div class="pfaders" hidden={!running}>
      {#each faders as g}
        <div class="pfg">
          <span class="deck-tag">{g.d.toUpperCase()}</span>
          {#each g.ctls as c}
            <div class="pf" class:taken={c.taken}>
              {#if c.taken}<svg viewBox="0 0 24 24" aria-hidden="true"><path d={HAND} /></svg>{:else}<s></s>{/if}<i><b style:height="{Math.round(c.v * 100)}%"></b></i>{c.name}
            </div>
          {/each}
        </div>
      {/each}
    </div>
    <div class="pgo">
      <button
        class="parm"
        class:armed
        class:running
        disabled={(!P?.inOk || !!PL.pend) && !armed && !running}
        onclick={() => {
          const p = planShown();
          if (p && p.state === 'plan' && !PL.pend) p.peek ? nextGo(true) : planSend(p.at);
        }}><span class="fill" style:width="{arm.fill * 100}%"></span><b>{arm.big}</b><span>{arm.small}</span></button
      >
      <button class="pbtn pnow" disabled={running || !P?.inOk || P?.peek || !!PL.pend} onclick={() => planSend(null)}
        ><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 5l9 7-9 7zM18 5v14" /></svg>now</button
      >
      <button class="pbtn px" aria-label="Cancel the plan" disabled={!S()?.plan} onclick={() => send({ type: 'plan_cancel' })}
        ><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18" /></svg></button
      >
    </div>
  </div>
</section>
