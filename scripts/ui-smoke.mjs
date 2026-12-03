// djinn UI smoke test — drives the real PWA in headless Chromium against the
// live engine, captures console errors, and exercises every control.
import { chromium } from 'playwright';

const BASE = 'http://localhost:8080';
const errors = [];
const fails = [];
const ok = (name) => console.log(`  ✓ ${name}`);
const bad = (name, why) => { fails.push(name); console.log(`  ✗ ${name} — ${why}`); };

const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
page.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); });
page.on('pageerror', (e) => errors.push(String(e)));

await page.goto(BASE, { waitUntil: 'networkidle' });
await page.waitForTimeout(1200); // let ws connect + first states arrive

// 1. page booted without console errors
if (errors.length) bad('boot without JS errors', errors.join(' | ')); else ok('boot without JS errors');

// 2. no duplicate element IDs (a duplicate silently unwires controls)
const dupes = await page.evaluate(() => {
  const seen = new Map();
  for (const el of document.querySelectorAll('[id]'))
    seen.set(el.id, (seen.get(el.id) || 0) + 1);
  return [...seen].filter(([, n]) => n > 1).map(([id]) => id);
});
dupes.length === 0 ? ok('no duplicate element IDs') : bad('no duplicate element IDs', dupes.join(','));

// 3. websocket connected
const conn = await page.getAttribute('.vbar .vled', 'title');
conn.startsWith('live') ? ok(`websocket live (${conn})`) : bad('websocket live', `status="${conn}"`);

// 3. deck A shows the uploaded track
const nameA = await page.textContent('#aName');
nameA.includes('test_120') ? ok('deck A loaded') : bad('deck A loaded', `name="${nameA}"`);

// 4. play button enabled and starts playback
const disabled = await page.$eval('#aPlay', (b) => b.disabled);
if (disabled) bad('play enabled', 'button still disabled');
else {
  await page.click('#aPlay');
  await page.waitForTimeout(900);
  const st = await (await fetch(`${BASE}/api/status`)).json();
  st.decks.a.playing ? ok('click play → engine playing') : bad('click play → engine playing', 'engine says not playing');
  const p1 = (await (await fetch(`${BASE}/api/status`)).json()).decks.a.position_secs;
  await page.waitForTimeout(700);
  const p2 = (await (await fetch(`${BASE}/api/status`)).json()).decks.a.position_secs;
  p2 > p1 ? ok('playhead advances') : bad('playhead advances', `${p1} → ${p2}`);
  const label = await page.textContent('#aPlay');
  // (icon svg) — check class instead
  const isOn = await page.$eval('#aPlay', (b) => b.classList.contains('on'));
  isOn ? ok('play button shows ON state') : bad('play button shows ON state', 'no .on class');
}

// 5. KEY button toggles (relative to current state) + glow follows
let st = await (await fetch(`${BASE}/api/status`)).json();
const key0 = st.decks.a.keylock;
await page.click('#aKeyBtn');
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
st.decks.a.keylock === !key0 ? ok('KEY toggles keylock') : bad('KEY toggles keylock', `stayed ${st.decks.a.keylock}`);
const glow = await page.$eval('#aKeyBtn', (b) => b.classList.contains('on'));
glow === st.decks.a.keylock ? ok('KEY glow matches engine') : bad('KEY glow matches engine', `glow=${glow} engine=${st.decks.a.keylock}`);
await page.click('#aKeyBtn');
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
st.decks.a.keylock === key0 ? ok('KEY toggles back') : bad('KEY toggles back', 'stuck');

// 6. EQ knob drag (drag up = boost)
const knob = await page.$('#eqahigh svg');
if (!knob) bad('eq knob exists', '#eqahigh svg not found');
else {
  const box = await knob.boundingBox();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2 - 40, { steps: 5 });
  await page.mouse.up();
  await page.waitForTimeout(400);
  st = await (await fetch(`${BASE}/api/status`)).json();
  st.decks.a.eq[2] > 1.1 ? ok(`eq knob drag boosts (${st.decks.a.eq[2].toFixed(2)})`) : bad('eq knob drag boosts', `eq.high=${st.decks.a.eq[2]}`);
}

