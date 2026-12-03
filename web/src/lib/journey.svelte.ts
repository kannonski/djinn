// Journey: from the track playing, the tracks to go to next on the course
// set on top; picking one goes on from it. The trail is the way picked so far.
import type { JourneyJson, JourneyRow } from './protocol';
import { S, onState } from './live.svelte';
import { LIB, reference } from './library.svelte';
import { shortName, store, stored } from './util';

// [param, label, [value, face], free]: a free one taps off to "any".
export const COURSE: [string, string, [string, string][], boolean][] = [
  ['energy', 'Energy', [['up', '▲'], ['keep', '='], ['down', '▼']], true],
  ['tempo', 'Tempo', [['up', '▲'], ['keep', '='], ['down', '▼']], true],
  ['key', 'Key', [['mix', '≈'], ['up', '+1'], ['any', 'any']], false],
  ['style', 'Style', [['stay', 'stay'], ['drift', 'drift'], ['jump', 'jump']], true],
  ['fresh', 'Fresh', [['any', 'any'], ['new', 'new'], ['known', 'known']], false],
  ['era', 'Era', [['down', 'older'], ['keep', 'same'], ['up', 'newer']], true],
  ['from', 'From', [['any', 'any'], ['artist', 'artist'], ['label', 'label']], false],
  ['vocals', 'Vocals', [['inst', 'inst'], ['vocal', 'vocal']], true],
  ['tone', 'Tone', [['down', 'dark'], ['keep', 'same'], ['up', 'bright']], true],
  ['dance', 'Dance', [['up', '▲'], ['keep', '='], ['down', '▼']], true],
  ['mood', 'Mood', [['happy', 'happy'], ['sad', 'sad'], ['aggressive', 'hard'], ['relaxed', 'chill'], ['party', 'party']], true],
  ['n', 'Picks', [['5', '5'], ['8', '8'], ['12', '12']], false],
];
const COURSE0 = { energy: 'keep', tempo: 'keep', key: 'mix', style: 'stay', fresh: 'any', era: 'any', from: 'any', vocals: 'any', tone: 'any', dance: 'any', mood: 'any', n: '5' };

export const JY = $state({
  on: stored('djinn.mode', false, (s) => s === 'journey'),
  trail: [] as number[],
  course: { ...COURSE0, ...stored<Record<string, string>>('djinn.course', {}) } as Record<string, string>,
  data: null as JourneyJson | null,
  /** Each track met: its title, and its row. */
  names: {} as Record<number, string>,
  rows: {} as Record<number, JourneyRow>,
});
let busy = false, again = false, key = '', gen = -1, fetchedAt = 0, playing: number | null = null;

/** A row's [artist, title]: its tags', else from "Artist - Title". */
export function jyName(r: JourneyRow): [string, string] {
  if (r[7]) return [r[8] || '', r[7]];
  const s = shortName(r[1]), k = s.indexOf(' - ');
  return k > 0 ? [s.slice(0, k), s.slice(k + 3)] : ['', s];
}

export function jyShow(on: boolean) {
  JY.on = on;
  store('djinn.mode', on ? 'journey' : 'library');
  if (on) jyState(true);
}

export function setCourse(p: string, v: string, free: boolean) {
  JY.course[p] = free && JY.course[p] === v ? 'any' : v;
  store('djinn.course', JSON.stringify(JY.course));
  jyState();
}

export function jyState(force = false) {
  const L = S()?.library;
  if (!JY.on || !L) return;
  const ref = reference(), now = ref ? L.decks[ref.j] : null;
  if (now != null && now !== playing) {
    const at = JY.trail.indexOf(now);
    JY.trail = at >= 0 ? JY.trail.slice(at) : [now];
  }
  playing = now ?? playing;
  if (!JY.trail.length) {
    const t = L.decks.find((x) => x != null) ?? LIB.cursor;
    if (t != null) JY.trail = [t];
  }
  const k = JSON.stringify([JY.trail, JY.course, L.decks, L.lists]);
  if (force || k !== key || (L.gen !== gen && performance.now() - fetchedAt > 3000)) {
    key = k;
    gen = L.gen;
    jyFetch();
  }
}

function jyFetch() {
  if (busy) return void (again = true);
  const root = JY.trail.at(-1);
  if (root == null) return void (JY.data = null);
  const k = key;
  busy = true;
  again = false;
  fetchedAt = performance.now();
  const c = Object.entries(JY.course).filter(([, v]) => v !== 'any').map(([p, v]) => `&${p}=${v}`).join('');
  fetch(`/api/journey?i=${root}${c}&not=${JY.trail.slice(0, -1).join(',')}`)
    .then((r) => (r.ok ? (r.json() as Promise<JourneyJson>) : null))
    .then((j) => {
      if (k !== key) return;
      JY.data = j;
      for (const r of [j?.root, ...(j?.picks || [])]) if (r) (JY.names[r[0]] = jyName(r)[1]), (JY.rows[r[0]] = r);
    })
    .catch(() => {})
    .finally(() => {
      busy = false;
      if (again || k !== key) jyFetch();
    });
}

/** Back along the trail to its `k`th track. */
export function trailTo(k: number) {
  JY.trail = JY.trail.slice(0, k + 1);
  jyState(true);
}
export function trailPush(id: number) {
  JY.trail.push(id);
  jyState(true);
}

onState(() => jyState());
