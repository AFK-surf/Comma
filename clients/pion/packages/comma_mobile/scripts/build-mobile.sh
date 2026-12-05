#!/usr/bin/env bash
# Builds Comma's phone app (comma_mobile/app on Invar's native host) on macOS and prints its sizes:
#   - the iOS Simulator app (ios_sim_arm64), bundled as Comma.app and signed ad hoc;
#   - the iOS device binary (ios_arm64), stripped and gzipped for its size (unsigned: no device certificate here);
#   - the Android library (android_arm64, --emit-cdylib), with the JNI entry points the Invar Android host loads.
# With --shots it also installs the Simulator app on a new iPhone 17 Pro simulator, opens each page in light and dark
# (COMMA_MOBILE_PAGE, the system's appearance) and saves the simulator's screenshots, then deletes the simulator.
#
# Run from clients/pion:
#   PIONC=<pionc2> PION_SRC=<pion source at the pinned commit> \
#     packages/comma_mobile/scripts/build-mobile.sh <out-dir> [--shots]
# PION_SRC lets pionc build its runtime (runtime/pion_rt.c) for the phone targets. ANDROID_NDK_HOME defaults to the
# newest NDK under ~/Library/Android/sdk/ndk.
set -euo pipefail

OUT="${1:?usage: build-mobile.sh <out-dir> [--shots]}"
SHOTS="${2:-}"
: "${PIONC:?set PIONC to pionc2}"
: "${PION_SRC:?set PION_SRC to the pion source tree pionc was built from}"
export PION_SRC
if [ -z "${ANDROID_NDK_HOME:-}" ] && [ -d "$HOME/Library/Android/sdk/ndk" ]; then
  ANDROID_NDK_HOME="$HOME/Library/Android/sdk/ndk/$(ls "$HOME/Library/Android/sdk/ndk" | sort -V | tail -1)"
fi
export ANDROID_NDK_HOME
APP=packages/comma_mobile/app
BUNDLE_ID=dev.comma.pion.mobile
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

size_of() { stat -f %z "$1" 2>/dev/null || stat -c %s "$1"; }
report() { printf '%-44s %12s B  %8.2f MB\n' "$1" "$2" "$(echo "$2 / 1048576" | bc -l)"; }

# The app's Info.plist: edge to edge (MBUIEdge: the view reaches under the status bar and the home indicator, which
# the system says to the app as its safe area), the page's colour under the bars light and dark (MBUIGround: Comma's
# bg-primary), a launch screen so the app takes the whole screen, iPhone only.
info_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Comma</string>
  <key>CFBundleDisplayName</key><string>Comma</string>
  <key>CFBundleExecutable</key><string>Comma</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$1</string></array>
  <key>MinimumOSVersion</key><string>16.0</string>
  <key>UIDeviceFamily</key><array><integer>1</integer></array>
  <key>UILaunchScreen</key><dict/>
  <key>UIApplicationSupportsIndirectInputEvents</key><true/>
  <key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string></array>
  <key>MBUIEdge</key><true/>
  <key>MBUIGround</key><string>#FFFFFF,#0E0F11</string>
</dict>
</plist>
EOF
}

echo "== iOS Simulator (ios_sim_arm64)"
mkdir -p "$OUT/ios-sim/Comma.app"
"$PIONC" build --release --target ios_sim_arm64 -o "$OUT/ios-sim/Comma.app/Comma" "$APP"
info_plist iPhoneSimulator > "$OUT/ios-sim/Comma.app/Info.plist"
codesign --force --sign - --timestamp=none "$OUT/ios-sim/Comma.app"
report "ios-sim Comma (Mach-O)" "$(size_of "$OUT/ios-sim/Comma.app/Comma")"

