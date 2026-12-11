// A deck's auto loop, for its buttons and the keyboard alike.
import type { DeckId } from './protocol';
import { S, send } from './live.svelte';
import { clamp } from './util';

/** The auto loop's length in beats per deck, as on the Rane: 4, halved or doubled. */
export const loopSize = $state<Record<DeckId, number>>({ a: 4, b: 4 });

/** Loops the deck's length from the beat just played; a loop playing ends. */
export function autoLoop(d: DeckId) {
  if (S()?.decks[d].looping) return send({ type: 'reloop', deck: d });
  send({ type: 'loop', deck: d, value: loopSize[d] });
}

// The engine scales the loop itself: two quick presses make it four times as long.
export function resizeLoop(d: DeckId, by: number) {
  loopSize[d] = clamp(loopSize[d] * by, 1 / 32, 64);
  if (S()?.decks[d].looping) send({ type: 'loop_scale', deck: d, value: by });
}
