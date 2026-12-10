#!/usr/bin/env bash
# The person's own computer end to end on this machine: the clients' iroh as the desktop app loads it and a station that
# speaks comma/mesh/1 with a station's API, both built from clients/packages/mesh/native (Rust 1.95.0), then
# `pionc run` of this package against them. Exits as the run does.
#
#   PIONC=<pionc2> clients/pion/packages/comma_net/mesh_e2e/run.sh
#   COMMA_MESH_LIB=<library> COMMA_MESH_STATION=<mesh_station> … run.sh   (built already: nothing is built)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
crate=$(cd "$here/../../../../packages/mesh/native" && pwd)
pionc="${PIONC:-pionc}"
case "$(uname -s)" in
  Darwin) name=libcomma_mesh.dylib ;;
  MINGW* | MSYS* | CYGWIN*) name=comma_mesh.dll ;;
  *) name=libcomma_mesh.so ;;
esac
if [ -z "${COMMA_MESH_LIB:-}" ] || [ -z "${COMMA_MESH_STATION:-}" ]; then
  target="${CARGO_TARGET_DIR:-$crate/target}"
  (cd "$crate" && cargo +1.95.0 rustc --release --locked --lib --crate-type cdylib && cargo +1.95.0 build --release --locked --example mesh_station)
  COMMA_MESH_LIB="${COMMA_MESH_LIB:-$target/release/$name}"
  COMMA_MESH_STATION="${COMMA_MESH_STATION:-$target/release/examples/mesh_station}"
fi
coproc STATION { "$COMMA_MESH_STATION"; }
trap 'kill "$STATION_PID" 2>/dev/null || true' EXIT
read -r line <&"${STATION[0]}"
id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([0-9a-f]*\)".*/\1/p')
addr=$(printf '%s' "$line" | sed -n 's/.*"addr":"\([^"]*\)".*/\1/p')
COMMA_MESH_LIB="$COMMA_MESH_LIB" COMMA_MESH_STATION_ID="$id" COMMA_MESH_STATION_ADDR="$addr" "$pionc" run "$here"
