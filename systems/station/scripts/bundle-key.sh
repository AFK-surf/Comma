#!/bin/sh
# The cache key of the station release bundle.sh lays out for PLATFORM (CI keeps one per key): the SHA-256 of every
# tracked input's index entry, its mode, blob and path, so a renamed file or a changed execute bit is another key, as is
# any change to its content. The inputs: the station (its sources, natives, vendored crates and scripts, not its
# tests), the Profiles crate mesh.node links, @comma/mesh (the build bundles it), the pnpm workspace and lockfile, and
# the build recipe for this platform. As the index has them: a checkout's, so an edit not yet staged is not in the key.
#   bundle-key.sh PLATFORM [REPO]    prints comma-station-bundle-v1-<platform>-<sha256>
set -eu
platform=${1:?usage: bundle-key.sh PLATFORM [REPO]}
case "$platform" in
  darwin-arm64|linux-x64|linux-arm64|win32-x64) ;;
  *) echo "no such platform: $platform" >&2; exit 1 ;;
esac
repo=${2:-$(cd "$(dirname "$0")/../../.." && pwd)}
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
# Windows keeps its recipe separate from the Pion workflow. The Swift helper is
# packaged separately on macOS and is not an input to any Windows native part.
# systems/station/pion and systems/station/native/qcc-driver are never built by
# bundle.sh (aligned with release-inputs.sh).
if [ "$platform" = win32-x64 ]; then
  set -- .github/scripts/windows-station-bundle.sh ':(exclude,glob)systems/station/computer-use/native/macos/**/*.swift'
else
  set -- .github/workflows/comma-pion-desktop-staging.yml
fi
git -C "$repo" ls-files -s -z -- \
  systems/station systems/profiles clients/packages/mesh \
  package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc .gitattributes patches "$@" \
  ':(exclude)systems/station/pion' ':(exclude)systems/station/native/qcc-driver' \
  ':(exclude)systems/station/test' ':(exclude)systems/station/tests' \
  ':(exclude,glob)systems/station/**/*.test.*' ':(exclude,glob)systems/station/**/*.spec.*' \
  ':(exclude)clients/packages/mesh/test' > "$tmp"
[ -s "$tmp" ] || { echo "bundle-key.sh: no tracked inputs in $repo" >&2; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then sum=$(sha256sum < "$tmp"); else sum=$(shasum -a 256 < "$tmp"); fi
sum=${sum%% *}
case "$sum" in
  *[!0-9a-f]*|'') echo "bundle-key.sh: no SHA-256" >&2; exit 1 ;;
esac
[ ${#sum} -eq 64 ] || { echo "bundle-key.sh: no SHA-256" >&2; exit 1; }
echo "comma-station-bundle-v1-$platform-$sum"
