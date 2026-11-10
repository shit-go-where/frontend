# Running the web app on a VM

An always-on alternative to Vercel, on the same host as the API (`../backend/deploy/vm/`). The app
runs as a container from this repo's `Dockerfile` and joins the API project's private Docker
network, so:

- the Cloudflare Tunnel that already serves the API also serves the site (`http://web:3000`);
- the app reaches the API as `http://api:4000` without leaving the host;
- nothing listens on a host port.

Set up and start the API project first: its compose file creates the network (`sgw-api_sgw`) and
runs the tunnel.

## Layout on the host

| Path | Owner / mode | Contents |
|---|---|---|
| `/etc/sgw/sgw-web.env` | `root:root 0600` | runtime env, three lines (below) |
| `/etc/sgw/sgw-web.build.env` | `root:root 0600` | build-time values (below). All public: they end up in the browser bundle |
| `/etc/sgw/sentry-auth-token` | `root:root 0600` | the Sentry auth token on one line, or an empty file to build without uploading source maps |
| `/srv/docker/sgw-web/compose.yml` | `root:root 0644` | copy of `deploy/vm/compose.yml` |
| `/srv/docker/sgw-web/deploy.sh` | `root:root 0750` | copy of `deploy/vm/deploy.sh` |
| `/srv/docker/sgw-web/src/frontend` | `sgw-web` | clone of this repo |

`/etc/sgw/sgw-web.env` (read when the container starts):

```
API_ORIGIN=http://api:4000
API_PROXY_SECRET=<the same value as API_PROXY_SECRET in /etc/sgw/sgw-api.env>
TRUSTED_INGRESS=cloudflare
```

`API_PROXY_SECRET` is required here. The API sees this container, not the visitor, as its caller.
`proxy.ts` forwards each visitor's address (Cloudflare's `CF-Connecting-IP`) with the secret, and
the API keys its rate limits on it. Without a matching secret on both sides, every visitor shares
one rate-limit bucket. `deploy.sh` refuses to run until the two files agree.

`/etc/sgw/sgw-web.build.env` (read by `deploy.sh` and passed to the image build; plain
`NAME=value` lines, no spaces around `=`):

```
NEXT_PUBLIC_SITE_URL=https://shitgowhere.com
NEXT_PUBLIC_CONTACT_EMAIL=
NEXT_PUBLIC_POSTHOG_KEY=
NEXT_PUBLIC_SENTRY_DSN=
SENTRY_ORG=shit-go-where
SENTRY_PROJECT=sgw-frontend
```

Only `NEXT_PUBLIC_SITE_URL` is required. Copy the others from the Vercel project's Production
variables; an empty value turns that feature off. Changing any of them means a rebuild
(`deploy.sh`), because Next inlines them at build time.

## One-time setup (root)

```bash
useradd -r -u 1801 -U -d /nonexistent -s /usr/sbin/nologin sgw-web   # same UID/GID as the image
install -d -m 0755 /srv/docker/sgw-web /srv/docker/sgw-web/src
install -d -o sgw-web -g sgw-web /srv/docker/sgw-web/src/frontend
sudo -u sgw-web git clone https://github.com/shit-go-where/frontend.git /srv/docker/sgw-web/src/frontend
git config --system --add safe.directory /srv/docker/sgw-web/src/frontend
install -m 0600 /dev/null /etc/sgw/sgw-web.env         # then fill in
install -m 0600 /dev/null /etc/sgw/sgw-web.build.env   # then fill in
install -m 0600 /dev/null /etc/sgw/sentry-auth-token   # paste the token, or leave empty
cp /srv/docker/sgw-web/src/frontend/deploy/vm/compose.yml /srv/docker/sgw-web/
install -m 0750 /srv/docker/sgw-web/src/frontend/deploy/vm/deploy.sh /srv/docker/sgw-web/
```

If the API does not have `API_PROXY_SECRET` yet, create one and give it to both sides:

