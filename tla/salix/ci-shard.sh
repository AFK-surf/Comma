#!/usr/bin/env bash
# Balance the first shard against the other three plus the non-Salix suites.
# Shard 4 collects short checks and new configurations.
# The check.sh manifest remains the only coverage roster, including new configs.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in
  1|2|3|4) shard="$1" ;;
  *) echo "usage: $0 <1|2|3|4> [--list]" >&2; exit 2 ;;
esac
case "${2:-}" in
  ""|--list) ;;
  *) echo "unknown option: $2" >&2; exit 2 ;;
esac
roster="$(./check.sh --list)"
configs=()
while read -r cfg; do
  [[ -n "$cfg" ]] || continue
  case "$cfg" in
    HeadCommit|SessionHotArchive_DeepFaults) owner=1 ;;
    Lease|RpcDeliver_ExecutionWitness) owner=2 ;;
    SessionHotArchive_Safety|RpcDeliver_Safety) owner=3 ;;
    *) owner=4 ;;
  esac
  if [[ "$owner" == "$shard" ]]; then configs+=("$cfg"); fi
done <<< "$roster"
if [[ ${#configs[@]} -eq 0 ]]; then
  echo "empty TLA shard $shard" >&2
  exit 1
fi
if [[ "${2:-}" == --list ]]; then
  printf '%s\n' "${configs[@]}"
else
  exec ./check.sh "${configs[@]}"
fi
