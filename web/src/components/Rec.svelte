<script lang="ts">
  // Records the set: a press starts, and a second within 3 s of "Stop?"
  // stops it, so a stray touch does not end a night's recording.
  import { S, send } from '../lib/live.svelte';
  import { gigTonight } from '../lib/tonight.svelte';
  import { toast } from '../lib/ui.svelte';

  const R = $derived(S()?.record);
  let asking = $state(false);
  let timer = 0;

  const two = (n: number) => String(n).padStart(2, '0');
  const clock = (s: number) => {
    const t = Math.floor(s);
    return t >= 3600 ? `${Math.floor(t / 3600)}:${two(Math.floor(t / 60) % 60)}:${two(t % 60)}` : `${Math.floor(t / 60)}:${two(t % 60)}`;
  };
  function name() {
    const d = new Date();
    const g = gigTonight();
    return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())} ${two(d.getHours())}.${two(d.getMinutes())}${g ? ` ${g.replace(/[/.]/g, '-')}` : ''}`;
  }
  function press() {
    if (!R) return;
    if (!R.on) return void send({ type: 'record', on: true, name: name() });
    if (!asking) {
      asking = true;
      clearTimeout(timer);
      timer = window.setTimeout(() => (asking = false), 3000);
      return;
    }
    asking = false;
    send({ type: 'record', on: false });
  }

  // Its end, said once: where it went, or why it stopped.
  let was = false;
  $effect(() => {
    const on = !!R?.on;
    if (was && !on && R) {
      if (R.failed) toast(`Recording stopped: ${R.failed}`);
      else if (R.file) toast(`Saved ${R.file} in Music/seyir Recordings`, true);
    }
    was = on;
  });

  const title = $derived(
    !R ? '' : !R.can ? 'The Rane mixes the decks: seyir does not hear the mix to record it' : R.on ? `Recording ${R.file}${R.gaps > 0 ? ` · ${R.gaps.toFixed(1)} s lost to a slow disk` : ''}` : 'Record the set',
  );
</script>

{#if R}
  <button class="vrec" class:on={R.on} class:ask={asking} disabled={!R.can && !R.on} aria-pressed={R.on} aria-label={R.on ? (asking ? 'Stop recording' : 'Recording') : 'Record the set'} {title} onclick={press}>
    <i></i>{#if asking}Stop?{:else if R.on}{clock(R.secs)}{:else}REC{/if}
  </button>
{/if}
