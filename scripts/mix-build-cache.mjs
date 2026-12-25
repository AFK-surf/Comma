#!/usr/bin/env node
// Keeps a Mix build directory between Docker builds in a BuildKit cache mount,
// so `mix compile` in systems/Dockerfile recompiles only what changed.
//
// COPY gives every source file a new mtime, and Mix decides staleness by
// mtime first. `restore` gives each source file whose content is the same as
// at the last successful build the mtime it had then, gives every other
// source file the current time, and restores the build directory of that
// build. `save` runs only after a successful build: it stores the build
// directory and then commits the source state. Without a committed state,
// `restore` restores nothing and the build starts from the image's own build
// directory, as a build without the cache does.
//
//   mix-build-cache.mjs restore [--apps APPS_DIR] CACHE BUILD SOURCE...
//   mix-build-cache.mjs save [--apps APPS_DIR] CACHE BUILD
//   mix-build-cache.mjs prune PARENT KEEP MAX
//
// When --apps APPS_DIR is given, non-umbrella entries under `prod/lib/<dep>`
// are neither cached nor overwritten on restore, so freshly compiled deps
// from the Docker dependency layer remain authoritative even after config.exs
// edits.
//
// The build runs in the same directory every time, so compile-time paths do
// not change. The cache never stores `prod/rel`: `mix release` writes the
// release from the compiled build each time.
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { join, relative, sep } from "node:path";
import { pathToFileURL } from "node:url";

const COMMITTED = "sources.json";
const PENDING = "sources.pending.json";
const BUILD = "build";
// Build output and fetched dependencies, not sources.
const SOURCE_SKIP = new Set(["_build", "deps"]);
const BUILD_SKIP = new Set(["prod/rel"]);

const mtimeMs = (stat) => Number(stat.mtimeNs / 1000000n);

// utimes takes seconds as a double and cuts it to nanoseconds, so a whole
// millisecond often lands just below itself and reads back 1 ms earlier. One
// microsecond more keeps it in its millisecond.
function setMtime(path, ms) {
  const seconds = (ms + 0.001) / 1000;
  utimesSync(path, seconds, seconds);
}

function lstatOrNull(path) {
  try {
    return lstatSync(path, { bigint: true });
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}

function* sourceFiles(root, top = root) {
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const path = join(root, entry.name);
    if (root === top && SOURCE_SKIP.has(entry.name)) continue;
    if (entry.isDirectory()) yield* sourceFiles(path, top);
    else if (entry.isFile()) yield path;
  }
}

const digest = (path) => createHash("sha256").update(readFileSync(path)).digest("hex");

