// Tonight, for the top line: the gig named for today, how long the history
// has run, and the energy of each track played.
import { S, onState } from './live.svelte';
import { TREE } from './library.svelte';

export const NIGHT = $state({
  first: null as number | null,
  last: null as number | null,
  energy: [] as number[],
  /** Seconds, ticking for the clock. */
  now: Date.now() / 1000,
});
let gen = -1;

/** The gig whose name has today's day/month, as "Venue 19/12". */
export function gigTonight(): string | null {
  const d = new Date(NIGHT.now * 1000);
  const re = new RegExp(`(^|\\D)0?${d.getDate()}[/.]0?${d.getMonth() + 1}(\\D|$)`);
  return TREE.lists.find((x) => x.kind === 'gig' && re.test(x.name))?.name ?? null;
}

/** Tonight's history, if one played within 6 hours. */
export const nightOn = () => NIGHT.first != null && NIGHT.last != null && NIGHT.now - NIGHT.last <= 6 * 3600;

/** How long tonight has played, as h:mm. */
export function nightPlayed() {
  const m = Math.floor((NIGHT.now - (NIGHT.first ?? NIGHT.now)) / 60);
  return `${Math.floor(m / 60)}:${String(m % 60).padStart(2, '0')}`;
}
export const clockNow = () => new Date(NIGHT.now * 1000).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', hour12: false });

function load() {
  fetch('/api/tonight')
    .then((r) => (r.ok ? r.json() : null))
    .then((j) => j && Object.assign(NIGHT, j))
    .catch(() => {});
}

onState(() => {
  const L = S()?.library;
  if (L && L.lists !== gen) (gen = L.lists), load();
});
setInterval(() => (NIGHT.now = Date.now() / 1000), 5000);
