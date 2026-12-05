<script lang="ts">
  // Over the waves, and over the plan in its place: tonight's set, the
  // time, the link to djinn, full screen and the settings.
  import { S, live } from '../lib/live.svelte';
  import { ui } from '../lib/ui.svelte';
  import { NIGHT, gigTonight, nightOn } from '../lib/tonight.svelte';
  import Phase from './Phase.svelte';

  const conn = $derived(live.connected ? (S() ? `live · v${S()!.version}` : 'live') : live.epoch ? 'reconnecting' : 'connecting');
  let full = $state(!!document.fullscreenElement);
  const canFull = document.fullscreenEnabled;
  const toggleFull = () => (document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen()).catch(() => {});

  const gig = $derived(gigTonight());
  const on = $derived(nightOn());
  const played = $derived.by(() => {
    const m = Math.floor((NIGHT.now - (NIGHT.first ?? NIGHT.now)) / 60);
    return `${Math.floor(m / 60)}:${String(m % 60).padStart(2, '0')}`;
  });
  const clock = $derived(new Date(NIGHT.now * 1000).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', hour12: false }));
  const W = 150, H = 20;
  const spark = $derived.by(() => {
    const e = NIGHT.energy.filter((x) => x > 0);
    if (!on || e.length < 2) return null;
    const pts = e.map((v, k) => [2 + (k * (W - 4)) / (e.length - 1), H - 2 - ((v - 1) * (H - 4)) / 9]);
    return { line: pts.map((p) => p.map((x) => x.toFixed(1)).join(',')).join(' '), end: pts.at(-1)! };
  });
</script>

<svelte:document onfullscreenchange={() => (full = !!document.fullscreenElement)} />

<div class="vbar">
  {#if gig}<span class="tlc tgig"><b>{gig}</b></span>{/if}
  {#if on}<span class="tlc"><b class="tbig">{played}</b><em>played · {NIGHT.energy.length} tracks</em></span>{/if}
  {#if spark}
    <span class="tlc tarc" title="energy of each track played">
      <svg class="tspark" viewBox="0 0 {W} {H}" width={W} height={H} aria-hidden="true"><polyline points={spark.line} /><circle cx={spark.end[0]} cy={spark.end[1]} r="2.6" /></svg>
    </span>
  {/if}
  <span class="tgap"></span>
  <Phase />
  <span class="tgap"></span>
  <span class="tclock">{clock}</span>
  <span class="vled" class:on={live.connected} title={conn}></span>
  {#if canFull}
    <button class="vgear" class:on={full} aria-label="Full screen" onclick={toggleFull}>
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d={full ? 'M9 4v5H4 M15 4v5h5 M9 20v-5H4 M15 20v-5h5' : 'M4 9V4h5 M20 9V4h-5 M4 15v5h5 M20 15v5h-5'} /></svg>
    </button>
  {/if}
  <button class="vgear" class:on={ui.settings} aria-label="Settings" onclick={() => (ui.settings = !ui.settings)}>
    <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7h9M17 7h3M4 17h3M11 17h9 M15 7m-2 0a2 2 0 1 0 4 0a2 2 0 1 0 -4 0 M9 17m-2 0a2 2 0 1 0 4 0a2 2 0 1 0 -4 0" /></svg>
  </button>
</div>
