#!/usr/bin/env node
// Unified fail-closed anonymous downloader for prebuilt Skydive release artifacts
// published on monoid.garden (shared by Comma Pion, Comma Electron, and CI).

import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { gunzipSync, inflateRawSync } from "node:zlib";

export const SKYDIVE_RELEASE_TAG = "v0.2.3";
export const SKYDIVE_RELEASE_BASE_URL = `https://monoid.garden/s3/afk-ai/skydive-releases/${SKYDIVE_RELEASE_TAG}`;

const MAX_ARCHIVE_BYTES = 128 * 1024 * 1024;
const MAX_EXTRACTED_BYTES = 256 * 1024 * 1024;

export const SKYDIVE_RELEASE_ARCHIVES = Object.freeze({
  "darwin/arm64": Object.freeze({
    archive: "skydive-v0.2.3-darwin-arm64.tar.gz",
    sha256: "f63b7e24c16cbcffebe82039fbfd8baa615c17cc2ef2aee8d75500d6d2533af1",
    host: "SkydiveHost",
    notices: "THIRD_PARTY_NOTICES",
    format: "tar.gz",
  }),
  "win32/x64": Object.freeze({
    archive: "skydive-v0.2.3-windows-x64.zip",
    sha256: "1eb5e238ce61b1d0be09338f8abc7c795818a9d82832ce0271cc2defd395c1eb",
    host: "SkydiveHost.exe",
    notices: "THIRD_PARTY_NOTICES",
    format: "zip",
  }),
  "linux/x64": Object.freeze({
    archive: "skydive-v0.2.3-linux-x64.tar.gz",
    sha256: "b9a772312157f93efca541f567b59136f8081c450330fd72765f3cbcc10e1969",
    host: "SkydiveHost",
    notices: "THIRD_PARTY_NOTICES",
    format: "tar.gz",
  }),
});

export function skydiveReleaseArchive(platform, arch) {
  const key = `${platform}/${arch}`;
  const entry = SKYDIVE_RELEASE_ARCHIVES[key];
  if (!entry) {
    throw new Error(`No Skydive ${SKYDIVE_RELEASE_TAG} release archive for ${key}.`);
  }
  return entry;
}

export function sha256Buffer(buf) {
  return createHash("sha256").update(buf).digest("hex");
}

export function sha256File(filePath) {
  return sha256Buffer(readFileSync(filePath));
}

export function resolveSkydiveBaseUrl(env = process.env) {
  const override = env.SKYDIVE_RELEASE_BASE_URL?.trim();
  return (override || SKYDIVE_RELEASE_BASE_URL).replace(/\/+$/u, "");
}

export function validateArchiveEntryPath(rawName) {
  if (typeof rawName !== "string" || rawName.length === 0) {
    throw new Error("Unsafe Skydive archive entry: empty path.");
  }
  if (rawName.includes("\0") || rawName.includes("\\") || rawName.includes(":")) {
    throw new Error(`Unsafe Skydive archive entry: ${rawName}`);
  }
  if (rawName.startsWith("/")) {
    throw new Error(`Unsafe Skydive archive entry (absolute): ${rawName}`);
  }
  const normalized = rawName.replace(/\/+$/u, "");
  if (normalized.length === 0) return "";
  const parts = normalized.split("/");
  for (const part of parts) {
    if (
      !part ||
      part === "." ||
      part === ".." ||
      part.endsWith(" ") ||
      part.endsWith(".")
    ) {
      throw new Error(`Unsafe Skydive archive entry: ${rawName}`);
    }
  }
  return parts.join("/");
}

function parseOctal(buf, start, len) {
  let end = start;
  while (end < start + len && buf[end] !== 0) end++;
  const raw = buf.subarray(start, end).toString("ascii").trim();
  if (!raw) return 0;
  if (!/^[0-7]+$/u.test(raw)) {
    throw new Error(`Invalid tar octal field: ${raw}`);
  }
  return parseInt(raw, 8);
}

function readCString(buf, start, len) {
  const slice = buf.subarray(start, start + len);
  const zero = slice.indexOf(0);
  return (zero >= 0 ? slice.subarray(0, zero) : slice).toString("utf8");
}

function parsePaxRecords(data) {
  const out = {};
  let offset = 0;
  const text = data.toString("utf8");
  while (offset < text.length) {
    const space = text.indexOf(" ", offset);
    if (space < 0) break;
    const len = parseInt(text.slice(offset, space), 10);
    if (!Number.isFinite(len) || len <= 0) break;
    const end = offset + len;
    const record = text.slice(space + 1, end).replace(/\n$/u, "");
    const eq = record.indexOf("=");
    if (eq > 0) {
      out[record.slice(0, eq)] = record.slice(eq + 1);
    }
    offset = end;
  }
  return out;
}

