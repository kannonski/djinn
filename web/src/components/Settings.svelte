<script lang="ts">
  // Settings: a drawer on the Mac, a sheet on a phone.
  import { S, live } from '../lib/live.svelte';
  import { SECS, setSec, setWave, ui, type Sec } from '../lib/ui.svelte';
  import { COL } from '../lib/wave';
  import { qr } from '../lib/qr';

  type Info = { library: string | null; address: string; controller: string | null };
  let info = $state<Info | null>(null);
  let devs = $state<{ devices: string[]; current: string } | null>(null);
  let devErr = $state('');
  let part = $state('plat');
  let full = $state(!!document.fullscreenElement);
  const canFull = document.fullscreenEnabled;

  const ICON: Record<Sec, string> = {
    audio: 'M4 9.5h3.5L12 6v12l-4.5-3.5H4z M15.5 9.5a3.5 3.5 0 0 1 0 5 M18 7a7 7 0 0 1 0 10',
    ctrl: 'M3 6h18v12H3z M8.5 12m-3 0a3 3 0 1 0 6 0a3 3 0 1 0 -6 0 M15.5 12m-3 0a3 3 0 1 0 6 0a3 3 0 1 0 -6 0',
    lib: 'M3 6.5h6l2 2h10V19H3z',
    look: 'M2 12s3.5-6 10-6 10 6 10 6-3.5 6-10 6S2 12 2 12z M12 12m-2.5 0a2.5 2.5 0 1 0 5 0a2.5 2.5 0 1 0 -5 0',
    phones: 'M8 3h8v18H8z M11 18h2',
  };
  const NAME: Record<Sec, string> = { audio: 'Audio', ctrl: 'Controller', lib: 'Library', look: 'Display', phones: 'Phones' };
  const shown = $derived(SECS.filter((s) => s !== 'ctrl' || info?.controller));
  const sec = $derived(shown.includes(ui.sec) ? ui.sec : 'audio');

  async function loadInfo() {
    const r = await fetch('/api/settings').catch(() => null);
    if (r?.ok) info = await r.json();
  }
  async function loadDevs() {
    const r = await fetch('/api/devices').catch(() => null);
    if (r?.ok) (devs = await r.json()), (devErr = '');
    else devErr = r ? await r.text() : 'no answer';
  }
  async function pick(name: string) {
    if (devs) devs.current = name;
    await fetch('/api/device', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ device: name }) });
    setTimeout(loadDevs, 600);
  }
  $effect(() => {
    if (!ui.settings) return;
    loadInfo();
    loadDevs();
  });

  const close = () => (ui.settings = false);
  const toggleFull = () => (document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen()).catch(() => {});

  // The folder: its name, and where it is.
  const folder = $derived.by(() => {
    const p = (info?.library ?? '').replace(/^\/Users\/[^/]+/, '~'), k = p.lastIndexOf('/');
    return k > 0 ? [p.slice(k + 1), p.slice(0, k)] : [p, ''];
  });
  const L = $derived(S()?.library);
  const done = $derived(
    L
      ? ([
          ['BPM & key', L.analysed],
          ['Sounds like', L.embedded],
          ['Styles', L.styled],
          ['Beats', L.beats],
          ['Sections', L.sections],
        ].filter(([, n]) => n != null) as [string, number][])
      : [],
  );

  // The Rane, drawn: [part, path].
  const circle = (cx: number, cy: number, r: number) => `M${cx - r} ${cy}a${r} ${r} 0 1 0 ${2 * r} 0a${r} ${r} 0 1 0 ${-2 * r} 0Z`;
  const rect = (x: number, y: number, w: number, h: number) => `M${x} ${y}h${w}v${h}h${-w}Z`;
  const pads = (x0: number) => [0, 1].map((r) => [0, 1, 2, 3].map((c) => rect(x0 + c * 31, 186 + r * 18, 27, 14)).join('')).join('');
  const RANE: [string, string][] = [
    ['plat', circle(104, 98, 74) + circle(104, 98, 18) + circle(336, 98, 74) + circle(336, 98, 18)],
    ['pads', pads(44) + pads(276)],
    ['tempo', rect(12, 52, 8, 104) + rect(420, 52, 8, 104)],
    ['play', circle(18, 192, 7) + circle(18, 212, 7) + circle(422, 192, 7) + circle(422, 212, 7)],
    ['browse', circle(220, 20, 9)],
    ['mixer', [204, 236].map((x) => circle(x, 48, 7) + circle(x, 70, 7) + circle(x, 92, 7) + rect(x - 4, 112, 8, 56)).join('') + rect(194, 202, 52, 9)],
  ];
  const MAP: [string, string, string][] = [
    ['plat', 'Platters', 'scratch, nudge'],
    ['play', 'Play · Cue', 'hold Cue, press Play: it plays on'],
    ['tempo', 'Tempo', 'its button: ±8, 16, 50 %'],
    ['pads', 'Pads', 'hot cues 1–8 · Shift clears'],
    ['browse', 'Browse · Load', 'the library · onto the deck'],
    ['sync', 'Sync', 'to the other deck'],
    ['loop', 'Loop · ½ · ×2', '4 beats, halved, doubled'],
    ['bend', 'Pitch bend', '±4 % while held'],
    ['stems', 'Acapella · Instrumental', 'vocals or the rest'],
    ['bar', 'Shift + Param ◂ ▸', 'bar 1 a beat earlier, later'],
    ['mixer', 'EQ · Faders · Crossfader', 'in the Rane'],
  ];

  const code = $derived(info?.address ? qr(info.address) : null);
  const qrPath = $derived(code ? code.flatMap((row, y) => row.map((d, x) => (d ? `M${x + 4} ${y + 4}h1v1h-1Z` : ''))).join('') : '');
