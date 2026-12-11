// The phone conducts: seyir plays the set, the phone says what comes next and
// when to mix. The deck playing is now, the other is next; a track picked from
// the journey or the library is lined up on the next deck.
import { DECKS, other, type DeckId } from './protocol';
import { S, onState } from './live.svelte';
import { PL } from './plan.svelte';
import { JY, jyName } from './journey.svelte';
import { loadTrack } from './library.svelte';
import { toast } from './ui.svelte';
import { bare, shortName } from './util';

export type PTab = 'now' | 'next' | 'lib';
export const PH = $state({ tab: 'now' as PTab });

/** "Artist - Title" (a file's name, its catalogue number off) → [artist, title]. */
export function split(name: string): [string, string] {
  // Library names come without their extension and may hold dots ("3x.13_-_…"): only an audio one goes.
  const s = shortName(/\.(mp3|flac|wav|aiff?|m4a|aac|ogg|opus)$/i.test(name) ? bare(name) : name), k = s.indexOf(' - ');
  return k > 0 ? [s.slice(0, k), s.slice(k + 3)] : ['', s];
}

/** What deck `d` plays, as [artist, title]: its tags once the journey met it. */
export function deckName(d: DeckId): [string, string] {
  const s = S(), k = s?.decks[d];
  if (!k?.loaded) return ['', ''];
  const id = s!.library?.decks[DECKS.indexOf(d)];
  const r = id != null ? JY.rows[id] : undefined;
  return r ? jyName(r) : split(k.name);
}

// The engine's track each deck last played: one stopped since (a mix ends by
// stopping the deck going out) is spent, not next.
const played: Record<DeckId, number | null> = { a: null, b: null };
onState((s) => {
  for (const d of DECKS) if (s.decks[d].playing) played[d] = s.decks[d].track;
});
export function spent(d: DeckId): boolean {
  const k = S()?.decks[d];
  return !!k?.loaded && !k.playing && played[d] === k.track;
}

/** The deck library track `id` is on, if any. */
export function onDeck(id: number): DeckId | null {
  const L = S()?.library;
  return L ? (DECKS.find((_, j) => L.decks[j] === id) ?? null) : null;
}

/** The deck a track lined up goes on: the next one, or with nothing loaded, the first, to start. */
export const nextDeck = (): DeckId => (S()?.decks[PL.out].loaded ? other(PL.out) : PL.out);

/** Library track `id` onto the next deck. */
export async function lineUp(id: number, title: string) {
  const s = S();
  if (!s) return;
  if (s.plan) return toast('× the mix first');
  const d = nextDeck();
  if (s.decks[d].playing) return toast(`${d.toUpperCase()} is playing`);
  if (await loadTrack(id, d)) {
    toast(`${title} → ${d.toUpperCase()}`, true);
    PH.tab = 'now';
  }
}
