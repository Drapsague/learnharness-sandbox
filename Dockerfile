# syntax=docker/dockerfile:1
#
# Builds the LearnHarness standalone server (Next.js only — no Electron shell)
# from the pinned upstream commit. See README.md for the threat model.
# Upstream project: https://github.com/amosblomqvist/learnharness (AGPL-3.0)
# This Dockerfile builds the source at image build time; no upstream code is
# redistributed by this repository.

########## Stage 1 — fetch pinned source and build ##########
FROM node:26-slim AS build

# Node 26 matches the version upstream's CI and release pipeline use
# (.github/workflows/ci.yml), so the image builds with the tested toolchain.

ARG LH_UPSTREAM=https://github.com/amosblomqvist/learnharness.git
# v0.7.0 release commit (2025-11-21). Verify before changing:
#   git ls-remote https://github.com/amosblomqvist/learnharness.git v0.7.0^{}
ARG LH_REF=0292b85bcce080cc685f85d174a8cb2cc553a0ad

RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# Fetch exactly the pinned commit — not a branch, not "latest".
RUN git init /src \
 && git -C /src remote add origin "$LH_UPSTREAM" \
 && git -C /src fetch --depth 1 origin "$LH_REF" \
 && git -C /src checkout FETCH_HEAD

WORKDIR /src
RUN npm ci
# Install each core-plugin project's own dependencies (pinned by their
# package-lock.json) — required before `npm run build` builds them; this is
# exactly what upstream CI does between `npm ci` and `npm run build`.
RUN npm run plugins:setup
RUN npm run build \
 && node scripts/build-server.mjs

########## Stage 2 — minimal runtime ##########
FROM node:26-slim AS runtime

ENV NODE_ENV=production \
    PORT=3000 \
    HOSTNAME=0.0.0.0 \
    LH_DATA_DIR=/data \
    LH_AUTH_FILE=/data/auth.json

# .next/standalone already carries server.js, .next/static and public/
# (curated by upstream scripts/build-server.mjs at the end of stage 1).
COPY --from=build --chown=node:node /src/.next/standalone /app

RUN mkdir -p /data /app/.next/cache \
 && chown -R node:node /data /app

USER node
WORKDIR /app
EXPOSE 3000

CMD ["node", "server.js"]
