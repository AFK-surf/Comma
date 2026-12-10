import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const scriptsDir = dirname(fileURLToPath(import.meta.url));
const nativePlist = join(scriptsDir, "../../../../apps/apple/iOS/Info.plist");

// The string of each <key> in a plist's top dict (the keys here are unique and their values one <string> each).
function usageTexts(xml) {
  const texts = {};
  for (const m of xml.matchAll(/<key>(NS\w+UsageDescription)<\/key>\s*<string>([^<]*)<\/string>/g)) texts[m[1]] = m[2];
  return texts;
}

// iOS ends an app that asks for the camera or the microphone without these texts, and WKWebView gives a Mini App no
// navigator.mediaDevices; the phone app says what the native iOS app says.
test("the phone app's Info.plist has the native iOS app's camera and microphone texts", () => {
  const native = usageTexts(readFileSync(nativePlist, "utf8"));
  for (const platform of ["iPhoneSimulator", "iPhoneOS"]) {
    const ours = usageTexts(
      execFileSync("bash", [join(scriptsDir, "ios-info-plist.sh"), platform, "dev.comma.pion.mobile"], { encoding: "utf8" }),
    );
    for (const key of ["NSCameraUsageDescription", "NSMicrophoneUsageDescription"]) {
      assert.ok(native[key], `${key} in the native iOS app`);
      assert.equal(ours[key], native[key], `${key} for ${platform}`);
    }
  }
});
