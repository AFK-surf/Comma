#!/bin/sh
# apt-get update on a CI runner from the Ubuntu archive alone. The runner images also list Google's and
# Microsoft's repositories, which CI installs nothing from; when one of them is caught mid-publish its index
# fails its hash check and the whole update fails with it.
# On Blacksmith runners, /etc/apt/blacksmith-ubuntu-mirrors.txt lists archive.ubuntu.com ahead of
# azure.archive.ubuntu.com; when a mirror blackholes connections, APT waits its per-file timeout on every
# index and .deb before falling back. Probe the mirrorlist once and drop unreachable mirrors (fail-open
# if none respond) so both apt-get update and subsequent apt-get install use a responsive mirror.
set -eu

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

mirrors=/etc/apt/blacksmith-ubuntu-mirrors.txt
if [ -f "$mirrors" ] && command -v curl >/dev/null 2>&1; then
  filtered="$tmpdir/mirrors.txt"
  : > "$filtered"
  total=0
  kept=0
  while IFS= read -r line || [ -n "$line" ]; do
    clean=$(printf '%s\n' "$line" | tr -d '\r')
    trimmed=$(printf '%s\n' "$clean" | sed 's/^[[:space:]]*//')
    case "$trimmed" in
      ""|\#*) continue ;;
    esac
    url=$(printf '%s\n' "$trimmed" | awk '{print $1}')
    case "$url" in
      http://*|https://*)
        total=$((total + 1))
        if curl -fsSIL --connect-timeout 3 --max-time 5 "${url%/}/dists/" >/dev/null 2>&1; then
          printf '%s\n' "$clean" >> "$filtered"
          kept=$((kept + 1))
        else
          echo "apt-update-ubuntu: dropping unreachable mirror $url" >&2
        fi
        ;;
    esac
  done < "$mirrors"

  if [ "$kept" -gt 0 ] && [ "$kept" -lt "$total" ]; then
    sudo install -m 0644 "$filtered" "$mirrors"
  fi
fi

ubuntu=/etc/apt/sources.list.d/ubuntu.sources
if [ ! -f "$ubuntu" ]; then
  sudo apt-get update -o Acquire::http::Timeout=10 -o Acquire::https::Timeout=10 "$@"
  exit 0
fi
parts="$tmpdir/sources.list.d"
mkdir -p "$parts"
ln -s "$ubuntu" "$parts/ubuntu.sources"
sudo apt-get update -o Dir::Etc::SourceParts="$parts" -o Acquire::http::Timeout=10 -o Acquire::https::Timeout=10 "$@"
