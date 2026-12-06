<script lang="ts">
  // Six effects both decks share, as the Rane's FX section: a slot holds an
  // effect and is armed or not; a deck's paddle turns the armed ones on for
  // it (a click latches, a hold lasts while held). A slot's A and B turn its
  // effect on for that deck alone.
  import { DECKS, FX_BEATLESS, FX_GROUPS, isFav, type DeckId, type FxKind } from '../lib/protocol';
  import { S, send } from '../lib/live.svelte';
  import { clamp } from '../lib/util';
  import { fold, pop } from '../lib/motion';

  const r = $derived(S()?.rack);
  const fx = (d: DeckId, k: FxKind) => S()?.decks[d].fx[k];
  // The favourites only (Settings → Effects).
  const groups = $derived(r ? FX_GROUPS.map(([, g]) => g.filter((k) => isFav(r, k))).filter((g) => g.length) : []);

  function beatsText(k: FxKind, b: number | undefined, amount: number | undefined): string {
    if (k === 'pitch') {
      const st = Math.round(((amount ?? 1) * 2 - 1) * 12);
      return st > 0 ? `+${st}` : st < 0 ? `−${-st}` : '0';
    }
    if (FX_BEATLESS.includes(k) || b == null) return '';
    if (b >= 1) return String(+b.toFixed(2));
    for (const den of [2, 4, 8, 16, 32]) if (Math.abs(b * den - Math.round(b * den)) < 1e-3) return `${Math.round(b * den)}/${den}`;
    return b.toFixed(2);
  }
  // Arcs over 3/4 of a turn, from the bottom left.
  const ARC = 0.75;
  const arc = (rad: number, v: number) => `${(2 * Math.PI * rad * ARC * clamp(v, 0, 1)).toFixed(1)} ${(2 * Math.PI * rad).toFixed(1)}`;

  const first = $derived(r ? r.armed.findIndex(Boolean) : -1);
  const firstKind = $derived(first >= 0 ? r!.kinds[first] : null);
  const firstFx = $derived(firstKind ? fx('a', firstKind) : undefined);

  // Up and down drags an amount, a full range over 150 px.
  function drag(e: PointerEvent, from: number, set: (v: number) => void) {
    if (e.button !== 0) return;
    const el = e.currentTarget as HTMLElement, y0 = e.clientY;
    el.setPointerCapture(e.pointerId);
    let last = from;
    const move = (m: PointerEvent) => {
      const v = Math.round(clamp(from + (y0 - m.clientY) / 150, 0, 1) * 100) / 100;
      if (v !== last) set((last = v));
    };
    el.addEventListener('pointermove', move);
    el.addEventListener('pointerup', () => el.removeEventListener('pointermove', move), { once: true });
  }
  function wheel(e: WheelEvent, from: number, set: (v: number) => void) {
    e.preventDefault();
    set(Math.round(clamp(from - Math.sign(e.deltaY) * 0.05, 0, 1) * 100) / 100);
  }

  // A paddle pressed on latches; held past this, it lets go with the button.
  const HOLD_MS = 300;
  const held: Record<DeckId, number> = { a: 0, b: 0 };
  const paddleOn = (d: DeckId) => !!r?.paddle[DECKS.indexOf(d)];
  function paddleDown(e: PointerEvent, d: DeckId) {
    if (e.button !== 0) return;
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    const on = paddleOn(d);
    held[d] = on ? 0 : performance.now();
    send({ type: 'paddle', deck: d, on: !on });
  }
  function paddleUp(d: DeckId) {
    if (held[d] && performance.now() - held[d] > HOLD_MS) send({ type: 'paddle', deck: d, on: false });
    held[d] = 0;
  }

  let menu = $state<number | null>(null);
  let at = $state('');
  function openMenu(e: MouseEvent, i: number) {
    if (menu === i) return (menu = null);
    menu = i;
    const b = (e.currentTarget as HTMLElement).getBoundingClientRect(), w = Math.min(340, innerWidth - 16);
    const left = `left:${Math.max(8, Math.min(b.left, innerWidth - w - 8))}px;width:${w}px`;
    at = b.top > innerHeight - b.bottom ? `${left};bottom:${innerHeight - b.top + 6}px` : `${left};top:${b.bottom + 6}px`;
  }
  function pick(k: FxKind) {
    if (menu !== null) send({ type: 'rack', slot: menu, fx: k });
    menu = null;
  }
</script>

<svelte:window
  onpointerdown={(e) => menu !== null && !(e.target as Element).closest('.rpop, .rkind') && (menu = null)}
  onkeydown={(e) => menu !== null && e.key === 'Escape' && (menu = null)}
/>

