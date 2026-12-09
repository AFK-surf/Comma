#!/usr/bin/env bash
# 0/1 completeness gate for a packaged comma_desktop bundle (macOS `.app` or Linux package directory).
# Checks fonts, build.json, notification/onboarding WAVs (>44B, 48 kHz stereo PCM16 for onboarding),
# Info.plist required keys and MacAppsHost executable on macOS, and installer metadata on Linux.
#
# Usage:
#   check-package-bundle.sh <bundle_dir> [--arch <arm64|x64>]
set -euo pipefail

bundle=""
arch=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) arch="${2:?--arch needs arm64 or x64}"; shift 2 ;;
    -*) echo "check-package-bundle: unknown option $1" >&2; exit 2 ;;
    *) [ -z "$bundle" ] || { echo "check-package-bundle: one bundle path" >&2; exit 2; }; bundle="$1"; shift ;;
  esac
done
[ -n "$bundle" ] || { echo "usage: check-package-bundle.sh <bundle_dir> [--arch <arm64|x64>]" >&2; exit 2; }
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
else
  kind="linux"
  res="$bundle/resources"
  check_exec "$bundle/comma_desktop" "Linux main executable"
  check_exec "$bundle/install.sh" "Linux install.sh"
  check_file_nonempty "$bundle/VERSION" "Linux VERSION"
  check_file_nonempty "$res/comma.png" "Linux app icon"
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
