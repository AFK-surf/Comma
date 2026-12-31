// Run with node clients/scripts/check-mobile-i18n.mjs. XML parsing uses Python 3.
import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const apps = fileURLToPath(new URL("../apps/", import.meta.url));
const read = (path) => readFileSync(path, "utf8");

// Inspect values only. English source keys and message IDs are not translations.
function hasEnglishDriveTerm(value) {
  if (typeof value === "string") {
    const text = value.replace(/\b(?:Google|iCloud|WeCom)\s+Drive\b/g, "");
    return /\b(?:Drive|System\s+Files)\b/.test(text);
  }
  return Object.values(value ?? {}).some(hasEnglishDriveTerm);
}

export function checkChineseTerms(messages, source) {
  return Object.entries(messages)
    .filter(([, value]) => hasEnglishDriveTerm(value))
    .map(([key]) => `${source}: use 云盘 or 系统文件 in ${key}`);
}

function translated(locale) {
  if (locale?.stringUnit?.value?.trim()) return true;
  const forms = Object.values(locale?.variations?.plural ?? {});
  return forms.length > 0 && forms.every((form) => form.stringUnit?.value?.trim());
}

const symbol = /^[a-z][a-z0-9]*(?:_[a-z0-9]+)+(?:\s+%(?:@|lld))*$/;
const lookup =
  /(?:localized:\s*|(?:LocalizedStringKey|LocalizedStringResource|Text|Label|Button|Toggle|Link|Picker|Section|navigationTitle|accessibilityLabel|NSLocalizedString)\(\s*)"([a-z][a-z0-9]*(?:_[a-z0-9]+)+(?:\s+\\\([^"\n]*?\))*)"/g;

function localeValues(locale) {
  const values = [];
  if (typeof locale?.stringUnit?.value === "string") {
    values.push(locale.stringUnit.value);
  }
  for (const form of Object.values(locale?.variations?.plural ?? {})) {
    if (typeof form?.stringUnit?.value === "string") {
      values.push(form.stringUnit.value);
    }
  }
  return values;
}

function checkEnglishWording(values, source, key) {
  const errors = [];
  for (const value of values) {
    if (value.includes("...")) {
      errors.push(
        `${source}: use single-character ellipsis (…) instead of ... in ${key}`
      );
    }
    if (/\(s\)/.test(value)) {
      errors.push(`${source}: avoid (s) pseudo-plural in ${key}`);
    }
  }
  return errors;
}

function checkChineseWording(values, source, key) {
  const errors = [];
  for (const value of values) {
    if (value.includes("...")) {
      errors.push(
        `${source}: use single-character ellipsis (…) instead of ... in ${key}`
      );
    }
    if (/[「」]/.test(value)) {
      errors.push(`${source}: use “” instead of 「」 in ${key}`);
    }
    const stripped = value
      .replace(/%(?:\d+\$)?[@lds]/g, "")
      .replace(/https?:\/\/\S+/g, "")
      .replace(/\d+,\d{3}/g, "");
    if (/[\p{Script=Han}”」）],\s*|,\s*[\p{Script=Han}“（]/u.test(stripped)) {
      errors.push(
        `${source}: use full-width comma (，) between Chinese characters in ${key}`
      );
    }
    if (/请(输入|填写|选择|确认|点击)/u.test(stripped)) {
      errors.push(`${source}: avoid redundant '请' before action verb in ${key}`);
    }
  }
  return errors;
}

export function checkApple(catalog, sources) {
  const { strings, sourceLanguage } = JSON.parse(catalog);
  if (sourceLanguage !== "en") throw new Error("Expected English source language");
  const errors = [];
  const symbols = new Set();
  if (!Object.keys(strings).length) errors.push("Empty Apple catalog");
  for (const [key, entry] of Object.entries(strings)) {
    const en = entry.localizations?.en;
    const zh = entry.localizations?.["zh-Hans"];
    errors.push(...checkChineseTerms({ [key]: zh }, "zh-Hans"));
    const enValues = localeValues(en);
    if (enValues.length === 0 && !symbol.test(key)) enValues.push(key);
    errors.push(...checkEnglishWording(enValues, "Apple en", key));
    if (/\(s\)/.test(key) && !enValues.some((v) => /\(s\)/.test(v))) {
      errors.push(`Apple en: avoid (s) pseudo-plural in ${key}`);
    }
    errors.push(...checkChineseWording(localeValues(zh), "Apple zh-Hans", key));
    if (!/[\p{L}\p{N}]/u.test(key)) continue;
    if (symbol.test(key)) {
      // Swift determines argument types at compile time. Check the name and arity here.
      symbols.add(key.replaceAll("%lld", "%@"));
      if (!translated(en)) errors.push(`Missing English for ${key}`);
    }
    if (!translated(zh)) errors.push(`Missing zh-Hans for ${key}`);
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
chinese = {}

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
            if folder.startswith("values-zh"):
                chinese[f"{folder}/{path.name}: {key}"] = values
            target[key] = " ".join(values) if all(values) else ""
    if not entries and folder in ("values", "values-zh"):
        errors.append(f"No strings in {folder}")
    return entries

if (root / "values-en").exists():
    errors.append("Remove values-en and keep English in values")
en = resources("values")
zh = resources("values-zh")
for folder in sorted(root.glob("values-zh-*")):
    resources(folder.name)
print(json.dumps([en, zh, fixed, chinese, errors], ensure_ascii=False))
`;

function placeholders(value) {
  const tokens = value
    .replaceAll("%%", "")
    .match(/%(?:\d+\$)?[-#+ 0,(<]*\d*(?:\.\d+)?(?:[tT])?[a-zA-Z]/g);
  return [...new Set(tokens)].toSorted().join(" ");
}

export function checkAndroid(res) {
  const [en, zh, fixed, chinese, errors] = JSON.parse(
    execFileSync("python3", ["-c", parseResources, res], { encoding: "utf8" })
  );
  errors.push(...checkChineseTerms(chinese, "Android"));
  for (const [key, value] of Object.entries({ ...en, ...fixed })) {
    if (!value) errors.push(`Empty default ${key}`);
    if (/\p{Script=Han}/u.test(value)) errors.push(`Chinese in default ${key}`);
    errors.push(...checkEnglishWording([value], "Android values", key));
  }
  for (const [key, values] of Object.entries(chinese)) {
    errors.push(...checkChineseWording(values, "Android", key));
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
    ...checkChineseTerms(
      JSON.parse(read(join(apps, "../shared/i18n/messages/zh-CN.json"))),
      "zh-CN.json"
    ),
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
