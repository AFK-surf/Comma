#!/usr/bin/env bash
# 0/1 completeness gate for a packaged comma_desktop bundle (macOS `.app`, Windows program folder or Linux package
# directory).
# Checks fonts, build.json, notification/onboarding WAVs (>44B, 48 kHz stereo PCM16 for onboarding),
# Info.plist required keys and MacAppsHost executable on macOS (with --staging-full also NotchHost and Proactivity's
# ProactiveFileCardHost and CommaComputerUseHelper.app, signed where the app is), and installer metadata on Linux.
#
# Usage:
#   check-package-bundle.sh <bundle_dir> [--arch <arm64|x64>] [--staging-full]
set -euo pipefail

bundle=""
arch=""
staging_full=0
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) arch="${2:?--arch needs arm64 or x64}"; shift 2 ;;
    --staging-full) staging_full=1; shift ;;
    -*) echo "check-package-bundle: unknown option $1" >&2; exit 2 ;;
    *) [ -z "$bundle" ] || { echo "check-package-bundle: one bundle path" >&2; exit 2; }; bundle="$1"; shift ;;
  esac
done
[ -n "$bundle" ] || { echo "usage: check-package-bundle.sh <bundle_dir> [--arch <arm64|x64>] [--staging-full]" >&2; exit 2; }
[ -d "$bundle" ] || { echo "check-package-bundle: bundle directory not found: $bundle" >&2; exit 1; }

fail=0
err() { echo "FAIL: $*" >&2; fail=1; }
size_of() { wc -c < "$1" | tr -d ' '; }

check_file_nonempty() {
  local path="$1" label="$2"
  if [ ! -f "$path" ] || [ "$(size_of "$path")" -le 0 ]; then
    err "$label missing or empty: $path"
  fi
}

check_exec() {
  local path="$1" label="$2"
  if [ ! -f "$path" ] || [ ! -x "$path" ] || [ "$(size_of "$path")" -le 0 ]; then
    err "$label missing, empty, or not executable: $path"
  fi
}

check_wav() {
  local path="$1" label="$2" mode="${3:-any}"
  if [ ! -f "$path" ]; then
    err "$label missing: $path"
    return
  fi
  local sz
  sz="$(size_of "$path")"
  if [ "$sz" -le 44 ]; then
    err "$label too small (${sz}B <= 44B): $path"
    return
  fi
  if ! command -v python3 > /dev/null 2>&1; then
    err "python3 required to validate RIFF/WAVE header of $label: $path"
    return
  fi
  if ! python3 - "$path" "$mode" <<'PY'
import struct, sys
path, mode = sys.argv[1], sys.argv[2]
b = open(path, "rb").read()
if len(b) <= 44 or b[0:4] != b"RIFF" or b[8:12] != b"WAVE":
    sys.stderr.write(f"not RIFF/WAVE ({len(b)}B)\n")
    sys.exit(1)
at = 12
fmt_found = False
data_len = 0
while at + 8 <= len(b):
    cid = b[at:at+4]
    csz = struct.unpack_from("<I", b, at + 4)[0]
    body = at + 8
    if cid == b"fmt " and body + 16 <= len(b):
        fmt, ch, rate, _, _, bits = struct.unpack_from("<HHIIHH", b, body)
        fmt_found = True
        if mode == "onboarding":
            if not (fmt == 1 and ch == 2 and rate == 48000 and bits == 16):
                sys.stderr.write(f"unexpected fmt: format={fmt} ch={ch} rate={rate} bits={bits} (want PCM 2ch 48000Hz 16-bit)\n")
                sys.exit(1)
        elif fmt == 0 or ch == 0 or rate == 0 or bits == 0:
            sys.stderr.write(f"invalid fmt: format={fmt} ch={ch} rate={rate} bits={bits}\n")
            sys.exit(1)
    elif cid == b"data":
        data_len = min(csz, max(0, len(b) - body))
    at = body + csz + (csz % 2)
if not fmt_found or data_len <= 0:
    sys.stderr.write(f"missing fmt or data chunk (fmt_found={fmt_found}, data_len={data_len})\n")
    sys.exit(1)
PY
  then
    if [ "$mode" = "onboarding" ]; then
      err "$label invalid 48kHz stereo PCM16 WAV: $path"
    else
      err "$label invalid RIFF/WAVE audio file: $path"
    fi
  fi
}

