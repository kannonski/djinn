<script lang="ts">
  import { DECKS } from '../lib/protocol';
  import type { JourneyRow } from '../lib/protocol';
  import { S } from '../lib/live.svelte';
  import { ALSO, GOS, JY, jyName, setCourse, trailPush, trailTo } from '../lib/journey.svelte';
  import { loadTrack } from '../lib/library.svelte';
  import { DRAG, dragArm } from '../lib/drag';
  import { bpmOff, keyMatch } from '../lib/util';

  const MOOD: Record<string, string> = { happy: 'happy', sad: 'sad', aggressive: 'hard', relaxed: 'chill', party: 'party' };
  const on = (id: number) => DECKS.filter((_, k) => S()?.library?.decks[k] === id);
  const feel = (r: JourneyRow) => [r[10] ? 'vocal' : '', r[11], MOOD[r[12]]].filter(Boolean);
</script>

{#snippet tags(id: number)}{#each on(id) as d}<span class="tag {d}">{d.toUpperCase()}</span>{/each}{/snippet}
{#snippet dots(e: number, de = 0)}
  {#if e}<span class="dots" class:up={de > 0} class:down={de < 0} title="energy {e}/10">{#each Array.from({ length: 10 }, (_, k) => k) as k}<i class:on={k < e}></i>{/each}</span>{/if}
{/snippet}
{#snippet more(r: JourneyRow)}
  {#each feel(r) as x}<span class="jf">{x}</span>{/each}{#if r[8]}<span>{r[8]}</span>{/if}{#if r[9]}<span class="ja">{r[9]}</span>{/if}
{/snippet}

<div class="jy">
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
          <div class="jm">{r[2] ?? '…'} · {r[3] || '–'} {@render dots(r[4])}</div>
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
          {@const off = p[2] && root[2] ? bpmOff(p[2], root[2]) : null}
          {@const de = p[4] && root[4] ? p[4] - root[4] : 0}
          <div
            class="jb"
            role="button"
            tabindex="0"
            onclick={() => !DRAG.dropped && trailPush(p[0])}
            onkeydown={(e) => e.key === 'Enter' && trailPush(p[0])}
            onpointerdown={(e) => !(e.target as Element).closest('button') && dragArm(e, p[0], pt)}
          >
            <div class="jx">
              <div class="jt">{@render tags(p[0])}{pt}<span class="ja">{pa}</span></div>
              <div class="jm">
                {p[2] ?? '…'}{#if off != null && Math.abs(off) >= 0.005}<small class:far={Math.abs(off) > 0.03}>{off >= 0 ? '+' : ''}{(off * 100).toFixed(1)}%</small>{/if} ·
                <span class:mix={keyMatch(p[3], root[3])}>{p[3] || '–'}</span>
                {@render dots(p[4], de)}{#if p[4] && root[4]}<b class="jde" class:up={de > 0} class:down={de < 0}>{de > 0 ? `▲${de}` : de < 0 ? `▼${-de}` : '='}</b>{/if}
                {#if p[5]}<span class="jst">{p[5]}</span>{/if}{@render more(p)}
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
