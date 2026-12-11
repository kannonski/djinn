// A deck's auto loop, for its buttons and the keyboard alike.
import { DECKS, type DeckId } from './protocol';
import { S, send } from './live.svelte';
import { beatAt, decks } from './track.svelte';
import { clamp } from './util';

/** The auto loop's length in beats per deck, as on the Rane: 4, halved or doubled. */
export const loopSize = $state<Record<DeckId, number>>({ a: 4, b: 4 });

/** Loops the deck's length from the beat just played; a loop playing ends. */
export function autoLoop(d: DeckId) {
  if (S()?.decks[d].looping) return send({ type: 'reloop', deck: d });
  send({ type: 'loop', deck: d, value: loopSize[d] });
}

// A loop playing is resized by the engine, which may refuse; its length then comes back below.
export function resizeLoop(d: DeckId, by: number) {
  if (S()?.decks[d].looping) send({ type: 'loop_scale', deck: d, value: by });
  else loopSize[d] = clamp(loopSize[d] * by, 1 / 32, 64);
}

// The loop playing, when it is an auto loop's length (a power of two), is the length from now on.
$effect.root(() => {
  $effect(() => {
    for (const d of DECKS) {
      const k = S()?.decks[d], t = decks[d];
      if (!k?.looping || k.loop_in_secs == null || k.loop_out_secs == null || !t?.gridOk) continue;
      const a = beatAt(t, k.loop_in_secs), b = beatAt(t, k.loop_out_secs);
      if (a == null || b == null || !(b > a)) continue;
      const n = 2 ** Math.round(Math.log2(b - a));
      if (Math.abs(b - a - n) < 0.02 * n && n >= 1 / 32 && n <= 64) loopSize[d] = n;
    }
  });
});