if [ -d "$bundle/Contents/Resources" ]; then
  kind="macos"
  res="$bundle/Contents/Resources"
  check_exec "$bundle/Contents/MacOS/comma_desktop" "macOS main executable"
  check_file_nonempty "$res/AppIcon.icns" "macOS app icon"
  plist="$bundle/Contents/Info.plist"
  check_file_nonempty "$plist" "Info.plist"
  if [ -f "$plist" ]; then
    if command -v plutil > /dev/null 2>&1; then
      if ! plutil -lint -s "$plist"; then
        err "Info.plist failed plutil -lint: $plist"
      fi
    fi
    for key in \
      CFBundleExecutable \
      CFBundleIdentifier \
      CFBundleShortVersionString \
      CFBundleVersion \
      NSMicrophoneUsageDescription \
      NSCameraUsageDescription \
      NSCalendarsFullAccessUsageDescription \
      NSRemindersFullAccessUsageDescription \
      NSContactsUsageDescription \
      NSAppleEventsUsageDescription; do
      if ! grep -Fq "<key>${key}</key>" "$plist"; then
        err "Info.plist missing required key: $key"
      fi
    done
  fi
  if [ -z "$arch" ]; then
    case "$(uname -m)" in
      arm64 | aarch64) arch="arm64" ;;
      x86_64 | amd64) arch="x64" ;;
      *) arch="arm64" ;;
    esac
  fi
  check_exec "$res/native/darwin/$arch/MacAppsHost" "MacAppsHost ($arch)"
  if [ "$staging_full" -eq 1 ]; then
    check_exec "$res/mesh/target/release/comma-station" "comma-station launcher"
    check_exec "$res/node/bin/node" "comma-station bundled node"
    check_file_nonempty "$res/station/main.js" "comma-station main.js"
    check_exec "$res/native/darwin/$arch/synch" "synch ($arch)"
    check_exec "$res/native/darwin/$arch/opendropkit" "opendropkit ($arch)"
    check_exec "$res/native/macos/CommaSleepGuard" "CommaSleepGuard daemon"
    # The notch's helper and Proactivity's (src/helpers_host.pion looks for them in the package alone on macOS).
    notch="$res/native/darwin/$arch/NotchHost"
    file_card="$res/native/darwin/$arch/ProactiveFileCardHost"
    computer_use="$res/native/darwin/$arch/CommaComputerUseHelper.app"
    check_exec "$notch" "NotchHost ($arch)"
    check_exec "$file_card" "ProactiveFileCardHost ($arch)"
    check_exec "$computer_use/Contents/MacOS/CommaComputerUseDaemon" "CommaComputerUseDaemon in CommaComputerUseHelper.app ($arch)"
    # (a signed app's helpers are signed too, the nested app sealed whole: package.sh signs it inside out)
    if command -v codesign > /dev/null 2>&1 && codesign -d "$bundle" > /dev/null 2>&1; then
      for signed in "$notch" "$file_card" "$computer_use"; do
        if [ -e "$signed" ] && ! codesign --verify --strict "$signed" 2> /dev/null; then
          err "not validly signed (codesign --verify --strict): $signed"
        fi
      done
    fi
    sg_plist="$(find "$bundle/Contents/Library/LaunchDaemons" -maxdepth 1 -type f -name '*.plist' 2>/dev/null | head -n 1 || true)"
    if [ -z "$sg_plist" ]; then
      err "SleepGuard LaunchDaemon plist missing under $bundle/Contents/Library/LaunchDaemons"
    else
      check_file_nonempty "$sg_plist" "SleepGuard LaunchDaemon plist"
      if [ -x /usr/libexec/PlistBuddy ]; then
        sg_prog="$(/usr/libexec/PlistBuddy -c 'Print :BundleProgram' "$sg_plist" 2>/dev/null || true)"
      elif command -v python3 > /dev/null 2>&1; then
        sg_prog="$(python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb")).get("BundleProgram",""))' "$sg_plist" 2>/dev/null || true)"
      else
        sg_prog=""
      fi
      if [ -z "$sg_prog" ]; then
        err "SleepGuard LaunchDaemon plist missing BundleProgram: $sg_plist"
      else
        check_exec "$bundle/$sg_prog" "SleepGuard BundleProgram ($sg_prog)"
      fi
    fi
  fi