function readUmbrellaApps(appsDir) {
  const apps = new Set();
  for (const entry of readdirSync(appsDir, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const mixFile = join(appsDir, entry.name, "mix.exs");
    if (!existsSync(mixFile)) continue;
    const match = readFileSync(mixFile, "utf8").match(/\bapp:\s*:([a-z0-9_]+)/);
    apps.add(match ? match[1] : entry.name);
  }
  return apps;
}

function makeSkipPredicate(umbrellaApps) {
  return (rel) => {
    const normalized = sep === "/" ? rel : rel.split(sep).join("/");
    if (BUILD_SKIP.has(normalized)) return true;
    if (!umbrellaApps) return false;
    const parts = normalized.split("/");
    return (
      parts.length === 3 &&
      parts[0] === "prod" &&
      parts[1] === "lib" &&
      !umbrellaApps.has(parts[2])
    );
  };
}

// Makes `to` an exact copy of `from` (files, modes, mtimes, symlinks), except
// the relative paths matched by `skip`, which it neither copies nor deletes. A
// file with the same size, mode and mtime is taken to be the same and not
// copied.
export function mirror(from, to, skip = () => false, base = from) {
  const isSkipped = typeof skip === "function" ? skip : (rel) => skip.has(rel);
  mkdirSync(to, { recursive: true });
  const names = new Set();
  for (const entry of readdirSync(from)) {
    const source = join(from, entry);
    if (isSkipped(relative(base, source))) continue;
    names.add(entry);
    const target = join(to, entry);
    const stat = lstatSync(source, { bigint: true });
    let existing = lstatOrNull(target);
    if (stat.isDirectory()) {
      if (existing && !existing.isDirectory()) {
        rmSync(target, { recursive: true, force: true });
      }
      mirror(source, target, isSkipped, base);
      chmodSync(target, Number(stat.mode & 0o7777n));
    } else if (stat.isSymbolicLink()) {
      const link = readlinkSync(source);
      if (existing?.isSymbolicLink() && readlinkSync(target) === link) continue;
      if (existing) rmSync(target, { recursive: true, force: true });
      symlinkSync(link, target);
    } else if (stat.isFile()) {
      if (
        existing?.isFile() &&
        existing.size === stat.size &&
        existing.mode === stat.mode &&
        mtimeMs(existing) === mtimeMs(stat)
      ) {
        continue;
      }
      if (existing) {
        rmSync(target, { recursive: true, force: true });
        existing = null;
      }
      copyFileSync(source, target);
      chmodSync(target, Number(stat.mode & 0o7777n));
      setMtime(target, mtimeMs(stat));
    }
  }
  for (const entry of readdirSync(to)) {
    const target = join(to, entry);
    if (!names.has(entry) && !isSkipped(relative(base, join(from, entry)))) {
      rmSync(target, { recursive: true, force: true });
    }
  }
}

export function restore(cache, build, roots, now = Date.now(), options = {}) {
  mkdirSync(cache, { recursive: true });
  const committedPath = join(cache, COMMITTED);
  const committed = existsSync(committedPath)
    ? JSON.parse(readFileSync(committedPath, "utf8"))
    : null;
  const sources = {};
  let kept = 0;
  let changed = 0;
  for (const root of roots) {
    for (const path of sourceFiles(root)) {
      const sha256 = digest(path);
      const previous = committed?.[path];
      const mtime = previous?.sha256 === sha256 ? previous.mtime : now;
      if (mtime === now) changed += 1;
      else kept += 1;
      setMtime(path, mtime);
      sources[path] = { sha256, mtime };
    }
  }
  writeFileSync(join(cache, PENDING), JSON.stringify(sources));
  const umbrellaApps = options.appsDir ? readUmbrellaApps(options.appsDir) : null;
  if (committed) mirror(join(cache, BUILD), build, makeSkipPredicate(umbrellaApps));
  return { restored: committed !== null, kept, changed };
}

export function save(cache, build, options = {}) {
  const pending = join(cache, PENDING);
  if (!existsSync(pending)) throw new Error(`no restored source state in ${cache}`);
  // The build directory and the source state change together: until the new
  // state is committed, restore treats the cache as empty.
  rmSync(join(cache, COMMITTED), { force: true });
  const umbrellaApps = options.appsDir ? readUmbrellaApps(options.appsDir) : null;
  mirror(build, join(cache, BUILD), makeSkipPredicate(umbrellaApps));
  renameSync(pending, join(cache, COMMITTED));
}

// Keeps KEEP and the MAX - 1 most recently used other entries of PARENT.
export function prune(parent, keep, max) {
  mkdirSync(join(parent, keep), { recursive: true });
  const now = new Date();
  utimesSync(join(parent, keep), now, now);
  const others = readdirSync(parent)
    .filter((name) => name !== keep)
    .map((name) => ({ name, mtime: statSync(join(parent, name)).mtimeMs }))
    .toSorted((a, b) => b.mtime - a.mtime);
  for (const { name } of others.slice(Math.max(0, max - 1))) {
    rmSync(join(parent, name), { recursive: true, force: true });
  }
}

function parseAppsOption(rawArgs) {
  if (rawArgs[0] === "--apps") {
    if (rawArgs.length < 2) return null;
    return { appsDir: rawArgs[1], rest: rawArgs.slice(2) };
  }
  return { appsDir: null, rest: rawArgs };
}

function main([command, ...rawArgs]) {
  if (command === "restore") {
    const parsed = parseAppsOption(rawArgs);
    if (parsed && parsed.rest.length >= 3) {
      const [cache, build, ...roots] = parsed.rest;
      const result = restore(cache, build, roots, Date.now(), {
        appsDir: parsed.appsDir,
      });
      console.log(
        `mix build cache: ${result.restored ? "restored" : "empty"}, ` +
          `${result.kept} unchanged and ${result.changed} changed source files`
      );
      return;
    }
  } else if (command === "save") {
    const parsed = parseAppsOption(rawArgs);
    if (parsed && parsed.rest.length === 2) {
      save(parsed.rest[0], parsed.rest[1], { appsDir: parsed.appsDir });
      return;
    }
  } else if (
    command === "prune" &&
    rawArgs.length === 3 &&
    /^[1-9][0-9]*$/.test(rawArgs[2])
  ) {
    prune(rawArgs[0], rawArgs[1], Number(rawArgs[2]));
    return;
  }
  console.error(
    "usage: mix-build-cache.mjs restore [--apps APPS_DIR] CACHE BUILD SOURCE... | save [--apps APPS_DIR] CACHE BUILD | prune PARENT KEEP MAX"
  );
  process.exit(2);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  main(process.argv.slice(2));
}
