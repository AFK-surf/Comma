// Run with node clients/scripts/check-mobile-i18n.mjs. XML parsing uses Python 3.
import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const apps = fileURLToPath(new URL("../apps/", import.meta.url));
const read = (path) => readFileSync(path, "utf8");

function translated(locale) {
  if (locale?.stringUnit?.value?.trim()) return true;
  const forms = Object.values(locale?.variations?.plural ?? {});
  return forms.length > 0 && forms.every((form) => form.stringUnit?.value?.trim());
}

const symbol = /^[a-z][a-z0-9]*(?:_[a-z0-9]+)+(?:\s+%(?:@|lld))*$/;
const lookup =
  /(?:localized:\s*|(?:LocalizedStringKey|LocalizedStringResource|Text|Label|Button|Toggle|Link|Picker|Section|navigationTitle|accessibilityLabel|NSLocalizedString)\(\s*)"([a-z][a-z0-9]*(?:_[a-z0-9]+)+(?:\s+\\\([^"\n]*?\))*)"/g;

export function checkApple(catalog, sources) {
  const { strings, sourceLanguage } = JSON.parse(catalog);
  if (sourceLanguage !== "en") throw new Error("Expected English source language");
  const errors = [];
  const symbols = new Set();
  if (!Object.keys(strings).length) errors.push("Empty Apple catalog");
  for (const [key, entry] of Object.entries(strings)) {
    if (!/[\p{L}\p{N}]/u.test(key)) continue;
    if (symbol.test(key)) {
      // Swift determines argument types at compile time. Check the name and arity here.
      symbols.add(key.replaceAll("%lld", "%@"));
      if (!translated(entry.localizations?.en))
        errors.push(`Missing English for ${key}`);
    }
    if (!translated(entry.localizations?.["zh-Hans"]))
      errors.push(`Missing zh-Hans for ${key}`);
  }
  for (const [path, source] of sources) {
    for (const [, key] of source.matchAll(lookup)) {
      const name = key.replace(/\\\(.*?\)(?=\s+\\\(|$)/g, "%@");
      if (!symbols.has(name)) errors.push(`${path}: missing ${name}`);
    }
  }
  return errors;
}

// XML structure matters: styles and IDs can share a file and name with a string.
const parseResources = `
import json, pathlib, sys, xml.etree.ElementTree as ET

root = pathlib.Path(sys.argv[1])
errors = []
fixed = {}

def resources(folder):
    entries = {}
    for path in sorted((root / folder).glob("*.xml")):
        for item in ET.parse(path).getroot():
            if item.tag not in ("string", "plurals", "string-array"):
                continue
            key = item.tag + "/" + item.attrib["name"]
            if key in entries or key in fixed:
                errors.append(f"{folder}/{path.name}: duplicate or non-translatable {key}")
                continue
            target = entries
            if item.get("translatable") == "false":
                if folder != "values":
                    errors.append(f"{folder}/{path.name}: non-translatable {key}")
                target = fixed
            parts = [item] if item.tag == "string" else list(item)
            values = ["".join(part.itertext()).strip() for part in parts]
            target[key] = " ".join(values) if all(values) else ""
    if not entries:
        errors.append(f"No strings in {folder}")
    return entries

if (root / "values-en").exists():
    errors.append("Remove values-en and keep English in values")
en = resources("values")
zh = resources("values-zh")
print(json.dumps([en, zh, fixed, errors], ensure_ascii=False))
`;

function placeholders(value) {
  const tokens = value
    .replaceAll("%%", "")
    .match(/%(?:\d+\$)?[-#+ 0,(<]*\d*(?:\.\d+)?(?:[tT])?[a-zA-Z]/g);
  return [...new Set(tokens)].toSorted().join(" ");
}

export function checkAndroid(res) {
  const [en, zh, fixed, errors] = JSON.parse(
    execFileSync("python3", ["-c", parseResources, res], { encoding: "utf8" })
  );
  for (const [key, value] of Object.entries({ ...en, ...fixed })) {
    if (!value) errors.push(`Empty default ${key}`);
    if (/\p{Script=Han}/u.test(value)) errors.push(`Chinese in default ${key}`);
  }
  for (const key of new Set([...Object.keys(en), ...Object.keys(zh)])) {
    if (!(key in en)) errors.push(`Missing English ${key}`);
    if (!zh[key]) errors.push(`Missing or empty Chinese ${key}`);
    if (en[key] && zh[key] && placeholders(en[key]) !== placeholders(zh[key])) {
      errors.push(
        `Placeholder mismatch for ${key}: ${placeholders(en[key])} vs ${placeholders(zh[key])}`
      );
    }
  }
  return errors;
}

function checkPermissions(dir) {
  const catalog = read(join(dir, "InfoPlist.xcstrings"));
  const errors = checkApple(catalog, []);
  const { strings } = JSON.parse(catalog);
  const plist = read(join(dir, "Info.plist"));
  for (const [, key] of plist.matchAll(/<key>(NS\w+UsageDescription)<\/key>/g)) {
    if (!strings[key]?.localizations?.en?.stringUnit?.value?.trim()) {
      errors.push(`${dir}: missing permission ${key}`);
    }
  }
  return errors;
}

function* swiftSources(root) {
  for (const folder of [
    "iOS",
    "Watch",
    "WatchWidgets",
    "ShareExtension",
    "Shared",
    "LiveActivity",
  ]) {
    const dir = join(root, folder);
    for (const file of readdirSync(dir, { recursive: true }).toSorted()) {
      if (file.endsWith(".swift")) yield [join(folder, file), read(join(dir, file))];
    }
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const apple = join(apps, "apple");
  const errors = [
    ...checkApple(
      read(join(apple, "Resources/Localizable.xcstrings")),
      swiftSources(apple)
    ),
    ...["iOS", "Watch", "ShareExtension"].flatMap((target) =>
      checkPermissions(join(apple, target))
    ),
    ...checkAndroid(join(apps, "android/app/src/main/res")),
    ...checkAndroid(join(apps, "android/app/src/debug/res")),
  ];
  if (errors.length) {
    console.error(errors.join("\n"));
    process.exitCode = 1;
  } else {
    console.log("Mobile localization checks passed.");
  }
}
