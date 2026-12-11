<script lang="ts">
  // The levels: the master clipping, else the next track off the one playing, else ok.
  import type { DeckId } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { spent } from '../lib/conduct.svelte';
  import { clamp } from '../lib/util';

  let { out, to }: { out: DeckId; to: DeckId } = $props();
  const db = (g: number) => 20 * Math.log10(Math.max(g, 1e-6));
  const fmt = (x: number) => `${x > 0 ? '+' : '−'}${Math.abs(x).toFixed(1)} dB`;
  const T = (d: DeckId) => d.toUpperCase();

  // The soft clip starts at 0.95 of full scale.
  const KNEE = 0.95;
  // The engine holds its peak 3 s: no second cut until it has let go.
  let cutAt = $state(-Infinity);

  const light = $derived.by(() => {
    const s = S();
    const ko = s?.decks[out], kn = s?.decks[to];
    if (!s || !ko?.playing) return null;
    const hot = s.levels.hot ?? 0;
    if (hot > 1) {
      if (performance.now() - cutAt < 3500) return { tone: 'warn', text: 'Master turned down' };
      const cut = Math.max(1, Math.ceil(db(hot / KNEE)));
      const go = () => {
        send({ type: 'master', value: s.master * 10 ** (-cut / 20) });
        cutAt = performance.now();
      };
      return { tone: 'bad', text: `Master clipping · ${db(hot).toFixed(1)} dB over`, act: `Master −${cut} dB`, go };
    }
    const cued = !!kn?.loaded && !kn.playing && !spent(to) && s.plan?.state !== 'running';
    if (cued && kn!.lufs != null && ko.lufs != null) {
      const gap = kn!.lufs + db(kn!.trim) - (ko.lufs + db(ko.trim));
      if (!s.level_match && Math.abs(gap) > 1.5) {
        const trim = clamp(kn!.trim * 10 ** (-gap / 20), 0, 2);
        return { tone: 'warn', text: `${T(to)} ${Math.abs(gap).toFixed(1)} dB ${gap > 0 ? 'louder' : 'quieter'} than ${T(out)}`, act: 'Match', go: () => send({ type: 'trim', deck: to, value: trim }) };
      }
      if (s.level_match && Math.abs(db(kn!.trim)) >= 0.5) return { tone: 'ok', text: `Levels ok · ${T(to)} trimmed ${fmt(db(kn!.trim))}` };
    }
    return { tone: 'ok', text: 'Levels ok' };
  });
</script>

{#if light}
  <div class="pn-lv {light.tone}" role="status">
    <i aria-hidden="true"></i>
    <span>{light.text}</span>
    {#if light.act}<button onclick={light.go}>{light.act}</button>{/if}
  </div>
{/if}
