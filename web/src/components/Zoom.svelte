<script lang="ts">
  // The scrolling view around the playhead: the waveform as the deck plays
  // it now, its loop, the beat grid over it (bars red where not of the
  // meter, the DJ's bar 1s flagged), its hot cues. Dragging it jogs through
  // the track.
  import type { DeckId } from '../lib/protocol';
  import { S, pos, send } from '../lib/live.svelte';
  import { beatAt, decks, secOf } from '../lib/track.svelte';
  import { clamp, lastAtOrBelow } from '../lib/util';
  import { ctx2d, DOUBT, drawCues, drawIdle, drawLoop, layers, ONE, paint, shownMode } from '../lib/wave';
  import { painter, ui } from '../lib/ui.svelte';

  // bare: the canvas alone, in a deck's lane.
  let { d, bare = false }: { d: DeckId; bare?: boolean } = $props();
  const SPAN = 10; // seconds shown
  let cv = $state<HTMLCanvasElement>();
  let jog: { x: number; p: number } | null = null;

  $effect(() =>
    painter(() => {
      if (!cv) return;
      const [ctx, w, h] = ctx2d(cv);
      if (!w || !h) return;
      ctx.clearRect(0, 0, w, h);
      const k = S()?.decks[d], t = decks[d];
      if (!k?.loaded || !t?.bands) return drawIdle(ctx, w, h);
      const p = pos(d), t0 = p - SPAN / 2, pps = w / SPAN;
      const L = layers(t, shownMode(t, ui.wave), t0, 1 / pps, Math.ceil(w), k);
      if (L) paint(ctx, L, Math.ceil(w), h / 2, h / 2 - 2);
      ctx.fillStyle = '#0b0c0f8c';
      ctx.fillRect(0, 0, w / 2, h);
      const X = (s: number) => Math.round((s - t0) * pps);
      drawLoop(ctx, k, p, X, h, true);
      const ones: number[] = [];
      const bt = t.beats;
      if (bt && bt.length > 1 && t.gridOk) {
        const dn = t.downs, m = t.meter;
        for (let i = Math.max(0, Math.floor(beatAt(t, t0) ?? 0)); i < bt.length && bt[i] <= t0 + SPAN; i++) {
          const j = lastAtOrBelow(dn, i), down = j >= 0 && dn[j] === i;
          const odd = down && j + 1 < dn.length && dn[j + 1] - i !== m;
          if (odd) {
            ctx.fillStyle = '#ff6b5c1f';
            ctx.fillRect(X(bt[i]), 0, X(bt[Math.min(dn[j + 1], bt.length - 1)]) - X(bt[i]), h);
          }
          ctx.fillStyle = odd ? DOUBT : down ? '#ffffff59' : '#ffffff1f';
          ctx.fillRect(X(bt[i]), 0, 1, h);
        }
        ctx.fillStyle = ONE;
        for (const b of t.ones) {
          const x = X(secOf(t, b));
          if (x < -12 || x > w + 2) continue;
          ones.push(x);
          ctx.fillRect(x - 1, 0, 2, h);
          ctx.beginPath();
          ctx.moveTo(x + 1, 0);
          ctx.lineTo(x + 10, 0);
          ctx.lineTo(x + 7, 4.5);
          ctx.lineTo(x + 10, 9);
          ctx.lineTo(x + 1, 9);
          ctx.fill();
        }
      }
      drawCues(ctx, k.hotcues_secs, X, w, h, true, ones);
      ctx.fillStyle = '#ffffff';
      ctx.fillRect(w / 2 - 1, 0, 2, h);
      ctx.fillRect(w / 2 - 5, 0, 10, 2);
      ctx.fillRect(w / 2 - 5, h - 2, 10, 2);
    }),
  );
</script>

{#snippet wave()}
  <canvas
    class="zoom"
    bind:this={cv}
    onpointerdown={(e) => {
      cv!.setPointerCapture(e.pointerId);
      jog = { x: e.clientX, p: pos(d) };
    }}
    onpointermove={(e) => {
      const k = S()?.decks[d];
      if (!jog || !k?.loaded) return;
      const dp = ((jog.x - e.clientX) / cv!.clientWidth) * SPAN;
      send({ type: 'seek', deck: d, secs: clamp(jog.p + dp, 0, k.duration_secs) });
    }}
    onpointerup={() => (jog = null)}
    onpointercancel={() => (jog = null)}
  ></canvas>
{/snippet}

{#if bare}
  {@render wave()}
{:else}
  <div class="wrow">
    <span class="deck-tag">{d.toUpperCase()}</span>
    {@render wave()}
  </div>
{/if}
