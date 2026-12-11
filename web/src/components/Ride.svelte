<script lang="ts">
  // The mix by hand: one fader from the deck playing out to the one coming
  // in. Touched, the mix is armed if it was not, and the incoming deck
  // starts on the next bar; where the finger is, the engine has the plan's
  // volumes, lows, stems and tempo. Let go, it holds there; at the end it is
  // done. "Run on" lets the beats take it on from where it is.
  import type { DeckId, PlanKind } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { planSend, planShown } from '../lib/plan.svelte';
  import { tick } from '../lib/ui.svelte';
  import { clamp } from '../lib/util';

  let { out, to, kind }: { out: DeckId; to: DeckId; kind: PlanKind } = $props();
  const plan = $derived(S()?.plan ?? null);
  // The finger's place while it is down, and a moment after, until the engine says so.
  let held = $state<number | null>(null);
  let down = false;
  const at = $derived.by(() => {
    void tick.n;
    if (held != null) return held;
    if (plan?.ride != null) return plan.ride;
    return plan?.state === 'running' && plan.beats > 0 ? clamp(plan.beat / plan.beats, 0, 1) : 0;
  });
  const byHand = $derived(held != null || plan?.ride != null);
  const bars = $derived(plan ? Math.max(1, Math.round(plan.beats / 4)) : 0);
  const hint = $derived.by(() => {
    void tick.n;
    if (!plan) return `Slide: ${to.toUpperCase()} comes in on the next bar`;
    if (plan.state === 'armed') return byHand ? `${to.toUpperCase()} comes in on the next bar` : 'Slide to take it by hand';
    const bar = clamp(Math.floor(plan.beat / 4) + 1, 1, bars);
    return byHand ? `By hand · bar ${bar} of ${bars}` : `Running on the beat · slide to take it`;
  });
  // What the hand goes through, as zig/plan.zig has it.
  const stages = $derived(kind === 'blend' ? [`${to.toUpperCase()} in`, `lows swap · ${out.toUpperCase()} out`] : kind === 'stems' ? ['drums', 'bass', 'the rest', 'vocals'] : []);

  let track = $state<HTMLElement>();
  let sentAt = 0, pending: number | null = null, timer = 0;
  function put(v: number) {
    const wait = 30 - (performance.now() - sentAt);
    pending = v;
    if (wait > 0) {
      clearTimeout(timer);
      timer = window.setTimeout(flush, wait);
    } else flush();
  }
  function flush() {
    if (pending == null) return;
    send({ type: 'plan_ride', value: pending });
    sentAt = performance.now();
    pending = null;
  }
  const value = (e: PointerEvent) => {
    const r = track!.getBoundingClientRect();
    return clamp((e.clientX - r.left - 22) / (r.width - 44), 0, 1);
  };
  function press(e: PointerEvent) {
    if (!plan) {
      const P = planShown();
      if (!P?.inOk || P.peek) return;
      planSend(P.at);
    }
    track!.setPointerCapture(e.pointerId);
    down = true;
    held = value(e);
    put(held);
  }
  function drag(e: PointerEvent) {
    if (!down) return;
    held = value(e);
    put(held);
  }
  function lift() {
    if (!down) return;
    down = false;
    flush();
    const v = held;
    window.setTimeout(() => !down && held === v && (held = null), 300);
  }
</script>

<div class="ride" class:hand={byHand} class:live={plan?.state === 'running'}>
  <div
    class="rtrack"
    bind:this={track}
    role="slider"
    tabindex="0"
    aria-label="Mix {out.toUpperCase()} to {to.toUpperCase()} by hand"
    aria-valuemin={0}
    aria-valuemax={100}
    aria-valuenow={Math.round(at * 100)}
    onpointerdown={press}
    onpointermove={drag}
    onpointerup={lift}
    onpointercancel={lift}
  >
    <span class="rfill" style:width="calc(22px + {at} * (100% - 44px))"></span>
    {#if stages.length > 1}
      {#each stages.slice(1) as _, i}<i class="rtick" style:left="calc(22px + {(i + 1) / stages.length} * (100% - 44px))"></i>{/each}
    {/if}
    <b class="rend">{out.toUpperCase()}</b>
    <b class="rend r">{to.toUpperCase()}</b>
    <span class="rknob" style:left="calc({at} * (100% - 44px))"></span>
  </div>
  {#if stages.length}
    <div class="rstages">{#each stages as s}<span>{s}</span>{/each}</div>
  {/if}
  <div class="rfoot">
    <span>{hint}</span>
    {#if plan?.state === 'running' && plan.ride != null && held == null}
      <button onclick={() => send({ type: 'plan_ride' })}>Run on</button>
    {/if}
  </div>
</div>
