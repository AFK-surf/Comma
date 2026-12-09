#!/usr/bin/env bash
# Builds comma_desktop (release) and packs it for this machine with Comma's fonts, the channel's app icon and the
# build's identity: macOS arm64 `.app` + `.zip` (what the app's updater takes) + `.dmg` + `.tar.gz`, Linux x86_64
# `.tar.gz` (what the app's updater takes, with its installer). Prints the sizes (bytes) and the dynamic libraries the
# binary needs.
#
#   PIONC=<pionc2> [PION_QBE=… PION_RT_LIB=…] clients/pion/packages/comma_desktop/scripts/package.sh <out_dir>
#     [--channel staging|prod] [--version <version>] [--version-code <n>] [--prebuilt <comma_desktop>]
#
# --channel (COMMA_CHANNEL, default staging): the app's name, bundle identifier, link scheme, icon
#   (clients/apps/electron/build/icons/<channel>, or ICON_DIR) and release feed: a staging build and a production build
#   are two apps side by side.
# --version-code (COMMA_VERSION_CODE, default 1): the build number the host updates by (CFBundleVersion; the VERSION
#   file's last number on Linux). Each release's code is higher than the last.
# --version (COMMA_VERSION, default 0.1.<code>): the version people see, <major>.<minor>.<patch>[-<suffix>].
# COMMA_FEED_BASE: the public base URL of the release feeds (src/release.pion: `<base>/comma/pion/<channel>/<platform>/
#   release.json`); without it the build asks no feed unless told one (--update-feed, COMMA_UPDATE_FEED).
# --prebuilt: a release build of comma_desktop made already (this script then builds nothing).
#
# The build's identity goes to `build.json` beside the fonts (src/release.pion reads it). The fonts are
# clients/packages/ui/src/fonts' Inter and Geist Mono (WOFF2), made TrueType here (python3 with fontTools) unless
# FONT_DIR holds them already (InterVariable.ttf, GeistMono-Variable.ttf), with their licence (OFL).
#
# macOS signing: with APPLE_SIGN_IDENTITY (or COMMA_MACOS_SIGN_IDENTITY, as clients/apps/electron/scripts/
# configure-macos-signing.sh sets it; COMMA_MACOS_KEYCHAIN its keychain) the app and the disk image are signed with
# that Developer ID under the hardened runtime, and with APPLE_NOTARY_PROFILE (or COMMA_MACOS_NOTARY_PROFILE, a
# notarytool keychain profile) both are notarized and stapled. Without them the app is signed ad hoc: it runs here, but
# the updater of an installed build takes only a build signed by the same Developer ID.
set -euo pipefail

out=""
prebuilt=""
mac_apps_host="${COMMA_MAC_APPS_HOST:-}"
notarize_mode="${COMMA_MACOS_NOTARIZE_MODE:-single}"
channel="${COMMA_CHANNEL:-staging}"
version="${COMMA_VERSION:-}"
code="${COMMA_VERSION_CODE:-1}"
while [ $# -gt 0 ]; do
  case "$1" in
    --channel) channel="${2:?--channel needs staging or prod}"; shift 2 ;;
    --version) version="${2:?--version needs a value}"; shift 2 ;;
    --version-code) code="${2:?--version-code needs a number}"; shift 2 ;;
    --prebuilt) prebuilt="${2:?--prebuilt needs a file}"; shift 2 ;;
    --mac-apps-host) mac_apps_host="${2:?--mac-apps-host needs a file}"; shift 2 ;;
    --notarize) notarize_mode="${2:?--notarize needs single or none}"; shift 2 ;;
    -*) echo "package.sh: unknown option $1" >&2; exit 2 ;;
    *) [ -z "$out" ] || { echo "package.sh: one output directory" >&2; exit 2; }; out="$1"; shift ;;
  esac
done
[ -n "$out" ] || { echo "usage: package.sh <out_dir> [--channel staging|prod] [--version <v>] [--version-code <n>] [--prebuilt <exe>] [--mac-apps-host <exe>] [--notarize single|none]" >&2; exit 2; }
case "$notarize_mode" in
  single | none) ;;
  *) echo "package.sh: --notarize must be single or none (got '$notarize_mode')" >&2; exit 2 ;;
