<script lang="ts">
  import { setView, ui } from '../lib/ui.svelte';

  let { tree = false }: { tree?: boolean } = $props();
  const VIEWS = [
    ['live', 'Live', 'M3 12h2M7 9v6M11 5v14M15 8v8M19 11v2'],
    ['plan', 'Plan', 'M3 7h11M3 12h18M10 17h11'],
  ] as const;
</script>

<div class="vseg" class:tvseg={tree}>
  {#each VIEWS as [v, face, icon]}
    <button class:on={ui.view === v} onclick={() => setView(v)}>
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d={icon} /></svg>{face}
    </button>
  {/each}
</div>
