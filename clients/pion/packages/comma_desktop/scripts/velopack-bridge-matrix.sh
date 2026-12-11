#!/usr/bin/env bash
# velopack-bridge.mjs against the real vpk 1.2.0, every way it can be asked: {macOS, Windows} x {not signed, signed} x
# {a clean environment, one full of VPK_* (vpk takes any option it is not given from VPK_<OPTION>), .NET found only
# through the host's per-architecture DOTNET_ROOT_<ARCH>}. The last external step is caught: `codesign` and `xcrun` on
# PATH are recorders (xcrun ends with 77, so nothing goes to Apple). Each cell prints the vpk command line, the exit
# code, what was made and what the recorders got, and is checked against what it must be: xcrun (notarytool) 0 times
# in every cell, a signed macOS cell signing exactly UpdateMac and the app. The vpk given is checked first: there, runs,
# and says it is 1.2.0. Run it on macOS after any change to velopack-bridge.mjs:
#
#   DOTNET_ROOT=<.NET> VPK=<vpk 1.2.0> bash clients/pion/packages/comma_desktop/scripts/velopack-bridge-matrix.sh
#
# Exit 0 when every cell is as it must be. Made-up signing values only; nothing leaves the machine.
set -uo pipefail
: "${VPK:?set VPK to the vpk 1.2.0 executable}"
# (the tool: there, it runs, and it is 1.2.0; its banner is in --help, it has no --version)
[ -f "$VPK" ] && [ -x "$VPK" ] || { echo "matrix: $VPK is not an executable" >&2; exit 2; }
banner="$("$VPK" --skip-updates --help 2>&1)" || { echo "matrix: $VPK --help failed" >&2; exit 2; }
printf '%s\n' "$banner" | grep -q '^ *Velopack CLI 1\.2\.0, ' || { echo "matrix: $VPK is not vpk 1.2.0: $(printf '%s\n' "$banner" | grep -m1 'Velopack CLI')" >&2; exit 2; }
echo "vpk: $VPK, Velopack CLI 1.2.0"
case "$(uname -m)" in arm64 | aarch64) arch_root=DOTNET_ROOT_ARM64 ;; *) arch_root=DOTNET_ROOT_X64 ;; esac
here="$(cd "$(dirname "$0")" && pwd)"
bridge="$here/velopack-bridge.mjs"
w="$(mktemp -d)"
trap 'rm -rf "$w"' EXIT

# The recorders, and vpk itself (for Windows behind its `[win]` cross-packing directive).
mkdir -p "$w/bin" "$w/binwin"
printf '#!/bin/sh\necho "codesign $*" >> "%s/calls"\nexit 0\n' "$w" > "$w/bin/codesign"
printf '#!/bin/sh\necho "xcrun $*" >> "%s/calls"\nexit 77\n' "$w" > "$w/bin/xcrun"
printf '#!/bin/sh\nexec "%s" "$@"\n' "$VPK" > "$w/bin/vpk"
printf '#!/bin/sh\nexec "%s" "[win]" "$@"\n' "$VPK" > "$w/binwin/vpk"
chmod +x "$w/bin/"* "$w/binwin/vpk"

# The two inheriting builds: a macOS app and a Windows folder with a native program (vpk's own update.exe).
inherit='{"version":"1.1.0-pion.1","versionCode":3,"channel":"staging","feedBase":"","identity":"inherit"}'
mac="$w/Comma Staging.app"
mkdir -p "$mac/Contents/MacOS" "$mac/Contents/Resources"
cp /usr/bin/true "$mac/Contents/MacOS/comma_desktop"
echo "$inherit" > "$mac/Contents/Resources/build.json"
cat > "$mac/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>surf.comma.desktop.staging</string><key>CFBundleExecutable</key><string>comma_desktop</string><key>CFBundleName</key><string>Comma Staging</string><key>CFBundleShortVersionString</key><string>1.1.0</string><key>CFBundleVersion</key><string>3</string></dict></plist>
PLIST
win="$w/Comma-windows-x86_64"
mkdir -p "$win/resources"
pe="$(find "$(dirname "$(readlink -f "$VPK" 2> /dev/null || echo "$VPK")")" -iname update.exe 2> /dev/null | head -1)"
[ -n "$pe" ] || pe="$(find "$(dirname "$VPK")" -iname update.exe | head -1)"
[ -n "$pe" ] || { echo "matrix: no update.exe beside $VPK" >&2; exit 2; }
cp "$pe" "$win/comma-staging.exe"
echo "$inherit" > "$win/resources/build.json"
touch "$w/made-up.keychain"

