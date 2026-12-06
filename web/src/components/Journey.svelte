<script lang="ts">
  import { DECKS } from '../lib/protocol';
  import type { JourneyRow } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { ALSO, GOS, JY, jyName, loadStyles, setCourse, setStyle, trailPush, trailTo } from '../lib/journey.svelte';
  import { ui } from '../lib/ui.svelte';
  import { LIB, loadTrack } from '../lib/library.svelte';
  import { DRAG, dragArm } from '../lib/drag';
  import { bpmOff, keyMatch } from '../lib/util';
  import { dim, pop as popIn } from '../lib/motion';

  const MOOD: Record<string, string> = { happy: 'happy', sad: 'sad', aggressive: 'hard', relaxed: 'chill', party: 'party' };
  const on = (id: number) => DECKS.filter((_, k) => S()?.library?.decks[k] === id);
  const feel = (r: JourneyRow) => [r[10] ? 'vocal' : '', r[11], MOOD[r[12]]].filter(Boolean);
  // Mixed out where the one before ends, in where the next starts.
  const starts = (r: JourneyRow) => r[13] ?? r[2];
  const ends = (r: JourneyRow) => r[14] ?? r[2];
  const drifts = (r: JourneyRow) => r[13] != null && r[14] != null && Math.abs(r[14] / r[13] - 1) >= 0.01;

  // The style kept to, picked from the library's, by family.
  let pop = $state(false);
  let q = $state('');
  const sname = (l: string) => l.slice(l.indexOf('---') + 3);
  const fam = (l: string) => l.slice(0, Math.max(0, l.indexOf('---')));
  const fold = (s: string) => s.normalize('NFD').replace(/\p{M}/gu, '').toLowerCase();
  const count = $derived(new Map(JY.styles));
  const groups = $derived.by(() => {
    const f = fold(q.trim());
    const g = new Map<string, [string, number][]>();
    for (const x of JY.styles) {
      if (f && !fold(x[0].replace('---', ' ')).includes(f)) continue;
      const k = fam(x[0]);
      if (!g.has(k)) g.set(k, []);
      g.get(k)!.push(x);
    }
    return [...g].map(([k, xs]) => [k, f ? xs : xs.slice(0, 8)] as const);
  });
  const recent = $derived(JY.recent.filter((x) => count.has(x)));
  const style = $derived(JY.course.style ? sname(JY.course.style) : '');
  // Fixed, so the library's scrolling doesn't cut it: below the button, or above it near the bottom.
  let at = $state('');
  function openPop(e: MouseEvent) {
    pop = !pop;
    q = '';
    if (!pop) return;
    loadStyles();
    const r = (e.currentTarget as HTMLElement).getBoundingClientRect();
    const left = Math.max(8, Math.min(r.left, innerWidth - Math.min(430, innerWidth - 32) - 8));
    const below = innerHeight - r.bottom - 14, above = r.top - 14;
    at = below >= 300 || below >= above ? `left:${left}px;top:${r.bottom + 6}px;max-height:${Math.min(520, below)}px` : `left:${left}px;bottom:${innerHeight - r.top + 6}px;max-height:${Math.min(520, above)}px`;
  }
  const pick = (label: string) => (setStyle(label), (pop = false));
  const focus = (el: HTMLInputElement) => void (ui.wide && el.focus());
</script>

<svelte:window
  onpointerdown={(e) => pop && !(e.target as Element).closest('.jgost') && (pop = false)}
  onkeydown={(e) => pop && e.key === 'Escape' && (pop = false)}
/>

