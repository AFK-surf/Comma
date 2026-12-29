#!/bin/sh
# Checks a station release laid out by bundle.sh in DIR for PLATFORM: every file bundle.sh puts there is there and not
# empty, the executables can run, skills/ is not empty, the Node it carries is .node-version's, and VERSION is COMMIT
# when one is given. CI checks a bundle it restores from its cache, and one it lays out, before it packs or caches it.
#   check-bundle.sh DIR PLATFORM [COMMIT]
set -eu
station=$(cd "$(dirname "$0")/.." && pwd)
dir=${1:?usage: check-bundle.sh DIR PLATFORM [COMMIT]}
platform=${2:?usage: check-bundle.sh DIR PLATFORM [COMMIT]}
commit=${3:-}
case "$platform" in
  darwin-arm64|linux-x64|linux-arm64|win32-x64) ;;
  *) echo "no such platform: $platform" >&2; exit 1 ;;
esac
bad=0
missing() { echo "station bundle $dir ($platform): $1" >&2; bad=1; }
# (a regular file of its own: a link would point the release outside it)
file() { [ -f "$dir/$1" ] && [ ! -L "$dir/$1" ] && [ -s "$dir/$1" ] || missing "no $1"; }
# (Windows runs an .exe by its name; elsewhere it needs its execute bit, which a cache keeps)
program() {
  file "$1"
  [ "$platform" = win32-x64 ] || [ ! -f "$dir/$1" ] || [ -x "$dir/$1" ] || missing "$1 is not executable"
}
if [ "$platform" = win32-x64 ]; then
  x=.exe node=node/node.exe
  program mesh/target/release/comma-station-w.exe
  program station/comma-desktop-screen.exe
  if [ "${COMMA_QCC_DRIVER_REQUIRED:-0}" = 1 ] || [ -e "$dir/station/comma-qcc-driver.exe" ]; then
    program station/comma-qcc-driver.exe
  fi
  if [ "${COMMA_STATION_PION_REQUIRED:-0}" = 1 ] || [ -e "$dir/station/comma-station-pion.exe" ]; then
    program station/comma-station-pion.exe
  fi
else
  x='' node=node/bin/node
fi
program "mesh/target/release/comma-station$x"
program "$node"
program "station/comma-runner$x"
program bin/comma-station
for f in station/main.js station/read/worker.js station/mesh.node station/scrcpy-server station/scrcpy-server.LICENSE \
  station/package.json VERSION; do
  file "$f"
done
if [ ! -d "$dir/station/skills" ] || [ -z "$(ls -A "$dir/station/skills")" ]; then missing "station/skills is empty or missing"; fi
if [ -n "$commit" ] && [ -f "$dir/VERSION" ] && [ "$(cat "$dir/VERSION")" != "$commit" ]; then
  missing "VERSION is $(cat "$dir/VERSION"), not $commit"
fi
# (the Node bundle.sh takes is this platform's, so it runs on the host that laid the bundle out and checks it)
if [ "$bad" = 0 ]; then
  want="v$(cat "$station/.node-version")"
  if raw=$("$dir/$node" --version 2>/dev/null); then got=$(printf '%s' "$raw" | tr -d '\r'); else got=; fi
  [ "$got" = "$want" ] || missing "$node --version is '${got}', not $want"
fi
if [ "$bad" = 0 ] && [ "$platform" = win32-x64 ] && [ -f "$dir/station/comma-station-pion.exe" ]; then
  case "${COMMA_STATION_PION_CHECK_VERSION:-auto}" in
    1) check_pion_ver=1 ;;
    0) check_pion_ver=0 ;;
    *)
      case "$(uname -s 2>/dev/null || true)" in
        MINGW*|MSYS*|CYGWIN*) check_pion_ver=1 ;;
        *) check_pion_ver=0 ;;
      esac
      ;;
  esac
  if [ "$check_pion_ver" = 1 ]; then
    if pion_raw=$("$dir/station/comma-station-pion.exe" --version 2>/dev/null); then
      pion_got=$(printf '%s' "$pion_raw" | tr -d '\r')
    else
      pion_got=
    fi
    case "$pion_got" in
      "comma-station-pion "*" roles:"*" commands:"*run*) ;;
      *) missing "station/comma-station-pion.exe --version is '${pion_got}', expected 'comma-station-pion <ver> roles:... commands:...run...'" ;;
    esac
  fi
fi
[ "$bad" = 0 ] || exit 1
echo "station bundle $dir ($platform): complete"
