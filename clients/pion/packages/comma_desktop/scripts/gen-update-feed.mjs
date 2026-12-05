#!/usr/bin/env node
// Writes a release feed (`release.json`) for one packed build, in the format of Invar's `updater::parse_release_feed`
// (packages/updater/src/feed.pion at the Invar pin): the version, the version code, the release file's name, its
// SHA-256 and size, and the optional deltas from older builds and the raw artifact a delta makes. The app reads it
// with `updater::check_for_update` (src/shell.pion) and downloads the files named in it from the feed's own folder,
// so every file is uploaded beside release.json. Node only, no packages.
//
//   node gen-update-feed.mjs --file <release file> --version <version> --version-code <n>
//        [--delta <from>=<delta file>]... [--raw <raw artifact>] [--out <release.json>]
//
// The release file is the one the host puts in place: `Comma[-Staging]-<n>-arm64-mac.zip` (macOS),
// `comma-desktop[-staging]-<n>-x64-linux.tar.gz` (Linux), `Comma[-Staging]-<n>-x64-win.exe` (Windows). Without --out
// the feed goes to stdout. `comma_desktop --check-feed <release.json>` reads it back as the app does.
import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { stat, writeFile } from "node:fs/promises";
import { basename } from "node:path";
import { pathToFileURL } from "node:url";

const MAX_CODE = 2147483647;
const SAFE_NAME = /^[A-Za-z0-9._-]+$/;
const VERSION = /^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$/;

// A file's SHA-256 (lowercase hex) and size in bytes.
export async function digest(path) {
  const info = await stat(path);
  if (!info.isFile()) throw new Error(`${path} is not a file`);
  if (info.size <= 0) throw new Error(`${path} is empty`);
  const hash = createHash("sha256");
  for await (const chunk of createReadStream(path)) hash.update(chunk);
  return { sha256: hash.digest("hex"), size: info.size };
}

// The name a file has in the feed: its own, which Invar takes only as a safe relative path.
function feedName(path) {
  const name = basename(path);
  if (!SAFE_NAME.test(name) || name === "." || name === "..") {
    throw new Error(`${name}: a release file's name may hold only letters, digits, '.', '_' and '-'`);
  }
  return name;
}

function versionCode(value, what) {
  const n = typeof value === "number" ? value : /^[0-9]+$/.test(String(value)) ? Number(value) : NaN;
  if (!Number.isSafeInteger(n) || n <= 0 || n > MAX_CODE) {
    throw new Error(`${what} must be a whole number from 1 to ${MAX_CODE}, not ${JSON.stringify(value)}`);
  }
  return n;
}

// The feed object, its keys in the order they are written.
export async function makeFeed({ file, version, versionCode: code, deltas = [], raw }) {
  if (typeof version !== "string" || !VERSION.test(version)) {
    throw new Error(`--version must be <major>.<minor>.<patch>[-<suffix>], not ${JSON.stringify(version)}`);
  }
  const build = versionCode(code, "--version-code");
  const feed = { version, versionCode: build, file: feedName(file), ...(await digest(file)) };
  if (raw) feed.raw = await digest(raw);
  if (deltas.length > 0) {
    const seen = new Set();
    feed.deltas = [];
    for (const d of deltas) {
      const from = versionCode(d.from, "a delta's from");
      if (from >= build) throw new Error(`a delta from ${from} is not from an older build than ${build}`);
      if (seen.has(from)) throw new Error(`two deltas from ${from}`);
      seen.add(from);
      feed.deltas.push({ from, file: feedName(d.file), ...(await digest(d.file)) });
    }
  }
  return feed;
}

export function feedText(feed) {
  return `${JSON.stringify(feed, null, 2)}\n`;
}

export function parseArgs(argv) {
  const out = { deltas: [] };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = argv[i + 1];
    if (value === undefined) throw new Error(`${flag} needs a value`);
    if (flag === "--file") out.file = value;
    else if (flag === "--version") out.version = value;
    else if (flag === "--version-code") out.versionCode = value;
    else if (flag === "--raw") out.raw = value;
    else if (flag === "--out") out.out = value;
    else if (flag === "--delta") {
      const at = value.indexOf("=");
      if (at <= 0) throw new Error(`--delta takes <from>=<file>, not ${value}`);
      out.deltas.push({ from: value.slice(0, at), file: value.slice(at + 1) });
    } else throw new Error(`unknown argument ${flag}`);
    i += 1;
  }
  if (!out.file) throw new Error("--file is required");
  return out;
}

async function main(argv) {
  const args = parseArgs(argv);
  const text = feedText(await makeFeed(args));
  if (args.out) await writeFile(args.out, text);
  else process.stdout.write(text);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  main(process.argv.slice(2)).catch((e) => {
    console.error(`gen-update-feed: ${e.message}`);
    process.exit(2);
  });
}