stuffed=(VPK_NOTARY_PROFILE=from-the-shell VPK_SIGN_APP_IDENTITY=from-the-shell VPK_KEYCHAIN="$w/made-up.keychain"
  VPK_SIGN_ENTITLEMENTS="$w/x.entitlements" VPK_SIGN_INSTALL_IDENTITY=from-the-shell VPK_NO_INST=false VPK_NO_PORTABLE=true
  VPK_CHANNEL=prod VPK_PACK_ID=from.the.shell VPK_OUTPUT_DIR="$w/elsewhere" VPK_SIGN_PARAMS=/from-the-shell
  VPK_SIGN_TEMPLATE="echo {{file}}" VPK_SKIP_VELOPACK_APP_CHECK=true VPK_SIGN_DISABLE_DEEP=false)
want_files="RELEASES-staging assets.staging.json releases.staging.json surf.comma.desktop.staging-1.1.0-pion.1-staging-full.nupkg surf.comma.desktop.staging-staging-Portable.zip"
failed=0

# cell <target> <signing> <environment>: runs it, prints it, checks it
cell() {
  local target="$1" signing="$2" envset="$3" out="$w/out-$1-$2-$3" app path args=() envs=() rc made xcrun sign signed_ok aumid
  : > "$w/calls"
  if [ "$target" = macos ]; then app="$mac"; path="$w/bin:$PATH"; else app="$win"; path="$w/binwin:$w/bin:$PATH"; fi
  args=(--app "$app" --version 1.1.0-pion.1 --out "$out")
  envs=(PATH="$path" HOME="$HOME" DOTNET_CLI_TELEMETRY_OPTOUT=1)
  if [ "$envset" = arch-root ]; then envs+=("$arch_root=${DOTNET_ROOT:-}"); else envs+=(DOTNET_ROOT="${DOTNET_ROOT:-}"); fi
  [ "$signing" = signed ] && envs+=(COMMA_MACOS_SIGN=1 COMMA_MACOS_SIGN_IDENTITY=made-up-identity COMMA_MACOS_KEYCHAIN="$w/made-up.keychain")
  [ "$envset" = vpk-env ] && envs+=("${stuffed[@]}")
  env -i "${envs[@]}" node "$bridge" "${args[@]}" > "$w/log" 2>&1
  rc=$?
  made="$(ls "$out" 2> /dev/null | tr '\n' ' ' | sed 's/ $//')"
  sign="$(grep -c '^codesign' "$w/calls")"
  xcrun="$(grep -c '^xcrun' "$w/calls")"
  # (what was signed: the last argument of each codesign call)
  signed_ok=0
  [ "$sign" = 2 ] && grep '^codesign' "$w/calls" | grep -q '/Contents/MacOS/UpdateMac$' && grep '^codesign' "$w/calls" | grep -q '\.app$' && signed_ok=1
  echo "== $target, $signing, $envset"
  grep -m1 '^velopack-bridge: vpk ' "$w/log" | sed 's/^velopack-bridge: /   /'
  # (the AppUserModelID the package names for shortcuts, its manifest's shortcutAumid: Windows the program's, macOS none)
  aumid="$(unzip -p "$out/surf.comma.desktop.staging-1.1.0-pion.1-staging-full.nupkg" '*.nuspec' 2> /dev/null | sed -n 's#.*<shortcutAumid>\(.*\)</shortcutAumid>.*#\1#p')"
  echo "   exit $rc; made: ${made:-nothing}; codesign x$sign, xcrun (notarytool) x$xcrun; shortcutAumid '${aumid}'"
  sed 's/^/   recorder: /' "$w/calls" | sed -E 's#(--entitlements|--keychain) [^ ]*#\1 <path>#g'
  # what it must be: made as it should, xcrun never, and signed exactly UpdateMac and the app where asked
  local ok=1
  [ "$rc" = 0 ] && [ "$made" = "$want_files" ] && [ "$xcrun" = 0 ] && [ ! -e "$w/elsewhere" ] || ok=0
  if [ "$target" = windows ]; then [ "$aumid" = surf.comma.desktop.staging ] || ok=0; else [ -z "$aumid" ] || ok=0; fi
  if [ "$target/$signing" = macos/signed ]; then [ "$signed_ok" = 1 ] || ok=0; else [ "$sign" = 0 ] || ok=0; fi
  if [ "$ok" = 1 ]; then echo "   as it must be"; else echo "   NOT AS IT MUST BE"; tail -5 "$w/log" | sed 's/^/   log: /'; failed=1; fi
}

for target in macos windows; do
  for signing in not-signed signed; do
    for envset in clean vpk-env arch-root; do cell "$target" "$signing" "$envset"; done
  done
done
[ "$failed" = 0 ] && echo "matrix: every cell as it must be" || echo "matrix: FAILED"
exit "$failed"
