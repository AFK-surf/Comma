#!/usr/bin/env bash
# The person's own computer end to end on this machine: the clients' iroh as the desktop app loads it and a station that
# speaks comma/mesh/1 with a station's API, both built from clients/packages/mesh/native (Rust 1.95.0), then
# `pionc run` of this package against them, twice: on the library and on the mesh in Pion (COMMA_MESH_BACKEND: `native`
# or `pion` for one of them alone). Exits 0 when each held.
#
#   PIONC=<pionc2> clients/pion/packages/comma_net/mesh_e2e/run.sh
#   COMMA_MESH_LIB=<library> COMMA_MESH_STATION=<mesh_station> COMMA_SALIX_RELAY=<salix_relay> … run.sh
#     (built already: nothing is built). A test Comma client relay (examples/salix_relay) and a second station carried
#     through it take the Salix part.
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

# One backend against peers of its own: a ticket opens one socket, once.
round() {
  start "$COMMA_SALIX_RELAY"
  local salix carried station ended=0
  salix=$(of "$said" url)
  start env MESH_STATION_SALIX="$salix" MESH_STATION_KEY=43 "$COMMA_MESH_STATION"
  carried=$said
  start "$COMMA_MESH_STATION"
  station=$said
  COMMA_MESH_BACKEND="$1" COMMA_MESH_LIB="$COMMA_MESH_LIB" COMMA_MESH_STATION_ID=$(of "$station" id) COMMA_MESH_STATION_ADDR=$(of "$station" addr) \
    COMMA_SALIX_URL="$salix" COMMA_CARRIED_ID=$(of "$carried" id) \
    "$pionc" run "$here" || ended=$?
  let_go
  return "$ended"
}

failed=0
for backend in ${COMMA_MESH_BACKEND:-native pion}; do
  echo "backend $backend"
  round "$backend" || failed=1
done
exit "$failed"
