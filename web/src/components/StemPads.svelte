<script lang="ts">
  // A deck's pads as its stems, numbered as the Rane's in its STEMS mode:
  // 1-4 turn a stem off or back on, 5-8 a preset (a second press, all back).
  // A mouse fires on press; a finger on lifting, so a scroll of the row
  // that starts on a pad fires nothing.
  import type { DeckId, StemName, StemPreset } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { COL } from '../lib/wave';
  import type { IconName } from '../lib/icons';
  import Icon from './Icon.svelte';

  let { d }: { d: DeckId } = $props();
  const k = $derived(S()?.decks[d]);

  const STEMS: { s: StemName; name: string; icon: IconName }[] = [
    { s: 'vocals', name: 'Vocals', icon: 'mic-vocal' },
    { s: 'other', name: 'Melody', icon: 'piano' },
    { s: 'bass', name: 'Bass', icon: 'guitar' },
    { s: 'drums', name: 'Drums', icon: 'drum' },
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
      ><b class="pn">{i + 1}</b><Icon name={x.icon} /><i>{x.name}</i></button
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
