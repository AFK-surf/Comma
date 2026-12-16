#!/usr/bin/env bash
# Run from clients. The VM has one desktop, so only the build overlaps tests.
set -euo pipefail

# The widget fixture builds its own Main, preload and document. Its dependency
# installs and warms Electron once, before either group can launch an app.
widget='apps/electron/e2e/dynamic-ui/runtime\.spec\.ts$'
tests=(pnpm exec playwright test --workers=1 --project=electron-shell-shared --project=electron-shell --grep-invert @mac)

(
  (cd apps/electron && node ./scripts/build-vite-bundles.mts) &&
    COMMA_SKIP_NATIVE_BUILD=1 pnpm --filter @comma/electron build:native
) &
build=$!
status=0
"${tests[@]}" "$widget" || status=$?
wait "$build" || status=$?
if (( status != 0 )); then exit "$status"; fi

# Keep the same project names and test IDs. The first run already completed
# electron-runtime-setup. Do not launch a second warmup.
exec "${tests[@]}" --no-deps --pass-with-no-tests "^(?!.*$widget)"
