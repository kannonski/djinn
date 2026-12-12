<script lang="ts">
  import { DECKS, type DeckId, type PadMode, type TrackJson } from '../lib/protocol';
  import { S, pos, send } from '../lib/live.svelte';
  import { barBeat, beatAt, decks, inMeter, secOf, tookUpload } from '../lib/track.svelte';
  import { clamp, keyColor, mmss } from '../lib/util';
  import { ctx2d, DOUBT, drawCues, drawIdle, drawLoop, layers, offscreen, paint, shownMode } from '../lib/wave';
  import { painter, tick, ui } from '../lib/ui.svelte';
  import Pads from './Pads.svelte';
  import Loop from './Loop.svelte';
  import Zoom from './Zoom.svelte';
  import StemPads from './StemPads.svelte';
  import CuePads from './CuePads.svelte';
  import SoundPads from './SoundPads.svelte';
  import TechniquePads from './TechniquePads.svelte';
  import SectionLane from './SectionLane.svelte';
  import SectionMenu from './SectionMenu.svelte';
  import { openInfo } from '../lib/info.svelte';
  import Icon from './Icon.svelte';
  import type { IconName } from '../lib/icons';

  // card: under the waves; lane: in its own wave, beside its pads; strip: one line.
  let { d, look = 'card' }: { d: DeckId; look?: 'card' | 'lane' | 'strip' } = $props();
  const k = $derived(S()?.decks[d]);
  const t = $derived(decks[d]);
  const libId = $derived(k?.loaded ? S()?.library?.decks[DECKS.indexOf(d)] : null);
  let upload = $state<string | null>(null);
  // A server's track on its way, or why it did not come.
  const coming = $derived(k?.fetch && !k.fetch.failed ? (k.fetch.total ? k.fetch.got / k.fetch.total : 0) : null);
  const fetching = $derived(k?.fetch ? `☁ ${k.fetch.name} · ${k.fetch.failed || `${Math.round((coming ?? 0) * 100)}%`}` : null);
  // Cues in words, the rest drawn: the scratch a hand on the record in MOVES.
  const MODES: [PadMode, string, IconName | null][] = [['cues', 'CUES', null], ['sections', 'Sections', 'sections'], ['stems', 'Stems', 'stems'], ['scratch', 'Scratch sounds', 'scratch']];
  // An empty deck has only its cue pads and the scratch sounds to load.
  const mode = $derived(k?.loaded ? (k.pads === 'stems' && k.stems === 'unavailable' ? 'cues' : k.pads) : k?.pads === 'scratch' || k?.pads === 'techniques' ? 'scratch' : 'cues');
  // SCRATCH: the sounds to load; again, or with shift, the techniques (the Rane's SHIFT + SCRATCH).
  const next = (m: PadMode, shift: boolean): PadMode => (m !== 'scratch' ? m : mode === 'scratch' ? 'techniques' : mode === 'techniques' ? 'scratch' : shift ? 'techniques' : 'scratch');
  const lit = (m: PadMode) => mode === m || (m === 'scratch' && mode === 'techniques');
  const offered = (m: PadMode) => (k?.loaded ? m !== 'stems' || k.stems !== 'unavailable' : m === 'cues' || m === 'scratch');
  const pct = (p: number) => `${p < 0 ? '−' : '+'}${Math.abs(p * 100).toFixed(1)}%`;
  const keyName = (key: string | undefined) => (key || '').replace(/^([A-G])b/, '$1♭').replace('#', '♯');
  let over = $state(false);

  // ═══ the beat counter: a dot per beat of the meter, the one playing lit,
  // red through seyir's odd bars; a tap makes that beat bar 1 from there.
  const counter = $derived.by(() => {
    void tick.n;
    if (!k?.loaded || !t?.gridOk) return null;
    const b = beatAt(t, pos(d));
    const x = b === null ? null : inMeter(t, b);
    return x && b !== null ? { n: t.meter, on: Math.floor(x.at + 0.02) % t.meter, odd: x.odd, beat: b, at: x.at } : null;
  });
  function barOne(j: number) {
    const c = counter;
    if (c) send({ type: 'bar_one', deck: d, at: Math.round(c.beat - c.at) + j });
  }

  // ═══ the whole track, drawn once per size, track and look ═══
  let ovr = $state<HTMLCanvasElement>();
  let cache: { key: string; img: HTMLCanvasElement } | null = null;
  function overview(w: number, h: number): HTMLCanvasElement | null {
    const tr = t!, mode = shownMode(tr, ui.wave);
    const key = `${tr.key}|${w}|${h}|${devicePixelRatio}|${tr.gen}|${mode}`;
    if (cache?.key === key) return cache.img;
    const L = layers(tr, mode, 0, tr.duration / w, Math.ceil(w), null);
    if (!L) return null;
    const [c, x] = offscreen(w, h);
    paint(x, L, Math.ceil(w), h / 2, h / 2 - 1);
    cache = { key, img: c };
    return c;
  }
  $effect(() =>
    painter(() => {
      if (!ovr) return;
      const [ctx, w, h] = ctx2d(ovr);
      if (!w || !h) return;
      ctx.clearRect(0, 0, w, h);
      const kk = S()?.decks[d], tr = decks[d];
      const img = kk?.loaded && tr && tr.duration > 0 ? overview(w, h) : null;
      if (!img || !tr) return drawIdle(ctx, w, h);
      ctx.drawImage(img, 0, 0, w, h);
      const dur = tr.duration;
      // The section lane shows them, but for the strip.
      if (tr.pads && look === 'strip') {
        ctx.fillStyle = '#ffffffb3';
        for (const s of tr.pads.slice(1)) ctx.fillRect(Math.round((secOf(tr, barBeat(tr, s.bar)) / dur) * w), h - 7, 1, 7);
      }
      ctx.fillStyle = DOUBT;
      for (const [s0, s1] of tr.oddBars) {
        const x0 = (s0 / dur) * w;
        ctx.fillRect(x0, h - 3, Math.max(1.5, (s1 / dur) * w - x0), 3);
      }
      const p = pos(d);
      const x = (p / dur) * w;
      ctx.fillStyle = '#0b0c0fa6';
      ctx.fillRect(0, 0, x, h);
      drawLoop(ctx, kk!, p, (s) => (s / dur) * w, h, false);
      drawCues(ctx, kk!.hotcues_secs, (s) => (s / dur) * w, w, h, false);
      ctx.fillStyle = '#fff';
      ctx.fillRect(x - 1, 0, 2, h);
    }),
  );
  function seek(e: PointerEvent) {
    if (!k?.loaded) return;
    const r = (e.currentTarget as HTMLElement).getBoundingClientRect();
    send({ type: 'seek', deck: d, secs: clamp((e.clientX - r.left) / r.width, 0, 1) * k.duration_secs });
  }
  // The DJ's bar 1s on the overview: a tap takes one back.
  const pins = $derived(k?.loaded && t?.beats && t.duration > 0 ? t.ones.map((b) => ({ b, at: secOf(t, b) })) : []);

  // ═══ a file dropped on the deck ═══
  function uploadTo(file: File) {
    upload = `uploading ${file.name}`;
    const xhr = new XMLHttpRequest();
    xhr.open('POST', `/upload/${d}`);
    xhr.upload.onprogress = (e) => {
      upload = e.lengthComputable && e.loaded < e.total ? `uploading ${file.name} · ${Math.round((e.loaded / e.total) * 100)}%` : `analyzing ${file.name}…`;
    };
    xhr.onload = () => {
      if (xhr.status === 200) {
        upload = null;
        tookUpload(d, JSON.parse(xhr.responseText) as TrackJson);
      } else upload = `upload failed (${xhr.status})`;
    };
    xhr.onerror = () => (upload = 'upload failed');
    const fd = new FormData();
    fd.append('file', file);
    xhr.send(fd);
  }
