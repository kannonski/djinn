<script lang="ts">
  // Now: the track playing, big, with its sections and how long it has left;
  // what comes next on the other deck; and the mix into it: where A goes
  // out and B comes in (their sections), how, and MIX (NOW: the next bar).
  import { DECKS, other } from '../lib/protocol';
  import { S, pos, send } from '../lib/live.svelte';
  import { KINDS, PL, endsOnBar, latestAt, planSend, planShown, playsBefore, setAt, setKind, setLen } from '../lib/plan.svelte';
  import Techniques from './Techniques.svelte';
  import { TR, lensOf, trOf } from '../lib/transitions.svelte';
  import { choose, nextGo } from '../lib/next.svelte';
  import { barBeat, barNow, decks, LABEL_INK, peeks, secOf } from '../lib/track.svelte';
  import { tick } from '../lib/ui.svelte';
  import { bpmClass, bpmOff, clamp, keyColor, keyMatch, mmss } from '../lib/util';
  import { PH, deckName, spent, split } from '../lib/conduct.svelte';
  import Icon from './Icon.svelte';
  import Ride from './Ride.svelte';
  import Levels from './Levels.svelte';

  // Re-read each frame while a deck moves.
  const P = $derived((void tick.n, S() ? planShown() : null));
  const out = $derived(P?.out ?? PL.out);
  const to = $derived(other(out));
  const ko = $derived(S()?.decks[out]);
  const kn = $derived(S()?.decks[to]);
  const running = $derived(P?.state === 'running');
  const armed = $derived(P?.state === 'armed');
  const tempo = $derived(ko?.loaded && ko.bpm ? ko.bpm * (1 + ko.pitch) : 0);

  const now = $derived.by(() => {
    void tick.n;
    if (!ko?.loaded) return null;
    const t = decks[out], p = pos(out), dur = ko.duration_secs || 1, rate = 1 + ko.pitch;
    const [artist, title] = deckName(out);
    const bar = t?.gridOk ? Math.floor(barNow(out)) : 0;
    const pads = t?.gridOk ? (t.pads ?? []) : [];
    const at = (k: number) => (k < pads.length ? clamp(secOf(t!, barBeat(t!, pads[k].bar)) / dur, 0, 1) : 1);
    const blocks = pads.map((x, k) => ({ l: at(k), w: Math.max(0, at(k + 1) - at(k)), name: x.name, ink: x.name ? LABEL_INK[x.name] : '' }));
    const sec = pads.filter((x) => x.bar <= bar).at(-1)?.name ?? '';
    return { artist, title, at: clamp(p / dur, 0, 1), played: mmss(p), left: mmss(-Math.max(0, dur - p) / rate), bar, sec, blocks };
  });

  // The next track: on the other deck, on its way, or a pick the desk chose.
  const next = $derived.by(() => {
    if (!kn) return null;
    if (kn.fetch && !kn.fetch.failed) return { wait: `fetching ${kn.fetch.total ? Math.round((100 * kn.fetch.got) / kn.fetch.total) + '%' : '…'}` };
    if (PL.pend) return { wait: `loading ${to.toUpperCase()}` };
    const pick = P?.peek && PL.pick != null ? peeks.get(PL.pick)?.track : null;
    if ((!kn.loaded || spent(to)) && !pick) return null;
    const [artist, title] = pick ? split(pick.name) : deckName(to);
    const bpm = pick ? pick.bpm : kn.bpm, cam = pick ? pick.camelot : kn.camelot;
    const off = bpm && tempo ? bpmOff(bpm, tempo) : null;
    const sec = P?.inOk ? P.B?.pads?.find((x) => x.bar === P.entry) : null;
    return { artist, title, bpm, cam, off, keyOk: keyMatch(cam, ko?.camelot), entry: P?.inOk ? `${sec?.name || 'bar'} ${P.entry}` : '', ready: !!P?.inOk || !!P?.peek };
  });

  const last = $derived(spent(to) ? deckName(to)[1] : '');

  // Where A can go out: its sections still ahead, and as late as the mix fits.
  type Spot = { bar: number; name: string };
  const outs = $derived.by((): Spot[] => {
    if (!P || running) return [];
    const A = P.A, min = Math.floor(barNow(out)) + 2, end = Math.floor(A.barsIn);
    const list: Spot[] = (A.pads ?? []).filter((x) => x.bar >= min && x.bar <= end).map((x) => ({ bar: x.bar, name: x.name || 'bar' }));
    const late = latestAt(A, out, endsOnBar(P.kind) ? 0 : P.len);
    for (const [bar, name] of [[late, 'latest'], [P.at, 'bar']] as const) if (!list.some((x) => x.bar === bar)) list.push({ bar, name });
    return list.sort((a, b) => a.bar - b.bar);
  });
  // Where B can come in: its sections, else every 16 bars.
  const ins = $derived.by((): Spot[] => {
    const B = P?.B;
    if (!B?.gridOk || running) return [];
    const end = Math.floor(B.barsIn);
    const pads = B.pads?.length ? B.pads : Array.from({ length: Math.min(8, Math.ceil(end / 16)) }, (_, k) => ({ bar: 1 + 16 * k, name: '' }));
    return pads.filter((x) => x.bar <= end).map((x) => ({ bar: x.bar, name: x.name || 'bar' }));
  });
  const inId = $derived(PL.pick ?? S()?.library?.decks[DECKS.indexOf(to)] ?? null);
  const comeIn = (bar: number) => inId != null && choose(out, inId, bar);
  const lens = $derived(PL.kind === 'custom' ? lensOf(trOf(PL.tr) ?? { bars: PL.len }) : (KINDS.find((k) => k.id === PL.kind)?.lens ?? []));
  const how = $derived(PL.kind === 'cut' ? 'cut' : `${PL.kind === 'custom' ? (trOf(PL.tr)?.name ?? 'custom') : PL.kind} · ${PL.len} bar${PL.len === 1 ? '' : 's'}`);

  const go = $derived.by(() => {
    void tick.n;
    if (!P || !ko) return null;
    if (running) {
      const len = endsOnBar(P.kind) ? 1 : P.len, b = S()!.plan!.beat / 4;
      return { big: `bar ${clamp(Math.floor(b) + 1, 1, len)} of ${len}`, small: how, fill: clamp(b / len, 0, 1) };
    }
    const bars = Math.max(0, Math.ceil(P.at - barNow(out)));
    const secs = Math.max(0, (secOf(P.A, barBeat(P.A, P.at)) - pos(out)) / (1 + ko.pitch));
    const name = P.A.pads?.find((x) => x.bar === P.at)?.name;
    const pre = playsBefore(P.kind) ? P.len * 4 : 0, beat = S()!.plan?.beat ?? -Infinity;
    // A roll: A rolling into the bar B drops on; a scratch: B scratched over it.
    if (armed && pre && beat >= -pre) return { big: `${P.kind === 'roll' ? 'rolling' : 'scratching'} · ${to.toUpperCase()} on ${name || 'bar'} ${P.at}`, small: `${Math.ceil(-beat)} beats`, fill: clamp(1 + beat / pre, 0, 1) };
    return { big: `${armed ? 'mixing at' : 'mix at'} ${name || 'bar'} ${P.at}`, small: `in ${bars} bars · ${mmss(secs)}`, fill: 0 };
  });

  function mix() {
    const p = planShown();
    if (p && p.state === 'plan' && !PL.pend) p.peek ? nextGo(true) : planSend(p.at);
  }
  const toggle = () => ko?.loaded && send({ type: ko.playing ? 'pause' : 'play', deck: out });
  // The next section or 16 bars, a bar ahead at least and before an armed mix's bar.
  const skip = $derived.by(() => {
    void tick.n;
    const t = decks[out];
    if (!ko?.loaded || !t?.gridOk || running) return null;
    const bar = Math.floor(barNow(out)), pads = t.pads ?? [];
    const end = armed && P ? P.at - (playsBefore(P.kind) ? P.len : 0) - 1 : Math.floor(t.barsIn) - 1;
    const pad = pads.find((x) => x.bar > bar + 1);
    const at = Math.min(pad?.bar ?? Infinity, 1 + 16 * (Math.floor(bar / 16) + 1));
    if (!(at <= end)) return null;
    return { bar: at, name: pads.find((x) => x.bar === at)?.name || 'bar' };
  });
  const skipTo = () => skip && decks[out] && send({ type: 'jump', deck: out, at: barBeat(decks[out]!, skip.bar) });
  // A blend, stems or custom mix can be ridden by hand.
  const rideKind = $derived.by(() => {
    const k = S()?.plan?.kind ?? P?.kind;
    return k === 'blend' || k === 'stems' || k === 'custom' ? k : null;
  });
