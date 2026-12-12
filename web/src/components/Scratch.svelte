<script lang="ts">
  // The scratch section, in the rack's place: a technique's pad scratches
  // the deck picked at the sides while held, from where it is, on the other
  // deck's beats when it has none of its own. Velocity: how fast the strokes
  // go; length: how far each takes the record.
  import { soundName, type DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { SCR, holdTechnique, loadTechniques, releaseTechnique, ttm } from '../lib/scratch.svelte';
  import { setScratchDeck, ui } from '../lib/ui.svelte';
  import { arc, drag, wheel } from '../lib/knob';
  import { fold } from '../lib/motion';
  import RackTabs from './RackTabs.svelte';

  loadTechniques();
  const W = 34, H = 14;
  const d = $derived(ui.scratchDeck);
  const k = $derived(S()?.decks[d]);
  // The deck's own; on the Rane, its pitch fader and bend buttons in MOVES.
  const feel = $derived({ velocity: k?.scratch_velocity ?? 1, length: k?.scratch_length ?? 1 });
  const loaded = $derived(!!k?.loaded);
  const held = $derived(k?.scratch ?? null);

  // In time with the beat; the knob steps through them.
  const SPEEDS = [0.25, 0.5, 0.75, 1, 1.5, 2, 3, 4];
  const SPEED_NAME = ['¼', '½', '¾', '1', '1½', '2', '3', '4'];
  const LEN = [0.25, 2];
  const speedAt = $derived(Math.max(0, SPEEDS.findIndex((v) => v >= feel.velocity - 1e-3)));
  const speedX = $derived(speedAt / (SPEEDS.length - 1));
  const lenX = $derived(Math.log(feel.length / LEN[0]) / Math.log(LEN[1] / LEN[0]));
  const setSpeed = (x: number) => send({ type: 'scratch_feel', deck: d, velocity: SPEEDS[Math.round(x * (SPEEDS.length - 1))] });
  const setLen = (x: number) => send({ type: 'scratch_feel', deck: d, length: Math.round(LEN[0] * (LEN[1] / LEN[0]) ** x * 20) / 20 });

  function pick(to: DeckId) {
    releaseTechnique();
    setScratchDeck(to);
  }
  const what = (x: DeckId) => {
    const s = S()?.decks[x];
    if (!s?.loaded) return 'empty';
    return s.sound != null ? soundName(S()?.sounds[s.sound] ?? '') : 'track';
  };
</script>

<svelte:window onblur={() => releaseTechnique()} />

{#snippet side(x: DeckId)}
  <button class="rpad scrdeck" class:on={d === x} aria-pressed={d === x} aria-label="Scratch deck {x.toUpperCase()}" onclick={() => pick(x)}>
    {x.toUpperCase()}<em>{what(x)}</em>
  </button>
{/snippet}

{#snippet knob(label: string, x: number, text: string, set: (v: number) => void, reset: () => void)}
  <span class="scrknob">
    <svg
      class="rarc"
      viewBox="0 0 34 34"
      role="slider"
      tabindex="-1"
      aria-label={label}
      aria-valuenow={Math.round(x * 100)}
      aria-valuetext={text}
      onpointerdown={(e) => drag(e, x, set)}
      onwheel={(e) => wheel(e, x, set, label === 'velocity' ? 1 / (SPEEDS.length - 1) : 0.05)}
      ondblclick={reset}
    >
      <circle cx="17" cy="17" r="13" class="rtrack" stroke-dasharray={arc(13, 1)} transform="rotate(135 17 17)" />
      <circle cx="17" cy="17" r="13" class="rval" stroke-dasharray={arc(13, x)} transform="rotate(135 17 17)" />
    </svg>
    <span><b>×{text}</b>{label}</span>
  </span>
{/snippet}

<section class="panel rack scrk" aria-label="Scratch" transition:fold|global>
  <RackTabs />
  {@render side('a')}
  <div class="scrpads" title={loaded ? '' : `load a sound or a track on deck ${d.toUpperCase()}`}>
    {#each SCR.list as t (t.name)}
      {@const g = ttm(t, W, H)}
      <button
        class="scrpad"
        class:on={held === t.name}
        aria-pressed={held === t.name}
        disabled={!loaded}
        onpointerdown={(e) => loaded && holdTechnique(e, d, t.name)}
        onpointerup={() => releaseTechnique(t.name)}
        onpointercancel={() => releaseTechnique(t.name)}
        oncontextmenu={(e) => e.preventDefault()}
      >
        <svg viewBox="0 0 {W} {H}" width={W} height={H} aria-hidden="true"><path class="off" d={g.off} /><path d={g.on} /></svg>
        {t.name.replace('_', ' ')}
      </button>
    {/each}
  </div>
  <div class="rside scrside">
    {@render knob('velocity', speedX, SPEED_NAME[speedAt], setSpeed, () => send({ type: 'scratch_feel', deck: d, velocity: 1 }))}
    {@render knob('length', lenX, String(+feel.length.toFixed(2)), setLen, () => send({ type: 'scratch_feel', deck: d, length: 1 }))}
  </div>
  {@render side('b')}
</section>