echo "== iOS device (ios_arm64)"
mkdir -p "$OUT/ios"
"$PIONC" build --release --target ios_arm64 -o "$OUT/ios/Comma" "$APP"
cp "$OUT/ios/Comma" "$OUT/ios/Comma.stripped"
xcrun strip -x "$OUT/ios/Comma.stripped"
gzip -9 -c "$OUT/ios/Comma.stripped" > "$OUT/ios/Comma.stripped.gz"
report "ios Comma (Mach-O)" "$(size_of "$OUT/ios/Comma")"
report "ios Comma, stripped" "$(size_of "$OUT/ios/Comma.stripped")"
report "ios Comma, stripped, gzip -9" "$(size_of "$OUT/ios/Comma.stripped.gz")"
xcrun vtool -show-build "$OUT/ios/Comma" | grep -E 'platform|minos' || true

echo "== Android (android_arm64, cdylib)"
mkdir -p "$OUT/android"
"$PIONC" build --release --target android_arm64 --emit-cdylib "$OUT/android/libcomma_mobile.so" "$APP"
LLVM="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin"
"$LLVM/llvm-strip" --strip-unneeded -o "$OUT/android/libcomma_mobile.stripped.so" "$OUT/android/libcomma_mobile.so"
gzip -9 -c "$OUT/android/libcomma_mobile.stripped.so" > "$OUT/android/libcomma_mobile.stripped.so.gz"
report "android libcomma_mobile.so" "$(size_of "$OUT/android/libcomma_mobile.so")"
report "android libcomma_mobile.so, stripped" "$(size_of "$OUT/android/libcomma_mobile.stripped.so")"
report "android libcomma_mobile.so, stripped, gzip -9" "$(size_of "$OUT/android/libcomma_mobile.stripped.so.gz")"
"$LLVM/llvm-readelf" -h "$OUT/android/libcomma_mobile.stripped.so" | grep -E 'Class|Machine|Type'
echo "JNI_OnLoad: $("$LLVM/llvm-nm" -D --defined-only "$OUT/android/libcomma_mobile.stripped.so" | grep -c ' JNI_OnLoad$')"
echo "Java_dev_invar_* exported: $("$LLVM/llvm-nm" -D --defined-only "$OUT/android/libcomma_mobile.stripped.so" | grep -c ' Java_dev_invar_')"
echo "NEEDED: $("$LLVM/llvm-readelf" -d "$OUT/android/libcomma_mobile.stripped.so" | grep NEEDED | sed 's/.*\[\(.*\)\]/\1/' | tr '\n' ' ')"

[ "$SHOTS" = "--shots" ] || exit 0

echo "== iOS 27 Simulator screenshots"
RUNTIME="$(xcrun simctl list runtimes | grep -o 'com.apple.CoreSimulator.SimRuntime.iOS-27-[0-9]*' | tail -1)"
DEV="$(xcrun simctl create "comma-mobile-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro "$RUNTIME")"
cleanup() { xcrun simctl shutdown "$DEV" >/dev/null 2>&1 || true; xcrun simctl delete "$DEV" >/dev/null 2>&1 || true; }
trap cleanup EXIT
xcrun simctl boot "$DEV"
xcrun simctl bootstatus "$DEV" -b >/dev/null
xcrun simctl status_bar "$DEV" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
xcrun simctl install "$DEV" "$OUT/ios-sim/Comma.app"
mkdir -p "$OUT/shots"
for look in light dark; do
  xcrun simctl ui "$DEV" appearance "$look"
  dark=0; [ "$look" = dark ] && dark=1
  for page in ${COMMA_SHOT_PAGES:-login home tasks chat task inbox settings}; do
    SIMCTL_CHILD_COMMA_MOBILE_PAGE="$page" SIMCTL_CHILD_COMMA_MOBILE_DARK="$dark" \
      xcrun simctl launch --terminate-running-process "$DEV" "$BUNDLE_ID" >/dev/null
    sleep "${COMMA_SHOT_WAIT:-4}"
    xcrun simctl io "$DEV" screenshot --type=png "$OUT/shots/$look-$page.png" >/dev/null 2>&1
    echo "shot $look-$page.png $(size_of "$OUT/shots/$look-$page.png") B"
  done
done
xcrun simctl terminate "$DEV" "$BUNDLE_ID" >/dev/null 2>&1 || true
