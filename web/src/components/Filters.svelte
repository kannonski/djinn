<script lang="ts">
  // The list's filters as controls: each one writes its word in the search.
  import { type Kind, withWord, wordCount, wordOf } from '../lib/info.svelte';
  import { LIB, libQuery } from '../lib/library.svelte';
  import { pop as popIn } from '../lib/motion';
  import Icon from './Icon.svelte';

  let pop = $state(false);
  let at = $state('');
  const n = $derived(wordCount(LIB.q));
  const SEGS: [Kind, string, string[]][] = [
    ['mood', 'Mood', ['happy', 'sad', 'aggressive', 'relaxed', 'party']],
    ['tone', 'Tone', ['dark', 'bright']],
    ['voice', 'Voice', ['vocal', 'inst']],
    ['beats', 'Meter', ['4/4', '3/4']],
    ['grid', 'Beats', ['steady', 'drifts']],
  ];
  const set = (k: Kind, v: string | null) => ((LIB.q = withWord(LIB.q, k, v)), libQuery());
  // An open end is written "a-" or "0-b".
  const range = (k: Kind) => (wordOf(LIB.q, k) ?? '').split('-').map((x, j) => (j === 0 && x === '0' ? '' : x));
  function setRange(k: Kind, j: 0 | 1, v: string) {
    const r = wordOf(LIB.q, k) === 'lossless' ? ['', ''] : range(k);
    r[j] = v.trim();
    const lo = r[0] ?? '', hi = r[1] ?? '';
    set(k, lo && hi ? `${lo}-${hi}` : lo ? `${lo}-` : hi ? `${k === 'energy' ? 1 : 0}-${hi}` : null);
  }
  const key = $derived(wordOf(LIB.q, 'key') ?? '');
  const lossless = $derived(wordOf(LIB.q, 'kbps') === 'lossless');
  const setKey = (v: string, mix: boolean) => set('key', v.trim() ? v.trim().toLowerCase().replace(/~$/, '') + (mix ? '~' : '') : null);
  function clear() {
    for (const k of ['bpm', 'key', 'energy', 'mood', 'tone', 'voice', 'beats', 'grid', 'kbps'] as Kind[]) LIB.q = withWord(LIB.q, k, null);
    libQuery();
  }
  function open(e: MouseEvent) {
    pop = !pop;
    if (!pop) return;
    const r = (e.currentTarget as HTMLElement).getBoundingClientRect(), w = Math.min(380, innerWidth - 16);
    const left = `left:${Math.max(8, Math.min(r.right - w, innerWidth - w - 8))}px;width:${w}px`;
    const below = innerHeight - r.bottom - 14, above = r.top - 14;
    at = below >= 420 || below >= above ? `${left};top:${r.bottom + 6}px;max-height:${below}px` : `${left};bottom:${innerHeight - r.top + 6}px;max-height:${above}px`;
  }
</script>

<svelte:window
  onpointerdown={(e) => pop && !(e.target as Element).closest('.fwrap') && (pop = false)}
  onkeydown={(e) => pop && e.key === 'Escape' && (pop = false)}
/>

<div class="fwrap">
  <button class="sty" class:on={n > 0} onclick={open}>Filters{#if n}<em>{n}</em>{/if}<Icon name="chevron-down" /></button>
  {#if pop}
    <div class="spop fpop" style={at} transition:popIn>
      <div class="fgrid">
        <span class="cl">BPM</span>
        <span class="frange">
          <input inputmode="decimal" placeholder="from" value={range('bpm')[0] ?? ''} onchange={(e) => setRange('bpm', 0, e.currentTarget.value)} />–
          <input inputmode="decimal" placeholder="to" value={range('bpm')[1] ?? ''} onchange={(e) => setRange('bpm', 1, e.currentTarget.value)} />
        </span>
        <span class="cl">Key</span>
        <span class="frange">
          <input placeholder="8a" value={key.replace(/~$/, '')} onchange={(e) => setKey(e.currentTarget.value, key.endsWith('~'))} />
          <button class="sty" class:on={key.endsWith('~')} disabled={!key} onclick={() => setKey(key, !key.endsWith('~'))}>and keys that mix</button>
        </span>
        {#each SEGS as [k, label, vs]}
          {@const cur = wordOf(LIB.q, k)}
          <span class="cl">{label}</span>
          <span class="spc">
            {#each vs as v}<button class="sty" class:on={cur === v} onclick={() => set(k, cur === v ? null : v)}>{v}</button>{/each}
          </span>
        {/each}
        <span class="cl">Energy</span>
        <span class="frange">
          <input inputmode="numeric" placeholder="1" value={range('energy')[0] ?? ''} onchange={(e) => setRange('energy', 0, e.currentTarget.value)} />–
          <input inputmode="numeric" placeholder="10" value={range('energy')[1] ?? ''} onchange={(e) => setRange('energy', 1, e.currentTarget.value)} />
        </span>
        <span class="cl">kb/s</span>
        <span class="frange">
          <input inputmode="numeric" placeholder="from" value={lossless ? '' : (range('kbps')[0] ?? '')} onchange={(e) => setRange('kbps', 0, e.currentTarget.value)} />–
          <input inputmode="numeric" placeholder="to" value={lossless ? '' : (range('kbps')[1] ?? '')} onchange={(e) => setRange('kbps', 1, e.currentTarget.value)} />
          <button class="sty" class:on={lossless} onclick={() => set('kbps', lossless ? null : 'lossless')}>lossless</button>
        </span>
      </div>
      <button class="sty fclear" disabled={!n} onclick={clear}>Clear the filters</button>
    </div>
  {/if}
</div>
