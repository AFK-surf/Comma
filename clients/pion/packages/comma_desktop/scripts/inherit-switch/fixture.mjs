#!/usr/bin/env node
// The drills' isolated feeds, built from the live Electron Windows staging feed's shape (live-shape/, fetched read-only
// from the public address, README.md): the old feed A with the same keys and entries as the live one (two Full, thirty
// deltas, the versioned portable zip, the installer and its pointer, assets.staging.json, RELEASES-staging), each
// package a small stand-in whose SHA1, SHA256 and size are its own; and the inherit feed B, empty. Written as files under --out, laid out as the objects they stand for (`<out>/<key>`), or handed
// to drill.mjs, which loads them into a local S3-compatible server. Nothing here reads or writes a real feed.
//
//   node fixture.mjs --out <dir>
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export const OLD_PREFIX = "comma/electron/staging/win32";
export const INHERIT_PREFIX = "comma/pion/staging-inherit/win-x64";

const here = dirname(fileURLToPath(import.meta.url));

function hashes(bytes) {
  return {
    SHA1: createHash("sha1").update(bytes).digest("hex").toUpperCase(),
    SHA256: createHash("sha256").update(bytes).digest("hex").toUpperCase(),
    Size: bytes.length,
  };
}

// (a stand-in for a named object: its own small content, so its hashes are real)
function standIn(name) {
  return Buffer.from(`stand-in for ${name}\n`, "utf8");
}

/** The old feed's objects: name → bytes, built on the live shape. */
export function oldFeedObjects() {
  const live = JSON.parse(readFileSync(join(here, "live-shape", "releases.staging.json"), "utf8"));
  const assets = JSON.parse(readFileSync(join(here, "live-shape", "assets.staging.json"), "utf8"));
  const pointer = readFileSync(join(here, "live-shape", "setup.staging.txt"), "utf8");
  const objects = new Map();
  const feed = { Assets: [] };
  for (const entry of live.Assets) {
    const bytes = standIn(entry.FileName);
    objects.set(entry.FileName, bytes);
    // (the live entry's fields, in its order, with the stand-in's hashes and size)
    const own = hashes(bytes);
    const out = {};
    for (const key of Object.keys(entry)) out[key] = key in own ? own[key] : entry[key];
    feed.Assets.push(out);
  }
  for (const a of assets) {
    if (!objects.has(a.RelativeFileName)) objects.set(a.RelativeFileName, standIn(a.RelativeFileName));
  }
  const setupName = pointer.trim();
  objects.set(setupName, standIn(setupName));
  objects.set("setup.staging.txt", Buffer.from(pointer, "utf8"));
  objects.set("assets.staging.json", Buffer.from(JSON.stringify(assets), "utf8"));
  // (Squirrel's RELEASES: the Full entries, `SHA1 FileName Size`, as the live one lists them, BOM first)
  const fulls = feed.Assets.filter((a) => a.Type === "Full").toReversed();
  objects.set("RELEASES-staging", Buffer.from("﻿" + fulls.map((a) => `${a.SHA1} ${a.FileName} ${a.Size}`).join("\n"), "utf8"));
  objects.set("releases.staging.json", Buffer.from(JSON.stringify(feed), "utf8"));
  return objects;
}

/** Every object of the drills' store: its key and bytes. */
export function storeObjects() {
  const all = new Map();
  for (const [name, bytes] of oldFeedObjects()) all.set(`${OLD_PREFIX}/${name}`, bytes);
  return all;
}

function main() {
  const args = process.argv.slice(2);
  if (args.length !== 2 || args[0] !== "--out") {
    console.error("usage: fixture.mjs --out <dir>");
    process.exit(2);
  }
  const out = args[1];
  const all = storeObjects();
  for (const [key, bytes] of all) {
    mkdirSync(dirname(join(out, key)), { recursive: true });
    writeFileSync(join(out, key), bytes);
  }
  console.log(`fixture: ${all.size} objects (${OLD_PREFIX}; ${INHERIT_PREFIX} empty) under ${out}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main();
