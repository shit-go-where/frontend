#!/usr/bin/env bash
# Manual, reviewed deploy of origin/main. Run as root from anywhere; see README.md.
set -euo pipefail

DIR=/srv/docker/sgw-web
REPO="$DIR/src/frontend"
BUILD_ENV=/etc/sgw/sgw-web.build.env
RUN_ENV=/etc/sgw/sgw-web.env
API_ENV=/etc/sgw/sgw-api.env
cd "$DIR"

as_owner() { sudo -u sgw-web "$@"; }
die() { echo "deploy: $*" >&2; exit 1; }
# The last NAME=value line of an env file, without surrounding quotes.
val() { sed -n "s/^$1=//p" "$2" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"; }

# The API keys its rate limits on the address this server forwards, and believes it only with the
# shared secret. Without a matching secret every visitor would share one rate-limit bucket.
secret="$(val API_PROXY_SECRET "$RUN_ENV")"
[[ -n $secret ]] || die "API_PROXY_SECRET is not set in $RUN_ENV"
[[ $secret == "$(val API_PROXY_SECRET "$API_ENV")" ]] || die "API_PROXY_SECRET differs between $RUN_ENV and $API_ENV"
[[ $(val TRUSTED_INGRESS "$RUN_ENV") == cloudflare ]] || die "TRUSTED_INGRESS=cloudflare is not set in $RUN_ENV"
docker network inspect sgw-api_sgw >/dev/null 2>&1 || die "network sgw-api_sgw not found: start the API project first"
[[ -e /etc/sgw/sentry-auth-token ]] || die "/etc/sgw/sentry-auth-token is missing (an empty file is fine)"

as_owner git -C "$REPO" fetch origin main
last="$(cat .deployed-sha 2>/dev/null || true)"
echo "Deployed: ${last:-none}"
as_owner git -C "$REPO" log --oneline "${last:-HEAD~5}..origin/main"
as_owner git -C "$REPO" diff --stat "${last:-HEAD}" origin/main
read -r -p "Review the commits above. Continue? [y/N] " ok
[[ $ok == y ]] || exit 1

as_owner git -C "$REPO" merge --ff-only origin/main
GIT_SHA="$(as_owner git -C "$REPO" rev-parse HEAD)"
export GIT_SHA
# Public build-time values (NEXT_PUBLIC_*, Sentry org and project): exported for compose's build args.
set -a
# shellcheck disable=SC1090
. "$BUILD_ENV"
set +a
[[ -n ${NEXT_PUBLIC_SITE_URL:-} ]] || die "NEXT_PUBLIC_SITE_URL is not set in $BUILD_ENV"
# A build secret, not a build arg: compose hands it to the build step only (compose.yml `secrets`).
SENTRY_AUTH_TOKEN="$(tr -d '[:space:]' < /etc/sgw/sentry-auth-token)"
export SENTRY_AUTH_TOKEN

# Keep the running image so a bad build can be undone without rebuilding (README.md, Rollback).
docker image inspect sgw-web:latest >/dev/null 2>&1 && docker tag sgw-web:latest sgw-web:previous
docker compose build web
# Recreates the container: a few seconds of 502 from the tunnel while the new server starts.
docker compose up -d web

id="$(docker compose ps -q web)"
for _ in $(seq 1 30); do
  state="$(docker inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null || echo missing)"
  [[ $state == healthy ]] && break
  sleep 2
done
[[ $state == healthy ]] || { docker compose logs --tail 40 web; die "web is $state after 60 s. To go back: docker tag sgw-web:previous sgw-web:latest && docker compose up -d --force-recreate web"; }
echo "$GIT_SHA" > .deployed-sha
docker compose ps
