<script lang="ts">
  // A scratch transition's techniques, in the order they play: a press puts
  // one in or takes it out. Each drawn as its record's place over time,
  // faint where the fader cuts it.
  import { PL, toggleTechnique } from '../lib/plan.svelte';
  import { loadTechniques, scratchIn, ttm } from '../lib/scratch.svelte';

  let { disabled = false }: { disabled?: boolean } = $props();
  loadTechniques();
  const W = 34, H = 14;
</script>

<div class="scr" role="group" aria-label="Scratch techniques">
  {#each scratchIn() as t (t.name)}
    {@const i = PL.session.indexOf(t.name)}
    {@const g = ttm(t, W, H)}
    <button class="scr-t" class:on={i >= 0} aria-pressed={i >= 0} {disabled} onclick={() => toggleTechnique(t.name)}>
      <svg viewBox="0 0 {W} {H}" width={W} height={H} aria-hidden="true"><path class="off" d={g.off} /><path d={g.on} /></svg>
      {t.name.replace('_', ' ')}{#if i >= 0}<b>{i + 1}</b>{/if}
    </button>
  {/each}
</div>
