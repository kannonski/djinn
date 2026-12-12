<script lang="ts">
  // The mixer on screen, for a desk without one: each deck's trim, EQ,
  // filter and fader beside its level, and the crossfader.
  import { DECKS, type DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import Knob from './Knob.svelte';
  import Fader from './Fader.svelte';

  const k = (d: DeckId) => S()?.decks[d];
  // Levels in dB, as the master's: −40 to +3.
  const level = (g: number | undefined) => Math.min(1, Math.max(0, (20 * Math.log10(Math.max(g ?? 0, 1e-6)) + 40) / 43));
  const BANDS: [string, 'low' | 'mid' | 'high', number][] = [['hi', 'high', 2], ['mid', 'mid', 1], ['low', 'low', 0]];
</script>

<section class="panel mixer" style="grid-area:m" aria-label="Mixer">
  {#each DECKS as d (d)}
    {@const c = k(d)}
    <div class="mxch mx-{d}">
      <div class="mxknobs">
        <b class="mxtag">{d.toUpperCase()}</b>
        <Knob label="trim" x={(c?.trim ?? 1) / 2} set={(v) => send({ type: 'trim', deck: d, value: 2 * v })} />
        {#each BANDS as [name, band, i] (band)}
          <Knob label={name} x={(c?.eq[i] ?? 1) / 2} set={(v) => send({ type: 'eq', deck: d, band, value: 2 * v })} />
        {/each}
        <Knob label="filter" x={((c?.filter ?? 0) + 1) / 2} set={(v) => send({ type: 'filter', deck: d, value: 2 * v - 1 })} />
      </div>
      <Fader label="Deck {d.toUpperCase()} volume" x={c?.gain ?? 0.8} rest={0.8} level={level(S()?.levels[d])} set={(v) => send({ type: 'gain', deck: d, value: v })} />
    </div>
  {/each}
  <div class="mxx">
    <span>A</span>
    <Fader label="Crossfader" vertical={false} x={S()?.xfade ?? 0.5} set={(v) => send({ type: 'xfade', value: Math.abs(v - 0.5) < 0.02 ? 0.5 : v })} />
    <span>B</span>
  </div>
</section>
