#!/usr/bin/env bash
# The desktop's mesh end to end on this machine: the clients' iroh as the desktop app loads it, and a station that
# speaks comma/mesh/1, both built from clients/packages/mesh/native (Rust 1.95.0, as native.ts builds it), then
# `pionc run` of this package against them. A test Comma client relay (examples/salix_relay) and a second station
# carried through it take the Salix part. Exits as the run does.
#
#   PIONC=<pionc2> clients/pion/packages/comma_mesh/e2e/run.sh
#   COMMA_MESH_LIB=<library> COMMA_MESH_STATION=<mesh_station> COMMA_SALIX_RELAY=<salix_relay> … run.sh
#     (built already: nothing is built)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
crate=$(cd "$here/../../../../packages/mesh/native" && pwd)
pionc="${PIONC:-pionc}"
case "$(uname -s)" in
  Darwin) name=libcomma_mesh.dylib ;;
  MINGW* | MSYS* | CYGWIN*) name=comma_mesh.dll ;;
  *) name=libcomma_mesh.so ;;
esac
if [ -z "${COMMA_MESH_LIB:-}" ] || [ -z "${COMMA_MESH_STATION:-}" ] || [ -z "${COMMA_SALIX_RELAY:-}" ]; then
  target="${CARGO_TARGET_DIR:-$crate/target}"
  (cd "$crate" && cargo +1.95.0 rustc --release --locked --features lookup --lib --crate-type cdylib && cargo +1.95.0 build --release --locked --features lookup --example mesh_station --example salix_relay)
  COMMA_MESH_LIB="${COMMA_MESH_LIB:-$target/release/$name}"
  COMMA_MESH_STATION="${COMMA_MESH_STATION:-$target/release/examples/mesh_station}"
  COMMA_SALIX_RELAY="${COMMA_SALIX_RELAY:-$target/release/examples/salix_relay}"
fi
relay_log=$(mktemp)
coproc RELAY { SALIX_RELAY_LOG="$relay_log" "$COMMA_SALIX_RELAY"; }
read -r relay_line <&"${RELAY[0]}"
salix=$(printf '%s' "$relay_line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
coproc CARRIED { MESH_STATION_SALIX="$salix" MESH_STATION_KEY=43 "$COMMA_MESH_STATION"; }
read -r carried_line <&"${CARRIED[0]}"
coproc MDNS { MESH_STATION_MDNS=1 MESH_STATION_KEY=44 "$COMMA_MESH_STATION"; }
read -r mdns_line <&"${MDNS[0]}"
coproc STATION { "$COMMA_MESH_STATION"; }
trap 'kill "$STATION_PID" "$CARRIED_PID" "$MDNS_PID" "$RELAY_PID" 2>/dev/null || true' EXIT
read -r line <&"${STATION[0]}"
id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([0-9a-f]*\)".*/\1/p')
addr=$(printf '%s' "$line" | sed -n 's/.*"addr":"\([^"]*\)".*/\1/p')
COMMA_MESH_LIB="$COMMA_MESH_LIB" COMMA_MESH_STATION_ID="$id" COMMA_MESH_STATION_ADDR="$addr" \
  COMMA_SALIX_URL="$salix" COMMA_SALIX_LOG="$relay_log" \
  COMMA_CARRIED_ID=$(printf '%s' "$carried_line" | sed -n 's/.*"id":"\([0-9a-f]*\)".*/\1/p') \
  COMMA_CARRIED_ADDR=$(printf '%s' "$carried_line" | sed -n 's/.*"addr":"\([^"]*\)".*/\1/p') \
  COMMA_MDNS_ID=$(printf '%s' "$mdns_line" | sed -n 's/.*"id":"\([0-9a-f]*\)".*/\1/p') \
  "$pionc" run "$here"
