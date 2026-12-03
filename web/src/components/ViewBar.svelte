<script lang="ts">
  // Over the waves, and over the plan in its place: Live or Plan, the link
  // to djinn, and the settings.
  import { S, live } from '../lib/live.svelte';
  import { setView, ui } from '../lib/ui.svelte';

  const VIEWS = [
    ['live', 'Live', 'M3 12h2M7 9v6M11 5v14M15 8v8M19 11v2'],
    ['plan', 'Plan', 'M3 7h11M3 12h18M10 17h11'],
  ] as const;
  const conn = $derived(live.connected ? (S() ? `live · v${S()!.version}` : 'live') : live.epoch ? 'reconnecting' : 'connecting');
</script>

<div class="vbar">
  <div class="vseg">
    {#each VIEWS as [v, face, icon]}
      <button class:on={ui.view === v} onclick={() => setView(v)}>
        <svg viewBox="0 0 24 24" aria-hidden="true"><path d={icon} /></svg>{face}
      </button>
    {/each}
  </div>
  <span class="vled" class:on={live.connected} title={conn}></span>
  <button class="vgear" class:on={ui.settings} aria-label="Settings" onclick={() => (ui.settings = !ui.settings)}>
    <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7h9M17 7h3M4 17h3M11 17h9 M15 7m-2 0a2 2 0 1 0 4 0a2 2 0 1 0 -4 0 M9 17m-2 0a2 2 0 1 0 4 0a2 2 0 1 0 -4 0" /></svg>
  </button>
</div>
