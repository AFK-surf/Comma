# The web and admin frontends build from the clients workspace only. Other apps,
# the Pion clients and the end-to-end suites keep only their package manifests
# and TypeScript project files (plus Electron's renderer source, which
# clients/packages/app/src/styles.css scans via @source).
FROM docker.io/library/node:24-bookworm-slim AS web-sources
WORKDIR /src
COPY clients clients
RUN set -eu; \
    rm -rf clients/packages/i18n/src/paraglide; \
    for dir in clients/apps/android clients/apps/apple clients/apps/bft \
      clients/pion clients/e2e clients/scenarios; do \
      [ -d "$dir" ] || continue; \
      find "$dir" -type f ! -name package.json ! -name 'tsconfig*.json' -delete; \
    done; \
    [ ! -d clients/apps/electron ] || find clients/apps/electron -type f \
      ! -name package.json \
      ! -name 'tsconfig*.json' \
      ! -path 'clients/apps/electron/src/renderer/src/*' \
      -delete; \
    find clients -depth -type d -empty -delete; \
    mkdir /manifests; \
    find clients -name package.json -not -path '*/node_modules/*' | tar -cf - -T - | tar -xf - -C /manifests

FROM docker.io/library/node:24-bookworm-slim AS web-deps
WORKDIR /src
ENV HUSKY=0 ELECTRON_SKIP_BINARY_DOWNLOAD=1
COPY package.json ./
RUN corepack enable && corepack prepare --activate
COPY pnpm-lock.yaml pnpm-workspace.yaml .npmrc ./
COPY patches ./patches
COPY website/package.json website/package.json
COPY observability/grafana/package.json observability/grafana/package.json
COPY systems/station/package.json systems/station/package.json
COPY --from=web-sources /manifests/clients ./clients
RUN --mount=type=cache,id=comma-selfhost-pnpm-store,target=/root/.local/share/pnpm/store,sharing=locked \
    pnpm install --frozen-lockfile --ignore-scripts --filter "@comma/web..." --filter "@comma/admin..."
# Compile @comma/i18n once before parallel frontend builds: @comma/admin imports
# generated paraglide modules without running the i18n Vite plugin itself.
COPY --from=web-sources /src/clients/shared/i18n ./clients/shared/i18n
COPY --from=web-sources /src/clients/packages/i18n ./clients/packages/i18n
RUN pnpm --filter @comma/i18n compile
COPY --from=web-sources /src/clients ./clients

FROM web-deps AS web-build
# clients/apps/web/vite.config.ts invokes systems/station/scripts/native.ts for
# the optional web-mesh module; keep it scoped to web-build.
COPY systems/station/scripts/native.ts systems/station/scripts/native.ts
ARG COMMA_API_BASE_URL=http://localhost:8081
RUN COMMA_SELFHOST_BUILD=true COMMA_BUILD_FLAVOR=prod COMMA_API_BASE_URL=${COMMA_API_BASE_URL} pnpm --dir clients/apps/web build \
    && node -e 'const fs=require("fs");const p="clients/apps/web/dist/index.html";fs.writeFileSync(p,fs.readFileSync(p,"utf8").replace("</body>","<a href=\"/source.tar.gz\" style=\"position:fixed;bottom:4px;right:8px;font-size:11px;z-index:9999\">Source · AGPL-3.0</a></body>"))'

FROM web-deps AS admin-build
ARG COMMA_API_BASE_URL=http://localhost:8081
RUN COMMA_SELFHOST_BUILD=true COMMA_BUILD_FLAVOR=prod COMMA_API_BASE_URL=${COMMA_API_BASE_URL} pnpm --dir clients/apps/admin build:prod \
    && node -e 'const fs=require("fs");const p="clients/apps/admin/dist/index.html";fs.writeFileSync(p,fs.readFileSync(p,"utf8").replace("</body>","<a href=\"/source.tar.gz\" style=\"position:fixed;bottom:4px;right:8px;font-size:11px;z-index:9999\">Source · AGPL-3.0</a></body>"))'

FROM docker.io/library/node:24-bookworm-slim AS source-archive
WORKDIR /src
COPY . .
# Ship the corresponding source for this exact build, including local changes.
RUN tar --exclude=node_modules --exclude=dist --exclude=.git -czf /source.tar.gz .

FROM docker.io/library/caddy:2.10-alpine
# The base image's Alpine packages lag behind its tag: take the current fixes (musl CVE-2026-107891 among them).
RUN apk upgrade --no-cache
COPY selfhost/Caddyfile /etc/caddy/Caddyfile
COPY --from=web-build /src/clients/apps/web/dist /srv/web
COPY --from=admin-build /src/clients/apps/admin/dist /srv/admin
COPY --from=source-archive /source.tar.gz /srv/source.tar.gz
COPY LICENSE /srv/LICENSE
EXPOSE 8080 8081 8082