function extractTarGzEntries(archiveBytes) {
  const tar = gunzipSync(archiveBytes, { maxOutputLength: MAX_EXTRACTED_BYTES });
  const files = new Map();
  let offset = 0;
  let totalBytes = 0;
  let pendingLongName = "";
  let paxPath = "";

  while (offset + 512 <= tar.length) {
    const header = tar.subarray(offset, offset + 512);
    offset += 512;
    let allZero = true;
    for (let i = 0; i < 512; i++) {
      if (header[i] !== 0) {
        allZero = false;
        break;
      }
    }
    if (allZero) break;

    const typeflag = String.fromCharCode(header[156]);
    const size = parseOctal(header, 124, 12);
    if (size < 0 || offset + size > tar.length) {
      throw new Error("Truncated tar entry in Skydive archive.");
    }
    totalBytes += size;
    if (totalBytes > MAX_EXTRACTED_BYTES) {
      throw new Error("Skydive archive exceeds extracted size limit.");
    }
    const payload = tar.subarray(offset, offset + size);
    offset += Math.ceil(size / 512) * 512;

    if (typeflag === "L") {
      let end = payload.length;
      while (end > 0 && payload[end - 1] === 0) end--;
      pendingLongName = payload.subarray(0, end).toString("utf8");
      continue;
    }
    if (typeflag === "x") {
      const pax = parsePaxRecords(payload);
      if (typeof pax.path === "string") paxPath = pax.path;
      continue;
    }
    if (typeflag === "g") {
      continue;
    }

    const prefix = readCString(header, 345, 155);
    const nameField = readCString(header, 0, 100);
    const rawName =
      paxPath || pendingLongName || (prefix ? `${prefix}/${nameField}` : nameField);
    paxPath = "";
    pendingLongName = "";

    const safePath = validateArchiveEntryPath(rawName);
    if (typeflag === "5") continue;
    if (typeflag !== "0" && typeflag !== "\0") {
      throw new Error(`Unsafe Skydive tar entry type '${typeflag}' for ${rawName}`);
    }
    if (!safePath) continue;
    const base = safePath.split("/").pop();
    files.set(safePath, { base, bytes: Buffer.from(payload) });
  }
  return files;
}

function extractZipEntries(archiveBytes) {
  const minEocd = 22;
  const maxSearch = Math.min(archiveBytes.length, 65535 + minEocd);
  let eocdOffset = -1;
  for (
    let i = archiveBytes.length - minEocd;
    i >= archiveBytes.length - maxSearch;
    i--
  ) {
    if (archiveBytes.readUInt32LE(i) === 0x06054b50) {
      eocdOffset = i;
      break;
    }
  }
  if (eocdOffset < 0) {
    throw new Error("Invalid Skydive zip archive: missing EOCD.");
  }
  const totalEntries = archiveBytes.readUInt16LE(eocdOffset + 10);
  const cdSize = archiveBytes.readUInt32LE(eocdOffset + 12);
  const cdOffset = archiveBytes.readUInt32LE(eocdOffset + 16);
  if (cdOffset + cdSize > archiveBytes.length) {
    throw new Error("Invalid Skydive zip archive: central directory out of bounds.");
  }

  const files = new Map();
  let offset = cdOffset;
  let totalBytes = 0;

  for (let i = 0; i < totalEntries; i++) {
    if (
      offset + 46 > archiveBytes.length ||
      archiveBytes.readUInt32LE(offset) !== 0x02014b50
    ) {
      throw new Error("Invalid Skydive zip archive: corrupt central directory header.");
    }
    const method = archiveBytes.readUInt16LE(offset + 10);
    const compressedSize = archiveBytes.readUInt32LE(offset + 20);
    const uncompressedSize = archiveBytes.readUInt32LE(offset + 24);
    const nameLen = archiveBytes.readUInt16LE(offset + 28);
    const extraLen = archiveBytes.readUInt16LE(offset + 30);
    const commentLen = archiveBytes.readUInt16LE(offset + 32);
    const externalAttr = archiveBytes.readUInt32LE(offset + 38);
    const localHeaderOffset = archiveBytes.readUInt32LE(offset + 42);
    const rawName = archiveBytes
      .subarray(offset + 46, offset + 46 + nameLen)
      .toString("utf8");
    offset += 46 + nameLen + extraLen + commentLen;

    const unixMode = (externalAttr >>> 16) & 0o170000;
    if (unixMode === 0o120000) {
      throw new Error(`Unsafe Skydive zip symlink entry: ${rawName}`);
    }
    const safePath = validateArchiveEntryPath(rawName);
    if (rawName.endsWith("/") || !safePath) continue;

    if (
      localHeaderOffset + 30 > archiveBytes.length ||
      archiveBytes.readUInt32LE(localHeaderOffset) !== 0x04034b50
    ) {
      throw new Error(`Invalid Skydive zip local header for ${rawName}`);
    }
    const localNameLen = archiveBytes.readUInt16LE(localHeaderOffset + 26);
    const localExtraLen = archiveBytes.readUInt16LE(localHeaderOffset + 28);
    const dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen;
    if (dataStart + compressedSize > archiveBytes.length) {
      throw new Error(`Truncated Skydive zip entry: ${rawName}`);
    }
    const compData = archiveBytes.subarray(dataStart, dataStart + compressedSize);
    let bytes;
    if (method === 0) {
      bytes = Buffer.from(compData);
    } else if (method === 8) {
      bytes = inflateRawSync(compData, { maxOutputLength: MAX_EXTRACTED_BYTES });
    } else {
      throw new Error(
        `Unsupported Skydive zip compression method ${method} for ${rawName}`
      );
    }
    if (bytes.length !== uncompressedSize) {
      throw new Error(`Skydive zip entry size mismatch for ${rawName}`);
    }
    totalBytes += bytes.length;
    if (totalBytes > MAX_EXTRACTED_BYTES) {
      throw new Error("Skydive archive exceeds extracted size limit.");
    }
    const base = safePath.split("/").pop();
    files.set(safePath, { base, bytes });
  }
  return files;
}

