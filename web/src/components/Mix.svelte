<script lang="ts">
  // Under the waves: the transition from the deck playing to the other.
  // How (kind, length), when (A's sections ahead), and ARM / now / ×; B
  // comes in where it is cued (its pads), or on the pick chosen above the
  // library.
  import { other } from '../lib/protocol';
  import { S, pos, send } from '../lib/live.svelte';
  import { KINDS, PL, aSections, planSend, planShown, setAt, setKind, setLen } from '../lib/plan.svelte';
  import { nextGo } from '../lib/next.svelte';
  import { barBeat, barNow, LABEL_INK, secOf, type Track } from '../lib/track.svelte';
  import { drawChip } from '../lib/wave';
  import { tick, ui } from '../lib/ui.svelte';
  import { clamp, mmss } from '../lib/util';

  const HAND = 'M18 11V6a2 2 0 0 0-4 0M14 10V4a2 2 0 0 0-4 0v2M10 10.5V6a2 2 0 0 0-4 0v8M18 8a2 2 0 1 1 4 0v6a8 8 0 0 1-8 8h-2c-2.8 0-4.5-.86-6-2.34l-3.6-3.6a2 2 0 0 1 2.83-2.82L7 15';

  // Re-read with each state and frame: the plan moves with the decks.
  const P = $derived((void tick.n, S() ? planShown() : null));
  const running = $derived(P?.state === 'running');
  const armed = $derived(P?.state === 'armed');
  const out = $derived(P?.out ?? PL.out);
  const to = $derived(other(out));
  const ko = $derived(S()?.decks[out]);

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
        const m = S()!.plan!.match, db = (x: number) => (x > 0 ? '+' : x < 0 ? '−' : '±') + Math.abs(x).toFixed(1);
        small = m ? `${to.toUpperCase()} ${db(m[0])} dB · L${db(m[1])} M${db(m[2])} H${db(m[3])}` : '';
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
</script>

<div class="plan-bar mix">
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
  {#if P && aList.length}
    {@const A = P.A}
    <div class="pe pa">
      <span class="deck-tag">{out.toUpperCase()}</span>
      <div class="pchips">
        {#each aList as s (s.bar)}
          <button class="pbtn pc" class:on={s.bar === P.at} aria-pressed={s.bar === P.at} aria-label="{out.toUpperCase()} goes out on {s.name ? s.name + ', ' : ''}bar {s.bar}, in {s.when}" onclick={() => setAt(s.bar)}
            ><canvas use:chip={{ t: A, bar: s.bar }}></canvas><i style:color={s.name ? LABEL_INK[s.name] : null}>{s.name || 'bar'}</i><span>{s.bar}<small>{s.when}</small></span></button
          >
        {/each}
      </div>
    </div>
  {/if}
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
    {#if S()?.plan}
      <button class="pbtn px" aria-label="Cancel the plan" onclick={() => send({ type: 'plan_cancel' })}
        ><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18" /></svg></button
      >
    {/if}
  </div>
</div>
