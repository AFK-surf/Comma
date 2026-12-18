#!/usr/bin/env node
// The drills' isolated feeds, built from the live Electron Windows feed's shape of a channel (live-shape/ for staging,
// live-shape/prod/ for prod, fetched read-only from the public address, README.md): the old feed A with the same keys and entries as the live one (two Full, thirty
// deltas, the versioned portable zip, the installer and its pointer, assets.staging.json, RELEASES-staging), each
// package a small stand-in whose SHA1, SHA256 and size are its own; and the inherit feed B, empty. Written as files under --out, laid out as the objects they stand for (`<out>/<key>`), or handed
// to drill.mjs, which loads them into a local S3-compatible server. Nothing here reads or writes a real feed.
//
// The prod feed has the prod names (releases.prod.json, assets.prod.json, RELEASES-prod, setup.prod.txt).
//
//   node fixture.mjs --out <dir> [--channel staging|prod]
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { channelConfig } from "./switch.mjs";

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
export function oldFeedObjects(channel = "staging") {
  const cfg = channelConfig(channel);
  const shape = channel === "staging" ? join(here, "live-shape") : join(here, "live-shape", channel);
  const live = JSON.parse(readFileSync(join(shape, cfg.feed), "utf8"));
  const assets = JSON.parse(readFileSync(join(shape, cfg.manifest), "utf8"));
  const pointer = readFileSync(join(shape, cfg.setupPointer), "utf8");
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
  objects.set(cfg.setupPointer, Buffer.from(pointer, "utf8"));
  objects.set(cfg.manifest, Buffer.from(JSON.stringify(assets), "utf8"));
  // (Squirrel's RELEASES: the Full entries, `SHA1 FileName Size`, as the live one lists them, BOM first)
  const fulls = feed.Assets.filter((a) => a.Type === "Full").toReversed();
  objects.set(cfg.releases, Buffer.from("﻿" + fulls.map((a) => `${a.SHA1} ${a.FileName} ${a.Size}`).join("\n"), "utf8"));
  objects.set(cfg.feed, Buffer.from(JSON.stringify(feed), "utf8"));
  return objects;
}

/** Every object of the drills' store: its key and bytes. */
export function storeObjects(channel = "staging") {
  const all = new Map();
  for (const [name, bytes] of oldFeedObjects(channel)) all.set(`${channelConfig(channel).oldPrefix}/${name}`, bytes);
  return all;
}

function main() {
  const args = process.argv.slice(2);
  if (!(args.length === 2 || args.length === 4) || args[0] !== "--out" || (args.length === 4 && args[2] !== "--channel")) {
    console.error("usage: fixture.mjs --out <dir> [--channel staging|prod]");
    process.exit(2);
  }
  const out = args[1];
  const channel = args[3] ?? "staging";
  const { oldPrefix, inheritPrefix } = channelConfig(channel);
  const all = storeObjects(channel);
  for (const [key, bytes] of all) {
    mkdirSync(dirname(join(out, key)), { recursive: true });
    writeFileSync(join(out, key), bytes);
  }
  console.log(`fixture: ${all.size} objects (${oldPrefix}; ${inheritPrefix} empty) under ${out}`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) main();
