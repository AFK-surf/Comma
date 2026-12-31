#!/usr/bin/env bash
# Installs the pinned prebuilt monoid-link CLI
# (https://github.com/AFK-surf/monoid/releases) into OUT.
#
#   fetch.sh OUT=/path/to/monoid-link                  download the pinned release
#   MONOID_LINK_BIN=/path/monoid-link fetch.sh OUT=    copy a local binary instead
#
# The release tag is pinned in MONOID_LINK_VERSION and every binary's digest in
# SHA256SUMS (copied from the release), both next to this script.
#
# Exit 3 means this platform has no release binary; callers treat that as
# "monoid.link bot bridge unavailable on this node". Any other failure is an error.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
version="$(tr -d '\r\n' < "$here/MONOID_LINK_VERSION")"
out=""
for arg in "$@"; do
  case "$arg" in
    OUT=*) out="${arg#OUT=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [ -z "$out" ]; then
  echo 'usage: fetch.sh OUT=/path/to/monoid-link' >&2
  exit 2
fi
mkdir -p "$(dirname "$out")"

if [ -n "${MONOID_LINK_BIN:-}" ]; then
  install -m 0755 "$MONOID_LINK_BIN" "$out"
  "$out" --version >&2
  exit 0
fi

case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) asset=monoid-link-linux-x64 ;;
  Linux/aarch64 | Linux/arm64) asset=monoid-link-linux-arm64 ;;
  Darwin/x86_64) asset=monoid-link-darwin-x64 ;;
  Darwin/arm64) asset=monoid-link-darwin-arm64 ;;
  *)
    echo "monoid-link: no release binary for $(uname -s)/$(uname -m); bridge stays unavailable on this node" >&2
    exit 3
    ;;
esac

url="https://github.com/AFK-surf/monoid/releases/download/$version/$asset"
expected="$(awk -v a="$asset" '$2 == a { print $1 }' "$here/SHA256SUMS")"
if [ -z "$expected" ]; then
  echo "monoid-link: $asset is not listed in SHA256SUMS" >&2
  exit 1
fi

digest() {
  local sum
  sum="$(sha256sum "$1" 2>/dev/null || shasum -a 256 "$1")"
  printf '%s' "${sum%% *}"
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# COMMA_TOOL_CACHE keeps the verified binary between CI jobs, so a job does
# not depend on GitHub release downloads.
cached="${COMMA_TOOL_CACHE:+$COMMA_TOOL_CACHE/monoid-link-$version-$asset}"
if [ -n "$cached" ] && [ -f "$cached" ] && [ "$(digest "$cached")" = "$expected" ]; then
  cp "$cached" "$tmp/$asset"
else
  curl -fsSL --retry 3 -o "$tmp/$asset" "$url"
  actual="$(digest "$tmp/$asset")"
  if [ "$actual" != "$expected" ]; then
    echo "monoid-link: $asset digest $actual does not match pinned $expected" >&2
    exit 1
  fi
  if [ -n "$cached" ]; then
    mkdir -p "$COMMA_TOOL_CACHE"
    cp "$tmp/$asset" "$cached.$$" && mv -f "$cached.$$" "$cached"
  fi
fi
install -m 0755 "$tmp/$asset" "$out"
"$out" --version >&2
