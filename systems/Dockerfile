# Comma systems — one image and one `comma` umbrella release containing every
# subsystem. Each pod starts only the subset selected by `COMMA_SUBSYSTEMS`.
# The built-in Docker healthcheck below targets Salix; deployments that omit
# Salix must override it with the selected subsystem's health endpoint.
#
# Stage 1 builds the OTP release; stage 2 is the slim runtime. Build from the
# systems/ repository root:
#
#   docker build -f systems/Dockerfile -t comma .
#
# See DEPLOYMENT.md for required environment and topology.

# ---- Cloud SQL Proxy builder -----------------------------------------------
# Build the official proxy v2.25.4 from its pinned release commit with a patched
# Go toolchain. This release contains the reviewed upstream dependency updates
# for gRPC 1.83.2 and golang.org/x/crypto 0.55.0. A build module raises
# golang.org/x/net to 0.64.0 for CVE-2026-97044.
FROM golang:1.26.12-trixie AS cloud-sql-proxy-builder

ARG CLOUD_SQL_PROXY_VERSION=7905bdd628cd80cfb15714a7197f5bbd4a49d844
ARG CLOUD_SQL_PROXY_X_NET_VERSION=v0.64.0
WORKDIR /src/cloud-sql-proxy
RUN go mod init cloud-sql-proxy-build \
    && go get \
      github.com/GoogleCloudPlatform/cloud-sql-proxy/v2@${CLOUD_SQL_PROXY_VERSION} \
      golang.org/x/net@${CLOUD_SQL_PROXY_X_NET_VERSION} \
    && CGO_ENABLED=0 go build -trimpath -o /out/cloud-sql-proxy \
      github.com/GoogleCloudPlatform/cloud-sql-proxy/v2

