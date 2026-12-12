#!/bin/bash
# macOS, from clients/pion/packages/comma_desktop. PIONC points to the repo's pinned compiler.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
testfile="point_benchmark_$$_test.pion"
test ! -e "$testfile"
trap 'rm -f "$testfile" "$work/bench"; rmdir "$work"' EXIT
if [[ ${1:-all} != host ]]; then
  flags=(-O2)
  if [[ ${POINT_BASELINE:-0} == 1 ]]; then flags+=(-DPOINT_BASELINE); fi
  clang "${flags[@]}" -Wall -Werror tests/point_bench.m -framework Cocoa -framework ApplicationServices -o "$work/bench"
  "$work/bench"
fi
if [[ ${1:-all} != native ]]; then
  if [[ ${POINT_BASELINE:-0} == 1 ]]; then
    # The earlier host has one lock check. Only the new host has a revocation callback.
    sed '/h.revoked =/d' tests/point_host_bench.pion.in > "$testfile"
  else
    cp tests/point_host_bench.pion.in "$testfile"
  fi
  "$PIONC" test --filter point_host_benchmark .
fi