{#snippet tags(id: number)}{#each on(id) as d}<span class="tag {d}">{d.toUpperCase()}</span>{/each}{/snippet}
{#snippet dots(e: number, de = 0)}
  {#if e}<span class="dots" class:up={de > 0} class:down={de < 0} title="energy {e}/10">{#each Array.from({ length: 10 }, (_, k) => k) as k}<i class:on={k < e}></i>{/each}</span>{/if}
{/snippet}
{#snippet tempo(r: JourneyRow)}
  {#if drifts(r)}<span title="starts · ends">{r[13]}<span class="jto">→{r[14]}</span></span>{:else}{r[2] ?? '…'}{/if}
{/snippet}
{#snippet more(r: JourneyRow)}
  {#each feel(r) as x}<span class="jf">{x}</span>{/each}{#if r[8]}<span>{r[8]}</span>{/if}{#if r[9]}<span class="ja">{r[9]}</span>{/if}
{/snippet}

<div class="jy" in:dim|global>
  <div class="jgo">
    {#each GOS as [go, face, shape]}
      <button class:on={JY.course.go === go} onclick={() => setCourse('go', go)}>
        <svg viewBox="0 0 64 30" aria-hidden="true"><path d={shape} /></svg>{face}
      </button>
    {/each}
  </div>
  <div class="jalso">
    {#each ALSO as [p, label, vals]}
      <div class="cg">
        <span class="cl">{label}</span>
        <span class="jseg">{#each vals as [v, face]}<button class:on={JY.course[p] === v} onclick={() => setCourse(p, v)}>{face}</button>{/each}</span>
      </div>
    {/each}
    <div class="cg jgost">
      <span class="cl">Style</span>
      <button class="sty" class:on={!!style} onclick={openPop}>{style || 'any'} ▾</button>
      {#if pop}
        <div class="spop" style={at} transition:popIn>
          <label class="sps">
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M10.5 10.5m-6 0a6 6 0 1 0 12 0a6 6 0 1 0 -12 0 M15 15l5 5" /></svg>
            <input placeholder="style" bind:value={q} use:focus onkeydown={(e) => (e.stopPropagation(), e.key === 'Escape' && (pop = false))} />
          </label>
          {#if !q.trim()}
            <div class="spg">
              <span class="cl">Recent</span>
              <div class="spc">
                <button class="sty" class:on={!style} onclick={() => pick('')}>any</button>
                {#each recent as x}<button class="sty" class:on={x === JY.course.style} onclick={() => pick(x)}>{sname(x)}</button>{/each}
              </div>
            </div>
          {/if}
          {#each groups as [f, xs]}
            <div class="spg">
              <span class="cl">{f}</span>
              <div class="spc">
                {#each xs as [x, n]}<button class="sty" class:on={x === JY.course.style} onclick={() => pick(x)}>{sname(x)}<em>{n.toLocaleString()}</em></button>{/each}
              </div>
            </div>
          {:else}
            {#if JY.styles.length}<span class="jy-nost">–</span>{/if}
          {/each}
        </div>
      {/if}
    </div>
    <div class="jy-trail">
      {#if JY.trail.length > 1}
        {#each JY.trail as id, k}
          {#if k}<span>›</span>{/if}
          <span class="jc" class:last={k === JY.trail.length - 1} role="button" tabindex="0" onclick={() => trailTo(k)} onkeydown={(e) => e.key === 'Enter' && trailTo(k)}>{@render tags(id)}{JY.names[id] || '…'}</span>
        {/each}
      {/if}
    </div>
  </div>
  <div class="jy-fan">
    <div>
      {#if JY.data?.root}
        {@const r = JY.data.root}
        {@const [artist, title] = jyName(r)}
        <div class="jr">
          <div class="jt">{@render tags(r[0])}{title}</div>
          <div class="ja">{artist}</div>
          <div class="jm">{@render tempo(r)} · {r[3] || '–'} {@render dots(r[4])}</div>
          <div class="jm">{#if r[5]}<span class="jst">{r[5]}</span>{/if}{@render more(r)}</div>
        </div>
      {/if}
    </div>
    <div class="jy-picks">
      {#if !JY.data?.root}
        <div class="jy-none">♫</div>
      {:else if JY.data.picks.length}
        {@const root = JY.data.root}
        {#each JY.data.picks as p (p[0])}
          {@const [pa, pt] = jyName(p)}
          {@const a = starts(p)}
          {@const z = ends(root)}
          {@const off = a && z ? bpmOff(a, z) : null}
          {@const de = p[4] && root[4] ? p[4] - root[4] : 0}
          <div
            class="jb"
            class:cur={p[0] === LIB.cursor}
            role="button"
            tabindex="0"
            onclick={() => !DRAG.dropped && trailPush(p[0])}
            onkeydown={(e) => e.key === 'Enter' && trailPush(p[0])}
            onpointerdown={(e) => !(e.target as Element).closest('button') && dragArm(e, p[0], pt)}
          >
            <div class="jx">
              <div class="jt">{@render tags(p[0])}{pt}<span class="ja">{pa}</span></div>
              <div class="jm">
                {@render tempo(p)}{#if off != null && Math.abs(off) >= 0.005}<small class:far={Math.abs(off) > 0.03}>{off >= 0 ? '+' : ''}{(off * 100).toFixed(1)}%</small>{/if} ·
                <span class:mix={keyMatch(p[3], root[3])}>{p[3] || '–'}</span>
                {@render dots(p[4], de)}{#if p[4] && root[4]}<b class="jde" class:up={de > 0} class:down={de < 0}>{de > 0 ? `▲${de}` : de < 0 ? `▼${-de}` : '='}</b>{/if}
                {#if style || p[5]}<span class="jst">{style || p[5]}</span>{/if}{@render more(p)}
              </div>
            </div>
            <span class="jl">
              <button class="ld a" onclick={(e) => (e.stopPropagation(), loadTrack(p[0], 'a'))}>A</button><button class="ld b" onclick={(e) => (e.stopPropagation(), loadTrack(p[0], 'b'))}>B</button>
            </span>
          </div>
        {/each}
      {:else}
        <div class="jb none"><div class="jx">–</div></div>
      {/if}
    </div>
  </div>
</div>
