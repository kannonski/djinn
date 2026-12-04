<script lang="ts">
  import { DECKS } from '../lib/protocol';
  import { JY } from '../lib/journey.svelte';
  import { ui } from '../lib/ui.svelte';
  import ViewBar from './ViewBar.svelte';
  import Settings from './Settings.svelte';
  import TrackInfo from './TrackInfo.svelte';
  import Zoom from './Zoom.svelte';
  import PlanPanel from './PlanPanel.svelte';
  import Deck from './Deck.svelte';
  import Tree from './Tree.svelte';
  import LibList from './LibList.svelte';
  import Journey from './Journey.svelte';
</script>

<div class="board" class:planning={ui.view === 'plan'}>
  <section class="panel waves" style="grid-area:w">
    <ViewBar />
    {#each DECKS as d}<Zoom {d} />{/each}
  </section>
  <PlanPanel />
  {#each DECKS as d}<Deck {d} />{/each}
  <section class="panel lib" style="grid-area:lib">
    <Tree />
    {#if JY.on}<Journey />{:else}<LibList />{/if}
  </section>
</div>
<Settings />
<TrackInfo />
<div id="toast" style:display={ui.toast ? 'block' : 'none'}>{ui.toast}</div>
