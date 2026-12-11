#!/usr/bin/env node
// Temporary stopgap for Linux Comma Pion CI:
// Pion's cas_evict_budget (at pinned PION_SHA) enforces a hardcoded 30%/24%
// linked-binary sub-quota even when total <= max_bytes, which forced
// PION_CACHE_MAX_MB=1280 and let ~750 MiB of stale non-bin objects accumulate
// across commits. This script enforces independent two-tier LRU caps
// (bin <= 300 MiB, non-bin <= 400 MiB) on index.tsv after all pionc lanes have
// ended and pionc cache prune has run.
//
// Remove this script, its test, and its call in .github/workflows/comma-pion-ci.yml
// once the upstream Pion cas_evict_budget P1 root fix lands and PION_SHA is bumped.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const MIB = 1024 * 1024;

export function isSafeKey(ek) {
  if (!ek || typeof ek !== "string") return false;
  if (ek.includes("/") || ek.includes("\\") || ek.includes("\0") || ek.includes("..")) {
    return false;
  }
  if (ek === "." || ek === "..") return false;
  const colon = ek.indexOf(":");
  if (colon >= 0) {
    const rest = ek.slice(colon + 1);
    if (!rest || rest === "." || rest === "..") return false;
  }
  return true;
}

export function isBinEntryKey(ek) {
  if (ek.endsWith(".o")) return false;
  return (
    ek.startsWith("nativebin:") ||
    ek.startsWith("wasmbin:") ||
    ek.startsWith("testbin:") ||
    ek.startsWith("benchbin:")
  );
}

// Mirrors drv_cas_key_files in AFK-surf/pion compiler/src/cli/main.pion.
export function casKeyFiles(ek) {
  if (!isSafeKey(ek)) return [];
  if (ek.startsWith("nativebin:")) {
    const bname = ek.slice("nativebin:".length);
    return [
      ["bin", bname],
      ["bin", `${bname}.syms`],
    ];
  }
  if (ek.startsWith("testbin:")) {
    return [["testbin", ek.slice("testbin:".length)]];
  }
  if (ek.startsWith("testmeta:")) {
    return [["testmeta", ek.slice("testmeta:".length)]];
  }
  if (ek.startsWith("wasmbin:")) {
    const wname = `wasm_${ek.slice("wasmbin:".length)}.wasm`;
    return [
      ["bin", wname],
      ["bin", `${wname}.syms`],
    ];
  }
  if (ek.startsWith("usig:")) {
    const uname = ek.slice("usig:".length);
    return [
      ["usig", `${uname}.sig`],
      ["usig", `${uname}.stub`],
      ["usig", `${uname}.sigh`],
      ["usig", `${uname}.fsig`],
      ["usig", `${uname}.fsigh`],
    ];
  }
  if (ek.startsWith("fsum:")) {
    return [["usig", `${ek.slice("fsum:".length)}.fsum`]];
  }
  if (ek.startsWith("benchbin:")) {
    const bname = ek.slice("benchbin:".length);
    return [
      ["benchbin", bname],
      ["benchbin", `${bname}.syms`],
      ["benchbin", `${bname}.root.syms`],
    ];
  }
  return [
    ["sig", `${ek}.pionsig`],
    ["sig", `${ek}.pionstub`],
    ["ssa", `${ek}.ssa`],
    ["ssa", `${ek}.syms`],
    ["obj", `${ek}.o`],
    ["obj", `${ek}.d`],
    ["obj", `${ek}.a`],
    ["obj", `${ek}.res`],
    ["obj", `${ek}.deps`],
    ["obj", `${ek}.objs`],
    ["obj", `${ek}.osha`],
    ["obj", `${ek}.cmeta`],
    ["rt", `${ek}.a`],
    ["bin", ek],
    ["bin", `wasm_${ek}.wasm`],
    ["bin", `wasm_${ek}.wasm.syms`],
  ];
}

export function parseIndex(text) {
  const entries = [];
  for (const raw of text.split(/\r?\n/)) {
    if (!raw) continue;
    const parts = raw.split("\t");
    if (parts.length < 3 || !parts[0]) continue;
    if (!/^\d+$/.test(parts[1]) || !/^\d+$/.test(parts[2])) continue;
    const bytes = Number.parseInt(parts[1], 10);
    const lastAccessMs = Number.parseInt(parts[2], 10);
    if (!Number.isSafeInteger(bytes) || !Number.isSafeInteger(lastAccessMs)) {
      continue;
    }
    entries.push({ key: parts[0], bytes, lastAccessMs });
  }
  return entries;
}

export function formatIndex(entries) {
  let out = "";
  for (const e of entries) {
    out += `${e.key}\t${e.bytes}\t${e.lastAccessMs}\n`;
  }
  return out;
}

function compareOlder(a, b) {
  if (a.lastAccessMs !== b.lastAccessMs) return a.lastAccessMs - b.lastAccessMs;
  if (a.key < b.key) return -1;
  if (a.key > b.key) return 1;
  return 0;
}

