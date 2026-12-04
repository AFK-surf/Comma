#!/usr/bin/env bash
# Fetch the Central Icons packages Comma's clients pin (pnpm-lock.yaml) into <dir>/@central-icons-react/<package>, and
# @shikijs/themes into <dir>/@shikijs/themes, without running their install scripts, for scripts/gen-icons.mjs and
# scripts/gen-code-theme.mjs --central <dir>.
set -euo pipefail
dir=${1:?usage: fetch-central.sh <dir>}
lock="$(cd "$(dirname "$0")/../../.." && pwd)/pnpm-lock.yaml"
mkdir -p "$dir/@central-icons-react"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$dir/@shikijs"
grep -oE "^  '(@central-icons-react/[a-z0-9.-]+|@shikijs/themes)@[0-9.]+'" "$lock" | tr -d " '" | sort -u | while read -r spec; do
  ver=${spec##*@}
  pkg=${spec%@*}
  # (kept when the version the lock pins is there already; fetched again when the lock moved on)
  if grep -q "\"version\": \"$ver\"" "$dir/$pkg/package.json" 2>/dev/null; then
    continue
  fi
  rm -rf "${dir:?}/$pkg"
  (cd "$tmp" && npm pack --silent --ignore-scripts "$spec" >/dev/null)
  mkdir -p "$dir/$pkg"
  tar xzf "$tmp"/*.tgz -C "$dir/$pkg" --strip-components=1
  rm -f "$tmp"/*.tgz
done
