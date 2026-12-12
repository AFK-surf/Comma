// Checks literal Pion message names against both shared catalogs and rejects Admin-only keys.
// For msg(), also checks required placeholders when the call supplies inline arguments.
//
//   node clients/pion/scripts/check-i18n-usage.mjs
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, resolve } from "node:path";
import { clientsDir, pionDir } from "./lib.mjs";

const messagesDir = resolve(clientsDir, "shared/i18n/messages");
const en = JSON.parse(readFileSync(resolve(messagesDir, "en.json"), "utf8"));
const zh = JSON.parse(readFileSync(resolve(messagesDir, "zh-CN.json"), "utf8"));

const textOf = (v) => {
  if (typeof v === "string") return v;
  if (Array.isArray(v) && v[0] && v[0].match) {
    return Object.values(v[0].match).join(" ");
  }
  return "";
};

const paramsOf = (key) => {
  const s = `${textOf(en[key])} ${textOf(zh[key])}`;
  return [...new Set([...s.matchAll(/\{([A-Za-z_][A-Za-z0-9_]*)\}/g)].map((m) => m[1]))].sort();
};

const targetPkgs = [
  "comma_app", "comma_app_state", "comma_bridge", "comma_core", "comma_desktop",
  "comma_harness", "comma_host", "comma_i18n", "comma_mobile", "comma_net",
  "comma_ui", "comma_ui_shots", "comma_web",
];
const files = [];

function walk(dir) {
  for (const name of readdirSync(dir)) {
    const full = join(dir, name);
    const st = statSync(full);
    if (st.isDirectory()) walk(full);
    else if (name.endsWith(".pion") && !name.endsWith("_made.pion")) files.push(full);
  }
}

for (const pkg of targetPkgs) {
  walk(resolve(pionDir, "packages", pkg));
}

function findMatchingParen(src, openIdx) {
  let depth = 0;
  let inStr = false;
  let escape = false;
  for (let i = openIdx; i < src.length; i++) {
    const ch = src[i];
    if (inStr) {
      if (escape) escape = false;
      else if (ch === "\\") escape = true;
      else if (ch === '"') inStr = false;
      continue;
    }
    if (ch === '"') {
      inStr = true;
    } else if (ch === "(") {
      depth++;
    } else if (ch === ")") {
      depth--;
      if (depth === 0) return i;
    }
  }
  return -1;
}

const errors = [];
let checked = 0;

for (const file of files.sort()) {
  const src = readFileSync(file, "utf8");
  const rel = relative(pionDir, file);
  const lineAt = (index) => src.slice(0, index).split("\n").length;
  // Names can reach a lookup through a variable or a conditional branch.
  for (const match of src.matchAll(/"(admin_[a-z0-9_]*)"/g)) {
    const key = match[1];
    if (key === "admin_" || Object.hasOwn(en, key)) {
      errors.push(`${rel}:${lineAt(match.index)}: Admin-only i18n key or prefix "${key}"`);
    }
  }
  const re = /\b(msg|require_key)\s*\(\s*"([a-z][a-z0-9_]*)"\s*([,)+])/g;
  let m;
  while ((m = re.exec(src)) !== null) {
    const [, call, key, next] = m;
    if (key.startsWith("admin_") && (key === "admin_" || Object.hasOwn(en, key))) continue;
    // A dynamic name starts with a fragment, rather than a complete key.
    if (next === "+") continue;
    // Package-level tests can define their own msg() for wire fixtures.
    if (call === "msg" && !/^packages\/[^/]+\/src\//.test(rel)) continue;
    checked++;

    if (!Object.hasOwn(en, key) || !Object.hasOwn(zh, key)) {
      errors.push(`${rel}:${lineAt(m.index)}: unknown i18n key "${key}"`);
      continue;
    }

    if (call !== "msg") continue;
    const required = paramsOf(key);
    if (required.length === 0) continue;

    const openIdx = src.indexOf("(", m.index);
    const closeIdx = findMatchingParen(src, openIdx);
    if (closeIdx < 0) continue;
    const callText = src.slice(openIdx + 1, closeIdx);
    // Look for `args=` parameter. If `args=[...]`, validate inline parameter names; if `args=ident`, trust the variable.
    const argsMatch = /\bargs\s*=\s*/.exec(callText);
    if (!argsMatch) {
      errors.push(`${rel}:${lineAt(m.index)}: msg("${key}") missing required args [${required.join(", ")}]`);
      continue;
    }
    const afterArgs = callText.slice(argsMatch.index + argsMatch[0].length).trimStart();
    if (afterArgs.startsWith("[")) {
      for (const p of required) {
        if (!afterArgs.includes(`"${p}"`)) {
          errors.push(`${rel}:${lineAt(m.index)}: msg("${key}") inline args missing placeholder "${p}"`);
        }
      }
    }
  }
}

if (errors.length > 0) {
  console.error(`check-i18n-usage: ${errors.length} error(s) across ${checked} message lookups:`);
  for (const e of errors) console.error("  " + e);
  process.exit(1);
}
console.log(`check-i18n-usage: ok (${checked} literal message lookups across ${files.length} files)`);