</script>

<section class="pn-now">
  {#if now}
    <div class="pn-head">
      <span class="deck-tag">{out.toUpperCase()}</span>
      <span class="pn-sec">{now.sec || (ko?.playing ? 'playing' : 'ready')}{#if now.bar}<em>bar {now.bar}</em>{/if}</span>
      {#if skip}
        <button class="pn-skip" style:--sec={LABEL_INK[skip.name] ?? null} aria-label="Skip to {skip.name} {skip.bar}" title="Next phrase: on the beat" onclick={skipTo}
          ><Icon name="skip-forward" /><span>{skip.name}<b>{skip.bar}</b></span></button
        >
      {/if}
      <button class="pn-play" class:on={ko?.playing} aria-label={ko?.playing ? 'Pause' : 'Play'} onclick={toggle}><Icon name={ko?.playing ? 'pause' : 'play'} /></button>
    </div>
    <h1 class="pn-title">{now.title}</h1>
    <div class="pn-meta">
      {#if now.artist}<span class="pn-artist">{now.artist}</span>{/if}
      <b>{tempo ? tempo.toFixed(1) : '…'}</b> BPM
      {#if ko?.camelot}<span class="pn-key" style:color={keyColor(ko.camelot)}>{ko.camelot}</span>{/if}
    </div>
    <div class="pn-strip" aria-hidden="true">
      {#each now.blocks as b}<i style="left:{b.l * 100}%;width:calc({b.w * 100}% - 2px){b.ink ? `;background:${b.ink}40;color:${b.ink}` : ''}">{b.w > 0.1 ? b.name : ''}</i>{/each}
      <span class="pn-done" style:width="{now.at * 100}%"></span>
      <span class="pn-head-line" style:left="{now.at * 100}%"></span>
    </div>
    <div class="pn-times"><span>{now.played}</span><span>{now.left}</span></div>
  {:else}
    <div class="pn-empty">
      <Icon name="disc-3" />
      <p>Nothing is playing.</p>
      <button class="pn-cta" onclick={() => (PH.tab = 'lib')}>Pick a track to start</button>
    </div>
  {/if}
</section>

{#if now}
  <section class="pn-next" class:armed class:running>
    <div class="pn-label">
      <span class="deck-tag">{to.toUpperCase()}</span>Next
    </div>
    {#if next && 'wait' in next}
      <p class="pn-wait">{next.wait}</p>
    {:else if next}
      <div class="pn-ntitle">{next.title}</div>
      <div class="pn-nmeta">
        {#if next.artist}<span>{next.artist}</span>{/if}
        {#if next.bpm}<span class="{bpmClass(next.off)}">{next.bpm.toFixed(1)}{#if next.off != null && Math.abs(next.off) >= 0.005}<small>{next.off > 0 ? '+' : ''}{(next.off * 100).toFixed(1)}%</small>{/if}</span>{/if}
        {#if next.cam}<span class:ok={next.keyOk}>{next.cam}</span>{/if}
      </div>

      {#if outs.length}
        <div class="pn-row" role="group" aria-label="Where {out.toUpperCase()} goes out">
          <span>{out.toUpperCase()} out</span>
          {#each outs as x (x.bar)}
            <button class="pn-spot" class:on={P?.at === x.bar} disabled={!ko?.playing} onclick={() => setAt(x.bar)} style:--sec={LABEL_INK[x.name] ?? null}>{x.name}<b>{x.bar}</b></button>
          {/each}
        </div>
      {/if}
      {#if ins.length}
        <div class="pn-row" role="group" aria-label="Where {to.toUpperCase()} comes in">
          <span>{to.toUpperCase()} in</span>
          {#each ins as x (x.bar)}
            <button class="pn-spot" class:on={P?.entry === x.bar} onclick={() => comeIn(x.bar)} style:--sec={LABEL_INK[x.name] ?? null}>{x.name}<b>{x.bar}</b></button>
          {/each}
        </div>
      {/if}
      <div class="pn-row pn-kinds" role="group" aria-label="Transition">
        {#each KINDS as k}
          <button class:on={PL.kind === k.id} disabled={running} onclick={() => setKind(k.id)}><Icon name={k.id} />{k.id}</button>
        {/each}
        {#each TR.list as x (x.id)}
          <button class:on={PL.kind === 'custom' && PL.tr === x.id} disabled={running} onclick={() => setKind('custom', x.id)}><Icon name="lanes" />{x.name || 'untitled'}</button>
        {/each}
        {#if lens.length}<i></i>{/if}
        {#each lens as v}<button class="pn-len" class:on={PL.len === v} disabled={running} onclick={() => setLen(v)}>{v === 1 ? '1 bar' : `${v} bars`}</button>{/each}
      </div>
      {#if PL.kind === 'scratch'}<Techniques disabled={running} />{/if}

      <div class="pn-go">
        {#if !ko?.playing && !running}
          <button class="pn-mix" disabled><b>Play {out.toUpperCase()} first</b></button>
        {:else if !next.ready || !go}
          <button class="pn-mix" disabled><b>{to.toUpperCase()} is being analysed</b></button>
        {:else}
          <button class="pn-mix" class:armed class:running disabled={armed || running} onclick={mix}>
            <span class="fill" style:width="{go.fill * 100}%"></span><b>{go.big}</b><span>{go.small}</span>
          </button>
          {#if S()?.plan}
            <button class="pn-side" aria-label="Cancel the mix" onclick={() => send({ type: 'plan_cancel' })}><Icon name="x" /></button>
          {:else}
            <button class="pn-side" disabled={!P?.inOk || P?.peek} aria-label="Mix on the next bar" onclick={() => planSend(null)}><Icon name="skip-forward" /><small>now</small></button>
          {/if}
        {/if}
      </div>
      {#if rideKind && (ko?.playing || running) && next.ready && (S()?.plan || (P?.inOk && !P.peek))}
        <Ride {out} {to} kind={rideKind} />
      {/if}
    {:else}
      {#if last}<p class="pn-wait">Played out: {last}</p>{/if}
      <button class="pn-cta wide" onclick={() => (PH.tab = 'next')}><Icon name="route" />Pick what comes next</button>
    {/if}
  </section>
{/if}

{#if S()}
  <div class="pn-master">
    <Levels {out} {to} />
    <label>
      <Icon name="volume-2" />
      <input type="range" min="0" max="1" step="0.01" value={S()!.master} aria-label="Master volume" oninput={(e) => send({ type: 'master', value: +e.currentTarget.value })} />
      <b>{Math.round(S()!.master * 100)}</b>
    </label>
  </div>
{/if}
