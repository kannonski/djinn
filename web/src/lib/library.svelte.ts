// The library: the engine filters and sorts; the list holds only the rows
// it shows, fetched as it scrolls, so a library of any size stays light.
// And the tree beside it: the library, its history, gigs and crates.
import type { DeckId, LibRow, LibWindow, List, ListsJson, SourcesJson, WordsJson } from './protocol';
import { DECKS } from './protocol';
import { S, live, onState } from './live.svelte';
import { setDig, toast } from './ui.svelte';
import { store, stored } from './util';

export const LIB = $state({
  /** The list shown (a gig, crate or history), null for the whole library. */
  list: null as number | null,
  /** One source's tracks: '' the folder's, else a server's name; null all. */
  src: null as string | null,
  /** A crate made from the search box's words, shown till kept or left. */
  plan: null as (Omit<WordsJson, 'picks'> & { gen: number; energy: number[] }) | null,
  q: '',
  sort: 'i',
  desc: false,
  /** Every row's height, measured once. */
  H: 33,
  sized: false,
  win: null as (LibWindow & { key: string }) | null,
  /** The rows of the tracks on the decks. */
  deckRows: [null, null] as [LibRow | null, LibRow | null],
  cursor: null as number | null,
  /** Journey shows instead: the knobs walk its picks, not these rows. */
  journey: false,
  /** A row to scroll to, once. */
  reveal: null as number | null,
  // The list's box, as it scrolls.
  scrollTop: 0,
  viewH: 0,
});

let busy = false, again = false, gen = -1, fetchedAt = 0, cursorSeen: number | null | undefined = undefined;
const key = () => JSON.stringify([LIB.list, LIB.src, LIB.plan?.gen, LIB.q, LIB.sort, LIB.desc]);

/** The rows the list shows: [first, how many]. */
export const shown = (): [number, number] => [Math.max(0, Math.floor(LIB.scrollTop / LIB.H)), Math.ceil(LIB.viewH / LIB.H) + 1];

/** One fetch at a time; the latest wish goes next. */
export function libFetch() {
  if (busy) return void (again = true);
  const [first, n] = shown(), from = Math.max(0, first - 40), k = key();
  busy = true;
  again = false;
  fetchedAt = performance.now();
  const scope = LIB.plan ? '&plan=1' : LIB.list != null ? '&list=' + LIB.list : LIB.src != null ? '&src=' + encodeURIComponent(LIB.src) : '';
  fetch(`/api/library?q=${LIB.plan ? '' : encodeURIComponent(LIB.q)}&sort=${LIB.sort}&desc=${+LIB.desc}&from=${from}&n=${n + 80}${scope}${LIB.journey ? '&walk=0' : ''}`)
    .then((r) => r.json() as Promise<LibWindow>)
    .then((j) => {
      if (k !== key()) return;
      LIB.win = { ...j, key: k };
      LIB.deckRows = j.decks;
    })
    .catch(() => {})
    .finally(() => {
      busy = false;
      if (again || k !== key()) libFetch();
    });
}

/** A new query: from the top. */
export function libQuery() {
  LIB.scrollTop = 0;
  LIB.reveal = 0;
  libFetch();
}

// ═══ crates from words ═════════════════════════════
let planGen = 0;
/** The search box's words as a crate, shown in the list. */
export async function wordsCrate() {
  const t = LIB.q.trim();
  if (!t) return;
  const r = await fetch(`/api/words?t=${encodeURIComponent(t)}`);
  if (!r.ok) return toast(await r.text());
  const { picks, ...j } = (await r.json()) as WordsJson;
  LIB.list = null;
  LIB.plan = { ...j, gen: ++planGen, energy: picks.map((x) => x[4]) };
  libQuery();
}
export function leavePlan() {
  if (!LIB.plan) return;
  LIB.plan = null;
  libQuery();
}
/** The crate shown, kept by the words' name; then shown as kept. */
export async function keepCrate() {
  if (!LIB.plan) return;
  const r = await fetch('/api/words/keep', { method: 'POST', body: JSON.stringify({ name: LIB.plan.name }) });
  if (!r.ok) return toast(await r.text());
  const { id } = (await r.json()) as { id: number };
  LIB.plan = null;
  LIB.q = '';
  LIB.list = id;
  libQuery();
}

// The cursor moved by the Rane's browse knob, not by loading from here.
let loadedAt = 0;
export async function loadTrack(id: number, d?: DeckId) {
  if (d) loadedAt = performance.now();
  const r = await fetch(`/api/library?i=${id}${d ? '&deck=' + d : ''}`, { method: 'POST' });
  if (!r.ok) toast(await r.text());
  return r.ok;
}

