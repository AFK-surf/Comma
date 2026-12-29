#!/bin/sh
# Prints the input hash of the coding sandbox image at revision REV (default HEAD): the sha256 of the git tree
# entries of everything its build reads (excluding systems/station/pion/ and systems/station/test/). The Coding
# sandbox image workflow publishes the image of main under it (coding-sandbox/inputs/<hash>.json), and a Comma
# release gives Salix the manifest of its own revision's hash, so a release runs the sandbox image built from the
# same sources, however many commits since changed none of them. Only trees are read (unless --rev-script is passed
# and REV's script blob differs from this file): a clone without blobs (--filter=blob:none) is enough.
#
# Keep this list and the workflow's `paths` (.github/workflows/coding-sandbox-image.yml) the same.
set -eu
use_rev_script=0
if [ "${1:-}" = "--rev-script" ]; then
  use_rev_script=1
  shift
fi
rev=${1:-HEAD}
if [ "$use_rev_script" = 1 ]; then
  rev_line=$(git ls-tree --full-tree "$rev" -- systems/runtime-images/coding-sandbox/inputs.sh)
  if [ -n "$rev_line" ]; then
    self_blob=$(git hash-object "$0")
    rev_blob=$(printf '%s\n' "$rev_line" | awk '{print $3}')
    if [ "$rev_blob" != "$self_blob" ]; then
      script=$(git show "${rev}:systems/runtime-images/coding-sandbox/inputs.sh")
      printf '%s\n' "$script" | sh -s -- "$rev"
      exit 0
    fi
  fi
fi
# Read first, so that a revision git does not have fails here instead of hashing nothing.
raw=$(git -c core.quotePath=false ls-tree -r --full-tree "$rev" -- \
  systems/runtime-images/coding-sandbox \
  systems/runtime-images/export-sandbox-image.sh \
  systems/runtime-images/station \
  systems/runtime-images/runtime-dependencies.lock.json \
  systems/station \
  .github/actions/station-zig \
  .github/workflows/coding-sandbox-image.yml)
entries=$(printf '%s\n' "$raw" | awk -F '\t' 'NF >= 2 { p = $2; sub(/^"/, "", p); if (p !~ /^systems\/station\/(pion|test)\//) print }')
[ -n "$entries" ] || { echo "inputs.sh: no image inputs at $rev" >&2; exit 1; }
printf '%s\n' "$entries" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64
