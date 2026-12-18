#!/usr/bin/env bash
# Prints the phone app's Info.plist for one platform (iPhoneSimulator or iPhoneOS) and bundle id. Edge to edge
# (InvarEdge: the view reaches under the status bar and the home indicator, which the system says to the app as its safe
# area), the page's colour under the bars light and dark (InvarGround: Comma's bg-primary), a launch screen so the app
# takes the whole screen, iPhone only. The camera and microphone usage texts are the native iOS app's
# (clients/apps/apple/iOS/Info.plist): without them WKWebView gives a Mini App no navigator.mediaDevices, and iOS ends
# the app when it asks for the camera or the microphone.
set -euo pipefail
PLATFORM="${1:?usage: ios-info-plist.sh <iPhoneSimulator|iPhoneOS> <bundle id>}"
BUNDLE_ID="${2:?usage: ios-info-plist.sh <iPhoneSimulator|iPhoneOS> <bundle id>}"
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
  <key>CFBundleSupportedPlatforms</key><array><string>$PLATFORM</string></array>
  <key>MinimumOSVersion</key><string>16.0</string>
  <key>UIDeviceFamily</key><array><integer>1</integer></array>
  <key>UILaunchScreen</key><dict/>
  <key>UIApplicationSupportsIndirectInputEvents</key><true/>
  <key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string></array>
  <key>InvarEdge</key><true/>
  <key>InvarGround</key><string>#FFFFFF,#0E0F11</string>
  <key>NSCameraUsageDescription</key><string>Take photos for your chats, profile, or a mini app you choose. You confirm each photo before sharing it with a mini app.</string>
  <key>NSMicrophoneUsageDescription</key><string>Talk with Comma in a voice call, or dictate a message.</string>
</dict>
</plist>
EOF
