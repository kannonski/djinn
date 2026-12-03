<script lang="ts">
  import { S, live } from '../lib/live.svelte';
  import { setView, setWave, ui } from '../lib/ui.svelte';

  let menu = $state<{ devices: string[]; current: string } | null>(null);
  let menuEl = $state<HTMLDivElement>();
  const canFull = document.fullscreenEnabled;

  async function devices(e: MouseEvent) {
    e.stopPropagation();
    if (menu) return void (menu = null);
    const r = await fetch('/api/devices');
    if (r.ok) menu = await r.json();
  }
  async function pick(name: string) {
    menu = null;
    await fetch('/api/device', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ device: name }) });
  }
  const full = () => (document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen().catch(() => {}));
</script>

<svelte:document onpointerdown={(e) => menu && !menuEl?.contains(e.target as Node) && (menu = null)} />

<header>
  <h1>djinn<span class="dot">.</span></h1>
  <div class="seg">
    {#each ['live', 'plan'] as const as v}
      <button class:on={ui.view === v} onclick={() => setView(v)}>{v === 'live' ? 'Live' : 'Plan'}</button>
    {/each}
  </div>
  <div class="seg">
    {#each ['freq', 'stems'] as const as m}
      <button class:on={ui.wave === m} onclick={() => setWave(m)}>{m === 'freq' ? 'Freq' : 'Stems'}</button>
    {/each}
  </div>
  <button class="devbtn" title="Output device — click to switch" onclick={devices}>{S()?.device || '…'}</button>
  <div class="conn" class:on={live.connected}>
    <span class="led"></span><span id="connTxt">{live.connected ? (S() ? `live · v${S()!.version}` : 'live') : live.epoch ? 'reconnecting' : 'connecting'}</span>
  </div>
  <button class="fsbtn" aria-label="Full screen" hidden={!canFull} onclick={full}>
    <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5" /></svg>
  </button>
</header>

{#if menu}
  <div class="devmenu" bind:this={menuEl}>
    {#each menu.devices.length ? menu.devices : ['(no output devices)'] as name}
      <button class:cur={name === menu.current} onclick={() => pick(name)}>{name}</button>
    {/each}
  </div>
{/if}
