// The plan's lanes: on the outgoing track's bars, its lane, and the incoming
// track's below it, moved so B's section sits on the bar the plan starts
// on; each drawn as the plan will move its controls (plan.zig's `level`).
import type { Shown } from './plan.svelte';
import { VIEW_BARS } from './plan.svelte';
import { barBeat, LABEL_INK, phraseOf, secOf, type Track } from './track.svelte';
import { clamp } from './util';
import { bars4, offscreen, paint, planLayers, planLevel, shownMode, type Mode } from './wave';

/** The ruler, then each lane with its sections' names under it, then what moves. */
export const laneBox = (h: number) => {
  const R = 16, N = 18, G = 4, M = 16, lh = (h - R - M - 2 * N - G) / 2;
  return { lh, ya: R, yb: R + lh + N + G };
};

export function lanesImage(P: Shown, w: number, h: number, mode: Mode, wide: boolean): HTMLCanvasElement {
  const [c, ctx] = offscreen(w, h);
  const { lh, ya, yb } = laneBox(h);
  const v0 = P.v0, ppb = w / VIEW_BARS, X = (bar: number) => (bar - v0) * ppb, W = Math.ceil(w);
  const n = P.len * 4;
  ctx.fillStyle = '#0b0c0f';
  ctx.beginPath();
  ctx.roundRect(0, ya, w, lh, 6);
  ctx.roundRect(0, yb, w, lh, 6);
  ctx.fill();
  // bars, and phrases of eight
  for (let bar = Math.ceil(v0); bar <= v0 + VIEW_BARS; bar++) {
    const phrase = (bar - 1) % 8 === 0;
    if (!phrase && ppb < 8) continue;
    const x = Math.round(X(bar));
    ctx.fillStyle = phrase ? '#ffffff1a' : '#ffffff0a';
    ctx.fillRect(x, ya, 1, lh);
    ctx.fillRect(x, yb, 1, lh);
    if (phrase) {
      ctx.fillStyle = '#ffffff40';
      ctx.fillRect(x, ya - 5, 1, 4);
    }
  }
  const lane = (t: Track, inc: boolean, first: number, top: number) => {
    const t0 = secOf(t, barBeat(t, first)), t1 = secOf(t, barBeat(t, first + VIEW_BARS));
    const lv = (x: number) => planLevel(P.kind, inc, (v0 + (x + 0.5) / ppb - P.at) * 4, n);
    const L = planLayers(t, shownMode(t, mode), t0, (t1 - t0) / W, W, lv);
    if (!L) return;
    ctx.save();
    ctx.translate(0, top);
    paint(ctx, { hs: [L.ghost!], colors: ['#ffffff12'], op: 'source-over' }, W, lh / 2, lh / 2 - 2);
    paint(ctx, L, W, lh / 2, lh / 2 - 2);
    ctx.restore();
  };
  lane(P.A, false, v0, ya);
  if (P.inOk && P.B) lane(P.B, true, P.entry + v0 - P.at, yb);
  // not loaded yet
  if (P.peek) {
    ctx.strokeStyle = '#ffffff47';
    ctx.lineWidth = 1;
    ctx.setLineDash([4, 3]);
    ctx.beginPath();
    ctx.roundRect(0.5, yb + 0.5, w - 1, lh - 1, 6);
    ctx.stroke();
    ctx.setLineDash([]);
  }
  // each lane's sections under it, bright where the plan plays them
  ctx.font = '600 11px -apple-system, system-ui, sans-serif';
  ctx.textBaseline = 'top';
  ctx.textAlign = 'left';
  const names = (t: Track, shift: number, top: number, live0: number, live1: number) => {
    const secs = t.pads;
    if (!secs) return;
    const end = t.barsIn + 1;
    secs.forEach((s, i) => {
      const from = Math.max(v0, s.bar + shift), to = Math.min(v0 + VIEW_BARS, (secs[i + 1]?.bar ?? end) + shift);
      const x = X(from) + 1, sw = X(to) - x - 3;
      if (sw < 14) return;
      const live = to > live0 && from < live1;
      ctx.fillStyle = live ? '#ffffff40' : '#ffffff14';
      ctx.fillRect(x, top, sw, 1);
      const num = String(s.bar), nw = ctx.measureText(num).width;
      let tx = x;
      if (s.name && ctx.measureText(s.name).width + nw + 5 <= sw) {
        ctx.fillStyle = live ? LABEL_INK[s.name] : '#8b8c96';
        ctx.fillText(s.name, tx, top + 1);
        tx += ctx.measureText(s.name).width + 5;
      }
      if (tx - x + nw > sw) return;
      ctx.fillStyle = live ? '#9b9ca6' : '#5c5d66';
      ctx.fillText(num, tx, top + 1);
    });
  };
  const aStop = P.kind === 'cut' || P.kind === 'echo' ? P.at : P.at + P.len;
  names(P.A, 0, ya + lh + 6, -Infinity, aStop);
  if (P.inOk && P.B) names(P.B, P.at - P.entry, yb + lh + 6, P.at, Infinity);
  // the overlap
  const pre = P.kind === 'echo' ? 0.25 : 0;
  const ox = X(P.at - pre), ow = X(P.at + Math.max(P.len, 0.5)) - ox;
  ctx.beginPath();
  ctx.roundRect(ox, ya - 4, ow, yb + lh - ya + 8, 6);
  ctx.fillStyle = P.state === 'plan' ? '#ffb02012' : P.state === 'armed' ? '#ffb0201a' : '#ffb02024';
  ctx.fill();
  ctx.strokeStyle = P.state === 'plan' ? '#ffb02099' : '#ffb020';
  ctx.lineWidth = P.state === 'plan' ? 1 : 1.5;
  ctx.setLineDash(P.state === 'plan' ? [4, 3] : []);
  ctx.stroke();
  ctx.setLineDash([]);
  // what moves where
  const marks: [number, string][] = [];
  if (P.kind === 'blend') marks.push([P.at + bars4(n / 2) / 4, 'low ⇄']);
  if (P.kind === 'stems') {
    const q = bars4(n / 4) / 4;
    marks.push([P.at, 'drums'], [P.at + q, 'bass'], [P.at + 3 * q, 'vox']);
  }
  if (P.kind === 'echo') marks.push([P.at - 0.25, 'echo']);
  if (P.kind === 'cut') marks.push([P.at, 'cut']);
  ctx.font = '600 11px -apple-system, system-ui, sans-serif';
  ctx.textAlign = 'center';
  ctx.textBaseline = 'alphabetic';
  for (const [bar, text] of marks) {
    const x = Math.round(X(bar)) + 0.5;
    ctx.strokeStyle = '#ececf0b3';
    ctx.setLineDash([3, 3]);
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(x, ya);
    ctx.lineTo(x, yb + lh);
    ctx.stroke();
    ctx.setLineDash([]);
    ctx.fillStyle = '#ececf0';
    ctx.fillText(text, clamp(x, 22, w - 22), h - 3);
  }
  // the outgoing track's bar numbers, the start's lit
  ctx.textAlign = 'left';
  ctx.textBaseline = 'top';
  ctx.font = '11px -apple-system, system-ui, sans-serif';
  const every = ppb * 8 >= 56 ? 8 : 16;
  for (let bar = phraseOf(Math.ceil(v0)); bar < v0 + VIEW_BARS - 4; bar += 8) {
    if ((bar - 1) % every !== 0 || Math.abs(X(bar) - X(P.at)) < 34 || X(bar) < 2) continue;
    ctx.fillStyle = '#9b9ca6';
    ctx.fillText(String(bar), X(bar) + 3, 1);
  }
  ctx.font = '700 11px -apple-system, system-ui, sans-serif';
  ctx.fillStyle = '#ffc65c';
  ctx.fillText(String(P.at), X(P.at) + 3, 1);
  // whose lane, and B's bar on the start
  ctx.font = '800 11px -apple-system, system-ui, sans-serif';
  ctx.textAlign = 'center';
  ctx.textBaseline = 'middle';
  for (const [d, y] of [[P.out, ya], [P.to, yb]] as const) {
    ctx.fillStyle = '#202127';
    ctx.beginPath();
    ctx.roundRect(4, y + 4, 18, 18, 5);
    ctx.fill();
    ctx.fillStyle = '#ececf0';
    ctx.fillText(d.toUpperCase(), 13, y + 13.5);
  }
  if (P.inOk) {
    const text = (wide && P.state !== 'running' ? '⇆ ' : '') + 'bar ' + P.entry;
    ctx.font = '700 11px -apple-system, system-ui, sans-serif';
    ctx.textAlign = 'left';
    const tw = ctx.measureText(text).width, px = clamp(X(P.at) + 4, 26, w - tw - 16);
    ctx.fillStyle = '#0e0f12d9';
    ctx.beginPath();
    ctx.roundRect(px, yb + 4, tw + 12, 18, 6);
    ctx.fill();
    ctx.fillStyle = '#ffc65c';
    ctx.fillText(text, px + 6, yb + 13.5);
  }
  return c;
}
