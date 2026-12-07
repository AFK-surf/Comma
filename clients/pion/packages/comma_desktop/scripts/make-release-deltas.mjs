#!/usr/bin/env node
// Generates and verifies SFDELTA1 delta patches for a Comma Pion desktop release directory (`dist/<platform>`),
// fetching previous base archives from R2 (or a local directory in tests) and amending `release.json` with `deltas`.
//
// Usage:
//   node make-release-deltas.mjs --platform <win-x64|linux-x64|mac-arm64> --dist <dir>
//        --published-feed <published-release.json> [--bases 5] [--max-ratio 0.85]
//        (--r2-prefix s3://bucket/prefix --r2-endpoint https://... | --local-bases <dir>)
//
// Any single missing/corrupt base logs a warning and is skipped so delta generation never blocks a release.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { availableParallelism, tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

import { ensureNativeDelta, extractInstalled, makeTreeDeltaAsync, rawOf } from "./delta.mjs";
import { feedText, makeFeed } from "./gen-update-feed.mjs";

const sha256 = (b) => createHash("sha256").update(b).digest("hex");
const mb = (n) => `${(n / 1e6).toFixed(2)} MB`;

function warn(msg) {
  if (process.env.GITHUB_ACTIONS === "true") console.log(`::warning::${msg}`);
  else console.error(`warning: ${msg}`);
}

/** Collects up to `maxBases` distinct previous version codes strictly older than `currentCode`, newest first. */
export function collectBaseCodes(publishedFeed, currentCode, maxBases = 5) {
  if (!publishedFeed || typeof publishedFeed !== "object") return [];
  const raw = [];
  if (Number.isSafeInteger(publishedFeed.versionCode)) raw.push(publishedFeed.versionCode);
  if (Array.isArray(publishedFeed.deltas)) {
    for (const d of publishedFeed.deltas) {
      if (d && Number.isSafeInteger(d.from)) raw.push(d.from);
    }
  }
  const seen = new Set();
  const out = [];
  for (const code of raw) {
    if (code <= 0 || code >= currentCode || seen.has(code)) continue;
    seen.add(code);
    out.push(code);
    if (out.length >= maxBases) break;
  }
  return out;
}

function replaceBuildCode(file, currentCode, replacement) {
  const re = new RegExp(`(?<![0-9])${currentCode}(?![0-9])(?=[^/]*$)`);
  const next = file.replace(re, replacement);
  if (next === file) throw new Error(`could not locate build code ${currentCode} in ${file}`);
  return next;
}

/** Names the historical base archive stored on R2 for `fromCode` (Windows uses the portable `.zip`). */
export function baseArchiveName(platform, feedFile, currentCode, fromCode) {
  const renamed = replaceBuildCode(feedFile, currentCode, String(fromCode));
  if (platform === "win-x64") {
    if (!renamed.endsWith(".exe")) throw new Error(`unexpected Windows release file: ${feedFile}`);
    return `${renamed.slice(0, -4)}.zip`;
  }
  return renamed;
}

/** Names the delta file (`Comma-Staging-105-to-106-x64-win.delta`, `comma-desktop-staging-105-to-106-x64-linux.delta`, etc.). */
export function deltaFileName(feedFile, currentCode, fromCode) {
  const renamed = replaceBuildCode(feedFile, currentCode, `${fromCode}-to-${currentCode}`);
  if (renamed.endsWith(".tar.gz")) return `${renamed.slice(0, -7)}.delta`;
  if (renamed.endsWith(".zip") || renamed.endsWith(".exe")) return `${renamed.slice(0, -4)}.delta`;
  return `${renamed}.delta`;
}

function resolveRawTarget(platform, distDir, feedFile) {
  if (platform === "win-x64") {
    if (!feedFile.endsWith(".exe")) throw new Error(`unexpected Windows release file: ${feedFile}`);
    const rawPath = join(distDir, `${feedFile.slice(0, -4)}.raw.exe`);
    if (!existsSync(rawPath)) return null;
    return { path: rawPath, buf: null };
  }
  const buf = rawOf(join(distDir, feedFile));
  return { path: null, buf };
}

