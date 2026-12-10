#!/usr/bin/env bash
# 0/1 completeness gate for a packaged comma_desktop bundle (macOS `.app`, Windows program folder or Linux package
# directory).
# Checks fonts, build.json, notification/onboarding WAVs (>44B, 48 kHz stereo PCM16 for onboarding),
# Info.plist required keys and MacAppsHost executable on macOS, and installer metadata on Linux.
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
  # Never ship legacy Swift UI NotchHost in Comma Pion packages.
  notch_hits="$(find "$bundle" -name 'NotchHost' 2>/dev/null || true)"
  if [ -n "$notch_hits" ]; then
    err "forbidden legacy Swift UI NotchHost found in bundle: $notch_hits"
  fi
  if [ "$staging_full" -eq 1 ]; then
    check_exec "$res/mesh/target/release/comma-station" "comma-station launcher"
    check_exec "$res/node/bin/node" "comma-station bundled node"
    check_file_nonempty "$res/station/main.js" "comma-station main.js"
    check_exec "$res/native/darwin/$arch/synch" "synch ($arch)"
    check_exec "$res/native/darwin/$arch/opendropkit" "opendropkit ($arch)"
    check_exec "$res/native/macos/CommaSleepGuard" "CommaSleepGuard daemon"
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
    err "forbidden legacy Swift UI NotchHost found in bundle: $notch_hits"
  fi
  if [ "$staging_full" -eq 1 ]; then
    check_file_nonempty "$res/mesh/target/release/comma-station.exe" "comma-station launcher (win)"
    check_file_nonempty "$res/node/node.exe" "comma-station bundled node.exe"
    check_file_nonempty "$res/station/main.js" "comma-station main.js"
    check_file_nonempty "$res/native/win32/$arch/synch.exe" "synch.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cua-driver.exe" "cua-driver.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cua-driver-uia.exe" "cua-driver-uia.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cua-cursor-theme.exe" "cua-cursor-theme.exe ($arch)"
    check_file_nonempty "$res/native/win32/$arch/cursor-themes/comma.brand.cua-theme" "comma.brand.cua-theme ($arch)"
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
    err "forbidden legacy Swift UI NotchHost found in bundle: $notch_hits"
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
