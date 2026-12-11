import { test, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import worker, { idOf, privateIp } from '../src/index.js';

const env = { ZONE_ID: 'z1', BASE: 'seyir.example.com', CF_API_TOKEN: 't', ACCESS_KEY: 'k' };
const secret = 'ab'.repeat(32);
let records, clock;

// Cloudflare's DNS records API, in memory.
beforeEach(() => {
  records = [];
  clock = 0;
  globalThis.fetch = async (url, init) => {
    const u = new URL(url);
    assert.equal(init.headers.authorization, 'Bearer t');
    const [, , , , zoneId, , id] = u.pathname.split('/');
    assert.equal(zoneId, 'z1');
    const ok = (result) => new Response(JSON.stringify({ success: true, result }));
    const q = u.searchParams;
    if (init.method === 'GET') {
      return ok(records.filter((r) => r.type === q.get('type') && (q.has('name') ? r.name === q.get('name') : r.name.endsWith(q.get('name.endswith')))));
    }
    if (init.method === 'POST') {
      const r = { ...JSON.parse(init.body), id: `r${records.length + 1}`, modified_on: new Date(++clock * 1000).toISOString() };
      records.push(r);
      return ok(r);
    }
    const i = records.findIndex((r) => r.id === id);
    if (init.method === 'PATCH') return ok(Object.assign(records[i], JSON.parse(init.body), { modified_on: new Date(++clock * 1000).toISOString() }));
    records.splice(i, 1);
    return ok({ id });
  };
});

const call = (path, body, key = 'k') =>
  worker.fetch(new Request(`https://api.example.com${path}`, { method: 'POST', headers: key ? { authorization: `Bearer ${key}` } : {}, body: JSON.stringify(body) }), env);

test('an install is named by its secret, alike each time', async () => {
  const id = await idOf(secret);
  assert.match(id, /^[a-z2-7]{16}$/);
  assert.equal(await idOf(secret), id);
  assert.notEqual(await idOf('cd'.repeat(32)), id);
});

test('LAN addresses only', () => {
  assert.equal(privateIp('192.168.1.25'), '192.168.1.25');
  assert.equal(privateIp('10.0.0.7'), '10.0.0.7');
  assert.equal(privateIp('172.31.255.1'), '172.31.255.1');
  for (const x of ['8.8.8.8', '172.32.0.1', '127.0.0.1', '192.168.01.2', '192.168.1', '256.1.1.1', 'x', 7]) assert.throws(() => privateIp(x));
});

test('an address is named, once, and the oldest beyond eight let go', async () => {
  const id = await idOf(secret);
  const r = await call('/v1/address', { secret, ip: '192.168.1.25' });
  assert.equal(r.status, 200);
  assert.deepEqual(await r.json(), { id, name: `192-168-1-25.${id}.seyir.example.com` });
  await call('/v1/address', { secret, ip: '192.168.1.25' });
  assert.equal(records.length, 1);
  assert.equal(records[0].content, '192.168.1.25');
  assert.equal(records[0].proxied, false);
  for (let i = 1; i <= 9; i++) await call('/v1/address', { secret, ip: `10.0.0.${i}` });
  assert.equal(records.length, 8);
  assert.ok(!records.some((x) => x.content === '192.168.1.25' || x.content === '10.0.0.1'));
});

test('the challenge is set, replaced and cleared', async () => {
  const id = await idOf(secret);
  const v1 = 'a'.repeat(43), v2 = 'b'.repeat(43);
  assert.deepEqual(await (await call('/v1/acme', { secret, value: v1 })).json(), { name: `_acme-challenge.${id}.seyir.example.com` });
  await call('/v1/acme', { secret, value: v2 });
  assert.deepEqual(records.map((r) => [r.type, r.content]), [['TXT', `"${v2}"`]]);
  await call('/v1/acme/clear', { secret });
  assert.equal(records.length, 0);
});

test('an install forgotten: its names and challenge gone, the others kept', async () => {
  await call('/v1/address', { secret, ip: '192.168.1.25' });
  await call('/v1/acme', { secret, value: 'a'.repeat(43) });
  await call('/v1/address', { secret: 'cd'.repeat(32), ip: '10.0.0.1' });
  await call('/v1/forget', { secret });
  assert.deepEqual(records.map((r) => r.content), ['10.0.0.1']);
});

test('refused: no access key, a bad secret, a public address, a bad value', async () => {
  assert.equal((await call('/v1/address', { secret, ip: '192.168.1.2' }, null)).status, 401);
  assert.equal((await call('/v1/address', { secret, ip: '192.168.1.2' }, 'nope')).status, 401);
  assert.equal((await call('/v1/address', { secret: 'short', ip: '192.168.1.2' })).status, 400);
  assert.equal((await call('/v1/address', { secret, ip: '1.1.1.1' })).status, 400);
  assert.equal((await call('/v1/acme', { secret, value: 'x"; evil' })).status, 400);
  assert.equal((await call('/v1/nope', { secret })).status, 404);
  assert.equal(records.length, 0);
});