async function fetchBaseArchive(name, workDir, opts) {
  if (opts.localBases) {
    const p = join(opts.localBases, name);
    return existsSync(p) ? p : null;
  }
  const dst = join(workDir, name);
  if (typeof opts.fetchBase === "function") {
    try {
      const ok = await opts.fetchBase(name, dst);
      return ok && existsSync(dst) ? dst : null;
    } catch (e) {
      warn(`${opts.platform}: base archive ${name} unavailable (${e instanceof Error ? e.message : String(e)}); skipping delta`);
      return null;
    }
  }
  if (opts.cdnPrefix) {
    const url = `${opts.cdnPrefix.replace(/\/+$/, "")}/${encodeURIComponent(name)}`;
    try {
      const res = await fetch(url, { signal: AbortSignal.timeout(30_000) });
      if (res.ok) {
        writeFileSync(dst, Buffer.from(await res.arrayBuffer()));
        return dst;
      }
      await res.arrayBuffer().catch(() => {});
      if (!opts.r2Prefix || !opts.r2Endpoint) {
        warn(`${opts.platform}: base archive ${name} unavailable (HTTP ${res.status}); skipping delta`);
        return null;
      }
    } catch (e) {
      if (!opts.r2Prefix || !opts.r2Endpoint) {
        warn(`${opts.platform}: base archive ${name} unavailable (${e instanceof Error ? e.message : String(e)}); skipping delta`);
        return null;
      }
    }
  }
  if (!opts.r2Prefix || !opts.r2Endpoint) {
    throw new Error("either --local-bases, --cdn-prefix, fetchBase, or (--r2-prefix and --r2-endpoint) is required");
  }
  const src = `${opts.r2Prefix.replace(/\/+$/, "")}/${name}`;
  const r = spawnSync("aws", ["s3", "cp", "--endpoint-url", opts.r2Endpoint, src, dst], {
    encoding: "utf8",
  });
  if (r.status !== 0 || !existsSync(dst)) {
    const detail = (r.stderr || r.stdout || "").trim().split("\n")[0] || `aws exited ${r.status}`;
    warn(`${opts.platform}: base archive ${name} unavailable (${detail}); skipping delta`);
    return null;
  }
  return dst;
}

async function mapPool(items, concurrency, fn) {
  const results = new Array(items.length);
  let next = 0;
  const worker = async () => {
    for (;;) {
      const i = next++;
      if (i >= items.length) return;
      results[i] = await fn(items[i], i);
    }
  };
  const count = Math.max(1, Math.min(concurrency, items.length));
  await Promise.all(Array.from({ length: count }, () => worker()));
  return results;
}