```bash
secret="$(openssl rand -hex 32)"
echo "API_PROXY_SECRET=$secret" >> /etc/sgw/sgw-api.env
echo "API_PROXY_SECRET=$secret" >> /etc/sgw/sgw-web.env
(cd /srv/docker/sgw-api && docker compose up -d --force-recreate api)   # the API reads env at start
```

The image build (`next build`) needs about 2 GB of free memory for a minute or two. On a small VM,
add swap before the first deploy.

## Deploy

```bash
/srv/docker/sgw-web/deploy.sh
```

The script checks the env files, fetches `origin/main`, shows the commits and diff since the last
deployed SHA and asks before going on. It then tags the running image as `sgw-web:previous`,
builds the new one, recreates the container (a few seconds of 502 while the server starts), waits
for the health check and records the SHA in `.deployed-sha`.

The API does not have to be reachable while the image builds. Pages that read it (sitemap, areas,
stations) render on their first request instead.

## Point the domain at it (Cloudflare, once)

The domain's DNS must be on Cloudflare (it is, if the API's tunnel hostname is under it).

1. **DNS, Records:** delete the records that point `shitgowhere.com` and `www` at Vercel. The
   tunnel cannot create its own while they exist.
2. **Zero Trust, Networks, Tunnels, the API's tunnel, Public Hostname, Add:** hostname
   `shitgowhere.com`, service `HTTP`, URL `web:3000`. Add `www.shitgowhere.com` the same way if
   you use it.
3. **SSL/TLS, Edge Certificates:** turn on "Always Use HTTPS".
4. **Rules, Redirect Rules (optional):** `www.shitgowhere.com/*` to `https://shitgowhere.com/$1`, 301.
5. Leave these off for this hostname: Rocket Loader and Cloudflare Web Analytics' automatic
   snippet (the site's Content-Security-Policy blocks injected scripts), and any Cache Rule that
   caches HTML or "everything" (pages and `/sw.js` must reach the server; `/_next/static` and
   `/maplibre` are cached by their own headers).

Nothing changes for sign-in (same origin, same cookie), Google OAuth, R2 or the API's
`PUBLIC_APP_URL`. The Telegram webhook and the scheduled jobs call the API's own hostname and are
not affected.

## Checks

- `docker compose ps` (in `/srv/docker/sgw-web`) shows `web` as healthy.
- `curl -sI https://shitgowhere.com/ | grep -i -E 'content-security|strict-transport'` shows both headers.
- `curl -s https://shitgowhere.com/sw.js | grep -o 'const BUILD = "[^"]*"'` shows the first 12
  characters of the deployed commit.
- `curl -s https://shitgowhere.com/api/health/live` is the API's answer, through the app.
- From two phones on different networks, `curl -sI https://shitgowhere.com/api/toilets/nearby?lat=1.3\&lng=103.8 | grep -i x-ratelimit-remaining`
  counts down separately for each: the API is keying on the visitor, not on this container.
- `docker compose logs --tail 50 web` has no `[sgw:server-error]` lines.

## Rollback

```bash
cd /srv/docker/sgw-web
docker tag sgw-web:previous sgw-web:latest && docker compose up -d --force-recreate web
```

That restores the image that was running before the last `deploy.sh` (`--force-recreate` because
Compose does not always notice a retagged image). To go further back, check
out an older commit in `src/frontend` as `sgw-web`, then
`set -a; . /etc/sgw/sgw-web.build.env; set +a; GIT_SHA=<sha> SENTRY_AUTH_TOKEN= docker compose build web && docker compose up -d --force-recreate web`,
and run `git -C src/frontend checkout main` (as `sgw-web`) before the next `deploy.sh`.

## What differs from the API's container

- Not `read_only`: Next's server writes the pages it renders on demand beside its build output.
  Those writes stay in the container's own layer and go when it is recreated.
- Still non-root (`1801:1801`), all capabilities dropped, `no-new-privileges`, no published ports.
