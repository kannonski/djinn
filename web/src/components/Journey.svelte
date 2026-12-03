<script lang="ts">
  import { DECKS } from '../lib/protocol';
  import type { JourneyRow } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { COURSE, JY, jyName, setCourse, trailPush, trailTo } from '../lib/journey.svelte';
  import { loadTrack } from '../lib/library.svelte';
  import { DRAG, dragArm } from '../lib/drag';
  import { bpmOff } from '../lib/util';

  const MOOD: Record<string, string> = { happy: 'happy', sad: 'sad', aggressive: 'hard', relaxed: 'chill', party: 'party' };
  const on = (id: number) => DECKS.filter((_, k) => S()?.library?.decks[k] === id);
  const feel = (r: JourneyRow) => [r[11] ? 'vocal' : '', r[12], MOOD[r[13]]].filter(Boolean);
</script>

{#snippet tags(id: number)}{#each on(id) as d}<span class="tag {d}">{d.toUpperCase()}</span>{/each}{/snippet}
{#snippet dots(e: number)}
  {#if e}<span class="dots" title="energy {e}/10">{#each Array.from({ length: 10 }, (_, k) => k) as k}<i class:on={k < e}></i>{/each}</span>{/if}
{/snippet}
{#snippet more(r: JourneyRow)}
  {#each feel(r) as x}<span class="jf">{x}</span>{/each}{#if r[9]}<span>{r[9]}</span>{/if}{#if r[10]}<span class="ja">{r[10]}</span>{/if}
{/snippet}

<div class="jy">
  <div class="cb">
    {#each COURSE as [p, label, vals, free]}
      <div class="cg">
        <span class="cl">{label}</span>
        {#each vals as [v, face]}<button class:on={JY.course[p] === v} onclick={() => setCourse(p, v, free)}>{face}</button>{/each}
      </div>
    {/each}
  </div>
  <div class="jy-trail">
    {#if JY.trail.length > 1}
      {#each JY.trail as id, k}
        {#if k}<span>›</span>{/if}
        <span class="jc" class:last={k === JY.trail.length - 1} role="button" tabindex="0" onclick={() => trailTo(k)} onkeydown={(e) => e.key === 'Enter' && trailTo(k)}>{@render tags(id)}{JY.names[id] || '…'}</span>
      {/each}
    {/if}
  </div>
  <div class="jy-fan">
    <div>
      {#if JY.data?.root}
        {@const r = JY.data.root}
        {@const [artist, title] = jyName(r)}
        <div class="jr">
          <div class="jt">{@render tags(r[0])}{title}</div>
          <div class="ja">{artist}</div>
          <div class="jm">{r[2] ?? '…'} · {r[3] || '–'} {@render dots(r[4])}</div>
          <div class="jm">{#if r[5]}<span class="jst">{r[5]}</span>{/if}{@render more(r)}</div>
        </div>
      {/if}
    </div>
    <div class="jy-picks">
      {#if !JY.data?.root}
        <div class="jy-none">♫</div>
      {:else if JY.data.picks.length}
        {@const bpm = JY.data.root[2]}
        {#each JY.data.picks as p (p[0])}
          {@const [pa, pt] = jyName(p)}
          {@const off = p[2] && bpm ? bpmOff(p[2], bpm) : null}
          <div
            class="jb"
            class:off={p[6].length > 0}
            role="button"
            tabindex="0"
            onclick={() => !DRAG.dropped && trailPush(p[0])}
            onkeydown={(e) => e.key === 'Enter' && trailPush(p[0])}
            onpointerdown={(e) => !(e.target as Element).closest('button') && dragArm(e, p[0], pt)}
          >
            <div class="jx">
              <div class="jt">{@render tags(p[0])}{pt}<span class="ja">{pa}</span></div>
              <div class="jm">
                {p[2] ?? '…'}{#if off != null && Math.abs(off) >= 0.005}<small>{off >= 0 ? '+' : ''}{(off * 100).toFixed(1)}%</small>{/if} ·
                <span class:clash={p[6].includes('key')}>{p[3] || '–'}</span>
                {@render dots(p[4])}{#if p[5]}<span class="jst">{p[5]}</span>{/if}{@render more(p)}{#each p[6] as m}<span class="jmiss">≠ {m}</span>{/each}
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
