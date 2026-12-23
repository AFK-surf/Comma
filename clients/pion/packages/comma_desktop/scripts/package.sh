#!/usr/bin/env bash
# Builds comma_desktop (release) and packs it for this machine with Comma's fonts, the channel's app icon and the
# build's identity: macOS arm64 `.app` + `.zip` (what the app's updater takes) + `.dmg` + `.tar.gz`, Linux x86_64
# `.tar.gz` (what the app's updater takes, with its installer). Prints the sizes (bytes) and the dynamic libraries the
# binary needs.
#
#   PIONC=<pionc2> [PION_QBE=… PION_RT_LIB=…] clients/pion/packages/comma_desktop/scripts/package.sh <out_dir>
#     [--channel staging|prod] [--identity own|inherit] [--version <version>] [--version-code <n>] [--prebuilt <comma_desktop>]
#
# --channel (COMMA_CHANNEL, default staging): the app's name, bundle identifier, link scheme, icon
#   (clients/apps/electron/build/icons/<channel>, or ICON_DIR) and release feed: a staging build and a production build
#   are two apps side by side.
# --identity (COMMA_IDENTITY, default own): `own` is the app beside the Electron app (`surf.comma.desktop.pion[.staging]`);
#   `inherit` takes the Electron app's bundle identifier (`surf.comma.desktop[.staging]`,
#   clients/apps/electron/src/release-config.ts) for the build that replaces it in place, with a data directory, a secret
#   store entry and a feed of its own (src/release.pion). This script makes no disk image, zip or tar for it (and removes
#   this channel and build number's, left by an earlier run in the folder; others' stay), only the app, whose path it
#   prints last (`app <path>`). macOS only: the Electron app has no Linux build. build.json's identity is what the packed
#   program says it is (`comma_desktop --build-identity`), never this option's word: a program that says otherwise is
#   not packed.
# --version-code (COMMA_VERSION_CODE, default 1): the build number the host updates by (CFBundleVersion; the VERSION
#   file's last number on Linux). Each release's code is higher than the last.
# --version (COMMA_VERSION, default 0.1.<code>): the version people see, <major>.<minor>.<patch>[-<suffix>].
# COMMA_FEED_BASE: the public base URL of the release feeds (src/release.pion: `<base>/comma/pion/<channel>/<platform>/
#   release.json`); without it the build asks no feed unless told one (--update-feed, COMMA_UPDATE_FEED).
# --prebuilt: a release build of comma_desktop made already (this script then builds nothing).
# --mesh-lib (COMMA_MESH_LIB): the clients' iroh the app reaches stations with (clients/pion/packages/comma_mesh), put in
#   resources/native/<os>/<arch>/; without it, R2's prebuilt one (systems/station/scripts/native.ts fetch client-mesh)
#   when there is one, else none, said so: that build reaches no station. With --staging-full a build with none fails.
#   COMMA_MESH_FETCH=0: never fetch R2's (an offline test then sees only --mesh-lib / COMMA_MESH_LIB).
# --notch-host (COMMA_NOTCH_HOST): the notch's helper made already; without it, built here
#   (clients/apps/electron/native/macos/NotchHost, `swift build -c release`, as the Electron app's). macOS only.
# --file-card-host (COMMA_PROACTIVE_FILE_CARD_HOST): Proactivity's file card helper made already; without it, built here
#   (clients/apps/electron/native/macos/ProactiveFileCardHost, `swift build -c release`). macOS only.
# --computer-use-app (COMMA_COMPUTER_USE_APP): Proactivity's sensor, CommaComputerUseHelper.app, made already; without
#   it, made here (systems/station/computer-use/scripts/package-computer-use-helper.sh). Its bundle identifier is the
#   app's `<bundle id>.computer-use` (as the Electron app's: macOS keeps its permissions by it). macOS only.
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
notch_host="${COMMA_NOTCH_HOST:-}"
file_card_host="${COMMA_PROACTIVE_FILE_CARD_HOST:-}"
computer_use_app="${COMMA_COMPUTER_USE_APP:-}"
synch_bin="${COMMA_SYNCH_BIN:-}"
mesh_lib="${COMMA_MESH_LIB:-}"
station_bundle_arg="${COMMA_STATION_BUNDLE:-}"
opendropkit_bin="${COMMA_OPENDROPKIT:-}"
sleep_guard_bin="${COMMA_SLEEP_GUARD_DAEMON:-}"
sleep_guard_plist="${COMMA_SLEEP_GUARD_PLIST:-}"
skydive_host_bin="${COMMA_SKYDIVE_HOST:-}"
skydive_rtc_lib="${COMMA_SKYDIVE_RTC:-}"
staging_full="${COMMA_STAGING_FULL:-0}"
notarize_mode="${COMMA_MACOS_NOTARIZE_MODE:-single}"
channel="${COMMA_CHANNEL:-staging}"
identity="${COMMA_IDENTITY:-own}"
version="${COMMA_VERSION:-}"
code="${COMMA_VERSION_CODE:-1}"
while [ $# -gt 0 ]; do
  case "$1" in
    --channel) channel="${2:?--channel needs staging or prod}"; shift 2 ;;
    --identity) identity="${2:?--identity needs own or inherit}"; shift 2 ;;
    --version) version="${2:?--version needs a value}"; shift 2 ;;
    --version-code) code="${2:?--version-code needs a number}"; shift 2 ;;
    --prebuilt) prebuilt="${2:?--prebuilt needs a file}"; shift 2 ;;
    --mac-apps-host) mac_apps_host="${2:?--mac-apps-host needs a file}"; shift 2 ;;
    --notch-host) notch_host="${2:?--notch-host needs a file}"; shift 2 ;;
    --file-card-host) file_card_host="${2:?--file-card-host needs a file}"; shift 2 ;;
    --computer-use-app) computer_use_app="${2:?--computer-use-app needs an app}"; shift 2 ;;
    --synch) synch_bin="${2:?--synch needs a file}"; shift 2 ;;
    --mesh-lib) mesh_lib="${2:?--mesh-lib needs a file}"; shift 2 ;;
    --station-bundle) station_bundle_arg="${2:?--station-bundle needs a directory}"; shift 2 ;;
    --opendropkit) opendropkit_bin="${2:?--opendropkit needs a file}"; shift 2 ;;
    --sleep-guard) sleep_guard_bin="${2:?--sleep-guard needs a file}"; shift 2 ;;
    --sleep-guard-plist) sleep_guard_plist="${2:?--sleep-guard-plist needs a file}"; shift 2 ;;
    --skydive-host) skydive_host_bin="${2:?--skydive-host needs a file}"; shift 2 ;;
    --skydive-rtc) skydive_rtc_lib="${2:?--skydive-rtc needs a file}"; shift 2 ;;
    --staging-full) staging_full=1; shift ;;
    --notarize) notarize_mode="${2:?--notarize needs single or none}"; shift 2 ;;
    -*) echo "package.sh: unknown option $1" >&2; exit 2 ;;
    *) [ -z "$out" ] || { echo "package.sh: one output directory" >&2; exit 2; }; out="$1"; shift ;;
  esac