function removeEntryFiles(cacheDir, ek) {
  const files = casKeyFiles(ek);
  if (files.length === 0) {
    throw new Error(`unsafe CAS key: ${ek}`);
  }
  for (const [bucket, rel] of files) {
    const bucketPath = path.join(cacheDir, bucket);
    let st;
    try {
      st = fs.lstatSync(bucketPath);
    } catch (err) {
      if (err && err.code === "ENOENT") continue;
      throw err;
    }
    if (st.isSymbolicLink() || !st.isDirectory()) {
      throw new Error(`invalid CAS bucket: ${bucketPath}`);
    }
    try {
      fs.unlinkSync(path.join(bucketPath, rel));
    } catch (err) {
      if (!err || err.code !== "ENOENT") {
        throw err;
      }
    }
  }
}

function trimTier(cacheDir, entries, maxBytes, protectSinceMs) {
  let curBytes = 0;
  for (const e of entries) curBytes += e.bytes;
  const beforeBytes = curBytes;
  if (maxBytes <= 0 || beforeBytes <= maxBytes) {
    return {
      kept: entries,
      beforeBytes,
      afterBytes: beforeBytes,
      evictedCount: 0,
      evictedBytes: 0,
    };
  }
  const sorted = [...entries].sort(compareOlder);
  const kept = [];
  let evictedCount = 0;
  let evictedBytes = 0;
  for (const e of sorted) {
    const isProtected = protectSinceMs > 0 && e.lastAccessMs >= protectSinceMs;
    if (curBytes > maxBytes && !isProtected) {
      removeEntryFiles(cacheDir, e.key);
      curBytes -= e.bytes;
      evictedCount += 1;
      evictedBytes += e.bytes;
    } else {
      kept.push(e);
    }
  }
  return { kept, beforeBytes, afterBytes: curBytes, evictedCount, evictedBytes };
}

export function trimCas(cacheDir, { binMaxBytes, nonBinMaxBytes, protectSinceMs = 0 }) {
  const indexPath = path.join(cacheDir, "index.tsv");
  let text;
  try {
    text = fs.readFileSync(indexPath, "utf8");
  } catch (err) {
    if (err && err.code === "ENOENT") {
      return {
        missing: true,
        bin: { beforeBytes: 0, afterBytes: 0, evictedCount: 0, evictedBytes: 0 },
        nonBin: { beforeBytes: 0, afterBytes: 0, evictedCount: 0, evictedBytes: 0 },
      };
    }
    throw err;
  }

  const entries = parseIndex(text);
  const binEntries = [];
  const nonBinEntries = [];
  for (const e of entries) {
    if (isBinEntryKey(e.key)) binEntries.push(e);
    else nonBinEntries.push(e);
  }

  const bin = trimTier(cacheDir, binEntries, binMaxBytes, protectSinceMs);
  const nonBin = trimTier(cacheDir, nonBinEntries, nonBinMaxBytes, protectSinceMs);

  if (bin.evictedCount > 0 || nonBin.evictedCount > 0) {
    const tmpPath = path.join(cacheDir, `index.tsv.trim.${process.pid}.tmp`);
    fs.writeFileSync(tmpPath, formatIndex([...bin.kept, ...nonBin.kept]), "utf8");
    fs.renameSync(tmpPath, indexPath);
  }

  return { missing: false, bin, nonBin };
}

function fmtMiB(bytes) {
  return `${(bytes / MIB).toFixed(1)} MiB`;
}

function main(argv) {
  if (argv.length < 1) {
    console.error("usage: trim-cas.mjs <cache-dir> --bin-max-mb <n> --non-bin-max-mb <n> [--protect-since-ms <ms>]");
    process.exit(2);
  }
  const cacheDir = argv[0];
  let binMaxMb = 300;
  let nonBinMaxMb = 400;
  let protectSinceMs = 0;
  for (let i = 1; i < argv.length; i += 2) {
    const flag = argv[i];
    const val = Number.parseInt(argv[i + 1] ?? "", 10);
    if (!Number.isFinite(val) || val < 0) {
      console.error(`invalid value for ${flag}: ${argv[i + 1] ?? ""}`);
      process.exit(2);
    }
    if (flag === "--bin-max-mb") binMaxMb = val;
    else if (flag === "--non-bin-max-mb") nonBinMaxMb = val;
    else if (flag === "--protect-since-ms") protectSinceMs = val;
    else {
      console.error(`unknown flag: ${flag}`);
      process.exit(2);
    }
  }

  const res = trimCas(cacheDir, {
    binMaxBytes: binMaxMb * MIB,
    nonBinMaxBytes: nonBinMaxMb * MIB,
    protectSinceMs,
  });
  if (res.missing) {
    console.log("CAS two-tier trim: index.tsv absent, nothing to trim");
    return;
  }
  const totalEvicted = res.bin.evictedCount + res.nonBin.evictedCount;
  const totalEvictedBytes = res.bin.evictedBytes + res.nonBin.evictedBytes;
  console.log(
    `CAS two-tier trim (bin<=${binMaxMb}MiB, non-bin<=${nonBinMaxMb}MiB): ` +
      `bin ${fmtMiB(res.bin.beforeBytes)} -> ${fmtMiB(res.bin.afterBytes)}, ` +
      `non-bin ${fmtMiB(res.nonBin.beforeBytes)} -> ${fmtMiB(res.nonBin.afterBytes)}, ` +
      `evicted ${totalEvicted} entries (${fmtMiB(totalEvictedBytes)})`,
  );
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2));
}
