// Verifies every literal `msg("...")` call across Pion UI/host packages references a real key in
// `clients/packages/i18n/messages/{en,zh-CN}.json` and supplies all required `{placeholder}` arguments
// when inline `args=[...]` (or no `args`) are passed.
//
//   node clients/pion/scripts/check-i18n-usage.mjs
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, resolve } from "node:path";
import { clientsDir, pionDir } from "./lib.mjs";

const messagesDir = resolve(clientsDir, "packages/i18n/messages");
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

const targetPkgs = ["comma_app", "comma_mobile", "comma_desktop", "comma_bridge", "comma_web", "comma_host"];
const files = [];

function walk(dir) {
  for (const name of readdirSync(dir)) {
    const full = join(dir, name);
    const st = statSync(full);
    if (st.isDirectory()) walk(full);
    else if (name.endsWith(".pion")) files.push(full);
  }
}

for (const pkg of targetPkgs) {
  const srcDir = resolve(pionDir, "packages", pkg, "src");
  if (statSync(srcDir, { throwIfNoEntry: false })?.isDirectory()) {
    walk(srcDir);
  }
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
  const re = /\bmsg\(\s*"([a-z][a-z0-9_]*)"\s*([,)+])/g;
  let m;
  while ((m = re.exec(src)) !== null) {
    // Skip dynamic string concatenation like msg("prefix_" + id).
    if (m[2] === "+") continue;
    const key = m[1];
    const line = src.slice(0, m.index).split("\n").length;
    const openIdx = src.indexOf("(", m.index);
    const closeIdx = findMatchingParen(src, openIdx);
    if (closeIdx < 0) continue;
    const callText = src.slice(openIdx + 1, closeIdx);
    checked++;

    if (!(key in en) || !(key in zh)) {
      errors.push(`${rel}:${line}: unknown i18n key "${key}"`);
      continue;
    }

    const required = paramsOf(key);
    if (required.length === 0) continue;

    // Look for `args=` parameter. If `args=[...]`, validate inline parameter names; if `args=ident`, trust the variable.
    const argsMatch = /\bargs\s*=\s*/.exec(callText);
    if (!argsMatch) {
      // `msg_plural` handles `{count}` automatically, plain `msg` does not.
      errors.push(`${rel}:${line}: msg("${key}") missing required args [${required.join(", ")}]`);
      continue;
    }
    const afterArgs = callText.slice(argsMatch.index + argsMatch[0].length).trimStart();
    if (afterArgs.startsWith("[")) {
      for (const p of required) {
        if (!afterArgs.includes(`"${p}"`)) {
          errors.push(`${rel}:${line}: msg("${key}") inline args missing placeholder "${p}"`);
        }
      }
    }
  }
}

if (errors.length > 0) {
  console.error(`check-i18n-usage: ${errors.length} error(s) across ${checked} msg() calls:`);
  for (const e of errors) console.error("  " + e);
  process.exit(1);
}
console.log(`check-i18n-usage: ok (${checked} literal msg() calls across ${files.length} files)`);