done
[ -n "$out" ] || { echo "usage: package.sh <out_dir> [--channel staging|prod] [--version <v>] [--version-code <n>] [--prebuilt <exe>] [--mac-apps-host <exe>] [--notch-host <exe>] [--file-card-host <exe>] [--computer-use-app <app>] [--synch <exe>] [--mesh-lib <lib>] [--station-bundle <dir>] [--opendropkit <exe>] [--sleep-guard <exe>] [--sleep-guard-plist <plist>] [--staging-full] [--notarize single|none]" >&2; exit 2; }
if [ "$staging_full" = "1" ]; then
  COMMA_STATION_REQUIRED=1
  COMMA_SYNCH_REQUIRED=1
  COMMA_OPENDROPKIT_REQUIRED=1
  COMMA_SLEEP_GUARD_REQUIRED=1
  COMMA_SKYDIVE_REQUIRED=1
fi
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
own_bundle_id="$bundle_id"
case "$channel" in staging) electron_bundle_id="surf.comma.desktop.staging" ;; *) electron_bundle_id="surf.comma.desktop" ;; esac
case "$identity" in
  own) ;;
  # (the Electron app's: its name and link scheme are the same as an own build's)
  inherit)
    bundle_id="$electron_bundle_id"
    [ "$(uname -s)" = "Darwin" ] || { echo "package.sh: --identity inherit is a macOS build (the Electron app has no Linux build)" >&2; exit 2; } ;;
  *) echo "package.sh: --identity must be own or inherit (got '$identity')" >&2; exit 2 ;;
esac

here="$(cd "$(dirname "$0")/.." && pwd)"
clients="$(cd "$here/../../.." && pwd)"
repo="$(cd "$clients/.." && pwd)"
archive="$repo/systems/station/scripts/package-archive.py"
# Puts the clients' iroh for native.ts target $1 into directory $2 (--mesh-lib, else R2's prebuilt one), and says
# where; nothing when there is none.
bundle_mesh() {
  local src="$mesh_lib" dir
  if [ -z "$src" ] && [ "${COMMA_MESH_FETCH:-1}" != "0" ] && command -v node > /dev/null 2>&1 && dir="$(node "$repo/systems/station/scripts/native.ts" fetch client-mesh "$1" 2> /dev/null)"; then
    src="$(find "$dir" -maxdepth 1 -type f -name '*comma_mesh*' | head -1)"
  fi
  if [ -z "$src" ]; then
    # (a Staging build people are moved to reaches their stations: its mesh library is required, never a note)
    if [ "$staging_full" = "1" ]; then
      echo "package.sh: --staging-full set but no mesh library for $1 (--mesh-lib / COMMA_MESH_LIB, or R2's prebuilt client-mesh through node): this build would reach no station" >&2
      exit 1
    fi
    echo "package.sh: note: no mesh library for $1 (set --mesh-lib / COMMA_MESH_LIB): this build reaches no station" >&2
    return 0
  fi
  [ -f "$src" ] || { echo "package.sh: mesh library not found at $src" >&2; exit 1; }
  mkdir -p "$2"
  cp "$src" "$2/$(basename "$src")"
  mesh_dst="$2/$(basename "$src")"
}
mesh_dst=""
mkdir -p "$out"
out="$(cd "$out" && pwd)"
if [ -n "$prebuilt" ]; then
  cp "$prebuilt" "$out/comma_desktop.unstripped"
else
  : "${PIONC:?set PIONC to pionc2, or pass --prebuilt}"
  (
    # Match LSMinimumSystemVersion without changing the Swift helper builds.
    if [ "$(uname -s)" = Darwin ]; then export MACOSX_DEPLOYMENT_TARGET=13.0; fi
    "$PIONC" build --release -o "$out/comma_desktop.unstripped" "$here"
  )
fi
cp "$out/comma_desktop.unstripped" "$out/comma_desktop"
# Runs a program for at most $1 seconds (killed after; exit 142): perl's alarm, there on macOS and Linux alike.
within() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }
# (Velopack's lifecycle hooks, `--veloapp-updated` and the others, answered with exit 0 at once: no data directory, no
# window, no station; src/opts.pion `velopack_hook`. Velopack waits 15 s for one and kills it after; 5 s here.)
hook_home="$(mktemp -d)"
if ! HOME="$hook_home" XDG_DATA_HOME="$hook_home/data" within 5 "$out/comma_desktop" --veloapp-updated 0.0.0; then
  echo "package.sh: comma_desktop --veloapp-updated did not exit 0 within 5 s" >&2; exit 1
fi
if [ -n "$(ls -A "$hook_home")" ]; then
  echo "package.sh: comma_desktop --veloapp-updated wrote into its home: $(ls -A "$hook_home")" >&2; exit 1
fi
rm -rf "$hook_home"
size_of() { wc -c < "$1" | tr -d ' '; }

