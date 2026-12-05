<script lang="ts">
  // A deck's pads as its stems, numbered as the Rane's in its STEMS mode:
  // 1-4 turn a stem off or back on, 5-8 a preset (a second press, all back).
  // A mouse fires on press; a finger on lifting, so a scroll of the row
  // that starts on a pad fires nothing.
  import type { DeckId, StemName, StemPreset } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { COL } from '../lib/wave';

  let { d }: { d: DeckId } = $props();
  const k = $derived(S()?.decks[d]);

  const STEMS: { s: StemName; name: string; icon: string }[] = [
    { s: 'vocals', name: 'Vocals', icon: 'M9 6a3 3 0 0 1 6 0v5a3 3 0 0 1-6 0zM5 11a7 7 0 0 0 14 0M12 18v3' },
    { s: 'other', name: 'Melody', icon: 'M9 18V5l11-2v13M9 18a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm11-2a3 3 0 1 1-6 0 3 3 0 0 1 6 0z' },
    { s: 'bass', name: 'Bass', icon: 'M2 12c2-6 4-6 6 0s4 6 6 0 4-6 6 0' },
    { s: 'drums', name: 'Drums', icon: 'M4 9c0 1.7 3.6 3 8 3s8-1.3 8-3-3.6-3-8-3-8 1.3-8 3v7c0 1.7 3.6 3 8 3s8-1.3 8-3V9M15 3l-3 6M9 3l3 6' },
  ];
  const PRESETS: { p: StemPreset; name: string; on: StemName[] }[] = [
    { p: 'acapella', name: 'Acapella', on: ['vocals'] },
    { p: 'instrumental', name: 'Inst', on: ['drums', 'bass', 'other'] },
    { p: 'beat', name: 'Beat', on: ['drums', 'bass'] },
    { p: 'all', name: 'All', on: ['drums', 'bass', 'other', 'vocals'] },
  ];

  const on = (s: StemName) => (k?.stem_levels[s] ?? 1) > 0.5;
  const is = (x: (typeof PRESETS)[number]) => STEMS.every(({ s }) => on(s) === x.on.includes(s));

  function press(e: PointerEvent, fire: () => void) {
    if (e.button === 0 && e.pointerType !== 'touch') fire();
  }
  function lift(e: PointerEvent, fire: () => void) {
    if (e.pointerType === 'touch') fire();
  }
  // Enter or space.
  function key(e: MouseEvent, fire: () => void) {
    if (e.detail === 0) fire();
  }
</script>

<div class="spads">
  {#each STEMS as x, i (x.s)}
    {@const fire = () => send({ type: 'stem', deck: d, stem: x.s, value: on(x.s) ? 0 : 1 })}
    <button
      class="pbtn sp stp"
      class:live={on(x.s)}
      class:off={!on(x.s)}
      style:--c={COL[x.s]}
      aria-pressed={on(x.s)}
      aria-label={x.name}
      onpointerdown={(e) => press(e, fire)}
      onpointerup={(e) => lift(e, fire)}
      onclick={(e) => key(e, fire)}
      ><b class="pn">{i + 1}</b><svg viewBox="0 0 24 24" aria-hidden="true"><path d={x.icon} /></svg><i>{x.name}</i></button
    >
  {/each}
  {#each PRESETS as x, i (x.p)}
    {@const fire = () => send({ type: 'stem_preset', deck: d, preset: x.p })}
    <button
      class="pbtn sp stp pre"
      class:on={is(x)}
      aria-pressed={is(x)}
      onpointerdown={(e) => press(e, fire)}
      onpointerup={(e) => lift(e, fire)}
      onclick={(e) => key(e, fire)}><b class="pn">{i + 5}</b><b>{x.name}</b></button
    >
  {/each}
</div>