elif win_exe="$(for n in Comma.exe comma.exe comma-staging.exe; do [ -f "$bundle/$n" ] && { echo "$n"; break; }; done)" && [ -n "$win_exe" ]; then
  # (an own build's Comma.exe; an inheriting build's is the Electron app's name, comma.exe or comma-staging.exe)
  kind="windows"
  res="$bundle/resources"
  check_file_nonempty "$bundle/$win_exe" "Windows main executable"
  if [ -z "$arch" ]; then arch="x64"; fi
  notch_hits="$(find "$bundle" -name 'NotchHost' 2>/dev/null || true)"
  if [ -n "$notch_hits" ]; then
    err "NotchHost is the macOS package's alone, found in this bundle: $notch_hits"
  fi
  # An inheriting build (build.json `identity`) takes the Electron app's place, `current\`: Windows Firewall keeps a
  # program's allow rule by its path, so each program the Electron app carried is at the Electron app's path, character
  # for character, and none at this package's own place (where the one that runs could be the other copy).
  win_identity="own"
  if grep -Eq '"identity"[[:space:]]*:[[:space:]]*"inherit"' "$res/build.json" 2>/dev/null; then win_identity="inherit"; fi
  win_channel="staging"
  if grep -Eq '"channel"[[:space:]]*:[[:space:]]*"prod"' "$res/build.json" 2>/dev/null; then win_channel="prod"; fi
  if [ "$win_identity" = "inherit" ]; then
    # (relative to the package root; the Electron app's resources are `dist/native` as `resources/native`,
    # clients/apps/electron/forge.config.ts:199-200)
    electron_paths=(
      # synchronicity-paths.ts:17-25: resources/native/<platform>/<arch>/synch.exe
      "resources/native/win32/x64/synch.exe"
      # connector.ts:579-591 (stationLauncherPath, resolveStationDir), systems/station/scripts/bundle.sh:47,36
      "resources/native/station/mesh/target/release/comma-station.exe"
      "resources/native/station/mesh/target/release/comma-station-w.exe"
      # bundle.sh:33-34 (the launcher's Node, bundle.sh:12-13)
      "resources/native/station/node/node.exe"
      # bundle.sh:48,50-52
      "resources/native/station/station/comma-runner.exe"
      "resources/native/station/station/comma-desktop-screen.exe"
      "resources/native/station/station/main.js"
      # bundle.sh:48,58-61: Station's own mesh module, its read worker, its module type
      "resources/native/station/station/mesh.node"
      "resources/native/station/station/read/worker.js"
      "resources/native/station/station/package.json"
      # bundle.sh:55-57: the Android screen's server, beside main.js (src/screens/android.ts)
      "resources/native/station/station/scrcpy-server"
      # connector.ts:599-606 (resolveComputerUseHelperApp), build-native.ts:707, cua-driver-release.ts:48-52
      "resources/native/win32/x64/native/windows/cua-driver.exe"
      "resources/native/win32/x64/native/windows/cua-driver-uia.exe"
      "resources/native/win32/x64/native/windows/cua-cursor-theme.exe"
      "resources/native/win32/x64/native/windows/cursor-themes/comma.brand.cua-theme"
    )
    own_paths=(
      "resources/mesh" "resources/node" "resources/station" "resources/bin" "resources/VERSION"
      "resources/native/win32/x64/cua-driver.exe" "resources/native/win32/x64/cua-driver-uia.exe"
      "resources/native/win32/x64/cua-cursor-theme.exe" "resources/native/win32/x64/cursor-themes"
    )
    for p in "${own_paths[@]}"; do
      if [ -e "$bundle/$p" ]; then err "inheriting build has $p, this package's own place: the Electron app's is the only one"; fi
    done
    check_file_nonempty "$bundle/invar-updater.exe" "inheriting build: Invar's update helper"
    if [ "$staging_full" -eq 1 ]; then
      for p in "${electron_paths[@]}"; do check_file_nonempty "$bundle/$p" "inheriting build: $p (the Electron app's path)"; done
      # bundle.sh:60: Station's skills, a directory
      [ -d "$bundle/resources/native/station/station/skills" ] || err "inheriting build: resources/native/station/station/skills missing (the Electron app's path)"
    fi
  elif [ "$staging_full" -eq 1 ]; then
    check_file_nonempty "$res/mesh/target/release/comma-station.exe" "comma-station launcher (win)"
    check_file_nonempty "$res/node/node.exe" "comma-station bundled node.exe"
    check_file_nonempty "$res/station/main.js" "comma-station main.js"
    check_file_nonempty "$res/native/win32/$arch/synch.exe" "synch.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cua-driver.exe" "cua-driver.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cua-driver-uia.exe" "cua-driver-uia.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cua-cursor-theme.exe" "cua-cursor-theme.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cursor-themes/comma.brand.cua-theme" "comma.brand.cua-theme ($arch)"
  fi
  win_st_rel="resources"
  if [ "$win_identity" = "inherit" ]; then win_st_rel="resources/native/station"; fi
  if [ "$win_channel" = "prod" ]; then
    for staging_bin in comma-qcc-driver.exe comma-station-pion.exe; do
      leaks="$(cd "$bundle" && find . -iname "$staging_bin" | sed 's|^\./||' | sort)"
      if [ -n "$leaks" ]; then
        err "prod Windows build must not ship staging-only binary $staging_bin (found: $leaks)"
      fi
    done
  elif [ "$staging_full" -eq 1 ]; then
    for staging_bin in comma-qcc-driver.exe comma-station-pion.exe; do
      expected_rel="$win_st_rel/station/$staging_bin"
      check_file_nonempty "$bundle/$expected_rel" "$staging_bin ($win_identity staging)"
      found_rel="$(cd "$bundle" && find . -iname "$staging_bin" | sed 's|^\./||' | sort)"
      found_count="$(printf '%s\n' "$found_rel" | sed '/^$/d' | wc -l | tr -d ' ')"
      if [ "$found_count" -ne 1 ] || [ "$found_rel" != "$expected_rel" ]; then
        err "staging Windows build must contain exactly one $staging_bin at $expected_rel (found $found_count: $found_rel)"
      fi
    done
  fi
