import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import audit_ios_repo  # noqa: E402

FINDING_KEYS = {"severity", "code", "title", "impact", "evidence", "fix_task_prompt"}


class AuditIosRepoTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel, content):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content if isinstance(content, str) else json.dumps(content), encoding="utf-8")

    def base_app(self, target="26.0"):
        self.write("App.xcodeproj/project.pbxproj", f"IPHONEOS_DEPLOYMENT_TARGET = {target};\n")
        self.write("App/Info.plist", "<plist><dict></dict></plist>")
        self.write("App/CameraView.swift", "import AVFoundation\nlet d = AVCaptureDevice.default(for: .video)\n")
        self.write("App/Localizable.xcstrings", {
            "sourceLanguage": "en",
            "strings": {"hello": {"localizations": {"de": {}, "ja": {}}}},
        })
        self.write("metadata/en-US/name.txt", "Comma")
        self.write("App/Paywall.swift", "import StoreKit\nlet s = product.subscription\n")
        self.write("App/Comma.storekit", {"subscriptionGroups": [{"subscriptions": [
            {"productID": "pro_monthly", "introductoryOffer": None},
            {"productID": "pro_annual", "introductoryOffer": {"paymentMode": "free"}},
        ]}]})
        self.write("website/index.html",
                   '<a href="https://apps.apple.com/app/id123">Download</a>')

    def test_reports_each_gap_with_a_fix_task_ordered_by_severity(self):
        self.base_app()
        result = audit_ios_repo.audit(self.root, latest_ios=27)
        self.assertTrue(result["is_ios_repo"])
        by_code = {f["code"]: f for f in result["findings"]}
        self.assertEqual(set(by_code), {
            "review_prompt_missing", "metadata_locale_gap", "privacy_manifest_missing",
            "usage_description_missing", "deployment_target_high", "intro_offer_missing",
            "smart_app_banner_missing", "app_store_link_untracked",
        })
        for f in result["findings"]:
            self.assertEqual(set(f), FINDING_KEYS)
            self.assertTrue(f["fix_task_prompt"])
        ranks = [audit_ios_repo.SEVERITY_RANK[f["severity"]] for f in result["findings"]]
        self.assertEqual(ranks, sorted(ranks))
        self.assertIn("de, ja", by_code["metadata_locale_gap"]["evidence"][0])
        self.assertIn("NSCameraUsageDescription", by_code["usage_description_missing"]["title"])
        self.assertEqual(by_code["intro_offer_missing"]["evidence"], ["App/Comma.storekit: pro_monthly"])
        self.assertEqual(result["facts"]["deployment_target"], "26.0")

    def test_fixed_repo_has_no_findings(self):
        self.base_app(target="17.0")
        self.write("App/Info.plist", "<key>NSCameraUsageDescription</key><string>Scan</string>")
        self.write("App/Review.swift", "@Environment(\\.requestReview) var requestReview\n")
        self.write("App/PrivacyInfo.xcprivacy", "<plist/>")
        self.write("metadata/de-DE/name.txt", "Comma")
        self.write("metadata/ja/name.txt", "Comma")
        self.write("App/Comma.storekit", {"subscriptionGroups": [{"subscriptions": [
            {"productID": "pro_monthly", "introductoryOffer": {"paymentMode": "free"}}]}]})
        self.write("website/index.html",
                   '<meta name="apple-itunes-app" content="app-id=123">'
                   '<a href="https://apps.apple.com/app/id123?pt=1&ct=site">Get</a>')
        result = audit_ios_repo.audit(self.root, latest_ios=27)
        self.assertEqual(result["findings"], [])
        self.assertEqual(result["facts"]["metadata_locales"], ["de-DE", "en-US", "ja"])

    def test_asc_layout_and_xcodegen_target(self):
        self.write("project.yml", "options:\n  deploymentTarget:\n    iOS: \"18.0\"\n")
        self.write("Sources/App.swift", "AppStore.requestReview(in: scene)\n")
        self.write("App/fr.lproj/Localizable.strings", '"a" = "b";')
        self.write("AppStore/metadata/app-info/en-US.json", {"name": "Comma"})
        self.write("AppStore/metadata/version/1.0/en-US.json", {"keywords": "a"})
        result = audit_ios_repo.audit(self.root, latest_ios=27)
        self.assertEqual(result["facts"]["deployment_targets"], ["18.0"])
        self.assertEqual(result["facts"]["metadata_roots"], ["AppStore/metadata"])
        gap = [f for f in result["findings"] if f["code"] == "metadata_locale_gap"]
        self.assertIn("fr", gap[0]["evidence"][0])

    def test_non_ios_repo_and_cli(self):
        self.write("server/main.go", "package main")
        out = subprocess.run([sys.executable, str(HERE / "audit_ios_repo.py"), str(self.root)],
                             capture_output=True, text=True, check=True)
        result = json.loads(out.stdout)
        self.assertFalse(result["is_ios_repo"])
        self.assertEqual(result["findings"], [])
        missing = subprocess.run([sys.executable, str(HERE / "audit_ios_repo.py"), str(self.root / "nope")],
                                 capture_output=True, text=True)
        self.assertEqual(missing.returncode, 2)

    def test_pure_swift_package_without_ios_signals_is_not_ios_repo(self):
        self.write("Package.swift", (
            "// swift-tools-version: 5.9\n"
            "import PackageDescription\n"
            "let package = Package(name: \"ServerCLI\", platforms: [.macOS(.v14)], targets: [])\n"
        ))
        self.write("Sources/ServerCLI/main.swift", "import Foundation\nprint(\"hello\")\n")
        result = audit_ios_repo.audit(self.root, latest_ios=27)
        self.assertFalse(result["is_ios_repo"])
        self.assertEqual(result["findings"], [])

    def test_swift_package_with_ios_platform_is_ios_repo(self):
        self.write("Package.swift", (
            "// swift-tools-version: 5.9\n"
            "import PackageDescription\n"
            "let package = Package(name: \"MyKit\", platforms: [.iOS(.v17)], targets: [])\n"
        ))
        self.write("Sources/MyKit/View.swift", "import SwiftUI\nstruct V: View { var body: some View { Text(\"Hi\") } }\n")
        result = audit_ios_repo.audit(self.root, latest_ios=27)
        self.assertTrue(result["is_ios_repo"])

    def test_review_prompt_detects_expo_and_react_native_rate(self):
        self.write("ios/AppDelegate.swift", "import UIKit\n")
        self.write("src/rate.ts", "import * as StoreReview from 'expo-store-review';\nStoreReview.requestReview();\n")
        result = audit_ios_repo.audit(self.root, latest_ios=27)
        self.assertTrue(result["is_ios_repo"])
        self.assertEqual(result["facts"]["review_prompt_files"], ["src/rate.ts"])
        self.assertNotIn("review_prompt_missing", {f["code"] for f in result["findings"]})

        # Also check react-native-rate
        (self.root / "src/rate.ts").unlink()
        self.write("src/rnRate.tsx", "import Rate from 'react-native-rate';\nRate.rate({}, () => {});\n")
        result2 = audit_ios_repo.audit(self.root, latest_ios=27)
        self.assertEqual(result2["facts"]["review_prompt_files"], ["src/rnRate.tsx"])
        self.assertNotIn("review_prompt_missing", {f["code"] for f in result2["findings"]})


if __name__ == "__main__":
    unittest.main()
