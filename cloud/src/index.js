// The names phones reach seyir by over HTTPS: <ip>.<id>.BASE, pointed at a
// LAN address, and the Let's Encrypt DNS challenge for *.<id>.BASE. An install
// is known by a secret it made itself; its id is that secret's hash, so
// nothing is kept here but the DNS records.

const API = 'https://api.cloudflare.com/client/v4';
/** Addresses kept per install: the venues it played at lately. */
const MAX_ADDRESSES = 8;
const TTL = 60;

export default {
  async fetch(req, env) {
    try {
      return await handle(req, env);
    } catch (e) {
      return json({ error: e.message }, e.status ?? 500);
    }
  },
};

const fail = (status, message) => Object.assign(new Error(message), { status });

async function handle(req, env) {
  if (req.method !== 'POST') throw fail(405, 'POST only');
  if (env.ACCESS_KEY && !same(req.headers.get('authorization') ?? '', `Bearer ${env.ACCESS_KEY}`)) throw fail(401, 'access key?');
  const body = await req.json().catch(() => {
    throw fail(400, 'JSON?');
  });
  const id = await idOf(body.secret);
  const base = `${id}.${env.BASE}`;
  const dns = zone(env);
  switch (new URL(req.url).pathname) {
    case '/v1/address': {
      const ip = privateIp(body.ip);
      const name = `${ip.replaceAll('.', '-')}.${base}`;
      await dns.set('A', name, ip);
      await dns.keep('A', base, MAX_ADDRESSES);
      return json({ id, name });
    }
    case '/v1/acme': {
      // base64url of a SHA-256: the key authorization's digest.
      if (typeof body.value !== 'string' || !/^[A-Za-z0-9_-]{43}$/.test(body.value)) throw fail(400, 'value?');
      const name = `_acme-challenge.${base}`;
      await dns.clear('TXT', name);
      await dns.add('TXT', name, `"${body.value}"`);
      return json({ name });
    }
    case '/v1/acme/clear':
      await dns.clear('TXT', `_acme-challenge.${base}`);
      return json({});
    case '/v1/forget':
      await dns.keep('A', base, 0);
      await dns.clear('TXT', `_acme-challenge.${base}`);
      return json({});
  }
  throw fail(404, 'not found');
}

const B32 = 'abcdefghijklmnopqrstuvwxyz234567';

/** The first 80 bits of the secret's SHA-256, base32: a DNS label of 16. */
export async function idOf(secret) {
  if (typeof secret !== 'string' || !/^[0-9a-f]{64}$/.test(secret)) throw fail(400, 'secret?');
  const h = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(secret)));
  let id = '', bits = 0, acc = 0;
  for (const b of h) {
    acc = (acc << 8) | b;
    bits += 8;
    while (bits >= 5 && id.length < 16) id += B32[(acc >>> (bits -= 5)) & 31];
    if (id.length === 16) break;
  }
  return id;
}

/** Dotted, in 10/8, 172.16/12 or 192.168/16: a name for anything else would point strangers' phones anywhere. */
export function privateIp(ip) {
  const m = typeof ip === 'string' && ip.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  const o = m ? m.slice(1).map(Number) : [];
  if (o.length !== 4 || o.some((x, i) => x > 255 || String(x) !== m[i + 1])) throw fail(400, 'ip?');
  if (o[0] === 10 || (o[0] === 172 && o[1] >= 16 && o[1] < 32) || (o[0] === 192 && o[1] === 168)) return o.join('.');
  throw fail(400, 'a LAN address only');
}

function same(a, b) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

const json = (x, status = 200) => new Response(JSON.stringify(x), { status, headers: { 'content-type': 'application/json' } });

function zone(env) {
  const call = async (method, path, body) => {
    const r = await fetch(`${API}/zones/${env.ZONE_ID}/dns_records${path}`, {
      method,
      headers: { authorization: `Bearer ${env.CF_API_TOKEN}`, 'content-type': 'application/json' },
      body: body && JSON.stringify(body),
    });
    const j = await r.json().catch(() => ({}));
    if (!j.success) throw fail(502, `cloudflare: ${(j.errors ?? []).map((e) => e.message).join('; ') || r.status}`);
    return j.result;
  };
  const list = (type, q) => call('GET', `?type=${type}&per_page=100&${q}`);
  const add = (type, name, content) => call('POST', '', { type, name, content, ttl: TTL, proxied: false, comment: 'seyir' });
  return {
    add,
    async set(type, name, content) {
      const [r] = await list(type, `name=${encodeURIComponent(name)}`);
      if (!r) return add(type, name, content);
      // Touched, so it counts as recent in `keep`.
      return call('PATCH', `/${r.id}`, { content });
    },
    async keep(type, base, n) {
      const rs = await list(type, `name.endswith=${encodeURIComponent(`.${base}`)}`);
      rs.sort((a, b) => Date.parse(b.modified_on) - Date.parse(a.modified_on));
      for (const r of rs.slice(n)) await call('DELETE', `/${r.id}`);
    },
    async clear(type, name) {
      for (const r of await list(type, `name=${encodeURIComponent(name)}`)) await call('DELETE', `/${r.id}`);
    },
  };
}