</script>

<svelte:window onkeydown={(e) => ui.settings && e.key === 'Escape' && close()} />
<svelte:document onfullscreenchange={() => (full = !!document.fullscreenElement)} />

{#if ui.settings}
  <div class="sdim" role="presentation" onclick={close}></div>
  <aside class="sset" aria-label="Settings">
    <div class="shead">
      <nav class="snav">
        {#each shown as s}
          <button class:on={sec === s} onclick={() => setSec(s)}><svg viewBox="0 0 24 24" aria-hidden="true"><path d={ICON[s]} /></svg>{NAME[s]}</button>
        {/each}
      </nav>
      <button class="sx" aria-label="Close" onclick={close}>✕</button>
    </div>

    <div class="sbody">
      {#if sec === 'audio'}
        <h3>Output</h3>
        <div class="scards">
          {#if devErr}<p class="serr">{devErr}</p>{/if}
          {#each devs?.devices ?? [] as name}
            {@const on = name === (devs?.current || S()?.device)}
            <button class="scard" class:on onclick={() => pick(name)}>
              <svg viewBox="0 0 24 24" aria-hidden="true"><path d={ICON.audio} /></svg>
              <b>{name}</b>
              {#if on && S()}<span class="sval">{S()!.sample_rate / 1000} kHz</span>{/if}
            </button>
          {/each}
        </div>
      {:else if sec === 'ctrl' && info?.controller}
        <div class="scard on static">
          <svg viewBox="0 0 24 24" aria-hidden="true"><path d={ICON.ctrl} /></svg><b>{info.controller}</b><span class="sdot"></span>
        </div>
        <svg class="rane" viewBox="0 0 440 230" aria-hidden="true">
          <rect x="1" y="1" width="438" height="228" rx="16" />
          {#each RANE as [id, d]}<path class:on={part === id} {d} role="presentation" onclick={() => (part = id)} />{/each}
        </svg>
        <div class="smap">
          {#each MAP as [id, what, does]}
            <button class:on={part === id} onclick={() => (part = id)}><b>{what}</b><span>{does}</span></button>
          {/each}
        </div>
      {:else if sec === 'lib'}
        <h3>Folder</h3>
        <div class="scard static">
          <svg viewBox="0 0 24 24" aria-hidden="true"><path d={ICON.lib} /></svg>
          <span class="sname"><b>{folder[0] || '–'}</b><small>{folder[1]}</small></span>
          {#if L}<span class="sval">{L.total.toLocaleString()} tracks{#if L.missing} · {L.missing} missing{/if}</span>{/if}
        </div>
        <h3>Analysis{#if L?.scanning}<span class="spill">scanning</span>{/if}</h3>
        <div class="sbars">
          {#each done as [what, n]}
            {@const k = L && L.total ? n / L.total : 0}
            <span>{what}</span><i><b style:width="{k * 100}%" class:full={k >= 1}></b></i><span class="sval">{k >= 1 ? '✓' : `${n.toLocaleString()} / ${L!.total.toLocaleString()}`}</span>
          {/each}
        </div>
      {:else if sec === 'look'}
        <h3>Waveform</h3>
        <div class="stwo">
          <button class="swave" class:on={ui.wave === 'stems'} onclick={() => setWave('stems')}>
            <svg viewBox="0 0 240 40" aria-hidden="true">
              {#each ['vocals', 'other', 'bass', 'drums'] as n, k}<rect x="10" y={5 + k * 8} width={[220, 180, 150, 120][k]} height="6" rx="3" fill={COL[n as keyof typeof COL]} />{/each}
            </svg>Stems
          </button>
          <button class="swave" class:on={ui.wave === 'freq'} onclick={() => setWave('freq')}>
            <svg viewBox="0 0 240 40" aria-hidden="true">
              {#each [COL.low, COL.mid, COL.high] as c, k}<rect x="10" y={6 + k * 10} width={[220, 160, 110][k]} height="8" rx="4" fill={c} />{/each}
            </svg>Frequency
          </button>
        </div>
        {#if canFull}
          <h3>Screen</h3>
          <div class="stwo">
            <button class="scard" class:on={full} onclick={() => !full && toggleFull()}><b>Full screen</b></button>
            <button class="scard" class:on={!full} onclick={() => full && toggleFull()}><b>Window</b></button>
          </div>
        {/if}
      {:else if sec === 'phones'}
        {#if info?.address}
          <div class="sphone">
            {#if code}
              <svg class="sqr" viewBox="0 0 {code.length + 8} {code.length + 8}" role="img" aria-label={info.address}>
                <rect width="100%" height="100%" fill="#fff" /><path d={qrPath} fill="#000" />
              </svg>
            {/if}
            <b>{info.address.replace(/^http:\/\//, '')}</b>
          </div>
        {/if}
      {/if}
    </div>
    <div class="sfoot">
      <span class="vled" class:on={live.connected}></span>
      {S() ? `djinn ${S()!.version} · ${S()!.build}` : '…'}
    </div>
  </aside>
{/if}
