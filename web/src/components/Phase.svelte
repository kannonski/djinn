<script lang="ts">
  // Deck B's beats against deck A's while both have a track, as the DJ
  // picked in Settings: rows scrolling past now, the bar's beats as boxes,
  // or a needle. + is B's beats coming after A's.
  import type { DeckId } from '../lib/protocol';
  import { S, pos } from '../lib/live.svelte';
  import { beatAt, decks, inMeter, secOf, type Track } from '../lib/track.svelte';
  import { lastAtOrBelow } from '../lib/util';
  import { ctx2d } from '../lib/wave';
  import { painter, ui } from '../lib/ui.svelte';

  const INK = { a: '#ffb020', b: '#4f8cff' };
  const OK_MS = 10;
  const both = $derived(!!(S()?.decks.a.loaded && S()?.decks.b.loaded && decks.a?.gridOk && decks.b?.gridOk));
  let cv = $state<HTMLCanvasElement>();
  let off = $state(0);

  type Now = { t: Track; p: number; b: number; rate: number; len: number; since: number };
  function now(d: DeckId): Now | null {
    const t = decks[d], k = S()?.decks[d];
    if (!t?.gridOk || !k) return null;
    const p = pos(d), b = beatAt(t, p);
    if (b === null) return null;
    const rate = 1 + (k.pitch || 0), i = Math.floor(b);
    return { t, p, b, rate, len: (secOf(t, i + 1) - secOf(t, i)) / rate, since: (p - secOf(t, i)) / rate };
  }
  const isDown = (t: Track, j: number) => {
    const dn = t.downs;
    return dn[lastAtOrBelow(dn, j)] === j;
  };

  function draw() {
    if (!cv) return;
    const [ctx, w, h] = ctx2d(cv);
    ctx.clearRect(0, 0, w, h);
    const a = now('a'), b = now('b');
    if (!a || !b) return;
    let o = a.since - b.since;
    o = ((((o + a.len / 2) % a.len) + a.len) % a.len) - a.len / 2;
    off = o * 1000;
    ({ rows, boxes, needle })[ui.phase](ctx, w, h, a, b, o);
  }

  function rows(ctx: CanvasRenderingContext2D, w: number, h: number, a: Now, b: Now) {
    const x0 = 14, pps = (w - x0 - 4) / (8 * a.len), half = h / 2;
    ctx.font = '700 9px system-ui';
    ctx.textBaseline = 'middle';
    ctx.fillStyle = '#9b9ca6';
    ctx.fillText('A', 1, half / 2);
    ctx.fillText('B', 1, half + half / 2);
    [a, b].forEach((x, r) => {
      const ink = r ? INK.b : INK.a, top = r * half;
      for (let j = Math.floor(x.b); j < x.b + 12; j++) {
        const at = x0 + ((secOf(x.t, j) - x.p) / x.rate) * pps;
        if (at < x0 - 2 || at > w) continue;
        const down = isDown(x.t, j);
        ctx.globalAlpha = down ? 1 : 0.55;
        ctx.fillStyle = ink;
        const hh = down ? half - 3 : half - 7;
        ctx.fillRect(at - (down ? 1.5 : 1), top + (half - hh) / 2, down ? 3 : 2, hh);
      }
    });
    ctx.globalAlpha = 1;
    ctx.fillStyle = '#ececf0';
    ctx.fillRect(x0 - 1, 0, 2, h);
  }

  function boxes(ctx: CanvasRenderingContext2D, w: number, h: number, a: Now, b: Now, o: number) {
    const m = a.t.meter, x0 = 14, gap = 3, bw = (w - x0 - gap * (m - 1)) / m, rh = h / 2 - 3;
    const ia = inMeter(a.t, a.b), ib = inMeter(b.t, b.b);
    if (!ia || !ib) return;
    ctx.font = '700 9px system-ui';
    ctx.textBaseline = 'middle';
    ctx.fillStyle = '#9b9ca6';
    ctx.fillText('A', 1, h / 4);
    ctx.fillText('B', 1, (3 * h) / 4);
    for (let r = 0; r < 2; r++)
      for (let j = 0; j < m; j++) {
        ctx.fillStyle = '#ffffff14';
        ctx.beginPath();
        ctx.roundRect(x0 + j * (bw + gap), r ? h / 2 + 2 : 1, bw, rh, 3);
        ctx.fill();
      }
    // A beat's length lit from `from`, in A's beats of the bar.
    const lit = (from: number, row: number, ink: string) => {
      ctx.fillStyle = ink;
      const y = row ? h / 2 + 2 : 1;
      let u = ((from % m) + m) % m, left = 1;
      while (left > 1e-6) {
        const box = Math.floor(u), end = Math.min(box + 1, u + left);
        ctx.fillRect(x0 + box * (bw + gap) + (u - box) * bw, y, (end - u) * bw, rh);
        left -= end - u;
        u = end >= m ? 0 : end;
      }
    };
    lit(Math.floor(ia.at), 0, INK.a);
    lit(Math.floor(ib.at) + o / a.len, 1, INK.b);
  }

  function needle(ctx: CanvasRenderingContext2D, w: number, h: number, a: Now, _b: Now, o: number) {
    const mid = w / 2, span = w / 2 - 4, at = mid + Math.max(-1, Math.min(1, o / (a.len / 2))) * span;
    ctx.fillStyle = '#ffffff14';
    ctx.fillRect(4, h / 2 - 5, w - 8, 10);
    ctx.fillStyle = '#34d39955';
    const ok = (OK_MS / 1000 / (a.len / 2)) * span;
    ctx.fillRect(mid - ok, h / 2 - 5, 2 * ok, 10);
    ctx.fillStyle = '#ffffff30';
    for (const q of [-1, -0.5, 0.5, 1]) ctx.fillRect(mid + q * span - 0.5, h / 2 - 3, 1, 6);
    ctx.fillStyle = Math.abs(o * 1000) <= OK_MS ? '#34d399' : INK.a;
    ctx.beginPath();
    ctx.roundRect(at - 2, 2, 4, h - 4, 2);
    ctx.fill();
  }

  $effect(() => {
    if (!cv || !both) return;
    void ui.phase;
    return painter(draw);
  });

  const ms = $derived(Math.round(off));
  // Three digits always, the sign too, so the readout keeps its width as it moves.
  const msText = $derived(`${ms > 0 ? '+' : ms < 0 ? '−' : '±'}${String(Math.min(999, Math.abs(ms))).padStart(3, '0')} ms`);
</script>

{#if both}
  <span class="tphase {ui.phase}" class:ok={Math.abs(ms) <= OK_MS}>
    <canvas bind:this={cv}></canvas>
    <span class="pv" class:ok={Math.abs(ms) <= OK_MS}
      >B <b>{msText}</b>{#if ui.phase === 'needle'}<i>{ms > 0 ? 'behind A' : ms < 0 ? 'ahead of A' : 'with A'}</i>{/if}</span
    >
  </span>
{/if}
