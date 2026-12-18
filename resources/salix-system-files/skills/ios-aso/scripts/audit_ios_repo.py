#!/usr/bin/env python3
"""Audit an iOS repository for code-side App Store Optimization gaps.

Usage: audit_ios_repo.py <repo> [--latest-ios 27]

Prints one JSON object: repository facts and findings ordered by impact.
Each finding has severity, code, title, impact, evidence and
fix_task_prompt (a ready Task prompt for a coding agent). Exit code 0 after
a completed audit, 2 when the path cannot be read. Python 3 standard
library only; the scan reads at most MAX_FILES files of MAX_BYTES each.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

MAX_FILES = 20000
MAX_BYTES = 2 * 1024 * 1024
SKIP_DIRS = {
    ".git", ".build", ".swiftpm", "node_modules", "Pods", "Carthage", "DerivedData",
    "build", "dist", ".next", "vendor", ".venv", "__pycache__",
}
SEVERITY_RANK = {"high": 0, "medium": 1, "low": 2}

# Framework use in source -> Info.plist purpose strings that use requires.
# Each entry: (code pattern, required keys (any of), description).
USAGE_KEYS = [
    (r"\bAVCaptureDevice\b|\bAVCaptureSession\b|\bUIImagePickerController\b.*\.camera|\bDataScannerViewController\b",
     ["NSCameraUsageDescription"], "camera"),
    (r"\bPHPhotoLibrary\b|\bPHAsset\b",
     ["NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription"], "photo library"),
    (r"\bCLLocationManager\b",
     ["NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription"], "location"),
    (r"\bCNContactStore\b", ["NSContactsUsageDescription"], "contacts"),
    (r"\bEKEventStore\b",
     ["NSCalendarsUsageDescription", "NSCalendarsFullAccessUsageDescription",
      "NSCalendarsWriteOnlyAccessUsageDescription", "NSRemindersUsageDescription",
      "NSRemindersFullAccessUsageDescription"], "calendars or reminders"),
    (r"\bAVAudioRecorder\b|\brecordPermission\b|\brequestRecordPermission\b|\bAVAudioApplication\b",
     ["NSMicrophoneUsageDescription"], "microphone"),
    (r"\bSFSpeechRecognizer\b", ["NSSpeechRecognitionUsageDescription"], "speech recognition"),
    (r"\bHKHealthStore\b", ["NSHealthShareUsageDescription", "NSHealthUpdateUsageDescription"], "HealthKit"),
    (r"\bCBCentralManager\b|\bCBPeripheralManager\b", ["NSBluetoothAlwaysUsageDescription"], "Bluetooth"),
    (r"\bATTrackingManager\b", ["NSUserTrackingUsageDescription"], "tracking"),
    (r"\bLAContext\b", ["NSFaceIDUsageDescription"], "Face ID"),
    (r"\bCMMotionActivityManager\b|\bCMPedometer\b", ["NSMotionUsageDescription"], "motion"),
    (r"\bNFCNDEFReaderSession\b|\bNFCTagReaderSession\b", ["NFCReaderUsageDescription"], "NFC"),
]

REVIEW_RE = re.compile(
    r"\brequestReview\b|SKStoreReviewController|expo-store-review|react-native-rate"
)
IOS_IMPORT_RE = re.compile(r"\bimport\s+(?:UIKit|SwiftUI)\b")
INTRO_CODE_RE = re.compile(r"introductoryOffer|isEligibleForIntroOffer")
SUBSCRIPTION_CODE_RE = re.compile(r"\bProduct\.SubscriptionInfo\b|\.subscription\b|\bautoRenewable\b")
STOREKIT_CODE_RE = re.compile(r"import\s+StoreKit\b")
PBX_TARGET_RE = re.compile(r"IPHONEOS_DEPLOYMENT_TARGET\s*=\s*\"?([0-9.]+)\"?")
YML_TARGET_RE = re.compile(r"(?m)^\s*(?:deploymentTarget:\s*\{[^}]*?iOS:\s*|iOS:\s*|IPHONEOS_DEPLOYMENT_TARGET:\s*)[\"']?([0-9]+(?:\.[0-9]+)?)")
PACKAGE_TARGET_RE = re.compile(r"\.iOS\(\s*(?:\.v([0-9_]+)|\"([0-9.]+)\")")
LOCALE_DIR_RE = re.compile(r"^[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*$")
APP_STORE_LINK_RE = re.compile(r"https?://(?:apps|itunes)\.apple\.com/[^\s\"'<>)]*")
SMART_BANNER_RE = re.compile(r"<meta[^>]+name=[\"']apple-itunes-app[\"']", re.I)
WEB_EXTS = {".html", ".htm", ".tsx", ".jsx", ".astro", ".vue", ".svelte", ".md", ".mdx", ".js", ".ts"}


class Repo:
    def __init__(self, root: Path):
        self.root = root
        self.files: list[Path] = []
        self.dirs: list[Path] = []
        self.truncated = False
        for current, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
            here = Path(current)
            self.dirs.extend(here / d for d in dirnames)
            for name in sorted(filenames):
                if len(self.files) >= MAX_FILES:
                    self.truncated = True
                    break
                self.files.append(here / name)
            if self.truncated:
                break
        self._cache: dict[Path, str] = {}

    def rel(self, path: Path) -> str:
        return path.relative_to(self.root).as_posix()

    def text(self, path: Path) -> str:
        if path not in self._cache:
            try:
                if path.stat().st_size > MAX_BYTES:
                    self._cache[path] = ""
                else:
                    self._cache[path] = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                self._cache[path] = ""
        return self._cache[path]

    def with_suffix(self, *suffixes: str) -> list[Path]:
        return [p for p in self.files if p.suffix in suffixes]

    def named(self, name: str) -> list[Path]:
        return [p for p in self.files if p.name == name]


def finding(severity, code, title, impact, evidence, fix_task_prompt):
    return {
        "severity": severity,
        "code": code,
        "title": title,
        "impact": impact,
        "evidence": evidence[:10],
        "fix_task_prompt": fix_task_prompt,
    }


def first_match(repo: Repo, files: list[Path], pattern: re.Pattern) -> list[str]:
    hits = []
    for path in files:
        if pattern.search(repo.text(path)):
            hits.append(repo.rel(path))
    return hits


def check_review_prompt(repo, sources, findings):
    candidates = sources + repo.with_suffix(".js", ".jsx", ".ts", ".tsx")
    hits = first_match(repo, candidates, REVIEW_RE)
    if hits:
        return hits
    findings.append(finding(
        "high", "review_prompt_missing", "No in-app rating prompt",
        "Ratings volume and average drive App Store search rank and conversion; "
        "without a prompt only unhappy users tend to rate.",
        ["No requestReview or SKStoreReviewController call in Swift or Objective-C sources."],
        "Add an App Store rating prompt with StoreKit's requestReview (SwiftUI "
        "@Environment(\\.requestReview) or AppStore.requestReview(in:)). Ask only after a "
        "completed positive moment (for example a finished core action), at most once per "
        "app version, never on launch or after an error. Add a unit test for the trigger rule.",
    ))
    return []


def language_of(code: str) -> str:
    return code.replace("_", "-").split("-")[0].lower()


def app_languages(repo) -> tuple[set[str], list[str]]:
    langs: set[str] = set()
    evidence = []
    for path in repo.with_suffix(".xcstrings"):
        try:
            data = json.loads(repo.text(path))
        except json.JSONDecodeError:
            continue
        found = {data.get("sourceLanguage")} if data.get("sourceLanguage") else set()
        for entry in (data.get("strings") or {}).values():
            if isinstance(entry, dict):
                found.update((entry.get("localizations") or {}).keys())
        if found:
            langs.update(found)
            evidence.append(repo.rel(path))
    for directory in repo.dirs:
        if directory.suffix == ".lproj" and directory.stem.lower() != "base":
            langs.add(directory.stem)
            evidence.append(repo.rel(directory))
    return langs, sorted(set(evidence))


def metadata_locales(repo) -> tuple[set[str], list[str]]:
    locales: set[str] = set()
    roots = []
    for directory in repo.dirs:
        if directory.name != "metadata":
            continue
        found = set()
        for sub in ("app-info",):
            if (directory / sub).is_dir():
                found.update(p.stem for p in (directory / sub).glob("*.json"))
        versions = directory / "version"
        if versions.is_dir():
            for version in versions.iterdir():
                if version.is_dir():
                    found.update(p.stem for p in version.glob("*.json"))
        for child in directory.iterdir():
            if child.is_dir() and LOCALE_DIR_RE.match(child.name) and any(child.glob("*.txt")):
                found.add(child.name)
        if found:
            locales.update(found)
            roots.append(repo.rel(directory))
    return locales, roots


def check_localization(repo, findings, facts):
    langs, lang_evidence = app_languages(repo)
    locales, roots = metadata_locales(repo)
    facts["app_languages"] = sorted(langs)
    facts["metadata_locales"] = sorted(locales)
    facts["metadata_roots"] = roots
    if not roots:
        findings.append(finding(
            "low", "metadata_not_in_repo", "Store metadata is not in the repository",
            "Metadata outside Git cannot be reviewed or changed in a pull request together "
            "with the features it describes.",
            ["No metadata/ directory with asc (app-info, version) or Fastlane locale folders."],
            "Pull the current App Store metadata into the repository (asc metadata pull or "
            "fastlane deliver download_metadata) under metadata/, commit it, and document "
            "in the README how it is pushed back as an App Store Connect draft.",
        ))
        return
    covered = {language_of(loc) for loc in locales}
    missing = sorted(lang for lang in langs if language_of(lang) not in covered)
    if missing:
        findings.append(finding(
            "high", "metadata_locale_gap",
            f"App speaks {len(missing)} language(s) its store page does not",
            "Users in those languages see an untranslated product page, and the App Store "
            "indexes no keywords for those localizations.",
            [f"App languages without store metadata: {', '.join(missing)}"] + lang_evidence[:4] + roots,
            f"Add App Store metadata localizations for {', '.join(missing)} under {roots[0]}: "
            "name, subtitle, keywords, promotional text, description and release notes, "
            "translated from the primary locale and adapted to local search terms. Run "
            "validate_metadata.py on the directory and fix every error.",
        ))
    if len(langs) <= 1 and langs:
        findings.append(finding(
            "low", "single_language_app", "App ships in one language",
            "Each added localization adds a store page and keyword slots in its storefronts.",
            lang_evidence[:4],
            "Localize the app's user-facing strings with a String Catalog (Localizable.xcstrings) "
            "into the top storefront languages, starting with the language of the largest "
            "non-primary market.",
        ))


def version_tuple(value: str) -> tuple[int, ...]:
    return tuple(int(p) for p in re.findall(r"\d+", value)[:3])


def check_deployment_target(repo, findings, facts, latest_ios):
    targets: dict[str, list[str]] = {}
    for path in repo.with_suffix(".pbxproj"):
        for value in PBX_TARGET_RE.findall(repo.text(path)):
            targets.setdefault(value, []).append(repo.rel(path))
    for path in repo.named("project.yml") + repo.named("project.yaml"):
        for value in YML_TARGET_RE.findall(repo.text(path)):
            targets.setdefault(value, []).append(repo.rel(path))
    for path in repo.named("Package.swift"):
        for major, literal in PACKAGE_TARGET_RE.findall(repo.text(path)):
            value = literal or major.replace("_", ".")
            targets.setdefault(value, []).append(repo.rel(path))
    facts["deployment_targets"] = sorted(targets, key=version_tuple)
    if not targets:
        return
    lowest = min(targets, key=version_tuple)
    facts["deployment_target"] = lowest
    if version_tuple(lowest)[:1] and version_tuple(lowest)[0] >= latest_ios - 1:
        findings.append(finding(
            "medium", "deployment_target_high", f"Minimum iOS version is {lowest}",
            "Devices on older iOS versions cannot install the app, which shrinks the "
            "audience that search and ads can convert.",
            [f"{lowest}: {', '.join(sorted(set(targets[lowest])))}"],
            f"Check whether the app needs iOS {lowest} APIs. If not, lower the deployment "
            f"target to iOS {latest_ios - 2}.0, guard newer APIs with #available, and run the "
            "test suite on the lowest supported simulator.",
        ))


def check_privacy_manifest(repo, sources, findings, facts):
    manifests = [repo.rel(p) for p in repo.named("PrivacyInfo.xcprivacy")]
    facts["privacy_manifests"] = manifests
    if manifests or not sources:
        return
    findings.append(finding(
        "high", "privacy_manifest_missing", "No privacy manifest (PrivacyInfo.xcprivacy)",
        "App Store Connect rejects uploads that use required-reason APIs without a "
        "privacy manifest, which blocks the release that carries the ASO update.",
        ["No PrivacyInfo.xcprivacy in the repository."],
        "Add PrivacyInfo.xcprivacy to the app target: declare NSPrivacyTracking, the "
        "collected data types and every required-reason API the app and its SDKs use "
        "(UserDefaults, file timestamps, system boot time, disk space) with an approved reason.",
    ))


def check_usage_descriptions(repo, sources, findings):
    config_files = [p for p in repo.files if p.name.endswith(".plist") or p.suffix in
                    (".pbxproj", ".xcconfig", ".xcstrings") or p.name in ("project.yml", "project.yaml")]
    config_text = "\n".join(repo.text(p) for p in config_files)
    source_text = {p: repo.text(p) for p in sources}
    missing = []
    for pattern, keys, label in USAGE_KEYS:
        regex = re.compile(pattern)
        users = [repo.rel(p) for p, text in source_text.items() if regex.search(text)]
        if users and not any(key in config_text for key in keys):
            missing.append((label, keys[0], users))
    if not missing:
        return
    findings.append(finding(
        "high", "usage_description_missing",
        f"Missing permission purpose string(s): {', '.join(m[1] for m in missing)}",
        "The app crashes when it requests the permission, and App Review rejects the build.",
        [f"{key} ({label}): used in {', '.join(users[:3])}" for label, key, users in missing],
        "Add these Info.plist purpose strings, each a specific sentence on why the feature "
        "needs the access, and localize them in InfoPlist.xcstrings: "
        + ", ".join(m[1] for m in missing) + ".",
    ))


def check_intro_offer(repo, sources, findings, facts):
    configs = repo.with_suffix(".storekit")
    missing = []
    subscriptions = 0
    for path in configs:
        try:
            data = json.loads(repo.text(path))
        except json.JSONDecodeError:
            continue
        for group in data.get("subscriptionGroups") or []:
            for sub in group.get("subscriptions") or []:
                subscriptions += 1
                if not sub.get("introductoryOffer"):
                    missing.append(f"{repo.rel(path)}: {sub.get('productID') or sub.get('referenceName')}")
    code_subscriptions = [repo.rel(p) for p in sources
                          if STOREKIT_CODE_RE.search(repo.text(p)) and SUBSCRIPTION_CODE_RE.search(repo.text(p))]
    code_intro = first_match(repo, sources, INTRO_CODE_RE)
    facts["storekit_subscriptions"] = subscriptions
    if missing:
        findings.append(finding(
            "medium", "intro_offer_missing", "Subscriptions without an introductory offer",
            "A free trial or intro price raises paid conversion on the product page and in "
            "the paywall.",
            missing,
            "Configure an introductory offer (free trial or pay-as-you-go) for these "
            "subscriptions in App Store Connect and in the .storekit test configuration, and "
            "show the trial terms in the paywall when Product.SubscriptionInfo.isEligibleForIntroOffer is true.",
        ))
    elif code_subscriptions and not code_intro and not subscriptions:
        findings.append(finding(
            "low", "intro_offer_not_shown", "Paywall does not check intro offer eligibility",
            "Eligible users are not told about a trial, which lowers conversion.",
            code_subscriptions[:5],
            "In the paywall, read subscription.introductoryOffer and "
            "isEligibleForIntroOffer, and show the trial or intro price to eligible users.",
        ))


def check_website(repo, findings, facts):
    sites = [d for d in repo.dirs if d.name == "website" and d.parent == repo.root]
    if not sites:
        return
    site = sites[0]
    pages = [p for p in repo.files if site in p.parents and p.suffix in WEB_EXTS]
    banner = first_match(repo, pages, SMART_BANNER_RE)
    links = []
    for page in pages:
        links.extend((repo.rel(page), m) for m in APP_STORE_LINK_RE.findall(repo.text(page)))
    facts["website"] = {"path": repo.rel(site), "smart_banner": bool(banner),
                        "app_store_links": len(links)}
    if not banner:
        findings.append(finding(
            "medium", "smart_app_banner_missing", "Website has no Smart App Banner",
            "iPhone visitors get no one-tap path from the website to the App Store page.",
            [f"No <meta name=\"apple-itunes-app\"> under {repo.rel(site)}/."],
            f"Add <meta name=\"apple-itunes-app\" content=\"app-id=<App Store ID>\"> to the "
            f"shared <head> of the website in {repo.rel(site)}/.",
        ))
    untracked = [f"{page}: {url}" for page, url in links if not ("pt=" in url and "ct=" in url)]
    if untracked:
        findings.append(finding(
            "low", "app_store_link_untracked", "App Store links lack campaign parameters",
            "Without pt= (provider token) and ct= (campaign) App Store Connect cannot "
            "attribute website installs.",
            untracked,
            "Append ?pt=<provider token>&ct=<campaign name> to every App Store link on the "
            "website, with one campaign name per placement (for example ct=website-hero).",
        ))


def audit(root: Path, latest_ios: int = 27) -> dict:
    repo = Repo(root)
    sources = repo.with_suffix(".swift", ".m", ".mm")
    has_ios_project = bool(
        repo.with_suffix(".pbxproj")
        or repo.named("project.yml")
        or repo.named("project.yaml")
        or repo.named("Info.plist")
        or any(d.suffix in (".xcodeproj", ".xcworkspace") or d.name == "ios" for d in repo.dirs)
    )
    has_ios_package = bool(repo.named("Package.swift")) and (
        bool(first_match(repo, repo.named("Package.swift"), PACKAGE_TARGET_RE))
        or bool(first_match(repo, sources, IOS_IMPORT_RE))
    )
    is_ios = bool(sources) and (has_ios_project or has_ios_package)
    facts: dict = {"swift_or_objc_files": len(sources), "scan_truncated": repo.truncated}
    findings: list[dict] = []
    if is_ios:
        facts["review_prompt_files"] = check_review_prompt(repo, sources, findings)
        check_localization(repo, findings, facts)
        check_deployment_target(repo, findings, facts, latest_ios)
        check_privacy_manifest(repo, sources, findings, facts)
        check_usage_descriptions(repo, sources, findings)
        check_intro_offer(repo, sources, findings, facts)
    check_website(repo, findings, facts)
    findings.sort(key=lambda f: SEVERITY_RANK[f["severity"]])
    return {
        "repo": str(root),
        "is_ios_repo": is_ios,
        "facts": facts,
        "summary": {s: sum(1 for f in findings if f["severity"] == s) for s in SEVERITY_RANK},
        "findings": findings,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("repo", help="path to the repository")
    parser.add_argument("--latest-ios", type=int, default=27,
                        help="current major iOS version (default 27)")
    args = parser.parse_args(argv)
    root = Path(args.repo).resolve()
    if not root.is_dir():
        print(json.dumps({"error": "repo_unreadable", "message": f"{root}: not a directory"}))
        return 2
    print(json.dumps(audit(root, args.latest_ios), ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
