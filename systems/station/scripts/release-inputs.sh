#!/bin/sh
# Prints the input hash of the station's standalone release at revision REV (default HEAD): the sha256 of the git tree
# entries of what its build reads (excluding systems/station/pion/, systems/station/test/, and
# systems/station/native/qcc-driver/). station-release.yml
# publishes main's release under it (inputs/<hash>.json), and a Comma release pins the manifest of its own revision's
# hash. Only trees are read (unless --rev-script is passed and REV's script blob differs from this file).
#
# Keep each of these in station.yml's push `paths`: the release runs after that workflow.
set -eu
use_rev_script=0
if [ "${1:-}" = "--rev-script" ]; then
  use_rev_script=1
  shift
fi
rev=${1:-HEAD}
if [ "$use_rev_script" = 1 ]; then
  rev_line=$(git ls-tree --full-tree "$rev" -- systems/station/scripts/release-inputs.sh)
  if [ -n "$rev_line" ]; then
    self_blob=$(git hash-object "$0")
    rev_blob=$(printf '%s\n' "$rev_line" | awk '{print $3}')
    if [ "$rev_blob" != "$self_blob" ]; then
      script=$(git show "${rev}:systems/station/scripts/release-inputs.sh")
      printf '%s\n' "$script" | sh -s -- "$rev"
      exit 0
    fi
  fi
fi
raw=$(git -c core.quotePath=false ls-tree -r --full-tree "$rev" -- \
  systems/station \
  clients/packages/mesh \
  .github/actions/station-zig \
  .github/workflows/station-release.yml)
entries=$(printf '%s\n' "$raw" | awk -F '\t' 'NF >= 2 { p = $2; sub(/^"/, "", p); if (p !~ /^systems\/station\/(pion|test|native\/qcc-driver)\//) print }')
[ -n "$entries" ] || { echo "release-inputs.sh: no inputs at $rev" >&2; exit 1; }
printf '%s\n' "$entries" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64
