#!/bin/bash
# The Comma target's "Bundle the client core" build phase: compiles the client core (clients/packages/core) to the
# Hermes bytecode the app carries (core.hbc), with the repository's Node tools, so `pnpm install` must have run at the
# repository root. The bundle is made again only when a source of it is newer than the one the app has.
set -euo pipefail
if [[ -n "${COMMA_PREBUILT_CORE_DIR:-}" ]]; then
  if [[ -n "${COMMA_PREBUILT_CORE_RC:-}" ]]; then
    rc_file="$COMMA_PREBUILT_CORE_RC"
    pid_file="${COMMA_PREBUILT_CORE_PID_FILE:-}"
    timeout_s="${COMMA_PREBUILT_CORE_TIMEOUT_S:-180}"
    if [[ ! "$timeout_s" =~ ^[0-9]+$ || "$timeout_s" -le 0 ]]; then
      echo "::error::Invalid COMMA_PREBUILT_CORE_TIMEOUT_S: $timeout_s" >&2
      exit 1
    fi
    deadline=$((SECONDS + timeout_s))
    pid=""
    if [[ -n "$pid_file" && -f "$pid_file" ]]; then
      pid="$(tr -d '[:space:]' < "$pid_file" || true)"
    fi
    while [[ ! -f "$rc_file" ]]; do
      if [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 ]] && ! kill -0 "$pid" 2>/dev/null; then
        for _ in 1 2 3 4 5 6 7 8 9 10; do
          [[ -f "$rc_file" ]] && break
          sleep 0.1
        done
        break
      fi
      if ((SECONDS >= deadline)); then
        echo "::error::Prebuilt client core timed out after ${timeout_s}s waiting for $rc_file" >&2
        exit 1
      fi
      sleep 0.2
    done
    rc=""
    [[ ! -f "$rc_file" ]] || rc="$(tr -d '[:space:]' < "$rc_file" || true)"
    if [[ "$rc" != "0" ]]; then
      echo "::error::Prebuilt client core failed (exit ${rc:-missing})" >&2
      if [[ "$rc" =~ ^[0-9]+$ && "$rc" -ge 1 && "$rc" -le 255 ]]; then
        exit "$rc"
      fi
      exit 1
    fi
  fi
  for artifact in mini-app-host.js dynamic-ui-host.js core.hbc; do
    if [[ ! -s "$COMMA_PREBUILT_CORE_DIR/$artifact" ]]; then
      echo "::error::COMMA_PREBUILT_CORE_DIR is missing non-empty $artifact ($COMMA_PREBUILT_CORE_DIR/$artifact)" >&2
      exit 1
    fi
  done
  dest="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
  mkdir -p "$dest"
  cp "$COMMA_PREBUILT_CORE_DIR/mini-app-host.js" "$COMMA_PREBUILT_CORE_DIR/dynamic-ui-host.js" "$COMMA_PREBUILT_CORE_DIR/core.hbc" "$dest/"
  exit 0
fi
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
apple="${COMMA_APPLE_DIR:?}"
packages="$apple/../../packages"
out="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/core.hbc"
sources=("$packages"/{core,core-kernel,chat-contract,session-contract,recommendation-contract,mesh,i18n}/src
  "$packages/core/scripts" "$apple/../../shared/i18n/messages" "$apple/../android/gradle/libs.versions.toml")
mini_app_out="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/mini-app-host.js"
mkdir -p "$(dirname "$mini_app_out")"
cd "$packages/core"
node scripts/mini-app-ios-bundle.mjs "$mini_app_out"
node scripts/dynamic-ui-ios-bundle.mjs "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/dynamic-ui-host.js"
if [[ -f "$out" ]] && [[ -z "$(find "${sources[@]}" -newer "$out" -print -quit 2>/dev/null)" ]]; then exit 0; fi
mkdir -p "$DERIVED_FILE_DIR" "$(dirname "$out")"
# Babel finds its plugins from the working directory: the core's, wherever the project was generated.
cd "$packages/core"
node scripts/mobile-bundle.ts "$DERIVED_FILE_DIR/core.js" "$out"
