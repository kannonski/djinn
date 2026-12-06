<script lang="ts">
  import { ICONS, type IconName } from '../lib/icons';

  let { name, class: cls = '' }: { name: IconName; class?: string } = $props();
</script>

<svg class="icon {cls}" viewBox="0 0 24 24" aria-hidden="true"><path d={ICONS[name]} /></svg>
