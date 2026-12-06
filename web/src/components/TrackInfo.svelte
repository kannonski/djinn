<script lang="ts">
  // The track drawer: its tempo, key, bars, moods and styles; what the
  // picks match on; the list filtered to tracks like it, or the track loaded.
  import { INFO, closeInfo, freeDeck, showLike } from '../lib/info.svelte';
  import { loadTrack } from '../lib/library.svelte';
  import { ASPECTS, toggleMatch, ui } from '../lib/ui.svelte';
  import { keyColor } from '../lib/util';
  import { DECKS, other } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { dim, drawer } from '../lib/motion';
  import Icon from './Icon.svelte';

  const t = $derived(INFO.t);
  // A track already on a deck goes onto the other one.
  const to = $derived.by(() => {
    const j = S()?.library?.decks.indexOf(INFO.id) ?? -1;
    return j >= 0 ? other(DECKS[j]) : freeDeck();
  });
  const FEELS: [string, string][] = [
    ['happy', 'happy'], ['sad', 'sad'], ['aggressive', 'aggressive'], ['relaxed', 'relaxed'],
    ['party', 'party'], ['bright', 'bright'], ['dance', 'dance'], ['voice', 'vocal'],
  ];
  // Its Camelot neighbours, those it mixes with marked: ±1 and the relative.
  const wheel = $derived.by(() => {
    const m = t ? /^(\d+)([AB])$/.exec(t.camelot) : null;
    if (!m) return [];
    const n = +m[1], l = m[2], w = (x: number) => `${((x + 23) % 12) + 1}${l}`;
    return [[w(n - 2), ''], [w(n - 1), 'mx'], [t!.camelot, 'on'], [w(n + 1), 'mx'], [w(n + 2), ''], [`${n}${l === 'A' ? 'B' : 'A'}`, 'mx']];
  });
  // Where it stands in the library on each feel, as its mood is read.
  const bars = $derived(t?.ranks ? FEELS.map(([k, l]) => [k, l, t.ranks![k] ?? 0] as const).sort((x, y) => y[2] - x[2]) : []);
  const turns = $derived(!!t?.ends && Math.abs(t.ends[1] - t.ends[0]) >= 0.01 * (t.bpm ?? 1));
  // Its tempo through the track, the one tempo as a line; a span of 2% at least.
  const curve = $derived.by(() => {
    const xs = t?.tempo, bpm = t?.bpm;
    if (!xs?.length || !bpm) return null;
    let lo = Math.min(bpm, ...xs), hi = Math.max(bpm, ...xs);
    const span = Math.max(hi - lo, bpm * 0.02);
    lo = (lo + hi) / 2 - span / 2;
    hi = lo + span;
    const y = (v: number) => (36 - ((v - lo) / (hi - lo)) * 32).toFixed(1);
    const d = xs.map((v, i) => `${i ? 'L' : 'M'}${((i / (xs.length - 1)) * 300).toFixed(1)} ${y(v)}`).join(' ');
    return { d, base: y(bpm) };
  });
  const listable = $derived(ui.match.some((a) => a !== 'sound'));
</script>

<svelte:window onkeydown={(e) => INFO.id != null && e.key === 'Escape' && closeInfo()} />

{#if INFO.id != null}
  <div class="sdim" role="presentation" onclick={closeInfo} transition:dim></div>
  <aside class="sset tinfo" aria-label="Track" transition:drawer>
    <div class="shead">
      <div class="tihd">
        <b>{t ? t.title || t.name : '…'}</b>
        <span>{t ? [t.artist, t.album, t.year || '', t.kbps === 'lossless' ? 'lossless' : t.kbps ? `${t.kbps} kb/s` : ''].filter(Boolean).join(' · ') : ''}</span>
      </div>
      <button class="sx" aria-label="Close" onclick={closeInfo}><Icon name="x" /></button>
    </div>
    {#if t}
      <div class="sbody">
        <div class="tikv">
          <div><span>BPM</span><b>{t.bpm?.toFixed(1) ?? '–'}</b><em>{turns ? `${t.ends![0].toFixed(1)} → ${t.ends![1].toFixed(1)}` : ''}</em></div>
          <div><span>Key</span><b style:color={keyColor(t.camelot)}>{t.camelot || '–'}</b><em>{t.key}</em></div>
          <div>
            <span>Beats</span><b>{t.meter ? `${t.meter}/4` : '–'}</b>
            <em class:near={t.steady === false}>{t.steady == null ? '' : t.steady ? 'steady' : `drifts ${((t.drift ?? 0) * 100).toFixed(1)}%`}</em>
          </div>
        </div>
        {#if curve}
          <svg class="ticurve" viewBox="0 0 300 40" preserveAspectRatio="none" aria-hidden="true">
            <path class="base" d="M0 {curve.base} H300" /><path d={curve.d} />
          </svg>
        {/if}
        {#if wheel.length}
          <div class="tiwheel">{#each wheel as [c, cls]}<i class={cls}>{c}</i>{/each}</div>
        {/if}

        <h3>Moods</h3>
        {#if bars.length}
          <div class="tibars">
            {#each bars as [k, label, v]}
              <span>{label}</span><i><b class:hi={k === t.mood} style:width="{(v * 100).toFixed(0)}%"></b></i><em title="{label} {t.feels?.[k]?.toFixed(2)}">{(v * 100).toFixed(0)}%</em>
            {/each}
          </div>
        {:else}
          <p class="tidim">not known yet</p>
        {/if}

        <h3>Styles{t.energy ? ` · energy ${t.energy}` : ''}</h3>
        <div class="tistyles">
          {#each t.styles as [l, sc]}
            <span class="st s{sc >= 0.6 ? 3 : sc >= 0.4 ? 2 : 1}" title={sc.toFixed(2)}>{l.split('---').pop()}</span>
          {:else}
            <p class="tidim">not known yet</p>
          {/each}
        </div>

        <h3>Picks like this on</h3>
        <div class="timatch">
          {#each ASPECTS as a}<button class:on={ui.match.includes(a)} onclick={() => toggleMatch(a)}>{a === 'bpm' ? 'BPM' : a}</button>{/each}
        </div>
        <div class="titwo">
          <button class="tib" disabled={!listable} onclick={() => showLike(t!, ui.match)}>Show in the list</button>
          <button class="tib pri" onclick={() => (loadTrack(t!.id, to), closeInfo())}>Load on {to.toUpperCase()}</button>
        </div>
      </div>
    {/if}
  </aside>
{/if}