function atomicWriteFile(dst, bytes, mode = 0o755) {
  mkdirSync(dirname(dst), { recursive: true });
  const staged = `${dst}.${process.pid}.tmp`;
  try {
    writeFileSync(staged, bytes);
    chmodSync(staged, mode);
    renameSync(staged, dst);
  } finally {
    rmSync(staged, { force: true });
  }
}

function atomicCopyFile(src, dst, mode = 0o755) {
  if (!existsSync(src) || !statSync(src).isFile()) {
    throw new Error(`Skydive override file not found: ${src}`);
  }
  mkdirSync(dirname(dst), { recursive: true });
  const staged = `${dst}.${process.pid}.tmp`;
  try {
    copyFileSync(src, staged);
    chmodSync(staged, mode);
    renameSync(staged, dst);
  } finally {
    rmSync(staged, { force: true });
  }
}

export function extractVerifiedSkydiveArchive(archivePath, spec, outDir) {
  if (!existsSync(archivePath) || !statSync(archivePath).isFile()) {
    throw new Error(`Skydive archive not found: ${archivePath}`);
  }
  const archiveBytes = readFileSync(archivePath);
  if (archiveBytes.length > MAX_ARCHIVE_BYTES) {
    throw new Error(`${spec.archive} exceeds maximum archive size.`);
  }
  const actualSha = sha256Buffer(archiveBytes);
  if (actualSha !== spec.sha256) {
    rmSync(archivePath, { force: true });
    throw new Error(
      `${spec.archive} SHA-256 mismatch (expected ${spec.sha256}, got ${actualSha}).`
    );
  }
  const entries =
    spec.format === "zip"
      ? extractZipEntries(archiveBytes)
      : extractTarGzEntries(archiveBytes);
  const findByBase = (target, required = true) => {
    const matches = [];
    for (const [entryPath, entry] of entries) {
      if (entry.base === target) matches.push({ entryPath, bytes: entry.bytes });
    }
    if (matches.length === 0) {
      if (!required) return null;
      throw new Error(`${spec.archive} is missing required file ${target}.`);
    }
    if (matches.length > 1) {
      throw new Error(
        `${spec.archive} contains multiple copies of ${target}: ${matches.map((m) => m.entryPath).join(", ")}`
      );
    }
    return matches[0].bytes;
  };
  const hostBytes = findByBase(spec.host, true);
  if (hostBytes.length === 0) {
    throw new Error(`${spec.archive} contains an empty Skydive binary.`);
  }
  const hostPath = join(outDir, spec.host);
  atomicWriteFile(hostPath, hostBytes, 0o755);
  let noticesPath;
  if (spec.notices) {
    const noticesBytes = findByBase(spec.notices, false);
    if (noticesBytes && noticesBytes.length > 0) {
      noticesPath = join(outDir, spec.notices);
      atomicWriteFile(noticesPath, noticesBytes, 0o644);
    }
  }
  return noticesPath ? { hostPath, noticesPath } : { hostPath };
}

export async function downloadSkydiveAsset(
  archiveName,
  { fetch: request = fetch, baseUrl = SKYDIVE_RELEASE_BASE_URL } = {}
) {
  const trimmedBase = baseUrl.replace(/\/+$/u, "");
  const url = `${trimmedBase}/${encodeURIComponent(archiveName)}`;
  const response = await request(url, { redirect: "follow" });
  if (!response.ok) {
    throw new Error(
      `Fetching Skydive ${SKYDIVE_RELEASE_TAG} ${archiveName} from ${url} failed: HTTP ${response.status}.`
    );
  }
  return Buffer.from(await response.arrayBuffer());
}

const clientsDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");

export async function fetchSkydiveRelease({
  platform = process.platform,
  arch = process.arch,
  outDir,
  cacheDir,
  hostOverride,
  env = process.env,
  fetch: request = fetch,
  allowNetwork = true,
  releaseSpec,
} = {}) {
  if (!outDir) {
    throw new Error("outDir is required.");
  }
  const spec = releaseSpec ?? skydiveReleaseArchive(platform, arch);
  const hostSrc = (hostOverride ?? env.COMMA_SKYDIVE_HOST ?? "").trim();
  const hostOut = join(outDir, spec.host);

  if (hostSrc) {
    atomicCopyFile(hostSrc, hostOut, 0o755);
    let noticesPath;
    if (spec.notices) {
      const siblingNotices = join(dirname(hostSrc), spec.notices);
      if (existsSync(siblingNotices)) {
        const noticesStat = statSync(siblingNotices);
        if (noticesStat.isFile() && noticesStat.size > 0) {
          noticesPath = join(outDir, spec.notices);
          atomicCopyFile(siblingNotices, noticesPath, 0o644);
        }
      }
    }
    return {
      tag: SKYDIVE_RELEASE_TAG,
      archive: spec.archive,
      hostPath: hostOut,
      ...(noticesPath ? { noticesPath } : {}),
      source: "override",
    };
  }

  const effectiveCache =
    cacheDir ||
    (env.COMMA_TOOL_CACHE?.trim()
      ? join(env.COMMA_TOOL_CACHE.trim(), "skydive")
      : join(clientsDir, ".native-cache", "skydive"));
  mkdirSync(effectiveCache, { recursive: true });
  const cachedArchive = join(effectiveCache, spec.archive);

  let source = "cache";
  if (!existsSync(cachedArchive)) {
    if (!allowNetwork) {
      throw new Error(
        `Skydive archive ${spec.archive} not cached at ${cachedArchive} and network fetch is disabled.`
      );
    }
    const baseUrl = resolveSkydiveBaseUrl(env);
    const bytes = await downloadSkydiveAsset(spec.archive, {
      fetch: request,
      baseUrl,
    });
    const actualSha = sha256Buffer(bytes);
    if (actualSha !== spec.sha256) {
      throw new Error(
        `${spec.archive} SHA-256 mismatch (expected ${spec.sha256}, got ${actualSha}).`
      );
    }
    const staged = `${cachedArchive}.${process.pid}.tmp`;
    try {
      writeFileSync(staged, bytes);
      renameSync(staged, cachedArchive);
    } finally {
      rmSync(staged, { force: true });
    }
    source = "download";
  }

  const extracted = extractVerifiedSkydiveArchive(cachedArchive, spec, outDir);
  return {
    tag: SKYDIVE_RELEASE_TAG,
    archive: spec.archive,
    hostPath: extracted.hostPath,
    ...(extracted.noticesPath ? { noticesPath: extracted.noticesPath } : {}),
    source,
  };
}

function parseArgs(argv) {
  const opts = {
    platform: process.platform,
    arch: process.arch,
    outDir: "",
    cacheDir: "",
    hostOverride: undefined,
    json: false,
    allowNetwork: process.env.COMMA_SKYDIVE_FETCH !== "0",
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const next = () => {
      const value = argv[++i];
      if (value === undefined) throw new Error(`${arg} requires a value.`);
      return value;
    };
    switch (arg) {
      case "--platform":
        opts.platform = next();
        break;
      case "--arch":
        opts.arch = next();
        break;
      case "--out-dir":
        opts.outDir = next();
        break;
      case "--cache-dir":
        opts.cacheDir = next();
        break;
      case "--host":
        opts.hostOverride = next();
        break;
      case "--offline":
        opts.allowNetwork = false;
        break;
      case "--json":
        opts.json = true;
        break;
      default:
        throw new Error(`Unknown option: ${arg}`);
    }
  }
  return opts;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const opts = parseArgs(process.argv.slice(2));
  fetchSkydiveRelease(opts)
    .then((result) => {
      if (opts.json) {
        process.stdout.write(`${JSON.stringify(result)}\n`);
      } else {
        const suffix = result.noticesPath ? `, ${result.noticesPath}` : "";
        console.log(
          `Skydive ${result.tag} ready (${result.source}): ${result.hostPath}${suffix}`
        );
      }
    })
    .catch((err) => {
      console.error(
        `fetch-skydive-release: ${err instanceof Error ? err.message : String(err)}`
      );
      process.exitCode = 1;
    });
}
