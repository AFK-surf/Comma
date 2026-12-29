#!/bin/sh
# Lays out the Comma station's release in DIR (the desktop app carries it in its Resources; the runtime images put it
# in /opt/comma-station) for PLATFORM (default darwin-arm64): the station in TypeScript with its native parts, prebuilt
# (scripts/native.ts: launcher, mesh, runner) and the Node it runs on (scripts/node.sh). The layout, as Comma's
# station release has it:
#   DIR/mesh/target/release/comma-station   the launcher: `run --app DIR --data DATA [--with-parent] [-- …]`
#   DIR/node/bin/node
#   DIR/station/{main.js, read/worker.js, skills/, mesh.node,
#                comma-desktop-screen.exe (win32-x64), comma-runner, package.json}
#   DIR/bin/comma-station                            the command a standalone install runs
#   DIR/VERSION                                  the commit
# On win32-x64 the executables are .exe, the launcher has comma-station-w.exe (no window) beside it, and the Node
# is DIR/node/node.exe, where the launcher looks for it there.
#   bundle.sh DIR [darwin-arm64|linux-x64|linux-arm64|win32-x64]
set -eu
station=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?usage: bundle.sh DIR [PLATFORM]}
platform=${2:-darwin-arm64}
case "$platform" in
  darwin-arm64|linux-x64|linux-arm64|win32-x64) ;;
  *) echo "no such platform: $platform" >&2; exit 1 ;;
esac
native() { node "$station/scripts/native.ts" file "$1" "$platform"; }
x=; [ "$platform" = win32-x64 ] && x=.exe
launcher="$(native launcher)"
mesh="$(native mesh)"
runner="$(native runner)"
node="$("$station/scripts/node.sh" "$platform")"
(cd "$station" && pnpm run build >&2)
rm -rf "$out"
mkdir -p "$out/mesh/target/release" "$out/station/read"
if [ "$platform" = win32-x64 ]; then
  mkdir -p "$out/node"
  cp "$node" "$out/node/node.exe"
  # The launcher's artifact carries it (scripts/native.ts withHidden).
  cp "$(dirname "$launcher")/comma-station-w.exe" "$out/mesh/target/release/"
else
  mkdir -p "$out/node/bin"
  cp "$node" "$out/node/bin/node"
  # nodejs.org's macOS build keeps its local symbols (24 MB of its 122): they go, its exports (Node-API, for mesh.node)
  # stay. Stripping breaks nodejs.org's signature, so it is signed ad hoc until the desktop app signs what it carries.
  if [ "$platform" = darwin-arm64 ] && { [ "$(uname)" = Darwin ] || [ "${COMMA_TARGET_PLATFORM:-}" = darwin ]; }; then
    strip -x "$out/node/bin/node" 2>/dev/null
    codesign --sign - --force --identifier node "$out/node/bin/node"
  fi
fi
cp "$launcher" "$out/mesh/target/release/comma-station$x"
cp "$mesh" "$runner" "$out/station/"
# Windows' main display as a screen, beside main.js where src/screens/win-desktop.ts finds it.
if [ "$platform" = win32-x64 ]; then
  desktop_screen="$(native desktop-screen)"
  cp "$desktop_screen" "$out/station/"
  # Opt-in Windows staging binaries (keep unset for shared Prod/Staging cache bundles).
  if [ -n "${COMMA_QCC_DRIVER_BIN:-}" ]; then
    [ -f "$COMMA_QCC_DRIVER_BIN" ] && [ -s "$COMMA_QCC_DRIVER_BIN" ] || {
      echo "bundle.sh: COMMA_QCC_DRIVER_BIN missing or empty: $COMMA_QCC_DRIVER_BIN" >&2
      exit 1
    }
    cp "$COMMA_QCC_DRIVER_BIN" "$out/station/comma-qcc-driver.exe"
  fi
  if [ -n "${COMMA_STATION_PION_BIN:-}" ]; then
    [ -f "$COMMA_STATION_PION_BIN" ] && [ -s "$COMMA_STATION_PION_BIN" ] || {
      echo "bundle.sh: COMMA_STATION_PION_BIN missing or empty: $COMMA_STATION_PION_BIN" >&2
      exit 1
    }
    cp "$COMMA_STATION_PION_BIN" "$out/station/comma-station-pion.exe"
  fi
fi
# Beside main.js, where src/screens/android.ts finds it, with its license (docs/android-screen.md).
scrcpy_server="$(native scrcpy-server)"
cp "$scrcpy_server" "$out/station/scrcpy-server"
cp "$station/vendor/scrcpy/LICENSE" "$out/station/scrcpy-server.LICENSE"
cp "$station/dist/main.js" "$out/station/"
cp "$station/dist/read/worker.js" "$out/station/read/"
cp -R "$station/dist/skills" "$out/station/skills"
# The bundle is an ES module: said, so Node neither guesses nor takes the type of a package.json above the release.
printf '{"type":"module"}\n' > "$out/station/package.json"
mkdir -p "$out/bin"
cp "$station/bin/comma-station" "$out/bin/"
git -C "$station" rev-parse HEAD > "$out/VERSION"