// 7. EQ label tap = kill
await page.click('#eqalow .klabel');
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
st.decks.a.eq[0] === 0 ? ok('label tap kills band') : bad('label tap kills band', `eq.low=${st.decks.a.eq[0]}`);
await page.click('#eqalow .klabel');
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
st.decks.a.eq[0] > 0 ? ok('label tap restores band') : bad('label tap restores band', `eq.low=${st.decks.a.eq[0]}`);

// 8. channel fader drag
const fader = await page.$('#faderA');
const fbox = await fader.boundingBox();
await page.mouse.move(fbox.x + fbox.width / 2, fbox.y + fbox.height * 0.5);
await page.mouse.down();
await page.mouse.move(fbox.x + fbox.width / 2, fbox.y + fbox.height * 0.9, { steps: 5 });
await page.mouse.up();
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
st.decks.a.gain < 0.35 ? ok(`fader drag works (gain ${st.decks.a.gain.toFixed(2)})`) : bad('fader drag works', `gain=${st.decks.a.gain}`);

// 9. crossfader drag
const xf = await page.$('#xfader');
const xbox = await xf.boundingBox();
await page.mouse.move(xbox.x + xbox.width / 2, xbox.y + xbox.height / 2);
await page.mouse.down();
await page.mouse.move(xbox.x + xbox.width * 0.95, xbox.y + xbox.height / 2, { steps: 5 });
await page.mouse.up();
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
st.xfade > 0.85 ? ok(`crossfader drag works (${st.xfade.toFixed(2)})`) : bad('crossfader drag works', `xfade=${st.xfade}`);

// 10. pitch fader drag + KEY interplay
const pf = await page.$('#aPitch');
const pbox = await pf.boundingBox();
await page.mouse.move(pbox.x + pbox.width / 2, pbox.y + pbox.height * 0.5);
await page.mouse.down();
await page.mouse.move(pbox.x + pbox.width / 2, pbox.y + pbox.height * 0.15, { steps: 5 });
await page.mouse.up();
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
st.decks.a.pitch > 0.03 ? ok(`pitch fader works (+${(st.decks.a.pitch * 100).toFixed(1)}%)`) : bad('pitch fader works', `pitch=${st.decks.a.pitch}`);

// 11. overview tap-to-seek
const ovr = await page.$('#aOvr');
const obox = await ovr.boundingBox();
await page.mouse.click(obox.x + obox.width * 0.5, obox.y + obox.height / 2);
await page.waitForTimeout(400);
st = await (await fetch(`${BASE}/api/status`)).json();
const target = st.decks.a.duration_secs * 0.5;
Math.abs(st.decks.a.position_secs - target) < 1.5 ? ok('overview tap seeks') : bad('overview tap seeks', `pos=${st.decks.a.position_secs} want≈${target}`);

// 12. master knob + waveform canvas rendered
const painted = await page.$eval('#aZoom', (c) => {
  const ctx = c.getContext('2d');
  const d = ctx.getImageData(0, 0, c.width, c.height).data;
  for (let i = 3; i < d.length; i += 4) if (d[i] > 0) return true;
  return false;
});
painted ? ok('zoom waveform painted') : bad('zoom waveform painted', 'canvas empty');

// final console errors sweep
await page.waitForTimeout(500);
if (errors.length) bad('no runtime JS errors', errors.join(' | ')); else ok('no runtime JS errors');

await page.screenshot({ path: 'ui.png', fullPage: true });
await browser.close();
console.log(fails.length ? `\nFAILED: ${fails.length} — ${fails.join(', ')}` : '\nALL PASS');
process.exit(fails.length ? 1 : 0);