else
  kind="linux"
  res="$bundle/resources"
  check_exec "$bundle/comma_desktop" "Linux main executable"
  check_exec "$bundle/install.sh" "Linux install.sh"
  check_file_nonempty "$bundle/VERSION" "Linux VERSION"
  check_file_nonempty "$res/comma.png" "Linux app icon"
  if [ -z "$arch" ]; then
    case "$(uname -m)" in
      arm64 | aarch64) arch="arm64" ;;
      x86_64 | amd64) arch="x64" ;;
      *) arch="x64" ;;
    esac
  fi
  notch_hits="$(find "$bundle" -name 'NotchHost' 2>/dev/null || true)"
  if [ -n "$notch_hits" ]; then
    err "NotchHost is the macOS package's alone, found in this bundle: $notch_hits"
  fi
  if [ "$staging_full" -eq 1 ]; then
    check_exec "$res/native/linux/$arch/synch" "synch ($arch)"
    check_exec "$res/mesh/target/release/comma-station" "comma-station launcher"
    check_exec "$res/node/bin/node" "comma-station bundled node"
    check_file_nonempty "$res/station/main.js" "comma-station main.js"
  fi
fi

check_file_nonempty "$res/fonts/InterVariable.ttf" "InterVariable font"
check_file_nonempty "$res/fonts/GeistMono-Variable.ttf" "GeistMono-Variable font"
check_file_nonempty "$res/fonts/LICENSE.txt" "font license"
check_file_nonempty "$res/fonts/KaTeX-LICENSE.txt" "equation font license"
check_file_nonempty "$res/build.json" "build.json"
check_wav "$res/sounds/notification.wav" "notification.wav" any
check_wav "$res/sounds/request.wav" "request.wav" any
check_wav "$res/sounds/onboarding-intro.wav" "onboarding-intro.wav" onboarding
check_wav "$res/sounds/onboarding-click.wav" "onboarding-click.wav" onboarding

if [ "$fail" -ne 0 ]; then
  echo "check-package-bundle: FAILED ($kind: $bundle)" >&2
  exit 1
fi

echo "check-package-bundle: OK ($kind: $bundle)"