/** The deck to mix into: the one playing; both, the one not synced. */
export function reference() {
  const s = S();
  if (!s) return null;
  const ks = DECKS.map((d, j) => ({ k: s.decks[d], j })).filter(({ k }) => k.loaded && k.playing && k.bpm);
  const x = ks.find(({ k }) => !k.sync) || ks[0];
  return x ? { bpm: x.k.bpm * (1 + x.k.pitch), camelot: x.k.camelot, j: x.j } : null;
}

// ═══ tree ══════════════════════════════════════════
export const TREE = $state({
  lists: [] as List[],
  keeps: true,
  shut: stored<Record<string, boolean>>('djinn.shut', { history: true }),
  /** A list being named. */
  edit: null as { kind: string; id: number | null } | null,
  /** A list asked to delete: tapped once more, it goes. */
  arm: null as number | null,
});
let treeGen = -1, armTimer = 0;

export const listOf = (id: number) => TREE.lists.find((x) => x.id === id);
const DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
const dd = (n: number) => String(n).padStart(2, '0');
const night = (t: number) => {
  const d = new Date(t * 1000);
  return `${DAYS[d.getDay()]} ${dd(d.getDate())}/${dd(d.getMonth() + 1)}`;
};
export const listName = (x: List) => (x.kind === 'history' ? night(x.first) : x.name);

export async function listChange(body: object) {
  const r = await fetch('/api/lists', { method: 'POST', body: JSON.stringify(body) });
  if (!r.ok && r.status !== 409) toast(await r.text());
  return r;
}

function treeFetch() {
  fetch('/api/lists')
    .then((r) => r.json() as Promise<ListsJson>)
    .then((j) => {
      TREE.lists = j.lists;
      TREE.keeps = j.keeps;
      if (LIB.list != null && !listOf(LIB.list)) {
        LIB.list = null;
        libQuery();
      } else if (LIB.list != null) libFetch();
    })
    .catch(() => {});
}

export function toggleFolder(kind: string) {
  TREE.shut[kind] = !TREE.shut[kind];
  store('djinn.shut', JSON.stringify(TREE.shut));
}
export function showList(id: number | null) {
  if (LIB.list === id && LIB.src == null && !LIB.plan) return;
  LIB.plan = null;
  LIB.list = id;
  LIB.src = null;
  libQuery();
}
/** Only the folder's tracks (''), or a server's. */
export function showSource(src: string) {
  if (LIB.src === src && !LIB.plan) return;
  LIB.plan = null;
  LIB.list = null;
  LIB.src = src;
  libQuery();
}

// ═══ sources ═══════════════════════════════════════
export const SRC = $state<SourcesJson>({ folder: null, servers: [] });
let srcTotal = -1, srcAt = 0;
export async function sourcesFetch() {
  srcAt = performance.now();
  const r = await fetch('/api/sources').catch(() => null);
  if (!r?.ok) return;
  const j = (await r.json()) as SourcesJson;
  SRC.folder = j.folder;
  SRC.servers = j.servers;
  if (LIB.src && !j.servers.some((x) => x.name === LIB.src)) showList(null);
}
/** Follows the server at `address`: null, or why not. */
export async function addServer(address: string, password: string) {
  const r = await fetch('/api/sources', { method: 'POST', body: JSON.stringify({ address, password }) }).catch(() => null);
  if (!r) return 'no answer';
  if (!r.ok) return await r.text();
  sourcesFetch();
  return null;
}
export async function showServer(name: string, shown: boolean) {
  const r = await fetch('/api/sources/show', { method: 'POST', body: JSON.stringify({ name, shown }) }).catch(() => null);
  if (r && !r.ok) toast(await r.text());
  sourcesFetch();
}
/** × on a list: once to ask, again within 3 s to delete. */
export function deleteTap(id: number) {
  clearTimeout(armTimer);
  if (TREE.arm !== id) {
    TREE.arm = id;
    armTimer = window.setTimeout(() => (TREE.arm = null), 3000);
    return;
  }
  TREE.arm = null;
  listChange({ op: 'delete', list: id });
}

let epochSeen = -1;
onState((s) => {
  const L = s.library;
  if (!L) return;
  if (live.epoch !== epochSeen) {
    epochSeen = live.epoch;
    LIB.win = null;
    treeGen = -1;
  }
  if (L.lists !== treeGen) {
    treeGen = L.lists;
    treeFetch();
  }
  // The counts as tracks come, and whether the servers answer.
  if (L.total !== srcTotal || performance.now() - srcAt > 10000) {
    srcTotal = L.total;
    sourcesFetch();
  }
  if (!LIB.win || (L.gen !== gen && performance.now() - fetchedAt > 500)) {
    gen = L.gen;
    libFetch();
  }
  if (L.cursor !== cursorSeen) {
    if (cursorSeen !== undefined && performance.now() - loadedAt > 2000) setDig(true);
    cursorSeen = L.cursor;
    LIB.cursor = L.cursor;
    if (L.row != null) LIB.reveal = L.row;
  }
});
