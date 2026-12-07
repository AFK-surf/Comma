#!/usr/bin/env node
// Zero-dependency parallel R2 release publisher for Comma Pion desktop builds (Node 22+ built-ins only).
// Replaces serial `aws s3` CLI subprocesses with AWS SigV4 HTTP keep-alive requests, parallel CDN/R2 base fetches,
// parallel native `delta-fast` delta generation, and parallel R2 uploads (`release.json` strictly last).
//
// Why zero-dependency SigV4 instead of `@aws-sdk/client-s3`:
// `clients/pion/packages/comma_desktop/scripts` runs standalone under Node without `pnpm install` or `node_modules`
// (same convention as `gen-update-feed.mjs` and `delta.mjs`), so release jobs stay fast and self-contained.
// Correctness is locked against AWS's official SigV4 known-answer test vectors in `publish-r2.test.mjs`.
//
// Usage:
//   node publish-r2.mjs --platform <mac-arm64|win-x64|linux-x64> --dist <dir> \
//     --prefix comma/pion/staging --version-code <n> [--feed-base https://...] [--bases 5]
//   node publish-r2.mjs --platform <plat> --prefix comma/pion/staging --upload-only <file1> [file2 ...]
//
// Environment:
//   CLOUDFLARE_R2_ACCOUNT_ID (or --endpoint), CLOUDFLARE_R2_BUCKET (or --bucket),
//   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY
import { createHash, createHmac } from "node:crypto";
import { mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { pathToFileURL } from "node:url";

import { buildPlatformDeltas } from "./make-release-deltas.mjs";

const EMPTY_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

const sha256Hex = (data) => createHash("sha256").update(data).digest("hex");
const hmac = (key, data) => createHmac("sha256", key).update(data).digest();

function warn(msg) {
  if (process.env.GITHUB_ACTIONS === "true") console.log(`::warning::${msg}`);
  else console.error(`warning: ${msg}`);
}

function encodeRfc3986(str) {
  return encodeURIComponent(str).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
}

function canonicalUri(pathname) {
  return pathname
    .split("/")
    .map((seg) => {
      let decoded = seg;
      try {
        decoded = decodeURIComponent(seg);
      } catch {
        /* preserve literal percent if not valid pct-encoding */
      }
      return encodeRfc3986(decoded);
    })
    .join("/");
}

function contentTypeFor(fileName) {
  if (fileName.endsWith(".json")) return "application/json";
  if (fileName.endsWith(".zip")) return "application/zip";
  if (fileName.endsWith(".tar.gz") || fileName.endsWith(".tgz")) return "application/gzip";
  if (fileName.endsWith(".dmg")) return "application/x-apple-diskimage";
  if (fileName.endsWith(".exe")) return "application/vnd.microsoft.portable-executable";
  return "application/octet-stream";
}

/** Signs an S3/R2 request with AWS Signature Version 4 (path-style URL, region `auto`). */
export function signS3Request({
  method,
  url,
  accessKeyId,
  secretAccessKey,
  region = "auto",
  service = "s3",
  body = null,
  headers = {},
  now = new Date(),
}) {
  const u = new URL(url);
  const amzDate = now.toISOString().replace(/[:-]|\.\d{3}/g, "");
  const dateStamp = amzDate.slice(0, 8);
  const payloadHash = body && body.length > 0 ? sha256Hex(body) : EMPTY_SHA256;

  const lower = new Map();
  lower.set("host", u.host);
  lower.set("x-amz-content-sha256", payloadHash);
  lower.set("x-amz-date", amzDate);
  for (const [k, v] of Object.entries(headers)) {
    if (v !== undefined && v !== null) lower.set(k.toLowerCase(), String(v).trim());
  }

  const sortedKeys = [...lower.keys()].sort();
  const canonicalHeaders = sortedKeys.map((k) => `${k}:${lower.get(k)}\n`).join("");
  const signedHeaders = sortedKeys.join(";");
  const canonicalQuery = [...u.searchParams.entries()]
    .sort(([a, av], [b, bv]) => (a < b ? -1 : a > b ? 1 : av < bv ? -1 : av > bv ? 1 : 0))
    .map(([k, v]) => `${encodeRfc3986(k)}=${encodeRfc3986(v)}`)
    .join("&");

  const canonicalRequest = [
    method.toUpperCase(),
    canonicalUri(u.pathname),
    canonicalQuery,
    canonicalHeaders,
    signedHeaders,
    payloadHash,
  ].join("\n");

  const credentialScope = `${dateStamp}/${region}/${service}/aws4_request`;
  const stringToSign = ["AWS4-HMAC-SHA256", amzDate, credentialScope, sha256Hex(canonicalRequest)].join("\n");

  const kDate = hmac(`AWS4${secretAccessKey}`, dateStamp);
  const kRegion = hmac(kDate, region);
  const kService = hmac(kRegion, service);
  const kSigning = hmac(kService, "aws4_request");
  const signature = createHmac("sha256", kSigning).update(stringToSign).digest("hex");

  const outHeaders = Object.fromEntries(lower.entries());
  delete outHeaders.host;
  outHeaders.authorization = `AWS4-HMAC-SHA256 Credential=${accessKeyId}/${credentialScope}, SignedHeaders=${signedHeaders}, Signature=${signature}`;
  return outHeaders;
}

export async function s3Fetch({
  method,
  endpoint,
  bucket,
  key,
  accessKeyId,
  secretAccessKey,
  region = "auto",
  body = null,
  headers = {},
  retries = 3,
  timeoutMs = method.toUpperCase() === "PUT" ? 90_000 : 30_000,
}) {
  const cleanEndpoint = endpoint.replace(/\/+$/, "");
  const cleanKey = key
    .replace(/^\/+/, "")
    .split("/")
    .map((s) => encodeRfc3986(s))
    .join("/");
  const url = `${cleanEndpoint}/${encodeRfc3986(bucket)}/${cleanKey}`;
  let lastErr;
  for (let attempt = 1; attempt <= retries; attempt += 1) {
    try {
      const signed = signS3Request({ method, url, accessKeyId, secretAccessKey, region, body, headers });
      const res = await fetch(url, {
        method,
        headers: signed,
        body: body ?? undefined,
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (res.status < 500 || attempt === retries) return res;
      await res.arrayBuffer().catch(() => {});
      lastErr = new Error(`HTTP ${res.status} on ${method} ${cleanKey}`);
    } catch (e) {
      lastErr = e;
      if (attempt === retries) throw e;
    }
    await new Promise((r) => setTimeout(r, 250 * attempt));
  }
  throw lastErr;
}

export async function uploadAssets(opts) {
  const { endpoint, bucket, prefix, platform, accessKeyId, secretAccessKey, files } = opts;
  const keyBase = `${prefix.replace(/^\/+|\/+$/g, "")}/${platform}`;
  const t0 = Date.now();
  await Promise.all(
    files.map(async (filePath) => {
      const name = basename(filePath);
      const data = readFileSync(filePath);
      const isFeed = name === "release.json";
      const headers = {
        "content-type": contentTypeFor(name),
        ...(isFeed ? { "cache-control": "no-cache, max-age=0" } : {}),
      };
      const res = await s3Fetch({
        method: "PUT",
        endpoint,
        bucket,
        key: `${keyBase}/${name}`,
        accessKeyId,
        secretAccessKey,
        body: data,
        headers,
      });
      if (!res.ok) {
        const text = await res.text().catch(() => "");
        throw new Error(`PUT ${keyBase}/${name} failed: HTTP ${res.status} ${text.slice(0, 200)}`);
      }
      console.log(`${platform}: uploaded ${name} (${(data.length / 1e6).toFixed(2)} MB)`);
    }),
  );
  console.log(`${platform}: uploaded ${files.length} file(s) in ${((Date.now() - t0) / 1000).toFixed(2)}s`);
}

export async function publishPlatformRelease(opts) {
  const {
    endpoint,
    bucket,
    prefix,
    platform,
    distDir,
    versionCode,
    accessKeyId,
    secretAccessKey,
    feedBase = "",
    maxBases = 5,
    maxRatio = 0.85,
  } = opts;
  const tAll = Date.now();
  const keyBase = `${prefix.replace(/^\/+|\/+$/g, "")}/${platform}`;
  const feedKey = `${keyBase}/release.json`;

  // 1. Check currently published feed on R2 (404 = first release; any other error aborts).
  const getRes = await s3Fetch({
    method: "GET",
    endpoint,
    bucket,
    key: feedKey,
    accessKeyId,
    secretAccessKey,
  });
  let published = 0;
  let publishedFeedText = null;
  if (getRes.status === 200) {
    publishedFeedText = await getRes.text();
    const parsed = JSON.parse(publishedFeedText);
    if (!Number.isSafeInteger(parsed.versionCode)) {
      throw new Error(`${platform}: published release.json has invalid versionCode`);
    }
    published = parsed.versionCode;
  } else if (getRes.status === 404) {
    published = 0;
  } else {
    const errBody = await getRes.text().catch(() => "");
    throw new Error(`${platform}: published feed could not be read (HTTP ${getRes.status} ${errBody.slice(0, 200)}); nothing is published`);
  }

  if (published >= versionCode) {
    warn(`${platform}: the feed already offers build ${published}; build ${versionCode} is not published`);
    return { skipped: true, published };
  }

  // 2. Build deltas against up to `maxBases` historical builds in parallel (CDN first, R2 SigV4 fallback).
  const tmp = mkdtempSync(join(tmpdir(), `comma-publish-${platform}-`));
  try {
    if (published > 0 && publishedFeedText !== null) {
      const pubFeedPath = join(tmp, "published-release.json");
      writeFileSync(pubFeedPath, publishedFeedText);
      const cdnBase = feedBase ? `${feedBase.replace(/\/+$/, "")}/${keyBase}` : "";
      await buildPlatformDeltas({
        platform,
        distDir,
        publishedFeedPath: pubFeedPath,
        maxBases,
        maxRatio,
        fetchBase: async (name, dst) => {
          if (cdnBase) {
            try {
              const r = await fetch(`${cdnBase}/${encodeURIComponent(name)}`, {
                signal: AbortSignal.timeout(30_000),
              });
              if (r.ok) {
                writeFileSync(dst, Buffer.from(await r.arrayBuffer()));
                return true;
              }
              await r.arrayBuffer().catch(() => {});
            } catch {
              /* fall back to signed R2 GET */
            }
          }
          const r2 = await s3Fetch({
            method: "GET",
            endpoint,
            bucket,
            key: `${keyBase}/${name}`,
            accessKeyId,
            secretAccessKey,
          });
          if (r2.status === 404) {
            warn(`${platform}: base archive ${name} unavailable (HTTP 404); skipping delta`);
            return false;
          }
          if (!r2.ok) {
            warn(`${platform}: base archive ${name} unavailable (HTTP ${r2.status}); skipping delta`);
            return false;
          }
          writeFileSync(dst, Buffer.from(await r2.arrayBuffer()));
          return true;
        },
      });
    }

    // 3. Upload all release binaries & deltas in parallel (skipping *.raw.exe and release.json).
    const entries = readdirSync(distDir)
      .filter((name) => name !== "release.json" && !name.endsWith(".raw.exe"))
      .map((name) => join(distDir, name))
      .filter((p) => statSync(p).isFile());
    await uploadAssets({ endpoint, bucket, prefix, platform, accessKeyId, secretAccessKey, files: entries });

    // 4. Upload release.json strictly last so clients never see a feed referencing unuploaded files.
    const feedPath = join(distDir, "release.json");
    await uploadAssets({ endpoint, bucket, prefix, platform, accessKeyId, secretAccessKey, files: [feedPath] });
    const publicUrl = feedBase ? `${feedBase.replace(/\/+$/, "")}/${feedKey}` : `s3://${bucket}/${feedKey}`;
    console.log(`${platform}: build ${versionCode} published at ${publicUrl} (${((Date.now() - tAll) / 1000).toFixed(2)}s total)`);
    return { skipped: false, published, filesUploaded: entries.length + 1 };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

export function parseArgs(argv) {
  const out = { maxBases: 5, maxRatio: 0.85, uploadOnly: [] };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    if (flag === "--upload-only") {
      while (i + 1 < argv.length && !argv[i + 1].startsWith("--")) {
        out.uploadOnly.push(argv[++i]);
      }
      continue;
    }
    const value = argv[i + 1];
    if (value === undefined) throw new Error(`${flag} needs a value`);
    if (flag === "--platform") out.platform = value;
    else if (flag === "--dist") out.distDir = value;
    else if (flag === "--prefix") out.prefix = value;
    else if (flag === "--version-code") out.versionCode = Number(value);
    else if (flag === "--feed-base") out.feedBase = value;
    else if (flag === "--bases") out.maxBases = Number(value);
    else if (flag === "--max-ratio") out.maxRatio = Number(value);
    else if (flag === "--endpoint") out.endpoint = value;
    else if (flag === "--bucket") out.bucket = value;
    else throw new Error(`unknown argument ${flag}`);
    i += 1;
  }
  out.endpoint = out.endpoint || (process.env.CLOUDFLARE_R2_ACCOUNT_ID ? `https://${process.env.CLOUDFLARE_R2_ACCOUNT_ID}.r2.cloudflarestorage.com` : "");
  out.bucket = out.bucket || process.env.CLOUDFLARE_R2_BUCKET || "";
  out.accessKeyId = process.env.AWS_ACCESS_KEY_ID || "";
  out.secretAccessKey = process.env.AWS_SECRET_ACCESS_KEY || "";
  if (!out.platform || !out.prefix) throw new Error("--platform and --prefix are required");
  if (!out.endpoint || !out.bucket || !out.accessKeyId || !out.secretAccessKey) {
    throw new Error("R2 endpoint/bucket/credentials must be set");
  }
  if (out.uploadOnly.length === 0 && (!out.distDir || !Number.isSafeInteger(out.versionCode))) {
    throw new Error("--dist and --version-code are required unless --upload-only is given");
  }
  return out;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try {
    const args = parseArgs(process.argv.slice(2));
    if (args.uploadOnly.length > 0) {
      await uploadAssets({ ...args, files: args.uploadOnly });
    } else {
      await publishPlatformRelease(args);
    }
  } catch (e) {
    console.error(`publish-r2: ${e instanceof Error ? e.message : String(e)}`);
    process.exit(1);
  }
}