# Comma's fonts as TrueType, and their licence.
fonts="$out/fonts"
mkdir -p "$fonts"
for n in InterVariable GeistMono-Variable; do
  if [ -n "${FONT_DIR:-}" ] && [ -f "$FONT_DIR/$n.ttf" ]; then
    cp "$FONT_DIR/$n.ttf" "$fonts/$n.ttf"
  elif [ ! -f "$fonts/$n.ttf" ]; then
    python3 -c "import sys; from fontTools.ttLib import TTFont; f=TTFont(sys.argv[1], recalcTimestamp=False); f.flavor=None; f.save(sys.argv[2])" \
      "$clients/packages/ui/src/fonts/$n.woff2" "$fonts/$n.ttf"
  fi
done
cp "$clients/packages/ui/src/fonts/LICENSE.txt" "$fonts/LICENSE.txt"
# Blender's bridge script and render job (the Electron app's own), installed into Blender by src/blender_serve.pion.
blender="$out/blender"
mkdir -p "$blender"
cp "$clients/apps/electron/src/main/modules/blender/comma_bridge.py" "$clients/apps/electron/src/main/modules/blender/render_job.py" "$blender/"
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

# The build's identity (src/release.pion) into build.json $2, JSON-escaped by Node or Python, whichever is here: $1 the
# identity the packed program said (packed_identity), never --identity's word. Also the release's PostHog project key and
# host (COMMA_POSTHOG_KEY, COMMA_POSTHOG_HOST: "" when not given, and the app then sends no analytics; never printed)
# and the commit it was built from (COMMA_BUILD_SHA, else GITHUB_SHA, else this checkout's HEAD; "unknown" unless 40 hex).
write_build_json() {
  local sha="${COMMA_BUILD_SHA:-${GITHUB_SHA:-}}"
  [ -n "$sha" ] || sha="$(git -C "$repo" rev-parse HEAD 2> /dev/null || true)"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || sha=unknown
  if command -v node > /dev/null 2>&1; then
    node -e 'const [v,c,ch,b,id,o,s]=process.argv.slice(1),e=process.env;require("fs").writeFileSync(o,JSON.stringify({version:v,versionCode:Number(c),channel:ch,feedBase:b,identity:id,posthogKey:e.COMMA_POSTHOG_KEY||"",posthogHost:e.COMMA_POSTHOG_HOST||"",buildSha:s},null,2)+"\n")' \
      "$version" "$code" "$channel" "${COMMA_FEED_BASE:-}" "$1" "$2" "$sha"
  else
    python3 -c 'import json,os,sys;v,c,ch,b,id,o,s=sys.argv[1:];e=os.environ;open(o,"w").write(json.dumps({"version":v,"versionCode":int(c),"channel":ch,"feedBase":b,"identity":id,"posthogKey":e.get("COMMA_POSTHOG_KEY",""),"posthogHost":e.get("COMMA_POSTHOG_HOST",""),"buildSha":s},indent=2)+"\n")' \
      "$version" "$code" "$channel" "${COMMA_FEED_BASE:-}" "$1" "$2" "$sha"
  fi
}
# The identity the program at $1 says it was packed with (`--build-identity`, src/release.pion packed_identity_report:
# on macOS the identifier of the bundle it runs from), within 5 s: `own` or `inherit` for this channel's two
# identifiers ("" for none: a Linux program), else the packing stops. It must be the one asked for.
packed_identity() {
  local said id home rc=0
  home="$(mktemp -d)"
  said="$(HOME="$home" XDG_DATA_HOME="$home/data" within 5 "$1" --build-identity)" || rc=$?
  rm -rf "$home"
  case "$rc" in
    0) ;;
    142) echo "package.sh: $1 --build-identity did not answer within 5 s" >&2; exit 1 ;;
    *) echo "package.sh: $1 --build-identity exited with $rc" >&2; exit 1 ;;
  esac
  id="$(printf '%s\n' "$said" | sed -n 's/^app_id=//p' | head -1)"
  case "$id" in
    "$own_bundle_id" | "") packed="own" ;;
    "$electron_bundle_id") packed="inherit" ;;
    *) echo "package.sh: $1 was packed as '$id', neither $own_bundle_id nor $electron_bundle_id" >&2; exit 1 ;;
  esac
  if [ "$packed" != "$identity" ]; then
    echo "package.sh: --identity $identity, but $1 says it is '$id' ($packed)" >&2; exit 1
  fi
}
packed=""