export async function buildPlatformDeltas(opts) {
  const { platform, distDir, publishedFeedPath, maxBases = 5, maxRatio = 0.85 } = opts;
  const feedPath = join(distDir, "release.json");
  const currentFeed = JSON.parse(readFileSync(feedPath, "utf8"));
  const currentCode = currentFeed.versionCode;
  if (!publishedFeedPath || !existsSync(publishedFeedPath)) {
    console.log(`${platform}: no published feed yet; skipping delta generation`);
    return { feed: currentFeed, deltasMade: [] };
  }
  const publishedFeed = JSON.parse(readFileSync(publishedFeedPath, "utf8"));
  const bases = collectBaseCodes(publishedFeed, currentCode, maxBases);
  if (bases.length === 0) {
    console.log(`${platform}: no older base builds before ${currentCode}; skipping delta generation`);
    return { feed: currentFeed, deltasMade: [] };
  }

  const rawTarget = resolveRawTarget(platform, distDir, currentFeed.file);
  if (!rawTarget) {
    warn(`${platform}: raw target missing for ${currentFeed.file}; skipping delta generation`);
    return { feed: currentFeed, deltasMade: [] };
  }
  const rawBytes = rawTarget.buf ?? readFileSync(rawTarget.path);
  const rawSha = sha256(rawBytes);
  const rawSize = rawBytes.length;
  if (currentFeed.raw && (currentFeed.raw.sha256 !== rawSha || currentFeed.raw.size !== rawSize)) {
    throw new Error(`${platform}: raw target digest mismatch against release.json`);
  }

  const workDir = mkdtempSync(join(tmpdir(), `comma-deltas-${platform}-`));
  const deltas = [];
  const deltasMade = [];
  let rawPathForFeed = rawTarget.path;
  try {
    if (!rawPathForFeed) {
      rawPathForFeed = join(workDir, "target.raw");
      writeFileSync(rawPathForFeed, rawBytes);
    }
    // Compile native delta-fast once before fanning out across workers.
    ensureNativeDelta();
    // Fetch all historical base archives concurrently first.
    const fetched = await Promise.all(
      bases.map(async (fromCode) => {
        const baseName = baseArchiveName(platform, currentFeed.file, currentCode, fromCode);
        const basePath = await fetchBaseArchive(baseName, workDir, opts);
        return { fromCode, basePath };
      }),
    );
    const ready = fetched.filter((x) => x.basePath !== null);
    const concurrency = Math.max(1, Math.min(ready.length, opts.concurrency ?? availableParallelism()));
    const built = await mapPool(ready, concurrency, async ({ fromCode, basePath }) => {
      try {
        const t0 = Date.now();
        const { files, ranges, old } = extractInstalled(platform, basePath);
        const deltaBuf = await makeTreeDeltaAsync(files, ranges, old, rawTarget.buf, rawTarget.path ?? rawPathForFeed);
        const ratio = deltaBuf.length / currentFeed.size;
        const outName = deltaFileName(currentFeed.file, currentCode, fromCode);
        if (ratio >= maxRatio) {
          console.log(
            `${platform}: delta ${fromCode}->${currentCode} omitted (${mb(deltaBuf.length)} = ${(ratio * 100).toFixed(1)}% of ${mb(currentFeed.size)} full)`,
          );
          return null;
        }
        const outPath = join(distDir, outName);
        writeFileSync(outPath, deltaBuf);
        console.log(
          `${platform}: delta ${fromCode}->${currentCode} ${outName} ${mb(deltaBuf.length)} (${(ratio * 100).toFixed(1)}% of ${mb(currentFeed.size)} full, ${((Date.now() - t0) / 1000).toFixed(1)}s)`,
        );
        return {
          delta: { from: fromCode, file: outPath },
          meta: { from: fromCode, file: outName, size: deltaBuf.length, ratio },
        };
      } catch (e) {
        warn(`${platform}: failed to build delta ${fromCode}->${currentCode}: ${e instanceof Error ? e.message : String(e)}`);
        return null;
      }
    });
    for (const item of built) {
      if (!item) continue;
      deltas.push(item.delta);
      deltasMade.push(item.meta);
    }

    const updated = await makeFeed({
      file: join(distDir, currentFeed.file),
      version: currentFeed.version,
      versionCode: currentCode,
      raw: rawPathForFeed,
      deltas,
    });
    writeFileSync(feedPath, feedText(updated));
    return { feed: updated, deltasMade };
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
}

export function parseArgs(argv) {
  const out = { maxBases: 5, maxRatio: 0.85 };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const value = argv[i + 1];
    if (value === undefined) throw new Error(`${flag} needs a value`);
    if (flag === "--platform") out.platform = value;
    else if (flag === "--dist") out.distDir = value;
    else if (flag === "--published-feed") out.publishedFeedPath = value;
    else if (flag === "--bases") out.maxBases = Number(value);
    else if (flag === "--max-ratio") out.maxRatio = Number(value);
    else if (flag === "--r2-prefix") out.r2Prefix = value;
    else if (flag === "--r2-endpoint") out.r2Endpoint = value;
    else if (flag === "--cdn-prefix") out.cdnPrefix = value;
    else if (flag === "--local-bases") out.localBases = value;
    else throw new Error(`unknown argument ${flag}`);
    i += 1;
  }
  if (!out.platform || !out.distDir) throw new Error("--platform and --dist are required");
  return out;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try {
    await buildPlatformDeltas(parseArgs(process.argv.slice(2)));
  } catch (e) {
    console.error(`make-release-deltas: ${e instanceof Error ? e.message : String(e)}`);
    process.exit(1);
  }
}
