<script lang="ts">
  // The rack's section: the effects or the scratch techniques.
  import { setScratch, ui } from '../lib/ui.svelte';
</script>

<div class="rtabs" role="tablist" aria-label="Effects or scratch">
  <button role="tab" class:on={!ui.scratch} aria-selected={!ui.scratch} onclick={() => setScratch(false)}>FX</button>
  <button role="tab" class:on={ui.scratch} aria-selected={ui.scratch} onclick={() => setScratch(true)}>SCRATCH</button>
</div>