# ---- Subscription worker builder ------------------------------------------
FROM golang:1.26.12-trixie AS subscription-worker-builder
WORKDIR /src
COPY systems/account-proxy/go.mod systems/account-proxy/go.sum systems/account-proxy/bootstrap.sh ./
COPY systems/account-proxy/patches ./patches
RUN ./bootstrap.sh && go mod download
COPY systems/account-proxy/*.go ./
COPY systems/account-proxy/cmd ./cmd
RUN CGO_ENABLED=0 go build -trimpath -o /subscription_worker ./cmd/salix-account-proxy

# ---- Profiles NIF builder --------------------------------------------------
# The Profiles' logic Comma and its stations share (systems/profiles), as
# SalixAgent.Profiles.Native loads it. Only its sources are copied, so the
# layer is rebuilt when they change and not otherwise.
FROM rust:1.95.0-slim-trixie AS profiles-nif-builder
WORKDIR /src
COPY systems/profiles/Cargo.toml systems/profiles/sources.json profiles/
COPY systems/profiles/src profiles/src
COPY systems/profiles/nif/Cargo.toml systems/profiles/nif/Cargo.lock profiles/nif/
COPY systems/profiles/nif/src profiles/nif/src
RUN cargo build --release --locked --manifest-path profiles/nif/Cargo.toml \
    && cp profiles/nif/target/release/libcomma_profiles_nif.so /comma_profiles_nif.so

# ---- Agent VMM worker builder ----------------------------------------------
# One process per Salix node for the node's Agent VMM Host connections
# (SalixStore.AgentVMM.Worker). Only the worker ships: the test Host stays out
# of the image. The protos are compiled in the build script, without protoc.
FROM rust:1.95.0-slim-trixie AS salix-vmm-worker-builder
WORKDIR /src
COPY systems/gateway/salix-vmm-worker/Cargo.toml systems/gateway/salix-vmm-worker/Cargo.lock systems/gateway/salix-vmm-worker/build.rs ./
COPY systems/gateway/salix-vmm-worker/proto proto
COPY systems/gateway/salix-vmm-worker/src src
RUN cargo build --release --locked --bin salix_vmm_worker \
    && cp target/release/salix_vmm_worker /salix_vmm_worker

# ---- Tailcat gateway builder ----------------------------------------------
# One process per Salix node for outbound SSH over Tailcat
# (SalixAgent.Tailcat.Gateway). Only the gateway command ships; the test peer
# stays out of the image.
FROM golang:1.27.5-trixie AS tailcat-gateway-builder
WORKDIR /src
COPY systems/tailcat-gateway/go.mod systems/tailcat-gateway/go.sum ./
RUN go mod download
COPY systems/tailcat-gateway/*.go ./
COPY systems/tailcat-gateway/cmd/salix-tailcat-gateway ./cmd/salix-tailcat-gateway
RUN CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /tailcat_gateway ./cmd/salix-tailcat-gateway

# ---- Tailnet gateway builder -----------------------------------------------
# One process per Salix node for the tailnet nodes of the Agent Groups that
# node owns (SalixAgent.Tailnet.Gateway).
FROM golang:1.27.5-trixie AS tailnet-gateway-builder
WORKDIR /src
COPY systems/tailnet-gateway/go.mod systems/tailnet-gateway/go.sum ./
RUN go mod download
COPY systems/tailnet-gateway/*.go ./
COPY systems/tailnet-gateway/cmd/salix-tailnet-gateway ./cmd/salix-tailnet-gateway
RUN CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /tailnet_gateway ./cmd/salix-tailnet-gateway

# ---- spinfoam fetcher -------------------------------------------------------
# The userspace eBPF runtime behind Agent background Loops
# (docs/salix/task-dynamic-workflow.md). The prebuilt release pinned in
# systems/native/spinfoam/SPINFOAM_VERSION is downloaded and verified against
# the pinned SHA256SUMS; the Elixir stage bundles the binary into
# salix_agent's priv/ exactly like the subscription worker. The binary embeds
# its C compiler, so no toolchain is involved at any stage.
FROM debian:trixie-slim AS spinfoam-fetcher
RUN apt-get update -y && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY systems/native/spinfoam/SPINFOAM_VERSION systems/native/spinfoam/SHA256SUMS systems/native/spinfoam/fetch.sh ./native/spinfoam/
RUN ./native/spinfoam/fetch.sh OUT=/out/spinfoam

# The locked SILK v3 decoder (systems/runtime-images/runtime-dependencies.lock.json,
# the one the Cloud VM images build): audio.transcribe decodes WeChat and QQ
# voice messages with it, since ffmpeg has no SILK decoder.
FROM debian:trixie-slim AS silk-decoder-builder
RUN apt-get update -y && apt-get install -y --no-install-recommends \
      ca-certificates curl gcc g++ jq make openssl \
    && rm -rf /var/lib/apt/lists/*
COPY systems/runtime-images/runtime-dependencies.lock.json /tmp/runtime-dependencies.lock.json
RUN set -eu; \
    tarball="$(jq -er .silkV3Decoder.tarball /tmp/runtime-dependencies.lock.json)"; \
    integrity="$(jq -er .silkV3Decoder.integrity /tmp/runtime-dependencies.lock.json)"; \
    curl --fail --location --silent --show-error "${tarball}" --output /tmp/silk.tgz; \
    printf '%s' "${integrity#sha512-}" | base64 --decode >/tmp/silk.expected; \
    openssl dgst -sha512 -binary /tmp/silk.tgz | cmp /tmp/silk.expected -; \
    mkdir /tmp/silk && tar -xzf /tmp/silk.tgz -C /tmp/silk --strip-components=1; \
    make -C /tmp/silk/silk lib decoder; \
    install -D -m 0755 /tmp/silk/silk/decoder /out/silk-v3-decoder

# ---- Stage 1: Elixir release builder -------------------------------------
# ---- BFT dashboard builder -------------------------------------------------
# The React dashboard (clients/apps/bft) builds into
# systems/apps/bridge_for_teams_web/priv/static/bft; Phoenix serves it
# same-origin. Only the app's workspace dependency graph is installed.
#
# The other apps, the Pion clients and the end-to-end suites are not build
# inputs. Only their package and TypeScript project files stay, which pnpm and
# the TypeScript project references of clients/ read. A later stage copies the
# result, so a change only in those files does not rebuild the dashboard.
FROM node:24-trixie-slim AS bft-dashboard-sources
WORKDIR /src
COPY clients clients
RUN set -eu; \
    for dir in clients/apps/admin clients/apps/android clients/apps/apple clients/apps/electron \
      clients/apps/web clients/pion clients/e2e clients/scenarios; do \
      find "$dir" -type f ! -name package.json ! -name 'tsconfig*.json' -delete; \
    done; \
    find clients -depth -type d -empty -delete; \
    mkdir /manifests; \
    find clients -name package.json -not -path '*/node_modules/*' | tar -cf - -T - | tar -xf - -C /manifests

FROM node:24-trixie-slim AS bft-dashboard-builder
WORKDIR /src
RUN corepack enable
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc ./
COPY patches ./patches
COPY website/package.json website/package.json
COPY observability/grafana/package.json observability/grafana/package.json
COPY --from=bft-dashboard-sources /manifests/clients ./clients
RUN --mount=type=cache,id=comma-bft-pnpm-store,target=/root/.local/share/pnpm/store,sharing=locked \
    --mount=type=cache,id=comma-bft-corepack,target=/root/.cache/node/corepack,sharing=locked \
    pnpm install --frozen-lockfile --ignore-scripts --filter "@comma/bft..."
COPY --from=bft-dashboard-sources /src/clients ./clients
RUN --mount=type=cache,id=comma-bft-corepack,target=/root/.cache/node/corepack,sharing=locked \
    pnpm --filter @comma/i18n compile && pnpm --filter @comma/bft build

FROM hexpm/elixir:1.20.1-erlang-29.0.2-debian-trixie-20260610-slim AS elixir-builder

ARG COMMA_LOCAL_RECOMMENDATION_MOCK=false

ENV MIX_ENV=prod \
    LANG=C.UTF-8

RUN apt-get update -y && apt-get install -y --no-install-recommends \
      build-essential git ca-certificates nodejs npm curl pkg-config libssl-dev \
      libsodium-dev libopus-dev libsrtp2-dev \
    && rm -rf /var/lib/apt/lists/*

# ex_sctp builds a Rust NIF; use the same toolchain as CI.
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo
ENV PATH="/opt/cargo/bin:${PATH}"
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs -o /tmp/rustup-init.sh \
    && sh /tmp/rustup-init.sh -y --no-modify-path --profile minimal --default-toolchain 1.96.0 \
    && rm /tmp/rustup-init.sh

WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

# Pre-install standalone tailwind and esbuild binaries via curl with pinned
# SHA-256 checksums instead of letting `mix assets.setup` download them over
# OTP :ssl (which can fail on GitHub release certificate chains). Keeping them
# in an independent layer under /opt/comma-mix-assets also avoids cold-cache
# downloads when BuildKit evicts cache mounts.
ARG TAILWIND_VERSION=3.4.13
ARG ESBUILD_VERSION=0.23.0
RUN set -eu; \
    case "$(uname -m)" in \
      x86_64|amd64) \
        arch=x64; \
        tw_sha256="c91ccc8642f79d7db5538e8d686a4dc18e00a93180f5377208a9a93c7efb9b6a"; \
        es_sha256="67b5fe9a9913237e215d99c87295b47493c48ef160fa87c4b17c83e89650e440"; \
        ;; \
      aarch64|arm64) \
        arch=arm64; \
        tw_sha256="d878afd75b6a792945c7f234543f0c389b7e026001e72505aa7cb76d3e1e47ec"; \
        es_sha256="846a92e5a4196a59f7f6572dd6b3f75056af73e1230e8598ecaef2395c3a65fc"; \
        ;; \
      *) \
        echo "Unsupported architecture for tailwind/esbuild: $(uname -m)" >&2; \
        exit 1; \
        ;; \
    esac; \
    mkdir -p /opt/comma-mix-assets; \
    tmp="$(mktemp -d)"; \
    trap 'rm -rf "$tmp"' EXIT; \
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
      "https://github.com/tailwindlabs/tailwindcss/releases/download/v${TAILWIND_VERSION}/tailwindcss-linux-${arch}" \
      -o "$tmp/tailwind"; \
    printf '%s  %s\n' "$tw_sha256" "$tmp/tailwind" | sha256sum -c -; \
    install -m 0755 "$tmp/tailwind" "/opt/comma-mix-assets/tailwind-linux-${arch}-${TAILWIND_VERSION}"; \
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
      "https://registry.npmjs.org/@esbuild/linux-${arch}/-/linux-${arch}-${ESBUILD_VERSION}.tgz" \
      -o "$tmp/esbuild.tgz"; \
    printf '%s  %s\n' "$es_sha256" "$tmp/esbuild.tgz" | sha256sum -c -; \
    tar -xzf "$tmp/esbuild.tgz" -C "$tmp" package/bin/esbuild; \
    install -m 0755 "$tmp/package/bin/esbuild" "/opt/comma-mix-assets/esbuild-linux-${arch}"

# Delay the capability input until after the OS/toolchain layer so toggling a
# local-only compile feature does not invalidate package installation.
ENV COMMA_LOCAL_RECOMMENDATION_MOCK=${COMMA_LOCAL_RECOMMENDATION_MOCK}

# Dependency layer (cached on mix.lock + per-app mix.exs).
COPY systems/mix.exs systems/mix.lock ./
COPY systems/apps/alert_router/mix.exs apps/alert_router/
COPY systems/apps/comma/mix.exs apps/comma/
COPY systems/apps/comma_log/mix.exs apps/comma_log/
COPY systems/apps/product_analytics/mix.exs apps/product_analytics/
COPY systems/apps/comma_ssh/mix.exs apps/comma_ssh/
COPY systems/apps/comma_tui/mix.exs apps/comma_tui/
COPY systems/apps/systems_observability/mix.exs apps/systems_observability/
COPY systems/apps/systems_clock/mix.exs apps/systems_clock/
COPY systems/apps/systems_runtime/mix.exs apps/systems_runtime/
COPY systems/apps/billing_core/mix.exs apps/billing_core/
COPY systems/apps/billing_commerce/mix.exs apps/billing_commerce/
COPY systems/apps/billing_stripe/mix.exs apps/billing_stripe/
COPY systems/apps/billing_apple/mix.exs apps/billing_apple/
COPY systems/apps/comma_core/mix.exs apps/comma_core/
COPY systems/apps/comma_web/mix.exs apps/comma_web/
COPY systems/apps/salix_store/mix.exs apps/salix_store/
COPY systems/apps/salix_calendar/mix.exs apps/salix_calendar/
COPY systems/apps/salix_agent/mix.exs apps/salix_agent/
COPY systems/apps/salix_cluster/mix.exs apps/salix_cluster/
COPY systems/apps/salix_web/mix.exs apps/salix_web/
COPY systems/apps/salix_llm/mix.exs apps/salix_llm/
COPY systems/apps/salix_im/mix.exs apps/salix_im/
COPY systems/apps/salix_env/mix.exs apps/salix_env/
COPY systems/apps/salix_analytics/mix.exs apps/salix_analytics/
COPY systems/apps/salix_media/mix.exs apps/salix_media/
COPY systems/apps/salix_meet/mix.exs apps/salix_meet/
COPY systems/apps/salix_meet_native/mix.exs apps/salix_meet_native/
COPY systems/apps/salix_voice/mix.exs apps/salix_voice/
COPY systems/apps/salix_signal/mix.exs apps/salix_signal/
COPY systems/apps/salix_signal_proto/mix.exs apps/salix_signal_proto/
COPY systems/apps/salix_mcp/mix.exs apps/salix_mcp/
COPY systems/apps/bridge_for_teams_core/mix.exs apps/bridge_for_teams_core/
COPY systems/apps/bridge_for_teams_web/mix.exs apps/bridge_for_teams_web/
COPY systems/config/config.exs config/
# Compile-time inputs that umbrella apps read while compiling — must be present
# BEFORE deps.compile (umbrella apps compile as path deps there), not just
# before the later `mix compile`:
#   * native/ — the verified kernel path dependency and the spinfoam fetch
#     script (`apps/salix_agent`'s `:spinfoam` compiler is a no-op here
#     because the fetch stage supplies the binary).
#   * salix_signal_proto's Makefile and C sources — its libsodium NIF builds
#     whenever the app compiles, including as an in-umbrella dependency.
#     salix_signal's libopus NIF (call media) likewise.
COPY systems/native native
COPY systems/apps/salix_signal_proto/Makefile apps/salix_signal_proto/Makefile
COPY systems/apps/salix_signal_proto/c_src apps/salix_signal_proto/c_src
COPY systems/apps/salix_signal/Makefile apps/salix_signal/Makefile
COPY systems/apps/salix_signal/c_src apps/salix_signal/c_src
COPY systems/connector/mac-mini-provisioner-install.sh connector/mac-mini-provisioner-install.sh
COPY systems/runtime-images/runtime-dependencies.lock.json runtime-images/runtime-dependencies.lock.json
COPY systems/private private
# rustler_precompiled downloads prebuilt NIFs (mdex_native and others) from
# GitHub releases; the builder's cache keeps them between builds.
# .deps-layer-id hashes the dependency-layer inputs before deps.compile
# (excluding config.exs, so runtime-only config edits do not throw away cached
# umbrella compilation while the deps layer still compiles fresh hex/path deps
# against config.exs).
RUN --mount=type=cache,target=/root/.cache/rustler_precompiled,sharing=locked \
    { \
      printf 'MIX_ENV=%s\nCOMMA_LOCAL_RECOMMENDATION_MOCK=%s\n' "$MIX_ENV" "$COMMA_LOCAL_RECOMMENDATION_MOCK"; \
      elixir --version; \
      rustc --version; \
      find mix.exs mix.lock apps native connector runtime-images private -type f -print0 \
        | LC_ALL=C sort -z \
        | xargs -0r sha256sum; \
    } | sha256sum | cut -d' ' -f1 > .deps-layer-id \
    && mix deps.get --only prod && mix deps.compile

# Source + release.
COPY systems/config config
COPY systems/apps apps
COPY --from=subscription-worker-builder /subscription_worker apps/salix_agent/priv/subscription_worker
COPY --from=tailcat-gateway-builder /tailcat_gateway apps/salix_agent/priv/tailcat_gateway
COPY --from=salix-vmm-worker-builder /salix_vmm_worker apps/salix_store/priv/salix_vmm_worker
COPY --from=tailnet-gateway-builder /tailnet_gateway apps/salix_agent/priv/tailnet_gateway
COPY --from=spinfoam-fetcher /out/spinfoam apps/salix_agent/priv/spinfoam
COPY --from=profiles-nif-builder /comma_profiles_nif.so apps/salix_agent/priv/native/comma_profiles_nif.so
# CommaWeb.RecommendationRuntime embeds the versioned recommendation template
# catalog at compile time. Keep the repository-level catalog as the SSOT and
# make that external resource available at the same absolute path produced by
# its source-tree-relative lookup inside this builder (`/resources/...`).
COPY resources/salix-system-files/recommendation-template-catalog.v1.json /resources/salix-system-files/recommendation-template-catalog.v1.json
# ProactiveWatch embeds the Skill's Loop program from the same resource root.
COPY resources/salix-system-files/skills/proactive/scripts/watch.c /resources/salix-system-files/skills/proactive/scripts/watch.c
COPY --from=bft-dashboard-builder /src/systems/apps/bridge_for_teams_web/priv/static/bft apps/bridge_for_teams_web/priv/static/bft
# BridgeForTeams.WhatsNew compares the dashboard's source with the previous
# version's to tell people what changed. It is not served.
COPY clients/apps/bft/src apps/bridge_for_teams_core/priv/dashboard_source
COPY systems/rel rel
COPY scripts/mix-build-cache.mjs /usr/local/lib/mix-build-cache.mjs
# Build the dashboard assets into priv/static before the release, which bundles
# each app's priv/. Harmless when the subsystem isn't run.
# Pre-installed tailwind/esbuild binaries come from /opt/comma-mix-assets (pinned
# in an earlier layer above), verified against config/config.exs before copying
# into _build/ so `mix assets.setup` sees them present and makes no OTP :ssl
# network calls.
# The Mix build cache keeps _build of the last successful build on the same
# dependency layer, and the sources it compiled, so `mix compile` recompiles
# only what changed (scripts/mix-build-cache.mjs). The release is always
# written again from the compiled build.
RUN --mount=type=cache,id=comma-mix-build-prod,target=/root/.cache/comma-mix-build,sharing=locked \
    set -eu; \
    key="$(cat .deps-layer-id)"; \
    node /usr/local/lib/mix-build-cache.mjs prune /root/.cache/comma-mix-build "$key" 2; \
    node /usr/local/lib/mix-build-cache.mjs restore --apps /app/apps "/root/.cache/comma-mix-build/$key" _build \
      /app/config /app/apps /app/rel /resources; \
    cfg_tw="$(awk '/^config :tailwind,/{f=1} f && /version:/{if (match($0, /"[^"]+"/)) {print substr($0, RSTART+1, RLENGTH-2); exit}} f && /^config :/ && !/^config :tailwind,/{f=0}' config/config.exs)"; \
    cfg_es="$(awk '/^config :esbuild,/{f=1} f && /version:/{if (match($0, /"[^"]+"/)) {print substr($0, RSTART+1, RLENGTH-2); exit}} f && /^config :/ && !/^config :esbuild,/{f=0}' config/config.exs)"; \
    if [ "$cfg_tw" != "$TAILWIND_VERSION" ] || [ "$cfg_es" != "$ESBUILD_VERSION" ]; then \
      echo "ERROR: systems/Dockerfile pinned asset versions (tailwind=${TAILWIND_VERSION}, esbuild=${ESBUILD_VERSION}) do not match config/config.exs (tailwind=${cfg_tw:-missing}, esbuild=${cfg_es:-missing}). Update TAILWIND_VERSION/ESBUILD_VERSION and their SHA-256 checksums in systems/Dockerfile." >&2; \
      exit 1; \
    fi; \
    mkdir -p _build; \
    cp -p /opt/comma-mix-assets/* _build/; \
    mix assets.setup; \
    mix assets.deploy; \
    mix compile; \
    mix release comma; \
    node /usr/local/lib/mix-build-cache.mjs save --apps /app/apps "/root/.cache/comma-mix-build/$key" _build

# ---- Stage 2: runtime ------------------------------------------------------
# MUST track the builder's Debian release. mdex_native ships a precompiled NIF
# that requires a newer glibc than bullseye provides, and OTP's crypto NIF must
# see the same OpenSSL ABI it linked against during release compilation.
FROM debian:trixie-slim AS runtime

# libssl3t64 provides libcrypto.so.3 (required by the crypto NIF — see above).
# Trixie ships OpenSSL 3.5, which gives `:crypto` ML-KEM.
# libsodium23 is the shared library behind the salix_signal_proto NIF.
# libopus0 is the shared library behind the salix_signal Opus NIF (call media)
# and the Membrane Opus NIFs; libsrtp2-1 is the one behind the ex_libsrtp NIF
# (salix_meet_native).
# spinfoam (Agent background Loops) embeds its own C compiler, so the
# runtime image carries no toolchain for it (DEPLOYMENT.md, "Background Loops").
# The upgrade brings the base image's own packages (apt, libc6, ...) up to the
# latest trixie-security fixes, which the base image tag can lag behind.
ARG RUNTIME_APT_REFRESH=local
RUN echo "${RUNTIME_APT_REFRESH}" >/dev/null \
    && apt-get update -y && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
      libstdc++6 libssl3t64 libsodium23 libopus0 libsrtp2-1 openssl libpcre2-8-0 ca-certificates curl ffmpeg libheif-examples libheif-plugin-libde265 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=cloud-sql-proxy-builder /out/cloud-sql-proxy /usr/local/bin/cloud-sql-proxy
COPY --from=silk-decoder-builder /out/silk-v3-decoder /usr/local/bin/silk-v3-decoder

# Non-root runtime identity. Keep the UID/GID explicit because the same image is
# also used by Kubernetes sidecars whose runAsNonRoot policy cannot validate a
# named USER before the container starts.
RUN groupadd --gid 10001 comma \
    && useradd --uid 10001 --gid 10001 --create-home --home-dir /opt/comma comma
WORKDIR /opt/comma
USER 10001:10001

COPY --from=elixir-builder --chown=comma /app/_build/prod/rel/comma ./
COPY --chown=comma resources/salix-system-files /etc/salix-system

ARG SALIX_APP_REVISION=unknown

ENV SALIX_APP_REVISION=${SALIX_APP_REVISION} \
    ALERT_ROUTER_PORT=4300 \
    SALIX_HTTP_PORT=4000 \
    SALIX_TRANSFER_PORT=4400 \
    BRIDGE_DASHBOARD_HTTP_PORT=4101 \
    LANG=C.UTF-8

# Alert Router ingress, Salix HTTP/SSE, Salix transfer, BridgeForTeams
# dashboard, EPMD, BEAM distribution (pin a range in your orchestrator; see
# DEPLOYMENT.md).
EXPOSE 4300 4000 4400 4101 4369 7443 9100-9110

HEALTHCHECK --interval=15s --timeout=3s --start-period=20s \
  CMD curl -sf http://127.0.0.1:${SALIX_HTTP_PORT}/health || exit 1

# `start` runs in the foreground. This image-level healthcheck targets Salix on
# `SALIX_HTTP_PORT`; non-Salix deployments must replace it. On Salix pods, the
# deployment pre-stop hook calls bin/comma rpc
# "SalixCluster.Drain.drain([])" before SIGTERM.
ENTRYPOINT ["bin/comma"]
CMD ["start"]

# Production releases carry the complete Agent VMM runtime bundle. Local
# compose targets the runtime stage above so ordinary backend development does
# not build browser and agent images that it cannot consume.
FROM runtime AS release
COPY --chown=comma systems/runtime-images/dist/manifest.json /opt/comma/runtime-images/manifest.json
COPY --chown=comma systems/install-artifacts/release-descriptor.json /opt/comma/install-artifacts/release-descriptor.json