sizes() {
  echo "== build $version ($code, $channel, $packed)"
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
    # Run the identity probe with a valid signature. Sign the bundle only after
    # build.json and the nested signatures are in place.
    codesign --remove-signature "$out/comma_desktop"
    codesign --force --sign - --identifier "$bundle_id" "$out/comma_desktop"
    app="$out/$app_name.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$out/comma_desktop" "$app/Contents/MacOS/comma_desktop"
    cp -R "$fonts" "$app/Contents/Resources/fonts"
    cp -R "$sounds" "$app/Contents/Resources/sounds"
    cp -R "$blender" "$app/Contents/Resources/blender"
    cp "$icons/icon.icns" "$app/Contents/Resources/AppIcon.icns"
    mac_apps_dst="$app/Contents/Resources/native/darwin/$mac_arch/MacAppsHost"
    mkdir -p "$(dirname "$mac_apps_dst")"
    cp "$mac_apps_host" "$mac_apps_dst"
    chmod 755 "$mac_apps_dst"
    # The notch's helper and Proactivity's two, where src/helpers_host.pion looks for them in the package (and only
    # there on macOS).
    if [ -z "$notch_host" ]; then
      notch_src="$clients/apps/electron/native/macos/NotchHost"
      if [ ! -f "$notch_src/Package.swift" ]; then
        echo "package.sh: NotchHost source not found at $notch_src" >&2
        exit 1
      fi
      (cd "$notch_src" && swift build -c release --product NotchHost)
      notch_host="$notch_src/.build/release/NotchHost"
    fi
    if [ ! -f "$notch_host" ]; then
      echo "package.sh: NotchHost binary not found at $notch_host" >&2
      exit 1
    fi
    notch_dst="$app/Contents/Resources/native/darwin/$mac_arch/NotchHost"
    cp "$notch_host" "$notch_dst"
    chmod 755 "$notch_dst"
    if [ -z "$file_card_host" ]; then
      file_card_src="$clients/apps/electron/native/macos/ProactiveFileCardHost"
      if [ ! -f "$file_card_src/Package.swift" ]; then
        echo "package.sh: ProactiveFileCardHost source not found at $file_card_src" >&2
        exit 1
      fi
      (cd "$file_card_src" && swift build -c release --product ProactiveFileCardHost)
      file_card_host="$file_card_src/.build/release/ProactiveFileCardHost"
    fi
    if [ ! -f "$file_card_host" ]; then
      echo "package.sh: ProactiveFileCardHost binary not found at $file_card_host" >&2
      exit 1
    fi
    file_card_dst="$app/Contents/Resources/native/darwin/$mac_arch/ProactiveFileCardHost"
    cp "$file_card_host" "$file_card_dst"
    chmod 755 "$file_card_dst"
    # Bundle prebuilt SkydiveHost + libskydive_rtc.dylib from overrides or pinned monoid.garden public release.
    skydive_host_dst="$app/Contents/Resources/native/darwin/$mac_arch/SkydiveHost"
    if [ -z "$skydive_host_bin" ] && [ -f "$clients/apps/electron/dist/native/darwin/$mac_arch/SkydiveHost" ]; then
      skydive_host_bin="$clients/apps/electron/dist/native/darwin/$mac_arch/SkydiveHost"
    fi
    if [ -z "$skydive_rtc_lib" ] && [ -f "$clients/apps/electron/dist/native/darwin/$mac_arch/libskydive_rtc.dylib" ]; then
      skydive_rtc_lib="$clients/apps/electron/dist/native/darwin/$mac_arch/libskydive_rtc.dylib"
    fi
    if { [ -z "$skydive_host_bin" ] || [ -z "$skydive_rtc_lib" ]; } && [ "${COMMA_SKYDIVE_FETCH:-1}" != "0" ] && command -v node >/dev/null 2>&1; then
      skydive_stage="$out/skydive-release"
      fetch_args=(--platform darwin --arch "$mac_arch" --out-dir "$skydive_stage")
      [ -n "$skydive_host_bin" ] && fetch_args+=(--host "$skydive_host_bin")
      [ -n "$skydive_rtc_lib" ] && fetch_args+=(--rtc "$skydive_rtc_lib")
      if node "$clients/scripts/fetch-skydive-release.mjs" "${fetch_args[@]}"; then
        skydive_host_bin="$skydive_stage/SkydiveHost"
        skydive_rtc_lib="$skydive_stage/libskydive_rtc.dylib"
      elif [ "${COMMA_SKYDIVE_REQUIRED:-0}" = "1" ]; then
        echo "package.sh: failed to fetch pinned Skydive release for darwin/$mac_arch" >&2
        exit 1
      fi
    fi
    if [ -n "$skydive_host_bin" ] && [ -n "$skydive_rtc_lib" ]; then
      [ -f "$skydive_host_bin" ] || { echo "package.sh: SkydiveHost not found at $skydive_host_bin" >&2; exit 1; }
      [ -f "$skydive_rtc_lib" ] || { echo "package.sh: libskydive_rtc.dylib not found at $skydive_rtc_lib" >&2; exit 1; }
      skydive_dir="$app/Contents/Resources/native/darwin/$mac_arch"
      mkdir -p "$skydive_dir"
      cp "$skydive_host_bin" "$skydive_host_dst"
      chmod 755 "$skydive_host_dst"
      cp "$skydive_rtc_lib" "$skydive_dir/libskydive_rtc.dylib"
      chmod 755 "$skydive_dir/libskydive_rtc.dylib"
    elif [ "${COMMA_SKYDIVE_REQUIRED:-0}" = "1" ]; then
      echo "package.sh: COMMA_SKYDIVE_REQUIRED / --staging-full set but SkydiveHost + libskydive_rtc.dylib missing (pass --skydive-host/--skydive-rtc or allow fetch-skydive-release.mjs)" >&2
      exit 1
    else
      echo "package.sh: note: SkydiveHost not bundled (set --skydive-host/--skydive-rtc or run with fetch-skydive-release.mjs)" >&2
    fi
    computer_use_script="$repo/systems/station/computer-use/scripts/package-computer-use-helper.sh"
    computer_use_dst="$app/Contents/Resources/native/darwin/$mac_arch/CommaComputerUseHelper.app"
    computer_use_bundle_id="$bundle_id.computer-use"
    if [ -n "$computer_use_app" ]; then
      if [ ! -x "$computer_use_app/Contents/MacOS/CommaComputerUseDaemon" ]; then
        echo "package.sh: CommaComputerUseDaemon not found in $computer_use_app" >&2
        exit 1
      fi
      cp -R "$computer_use_app" "$computer_use_dst"
      # (the identity macOS keeps its permissions by is this app's, whoever made the helper; signed below)
      plutil -replace CFBundleIdentifier -string "$computer_use_bundle_id" "$computer_use_dst/Contents/Info.plist"
      plutil -replace CFBundleName -string "$app_name Computer Use" "$computer_use_dst/Contents/Info.plist"
      plutil -replace CFBundleDisplayName -string "$app_name Computer Use" "$computer_use_dst/Contents/Info.plist"
    else
      bash "$computer_use_script" --configuration release --app-path "$computer_use_dst" \
        --bundle-id "$computer_use_bundle_id" --display-name "$app_name Computer Use" --sign-identity -
    fi
    # Bundle comma-station (complete Station runtime bundle matching `systems/station/scripts/bundle.sh`:
    # mesh/target/release/comma-station + node/bin/node + station/main.js). Fail closed on any incomplete bundle.
    comma_station_bundle="$station_bundle_arg"
    if [ -z "$comma_station_bundle" ] && [ -n "${COMMA_STATION_BIN:-}" ]; then
      if [ ! -f "$COMMA_STATION_BIN" ]; then
        echo "package.sh: COMMA_STATION_BIN not found at $COMMA_STATION_BIN" >&2
        exit 1
      fi
      comma_station_bundle="$(cd "$(dirname "$COMMA_STATION_BIN")/../../.." 2>/dev/null && pwd || true)"
    fi
    if [ -z "$comma_station_bundle" ]; then
      for cand_dir in \
        "$repo/systems/station/dist-bundle" \
        "$clients/apps/electron/resources"; do
        if [ -f "$cand_dir/mesh/target/release/comma-station" ] && [ -f "$cand_dir/node/bin/node" ] && [ -f "$cand_dir/station/main.js" ]; then
          comma_station_bundle="$cand_dir"
          break
        fi
      done
    fi
    station_bytes=0
    if [ -n "$comma_station_bundle" ]; then
      if [ ! -f "$comma_station_bundle/mesh/target/release/comma-station" ] || [ ! -f "$comma_station_bundle/node/bin/node" ] || [ ! -f "$comma_station_bundle/station/main.js" ]; then
        echo "package.sh: incomplete comma-station bundle at $comma_station_bundle (required: mesh/target/release/comma-station, node/bin/node, station/main.js)" >&2
        exit 1
      fi
      mkdir -p "$app/Contents/Resources/mesh/target/release"
      cp "$comma_station_bundle/mesh/target/release/comma-station" "$app/Contents/Resources/mesh/target/release/comma-station"
      chmod 755 "$app/Contents/Resources/mesh/target/release/comma-station"
      cp -R "$comma_station_bundle/node" "$app/Contents/Resources/node"
      chmod 755 "$app/Contents/Resources/node/bin/node"
      cp -R "$comma_station_bundle/station" "$app/Contents/Resources/station"
      [ -f "$app/Contents/Resources/station/comma-runner" ] && chmod 755 "$app/Contents/Resources/station/comma-runner"
      if [ -d "$comma_station_bundle/bin" ]; then
        cp -R "$comma_station_bundle/bin" "$app/Contents/Resources/bin"
        find "$app/Contents/Resources/bin" -type f -exec chmod 755 {} +
      fi
      [ -f "$comma_station_bundle/VERSION" ] && cp "$comma_station_bundle/VERSION" "$app/Contents/Resources/VERSION"
      st_paths=("$app/Contents/Resources/mesh" "$app/Contents/Resources/node" "$app/Contents/Resources/station")
      [ -d "$app/Contents/Resources/bin" ] && st_paths+=("$app/Contents/Resources/bin")
      [ -f "$app/Contents/Resources/VERSION" ] && st_paths+=("$app/Contents/Resources/VERSION")
      station_bytes="$(find "${st_paths[@]}" -type f -exec cat {} + | wc -c | tr -d ' ')"
    elif [ "${COMMA_STATION_REQUIRED:-0}" = "1" ]; then
      echo "package.sh: COMMA_STATION_REQUIRED=1 but complete comma-station bundle (mesh/target/release/comma-station, node/bin/node, station/main.js) was not found (set --station-bundle / COMMA_STATION_BUNDLE)" >&2
      exit 1
    else
      echo "package.sh: note: no Station bundle found (set --station-bundle / COMMA_STATION_BUNDLE or COMMA_STATION_REQUIRED=1 to bundle Station)" >&2
    fi
    # Bundle headless background daemons (synch, opendropkit, CommaSleepGuard + LaunchDaemon plist).
    synch_dst=""
    if [ -z "$synch_bin" ] && [ -f "$clients/apps/electron/dist/native/darwin/$mac_arch/synch" ]; then
      synch_bin="$clients/apps/electron/dist/native/darwin/$mac_arch/synch"
    fi
    if [ -n "$synch_bin" ]; then
      if [ ! -f "$synch_bin" ]; then
        echo "package.sh: synch binary not found at $synch_bin" >&2
        exit 1
      fi
      synch_dst="$app/Contents/Resources/native/darwin/$mac_arch/synch"
      mkdir -p "$(dirname "$synch_dst")"
      cp "$synch_bin" "$synch_dst"
      chmod 755 "$synch_dst"
    elif [ "${COMMA_SYNCH_REQUIRED:-0}" = "1" ]; then
      echo "package.sh: COMMA_SYNCH_REQUIRED=1 but synch binary was not found (set --synch / COMMA_SYNCH_BIN)" >&2
      exit 1
    fi
    # (signed with the bundle's other Mach-O files below)
    [ "$mac_arch" = "arm64" ] && bundle_mesh darwin-arm64 "$app/Contents/Resources/native/darwin/$mac_arch"
    opendropkit_dst=""
    if [ -z "$opendropkit_bin" ]; then
      for cand_odk in \
        "$clients/apps/electron/dist/native/darwin/$mac_arch/opendropkit" \
        "$clients/apps/electron/dist/native/macos/opendropkit"; do
        if [ -f "$cand_odk" ]; then
          opendropkit_bin="$cand_odk"
          break
        fi
      done
    fi
    if [ -n "$opendropkit_bin" ]; then
      if [ ! -f "$opendropkit_bin" ]; then
        echo "package.sh: opendropkit binary not found at $opendropkit_bin" >&2
        exit 1
      fi
      opendropkit_dst="$app/Contents/Resources/native/darwin/$mac_arch/opendropkit"
      mkdir -p "$(dirname "$opendropkit_dst")"
      cp "$opendropkit_bin" "$opendropkit_dst"
      chmod 755 "$opendropkit_dst"
      odk_license="$(dirname "$opendropkit_bin")/OpenDropKit-LICENSE"
      [ -f "$odk_license" ] && cp "$odk_license" "$(dirname "$opendropkit_dst")/OpenDropKit-LICENSE"
    elif [ "${COMMA_OPENDROPKIT_REQUIRED:-0}" = "1" ]; then
      echo "package.sh: COMMA_OPENDROPKIT_REQUIRED=1 but opendropkit binary was not found (set --opendropkit / COMMA_OPENDROPKIT)" >&2
      exit 1
    fi
    sg_dst=""
    if [ -z "$sleep_guard_bin" ]; then
      for cand_sg in \
        "$clients/apps/electron/native/macos/SleepGuard/.build/release/CommaSleepGuard" \
        "$clients/apps/electron/dist/native/macos/CommaSleepGuard"; do
        if [ -f "$cand_sg" ]; then
          sleep_guard_bin="$cand_sg"
          break
        fi
      done
    fi
    if [ -n "$sleep_guard_bin" ]; then
      if [ ! -f "$sleep_guard_bin" ]; then
        echo "package.sh: CommaSleepGuard binary not found at $sleep_guard_bin" >&2
        exit 1
      fi
      mkdir -p "$app/Contents/Resources/native/macos" "$app/Contents/Library/LaunchDaemons"
      sg_dst="$app/Contents/Resources/native/macos/CommaSleepGuard"
      cp "$sleep_guard_bin" "$sg_dst"
      chmod 755 "$sg_dst"
      sg_plist_dst="$app/Contents/Library/LaunchDaemons/$bundle_id.sleep-guard.plist"
      if [ -n "$sleep_guard_plist" ]; then
        if [ ! -f "$sleep_guard_plist" ]; then
          echo "package.sh: SleepGuard plist not found at $sleep_guard_plist" >&2
          exit 1
        fi
        cp "$sleep_guard_plist" "$sg_plist_dst"
      else
        sg_label="$bundle_id.sleep-guard"
        cat > "$sg_plist_dst" <<SGPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$sg_label</string>
  <key>BundleProgram</key>
  <string>Contents/Resources/native/macos/CommaSleepGuard</string>
  <key>RunAtLoad</key>
  <true/>
  <key>MachServices</key>
  <dict>
    <key>$sg_label</key>
    <true/>
  </dict>
  <key>AssociatedBundleIdentifiers</key>
  <array>
    <string>$bundle_id</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>COMMA_SLEEP_GUARD_SERVICE</key>
    <string>$sg_label</string>
    <key>COMMA_SLEEP_GUARD_CLIENT</key>
    <string>$bundle_id</string>
  </dict>
</dict>
</plist>
SGPLIST
      fi
      chmod 644 "$sg_plist_dst"
      bundle_prog="$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "$sg_plist_dst" 2>/dev/null || true)"
      if [ -z "$bundle_prog" ] || [ ! -x "$app/$bundle_prog" ]; then
        echo "package.sh: SleepGuard BundleProgram '$bundle_prog' missing or not executable in $app" >&2
        exit 1
      fi
    elif [ "${COMMA_SLEEP_GUARD_REQUIRED:-0}" = "1" ]; then
      echo "package.sh: COMMA_SLEEP_GUARD_REQUIRED=1 but CommaSleepGuard binary was not found (set --sleep-guard / COMMA_SLEEP_GUARD_DAEMON)" >&2
      exit 1
    fi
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
  <!-- what macOS says when it asks for a permission: the Electron app's words, key for key (clients/apps/electron/forge.config.ts
       extendInfo over Electron's own; package-bundle.test.mjs holds the two to it) -->
  <key>NSMicrophoneUsageDescription</key><string>Comma uses your microphone for recording and for websites you allow, including meeting calls.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Comma records meeting audio playing on this Mac so it can transcribe and summarize it.</string>
  <key>NSCameraUsageDescription</key><string>Websites you allow can use your camera for video meetings.</string>
  <key>NSLocationUsageDescription</key><string>Comma shares your location with an Agent when you allow its request.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Comma shares your location with an Agent when you allow its request.</string>
  <key>NSScreenCaptureUsageDescription</key><string>Comma lists the apps playing audio so a recording can be scoped to one of them.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Comma finds people with Comma open on the same Wi-Fi when you add someone nearby, and receives their invites.</string>
  <key>NSBonjourServices</key><array><string>_comma-nearby._tcp</string></array>
  <!-- (Electron's own Info.plist carries this one; the Electron app's has it from there) -->
  <key>NSBluetoothPeripheralUsageDescription</key><string>This app needs access to Bluetooth</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Comma uses Bluetooth to connect devices you choose in mini-apps, set up Comma devices, and sign in with a passkey from your phone.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Comma's Agent reads and edits files in your Documents folder when you ask it to work on them.</string>
  <key>NSDesktopFolderUsageDescription</key><string>Comma's Agent reads and edits files on your Desktop when you ask it to work on them.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Comma's Agent reads and edits files in your Downloads folder when you ask it to work on them.</string>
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
    <key>INVAR_APP_ID</key><string>$bundle_id</string>
    <key>INVAR_APP_NAME</key><string>$app_name</string>
  </dict>
</dict>
</plist>
PLIST
    packed_identity "$app/Contents/MacOS/comma_desktop"
    write_build_json "$packed" "$app/Contents/Resources/build.json"
    ident="${APPLE_SIGN_IDENTITY:-${COMMA_MACOS_SIGN_IDENTITY:-}}"
    notary="${APPLE_NOTARY_PROFILE:-${COMMA_MACOS_NOTARY_PROFILE:-}}"
    # V8 JIT in bundled node/bin/node requires allow-jit + allow-unsigned-executable-memory under hardened runtime.
    node_entitlements="$out/node.entitlements.plist"
    cat > "$node_entitlements" <<NODEENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.cs.allow-jit</key>
  <true/>
  <key>com.apple.security.cs.allow-unsigned-executable-memory</key>
  <true/>
</dict>
</plist>
NODEENT
    # Discover every Mach-O executable, .node addon, and .dylib under Contents/Resources for inside-out signing.
    nested_macho=()
    while IFS= read -r -d '' cand; do
      case "$(file -b "$cand" 2>/dev/null || true)" in
        *Mach-O*) nested_macho+=("$cand") ;;
      esac
    # (a nested app is signed whole, inside out, by its own script below: none of its files here)
    done < <(find "$app/Contents/Resources" -name '*.app' -prune -o -type f -print0 | LC_ALL=C sort -z)
    sign_macho() {
      local target="$1" ent="${2:-}"
      if [ -n "$ident" ]; then
        if [ -n "$ent" ]; then
          codesign --force --options runtime --timestamp --entitlements "$ent" --sign "$ident" ${COMMA_MACOS_KEYCHAIN:+--keychain "$COMMA_MACOS_KEYCHAIN"} "$target"
        else
          codesign --force --options runtime --timestamp --sign "$ident" ${COMMA_MACOS_KEYCHAIN:+--keychain "$COMMA_MACOS_KEYCHAIN"} "$target"
        fi
      else
        if [ -n "$ent" ]; then
          codesign --force --entitlements "$ent" --sign - "$target"
        else
          codesign --force --sign - "$target"
        fi
      fi
      codesign --verify --strict --verbose=2 "$target"
    }
    # CommaComputerUseHelper.app first, its executables then the app (package-computer-use-helper.sh --sign-only, as the
    # Electron app's sign-macos-app.ts), before the app that holds it.
    computer_use_sign=(--sign-only --app-path "$computer_use_dst")
    if [ -n "$ident" ]; then
      computer_use_sign+=(--sign-identity "$ident" --hardened-runtime --timestamp --entitlements "$here/scripts/entitlements.mac.entitlements")
      [ -n "${COMMA_MACOS_KEYCHAIN:-}" ] && computer_use_sign+=(--keychain "$COMMA_MACOS_KEYCHAIN")
    else
      computer_use_sign+=(--sign-identity -)
    fi
    bash "$computer_use_script" "${computer_use_sign[@]}"
    if [ "${#nested_macho[@]}" -gt 0 ]; then
      for mb in "${nested_macho[@]}"; do
        case "$mb" in
          "$mac_apps_dst" | "$notch_dst" | "$file_card_dst" | "$skydive_host_dst") sign_macho "$mb" "$here/scripts/entitlements.mac.entitlements" ;;
          */node/bin/node) sign_macho "$mb" "$node_entitlements" ;;
          *) sign_macho "$mb" "" ;;
        esac
      done
    fi
    if [ -n "$ident" ]; then
      codesign --force --options runtime --timestamp --entitlements "$here/scripts/entitlements.mac.entitlements" --sign "$ident" ${COMMA_MACOS_KEYCHAIN:+--keychain "$COMMA_MACOS_KEYCHAIN"} "$app"
      codesign --verify --deep --strict --verbose=2 "$app"
      signed="Developer ID"
    else
      codesign --force --entitlements "$here/scripts/entitlements.mac.entitlements" --sign - "$app"
      codesign --verify --deep --strict --verbose=2 "$app"
      signed="ad hoc"
    fi
    check_args=("$app" --arch "$mac_arch")
    [ "$staging_full" = "1" ] && check_args+=(--staging-full)
    bash "$here/scripts/check-package-bundle.sh" "${check_args[@]}"
    zip="$out/$mac_stem-$code-arm64-mac.zip"
    tgz="$out/$mac_stem-$code-arm64-mac.tar.gz"
    dmg="$out/$mac_stem-$code-arm64-mac.dmg"
    rm -f "$zip" "$tgz" "$dmg"
    if [ "$packed" = "inherit" ]; then
      # (no installer, nothing notarized)
      echo "== otool -L"
      otool -L "$app/Contents/MacOS/comma_desktop"
      sizes
      echo "signed $signed"
      echo "app_dir $(du -sk "$app" | cut -f1)KiB"
      echo "app $app"
      exit 0
    fi
    # ULMO: UDIF with LZMA, read natively by macOS 10.15+ (every Apple Silicon Mac); ~31% smaller than UDZO.
    hdiutil create -quiet -volname "$app_name" -srcfolder "$app" -format ULMO -ov "$dmg"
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
    python3 "$archive" "$app" "$zip" &
    PID_ZIP=$!
    python3 "$archive" "$app" "$tgz" &
    PID_TGZ=$!
    wait "$PID_ZIP"
    wait "$PID_TGZ"
    echo "== otool -L"
    otool -L "$app/Contents/MacOS/comma_desktop"
    sizes
    echo "signed $signed"
    echo "mac_apps_host $(size_of "$mac_apps_dst")"
    echo "notch_host $(size_of "$notch_dst")"
    echo "file_card_host $(size_of "$file_card_dst")"
    echo "computer_use_app $(du -sk "$computer_use_dst" | cut -f1)KiB"
    [ -n "$synch_dst" ] && echo "synch $(size_of "$synch_dst")"
    [ -n "$mesh_dst" ] && echo "mesh_lib $(size_of "$mesh_dst")"
    [ -n "$opendropkit_dst" ] && echo "opendropkit $(size_of "$opendropkit_dst")"
    [ -n "$sg_dst" ] && echo "sleep_guard $(size_of "$sg_dst")"
    [ "$station_bytes" -gt 0 ] && echo "comma_station $station_bytes"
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
    case "$(uname -m)" in
      arm64 | aarch64) linux_arch="arm64" ;;
      x86_64 | amd64) linux_arch="x64" ;;
      *) linux_arch="$(uname -m)" ;;
    esac
    strip "$out/comma_desktop"
    pkg="$out/$linux_stem"
    rm -rf "$pkg"
    mkdir -p "$pkg/resources"
    cp "$out/comma_desktop" "$pkg/comma_desktop"
    cp -R "$fonts" "$pkg/resources/fonts"
    cp -R "$sounds" "$pkg/resources/sounds"
    cp -R "$blender" "$pkg/resources/blender"
    packed_identity "$pkg/comma_desktop"
    write_build_json "$packed" "$pkg/resources/build.json"
    cp "$icons/icon.png" "$pkg/resources/comma.png"
    comma_station_bundle="$station_bundle_arg"
    if [ -z "$comma_station_bundle" ] && [ -n "${COMMA_STATION_BIN:-}" ]; then
      if [ ! -f "$COMMA_STATION_BIN" ]; then
        echo "package.sh: COMMA_STATION_BIN not found at $COMMA_STATION_BIN" >&2
        exit 1
      fi
      comma_station_bundle="$(cd "$(dirname "$COMMA_STATION_BIN")/../../.." 2>/dev/null && pwd || true)"
    fi
    if [ -z "$comma_station_bundle" ]; then
      for cand_dir in \
        "$repo/systems/station/dist-bundle" \
        "$clients/apps/electron/resources"; do
        if [ -f "$cand_dir/mesh/target/release/comma-station" ] && [ -f "$cand_dir/node/bin/node" ] && [ -f "$cand_dir/station/main.js" ]; then
          comma_station_bundle="$cand_dir"
          break
        fi
      done
    fi
    station_bytes=0
    if [ -n "$comma_station_bundle" ]; then
      if [ ! -f "$comma_station_bundle/mesh/target/release/comma-station" ] || [ ! -f "$comma_station_bundle/node/bin/node" ] || [ ! -f "$comma_station_bundle/station/main.js" ]; then
        echo "package.sh: incomplete comma-station bundle at $comma_station_bundle (required: mesh/target/release/comma-station, node/bin/node, station/main.js)" >&2
        exit 1
      fi
      mkdir -p "$pkg/resources/mesh/target/release"
      cp "$comma_station_bundle/mesh/target/release/comma-station" "$pkg/resources/mesh/target/release/comma-station"
      chmod 755 "$pkg/resources/mesh/target/release/comma-station"
      cp -R "$comma_station_bundle/node" "$pkg/resources/node"
      chmod 755 "$pkg/resources/node/bin/node"
      cp -R "$comma_station_bundle/station" "$pkg/resources/station"
      [ -f "$pkg/resources/station/comma-runner" ] && chmod 755 "$pkg/resources/station/comma-runner"
      if [ -d "$comma_station_bundle/bin" ]; then
        cp -R "$comma_station_bundle/bin" "$pkg/resources/bin"
        find "$pkg/resources/bin" -type f -exec chmod 755 {} +
      fi
      [ -f "$comma_station_bundle/VERSION" ] && cp "$comma_station_bundle/VERSION" "$pkg/resources/VERSION"
      st_paths=("$pkg/resources/mesh" "$pkg/resources/node" "$pkg/resources/station")
      [ -d "$pkg/resources/bin" ] && st_paths+=("$pkg/resources/bin")
      [ -f "$pkg/resources/VERSION" ] && st_paths+=("$pkg/resources/VERSION")
      station_bytes="$(find "${st_paths[@]}" -type f -exec cat {} + | wc -c | tr -d ' ')"
    elif [ "${COMMA_STATION_REQUIRED:-0}" = "1" ]; then
      echo "package.sh: COMMA_STATION_REQUIRED=1 but complete comma-station bundle (mesh/target/release/comma-station, node/bin/node, station/main.js) was not found (set --station-bundle / COMMA_STATION_BUNDLE)" >&2
      exit 1
    else
      echo "package.sh: note: no Station bundle found (set --station-bundle / COMMA_STATION_BUNDLE or COMMA_STATION_REQUIRED=1 to bundle Station)" >&2
    fi
    synch_dst=""
    if [ -z "$synch_bin" ] && [ -f "$clients/apps/electron/dist/native/linux/$linux_arch/synch" ]; then
      synch_bin="$clients/apps/electron/dist/native/linux/$linux_arch/synch"
    fi
    if [ -n "$synch_bin" ]; then
      if [ ! -f "$synch_bin" ]; then
        echo "package.sh: synch binary not found at $synch_bin" >&2
        exit 1
      fi
      synch_dst="$pkg/resources/native/linux/$linux_arch/synch"
      mkdir -p "$(dirname "$synch_dst")"
      cp "$synch_bin" "$synch_dst"
      chmod 755 "$synch_dst"
    elif [ "${COMMA_SYNCH_REQUIRED:-0}" = "1" ]; then
      echo "package.sh: COMMA_SYNCH_REQUIRED=1 but synch binary was not found (set --synch / COMMA_SYNCH_BIN)" >&2
      exit 1
    fi
    [ "$linux_arch" = "x64" ] && bundle_mesh linux-x64 "$pkg/resources/native/linux/$linux_arch"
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
Exec=env INVAR_APP_ID=$bundle_id "INVAR_APP_NAME=$app_name" INVAR_SCHEMES=$scheme "\$dest/comma_desktop" %u
Icon=\$dest/resources/comma.png
Categories=Office;
MimeType=x-scheme-handler/$scheme;
DESKTOP
if command -v update-desktop-database > /dev/null 2>&1; then update-desktop-database "\$data/applications" > /dev/null 2>&1 || true; fi
if command -v xdg-mime > /dev/null 2>&1; then xdg-mime default "$bundle_id.desktop" x-scheme-handler/$scheme > /dev/null 2>&1 || true; fi
echo "$app_name \$(cat "\$dest/VERSION") installed in \$dest"
INSTALL
    chmod +x "$pkg/install.sh" "$pkg/comma_desktop"
    check_args=("$pkg" --arch "$linux_arch")
    [ "$staging_full" = "1" ] && check_args+=(--staging-full)
    bash "$here/scripts/check-package-bundle.sh" "${check_args[@]}"
    tgz="$out/$linux_stem-$code-x64-linux.tar.gz"
    rm -f "$tgz"
    python3 "$archive" "$pkg" "$tgz"
    echo "== ldd"
    ldd "$pkg/comma_desktop"
    sizes
    [ -n "$synch_dst" ] && echo "synch $(size_of "$synch_dst")"
    [ -n "$mesh_dst" ] && echo "mesh_lib $(size_of "$mesh_dst")"
    [ "$station_bytes" -gt 0 ] && echo "comma_station $station_bytes"
    echo "icon comma.png $(size_of "$pkg/resources/comma.png")"
    echo "resources $(du -sk "$pkg/resources" | cut -f1)KiB"
    echo "pkg_dir $(du -sk "$pkg" | cut -f1)KiB"
    echo "pkg_bytes $(find "$pkg" -type f -exec cat {} + | wc -c | tr -d ' ')"
    echo "tar_gz $(size_of "$tgz") $(basename "$tgz")"
    echo "release_file $tgz"
    ;;
esac