{#snippet paddle(d: DeckId)}
  <button
    class="rpad"
    class:on={paddleOn(d)}
    aria-pressed={paddleOn(d)}
    aria-label="Deck {d.toUpperCase()} effects"
    onpointerdown={(e) => paddleDown(e, d)}
    onpointerup={() => paddleUp(d)}
    onpointercancel={() => paddleUp(d)}
    onclick={(e) => e.detail === 0 && send({ type: 'paddle', deck: d, on: !paddleOn(d) })}
    ><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 15l6-6 6 6" /></svg>{d.toUpperCase()}</button
  >
{/snippet}

{#if r}
  <section class="panel rack" aria-label="Effects" transition:fold|global>
    {@render paddle('a')}
    <div class="rslots">
      {#each r.kinds as k, i (i)}
        {@const a = fx('a', k)}
        <div class="rslot" class:armed={r.armed[i]}>
          <button class="rarm" aria-pressed={r.armed[i]} aria-label="Arm {k}" onclick={() => send({ type: 'rack', slot: i, on: !r.armed[i] })}></button>
          <span class="rhead"
            ><b>{i + 1}</b><button class="rkind" aria-haspopup="menu" aria-expanded={menu === i} onclick={(e) => openMenu(e, i)}
              >{k}<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 9l6 6 6-6" /></svg></button
            ></span
          >
          <svg
            class="rarc"
            viewBox="0 0 34 34"
            role="slider"
            tabindex="-1"
            aria-label="{k} amount"
            aria-valuenow={Math.round((a?.amount ?? 0) * 100)}
            onpointerdown={(e) => drag(e, a?.amount ?? 0, (v) => send({ type: 'rack', slot: i, value: v }))}
            onwheel={(e) => wheel(e, a?.amount ?? 0, (v) => send({ type: 'rack', slot: i, value: v }))}
          >
            <circle cx="17" cy="17" r="13" class="rtrack" stroke-dasharray={arc(13, 1)} transform="rotate(135 17 17)" />
            <circle cx="17" cy="17" r="13" class="rval" stroke-dasharray={arc(13, a?.amount ?? 0)} transform="rotate(135 17 17)" />
          </svg>
          <span class="rmeta">
            <span class="rbeats">{beatsText(k, a?.beats, a?.amount)}</span>
            <span class="rab">
              {#each DECKS as d (d)}
                {@const on = !!fx(d, k)?.on}
                <button class:on aria-pressed={on} aria-label="{k} on deck {d.toUpperCase()}" onclick={() => send({ type: 'fx', deck: d, fx: k, on: !on })}>{d.toUpperCase()}</button>
              {/each}
            </span>
          </span>
        </div>
      {/each}
    </div>
    <div class="rside" class:off={!firstKind}>
      <div class="rstep">
        <button aria-label="Fewer beats" disabled={!firstKind} onclick={() => send({ type: 'rack', step: -1 })}>◂</button>
        <b>{firstKind ? beatsText(firstKind, firstFx?.beats, firstFx?.amount) || '–' : '–'}</b>
        <button aria-label="More beats" disabled={!firstKind} onclick={() => send({ type: 'rack', step: 1 })}>▸</button>
      </div>
      <svg
        class="rknob"
        viewBox="0 0 48 48"
        role="slider"
        tabindex="-1"
        aria-label="Depth"
        aria-valuenow={Math.round((firstFx?.amount ?? 0) * 100)}
        onpointerdown={(e) => firstKind && drag(e, firstFx?.amount ?? 0, (v) => send({ type: 'rack', value: v }))}
        onwheel={(e) => firstKind && wheel(e, firstFx?.amount ?? 0, (v) => send({ type: 'rack', value: v }))}
      >
        <circle cx="24" cy="24" r="20" class="rtrack" stroke-dasharray={arc(20, 1)} transform="rotate(135 24 24)" />
        <circle cx="24" cy="24" r="20" class="rval" stroke-dasharray={arc(20, firstFx?.amount ?? 0)} transform="rotate(135 24 24)" />
        <circle cx="24" cy="24" r="14" class="rcap" />
        <line
          x1="24"
          y1="24"
          x2={24 + 11 * Math.cos(((135 + 270 * (firstFx?.amount ?? 0)) * Math.PI) / 180)}
          y2={24 + 11 * Math.sin(((135 + 270 * (firstFx?.amount ?? 0)) * Math.PI) / 180)}
          class="rneedle"
        />
      </svg>
    </div>
    {@render paddle('b')}
  </section>
  {#if menu !== null}
    <div class="spop rpop" style={at} role="menu" transition:pop>
      {#each groups as g}
        <div class="spc">
          {#each g as k (k)}
            {@const j = r.kinds.indexOf(k)}
            <button class="sty" class:on={j === menu} role="menuitem" onclick={() => pick(k)}>{k}{#if j >= 0 && j !== menu}<em>{j + 1}</em>{/if}</button>
          {/each}
        </div>
      {/each}
    </div>
  {/if}
{/if}
