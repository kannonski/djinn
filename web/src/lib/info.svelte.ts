// The track drawer: everything seyir knows of one track, and the list's
// filter words (Library.Only) it and the Filters popover write.
import { DECKS, other, type DeckId } from './protocol';
import { S } from './live.svelte';
import { JY, jyShow } from './journey.svelte';
import { LIB, libQuery, showList } from './library.svelte';
import { PK } from './next.svelte';
import type { Aspect } from './ui.svelte';

export type TrackInfo = {
  id: number;
  name: string;
  title: string;
  artist: string;
  album: string;
  label: string;
  year: number;
  kbps: number | 'lossless' | null;
  bpm: number | null;
  ends: [number, number] | null;
  camelot: string;
  key: string;
  energy: number;
  styles: [string, number][];
  feels: Record<string, number> | null;
  ranks: Record<string, number> | null;
  mood: string;
  tone: string;
  vocal: boolean | null;
  meter: number | null;
  steady: boolean | null;
  tempo: number[] | null;
  drift: number | null;
};

export const INFO = $state({ id: null as number | null, t: null as TrackInfo | null });

export async function openInfo(id: number) {
  INFO.id = id;
  INFO.t = null;
  const r = await fetch(`/api/library/track?i=${id}`).catch(() => null);
  if (r?.ok && INFO.id === id) INFO.t = await r.json();
}
export const closeInfo = () => (INFO.id = null);

/** The deck a track goes onto from the drawer: the one the picks don't follow, else a free one. */
export function freeDeck(): DeckId {
  const s = S();
  if (PK.from) return other(PK.from);
  return DECKS.find((d) => !s?.decks[d].loaded) ?? 'b';
}

// ── filter words ──

/** The kinds a filter word can be of: `mood:` holds three. */
export type Kind = 'bpm' | 'key' | 'energy' | 'mood' | 'tone' | 'voice' | 'beats' | 'grid' | 'kbps';
const MOODS = ['happy', 'sad', 'aggressive', 'relaxed', 'party'];
const kindOf = (w: string): Kind | null => {
  const m = /^(bpm|key|energy|mood|beats|kbps):(.+)$/i.exec(w);
  if (!m) return null;
  const v = m[2].toLowerCase();
  if (m[1] === 'mood') return MOODS.includes(v) ? 'mood' : v === 'dark' || v === 'bright' ? 'tone' : 'voice';
  if (m[1] === 'beats') return v === 'steady' || v === 'drifts' ? 'grid' : 'beats';
  return m[1].toLowerCase() as Kind;
};
const PREFIX: Record<Kind, string> = { bpm: 'bpm', key: 'key', energy: 'energy', mood: 'mood', tone: 'mood', voice: 'mood', beats: 'beats', grid: 'beats', kbps: 'kbps' };

/** The query's words, quoted ones kept whole. */
export const words = (q: string) => q.match(/"[^"]*"?|\S+/g) ?? [];

/** The value of `q`'s word of kind `k`, if any. */
export function wordOf(q: string, k: Kind): string | null {
  const w = words(q).find((x) => kindOf(x) === k);
  return w ? w.slice(w.indexOf(':') + 1) : null;
}

/** `q` with its word of kind `k` set to `v` (null: taken out). */
export function withWord(q: string, k: Kind, v: string | null): string {
  const rest = words(q).filter((x) => kindOf(x) !== k);
  if (v != null && v !== '') rest.push(`${PREFIX[k]}:${v}`);
  return rest.join(' ');
}

/** How many filter words `q` has. */
export const wordCount = (q: string) => words(q).filter((x) => kindOf(x)).length;

/** The list, filtered to the tracks like `t` on `on` (the sound aside). */
export function showLike(t: TrackInfo, on: Aspect[]) {
  const w: string[] = [];
  if (on.includes('bpm') && t.bpm) w.push(`bpm:${(t.bpm * 0.97).toFixed(1)}-${(t.bpm * 1.03).toFixed(1)}`);
  if (on.includes('key') && t.camelot) w.push(`key:${t.camelot.toLowerCase()}~`);
  if (on.includes('beats') && t.meter) w.push(`beats:${t.meter}/4`, `beats:${t.steady ? 'steady' : 'drifts'}`);
  if (on.includes('style') && t.styles[0]) w.push(`"${t.styles[0][0].split('---').pop()}"`);
  if (on.includes('mood') && t.mood) w.push(`mood:${t.mood}`);
  if (on.includes('energy') && t.energy) w.push(`energy:${Math.max(1, t.energy - 1)}-${Math.min(10, t.energy + 1)}`);
  if (JY.on) jyShow(false);
  if (LIB.list != null) showList(null);
  LIB.q = w.join(' ');
  libQuery();
  closeInfo();
}
