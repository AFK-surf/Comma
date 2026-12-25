#!/usr/bin/env bash
# Makes the disk image a person installs Comma from: a window with the app beside the Applications folder, to drag it
# there. The Electron release (scripts/release-velopack.ts) and the Pion one (comma_desktop/scripts/package.sh) both
# use it.
#
#   build-dmg.sh --app <Comma.app> --channel prod|staging --format ULMO|ULFO --out <file.dmg>
#
# The app must be signed already: it goes in as it is. The caller signs and notarizes the disk image.
# The window's background and layout are committed files (generate-assets.mjs makes them).
set -euo pipefail

app="" channel="" format="" out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --app) app="${2:?}"; shift 2 ;;
    --channel) channel="${2:?}"; shift 2 ;;
    --format) format="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    *) echo "build-dmg.sh: unknown option $1" >&2; exit 2 ;;
  esac
done
here="$(cd "$(dirname "$0")" && pwd)"
[ -d "$app" ] || { echo "build-dmg.sh: no app at '$app'" >&2; exit 2; }
[ -n "$format" ] && [ -n "$out" ] || { echo "build-dmg.sh: --format and --out are required" >&2; exit 2; }
name="$(basename "$app" .app)"
# (the committed .DS_Store places the icons and finds the background by these names)
case "$channel:$name" in
  "prod:Comma" | "staging:Comma Staging") ;;
  *) echo "build-dmg.sh: no window layout for '$name' on channel '$channel'" >&2; exit 2 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
volume="$work/volume"
mkdir -p "$volume/.background"
ditto "$app" "$volume/$name.app"
ln -s /Applications "$volume/Applications"

# (both sizes in one file: Finder takes its display's)
for scale in 1 2; do
  sips -s format tiff -s formatOptions lzw "$here/assets/background-${scale}x.png" --out "$work/background-$scale.tiff" > /dev/null
done
tiffutil -cathidpicheck "$work/background-1.tiff" "$work/background-2.tiff" -out "$volume/.background/background.tiff" > /dev/null 2>&1
cp "$here/assets/$channel/DS_Store" "$volume/.DS_Store"
hdiutil create -quiet -volname "$name" -srcfolder "$volume" -fs APFS -format "$format" -ov "$out"
