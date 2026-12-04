// What comes next: the tracks that sound most like a deck's and mix with it
// (tempo within 8%, a compatible key), or on the journey, the trail after it.
// Live shows them above the library for the deck playing; Plan under each
// deck, and under the deck going out, while the other is free, each with its
// sections: a tap picks track B and B's section.
import type { AlikeRow, DeckId } from './protocol';
import { DECKS, other } from './protocol';
import { S, onState } from './live.svelte';
import { JY } from './journey.svelte';
import { loadTrack } from './library.svelte';
import { PL, planChanged, planShown, planSend } from './plan.svelte';
import { peek, peekTrim } from './track.svelte';
import { toast, ui } from './ui.svelte';
import { shortName } from './util';

type Likes = { picks: AlikeRow[]; key: string | null; embedded: number; at: number; busy: boolean };
export const likes = $state<Record<DeckId, Likes>>({
  a: { picks: [], key: null, embedded: -1, at: 0, busy: false },
  b: { picks: [], key: null, embedded: -1, at: 0, busy: false },
});
let wasJourney = false;

/** The deck the picks above the library follow: the one playing (both: the
 * one started last), else the one followed before while it is loaded, else
 * one loaded. */
export const PK = $state({ from: null as DeckId | null });
const started = { a: 0, b: 0 }, was = { a: false, b: false };
let starts = 0;

export type Candidate = { id: number; name: string; bpm: number | null; camelot: string };

/** The first `n` tracks lined up to follow deck d's: on the journey's trail, else those that sound like it. */
export function nextOf(d: DeckId, n = 5): Candidate[] {
  const id = S()?.library?.decks[DECKS.indexOf(d)];
  if (id == null) return [];
  if (JY.on) {
    const at = JY.trail.indexOf(id);
    return (at >= 0 ? JY.trail.slice(at + 1, at + 1 + n) : []).map((pid) => {
      const r = JY.rows[pid];
      return { id: pid, name: JY.names[pid] || '…', bpm: r?.[2] ?? null, camelot: r?.[3] ?? '' };
    });
  }
  return likes[d].picks.slice(0, n).map(([pid, name, bpm, camelot]) => ({ id: pid, name: shortName(name), bpm, camelot }));
}

/** What can come in after deck `out`'s track, in order: the incoming deck's own (null), then the tracks lined up. */
export function pickList(out: DeckId): (number | null)[] {
  const s = S();
  if (!s) return [];
  const to = other(out), onTo = s.library?.decks[DECKS.indexOf(to)];
  const ids = nextOf(out).map((c) => c.id).filter((id) => id !== onTo);
  return s.decks[to].loaded ? [null, ...ids] : ids;
}

/** Rows show under deck d: the deck going out, while the other is free. */
export function rowsShown(d: DeckId): boolean {
  const s = S();
  if (!s) return false;
  return d === PL.out && s.decks[d].loaded && !s.decks[other(d)].playing && !!planShown() && nextOf(d).length > 0;
}

// Asked again as the deck's track, tempo, key or the other deck change;
// new classifications count too, every few seconds at most.
onState((s) => {
  for (const d of DECKS) {
    const p = s.decks[d].playing && s.decks[d].loaded;
    if (p && !was[d]) started[d] = ++starts;
    was[d] = p;
  }
  const on = DECKS.filter((d) => was[d]), loaded = DECKS.filter((d) => s.decks[d].loaded);
  const from = on.length ? on.reduce((x, y) => (started[y] > started[x] ? y : x)) : PK.from && loaded.includes(PK.from) ? PK.from : (loaded[0] ?? null);
  if (from !== PK.from) PK.from = from;
  const L = s.library;
  if (!L) return;
  if (JY.on) wasJourney = true;
  else {
    if (wasJourney) {
      wasJourney = false;
      likes.a.key = likes.b.key = null;
    }
    DECKS.forEach((d, j) => {
      const k = s.decks[d], lk = likes[d], id = L.decks[j], o = L.decks[1 - j];
      const tempo = k.loaded && k.bpm ? k.bpm * (1 + k.pitch) : 0;
      const key = JSON.stringify([id, tempo.toFixed(1), k.camelot, o, ui.match.join()]);
      const stale = key !== lk.key || (L.embedded !== lk.embedded && performance.now() - lk.at > 5000);
      if (!stale || lk.busy) return;
      Object.assign(lk, { key, embedded: L.embedded, at: performance.now() });
      if (id == null || !tempo) {
        lk.picks = [];
        return;
      }
      lk.busy = true;
      fetch(`/api/library/alike?i=${id}&bpm=${tempo.toFixed(2)}&key=${k.camelot}&n=16&on=${ui.match.join(',')}${o != null ? '&not=' + o : ''}`)
        .then((r) => (r.ok ? (r.json() as Promise<AlikeRow[]>) : []))
        .then((p) => {
          lk.picks = p;
        })
        .catch(() => {})
        .finally(() => (lk.busy = false));
    });
  }
  // The picks shown with their sections are looked at ahead; the one tried in Plan with its waveform.
  const rows = ui.view === 'plan' ? 5 : ui.picks === 'sections' ? 2 : 0;
  if (rows && rowsShown(PL.out)) for (const c of nextOf(PL.out, rows)) peek(c.id, false, c.camelot);
  if (PL.pick != null) {
    const c = nextOf(PL.out).find((x) => x.id === PL.pick);
    peek(PL.pick, true, c?.camelot);
  }
  peekTrim(new Set([PL.pick, ...DECKS.flatMap((d) => nextOf(d).map((c) => c.id))]));
});

/** A tap on a pick's section: track B and B's section. */
export function choose(d: DeckId, id: number, bar: number) {
  if (PL.pend) return;
  const onO = S()?.library?.decks[DECKS.indexOf(other(d))];
  // An armed plan takes another entry, not another track.
  if (S()?.plan && id !== onO) return toast('× the plan first');
  PL.pick = id === onO ? null : id;
  PL.entry = bar;
  PL.chosen = true;
  planChanged();
}

/** The pick onto the incoming deck, coming in where chosen; armed, if `arm`. */
export async function nextGo(arm: boolean) {
  const P = planShown();
  if (!P || PL.pend || P.state !== 'plan') return;
  if (PL.pick == null) {
    if (arm && P.inOk) planSend(P.at);
    return;
  }
  if (S()?.decks[P.to].playing) return toast(`${P.to.toUpperCase()} is playing`);
  PL.pend = { id: PL.pick, to: P.to, entry: PL.entry, arm, t: performance.now() };
  if (!(await loadTrack(PL.pend.id, P.to))) PL.pend = null;
}

/** ‹ › through the picks in Plan. */
export function stepPick(step: number) {
  const list = pickList(PL.out);
  if (list.length < 2) return;
  const id = list[(Math.max(0, list.indexOf(PL.pick)) + step + list.length) % list.length];
  PL.pick = id;
  PL.entry = 1;
  PL.chosen = true;
  planChanged();
}
