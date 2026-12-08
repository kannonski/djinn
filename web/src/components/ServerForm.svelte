<script lang="ts">
  // A server to follow: its address and password, tried before it is kept.
  import { addServer } from '../lib/library.svelte';
  import Icon from './Icon.svelte';

  let { onDone }: { onDone: () => void } = $props();
  let address = $state('');
  let password = $state('');
  let err = $state('');
  let busy = $state(false);
  async function connect() {
    if (busy || !address.trim()) return;
    busy = true;
    err = (await addServer(address.trim(), password)) ?? '';
    busy = false;
    if (!err) onDone();
  }
  const focus = (el: HTMLInputElement) => el.focus();
  const key = (e: KeyboardEvent) => {
    e.stopPropagation();
    if (e.key === 'Enter') connect();
    else if (e.key === 'Escape') onDone();
  };
</script>

<div class="srvform">
  <Icon name="cloud" />
  <div class="srvf">
    <input class="ti-in" placeholder="djinn.example.com" autocomplete="off" spellcheck="false" bind:value={address} use:focus onkeydown={key} />
    <div class="srvr">
      <input class="ti-in" type="password" placeholder="Password" autocomplete="new-password" bind:value={password} onkeydown={key} />
      <button class="srvgo" disabled={busy || !address.trim()} onclick={connect}>{busy ? '…' : 'Connect'}</button>
    </div>
    {#if err}<small class="srverr">{err}</small>{/if}
  </div>
</div>
