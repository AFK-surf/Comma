#!/usr/bin/env bash
# Check that every generated file of clients/pion (`*_made.pion`) is current with the sources it is made from
# (clients/packages/ui, clients/packages/i18n, clients/packages/config, the clients' Central Icons imports, the brand
# PNGs, pnpm-lock.yaml's pins) and that the Pion packages use only messages that exist. Fetches the pinned Central Icons
# packages into <central-dir> first (kept when current) and touches $CENTRAL_READY, if set, once they are there.
# comma-pion-generated.yml runs this script. comma-pion-ci.yml runs check-i18n-usage.mjs and check-pion-guards.mjs directly.
set -euo pipefail
central=${1:?usage: check-generated.sh <central-dir>}
cd "$(dirname "$0")/../../.."

# The runner's Node: the generators need only its standard library. A major other than clients/.node-version's is
# flagged, since a generator's output may then differ.
want="$(sed -E 's/^v?([0-9]+).*/\1/' clients/.node-version)"
have="$(node -p 'process.versions.node.split(".")[0]')"
echo "node $(node --version) (clients/.node-version $(cat clients/.node-version))"
if [ "$want" != "$have" ]; then
  echo "::warning title=Node major differs::the runner's node is $(node --version), clients/.node-version is $(cat clients/.node-version)"
fi
node clients/pion/scripts/gen-tokens.mjs --check
node clients/pion/scripts/gen-i18n.mjs --check
node clients/pion/scripts/check-i18n-usage.mjs
node clients/pion/scripts/check-pion-guards.mjs
bash clients/pion/scripts/fetch-central.sh "$central"
if [ -n "${CENTRAL_READY:-}" ]; then touch "$CENTRAL_READY"; fi
node clients/pion/scripts/gen-icons.mjs --central "$central" --check
node clients/pion/scripts/gen-brand-logos.mjs --central "$central" --check
node clients/pion/scripts/gen-code-theme.mjs --central "$central" --check
node clients/pion/scripts/gen-file-type-icons.mjs --check
node clients/pion/scripts/gen-app-icon.mjs --check
node clients/pion/scripts/gen-whiteboard-normal-map.mjs --check
node clients/pion/scripts/gen-media-placeholder-shader.mjs --check
# comma_host's bundled frame host (dynamic_ui_host.js, from chat-contract's pion-host.ts) needs esbuild from the clients'
# install; client-checks.yml's typecheck runs the same check where it is installed.
if node -e "require.resolve('esbuild', { paths: ['clients/packages/core'] })" 2>/dev/null; then
  node clients/packages/core/scripts/dynamic-ui-pion-bundle.mjs --check
else
  echo "dynamic_ui_host.js: esbuild is not installed here; client-checks.yml's typecheck checks it"
fi
