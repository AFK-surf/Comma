#!/usr/bin/env bash
# The drills' isolated store: a moto S3 server on 127.0.0.1, which keeps S3's conditional writes (If-None-Match: *,
# If-Match) but checks no permission. drill.mjs makes a bucket per case and loads fixture.mjs's feeds into it. Stand-in
# keys only; the endpoint is loopback, so nothing here can reach a real feed.
#
#   VENV=<venv with moto[server]> bash local-store.sh <workdir>
# Prints `ENDPOINT http://127.0.0.1:<port>` once the server answers, and leaves it running (its PID is in
# <workdir>/moto.pid).
set -euo pipefail
work=${1:?usage: local-store.sh <workdir>}
: "${VENV:?set VENV to a venv with moto[server]}"
mkdir -p "$work"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
"$VENV/bin/moto_server" -H 127.0.0.1 -p "$port" >"$work/moto.log" 2>&1 &
echo $! >"$work/moto.pid"
for _ in $(seq 100); do
  if curl -fsS "http://127.0.0.1:$port" >/dev/null 2>&1; then
    echo "ENDPOINT http://127.0.0.1:$port"
    exit 0
  fi
  sleep 0.1
done
echo "local-store: moto did not answer on $port" >&2
exit 1
