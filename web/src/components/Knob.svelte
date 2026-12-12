<script lang="ts">
  // A knob, 0 to 1: dragged up and down or wheeled, double-click back to its
  // rest, from which its arc is drawn.
  import { arc, drag, wheel } from '../lib/knob';

  let { label, x, set, rest = 0.5 }: { label: string; x: number; set: (x: number) => void; rest?: number } = $props();
  // Near its rest, it rests.
  const put = (v: number) => set(Math.abs(v - rest) < 0.03 ? rest : v);
  const angle = (v: number) => ((135 + 270 * v) * Math.PI) / 180;
</script>

<span class="kn">
  <i>{label}</i>
  <svg
    viewBox="0 0 34 34"
    role="slider"
    tabindex="-1"
    aria-label={label}
    aria-valuenow={Math.round(x * 100)}
    onpointerdown={(e) => drag(e, x, put)}
    onwheel={(e) => wheel(e, x, put)}
    ondblclick={() => set(rest)}
  >
    <circle cx="17" cy="17" r="13" class="rtrack" stroke-dasharray={arc(13, 1)} transform="rotate(135 17 17)" />
    <circle cx="17" cy="17" r="13" class="rval" stroke-dasharray={arc(13, Math.abs(x - rest))} transform="rotate({135 + 270 * Math.min(x, rest)} 17 17)" />
    <line x1={17 + 5 * Math.cos(angle(x))} y1={17 + 5 * Math.sin(angle(x))} x2={17 + 10 * Math.cos(angle(x))} y2={17 + 10 * Math.sin(angle(x))} class="kneedle" />
  </svg>
</span>
