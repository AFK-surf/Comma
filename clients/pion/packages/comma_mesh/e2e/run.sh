#!/usr/bin/env bash
# The desktop's mesh end to end on this machine: the clients' iroh as the desktop app loads it, and a station that
# speaks comma/mesh/1, both built from clients/packages/mesh/native (Rust 1.95.0, as native.ts builds it), then
# `pionc run` of this package against them. A test Comma client relay (examples/salix_relay) and a second station
# carried through it take the Salix part. The whole runs twice, on the library and on the mesh in Pion
# (COMMA_MESH_BACKEND: `native` or `pion` for one of them alone). Exits 0 when each held.
#
#   PIONC=<pionc2> clients/pion/packages/comma_mesh/e2e/run.sh
#   COMMA_MESH_LIB=<library> COMMA_MESH_STATION=<mesh_station> COMMA_SALIX_RELAY=<salix_relay> … run.sh
#     (built already: nothing is built)
#   COMMA_IROH_RELAY=<iroh-relay> COMMA_HOME_STATION=<mesh_station that takes MESH_STATION_RELAY and
#     MESH_STATION_POLICY> … run.sh (stations at a home relay as well: without them that part is said not run)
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
home_log=$(mktemp)
home_conf=$(mktemp)
pids=()
let_go() {
  for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  pids=()
}
trap 'let_go; rm -f "$relay_log" "$home_log" "$home_conf"' EXIT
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
  : >"$relay_log"
  : >"$home_log"
  start env SALIX_RELAY_LOG="$relay_log" "$COMMA_SALIX_RELAY"
  local salix carried mdns station home_id="" home_salix_id="" home_relay=""
  salix=$(of "$said" url)
  start env MESH_STATION_SALIX="$salix" MESH_STATION_KEY=43 "$COMMA_MESH_STATION"
  carried=$said
  start env MESH_STATION_MDNS=1 MESH_STATION_KEY=44 "$COMMA_MESH_STATION"
  mdns=$said
  start "$COMMA_MESH_STATION"
  station=$said
  if [ -n "${COMMA_IROH_RELAY:-}" ] && [ -n "${COMMA_HOME_STATION:-}" ]; then
    printf 'enable_relay = true\nhttp_bind_addr = "127.0.0.1:0"\nenable_metrics = false\nenable_quic_addr_discovery = false\n' >"$home_conf"
    RUST_LOG=info "$COMMA_IROH_RELAY" --dev --config-path "$home_conf" >/dev/null 2>"$home_log" </dev/null &
    pids+=("$!")
    for _ in $(seq 100); do
      home_relay=$(sed -n 's/.*relay: serving on \(127\.0\.0\.1:[0-9]*\).*/http:\/\/\1/p' "$home_log")
      [ -n "$home_relay" ] && break
      sleep 0.1
    done
    # (each prefers the way its client does not: the client's own order is what counts)
    start env MESH_STATION_RELAY="$home_relay" MESH_STATION_SALIX="$salix" MESH_STATION_KEY=45 MESH_STATION_POLICY=relay-first "$COMMA_HOME_STATION"
    home_id=$(of "$said" id)
    start env MESH_STATION_RELAY="$home_relay" MESH_STATION_SALIX="$salix" MESH_STATION_KEY=46 MESH_STATION_POLICY=salix-first "$COMMA_HOME_STATION"
    home_salix_id=$(of "$said" id)
  fi
  local ended=0
  COMMA_MESH_BACKEND="$1" COMMA_MESH_LIB="$COMMA_MESH_LIB" COMMA_MESH_STATION_ID=$(of "$station" id) COMMA_MESH_STATION_ADDR=$(of "$station" addr) \
    COMMA_SALIX_URL="$salix" COMMA_SALIX_LOG="$relay_log" \
    COMMA_CARRIED_ID=$(of "$carried" id) COMMA_CARRIED_ADDR=$(of "$carried" addr) COMMA_MDNS_ID=$(of "$mdns" id) \
    COMMA_HOME_ID="$home_id" COMMA_HOME_SALIX_ID="$home_salix_id" COMMA_HOME_RELAY="$home_relay" \
    "$pionc" run "$here" || ended=$?
  let_go
  return "$ended"
}

# Which mesh runs, by what COMMA_MESH_BACKEND says to a process of its own: `backend <want> [<what it says>]`.
backend() {
  local says="is not set"
  if [ $# -gt 1 ]; then says="is '$2'"; fi
  echo "COMMA_MESH_BACKEND $says: the $1 one"
  env -u COMMA_MESH_BACKEND ${2+"COMMA_MESH_BACKEND=$2"} COMMA_BACKEND_WANT="$1" COMMA_MESH_LIB="$COMMA_MESH_LIB" "$pionc" run "$here"
}

failed=0
backend native || failed=1
for other in "" native Pion other pion-but-longer-than-any-name; do backend native "$other" || failed=1; done
backend pion pion || failed=1
for backend in ${COMMA_MESH_BACKEND:-native pion}; do
  round "$backend" || failed=1
done
exit "$failed"
