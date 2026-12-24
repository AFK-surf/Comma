#!/usr/bin/env bash
# The desktop's mesh end to end on this machine: a station that speaks comma/mesh/1 through the Rust iroh, built from
# clients/packages/mesh/native (Rust 1.95.0), then `pionc run` of this package against it. A test Comma client relay
# (examples/salix_relay) and a second station carried through it take the Salix part. Exits 0 when it held.
#
#   PIONC=<pionc2> clients/pion/packages/comma_mesh/e2e/run.sh
#   COMMA_MESH_STATION=<mesh_station> COMMA_SALIX_RELAY=<salix_relay> … run.sh (built already: nothing is built)
#   COMMA_IROH_RELAY=<iroh-relay> COMMA_HOME_STATION=<mesh_station that takes MESH_STATION_RELAY and
#     MESH_STATION_POLICY> … run.sh (stations at a home relay as well: without them that part is said not run)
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

start env SALIX_RELAY_LOG="$relay_log" "$COMMA_SALIX_RELAY"
home_id="" home_salix_id="" home_relay=""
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
COMMA_MESH_STATION_ID=$(of "$station" id) COMMA_MESH_STATION_ADDR=$(of "$station" addr) \
  COMMA_SALIX_URL="$salix" COMMA_SALIX_LOG="$relay_log" \
  COMMA_CARRIED_ID=$(of "$carried" id) COMMA_CARRIED_ADDR=$(of "$carried" addr) COMMA_MDNS_ID=$(of "$mdns" id) \
  COMMA_HOME_ID="$home_id" COMMA_HOME_SALIX_ID="$home_salix_id" COMMA_HOME_RELAY="$home_relay" \
  "$pionc" run "$here"
