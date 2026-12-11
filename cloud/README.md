# The names Worker

Phones reach seyir over HTTPS by a name like
`192-168-1-25.<id>.seyir.example.com`, with a Let's Encrypt certificate
for `*.<id>.seyir.example.com`. This Cloudflare Worker gives those names out:
it points an install's name at its LAN address and sets the DNS challenge
Let's Encrypt asks of it. The certificate's key never leaves the install.

An install makes a secret of its own (64 hex digits); its id is that
secret's SHA-256, base32, cut to 16. Nothing is kept here but DNS records.

| `POST` | body | does |
|---|---|---|
| `/v1/address` | `{secret, ip}` | `<ip>.<id>.BASE` → `ip` (10/8, 172.16/12, 192.168/16 only); the 8 latest kept. Returns `{id, name}` |
| `/v1/acme` | `{secret, value}` | `_acme-challenge.<id>.BASE` TXT → `value`, the one before replaced |
| `/v1/acme/clear` | `{secret}` | that TXT removed |
| `/v1/forget` | `{secret}` | all of the install's records removed |

Every request needs `Authorization: Bearer ACCESS_KEY` while that secret is
set: names under a domain of your own are for your installs only.

Records reach Cloudflare's name servers about 4 s after a change, and the
zone's SOA has resolvers remember a name that isn't there for 30 minutes:
an install names itself as it starts, before a phone asks, and waits until
its challenge is on the name servers before Let's Encrypt looks.

## Deploying

On a domain whose DNS is on Cloudflare:

```sh
cd cloud && npm install
cp wrangler.toml.example wrangler.toml    # its domain, Zone ID and BASE
npx wrangler login
npx wrangler deploy
# A token that may only edit this zone's DNS ("Edit zone DNS" template), from the clipboard:
pbpaste | npx wrangler secret put CF_API_TOKEN
# The access key, also kept for seyir in its config folder:
k=$(openssl rand -hex 24); printf %s "$k" | npx wrangler secret put ACCESS_KEY
printf 'https://seyir-api.example.com %s\n' "$k" > ~/.config/seyir/names
```

With `names` in its config folder, seyir names itself as it starts, gets
its certificate (`seyir --certify` does just that; `--staging` uses Let's
Encrypt's test service) and serves HTTPS on port 8443: the QR code in
Settings → Phones opens it. When seyir can't reach the Worker, as
without internet, the QR code gives the LAN address over plain HTTP. A
phone can't resolve the name without internet either, nor behind a router
that refuses public names for LAN addresses (DNS rebinding protection):
the address to type beside the QR code is always the plain one.

`npm test` runs its tests against a Cloudflare API in memory.