esac
case "$code" in
  '' | *[!0-9]* | 0*) echo "package.sh: --version-code must be a whole number from 1 (got '$code')" >&2; exit 2 ;;
esac
[ "${#code}" -le 9 ] || { echo "package.sh: --version-code is too large" >&2; exit 2; }
version="${version:-0.1.$code}"
# (written into Info.plist, the installer and the feed: three numbers and an optional suffix, nothing else)
if ! printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
  echo "package.sh: --version must be <major>.<minor>.<patch>[-<suffix>] (got '$version')" >&2; exit 2
fi
case "$channel" in
  staging) app_name="Comma Staging"; bundle_id="surf.comma.desktop.pion.staging"; scheme="comma-staging"
    mac_stem="Comma-Staging"; linux_stem="comma-desktop-staging" ;;
  prod) app_name="Comma"; bundle_id="surf.comma.desktop.pion"; scheme="comma"
    mac_stem="Comma"; linux_stem="comma-desktop" ;;
  *) echo "package.sh: --channel must be staging or prod (got '$channel')" >&2; exit 2 ;;
esac

here="$(cd "$(dirname "$0")/.." && pwd)"
clients="$(cd "$here/../../.." && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
if [ -n "$prebuilt" ]; then
  cp "$prebuilt" "$out/comma_desktop.unstripped"
else
  : "${PIONC:?set PIONC to pionc2, or pass --prebuilt}"
  "$PIONC" build --release -o "$out/comma_desktop.unstripped" "$here"
fi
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
# The notification and request sounds (notificationSound.ts), played by src/desk.pion.
sounds="$out/sounds"
mkdir -p "$sounds"
cp "$clients/packages/app/src/components/notifications/assets/notification.wav" "$clients/packages/app/src/components/notifications/assets/request.wav" "$sounds/"
# The onboarding's intro and click (OnboardingSound.tsx), the Electron app's Opus files made 48 kHz stereo 16-bit WAV,
# played by src/onboarding_window.pion through the host's stream audio. Fail fast if conversion fails or no converter
# is available so a package is never shipped silently without onboarding audio (parity with package-win.ps1).
ffmpeg_bin=""
if [ -n "${COMMA_FFMPEG:-}" ] && [ -x "${COMMA_FFMPEG}" ]; then
  ffmpeg_bin="$COMMA_FFMPEG"
elif command -v ffmpeg > /dev/null 2>&1; then
  ffmpeg_bin="$(command -v ffmpeg)"
elif [ -x /opt/homebrew/bin/ffmpeg ]; then
  ffmpeg_bin="/opt/homebrew/bin/ffmpeg"
elif [ -x /usr/local/bin/ffmpeg ]; then
  ffmpeg_bin="/usr/local/bin/ffmpeg"
elif command -v python3 > /dev/null 2>&1; then
  cand="$(python3 -c 'import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())' 2>/dev/null | head -n 1 || true)"
  if [ -n "$cand" ] && [ -x "$cand" ]; then
    ffmpeg_bin="$cand"
  fi
fi
for n in intro click; do
  src="$clients/packages/app/src/components/onboarding/assets/onboarding-$n.webm"
  dst="$sounds/onboarding-$n.wav"
  if [ ! -f "$src" ]; then
    echo "package.sh: missing onboarding sound source $src" >&2
    exit 1
  fi
  if [ -z "$ffmpeg_bin" ]; then
    echo "package.sh: no ffmpeg (or python imageio-ffmpeg) found to convert onboarding-$n.webm; refusing to package without onboarding sounds" >&2
    exit 1
  fi
  "$ffmpeg_bin" -v error -y -i "$src" \
    -ar 48000 -ac 2 -c:a pcm_s16le -map_metadata -1 -fflags +bitexact -flags:a +bitexact "$dst"
  if [ ! -f "$dst" ] || [ "$(size_of "$dst")" -le 44 ]; then
    echo "package.sh: packaged onboarding sound is missing or empty: $dst" >&2
    exit 1
  fi
done
icons="${ICON_DIR:-$clients/apps/electron/build/icons/$channel}"

# The build's identity (src/release.pion), JSON-escaped by Node or Python, whichever is here.
build_json="$out/build.json"
if command -v node > /dev/null 2>&1; then
  node -e 'const [v,c,ch,b,o]=process.argv.slice(1);require("fs").writeFileSync(o,JSON.stringify({version:v,versionCode:Number(c),channel:ch,feedBase:b},null,2)+"\n")' \
    "$version" "$code" "$channel" "${COMMA_FEED_BASE:-}" "$build_json"
