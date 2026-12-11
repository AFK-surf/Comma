#!/usr/bin/env bash
# The drills, with moto and the aws CLI in a venv of their own (VENV, default ~/.cache/inherit-switch-venv).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
V=${VENV:-$HOME/.cache/inherit-switch-venv}
if [ ! -x "$V/bin/moto_server" ] || [ ! -x "$V/bin/aws" ]; then python3 -m venv "$V" && "$V/bin/pip" -q install 'moto[server]' awscli; fi
export PATH="$V/bin:$PATH"
work=$(mktemp -d)
out=$(VENV=$V bash "$here/local-store.sh" "$work")
trap 'kill "$(cat "$work/moto.pid")" 2>/dev/null || true' EXIT
node "$here/drill.mjs" --endpoint "$(echo "$out" | awk '/ENDPOINT/{print $2}')" ${ONLY:+--only "$ONLY"}
