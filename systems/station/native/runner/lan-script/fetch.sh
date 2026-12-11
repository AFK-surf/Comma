#!/usr/bin/env bash
# Fetches the pinned AFK-surf/Hardware firmware/components/lan_script sources
# into OUT and verifies every file against SHA256SUMS.
#
#   fetch.sh OUT=/path/to/lan-script             download pinned archive (cached)
#   LAN_SCRIPT_SRC=/path fetch.sh OUT=/path/out  copy from a local Hardware checkout
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
commit="$(tr -d '\r\n' < "$here/HARDWARE_COMMIT")"
cache_root="${COMMA_TOOL_CACHE:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/comma-tool-cache}"

out=""
for arg in "$@"; do
  case "$arg" in
    OUT=*) out="${arg#OUT=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [ -z "$out" ]; then
  echo 'usage: fetch.sh OUT=/path/to/lan-script' >&2
  exit 2
fi

digest() {
  local sum
  sum="$(sha256sum "$1" 2>/dev/null || shasum -a 256 "$1")"
  printf '%s' "${sum%% *}"
}

verify_dir() {
  local dir="$1"
  local expected rel actual
  while read -r expected rel; do
    [ -z "$expected" ] && continue
    if [ ! -f "$dir/$rel" ]; then
      return 1
    fi
    actual="$(digest "$dir/$rel")"
    if [ "$actual" != "$expected" ]; then
      return 1
    fi
  done < "$here/SHA256SUMS"
  return 0
}

if [ -d "$out" ] && verify_dir "$out"; then
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

src_dir=""
if [ -n "${LAN_SCRIPT_SRC:-}" ]; then
  src_dir="$LAN_SCRIPT_SRC"
else
  archive="$cache_root/hardware-lan-script-$commit.tar.gz"
  prefix="Hardware-$commit/firmware/components/lan_script"
  if [ -f "$archive" ] && tar -xzf "$archive" -C "$tmp" "$prefix" 2>/dev/null && verify_dir "$tmp/$prefix"; then
    src_dir="$tmp/$prefix"
  else
    rm -rf "$tmp/Hardware-$commit"
    url="https://github.com/AFK-surf/Hardware/archive/$commit.tar.gz"
    curl -fsSL --retry 3 -o "$tmp/hardware.tar.gz" "$url"
    tar -xzf "$tmp/hardware.tar.gz" -C "$tmp" "$prefix"
    if ! verify_dir "$tmp/$prefix"; then
      echo "lan-script: extracted files from $url do not match SHA256SUMS" >&2
      exit 1
    fi
    if mkdir -p "$cache_root" 2>/dev/null; then
      cp "$tmp/hardware.tar.gz" "$archive.$$" 2>/dev/null && mv -f "$archive.$$" "$archive" 2>/dev/null || true
    fi
    src_dir="$tmp/$prefix"
  fi
fi

if ! verify_dir "$src_dir"; then
  echo "lan-script: source files in $src_dir do not match SHA256SUMS" >&2
  exit 1
fi

stage="$tmp/stage"
mkdir -p "$stage"
while read -r expected rel; do
  [ -z "$expected" ] && continue
  mkdir -p "$stage/$(dirname "$rel")"
  cp "$src_dir/$rel" "$stage/$rel"
done < "$here/SHA256SUMS"

mkdir -p "$out"
while read -r expected rel; do
  [ -z "$expected" ] && continue
  mkdir -p "$out/$(dirname "$rel")"
  cp "$stage/$rel" "$out/$rel"
done < "$here/SHA256SUMS"

if ! verify_dir "$out"; then
  echo "lan-script: verification failed after installing into $out" >&2
  exit 1
fi