else
  python3 -c 'import json,sys;v,c,ch,b,o=sys.argv[1:];open(o,"w").write(json.dumps({"version":v,"versionCode":int(c),"channel":ch,"feedBase":b},indent=2)+"\n")' \
    "$version" "$code" "$channel" "${COMMA_FEED_BASE:-}" "$build_json"
fi

sizes() {
  echo "== build $version ($code, $channel)"
  echo "== sizes (bytes)"
  echo "unstripped $(size_of "$out/comma_desktop.unstripped")"
  echo "stripped $(size_of "$out/comma_desktop")"
  for f in "$fonts"/*; do echo "font $(basename "$f") $(size_of "$f")"; done
}

# (notarized by Apple and stapled: notarytool's JSON must say Accepted)
notarize() {
  local file="$1" said
  said="$(xcrun notarytool submit "$file" --keychain-profile "$notary" ${COMMA_MACOS_KEYCHAIN:+--keychain "$COMMA_MACOS_KEYCHAIN"} \
    --wait --output-format json)"
  echo "notarytool $(basename "$file"): $said"
  case "$said" in
    *'"status":"Accepted"'*) ;;
    *) echo "package.sh: notarization of $(basename "$file") was not accepted" >&2; return 1 ;;
  esac
}

case "$(uname -s)" in
  Darwin)
    case "$(uname -m)" in
      arm64 | aarch64) mac_arch="arm64" ;;
      x86_64 | amd64) mac_arch="x64" ;;
      *) mac_arch="$(uname -m)" ;;
    esac
    if [ -z "$mac_apps_host" ]; then
      mac_apps_src="$clients/apps/electron/native/macos/MacAppsHost"
      if [ ! -f "$mac_apps_src/Package.swift" ]; then
        echo "package.sh: MacAppsHost source not found at $mac_apps_src" >&2
        exit 1
      fi
      (cd "$mac_apps_src" && swift build -c release)
      mac_apps_host="$mac_apps_src/.build/release/MacAppsHost"
    fi
    if [ ! -f "$mac_apps_host" ]; then
      echo "package.sh: MacAppsHost binary not found at $mac_apps_host" >&2
      exit 1
    fi
    strip -x "$out/comma_desktop"
    app="$out/$app_name.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$out/comma_desktop" "$app/Contents/MacOS/comma_desktop"
    cp -R "$fonts" "$app/Contents/Resources/fonts"
    cp -R "$sounds" "$app/Contents/Resources/sounds"
    cp "$build_json" "$app/Contents/Resources/build.json"
    cp "$icons/icon.icns" "$app/Contents/Resources/AppIcon.icns"
    mac_apps_dst="$app/Contents/Resources/native/darwin/$mac_arch/MacAppsHost"
    mkdir -p "$(dirname "$mac_apps_dst")"
    cp "$mac_apps_host" "$mac_apps_dst"
    chmod 755 "$mac_apps_dst"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>comma_desktop</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>$app_name</string>
  <key>CFBundleDisplayName</key><string>$app_name</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <!-- the build number Invar's updater compares (hostapi::app_version) -->
  <key>CFBundleVersion</key><string>$code</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <!-- what macOS says when it asks for the microphone, system audio and the camera (dictation, recordings, a page's call) -->
  <key>NSMicrophoneUsageDescription</key><string>$app_name uses the microphone for dictation and recordings you start.</string>
  <key>NSAudioCaptureUsageDescription</key><string>$app_name captures system audio to record meetings you start.</string>
  <key>NSCameraUsageDescription</key><string>$app_name lets websites you allow use the camera.</string>
  <!-- the Mac apps plugins: MacAppsHost runs as Comma's child, so macOS attributes these permissions to Comma -->
  <key>NSCalendarsFullAccessUsageDescription</key><string>When you turn on Calendar in Plugins, Comma's Agent can read and create events for you.</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>When you turn on Reminders in Plugins, Comma's Agent can read and create reminders for you.</string>
  <key>NSContactsUsageDescription</key><string>When you turn on Contacts in Plugins, Comma's Agent can look up people's phone numbers and email addresses for you.</string>
  <key>NSAppleEventsUsageDescription</key><string>When you turn on Messages, Mail, Notes, Music or System Control in Plugins, Comma's Agent can use that app for you.</string>
  <!-- the channel's links: the host says each to the app -->
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>$bundle_id</string>
      <key>CFBundleURLSchemes</key><array><string>$scheme</string></array>
    </dict>
  </array>
  <!-- the host's app identity: one run per person, notifications, the Dock's badge -->
  <key>LSEnvironment</key>
  <dict>
    <key>MBUI_APP_ID</key><string>$bundle_id</string>
    <key>MBUI_APP_NAME</key><string>$app_name</string>
  </dict>
</dict>
</plist>
PLIST
    ident="${APPLE_SIGN_IDENTITY:-${COMMA_MACOS_SIGN_IDENTITY:-}}"
    notary="${APPLE_NOTARY_PROFILE:-${COMMA_MACOS_NOTARY_PROFILE:-}}"
    if [ -n "$ident" ]; then
      # Sign nested helpers inside-out before signing the outer .app bundle so hardened runtime & notarization succeed.
      codesign --force --options runtime --timestamp --entitlements "$here/scripts/entitlements.mac.plist" --sign "$ident" ${COMMA_MACOS_KEYCHAIN:+--keychain "$COMMA_MACOS_KEYCHAIN"} "$mac_apps_dst"
      codesign --force --options runtime --timestamp --entitlements "$here/scripts/entitlements.mac.plist" --sign "$ident" ${COMMA_MACOS_KEYCHAIN:+--keychain "$COMMA_MACOS_KEYCHAIN"} "$app"
      codesign --verify --strict --verbose=2 "$mac_apps_dst"
      codesign --verify --deep --strict --verbose=2 "$app"
      signed="Developer ID"
    else
      codesign --force --entitlements "$here/scripts/entitlements.mac.plist" --sign - "$mac_apps_dst"
      codesign --force --entitlements "$here/scripts/entitlements.mac.plist" --sign - "$app"
      codesign --verify --strict --verbose=2 "$mac_apps_dst"
      codesign --verify --deep --strict --verbose=2 "$app"
      signed="ad hoc"
    fi
    bash "$here/scripts/check-package-bundle.sh" "$app" --arch "$mac_arch"
    zip="$out/$mac_stem-$code-arm64-mac.zip"
    tgz="$out/$mac_stem-$code-arm64-mac.tar.gz"
    dmg="$out/$mac_stem-$code-arm64-mac.dmg"
    rm -f "$zip" "$tgz" "$dmg"
    hdiutil create -quiet -volname "$app_name" -srcfolder "$app" -format UDZO -ov "$dmg"
    if [ -n "$ident" ]; then
      codesign --force --timestamp --sign "$ident" ${COMMA_MACOS_KEYCHAIN:+--keychain "$COMMA_MACOS_KEYCHAIN"} "$dmg"
    fi
    if [ -n "$ident" ] && [ -n "$notary" ] && [ "$notarize_mode" = "single" ]; then
      # Single-pass Apple notarization: submitting the signed .dmg notarizes both the .dmg and the signed .app inside
      # it by CDHash in one notarytool round-trip (saves ~30s vs serial .zip + .dmg notarization).
      notarize "$dmg"
      xcrun stapler staple "$dmg" &
      ST_DMG=$!
      if ! xcrun stapler staple "$app"; then
        # Safety fallback if Apple's ticket lookup for the inner .app ever lags behind the .dmg.
        ditto -c -k --keepParent "$app" "$zip"
        notarize "$zip"
        xcrun stapler staple "$app"
        rm -f "$zip"
      fi
      wait "$ST_DMG"
      signed="Developer ID, notarized"
    fi
    # (the updater's release file: the stapled app when notarized, packed in parallel with the tar.gz archive)
    ditto -c -k --keepParent "$app" "$zip" &
    PID_ZIP=$!
    tar -C "$out" -czf "$tgz" "$app_name.app" &
    PID_TGZ=$!
    wait "$PID_ZIP"
    wait "$PID_TGZ"
    echo "== otool -L"
    otool -L "$app/Contents/MacOS/comma_desktop"
    sizes
    echo "signed $signed"
    echo "mac_apps_host $(size_of "$mac_apps_dst")"
    echo "icon AppIcon.icns $(size_of "$app/Contents/Resources/AppIcon.icns")"
    echo "resources $(du -sk "$app/Contents/Resources" | cut -f1)KiB"
    echo "app_dir $(du -sk "$app" | cut -f1)KiB"
    echo "app_bytes $(find "$app" -type f -exec cat {} + | wc -c | tr -d ' ')"
    echo "zip $(size_of "$zip") $(basename "$zip")"
    echo "tar_gz $(size_of "$tgz") $(basename "$tgz")"
    echo "dmg $(size_of "$dmg") $(basename "$dmg")"
    echo "release_file $zip"
    ;;
  Linux)
    strip "$out/comma_desktop"
    pkg="$out/$linux_stem"
    rm -rf "$pkg"
    mkdir -p "$pkg/resources"
    cp "$out/comma_desktop" "$pkg/comma_desktop"
    cp -R "$fonts" "$pkg/resources/fonts"
    cp -R "$sounds" "$pkg/resources/sounds"
    cp "$build_json" "$pkg/resources/build.json"
    cp "$icons/icon.png" "$pkg/resources/comma.png"
    # (Invar's Linux host reads the build number from VERSION's last number)
    case "$version" in
      *".$code") echo "$version" > "$pkg/VERSION" ;;
      *) echo "$version.$code" > "$pkg/VERSION" ;;
    esac
    # The installer: a person runs it from the unpacked folder, and the app's updater runs it from a newer build's
    # (Invar's linux_update.h: the folder holds the program, install.sh and VERSION).
    cat > "$pkg/install.sh" <<INSTALL
#!/bin/sh
# Installs $app_name for this user, or puts a newer build in its place: the folder copied to
# \${XDG_DATA_HOME:-~/.local/share}/$bundle_id/app, its menu entry and $scheme:// links written again.
set -eu
here="\$(cd "\$(dirname "\$0")" && pwd)"
data="\${XDG_DATA_HOME:-\$HOME/.local/share}"
dest="\$data/$bundle_id/app"
mkdir -p "\$data/$bundle_id" "\$data/applications"
if [ "\$here" != "\$dest" ]; then
  rm -rf "\$dest.new" "\$dest.old"
  cp -R "\$here" "\$dest.new"
  if [ -d "\$dest" ]; then mv "\$dest" "\$dest.old"; fi
  mv "\$dest.new" "\$dest"
  rm -rf "\$dest.old"
fi
cat > "\$data/applications/$bundle_id.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=$app_name
Exec=env MBUI_APP_ID=$bundle_id "MBUI_APP_NAME=$app_name" MBUI_SCHEMES=$scheme "\$dest/comma_desktop" %u
Icon=\$dest/resources/comma.png
Categories=Office;
MimeType=x-scheme-handler/$scheme;
DESKTOP
if command -v update-desktop-database > /dev/null 2>&1; then update-desktop-database "\$data/applications" > /dev/null 2>&1 || true; fi
if command -v xdg-mime > /dev/null 2>&1; then xdg-mime default "$bundle_id.desktop" x-scheme-handler/$scheme > /dev/null 2>&1 || true; fi
echo "$app_name \$(cat "\$dest/VERSION") installed in \$dest"
INSTALL
    chmod +x "$pkg/install.sh" "$pkg/comma_desktop"
    bash "$here/scripts/check-package-bundle.sh" "$pkg"
    tgz="$out/$linux_stem-$code-x64-linux.tar.gz"
    rm -f "$tgz"
    if command -v pigz > /dev/null 2>&1; then
      tar -C "$out" -cf - "$linux_stem" | pigz > "$tgz"
    else
      tar -C "$out" -czf "$tgz" "$linux_stem"
    fi
    echo "== ldd"
    ldd "$pkg/comma_desktop"
    sizes
    echo "icon comma.png $(size_of "$pkg/resources/comma.png")"
    echo "resources $(du -sk "$pkg/resources" | cut -f1)KiB"
    echo "pkg_dir $(du -sk "$pkg" | cut -f1)KiB"
    echo "pkg_bytes $(find "$pkg" -type f -exec cat {} + | wc -c | tr -d ' ')"
    echo "tar_gz $(size_of "$tgz") $(basename "$tgz")"
    echo "release_file $tgz"
    ;;
esac
