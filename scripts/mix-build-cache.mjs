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
//   mix-build-cache.mjs restore CACHE BUILD SOURCE...
//   mix-build-cache.mjs save CACHE BUILD
//   mix-build-cache.mjs prune PARENT KEEP MAX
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
import { join, relative } from "node:path";
import { pathToFileURL } from "node:url";

const COMMITTED = "sources.json";
const PENDING = "sources.pending.json";
const BUILD = "build";
// Build output and fetched dependencies, not sources.
const SOURCE_SKIP = new Set(["_build", "deps"]);
const BUILD_SKIP = new Set(["prod/rel"]);

const mtimeMs = (stat) => Number(stat.mtimeNs / 1000000n);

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

// Makes `to` an exact copy of `from` (files, modes, mtimes, symlinks), except
// the relative paths in `skip`, which it neither copies nor deletes. A file
// with the same size, mode and mtime is taken to be the same and not copied.
export function mirror(from, to, skip = new Set(), base = from) {
  mkdirSync(to, { recursive: true });
  const names = new Set();
  for (const entry of readdirSync(from)) {
    const source = join(from, entry);
    if (skip.has(relative(base, source))) continue;
    names.add(entry);
    const target = join(to, entry);
    const stat = lstatSync(source, { bigint: true });
    let existing = lstatOrNull(target);
    if (stat.isDirectory()) {
      if (existing && !existing.isDirectory()) {
        rmSync(target, { recursive: true, force: true });
      }
      mirror(source, target, skip, base);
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
      const mtime = new Date(mtimeMs(stat));
      utimesSync(target, mtime, mtime);
    }
  }
  for (const entry of readdirSync(to)) {
    const target = join(to, entry);
    if (!names.has(entry) && !skip.has(relative(base, join(from, entry)))) {
      rmSync(target, { recursive: true, force: true });
    }
  }
}

export function restore(cache, build, roots, now = Date.now()) {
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
      utimesSync(path, new Date(mtime), new Date(mtime));
      sources[path] = { sha256, mtime };
    }
  }
  writeFileSync(join(cache, PENDING), JSON.stringify(sources));
  if (committed) mirror(join(cache, BUILD), build, BUILD_SKIP);
  return { restored: committed !== null, kept, changed };
}

export function save(cache, build) {
  const pending = join(cache, PENDING);
  if (!existsSync(pending)) throw new Error(`no restored source state in ${cache}`);
  // The build directory and the source state change together: until the new
  // state is committed, restore treats the cache as empty.
  rmSync(join(cache, COMMITTED), { force: true });
  mirror(build, join(cache, BUILD), BUILD_SKIP);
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

function main([command, ...args]) {
  if (command === "restore" && args.length >= 3) {
    const [cache, build, ...roots] = args;
    const result = restore(cache, build, roots);
    console.log(
      `mix build cache: ${result.restored ? "restored" : "empty"}, ` +
        `${result.kept} unchanged and ${result.changed} changed source files`
    );
  } else if (command === "save" && args.length === 2) {
    save(args[0], args[1]);
  } else if (
    command === "prune" &&
    args.length === 3 &&
    /^[1-9][0-9]*$/.test(args[2])
  ) {
    prune(args[0], args[1], Number(args[2]));
  } else {
    console.error(
      "usage: mix-build-cache.mjs restore CACHE BUILD SOURCE... | save CACHE BUILD | prune PARENT KEEP MAX"
    );
    process.exit(2);
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  main(process.argv.slice(2));
}
