// Per-file ceilings under packages/. Lower these as occurrences go away, never raise them.
// Unlike check-i18n-usage's package totals, count individual calls, even on the same line.
import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import { resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const rules = {
  en_zh: {
    hint: "use msg() with the shared catalogs",
    pattern: /\ben_zh\s*\(/g,
    caps: {
      "comma_mobile/src/apps.pion": 5,
      "comma_mobile/src/chat.pion": 14,
      "comma_mobile/src/chrome.pion": 4,
      "comma_mobile/src/filters.pion": 11,
      "comma_mobile/src/home.pion": 10,
      "comma_mobile/src/inbox.pion": 3,
      "comma_mobile/src/login.pion": 4,
      "comma_mobile/src/new_task.pion": 10,
      "comma_mobile/src/overlay.pion": 1,
      "comma_mobile/src/root.pion": 1,
      "comma_mobile/src/settings.pion": 25,
      "comma_ui_shots/src/composer.pion": 2,
      "comma_web/src/net.pion": 1,
    },
  },
  // These constructors return the anchor for tooltip_node(layer, anchor, label).
  // Only flag explicit `let _ =` discards. A named or returned view can be wired elsewhere.
  tooltip: {
    hint: "keep the button view and bind tooltip_node(layer, button, label)",
    pattern:
      /\blet\s+_\s*=\s*(?:comma_ui\s*::\s*)?(?:icon_button_node|shell_icon_button_node(?:_toggle)?|toolbar_icon_button)\s*\(/g,
    caps: {
      "comma_app/src/cards.pion": 2,
      "comma_app/src/chat.pion": 3,
      "comma_app/src/document_editor.pion": 1,
      "comma_app/src/drive.pion": 4,
      "comma_app/src/file_preview_views.pion": 4,
      "comma_app/src/login.pion": 1,
      "comma_app/src/new_task.pion": 1,
      "comma_app/src/pdf_pages.pion": 1,
      "comma_app/src/settings_pages.pion": 1,
      "comma_app/src/shell_overlays.pion": 1,
      "comma_app/src/sidebar.pion": 5,
      "comma_app/src/web_routes.pion": 3,
      "comma_ui/src/component_state_matrix.pion": 2,
      "comma_ui/src/gallery.pion": 2,
      "comma_ui/src/slider.pion": 1,
    },
  },
  // ZIP fixtures silently ignore add_file_stored failures. A negative test that
  // rejects Ok and expects Err is different: only catch two empty arms together.
  ignored_result: {
    hint: "assert success or report the fixture error in the Err arm",
    pattern:
      /\bOk\s*\(\s*_\s*\)\s*=>\s*\(\s*\)\s*;?\s*Err\s*\(\s*_\s*\)\s*=>\s*\(\s*\)/g,
    caps: {
      "comma_app/src/drive_preview_parity_gate_test.pion": 1,
      "comma_app/src/file_preview_data_test.pion": 1,
      "comma_app/src/office_preview_test.pion": 1,
      "comma_app/src/office_sheet_tabs_test.pion": 1,
      "comma_app/src/preview_drive_wave45a_test.pion": 1,
    },
  },
};

function* sources(root) {
  for (const entry of readdirSync(root, { recursive: true, withFileTypes: true })) {
    if (!entry.isFile() || !entry.name.endsWith(".pion")) continue;
    const path = resolve(entry.parentPath, entry.name);
    const file = path
      .slice(root.length + 1)
      .split(sep)
      .join("/");
    if (file.endsWith("_test.pion") || /(?:^|\/)src\//.test(file)) {
      yield [file, readFileSync(path, "utf8")];
    }
  }
}

// Mask non-code without losing line numbers or joining identifiers.
function mask(source, keepStrings = false) {
  return source.replace(
    /\/\/[^\n]*|\/\*[\s\S]*?\*\/|#\|[^\n]*|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'/g,
    (part) => (keepStrings && part[0] !== "/" ? part : part.replace(/[^\n]/g, " "))
  );
}

const runtimeFile = "comma_desktop/src/compute_node.pion";
const manifestFile = ".github/agent-vmm-host.json";

function readHostManifest() {
  const cwd = fileURLToPath(new URL("../../../", import.meta.url));
  try {
    return JSON.parse(readFileSync(resolve(cwd, manifestFile), "utf8"));
  } catch (error) {
    // The generated-files job checks out only clients/. Read the index only for a
    // sparse entry, never as a substitute for a deleted or invalid working copy.
    if (error.code !== "ENOENT") throw error;
    const git = (...args) => execFileSync("git", args, { cwd, encoding: "utf8" });
    if (git("ls-files", "-t", "--", manifestFile).trim() !== "S " + manifestFile)
      throw error;
    return JSON.parse(git("show", ":" + manifestFile));
  }
}

function checkRuntimePins(source, host, errors) {
  const code = mask(source, true);
  const structure = mask(source);
  // A newline can continue the expression with "is" or "as". Only a declaration or EOF ends it.
  const literal =
    /^\s*:\s*String\s*=\s*"([^"\\\r\n]+)"(?:[ \t]*;)?[ \t\r]*(?=$|\n\s*(?:$|#(?:\[|[a-z])|(?:pub|let|const|fn|async|struct|enum|type|trait|impl|import|extern|test)\b))/;
  // The desktop builds the URL from the feed and path. The archive size is only in the manifest.
  for (const key of ["release_id", "path", "sha256"]) {
    const name = "pinned_runtime_" + key;
    const pattern = new RegExp("^[ \\t]*(?:pub\\s+)?let\\s+" + name + "\\b", "gm");
    const defs = [...code.matchAll(pattern)];
    const first = defs[0];
    // Count shadowing declarations too, but only accept a top-level binding in column zero.
    const before = structure.slice(0, first?.index ?? 0);
    let depth = 0;
    for (const brace of before.match(/[{}]/g) ?? []) depth += brace === "{" ? 1 : -1;
    const topLevel = first && !/^[ \t]/.test(first[0]) && depth === 0;
    const body = topLevel ? code.slice(first.index + first[0].length) : "";
    const value = body.match(literal)?.[1];
    if (defs.length === 1 && value && value === host?.[key]) continue;
    const line = before.split("\n").length;
    errors.push(
      `packages/${runtimeFile}:${line}: ${name} must be one string literal matching ${manifestFile} (${key})`
    );
  }
}

function locations(file, source) {
  const test = file.endsWith("_test.pion");
  const buttons = /^comma_(app|ui)\/src\//.test(file);
  if (
    test
      ? !source.includes("Err")
      : !source.includes("en_zh") && !(buttons && source.includes("button"))
  ) {
    return {};
  }
  const code = mask(source);
  const found = {};
  for (const [name, rule] of Object.entries(rules)) {
    if (test !== (name === "ignored_result") || (name === "tooltip" && !buttons))
      continue;
    for (const match of code.matchAll(rule.pattern)) {
      const before = code.slice(0, match.index);
      if (name === "en_zh" && file.endsWith("/common.pion") && /\bfn\s+$/.test(before))
        continue;
      (found[name] ??= []).push(before.split("\n").length);
    }
  }
  return found;
}

export function check(files, host) {
  const errors = [];
  const notes = [];
  const counts = {};
  let runtime = "";
  for (const [file, source] of files) {
    if (file === runtimeFile) runtime = source;
    counts[file] = locations(file, source);
    for (const [name, lines] of Object.entries(counts[file])) {
      const { caps, hint } = rules[name];
      const cap = caps[file] ?? 0;
      // A count cannot identify which occurrence was inserted. Show every candidate.
      if (lines.length > cap) {
        for (const line of lines) {
          errors.push(
            `packages/${file}:${line}: ${name} (${lines.length}/${cap}): ${hint}`
          );
        }
      }
    }
  }
  if (Object.keys(counts).length === 0) {
    return { errors: ["No .pion files scanned under packages/"], notes };
  }
  if (host !== undefined) checkRuntimePins(runtime, host, errors);
  for (const [name, { caps }] of Object.entries(rules)) {
    for (const [file, cap] of Object.entries(caps)) {
      const count = counts[file]?.[name]?.length ?? 0;
      if (count < cap) notes.push(`${file}: lower ${name} cap from ${cap} to ${count}`);
    }
  }
  return { errors, notes };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const { errors, notes } = check(
    sources(fileURLToPath(new URL("../packages", import.meta.url))),
    readHostManifest()
  );
  for (const note of notes) console.warn(note);
  for (const error of errors) console.error(error);
  if (errors.length) process.exitCode = 1;
}
