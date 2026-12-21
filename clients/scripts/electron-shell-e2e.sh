#!/usr/bin/env bash
# Run from clients. The VM has one desktop, so only the build overlaps tests.
set -euo pipefail

# The widget fixture builds its own Main, preload and document. Its dependency
# installs and warms Electron once, before either group can launch an app.
widget='apps/electron/e2e/dynamic-ui/runtime\.spec\.ts$'
tests=(../node_modules/.bin/playwright test --workers=1 --project=electron-shell-shared --project=electron-shell --grep-invert @mac)

COMMA_RECORDER_FIXTURE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/comma-shell.XXXXXX")"
export COMMA_RECORDER_FIXTURE_DIR
trap 'rm -rf "$COMMA_RECORDER_FIXTURE_DIR"' EXIT
(
  (cd apps/electron && node ./scripts/build-vite-bundles.mts)
  node apps/electron/e2e/prebuild-shell-fixtures.mts &
  fixtures=$!
  rc=0
  COMMA_SKIP_NATIVE_BUILD=1 ../node_modules/.bin/tsx apps/electron/scripts/build-native.ts || rc=$?
  wait "$fixtures" || rc=$?
  exit "$rc"
) &
build=$!
status=0
"${tests[@]}" "$widget" || status=$?
wait "$build" || status=$?
if (( status != 0 )); then exit "$status"; fi

# Keep the same project names and test IDs. The first run already completed
# electron-runtime-setup. Do not launch a second warmup.
# Electron and Vite have finished installing their runtime files.
pack_pid=""
if [[ -f "${COMMA_NODE_MODULES_DEFER_PACK_FILE:-}" ]]; then
  nice -n 10 bash ../.github/actions/setup-macos-cache/install-node-modules.sh \
    --pack-deferred "$COMMA_NODE_MODULES_DEFER_PACK_FILE" &
  pack_pid=$!
fi
"${tests[@]}" --no-deps --pass-with-no-tests "^(?!.*$widget)" || status=$?
if [[ -n "$pack_pid" ]]; then
  wait "$pack_pid" || echo "::warning::Could not save the E2E snapshot."
fi
exit "$status"
