// How panels come and go, the same everywhere. None with reduced motion.
import { cubicOut } from 'svelte/easing';
import { fade, fly, scale, slide } from 'svelte/transition';

const ms = (d: number) => (matchMedia('(prefers-reduced-motion: reduce)').matches ? 0 : d);

/** A drawer from the right, a sheet from below on a phone. */
export const drawer = (node: Element) =>
  fly(node, { ...(matchMedia('(max-width: 599px)').matches ? { y: 60 } : { x: 40 }), duration: ms(220), easing: cubicOut });

/** The dim behind a drawer, a view or a section switched to. */
export const dim = (node: Element) => fade(node, { duration: ms(180) });

/** A menu or a popover. */
export const pop = (node: Element) => scale(node, { start: 0.95, duration: ms(130), easing: cubicOut });

/** A panel in the page, folding open and shut. */
export const fold = (node: Element) => slide(node, { duration: ms(220), easing: cubicOut });

/** A note rising from the bottom. */
export const rise = (node: Element) => fly(node, { y: 14, duration: ms(180), easing: cubicOut });
