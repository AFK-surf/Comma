#!/usr/bin/env bash
# The person's own computer end to end on this machine: a station that speaks comma/mesh/1 through the Rust iroh, with a
# station's API, built from clients/packages/mesh/native (Rust 1.95.0), then `pionc run` of this package against it.
# Exits 0 when it held.
#
#   PIONC=<pionc2> clients/pion/packages/comma_net/mesh_e2e/run.sh
#   COMMA_MESH_STATION=<mesh_station> COMMA_SALIX_RELAY=<salix_relay> … run.sh (built already: nothing is built). A test
#     Comma client relay (examples/salix_relay) and a second station carried through it take the Salix part.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
crate=$(cd "$here/../../../../packages/mesh/native" && pwd)
pionc="${PIONC:-pionc}"
if [ -z "${COMMA_MESH_STATION:-}" ] || [ -z "${COMMA_SALIX_RELAY:-}" ]; then
  target="${CARGO_TARGET_DIR:-$crate/target}"
  (cd "$crate" && cargo +1.95.0 build --release --locked --features lookup --example mesh_station --example salix_relay)
  COMMA_MESH_STATION="${COMMA_MESH_STATION:-$target/release/examples/mesh_station}"
  COMMA_SALIX_RELAY="${COMMA_SALIX_RELAY:-$target/release/examples/salix_relay}"
fi
pids=()
let_go() {
  for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  pids=()
}
trap let_go EXIT
of() { printf '%s' "$1" | sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p"; }
# Starts what a coprocess runs, its standard input held open (each serves until that closes): the line it prints, `said`.
start() {
  { coproc PEER { "$@"; }; } 2>/dev/null
  pids+=("$PEER_PID")
  exec {held}>&"${PEER[1]}" {heard}<&"${PEER[0]}"
  read -r said <&"$heard"
}

start "$COMMA_SALIX_RELAY"
salix=$(of "$said" url)
start env MESH_STATION_SALIX="$salix" MESH_STATION_KEY=43 "$COMMA_MESH_STATION"
carried=$said
start "$COMMA_MESH_STATION"
station=$said
COMMA_MESH_STATION_ID=$(of "$station" id) COMMA_MESH_STATION_ADDR=$(of "$station" addr) \
  COMMA_SALIX_URL="$salix" COMMA_CARRIED_ID=$(of "$carried" id) \
  "$pionc" run "$here"
