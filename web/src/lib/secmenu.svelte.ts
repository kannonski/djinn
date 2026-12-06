// The section menu, opened from a section pad or the section lane: one at a
// time, under what opened it or over it in the lower half of the window.
import type { DeckId } from './protocol';

export const SONG = ['verse', 'chorus', 'inst', 'bridge', 'solo', 'break'];

export const SM = $state<{ menu: { d: DeckId; i: number; left: number; top: number | null; bottom: number | null; songs: boolean } | null }>({ menu: null });

export function openSecMenu(d: DeckId, i: number, el: Element, name: string) {
  const r = el.getBoundingClientRect(), w = Math.min(320, innerWidth - 16), low = r.top > innerHeight / 2;
  SM.menu = {
    d,
    i,
    left: Math.max(8, Math.min(r.left, innerWidth - w - 8)),
    top: low ? null : r.bottom + 8,
    bottom: low ? innerHeight - r.top + 8 : null,
    songs: SONG.includes(name),
  };
}

export const closeSecMenu = () => (SM.menu = null);
