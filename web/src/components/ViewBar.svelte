<script lang="ts">
  // On top: tonight's set, the time, the link to djinn, the layout (a press
  // goes to the next), full screen and the settings.
  import { S, live } from '../lib/live.svelte';
  import { cycleLayout, LAYOUT_NAME, LAYOUTS, setDig, ui, type Layout } from '../lib/ui.svelte';
  import { NIGHT, gigTonight, nightOn } from '../lib/tonight.svelte';
  import Phase from './Phase.svelte';
  import type { IconName } from '../lib/icons';
  import Icon from './Icon.svelte';

  const conn = $derived(live.connected ? (S() ? `live · v${S()!.version}` : 'live') : live.epoch ? 'reconnecting' : 'connecting');
  let full = $state(!!document.fullscreenElement);
  const canFull = document.fullscreenEnabled;
  const toggleFull = () => (document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen()).catch(() => {});

  const ICON: Record<Layout, IconName> = { lanes: 'rows-2', mixdig: 'panel-bottom', side: 'layout-panel-left' };
  const nextOne = $derived(LAYOUTS[(LAYOUTS.indexOf(ui.layout) + 1) % LAYOUTS.length]);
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
  {#if ui.layout === 'mixdig'}
    <span class="vseg" role="group" aria-label="Mix or dig">
      <button class:on={!ui.dig} aria-pressed={!ui.dig} onclick={() => setDig(false)}>Mix</button>
      <button class:on={ui.dig} aria-pressed={ui.dig} onclick={() => setDig(true)}>Dig</button>
    </span>
  {/if}
  <span class="tclock">{clock}</span>
  <span class="vled" class:on={live.connected} title={conn}></span>
  <button class="vgear" aria-label="Layout: {LAYOUT_NAME[ui.layout]}, next {LAYOUT_NAME[nextOne]}" title="{LAYOUT_NAME[ui.layout]} → {LAYOUT_NAME[nextOne]}" onclick={cycleLayout}>
    <Icon name={ICON[ui.layout]} />
  </button>
  {#if canFull}
    <button class="vgear" class:on={full} aria-label="Full screen" onclick={toggleFull}>
      <Icon name={full ? 'minimize' : 'maximize'} />
    </button>
  {/if}
  <button class="vgear" class:on={ui.settings} aria-label="Settings" onclick={() => (ui.settings = !ui.settings)}>
    <Icon name="sliders-horizontal" />
  </button>
</div>
