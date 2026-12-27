// Checks literal Pion message names against both shared catalogs and rejects Admin-only keys.
// For msg(), also checks required placeholders when the call supplies inline arguments.
// Two ratchets over every package's sources (not `*_test.pion`, not generated):
// - `en_zh(` lines: at most each package's cap (`enZhCaps`, 0 where none is listed). Words a page says come from the
//   shared catalogs; lower a cap as lines go, never raise it.
// - a workspace kind's string compared (`kind == "team"`, `!= "guest"`, `"standard" =>`, `is_team_workspace`) only
//   in comma_workspace's `workspace_grants.pion`: the rest asks it (`workspace_grants`, `is_team`, ...).
// Both run on made-up sources first, so a ratchet that stops catching what it is for fails here too.
//
//   node clients/pion/scripts/check-i18n-usage.mjs
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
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
  "comma_android", "comma_app", "comma_app_state", "comma_bridge", "comma_core", "comma_desktop",
  "comma_harness", "comma_host", "comma_i18n", "comma_liquid", "comma_mobile", "comma_net", "comma_phone",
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

// --- Ratchets -------------------------------------------------------------------------------------------------------

// (the `en_zh(` lines each package keeps until its words are in the shared catalogs; 0 where none is listed)
const enZhCaps = {
  comma_app: 1,
  comma_mobile: 88,
  comma_ui_shots: 2,
  comma_web: 1,
};
const kindHome = "packages/comma_workspace/src/workspace_grants.pion";
const kindCompared = /[!=]=\s*"(?:team|guest|standard)"|"(?:team|guest|standard)"\s*(?:[!=]=|=>)|\bis_team_workspace\b/;

// (a line without its `//` comment, a string's `//` kept)
function code(line) {
  let inStr = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (inStr) {
      if (ch === "\\") i++;
      else if (ch === '"') inStr = false;
    } else if (ch === '"') {
      inStr = true;
    } else if (ch === "/" && line[i + 1] === "/") {
      return line.slice(0, i);
    }
  }
  return line;
}

/** The ratchets' errors over `sources` ([{ rel, src }], `rel` from clients/pion) and each package's `en_zh(` lines. */
function ratchetErrors(sources) {
  const out = [];
  const counts = {};
  for (const { rel, src } of sources) {
    const pkg = rel.split("/")[1];
    src.split("\n").forEach((line, i) => {
      if (line.includes("en_zh(")) counts[pkg] = (counts[pkg] ?? 0) + 1;
      if (rel !== kindHome && kindCompared.test(code(line))) {
        out.push(`${rel}:${i + 1}: a workspace kind's string compared outside ${kindHome}: ask comma_workspace (workspace_grants, is_team, is_guest, is_own)`);
      }
    });
  }
  for (const [pkg, n] of Object.entries(counts).sort()) {
    const cap = enZhCaps[pkg] ?? 0;
    if (n > cap) out.push(`packages/${pkg}: ${n} en_zh( lines, over its cap of ${cap}: use a message of clients/shared/i18n`);
  }
  return { errors: out, counts };
}

// (the ratchets on made-up sources: each must catch its case and pass the rest)
function selfCheck() {
  const fails = [];
  const expect = (what, sources, caught) => {
    const n = ratchetErrors(sources).errors.length;
    if ((n > 0) !== caught) fails.push(`${what}: ${caught ? "not caught" : `caught (${n})`}`);
  };
  expect("en_zh( in a package capped at 0", [{ rel: "packages/comma_core/src/a.pion", src: 'let s = en_zh("a", "b")' }], true);
  expect("en_zh( one over a cap", [{ rel: "packages/comma_web/src/a.pion", src: 'en_zh("a", "b")\nen_zh("c", "d")' }], true);
  expect("en_zh( at its cap", [{ rel: "packages/comma_web/src/a.pion", src: 'en_zh("a", "b")' }], false);
  expect('kind == "team" outside the grants', [{ rel: "packages/comma_app/src/a.pion", src: 'if w.kind == "team" {' }], true);
  expect('kind != "guest" outside the grants', [{ rel: "packages/comma_core/src/a.pion", src: 'kind != "guest" && x' }], true);
  expect('"standard" => outside the grants', [{ rel: "packages/comma_core/src/a.pion", src: '    "standard" => 1' }], true);
  expect("is_team_workspace outside the grants", [{ rel: "packages/comma_app/src/a.pion", src: "is_team_workspace(w)" }], true);
  expect("a kind compared in the grants", [{ rel: kindHome, src: '    "team" => WorkspaceKind::Team' }], false);
  expect("a kind compared in a comment", [{ rel: "packages/comma_core/src/a.pion", src: '// (`kind === "standard"`)' }], false);
  expect("a kind's words in a string", [{ rel: "packages/comma_core/src/a.pion", src: 'let u = "https://x/?k == \\"team\\""' }], false);
  return fails;
}

const selfFails = selfCheck();
if (selfFails.length > 0) {
  console.error(`check-i18n-usage: the ratchets fail their own cases:`);
  for (const f of selfFails) console.error("  " + f);
  process.exit(1);
}
const ratchetFiles = [];
const walkAll = (dir) => {
  for (const name of readdirSync(dir)) {
    const full = join(dir, name);
    if (statSync(full).isDirectory()) walkAll(full);
    else if (name.endsWith(".pion") && !name.endsWith("_test.pion") && !name.endsWith("_made.pion")) ratchetFiles.push(full);
  }
};
const packagesDir = resolve(pionDir, "packages");
for (const pkg of readdirSync(packagesDir)) {
  if (existsSync(resolve(packagesDir, pkg, "pion.toml"))) walkAll(resolve(packagesDir, pkg));
}
const ratchet = ratchetErrors(ratchetFiles.sort().map((f) => ({ rel: relative(pionDir, f), src: readFileSync(f, "utf8") })));
errors.push(...ratchet.errors);
const enZhSaid = Object.entries(ratchet.counts).sort().map(([p, n]) => `${p} ${n}/${enZhCaps[p] ?? 0}`).join(", ");

if (errors.length > 0) {
  console.error(`check-i18n-usage: ${errors.length} error(s) across ${checked} message lookups:`);
  for (const e of errors) console.error("  " + e);
  process.exit(1);
}
console.log(`check-i18n-usage: ok (${checked} literal message lookups across ${files.length} files; en_zh( lines by package, cap: ${enZhSaid}; no workspace kind compared outside comma_workspace)`);
