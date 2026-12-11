<script lang="ts">
  // A browser djinn doesn't know yet: the code to pair it with.
  import { connect, live, pair } from '../lib/live.svelte';

  // A mouse: likely djinn's own computer, by its address on the LAN.
  const desk = !matchMedia('(pointer: coarse)').matches;
  const here = `localhost${location.port ? `:${location.port}` : ''}`;
  let code = $state('');
  let busy = $state(false);
  async function go(e: SubmitEvent) {
    e.preventDefault();
    if (busy || code.length !== 6) return;
    busy = true;
    if (await pair(code)) await connect();
    else code = '';
    busy = false;
  }
</script>

<main class="pair">
  <img src="/icon.svg" alt="" width="56" height="56" />
  <h1>Pair with djinn</h1>
  <p>On the computer djinn runs on, open Settings → Phones. Scan its code with this phone's camera, or type the six digits.</p>
  <form onsubmit={go}>
    <!-- svelte-ignore a11y_autofocus -->
    <input
      inputmode="numeric"
      autocomplete="one-time-code"
      maxlength="6"
      placeholder="000000"
      aria-label="Pairing code"
      autofocus
      bind:value={code}
      oninput={() => (code = code.replace(/\D/g, '').slice(0, 6))}
    />
    <button disabled={busy || code.length !== 6}>{busy ? 'Pairing…' : 'Pair'}</button>
  </form>
  {#if live.pairErr}<p class="perr" role="alert">{live.pairErr}</p>{/if}
  {#if desk}<p class="phere">On djinn's own computer? Open <a href="http://{here}/">{here}</a>.</p>{/if}
</main>
