<script lang="ts">
  // Next: where the night goes from the track playing, and the tracks that
  // take it there. A tap lines one up on the next deck.
  import type { JourneyRow } from '../lib/protocol';
  import { ALSO, GOS, JY, jyName, setCourse } from '../lib/journey.svelte';
  import { PH, lineUp, nextDeck, onDeck } from '../lib/conduct.svelte';
  import { bpmClass, bpmOff, keyColor, keyMatch } from '../lib/util';
  import Icon from './Icon.svelte';

  const MOOD: Record<string, string> = { happy: 'happy', sad: 'sad', aggressive: 'hard', relaxed: 'chill', party: 'party' };
  // Mixed out where the one before ends, in where the next starts.
  const starts = (r: JourneyRow) => r[13] ?? r[2];
  const ends = (r: JourneyRow) => r[14] ?? r[2];
  const root = $derived(JY.data?.root ?? null);
  const style = (s: string) => {
    const k = s.indexOf('---');
    return k < 0 ? s : s.slice(k + 3);
  };
</script>

<div class="px-go" role="group" aria-label="Where the night goes">
  {#each GOS as [go, face, shape]}
    <button class:on={JY.course.go === go} aria-pressed={JY.course.go === go} onclick={() => setCourse('go', go)}>
      <svg viewBox="0 0 64 30" aria-hidden="true"><path d={shape} /></svg>{face}
    </button>
  {/each}
</div>
<div class="px-also">
  {#each ALSO as [p, label, vals]}
    <div class="px-seg" role="group" aria-label={label}>
      <span>{label}</span>
      {#each vals as [v, face]}<button class:on={JY.course[p] === v} aria-pressed={JY.course[p] === v} onclick={() => setCourse(p, v)}>{face}</button>{/each}
    </div>
  {/each}
</div>

{#if root}
  {@const [, rt] = jyName(root)}
  <div class="px-from">After <b>{rt}</b><span>{ends(root) ?? '…'} · <i style:color={keyColor(root[3])}>{root[3] || '–'}</i></span></div>
  <p class="px-hint">A tap puts it on deck {nextDeck().toUpperCase()}, next.</p>
  <ul class="px-picks">
    {#each JY.data?.picks ?? [] as p (p[0])}
      {@const [artist, title] = jyName(p)}
      {@const a = starts(p)}
      {@const z = ends(root)}
      {@const off = a && z ? bpmOff(a, z) : null}
      {@const de = p[4] && root[4] ? p[4] - root[4] : 0}
      {@const d = onDeck(p[0])}
      <li>
        <button class="px-pick" class:on={!!d} onclick={() => lineUp(p[0], title)}>
          <span class="px-t">
            <b>{#if d}<span class="deck-tag">{d.toUpperCase()}</span>{/if}{title}</b>
            <small>{[artist, p[5] ? style(p[5]) : '', p[10] ? 'vocal' : '', MOOD[p[12]] ?? ''].filter(Boolean).join(' · ')}</small>
          </span>
          <span class="px-m">
            <span class="{bpmClass(off)}">{a ?? '…'}</span>
            <span class:ok={keyMatch(p[3], root[3])}>{p[3] || '–'}</span>
            {#if p[4] && root[4]}<b class="px-de" class:up={de > 0} class:down={de < 0}>{de > 0 ? `▲${de}` : de < 0 ? `▼${-de}` : '='}</b>{/if}
          </span>
        </button>
      </li>
    {:else}
      <li class="px-none">No track goes there from here. Try another way.</li>
    {/each}
  </ul>
{:else}
  <div class="pn-empty">
    <Icon name="route" />
    <p>The picks follow the track playing.</p>
    <button class="pn-cta" onclick={() => (PH.tab = 'lib')}>Pick a track to start</button>
  </div>
{/if}
