# syntax=docker/dockerfile:1
# Always-on web container (see deploy/vm/). Same base image and pin as the API's Dockerfile, so the
# two share layers on the host: bump both deliberately with
# `docker buildx imagetools inspect node:24.x.y-bookworm-slim`.
ARG NODE_IMAGE=node:24.22.2-bookworm-slim@sha256:01d566e8d94d8c619591d78652babfccd3c6992a3dffa9ed5ab39e11cf6c70e9

FROM ${NODE_IMAGE} AS build
# CA roots for the Sentry source map upload (sentry-cli); Node bundles its own.
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
  && rm -rf /var/lib/apt/lists/*
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 NEXT_TELEMETRY_DISABLED=1
RUN corepack enable
WORKDIR /app
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile
COPY . .

# Everything below is baked into the build. NEXT_PUBLIC_* values end up in the browser bundle, so none
# of them may be a secret. An empty value means "unset" to the code that reads it.
ARG GIT_SHA=unknown
# Where the server reaches the API. On the VM both containers share a Docker network, so this is the
# API's service name: requests never leave the host. Also baked into the /api rewrite fallback.
ARG API_ORIGIN=http://api:4000
ARG NEXT_PUBLIC_SITE_URL
ARG NEXT_PUBLIC_CONTACT_EMAIL=
ARG NEXT_PUBLIC_TELEGRAM_BOT_URL=
ARG NEXT_PUBLIC_POSTHOG_KEY=
ARG NEXT_PUBLIC_SENTRY_DSN=
ARG SENTRY_ORG=
ARG SENTRY_PROJECT=
ENV NEXT_OUTPUT=standalone DEPLOY_ENV=production GIT_SHA=$GIT_SHA API_ORIGIN=$API_ORIGIN \
  NEXT_PUBLIC_SITE_URL=$NEXT_PUBLIC_SITE_URL \
  NEXT_PUBLIC_CONTACT_EMAIL=$NEXT_PUBLIC_CONTACT_EMAIL \
  NEXT_PUBLIC_TELEGRAM_BOT_URL=$NEXT_PUBLIC_TELEGRAM_BOT_URL \
  NEXT_PUBLIC_POSTHOG_KEY=$NEXT_PUBLIC_POSTHOG_KEY \
  NEXT_PUBLIC_SENTRY_DSN=$NEXT_PUBLIC_SENTRY_DSN \
  SENTRY_ORG=$SENTRY_ORG SENTRY_PROJECT=$SENTRY_PROJECT
RUN test -n "$NEXT_PUBLIC_SITE_URL" || { echo "NEXT_PUBLIC_SITE_URL build arg is required (canonical URLs, sitemap)" >&2; exit 1; }
# The API is not reachable while the image builds. Pages that read it (sitemap, areas, stations)
# record a short-lived miss and render on their first request instead (lib/api/server.ts).
# The Sentry token is a build secret: it never lands in a layer, the image history or the bundle.
# An empty or missing secret skips the source map upload.
RUN --mount=type=secret,id=sentry_auth_token,required=false \
  SENTRY_AUTH_TOKEN="$(cat /run/secrets/sentry_auth_token 2>/dev/null || true)" pnpm build

FROM ${NODE_IMAGE}
# HOSTNAME: Docker sets it to the container id, and the standalone server binds to it; 0.0.0.0 makes
# the server reachable from the tunnel container.
ENV NODE_ENV=production PORT=3000 HOSTNAME=0.0.0.0 NEXT_TELEMETRY_DISABLED=1
RUN groupadd -g 1801 sgw-web && useradd -r -u 1801 -g 1801 -d /app -s /usr/sbin/nologin sgw-web
WORKDIR /app
# .next/standalone is the traced server (server.js plus only the node_modules it loads). It leaves
# out the two folders a CDN would normally serve, so they are copied beside it.
COPY --from=build --chown=1801:1801 /app/.next/standalone ./
COPY --from=build --chown=1801:1801 /app/.next/static ./.next/static
COPY --from=build --chown=1801:1801 /app/public ./public
USER 1801:1801
EXPOSE 3000
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:3000/robots.txt').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"]
CMD ["node", "server.js"]
