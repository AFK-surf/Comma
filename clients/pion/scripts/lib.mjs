// Shared helpers of the Pion generators: load Comma's TypeScript modules in plain Node (type stripping, with a hook
// that resolves their extensionless imports and JSON), write a generated file or compare it (`--check`).
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { register } from "node:module";
import { dirname, relative, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

register(
  "data:text/javascript," +
    encodeURIComponent(`
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
export async function resolve(s, c, next) {
  if ((s.startsWith("./") || s.startsWith("../")) && !/\\.[cm]?[jt]sx?(on)?$/.test(s)) {
    for (const ext of [".ts", ".tsx", "/index.ts"]) {
      const u = new URL(s + ext, c.parentURL);
      if (existsSync(fileURLToPath(u))) return next(u.href, c);
    }
  }
  return next(s, c);
}
export async function load(u, c, next) {
  return next(u, u.endsWith(".json") ? { ...c, importAttributes: { type: "json" } } : c);
}`),
);

/** `clients/pion`. */
export const pionDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");
/** `clients`. */
export const clientsDir = resolve(pionDir, "..");

/** Import a module of `clients/` by its path there. */
export const importClient = (path) => import(pathToFileURL(resolve(clientsDir, path)).href);

/** Whether this run only compares (`--check`). */
export const checking = process.argv.includes("--check");

/** The value of `--name <value>` on the command line, if any. */
export const flag = (name) => {
  const i = process.argv.indexOf(`--${name}`);
  return i >= 0 ? process.argv[i + 1] : undefined;
};

/**
 * Write `text` to `path` (relative to `clients/pion`), or with `--check` compare: exit 1 and say so when the file on
 * disk differs from what the sources make now.
 */
export const emit = (path, text, summary) => {
  const out = resolve(pionDir, path);
  if (checking) {
    const now = existsSync(out) ? readFileSync(out, "utf8") : "";
    if (now !== text) {
      console.error(`${relative(clientsDir, out)} is stale: run node clients/pion/scripts/${process.argv[1].split("/").pop()}`);
      process.exitCode = 1;
      return;
    }
    console.log(`${relative(clientsDir, out)} up to date (${summary})`);
    return;
  }
  writeFileSync(out, text);
  console.log(`wrote ${relative(clientsDir, out)} (${summary})`);
};

/** camelCase / kebab / digits to a Pion identifier part. */
export const snake = (k) =>
  String(k)
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .replace(/[^A-Za-z0-9]+/g, "_")
    .replace(/^_+|_+$/g, "")
    .toLowerCase();

/** Parts joined as one identifier. */
export const ident = (parts) => parts.map(snake).filter(Boolean).join("_").replace(/__+/g, "_");

/** A Double literal. */
export const dbl = (n) => {
  if (!Number.isFinite(n)) throw new Error(`not a finite number: ${n}`);
  const s = String(n);
  return /[.e]/.test(s) ? (s.includes("e") ? Number(n).toFixed(12).replace(/0+$/, "0") : s) : `${s}.0`;
};

/** A Pion string literal (UTF-8 kept as is; escapes Pion knows: \n \r \t \\ \" \u{H}). */
export const str = (s) =>
  JSON.stringify(String(s)).replace(/\\(u[0-9a-fA-F]{4}|.)/g, (all, e) =>
    e === "b" ? "\\u{8}" : e === "f" ? "\\u{c}" : e.length === 5 ? `\\u{${e.slice(1)}}` : all,
  );
