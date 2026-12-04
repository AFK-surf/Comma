#!/usr/bin/env bash
# Builds comma_desktop (release) and packs it for this machine with Comma's fonts and app icon: macOS arm64
# `Comma.app` + `.dmg` + `.tar.gz`, Linux x86_64 `.tar.gz`. Prints the sizes (bytes) and the dynamic libraries the
# binary needs.
#
#   PIONC=<pionc2> [PION_QBE=… PION_RT_LIB=…] [FONT_DIR=<dir>] [ICON_DIR=<dir>] clients/pion/packages/comma_desktop/scripts/package.sh <out_dir>
#
# The fonts are clients/packages/ui/src/fonts' Inter and Geist Mono (WOFF2), made TrueType here (python3 with fontTools)
# unless FONT_DIR holds them already (InterVariable.ttf, GeistMono-Variable.ttf), with their licence (OFL). They go to
# `Comma.app/Contents/Resources/fonts` (macOS) and `resources/fonts` beside the executable (Linux), where the app looks
# for them first (src/main.pion `use_fonts`). The icon is the Electron app's (clients/apps/electron/build/icons/prod).
set -euo pipefail

out="${1:?usage: package.sh <out_dir>}"
here="$(cd "$(dirname "$0")/.." && pwd)"
clients="$(cd "$here/../../.." && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
: "${PIONC:?set PIONC to pionc2}"

"$PIONC" build --release -o "$out/comma_desktop.unstripped" "$here"
cp "$out/comma_desktop.unstripped" "$out/comma_desktop"
size_of() { wc -c < "$1" | tr -d ' '; }

# Comma's fonts as TrueType, and their licence.
fonts="$out/fonts"
mkdir -p "$fonts"
for n in InterVariable GeistMono-Variable; do
  if [ -n "${FONT_DIR:-}" ] && [ -f "$FONT_DIR/$n.ttf" ]; then
    cp "$FONT_DIR/$n.ttf" "$fonts/$n.ttf"
  elif [ ! -f "$fonts/$n.ttf" ]; then
    python3 -c "import sys; from fontTools.ttLib import TTFont; f=TTFont(sys.argv[1]); f.flavor=None; f.save(sys.argv[2])" \
      "$clients/packages/ui/src/fonts/$n.woff2" "$fonts/$n.ttf"
  fi
done
cp "$clients/packages/ui/src/fonts/LICENSE.txt" "$fonts/LICENSE.txt"
icons="${ICON_DIR:-$clients/apps/electron/build/icons/prod}"

sizes() {
  echo "== sizes (bytes)"
  echo "unstripped $(size_of "$out/comma_desktop.unstripped")"
  echo "stripped $(size_of "$out/comma_desktop")"
  for f in "$fonts"/*; do echo "font $(basename "$f") $(size_of "$f")"; done
}

case "$(uname -s)" in
  Darwin)
    strip -x "$out/comma_desktop"
    app="$out/Comma.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$out/comma_desktop" "$app/Contents/MacOS/comma_desktop"
    cp -R "$fonts" "$app/Contents/Resources/fonts"
    cp "$icons/icon.icns" "$app/Contents/Resources/AppIcon.icns"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>comma_desktop</string>
  <key>CFBundleIdentifier</key><string>surf.comma.desktop.pion</string>
  <key>CFBundleName</key><string>Comma</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <!-- the links it opens (comma:// and the staging channel's comma-staging://): the host says each to the app -->
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>surf.comma.desktop.pion</string>
      <key>CFBundleURLSchemes</key><array><string>comma</string><string>comma-staging</string></array>
    </dict>
  </array>
  <!-- the host's app identity: one run per person, notifications, the Dock's badge -->
  <key>LSEnvironment</key>
  <dict>
    <key>MBUI_APP_ID</key><string>surf.comma.desktop.pion</string>
    <key>MBUI_APP_NAME</key><string>Comma</string>
  </dict>
</dict>
</plist>
PLIST
    codesign --force --sign - "$app" >/dev/null 2>&1 || true
    tar -C "$out" -czf "$out/Comma-macos-arm64.tar.gz" Comma.app
    rm -f "$out/Comma-macos-arm64.dmg"
    hdiutil create -quiet -volname Comma -srcfolder "$app" -format UDZO -ov "$out/Comma-macos-arm64.dmg"
    echo "== otool -L"
    otool -L "$app/Contents/MacOS/comma_desktop"
    sizes
    echo "icon AppIcon.icns $(size_of "$app/Contents/Resources/AppIcon.icns")"
    echo "resources $(du -sk "$app/Contents/Resources" | cut -f1)KiB"
    echo "app_dir $(du -sk "$app" | cut -f1)KiB"
    echo "app_bytes $(find "$app" -type f -exec cat {} + | wc -c | tr -d ' ')"
    echo "tar_gz $(size_of "$out/Comma-macos-arm64.tar.gz")"
    echo "dmg $(size_of "$out/Comma-macos-arm64.dmg")"
    ;;
  Linux)
    strip "$out/comma_desktop"
    pkg="$out/comma-desktop-linux-x86_64"
    rm -rf "$pkg"
    mkdir -p "$pkg/resources"
    cp "$out/comma_desktop" "$pkg/comma_desktop"
    cp -R "$fonts" "$pkg/resources/fonts"
    cp "$icons/icon.png" "$pkg/resources/comma.png"
    cat > "$pkg/comma-desktop.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=Comma
Exec=env MBUI_APP_ID=surf.comma.desktop.pion MBUI_APP_NAME=Comma MBUI_SCHEMES=comma,comma-staging comma_desktop %u
Icon=comma
Categories=Office;
MimeType=x-scheme-handler/comma;x-scheme-handler/comma-staging;
DESKTOP
    tar -C "$out" -czf "$out/comma-desktop-linux-x86_64.tar.gz" comma-desktop-linux-x86_64
    echo "== ldd"
    ldd "$pkg/comma_desktop"
    sizes
    echo "icon comma.png $(size_of "$pkg/resources/comma.png")"
    echo "resources $(du -sk "$pkg/resources" | cut -f1)KiB"
    echo "pkg_dir $(du -sk "$pkg" | cut -f1)KiB"
    echo "pkg_bytes $(find "$pkg" -type f -exec cat {} + | wc -c | tr -d ' ')"
    echo "tar_gz $(size_of "$out/comma-desktop-linux-x86_64.tar.gz")"
    ;;
esac
