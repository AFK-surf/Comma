#!/usr/bin/env bash
# Fetch the Central Icons packages Comma's clients pin (pnpm-lock.yaml) into <dir>/@central-icons-react/<package>, and
# @shikijs/themes into <dir>/@shikijs/themes and the TypeScript the clients pin (package.json) into <dir>/typescript,
# without running their install scripts, for scripts/gen-icons.mjs, scripts/gen-code-theme.mjs and
# scripts/gen-brand-logos.mjs --central <dir>.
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
# (TypeScript, which gen-brand-logos.mjs turns the logos' TSX into JavaScript with: the version the root package.json pins)
ts=$(sed -nE 's/.*"typescript": "([0-9.]+)".*/\1/p' "$(dirname "$lock")/package.json" | head -1)
if ! grep -q "\"version\": \"$ts\"" "$dir/typescript/package.json" 2>/dev/null; then
  rm -rf "${dir:?}/typescript"
  (cd "$tmp" && npm pack --silent --ignore-scripts "typescript@$ts" >/dev/null)
  mkdir -p "$dir/typescript"
  tar xzf "$tmp"/typescript-*.tgz -C "$dir/typescript" --strip-components=1
  rm -f "$tmp"/*.tgz
fi
