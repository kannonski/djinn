<script lang="ts">
  // The phone: not the desk made small, but a conductor. Now: what plays and
  // the mix into what comes next; Next: where the night goes and the tracks
  // that take it there; Library: any track, by name.
  import { onMount } from 'svelte';
  import { live } from '../lib/live.svelte';
  import { JY, jyShow } from '../lib/journey.svelte';
  import { PH, type PTab } from '../lib/conduct.svelte';
  import { NIGHT, clockNow, gigTonight, nightOn, nightPlayed } from '../lib/tonight.svelte';
  import { setDesk, ui } from '../lib/ui.svelte';
  import type { IconName } from '../lib/icons';
  import Icon from './Icon.svelte';
  import PhoneNow from './PhoneNow.svelte';
  import PhoneNext from './PhoneNext.svelte';
  import PhoneLib from './PhoneLib.svelte';
  import Rec from './Rec.svelte';

  // The picks come from the journey.
  onMount(() => void (JY.on || jyShow(true)));

  const TABS: [PTab, string, IconName][] = [
    ['now', 'Now', 'disc-3'],
    ['next', 'Next', 'route'],
    ['lib', 'Library', 'library'],
  ];
  const gig = $derived(gigTonight());
  const on = $derived(nightOn());
</script>

<div class="ph">
  <header class="ph-top">
    {#if !gig && !on}<span class="ph-brand"><img src="/icon.svg" alt="" />seyir</span>{/if}
    {#if gig}<b class="ph-gig">{gig}</b>{/if}
    {#if on}<span class="ph-night"><b>{nightPlayed()}</b> · {NIGHT.energy.length} {NIGHT.energy.length === 1 ? 'track' : 'tracks'}</span>{/if}
    <span class="tgap"></span>
    <Rec />
    <span class="tclock">{clockNow()}</span>
    <span class="vled" class:on={live.connected} title={live.connected ? 'live' : 'connecting'}></span>
    <button class="vgear" aria-label="The desk" title="The desk" onclick={() => setDesk(true)}><Icon name="layout-panel-left" /></button>
    <button class="vgear" class:on={ui.settings} aria-label="Settings" onclick={() => (ui.settings = !ui.settings)}><Icon name="sliders-horizontal" /></button>
  </header>

  <main class="ph-body">
    {#if PH.tab === 'now'}<PhoneNow />{:else if PH.tab === 'next'}<PhoneNext />{:else}<PhoneLib />{/if}
  </main>

  <nav class="ph-tabs">
    {#each TABS as [t, face, icon]}
      <button class:on={PH.tab === t} aria-current={PH.tab === t ? 'page' : undefined} onclick={() => (PH.tab = t)}><Icon name={icon} />{face}</button>
    {/each}
  </nav>
</div>