</script>

{#snippet title()}
  <span class="deck-tag">{d.toUpperCase()}</span>
  <div class="tname" class:empty={!k?.loaded && !upload && !fetching} class:coming={coming != null} class:fail={!!k?.fetch?.failed} style:--p={coming}>{#if k?.loaded && k.reach && !upload && !fetching}<span class="cl" class:ok={k.reach === 3} title={k.reach === 3 ? 'Downloaded' : 'On a server'}><Icon name={k.reach === 3 ? 'cloud-check' : 'cloud'} /></span>{/if}{upload ?? fetching ?? (k?.loaded ? k.name : 'load a track')}</div>
  {#if libId != null && !upload}<button class="ibtn" aria-label="About this track" onclick={() => openInfo(libId)}>i</button>{/if}
{/snippet}
{#snippet numbers()}
  <div class="big">
    <div><b>{k?.bpm ? (k.bpm * (1 + k.pitch)).toFixed(1) : '–'}</b><em>BPM · {pct(k?.pitch ?? 0)}</em></div>
    <div><b style:color={keyColor(k?.camelot)}>{k?.camelot || '–'}</b><em>{keyName(k?.key)}</em></div>
  </div>
{/snippet}
{#snippet keylock()}
  <button class="dbtn hv" class:on={k?.keylock} aria-pressed={!!k?.keylock} aria-label="Key lock" title="Key lock" onclick={() => send({ type: 'keylock', deck: d, on: !k?.keylock })}
    ><Icon name="lock-keyhole" /></button
  >
{/snippet}
{#snippet beats()}
  <span class="bars" class:odd={counter?.odd} style="--acc:#ffb020" title="Beat of the bar; tap the one that should be 1">
    {#each Array.from({ length: counter?.n ?? 0 }, (_, j) => j) as j}
      <button class:on={counter?.on === j} aria-label="beat {j + 1}: make it bar 1" onclick={() => barOne(j)}></button>
    {/each}
  </span>
{/snippet}
{#snippet eject()}
  <button class="dbtn hv" disabled={!k?.loaded || k.playing} aria-label="Unload" title="Unload" onclick={() => send({ type: 'unload', deck: d })}
    ><Icon name="arrow-up-from-line" /></button
  >
{/snippet}
{#snippet whole(times: boolean)}
  <div class="ovw">
    <canvas class="ovr" bind:this={ovr} onpointerdown={seek}></canvas>
    <div class="pins">
      {#each pins as p (p.b)}
        <button style="left:{((p.at / t!.duration) * 100).toFixed(2)}%" aria-label="take back bar 1 at {mmss(p.at)}" onclick={() => send({ type: 'bar_one', deck: d, at: p.b, on: false })}>1</button>
      {/each}
    </div>
    {#if times}<div class="times"><span>{(void tick.n, mmss(pos(d)))}</span><span>{mmss(k?.duration_secs ?? 0)}</span></div>{/if}
  </div>
{/snippet}
{#snippet left()}
  <span class="ltm">{#if k?.loaded}{(void tick.n, mmss(pos(d)))}<b>−{mmss(Math.max(0, k.duration_secs - pos(d)))}</b>{/if}</span>
{/snippet}
{#snippet play()}
  <button class="play" class:on={k?.playing} disabled={!k?.loaded} aria-label={k?.playing ? 'Pause' : 'Play'} onclick={() => send({ type: k?.playing ? 'pause' : 'play', deck: d })}>
    <Icon name={k?.playing ? 'pause' : 'play'} />
  </button>
{/snippet}
{#snippet pads()}
  {#if k}
    <div class="pmode" role="group" aria-label="Pads">
      {#each MODES as [m, name, icon] (m)}
        {#if offered(m)}
          {@const moves = m === 'scratch' && mode === 'techniques'}
          {@const label = moves ? 'Moves' : name}
          <button
            class="pbtn"
            class:on={lit(m)}
            class:lit={m === 'scratch' && k.sound != null}
            aria-pressed={lit(m)}
            aria-label={label}
            title={m === 'scratch' ? `${label} · again: ${moves ? 'the sounds' : 'the moves'}` : label}
            onclick={(e) => send({ type: 'pad_mode', deck: d, pads: next(m, e.shiftKey) })}
            >{#if icon}<Icon name={moves ? 'hand' : icon} />{:else}{name}{/if}</button
          >
        {/if}
      {/each}
    </div>
  {/if}
  {#if mode === 'stems'}<StemPads {d} />{:else if mode === 'sections'}<Pads {d} />{:else if mode === 'scratch'}<SoundPads {d} />{:else if mode === 'techniques'}<TechniquePads {d} />{:else}<CuePads {d} />{/if}
{/snippet}

<section
  class="panel deck {look} deck-{d}"
  class:drag={over}
  style="grid-area:{d}"
  id="panel{d.toUpperCase()}"
  aria-label="Deck {d.toUpperCase()}"
  ondragover={(e) => {
    e.preventDefault();
    over = true;
  }}
  ondragleave={(e) => {
    if (!(e.currentTarget as HTMLElement).contains(e.relatedTarget as Node)) over = false;
  }}
  ondrop={(e) => {
    e.preventDefault();
    over = false;
    const f = e.dataTransfer?.files[0];
    if (f) uploadTo(f);
  }}
>
  {#if look === 'lane'}
    <div class="lh">
      <div class="lt">{@render title()}</div>
      <div class="lr">{@render numbers()}{@render left()}</div>
      <div class="lc">{@render play()}{@render beats()}{@render keylock()}{@render eject()}</div>
    </div>
    <div class="lw"><Zoom {d} bare /><SectionLane {d} />{@render whole(false)}</div>
    <div class="lp"><Loop {d} />{@render pads()}</div>
  {:else if look === 'strip'}
    {@render play()}{@render title()}{@render numbers()}{@render beats()}<Loop {d} look="mini" />{@render whole(false)}{@render left()}
  {:else}
    <div class="deck-head">
      {@render title()}
      <div class="readout">
        {@render numbers()}
        {@render keylock()}
        {@render beats()}
      </div>
      {@render eject()}
    </div>
    <div class="deck-body">
      <div class="deck-main">
        <SectionLane {d} />
        {@render whole(true)}
        <Loop {d} look="row" />
        <div class="prow">{@render play()}{@render pads()}</div>
      </div>
    </div>
  {/if}
</section>
<SectionMenu {d} />
