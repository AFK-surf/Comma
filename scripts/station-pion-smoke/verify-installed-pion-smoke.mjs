#!/usr/bin/env node
/**
 * Strict installed-package pure-Pion Station smoke verifier.
 *
 * Verifies Windows Staging packages (feed or local archive) through the
 * bundled `comma-station.exe` launcher across Phase A (pure startup/idle),
 * Phase B (57-method black-box conformance), and Phase C (CLI + QuickJS).
 * Windows uses a deterministic Win32 Job Object + IOCP monitor
 * (`win-job-monitor.py`); non-Windows uses a lightweight POSIX `ps` fallback.
 * Read-only: never writes to remote feeds, R2, or release state.
 */
import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:http";
import { createHash, createPublicKey, verify } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";
import {
  createWriteStream,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, resolve } from "node:path";
import { performance } from "node:perf_hooks";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
export const DEFAULT_REPO_ROOT = resolve(HERE, "../..");
export const DEFAULT_STAGING_FEED_URL =
  "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/releases.staging.json";
const USER_AGENT = "comma-station-installed-smoke/2.0";
const HEX40 = /^[0-9a-f]{40}$/;
const HEX_COMMIT_PREFIX = /^[0-9a-fA-F]{7,40}$/;
const HEX64 = /^[0-9a-fA-F]{64}$/;
const PION_VERSION_BANNER_RE = /^comma-station-pion\s+\S+\s+roles:\S+\s+commands:\S*\brun\b/;
export const VALID_SMOKE_MODES = Object.freeze(["strict", "default", "pure"]);
export const LEGACY_NODE_ARTIFACT_PATHS_WIN32 = Object.freeze([
  "node/node.exe",
  "station/mesh.node",
  "station/main.js",
  "station/read/worker.js",
  "station/package.json",
]);
export const LEGACY_NODE_ARTIFACT_PATHS_POSIX = Object.freeze([
  "node/bin/node",
  "station/mesh.node",
  "station/main.js",
  "station/read/worker.js",
  "station/package.json",
]);

/**
 * Parses CLI arguments for verify-installed-pion-smoke.mjs.
 */
export function parseCliArgs(argv) {
  const out = {
    feedUrl: DEFAULT_STAGING_FEED_URL,
    packagePath: "",
    expectedSha256: "",
    expectedCommit: "",
    mode: "strict",
    outDir: "",
    repoRoot: DEFAULT_REPO_ROOT,
    minPassed: undefined,
    pollMs: 150,
    phaseATimeoutMs: 30_000,
    phaseAHoldMs: 500,
    keepTmp: false,
  };
  const take = (flag, i) => {
    const val = argv[i + 1];
    if (val === undefined || val.trim() === "" || val.startsWith("--")) {
      throw new Error(`${flag} requires a value`);
    }
    return val;
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--feed-url") {
      out.feedUrl = take(arg, i++);
    } else if (arg.startsWith("--feed-url=")) {
      out.feedUrl = arg.slice("--feed-url=".length);
    } else if (arg === "--package") {
      out.packagePath = take(arg, i++);
    } else if (arg.startsWith("--package=")) {
      out.packagePath = arg.slice("--package=".length);
    } else if (arg === "--expected-sha256") {
      out.expectedSha256 = take(arg, i++);
    } else if (arg.startsWith("--expected-sha256=")) {
      out.expectedSha256 = arg.slice("--expected-sha256=".length);
    } else if (arg === "--expected-commit") {
      const val = take(arg, i++).trim().toLowerCase();
      if (!val) throw new Error("--expected-commit requires a non-empty value");
      out.expectedCommit = val;
    } else if (arg.startsWith("--expected-commit=")) {
      const val = arg.slice("--expected-commit=".length).trim().toLowerCase();
      if (!val) throw new Error("--expected-commit requires a non-empty value");
      out.expectedCommit = val;
    } else if (arg === "--mode") {
      out.mode = take(arg, i++).trim().toLowerCase();
    } else if (arg.startsWith("--mode=")) {
      out.mode = arg.slice("--mode=".length).trim().toLowerCase();
    } else if (arg === "--out-dir") {
      out.outDir = take(arg, i++);
    } else if (arg.startsWith("--out-dir=")) {
      out.outDir = arg.slice("--out-dir=".length);
    } else if (arg === "--repo-root") {
      out.repoRoot = take(arg, i++);
    } else if (arg.startsWith("--repo-root=")) {
      out.repoRoot = arg.slice("--repo-root=".length);
    } else if (arg === "--min-passed") {
      const val = take(arg, i++);
      if (!/^\d+$/.test(val)) throw new Error(`--min-passed must be a non-negative integer (got ${val})`);
      out.minPassed = Number(val);
    } else if (arg.startsWith("--min-passed=")) {
      const val = arg.slice("--min-passed=".length);
      if (!/^\d+$/.test(val)) throw new Error(`--min-passed must be a non-negative integer (got ${val})`);
      out.minPassed = Number(val);
    } else if (arg === "--poll-ms") {
      const val = take(arg, i++);
      if (!/^\d+$/.test(val) || Number(val) < 25) throw new Error(`--poll-ms must be an integer >= 25 (got ${val})`);
      out.pollMs = Number(val);
    } else if (arg.startsWith("--poll-ms=")) {
      const val = arg.slice("--poll-ms=".length);
      if (!/^\d+$/.test(val) || Number(val) < 25) throw new Error(`--poll-ms must be an integer >= 25 (got ${val})`);
      out.pollMs = Number(val);
    } else if (arg === "--keep-tmp") {
      out.keepTmp = true;
    } else if (arg === "--help" || arg === "-h") {
      console.log(
        "Usage: node scripts/station-pion-smoke/verify-installed-pion-smoke.mjs [--feed-url <url>] [--package <archive>] [--expected-sha256 <64hex>] [--expected-commit <sha>] [--mode <strict|default|pure>] [--out-dir <dir>] [--min-passed <N>] [--poll-ms <ms>] [--keep-tmp]",
      );
      process.exit(0);
    } else {
      throw new Error(`unknown argument: ${arg}`);
    }
  }
  if (out.expectedSha256 && !HEX64.test(out.expectedSha256)) {
    throw new Error(`--expected-sha256 must be 64 hex digits (got ${out.expectedSha256})`);
  }
  if (out.expectedCommit && !HEX_COMMIT_PREFIX.test(out.expectedCommit)) {
    throw new Error(`--expected-commit must be 7..40 hex digits (got ${out.expectedCommit})`);
  }
  if (!VALID_SMOKE_MODES.includes(out.mode)) {
    throw new Error(`--mode must be one of ${VALID_SMOKE_MODES.join("|")} (got ${out.mode})`);
  }
  return out;
}

function isSafeFlatFileName(name) {
  return (
    typeof name === "string" &&
    name.length > 0 &&
    name !== "." &&
    name !== ".." &&
    /^[A-Za-z0-9._-]+$/.test(name)
  );
}

function pionBuildRank(version) {
  const m = /^2\.0\.0-pion\.(\d+)$/.exec(String(version ?? "").trim());
  return m ? Number(m[1]) : -1;
}

/**
 * Parses either a Velopack feed (`releases.staging.json`: `{ Assets: [...] }`)
 * or an Invar own feed (`release.json`: `{ version, file, sha256, size }`).
 */
export function parseFeedAsset(feedJson, feedUrl) {
  if (!feedJson || typeof feedJson !== "object" || Array.isArray(feedJson)) {
    throw new Error("feed JSON must be an object");
  }
  if (Array.isArray(feedJson.Assets)) {
    const fullAssets = feedJson.Assets.filter(
      (a) => a && typeof a === "object" && typeof a.Type === "string" && a.Type.toLowerCase() === "full",
    );
    if (fullAssets.length === 0) {
      throw new Error("Velopack feed contains no Full asset");
    }
    const chosen = [...fullAssets].sort((a, b) => pionBuildRank(b.Version) - pionBuildRank(a.Version))[0];
    const version = typeof chosen.Version === "string" ? chosen.Version.trim() : "";
    const fileName = typeof chosen.FileName === "string" ? chosen.FileName.trim() : "";
    const sha256 = typeof chosen.SHA256 === "string" ? chosen.SHA256.trim().toLowerCase() : "";
    const size = Number.isSafeInteger(chosen.Size) && chosen.Size > 0 ? chosen.Size : null;
    if (!version) throw new Error("Velopack Full asset is missing Version");
    if (!isSafeFlatFileName(fileName)) throw new Error(`Velopack Full asset has invalid FileName: ${JSON.stringify(fileName)}`);
    if (!HEX64.test(sha256)) throw new Error(`Velopack Full asset has invalid SHA256: ${JSON.stringify(chosen.SHA256)}`);
    if (!/\.(?:nupkg|zip)$/i.test(fileName)) {
      throw new Error(`Velopack Full asset must be a .nupkg or .zip archive (got ${fileName})`);
    }
    return {
      feed_kind: "velopack",
      package_id: typeof chosen.PackageId === "string" ? chosen.PackageId : "",
      version,
      file_name: fileName,
      sha256,
      size,
      download_url: new URL(fileName, feedUrl).toString(),
    };
  }
  if (typeof feedJson.file === "string" && typeof feedJson.sha256 === "string") {
    const version = typeof feedJson.version === "string" ? feedJson.version.trim() : "";
    const fileName = feedJson.file.trim();
    const sha256 = feedJson.sha256.trim().toLowerCase();
    const size = Number.isSafeInteger(feedJson.size) && feedJson.size > 0 ? feedJson.size : null;
    if (!version) throw new Error("release.json is missing version");
    if (!isSafeFlatFileName(fileName)) throw new Error(`release.json has invalid file: ${JSON.stringify(fileName)}`);
    if (!HEX64.test(sha256)) throw new Error(`release.json has invalid sha256: ${JSON.stringify(feedJson.sha256)}`);
    if (!/\.(?:nupkg|zip)$/i.test(fileName)) {
      throw new Error(
        `release.json points to non-archive ${fileName}; pass a .nupkg/.zip feed such as ${DEFAULT_STAGING_FEED_URL}`,
      );
    }
    return {
      feed_kind: "invar",
      package_id: "",
      version,
      file_name: fileName,
      sha256,
      size,
      download_url: new URL(fileName, feedUrl).toString(),
    };
  }
  throw new Error("unrecognized feed JSON schema (expected Velopack Assets[] or release.json)");
}

async function fetchWithRetry(url, { attempts = 3, timeoutMs = 60_000 } = {}) {
  let lastError;
  for (let i = 1; i <= attempts; i++) {
    try {
      const res = await fetch(url, {
        headers: { "User-Agent": USER_AGENT },
        cache: "no-store",
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (res.ok) return res;
      const err = new Error(`HTTP ${res.status} fetching ${url}`);
      if (res.status >= 500 && res.status <= 599 && i < attempts) {
        lastError = err;
        await new Promise((r) => setTimeout(r, i * 1500));
        continue;
      }
      throw err;
    } catch (err) {
      lastError = err;
      if (i < attempts) {
        await new Promise((r) => setTimeout(r, i * 1500));
        continue;
      }
      throw lastError;
    }
  }
  throw lastError;
}

export async function fetchFeedAsset(feedUrl) {
  const res = await fetchWithRetry(feedUrl, { attempts: 3, timeoutMs: 30_000 });
  const text = await res.text();
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch (err) {
    throw new Error(`feed ${feedUrl} did not return valid JSON: ${err instanceof Error ? err.message : String(err)}`);
  }
  return parseFeedAsset(parsed, feedUrl);
}

export function sha256File(filePath) {
  const hash = createHash("sha256");
  hash.update(readFileSync(filePath));
  return hash.digest("hex");
}

export async function downloadAndVerifyPackage(downloadUrl, destPath, expectedSha256, expectedSize = null) {
  mkdirSync(dirname(destPath), { recursive: true });
  const res = await fetchWithRetry(downloadUrl, { attempts: 3, timeoutMs: 300_000 });
  if (!res.body) throw new Error(`empty response body downloading ${downloadUrl}`);
  const hash = createHash("sha256");
  let bytes = 0;
  const out = createWriteStream(destPath);
  const src = Readable.fromWeb(res.body);
  src.on("data", (chunk) => {
    bytes += chunk.length;
    hash.update(chunk);
  });
  await pipeline(src, out);
  const actualSha256 = hash.digest("hex");
  if (expectedSize !== null && bytes !== expectedSize) {
    throw new Error(`downloaded package size mismatch: got ${bytes} bytes, expected ${expectedSize}`);
  }
  if (expectedSha256 && actualSha256 !== expectedSha256.toLowerCase()) {
    throw new Error(
      `downloaded package SHA-256 mismatch: got ${actualSha256}, expected ${expectedSha256.toLowerCase()}`,
    );
  }
  return { path: destPath, sha256: actualSha256, size: bytes };
}

/**
 * Builds the PowerShell safe-extraction invocation passing archive/destination
 * via environment variables (never positional args after `-Command`, where
 * PowerShell leaves `$args.Count == 0`).
 */
export function buildPwshExtractInvocation(archivePath, destDir, shell = "pwsh", baseEnv = process.env) {
  const psCode = `
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (-not $env:COMMA_SMOKE_ARCHIVE -or -not $env:COMMA_SMOKE_DEST) {
  throw "COMMA_SMOKE_ARCHIVE and COMMA_SMOKE_DEST environment variables are required"
}
$archive = [System.IO.Path]::GetFullPath($env:COMMA_SMOKE_ARCHIVE)
$dest = [System.IO.Path]::GetFullPath($env:COMMA_SMOKE_DEST)
$destPrefix = if ($dest.EndsWith([System.IO.Path]::DirectorySeparatorChar)) { $dest } else { $dest + [System.IO.Path]::DirectorySeparatorChar }
$zip = [System.IO.Compression.ZipFile]::OpenRead($archive)
try {
  foreach ($e in $zip.Entries) {
    if ($e.PSObject.Properties['ExternalAttributes']) {
      $unixMode = ([int64]$e.ExternalAttributes -shr 16) -band 0xF000
      if ($unixMode -eq 0xA000) { throw "symlink entry refused: $($e.FullName)" }
    }
    $name = [uri]::UnescapeDataString($e.FullName) -replace '\\\\', '/'
    if ($name.EndsWith('/')) { continue }
    if ($name.StartsWith('/') -or $name.IndexOf([char]0) -ge 0) { throw "unsafe archive entry: $name" }
    $parts = $name -split '/'
    foreach ($p in $parts) {
      if (-not $p -or $p -eq '.' -or $p -eq '..' -or $p.Contains(':')) { throw "unsafe archive path: $name" }
    }
    $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($dest, ($parts -join [System.IO.Path]::DirectorySeparatorChar)))
    if (-not $target.StartsWith($destPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { throw "path escapes destination: $name" }
    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target)
    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, $target, $true)
  }
} finally { $zip.Dispose() }
`;
  return {
    command: shell,
    args: ["-NoProfile", "-NonInteractive", "-Command", psCode],
    env: {
      ...baseEnv,
      COMMA_SMOKE_ARCHIVE: archivePath,
      COMMA_SMOKE_DEST: destDir,
    },
  };
}

export function extractArchiveWithPwsh(archivePath, destDir, shell = "pwsh") {
  mkdirSync(destDir, { recursive: true });
  const inv = buildPwshExtractInvocation(archivePath, destDir, shell);
  const res = spawnSync(inv.command, inv.args, {
    env: inv.env,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
  if (res.error) {
    throw res.error;
  }
  if (res.status !== 0) {
    throw new Error(`archive extraction failed (${shell} exit ${res.status}): ${(res.stderr || res.stdout).trim()}`);
  }
}

/**
 * Safely extracts a .nupkg/.zip archive with NuGet URI-unescaping and strict
 * Zip-Slip / symlink rejection. Uses python3/python when available, with pwsh
 * System.IO.Compression.ZipFile fallback on Windows (or when `forcePwsh` is set).
 */
export function extractArchiveSafely(archivePath, destDir, { forcePwsh = false } = {}) {
  mkdirSync(destDir, { recursive: true });
  if (!forcePwsh) {
    const pyCode = [
      "import os, shutil, stat, sys, zipfile",
      "from pathlib import Path",
      "from urllib.parse import unquote",
      "archive, dest = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()",
      "with zipfile.ZipFile(archive, 'r') as zf:",
      "    for info in zf.infolist():",
      "        mode = (info.external_attr >> 16) & 0o170000",
      "        if mode == stat.S_IFLNK:",
      "            raise ValueError(f'symlink entry refused: {info.filename}')",
      "        raw = unquote(info.filename).replace('\\\\', '/')",
      "        if info.is_dir() or raw.endswith('/'):",
      "            continue",
      "        if raw.startswith('/') or '\\x00' in raw:",
      "            raise ValueError(f'unsafe archive entry: {info.filename}')",
      "        parts = raw.split('/')",
      "        if any(p in ('', '.', '..') or ':' in p for p in parts):",
      "            raise ValueError(f'unsafe archive path: {info.filename}')",
      "        target = (dest.joinpath(*parts)).resolve()",
      "        if not str(target).startswith(str(dest) + os.sep):",
      "            raise ValueError(f'path escapes destination: {info.filename}')",
      "        target.parent.mkdir(parents=True, exist_ok=True)",
      "        with zf.open(info, 'r') as src, target.open('wb') as out:",
      "            shutil.copyfileobj(src, out)",
      "        unix_mode = (info.external_attr >> 16) & 0o777",
      "        if os.name != 'nt' and unix_mode:",
      "            os.chmod(target, unix_mode)",
    ].join("\n");

    const pythonCandidates = process.platform === "win32" ? ["python", "python3"] : ["python3", "python"];
    for (const py of pythonCandidates) {
      const res = spawnSync(py, ["-I", "-c", pyCode, archivePath, destDir], {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
      });
      if (!res.error) {
        if (res.status !== 0) {
          throw new Error(`archive extraction failed (${py} exit ${res.status}): ${(res.stderr || res.stdout).trim()}`);
        }
        return;
      }
    }
  }

  if (forcePwsh || process.platform === "win32") {
    const shells = process.platform === "win32" ? ["pwsh", "powershell"] : ["pwsh"];
    let lastErr = null;
    for (const shell of shells) {
      try {
        extractArchiveWithPwsh(archivePath, destDir, shell);
        return;
      } catch (err) {
        if (err && typeof err === "object" && "code" in err && err.code === "ENOENT") {
          lastErr = err;
          continue;
        }
        throw err;
      }
    }
    if (lastErr) throw lastErr;
  }

  throw new Error("cannot extract archive: neither python3/python nor pwsh is available");
}

function walkFiles(rootDir) {
  const files = [];
  const stack = [rootDir];
  while (stack.length > 0) {
    const dir = stack.pop();
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, entry.name);
      if (entry.isDirectory()) {
        stack.push(full);
      } else if (entry.isFile()) {
        files.push(full);
      }
    }
  }
  return files;
}

/**
 * Inspects an unpacked Staging package (.nupkg or .zip), parses resources/build.json
 * (redacting posthogKey), and locates the real packaged launcher and Pion station binaries.
 */
export function locateInstalledPackageLayout(unpackedDir, { platform = process.platform } = {}) {
  const root = resolve(unpackedDir);
  const allFiles = walkFiles(root);
  const buildJsonMatches = allFiles.filter((file) => {
    const rel = relative(root, file).replace(/\\/g, "/");
    return /(?:^|\/)resources\/build\.json$/i.test(rel);
  });
  if (buildJsonMatches.length !== 1) {
    throw new Error(`expected exactly 1 resources/build.json in unpacked package, found ${buildJsonMatches.length}`);
  }
  const buildJsonPath = buildJsonMatches[0];
  const rawBuild = readFileSync(buildJsonPath, "utf8").replace(/^\uFEFF/, "");
  let build;
  try {
    build = JSON.parse(rawBuild);
  } catch (err) {
    throw new Error(`invalid resources/build.json: ${err instanceof Error ? err.message : String(err)}`);
  }
  const commit = typeof build.buildSha === "string" ? build.buildSha.trim() : "";
  if (!HEX40.test(commit)) {
    throw new Error(`resources/build.json buildSha must be a 40-char lowercase hex commit (got ${JSON.stringify(build.buildSha)})`);
  }
  const version = typeof build.version === "string" ? build.version.trim() : "";
  const channel = typeof build.channel === "string" ? build.channel.trim() : "";
  const identity = typeof build.identity === "string" ? build.identity.trim() : "";
  const versionCode = Number.isSafeInteger(build.versionCode) ? build.versionCode : null;

  const resourcesDir = dirname(buildJsonPath);
  const appDir = dirname(resourcesDir);
  const exeSuffix = platform === "win32" ? ".exe" : "";
  const candidateStationDirs = [join(resourcesDir, "native", "station"), resourcesDir];

  let stationAppDir = "";
  let launcherPath = "";
  let pionBinaryPath = "";
  for (const dir of candidateStationDirs) {
    const candidateLauncher = join(dir, "mesh", "target", "release", `comma-station${exeSuffix}`);
    const candidatePion = join(dir, "station", `comma-station-pion${exeSuffix}`);
    if (existsSync(candidateLauncher) && statSync(candidateLauncher).isFile()) {
      stationAppDir = dir;
      launcherPath = candidateLauncher;
      pionBinaryPath = candidatePion;
      break;
    }
  }
  if (!stationAppDir || !launcherPath) {
    throw new Error(
      `packaged launcher mesh/target/release/comma-station${exeSuffix} not found under ${candidateStationDirs.join(" or ")}`,
    );
  }
  if (!existsSync(pionBinaryPath) || !statSync(pionBinaryPath).isFile()) {
    throw new Error(`packaged Pion station binary not found at ${pionBinaryPath}`);
  }

  const packagedNodeCandidates =
    platform === "win32"
      ? [join(stationAppDir, "node", "node.exe")]
      : [join(stationAppDir, "node", "bin", "node"), join(stationAppDir, "node", "node.exe")];
  const packagedNodePath = packagedNodeCandidates.find((p) => existsSync(p)) ?? packagedNodeCandidates[0];
  const packagedMainJsPath = join(stationAppDir, "station", "main.js");
  const packagedRunnerCandidate = join(stationAppDir, "station", `comma-runner${exeSuffix}`);
  const packagedRunnerPath = existsSync(packagedRunnerCandidate) ? packagedRunnerCandidate : "";

  return {
    unpacked_dir: root,
    app_dir: appDir,
    build_json_path: buildJsonPath,
    build: {
      version,
      versionCode,
      channel,
      identity,
      commit,
    },
    station_app_dir: stationAppDir,
    launcher_path: launcherPath,
    pion_binary_path: pionBinaryPath,
    packaged_node_path: packagedNodePath,
    packaged_main_js_path: packagedMainJsPath,
    packaged_runner_path: packagedRunnerPath,
  };
}

/**
 * Verifies that `build.json` commit matches `--expected-commit` (full 40-char SHA or 7+ char prefix).
 */
export function assertExpectedCommit(actualCommit, expectedCommit) {
  const actual = typeof actualCommit === "string" ? actualCommit.trim().toLowerCase() : "";
  const expected = typeof expectedCommit === "string" ? expectedCommit.trim().toLowerCase() : "";
  if (!expected) {
    return { ok: true, expected: "", actual, verified: false };
  }
  if (!HEX_COMMIT_PREFIX.test(expected)) {
    throw new Error(`expected commit must be 7..40 hex digits (got ${JSON.stringify(expectedCommit)})`);
  }
  if (!HEX40.test(actual)) {
    throw new Error(`package build.json commit is not a valid 40-char hex SHA (got ${JSON.stringify(actualCommit)})`);
  }
  if (!actual.startsWith(expected)) {
    throw new Error(`package build.json commit mismatch: got ${actual}, expected ${expected}`);
  }
  return { ok: true, expected, actual, verified: true };
}

/**
 * Verifies a downloaded Staging artifact directory's `SHA256SUMS` (supporting
 * LF/CRLF and optional `*` binary mode markers, rejecting path traversal,
 * duplicate entries, missing files, or digest mismatches) and resolves the
 * single `unified/*-x64-win.zip` archive and its exact SHA-256.
 */
export function verifyStagingArtifactSha256Sums(artifactDir, { platform = process.platform } = {}) {
  const root = resolve(artifactDir);
  const sumsPath = join(root, "SHA256SUMS");
  if (!existsSync(sumsPath) || !statSync(sumsPath).isFile()) {
    throw new Error(`SHA256SUMS not found in staging artifact directory: ${root}`);
  }
  const raw = readFileSync(sumsPath, "utf8").replace(/^\uFEFF/, "");
  const lines = raw.split("\n");
  const entries = [];
  const seenRels = new Set();
  const caseInsensitive = platform === "win32";

  for (let idx = 0; idx < lines.length; idx++) {
    const line = lines[idx].replace(/\r$/, "");
    if (!line.trim()) continue;
    const match = /^([0-9a-fA-F]{64})[ \t]+(\*?)(.+)$/.exec(line);
    if (!match) {
      throw new Error(`invalid SHA256SUMS line ${idx + 1}: ${JSON.stringify(line)}`);
    }
    const sha256 = match[1].toLowerCase();
    const rawRel = match[3].replace(/\\/g, "/").replace(/^\.\//, "");
    if (!rawRel || rawRel.startsWith("/") || rawRel.includes("\0")) {
      throw new Error(`unsafe path in SHA256SUMS line ${idx + 1}: ${JSON.stringify(match[3])}`);
    }
    const parts = rawRel.split("/");
    if (parts.some((p) => !p || p === "." || p === ".." || p.includes(":"))) {
      throw new Error(`unsafe path segment in SHA256SUMS line ${idx + 1}: ${JSON.stringify(match[3])}`);
    }
    const rel = parts.join("/");
    const dedupKey = caseInsensitive ? rel.toLowerCase() : rel;
    if (seenRels.has(dedupKey)) {
      throw new Error(`duplicate SHA256SUMS entry for ${rel}`);
    }
    seenRels.add(dedupKey);
    const fullPath = resolve(root, ...parts);
    const relFromRoot = relative(root, fullPath);
    if (!relFromRoot || relFromRoot.startsWith("..") || isAbsolute(relFromRoot)) {
      throw new Error(`SHA256SUMS entry escapes artifact directory: ${rel}`);
    }
    entries.push({ sha256, rel, fullPath });
  }

  if (entries.length === 0) {
    throw new Error("SHA256SUMS contains no checksum entries");
  }

  const unifiedDir = join(root, "unified");
  if (!existsSync(unifiedDir) || !statSync(unifiedDir).isDirectory()) {
    throw new Error(`unified/ directory not found in staging artifact: ${root}`);
  }
  const unifiedZips = readdirSync(unifiedDir, { withFileTypes: true })
    .filter((d) => d.isFile() && /-x64-win\.zip$/i.test(d.name))
    .map((d) => d.name)
    .sort();
  if (unifiedZips.length !== 1) {
    throw new Error(
      `expected exactly 1 unified/*-x64-win.zip in staging artifact, found ${unifiedZips.length}: ${unifiedZips.join(", ")}`,
    );
  }
  const zipRel = `unified/${unifiedZips[0]}`;
  const targetMatches = entries.filter((e) => e.rel === zipRel);
  if (targetMatches.length !== 1) {
    throw new Error(
      `expected exactly 1 SHA256SUMS entry for ${zipRel}, found ${targetMatches.length}`,
    );
  }

  for (const entry of entries) {
    if (!existsSync(entry.fullPath) || !statSync(entry.fullPath).isFile()) {
      throw new Error(`SHA256SUMS listed file is missing: ${entry.rel}`);
    }
    const actual = sha256File(entry.fullPath);
    if (actual !== entry.sha256) {
      throw new Error(
        `SHA256SUMS digest mismatch for ${entry.rel}: got ${actual}, expected ${entry.sha256}`,
      );
    }
  }

  const target = targetMatches[0];
  return {
    packagePath: target.fullPath,
    zipRel,
    expectedSha256: target.sha256,
    verifiedCount: entries.length,
  };
}

/**
 * Checks that all 5 legacy Node artifacts are completely absent from `stationAppDir`
 * for `--mode pure` (`pion_only` bundle verification), including a recursive scan
 * of `node/` and `station/` to catch path-drifted legacy files.
 */
export function assertPurePionPackageLayout(stationAppDir, { platform = process.platform } = {}) {
  const basePaths =
    platform === "win32" ? LEGACY_NODE_ARTIFACT_PATHS_WIN32 : LEGACY_NODE_ARTIFACT_PATHS_POSIX;
  const presentSet = new Set();
  for (const rel of basePaths) {
    const full = join(stationAppDir, ...rel.split("/"));
    if (existsSync(full)) {
      presentSet.add(rel);
    }
  }

  const forbiddenBasenames = new Set(["node.exe", "mesh.node", "main.js", "worker.js", "package.json"]);
  for (const sub of ["node", "station"]) {
    const subDir = join(stationAppDir, sub);
    if (!existsSync(subDir) || !statSync(subDir).isDirectory()) continue;
    for (const full of walkFiles(subDir)) {
      const base = basename(full).toLowerCase();
      const rel = relative(stationAppDir, full).replace(/\\/g, "/");
      if (forbiddenBasenames.has(base) || (sub === "node" && base === "node")) {
        presentSet.add(rel);
      }
    }
  }

  const present = [...presentSet].sort();
  return {
    ok: present.length === 0,
    checked_legacy_files: [...basePaths],
    present_legacy_files: present,
  };
}

export function assertLegacyWindowsStation(stationAppDir) {
  for (const rel of LEGACY_NODE_ARTIFACT_PATHS_WIN32) {
    if (!statSync(join(stationAppDir, rel), { throwIfNoEntry: false })?.isFile()) {
      throw new Error(`Missing legacy file: ${rel}`);
    }
  }
}

// Use fresh directories so a previous extraction cannot supply missing files.
export function prepareWindowsCoreUpgrade(archivePath, tempDir, expectedCommit) {
  const unpack = (name) => {
    const dir = join(tempDir, name);
    mkdirSync(dir);
    extractArchiveSafely(archivePath, dir);
    const layout = locateInstalledPackageLayout(dir, { platform: "win32" });
    assertExpectedCommit(layout.build.commit, expectedCommit);
    assertLegacyWindowsStation(layout.station_app_dir);
    return layout;
  };
  const legacy = unpack("core-e2e-legacy");
  const pure = unpack("core-e2e-pure");
  for (const rel of LEGACY_NODE_ARTIFACT_PATHS_WIN32) {
    rmSync(join(pure.station_app_dir, rel));
  }
  const check = assertPurePionPackageLayout(pure.station_app_dir, { platform: "win32" });
  if (!check.ok) throw new Error(`Legacy files remain: ${check.present_legacy_files.join(", ")}`);
  // Keep the package-wide node.exe check, including paths outside the station.
  const node = walkFiles(pure.unpacked_dir).find((path) => basename(path).toLowerCase() === "node.exe");
  if (node) throw new Error(`Unexpected bundled node.exe at ${node}`);
  return { legacy, pure };
}

const MANAGED_SMOKE_ENV_KEYS = new Set([
  "comma_station_engine",
  "comma_station_engine_strict",
  "comma_station_pion",
  "comma_station_node",
  "comma_desktop_channel",
]);

/**
 * Builds the child environment for the requested smoke mode:
 * - `strict`: forces COMMA_STATION_ENGINE=pion + COMMA_STATION_ENGINE_STRICT=1 (legacy default)
 * - `default`: unsets COMMA_STATION_ENGINE & COMMA_STATION_ENGINE_STRICT; forwards build.json channel
 *   via COMMA_DESKTOP_CHANNEL (matching real desktop launch without engine overrides)
 * - `pure`: unsets COMMA_STATION_ENGINE, COMMA_STATION_ENGINE_STRICT, and COMMA_DESKTOP_CHANNEL
 *   so the launcher must run purely via `pion_only` detection with zero overrides
 * Cleans managed keys case-insensitively to prevent Windows mixed-case env leakage.
 */
export function buildSmokeChildEnv({ mode = "strict", baseEnv = process.env, layout = null } = {}) {
  if (!VALID_SMOKE_MODES.includes(mode)) {
    throw new Error(`unsupported smoke mode: ${String(mode)}`);
  }
  const childEnv = { ...baseEnv };
  for (const key of Object.keys(childEnv)) {
    if (MANAGED_SMOKE_ENV_KEYS.has(key.toLowerCase())) {
      delete childEnv[key];
    }
  }
  if (mode === "strict") {
    childEnv.COMMA_STATION_ENGINE = "pion";
    childEnv.COMMA_STATION_ENGINE_STRICT = "1";
  } else if (mode === "default") {
    const channel = typeof layout?.build?.channel === "string" ? layout.build.channel.trim() : "";
    if (channel) {
      childEnv.COMMA_DESKTOP_CHANNEL = channel;
    }
  }
  const hasRunnerEnv = Object.keys(childEnv).some(
    (k) => k.toLowerCase() === "comma_station_runner" && Boolean(childEnv[k]),
  );
  if (layout?.packaged_runner_path && !hasRunnerEnv) {
    childEnv.COMMA_STATION_RUNNER = layout.packaged_runner_path;
  }
  const envReport = {
    mode,
    COMMA_STATION_ENGINE: childEnv.COMMA_STATION_ENGINE ?? null,
    COMMA_STATION_ENGINE_STRICT: childEnv.COMMA_STATION_ENGINE_STRICT ?? null,
    COMMA_DESKTOP_CHANNEL: childEnv.COMMA_DESKTOP_CHANNEL ?? null,
    COMMA_STATION_PION: null,
    COMMA_STATION_NODE: null,
  };
  return { childEnv, envReport };
}

function packDirectoryToZip(srcDir, destZipPath) {
  mkdirSync(dirname(destZipPath), { recursive: true });
  const pyCode = [
    "import os, sys, zipfile",
    "from pathlib import Path",
    "src, dest = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()",
    "files = sorted(p for p in src.rglob('*') if p.is_file())",
    "with zipfile.ZipFile(dest, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as zf:",
    "    for f in files:",
    "        rel = f.relative_to(src).as_posix()",
    "        zf.write(f, rel)",
  ].join("\n");
  const pythonCandidates = process.platform === "win32" ? ["python", "python3"] : ["python3", "python"];
  for (const py of pythonCandidates) {
    const res = spawnSync(py, ["-I", "-c", pyCode, srcDir, destZipPath], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    });
    if (!res.error) {
      if (res.status !== 0) {
        throw new Error(`archive creation failed (${py} exit ${res.status}): ${(res.stderr || res.stdout).trim()}`);
      }
      return;
    }
  }
  throw new Error("cannot create shadow pure-Pion zip: python3/python is not available");
}

/**
 * Creates a read-only local shadow pure-Pion archive by unpacking `sourceArchivePath`,
 * removing the 5 legacy Node artifacts under `station_app_dir`, repacking with deflate level 9,
 * and returning an exact byte/MB size bill. Never publishes or modifies the source archive.
 */
export function createShadowPurePionArchive(
  sourceArchivePath,
  destArchivePath,
  { platform = process.platform, outBillPath = "", expectedSha256 = "" } = {},
) {
  const srcPath = resolve(sourceArchivePath);
  const dstPath = resolve(destArchivePath);
  if (!existsSync(srcPath)) {
    throw new Error(`source archive does not exist: ${srcPath}`);
  }
  const originalBytes = statSync(srcPath).size;
  const sourceSha256 = sha256File(srcPath);
  if (expectedSha256) {
    const want = String(expectedSha256).trim().toLowerCase();
    if (!HEX64.test(want)) {
      throw new Error(`expectedSha256 must be 64 hex digits (got ${JSON.stringify(expectedSha256)})`);
    }
    if (sourceSha256 !== want) {
      throw new Error(`source archive SHA-256 mismatch: got ${sourceSha256}, expected ${want}`);
    }
  }
  const tmpWork = mkdtempSync(join(tmpdir(), "comma-shadow-pure-pion-"));
  try {
    const unpackedDir = join(tmpWork, "unpacked");
    extractArchiveSafely(srcPath, unpackedDir);
    const layout = locateInstalledPackageLayout(unpackedDir, { platform });

    const targetRels =
      platform === "win32" ? LEGACY_NODE_ARTIFACT_PATHS_WIN32 : LEGACY_NODE_ARTIFACT_PATHS_POSIX;
    const removedFiles = [];
    const missingLegacyFiles = [];
    let removedUncompressedBytes = 0;

    for (const rel of targetRels) {
      const full = join(layout.station_app_dir, ...rel.split("/"));
      if (existsSync(full) && statSync(full).isFile()) {
        const size = statSync(full).size;
        rmSync(full, { force: true });
        removedUncompressedBytes += size;
        removedFiles.push({
          path: relative(unpackedDir, full).replace(/\\/g, "/"),
          station_relative_path: rel,
          uncompressed_bytes: size,
        });
      } else {
        missingLegacyFiles.push(rel);
      }
    }

    const pureCheck = assertPurePionPackageLayout(layout.station_app_dir, { platform });
    if (!pureCheck.ok) {
      throw new Error(
        `shadow pure-Pion repack still has legacy Node artifacts: ${pureCheck.present_legacy_files.join(", ")}`,
      );
    }

    packDirectoryToZip(unpackedDir, dstPath);
    const pureBytes = statSync(dstPath).size;
    const shadowSha256 = sha256File(dstPath);
    const savedBytes = originalBytes - pureBytes;
    const toMb = (b) => Number((b / (1024 * 1024)).toFixed(2));
    const savedPercent = originalBytes > 0 ? Number(((savedBytes / originalBytes) * 100).toFixed(2)) : 0;

    const bill = {
      source_archive: basename(srcPath),
      source_sha256: sourceSha256,
      shadow_archive: basename(dstPath),
      shadow_sha256: shadowSha256,
      build_version: layout.build.version,
      build_commit: layout.build.commit,
      original_bytes: originalBytes,
      original_mb: toMb(originalBytes),
      pure_bytes: pureBytes,
      pure_mb: toMb(pureBytes),
      saved_bytes: savedBytes,
      saved_mb: toMb(savedBytes),
      saved_percent: savedPercent,
      removed_count: removedFiles.length,
      removed_files: removedFiles,
      removed_uncompressed_bytes: removedUncompressedBytes,
      removed_uncompressed_mb: toMb(removedUncompressedBytes),
      missing_legacy_files: missingLegacyFiles,
      pure_layout_verified: pureCheck.ok,
    };
    if (outBillPath) {
      mkdirSync(dirname(resolve(outBillPath)), { recursive: true });
      writeFileSync(resolve(outBillPath), `${JSON.stringify(bill, null, 2)}\n`, "utf8");
    }
    return bill;
  } finally {
    rmSync(tmpWork, { recursive: true, force: true, maxRetries: 5 });
  }
}

/**
 * Builds the `--station-cmd` string for `systems/station/test/blackbox/run.ts`
 * so `launcher.ts:buildCommand` spawns the real packaged `comma-station.exe`
 * launcher with `--app` pointing to the real unpacked station directory.
 */
export function buildInstalledLauncherStationCmd(launcherPath, stationAppDir) {
  for (const [label, value] of [
    ["launcherPath", launcherPath],
    ["stationAppDir", stationAppDir],
  ]) {
    if (!value || /["\r\n]/.test(value)) {
      throw new Error(`${label} contains unsupported quote or newline characters: ${JSON.stringify(value)}`);
    }
  }
  return `"${launcherPath}" run --app "${stationAppDir}"`;
}

export function isNodeExecutableName(nameOrPath) {
  if (typeof nameOrPath !== "string" || !nameOrPath.trim()) return false;
  const trimmed = nameOrPath.trim().replace(/^["']|["']$/g, "");
  const base = (trimmed.split(/[\\/]/).pop() ?? "").toLowerCase();
  return base === "node" || base === "node.exe" || base === "node.cmd";
}

function normalizeCmpPath(p, caseInsensitive) {
  if (typeof p !== "string" || !p.trim()) return "";
  const cleaned = p.trim().replace(/^["']|["']$/g, "").replace(/[\\/]+/g, "/").replace(/\/+$/, "");
  return caseInsensitive ? cleaned.toLowerCase() : cleaned;
}

function isPathInside(childPath, parentDir, caseInsensitive) {
  const child = normalizeCmpPath(childPath, caseInsensitive);
  const parent = normalizeCmpPath(parentDir, caseInsensitive);
  if (!child || !parent) return false;
  return child === parent || child.startsWith(`${parent}/`);
}

function sameExecutablePath(a, b, caseInsensitive) {
  const na = normalizeCmpPath(a, caseInsensitive);
  const nb = normalizeCmpPath(b, caseInsensitive);
  return Boolean(na && nb && na === nb);
}

export const WIN_JOB_MONITOR_SCRIPT = join(HERE, "win-job-monitor.py");

/**
 * Returns true iff a launcher's command line represents an actual `run` invocation
 * (not a short-lived `--version` probe).
 */
export function isLauncherRunCommandLine(cmdLine) {
  if (typeof cmdLine !== "string" || !cmdLine.trim()) return false;
  const beforeDoubleDash = cmdLine.split(/\s+--(?:\s|$)/, 1)[0] ?? cmdLine;
  if (/(?:^|\s)(?:--version|-V|--help|-h)(?:\s|$)/i.test(beforeDoubleDash)) return false;
  return /(?:^|[\s"'])run(?:\s|$)/i.test(beforeDoubleDash);
}

/**
 * Returns true iff a `comma-station-pion` process command line represents an actual
 * `run` engine instance (explicitly excluding `--version` / `--help` / non-run probes).
 */
export function isPionRunCommandLine(cmdLine) {
  if (typeof cmdLine !== "string" || !cmdLine.trim()) return false;
  const beforeDoubleDash = cmdLine.split(/\s+--(?:\s|$)/, 1)[0] ?? cmdLine;
  if (/(?:^|\s)(?:--version|-V|--help|-h)(?:\s|$)/i.test(beforeDoubleDash)) return false;
  return /(?:^|[\s"'])run(?:\s|$)/i.test(beforeDoubleDash);
}

/**
 * Validates `run/station.json` written by `comma-station` launcher (`data.rs:124`)
 * against the currently running launcher's PID and launch timestamp.
 */
export function validateLiveStationJson(
  parsed,
  { expectedPid, launchStartMs, nowMs = Date.now(), clockSkewMs = 5000 } = {},
) {
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return { ok: false, reason: "station.json is not a JSON object" };
  }
  if (typeof parsed.pid !== "number" || !Number.isInteger(parsed.pid) || parsed.pid <= 0) {
    return { ok: false, reason: `station.json.pid is invalid (${JSON.stringify(parsed.pid)})` };
  }
  if (Number.isInteger(expectedPid) && expectedPid > 0 && parsed.pid !== expectedPid) {
    return {
      ok: false,
      reason: `station.json.pid (${parsed.pid}) does not match live launcher pid (${expectedPid})`,
    };
  }
  if (typeof parsed.startedAt !== "number" || !Number.isInteger(parsed.startedAt) || parsed.startedAt <= 0) {
    return { ok: false, reason: `station.json.startedAt is invalid (${JSON.stringify(parsed.startedAt)})` };
  }
  if (typeof launchStartMs === "number" && parsed.startedAt < launchStartMs - clockSkewMs) {
    return {
      ok: false,
      reason: `station.json.startedAt (${parsed.startedAt}) predates launchStartMs (${launchStartMs})`,
    };
  }
  if (typeof nowMs === "number" && parsed.startedAt > nowMs + 60_000) {
    return {
      ok: false,
      reason: `station.json.startedAt (${parsed.startedAt}) is far in the future (now=${nowMs})`,
    };
  }
  if (typeof parsed.version !== "string" || !parsed.version.trim()) {
    return { ok: false, reason: `station.json.version is missing or empty (${JSON.stringify(parsed.version)})` };
  }
  return {
    ok: true,
    pid: parsed.pid,
    startedAt: parsed.startedAt,
    version: parsed.version.trim(),
    reason: "",
  };
}

/**
 * Resolves a working Python 3 interpreter for win-job-monitor.py (fail-closed).
 */
export function resolvePythonCommand() {
  for (const name of ["python", "python3"]) {
    const res = spawnSync(name, ["-I", "-c", "import sys; assert sys.version_info >= (3, 8); print(sys.executable)"], {
      encoding: "utf8",
      timeout: 5000,
      windowsHide: true,
    });
    const exe = res.stdout?.trim();
    if (res.status === 0 && exe) return exe;
  }
  throw new Error("Python 3.8+ is required to run win-job-monitor.py on Windows");
}

/**
 * Starts the Win32 Job Object + IOCP process monitor (`win-job-monitor.py`).
 * Stays outside the Job Object; all spawned targets run inside the Job Object
 * with KILL_ON_JOB_CLOSE and zero breakaway. Every failure is fail-closed.
 */
export function startWinJobMonitor({
  pythonBin = null,
  scriptPath = WIN_JOB_MONITOR_SCRIPT,
  readyTimeoutMs = 15_000,
} = {}) {
  const py = pythonBin || resolvePythonCommand();
  const monitorErrors = [];
  let monitorReady = false;
  let finished = false;
  let closed = false;
  let nextReqId = 1;
  const pending = new Map();

  const child = spawn(py, ["-I", "-u", scriptPath], {
    stdio: ["pipe", "pipe", "inherit"],
    windowsHide: true,
  });

  const rejectAll = (msg) => {
    for (const entry of pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(new Error(msg));
    }
    pending.clear();
  };

  let resolveReady;
  let rejectReady;
  const ready = new Promise((res, rej) => {
    resolveReady = res;
    rejectReady = rej;
  });
  const readyTimer = setTimeout(() => {
    if (!monitorReady) {
      closed = true;
      const msg = `win-job-monitor failed to become ready within ${readyTimeoutMs}ms`;
      monitorErrors.push(msg);
      terminateProcessTree(child);
      rejectReady(new Error(msg));
    }
  }, readyTimeoutMs);

  let buf = "";
  child.stdout.on("data", (chunk) => {
    buf += chunk.toString("utf8");
    let nl;
    while ((nl = buf.indexOf("\n")) !== -1) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (!line) continue;
      let msg;
      try {
        msg = JSON.parse(line);
      } catch (err) {
        const emsg = `win-job-monitor JSON parse error: ${err instanceof Error ? err.message : String(err)}`;
        monitorErrors.push(emsg);
        rejectAll(emsg);
        continue;
      }
      if (!monitorReady && msg?.type === "ready" && Number.isInteger(msg.pid) && msg.pid > 0) {
        monitorReady = true;
        clearTimeout(readyTimer);
        resolveReady({ pid: msg.pid });
        continue;
      }
      const id = msg?.id;
      const waiter = id != null ? pending.get(id) : null;
      if (waiter) {
        pending.delete(id);
        clearTimeout(waiter.timer);
        if (msg.type === "error") {
          const emsg = `win-job-monitor error: ${String(msg.error || "unknown")}`;
          monitorErrors.push(emsg);
          waiter.reject(new Error(emsg));
        } else if (!waiter.expectedTypes.includes(msg.type)) {
          const emsg = `win-job-monitor protocol mismatch for id=${id}: got type=${JSON.stringify(msg.type)}, expected ${waiter.expectedTypes.join("|")}`;
          monitorErrors.push(emsg);
          waiter.reject(new Error(emsg));
        } else {
          waiter.resolve(msg);
        }
      } else if (msg?.type === "error") {
        monitorErrors.push(`win-job-monitor error: ${String(msg.error || "unknown")}`);
      } else {
        monitorErrors.push(`win-job-monitor unexpected message: type=${JSON.stringify(msg?.type)} id=${JSON.stringify(id)}`);
      }
    }
  });
  const onStreamClose = (reason) => {
    closed = true;
    if (pending.size > 0) {
      monitorErrors.push(reason);
      rejectAll(reason);
    }
  };
  child.stdin.on("error", (err) => {
    closed = true;
    const msg = `win-job-monitor stdin error: ${err.message}`;
    if (!finished || pending.size > 0) monitorErrors.push(msg);
    rejectAll(msg);
  });
  child.stdout.on("error", (err) => onStreamClose(`win-job-monitor stdout error: ${err.message}`));
  child.stdout.on("end", () => onStreamClose("win-job-monitor stdout closed with pending request(s)"));
  child.stdout.on("close", () => onStreamClose("win-job-monitor stdout closed with pending request(s)"));
  child.on("error", (err) => {
    closed = true;
    const msg = `win-job-monitor spawn error: ${err.message}`;
    monitorErrors.push(msg);
    if (!monitorReady) {
      clearTimeout(readyTimer);
      rejectReady(new Error(msg));
    }
    rejectAll(msg);
  });
  child.on("exit", (code, signal) => {
    closed = true;
    clearTimeout(readyTimer);
    if (!finished || (code !== 0 && code !== null)) {
      const msg = `win-job-monitor exited unexpectedly (code=${String(code)}, signal=${String(signal)})`;
      monitorErrors.push(msg);
      if (!monitorReady) rejectReady(new Error(msg));
      rejectAll(msg);
    } else if (pending.size > 0) {
      const msg = "win-job-monitor exited before replying to pending request(s)";
      monitorErrors.push(msg);
      rejectAll(msg);
    }
  });

  const send = (payload, { expectedTypes, timeoutMs = 30_000 }) =>
    new Promise((resolveReq, rejectReq) => {
      if (closed || child.exitCode !== null || child.killed || child.stdin.destroyed || !child.stdin.writable) {
        rejectReq(new Error("win-job-monitor is not running"));
        return;
      }
      const id = nextReqId++;
      const timer = setTimeout(() => {
        if (!pending.has(id)) return;
        pending.delete(id);
        const msg = `win-job-monitor request cmd=${String(payload.cmd)} id=${id} timed out after ${timeoutMs}ms`;
        monitorErrors.push(msg);
        rejectReq(new Error(msg));
      }, timeoutMs);
      pending.set(id, { resolve: resolveReq, reject: rejectReq, expectedTypes, timer });
      child.stdin.write(`${JSON.stringify({ ...payload, id })}\n`, "utf8", (err) => {
        if (err) {
          closed = true;
          pending.delete(id);
          clearTimeout(timer);
          monitorErrors.push(`win-job-monitor stdin write error: ${err.message}`);
          rejectReq(err);
        }
      });
    });

  return {
    ready,
    async spawn(req) {
      const expectedTypes = req.capture ? ["run_result"] : req.wait ? ["wait_result"] : ["spawned"];
      const reqTimeout = Number.isInteger(req.timeout_ms) && req.timeout_ms > 0 ? req.timeout_ms : 0;
      const timeoutMs = Math.max(30_000, reqTimeout + 30_000);
      const res = await send({ cmd: "spawn", ...req }, { expectedTypes, timeoutMs });
      if (!Number.isInteger(res?.pid) || res.pid <= 0) {
        const msg = `win-job-monitor spawn reply missing positive integer pid (got ${JSON.stringify(res?.pid)})`;
        monitorErrors.push(msg);
        throw new Error(msg);
      }
      return res;
    },
    terminate: (pid) => send({ cmd: "terminate", pid }, { expectedTypes: ["terminated"], timeoutMs: 30_000 }),
    liveSnapshot: () => send({ cmd: "live_snapshot" }, { expectedTypes: ["live_snapshot"], timeoutMs: 15_000 }),
    async finish(drainMs = 5000) {
      finished = true;
      let summary = null;
      let forceKilled = false;
      try {
        if (!closed && child.exitCode === null && !child.killed && !child.stdin.destroyed && child.stdin.writable) {
          summary = await send(
            { cmd: "finish", drain_ms: drainMs },
            { expectedTypes: ["summary"], timeoutMs: Math.max(15_000, drainMs + 10_000) },
          );
        }
      } catch (err) {
        monitorErrors.push(err instanceof Error ? err.message : String(err));
        forceKilled = true;
        terminateProcessTree(child);
      } finally {
        if (!closed && !child.stdin.destroyed) {
          try {
            child.stdin.end();
          } catch {}
        }
        if (child.exitCode === null) {
          await new Promise((res) => {
            const t = setTimeout(() => {
              forceKilled = true;
              terminateProcessTree(child);
              res();
            }, 5000);
            child.once("exit", () => {
              clearTimeout(t);
              res();
            });
          });
        }
      }
      if (forceKilled && !monitorErrors.some((e) => e.includes("forced") || e.includes("timed out"))) {
        monitorErrors.push("win-job-monitor required forced termination during finish");
      }
      return { summary, monitorReady, monitorErrors };
    },
  };
}

/**
 * Pure deterministic analyzer for Win32 Job Object + IOCP summary output.
 * Fail-closed on schema violations, monitor/IOCP/assign errors, unresolved
 * image PIDs, IOCP NEW vs kernel TotalProcesses mismatch, missing
 * ActiveProcesses=0 + zero_seen_after_last_new proof, or disallowed Node.
 */
export function analyzeWinJobSummary(
  summary,
  {
    launcherPath,
    pionBinaryPath,
    packagedNodePath = "",
    unpackedDir,
    spawnedStations = [],
    expectedDirectSpawnCount = null,
    expectedDirectPids = null,
    requireHarnessNode = false,
    allowedDirectNodePid = null,
    allowedDirectNodeLabel = "blackbox-harness",
    monitorReady = true,
    monitorErrors = [],
    caseInsensitive = true,
  },
) {
  const errors = Array.isArray(monitorErrors) ? monitorErrors.map(String) : [];
  const isNonNegInt = (v) => Number.isInteger(v) && v >= 0;
  const isPosInt = (v) => Number.isInteger(v) && v > 0;
  const isPlainObj = (v) => Boolean(v && typeof v === "object" && !Array.isArray(v));
  const validSummary = isPlainObj(summary) && summary.type === "summary";
  let schemaValid = validSummary;
  if (!validSummary) {
    errors.push("win-job-monitor did not return a valid summary");
  } else {
    const requiredArrays = ["unresolved_image_pids", "node_processes_seen", "assign_errors", "iocp_errors", "events"];
    for (const k of requiredArrays) {
      if (!Array.isArray(summary[k])) {
        schemaValid = false;
        errors.push(`win-job-monitor summary missing required array '${k}'`);
      }
    }
    const requiredInts = ["direct_spawn_count", "iocp_new_process_count", "iocp_active_process_zero_count"];
    for (const k of requiredInts) {
      if (!isNonNegInt(summary[k])) {
        schemaValid = false;
        errors.push(`win-job-monitor summary missing required integer '${k}'`);
      }
    }
    if (typeof summary.zero_seen_after_last_new !== "boolean") {
      schemaValid = false;
      errors.push("win-job-monitor summary missing boolean 'zero_seen_after_last_new'");
    }
    if (!isPlainObj(summary.pids_by_path)) {
      schemaValid = false;
      errors.push("win-job-monitor summary missing object 'pids_by_path'");
    } else {
      for (const [imgPath, pids] of Object.entries(summary.pids_by_path)) {
        if (!Array.isArray(pids) || !pids.every(isPosInt)) {
          schemaValid = false;
          errors.push(`win-job-monitor pids_by_path['${imgPath}'] must be an array of positive integers`);
        }
      }
    }
    if (!isPlainObj(summary.kernel_accounting) || !isNonNegInt(summary.kernel_accounting.total_processes) || !isNonNegInt(summary.kernel_accounting.active_processes)) {
      schemaValid = false;
      errors.push("QueryInformationJobObject basic accounting is missing or invalid");
    }
  }

  const assignErrors = Array.isArray(summary?.assign_errors) ? summary.assign_errors.map(String) : [];
  const iocpErrors = Array.isArray(summary?.iocp_errors) ? summary.iocp_errors.map(String) : [];
  errors.push(...assignErrors, ...iocpErrors);

  const unresolved = Array.isArray(summary?.unresolved_image_pids) ? summary.unresolved_image_pids : [];
  if (unresolved.length > 0) {
    errors.push(`unresolved executable path for ${unresolved.length} Job Object PID(s): ${JSON.stringify(unresolved.slice(0, 10))}`);
  }

  const acct = isPlainObj(summary?.kernel_accounting) ? summary.kernel_accounting : null;
  const directSpawnCount = isNonNegInt(summary?.direct_spawn_count) ? summary.direct_spawn_count : 0;
  const iocpNewCount = isNonNegInt(summary?.iocp_new_process_count) ? summary.iocp_new_process_count : 0;
  const iocpExitCount = isNonNegInt(summary?.iocp_exit_process_count) ? summary.iocp_exit_process_count : 0;
  const iocpAbnCount = isNonNegInt(summary?.iocp_abnormal_exit_count) ? summary.iocp_abnormal_exit_count : 0;
  const activeZeroCount = isNonNegInt(summary?.iocp_active_process_zero_count) ? summary.iocp_active_process_zero_count : 0;
  const zeroAfterLastNew = summary?.zero_seen_after_last_new === true;
  const activeProcesses = isNonNegInt(acct?.active_processes) ? acct.active_processes : null;
  const totalProcesses = isNonNegInt(acct?.total_processes) ? acct.total_processes : null;

  if (expectedDirectSpawnCount !== null && validSummary) {
    if (directSpawnCount !== expectedDirectSpawnCount) {
      errors.push(`direct_spawn_count mismatch: got ${directSpawnCount}, expected ${expectedDirectSpawnCount}`);
    }
    if (totalProcesses !== null && totalProcesses < expectedDirectSpawnCount) {
      errors.push(`kernel TotalProcesses (${totalProcesses}) < expected direct spawns (${expectedDirectSpawnCount})`);
    }
  }

  // P1-1: Detect dropped IOCP NEW_PROCESS notifications against kernel TotalProcesses.
  const newCountMatchesKernel = totalProcesses !== null && iocpNewCount === totalProcesses;
  if (validSummary && totalProcesses !== null && !newCountMatchesKernel) {
    errors.push(`IOCP NEW_PROCESS count (${iocpNewCount}) != kernel TotalProcesses (${totalProcesses})`);
  }

  // Dual kernel zero-leftover verification (never uses iocp_exit == iocp_new).
  const kernelZeroVerified = Boolean(
    schemaValid &&
      newCountMatchesKernel &&
      activeProcesses === 0 &&
      (directSpawnCount === 0 || (activeZeroCount >= 1 && zeroAfterLastNew)),
  );
  const postExitLeftoverCount = kernelZeroVerified ? 0 : Math.max(activeProcesses ?? 1, 1);
  const postExitLeftovers = kernelZeroVerified
    ? []
    : [{ active_processes: activeProcesses, iocp_active_process_zero_count: activeZeroCount, zero_seen_after_last_new: zeroAfterLastNew }];

  const launcherPids = new Set();
  const pionPids = new Set();
  const pidsByPath = isPlainObj(summary?.pids_by_path) ? summary.pids_by_path : {};
  const pathPairsInMap = new Set();
  const nodePairsInPathMap = new Set();
  const allPidsInPathMap = new Set();
  for (const [imgPath, pids] of Object.entries(pidsByPath)) {
    if (!Array.isArray(pids)) continue;
    const normImg = normalizeCmpPath(imgPath, caseInsensitive);
    for (const p of pids) {
      if (!isPosInt(p)) continue;
      allPidsInPathMap.add(p);
      pathPairsInMap.add(`${p}|${normImg}`);
      if (sameExecutablePath(imgPath, launcherPath, caseInsensitive)) launcherPids.add(p);
      if (sameExecutablePath(imgPath, pionBinaryPath, caseInsensitive)) pionPids.add(p);
      if (isNodeExecutableName(imgPath)) nodePairsInPathMap.add(`${p}|${normImg}`);
    }
  }

  const parentByPid = new Map();
  if (isPlainObj(summary?.parent_by_pid)) {
    for (const [k, v] of Object.entries(summary.parent_by_pid)) {
      const pid = Number(k);
      if (isPosInt(pid) && isPosInt(v)) parentByPid.set(pid, v);
    }
  }
  const events = Array.isArray(summary?.events) ? summary.events : [];
  const directEventPids = new Set();
  const nodePairsInEvents = new Set();
  for (const ev of events) {
    const imgPath = String(ev?.effective_image_path ?? ev?.image_path ?? "");
    if (!isPosInt(ev?.pid)) continue;
    const normImg = normalizeCmpPath(imgPath, caseInsensitive);
    if (ev.is_direct_spawn === true) directEventPids.add(ev.pid);
    if (isPosInt(ev.ppid) && !parentByPid.has(ev.pid)) parentByPid.set(ev.pid, ev.ppid);
    if (sameExecutablePath(imgPath, launcherPath, caseInsensitive)) launcherPids.add(ev.pid);
    if (sameExecutablePath(imgPath, pionBinaryPath, caseInsensitive)) pionPids.add(ev.pid);
    if (isNodeExecutableName(imgPath)) nodePairsInEvents.add(`${ev.pid}|${normImg}`);
    if (normImg && pathPairsInMap.size > 0 && !pathPairsInMap.has(`${ev.pid}|${normImg}`)) {
      errors.push(`event pid=${ev.pid} path '${imgPath}' contradicts pids_by_path`);
    }
  }

  if (validSummary && directSpawnCount > 0 && Array.isArray(expectedDirectPids) && expectedDirectPids.length > 0) {
    if (directEventPids.size === 0) {
      errors.push("Job Object summary missing direct spawn records in events");
    }
    for (const dpid of expectedDirectPids) {
      if (!isPosInt(dpid)) {
        errors.push(`expected direct spawn pid is invalid: ${String(dpid)}`);
      } else if (!directEventPids.has(dpid)) {
        errors.push(`direct spawn pid=${dpid} missing from Job Object events`);
      }
    }
  }

  const isDescendantOf = (pid, ancestorPid) => {
    let cur = pid;
    const seen = new Set();
    for (let depth = 0; depth < 16; depth++) {
      const ppid = parentByPid.get(cur);
      if (!ppid || seen.has(ppid)) return false;
      if (ppid === ancestorPid) return true;
      seen.add(ppid);
      cur = ppid;
    }
    return false;
  };

  const packagedNodeSeen = [];
  const unauthorizedSystemNodeSeen = [];
  let allowedHarnessNodeMatched = false;
  const nodeEvents = Array.isArray(summary?.node_processes_seen) ? summary.node_processes_seen : [];
  const reportedNodePairs = new Set();
  for (const proc of nodeEvents) {
    const imgPath = String(proc?.image_path ?? proc?.effective_image_path ?? "");
    const normImg = normalizeCmpPath(imgPath, caseInsensitive);
    const pid = proc?.pid;
    if (!normImg || !isPosInt(pid)) {
      errors.push(`node_processes_seen entry missing valid pid/image_path: ${JSON.stringify(proc)}`);
    } else {
      reportedNodePairs.add(`${pid}|${normImg}`);
      if (pathPairsInMap.size > 0 && !pathPairsInMap.has(`${pid}|${normImg}`)) {
        errors.push(`node_processes_seen pid=${pid} path '${imgPath}' contradicts pids_by_path`);
      }
    }
    const isDirect = proc?.is_direct_spawn === true;
    const label = String(proc?.label ?? "");
    const isPackaged =
      isPathInside(imgPath, unpackedDir, caseInsensitive) ||
      (Boolean(packagedNodePath) && sameExecutablePath(imgPath, packagedNodePath, caseInsensitive));
    if (isPackaged) {
      packagedNodeSeen.push({ pid, executablePath: imgPath, is_direct_spawn: isDirect, label, reason: "packaged_node_exe" });
      continue;
    }
    const baseName = (imgPath.trim().replace(/^["']|["']$/g, "").split(/[\\/]/).pop() ?? "").toLowerCase();
    const isNodeBinary = baseName === "node.exe" || baseName === "node";
    const isAllowedHarnessRoot =
      !allowedHarnessNodeMatched &&
      isPosInt(allowedDirectNodePid) &&
      pid === allowedDirectNodePid &&
      Boolean(normImg) &&
      isNodeBinary &&
      isDirect &&
      (!allowedDirectNodeLabel || label === allowedDirectNodeLabel);
    if (isAllowedHarnessRoot) {
      allowedHarnessNodeMatched = true;
      continue;
    }
    unauthorizedSystemNodeSeen.push({ pid, executablePath: imgPath, is_direct_spawn: isDirect, label });
  }

  // Bidirectional cross-check for any node.exe/node in pids_by_path, events, or distinct_executables.
  for (const pair of [...nodePairsInPathMap, ...nodePairsInEvents]) {
    if (!reportedNodePairs.has(pair)) {
      errors.push(`node executable (${pair}) missing from node_processes_seen`);
    }
  }
  if (validSummary && isPlainObj(summary?.distinct_executables)) {
    const de = summary.distinct_executables;
    const distinctNodeCount = (Number(de["node.exe"] ?? 0) || 0) + (Number(de["node"] ?? 0) || 0);
    if (distinctNodeCount !== nodeEvents.length) {
      errors.push(`distinct_executables node count (${distinctNodeCount}) != node_processes_seen.length (${nodeEvents.length})`);
    }
  }
  // Phase B: unconditionally require exactly 1 direct harness root node.exe record.
  if ((requireHarnessNode || isPosInt(allowedDirectNodePid)) && validSummary) {
    if (!isPosInt(allowedDirectNodePid) || !allowedHarnessNodeMatched || nodeEvents.length !== 1) {
      errors.push(
        `Phase B expected exactly 1 allowed direct harness node.exe (pid=${String(allowedDirectNodePid)}, label=${allowedDirectNodeLabel}), observed ${nodeEvents.length} (matched=${String(allowedHarnessNodeMatched)})`,
      );
    }
  }

  const sortedLauncherPids = [...launcherPids].sort((a, b) => a - b);
  const sortedPionPids = [...pionPids].sort((a, b) => a - b);
  const expectedStations = Array.isArray(spawnedStations)
    ? spawnedStations.filter((s) => s && Number.isInteger(s.pid) && s.pid > 0)
    : [];
  const launcherEvidence = expectedStations.map(({ profile = "", pid, command = "" }) => {
    const observedLauncher = launcherPids.has(pid);
    const runCmdOk = !command || isLauncherRunCommandLine(command);
    const ownedPions = observedLauncher ? sortedPionPids.filter((pp) => isDescendantOf(pp, pid)) : [];
    return {
      profile: String(profile),
      pid,
      observed_launcher: observedLauncher,
      observed_run: observedLauncher && runCmdOk,
      observed_pion_child_pids: ownedPions,
      exited_at_post_exit: kernelZeroVerified,
    };
  });

  const disallowedNode = [...packagedNodeSeen, ...unauthorizedSystemNodeSeen];
  return {
    monitor_mode: "win32_job_object", monitor_ready: Boolean(monitorReady), monitor_forced_stop: false,
    monitor_error_count: errors.length, monitor_errors: errors.slice(0, 20),
    sampling_gap_count: 0, sampling_gaps: [], degraded_snapshot_count: 0, degraded_snapshots: [],
    unresolved_image_pid_count: unresolved.length, unresolved_image_pids: unresolved.slice(0, 20),
    kernel_accounting: acct, direct_spawn_count: directSpawnCount,
    iocp_new_process_count: iocpNewCount, iocp_exit_process_count: iocpExitCount,
    iocp_abnormal_exit_count: iocpAbnCount, iocp_active_process_zero_count: activeZeroCount,
    zero_seen_after_last_new: zeroAfterLastNew, kernel_zero_verified: kernelZeroVerified,
    distinct_executables: summary?.distinct_executables ?? {},
    snapshots_taken: iocpNewCount, running_snapshots_taken: iocpNewCount, non_empty_snapshots_taken: iocpNewCount,
    empty_running_snapshots: 0, post_exit_snapshot_non_empty: kernelZeroVerified,
    launcher_pids_seen: sortedLauncherPids, launcher_run_pids_seen: sortedLauncherPids,
    pion_child_pids_seen: sortedPionPids, launcher_evidence: launcherEvidence,
    packaged_node_count: packagedNodeSeen.length, packaged_node_exec_count: packagedNodeSeen.length,
    packaged_node_processes_seen: packagedNodeSeen, system_node_count: unauthorizedSystemNodeSeen.length,
    expected_blackbox_process_start_node_count: 0, expected_blackbox_process_start_node_processes: [],
    allowed_harness_node_pid: allowedHarnessNodeMatched ? allowedDirectNodePid : null,
    unauthorized_system_node_count: unauthorizedSystemNodeSeen.length,
    unauthorized_system_node_processes: unauthorizedSystemNodeSeen,
    node_child_count: disallowedNode.length, node_children_seen: disallowedNode,
    post_exit_leftover_count: postExitLeftoverCount, post_exit_leftover_processes: postExitLeftovers,
  };
}

// Lightweight POSIX ps fallback for non-Windows local development and unit tests.
export function takePosixProcessSnapshot() {
  const at = new Date().toISOString();
  const run = spawnSync("ps", ["-axo", "pid=,ppid=,comm=,args="], { encoding: "utf8", maxBuffer: 16 * 1024 * 1024 });
  if (run.error || run.status !== 0) throw new Error(`POSIX process snapshot failed: ${run.error?.message || run.stderr}`);
  const processes = [];
  for (const raw of (run.stdout || "").split(/\r?\n/)) {
    const m = /^(\d+)\s+(\d+)\s+(\S+)\s*(.*)$/.exec(raw.trim());
    if (!m) continue;
    const cmd = m[4] || m[3];
    processes.push({ pid: Number(m[1]), ppid: Number(m[2]), name: basename(m[3]), executablePath: cmd.split(/\s+/, 1)[0] ?? m[3], commandLine: cmd });
  }
  return { at, processes };
}

export function startPosixProcessMonitor({ pollMs = 150 } = {}) {
  const snapshots = [];
  const monitorErrors = [];
  let stopping = false;
  const sample = () => {
    if (stopping) return null;
    try { const s = takePosixProcessSnapshot(); snapshots.push(s); return s; }
    catch (err) { monitorErrors.push(err instanceof Error ? err.message : String(err)); return null; }
  };
  const initial = sample();
  const monitorReady = Boolean(initial && initial.processes.length > 0);
  const ready = monitorReady ? Promise.resolve({ pollMs }) : Promise.reject(new Error(`POSIX monitor init failed: ${monitorErrors.join("; ")}`));
  const timer = setInterval(sample, pollMs);
  return {
    ready,
    async stop() {
      clearInterval(timer); sample(); stopping = true;
      return { snapshots, monitorErrors, monitorReady };
    },
  };
}

export function analyzePosixProcessSnapshots(snapshots, { launcherPath, pionBinaryPath, packagedNodePath = "", packagedMainJsPath = "", unpackedDir, spawnedStations = [], postExitSnapshot = null, monitorReady = true, monitorErrors = [] }) {
  const knownLaunchers = new Set(spawnedStations.map((s) => s?.pid).filter((p) => Number.isInteger(p) && p > 0));
  const knownDesc = new Set();
  const launcherSeen = new Set(), launcherRunSeen = new Set(), pionSeen = new Set();
  const pkgNode = new Map(), sysNode = new Map();
  const inspect = (snap) => {
    const procs = Array.isArray(snap?.processes) ? snap.processes : [];
    const kidsByP = new Map();
    for (const p of procs) {
      if (!p || !Number.isInteger(p.pid) || p.pid <= 0) continue;
      if (p.ppid > 0) { if (!kidsByP.has(p.ppid)) kidsByP.set(p.ppid, []); kidsByP.get(p.ppid).push(p); }
      const exe = p.executablePath ?? "", cmd = p.commandLine ?? "";
      if ((packagedNodePath && sameExecutablePath(exe, packagedNodePath, false)) || (packagedMainJsPath && cmd.includes(packagedMainJsPath)) || (isPathInside(exe, unpackedDir, false) && isNodeExecutableName(exe))) {
        pkgNode.set(p.pid, { pid: p.pid, executablePath: exe, commandLine: cmd });
      }
      if (sameExecutablePath(exe, launcherPath, false)) {
        knownLaunchers.add(p.pid); launcherSeen.add(p.pid);
        if (isLauncherRunCommandLine(cmd)) launcherRunSeen.add(p.pid);
      }
    }
    const q = [...knownLaunchers, ...knownDesc];
    const seen = new Set(q);
    while (q.length > 0) {
      for (const kid of kidsByP.get(q.shift()) ?? []) {
        if (seen.has(kid.pid)) continue;
        seen.add(kid.pid); knownDesc.add(kid.pid); q.push(kid.pid);
        const exe = kid.executablePath ?? "", cmd = kid.commandLine ?? "";
        if (sameExecutablePath(exe, pionBinaryPath, false) && isPionRunCommandLine(cmd)) pionSeen.add(kid.pid);
        if ((isNodeExecutableName(exe) || isNodeExecutableName(kid.name)) && !pkgNode.has(kid.pid)) {
          sysNode.set(kid.pid, { pid: kid.pid, executablePath: exe, commandLine: cmd });
        }
      }
    }
  };
  for (const s of snapshots ?? []) inspect(s);
  if (postExitSnapshot) inspect(postExitSnapshot);
  const postProcs = Array.isArray(postExitSnapshot?.processes) ? postExitSnapshot.processes : [];
  const leftovers = postProcs.filter((p) => knownLaunchers.has(p.pid) || knownDesc.has(p.pid) || isPathInside(p.executablePath ?? "", unpackedDir, false));
  const nonEmpty = (snapshots ?? []).filter((s) => (s?.processes?.length ?? 0) > 0).length + (postProcs.length > 0 ? 1 : 0);
  const sortedPion = [...pionSeen].sort((a, b) => a - b);
  return {
    monitor_mode: "posix_ps", monitor_ready: Boolean(monitorReady), monitor_forced_stop: false,
    monitor_error_count: monitorErrors.length, monitor_errors: monitorErrors.slice(0, 20),
    sampling_gap_count: 0, sampling_gaps: [], degraded_snapshot_count: 0, degraded_snapshots: [],
    unresolved_image_pid_count: 0, unresolved_image_pids: [], kernel_zero_verified: leftovers.length === 0,
    snapshots_taken: (snapshots?.length ?? 0) + (postExitSnapshot ? 1 : 0), running_snapshots_taken: snapshots?.length ?? 0,
    non_empty_snapshots_taken: nonEmpty, empty_running_snapshots: 0, post_exit_snapshot_non_empty: postProcs.length > 0,
    launcher_pids_seen: [...launcherSeen].sort((a, b) => a - b), launcher_run_pids_seen: [...launcherRunSeen].sort((a, b) => a - b),
    pion_child_pids_seen: sortedPion,
    launcher_evidence: spawnedStations.map(({ profile = "", pid }) => ({
      profile, pid, observed_launcher: launcherSeen.has(pid), observed_run: launcherRunSeen.has(pid),
      observed_pion_child_pids: sortedPion, exited_at_post_exit: postProcs.length > 0 && !leftovers.some((p) => p.pid === pid),
    })),
    packaged_node_count: pkgNode.size, packaged_node_exec_count: pkgNode.size, packaged_node_processes_seen: [...pkgNode.values()],
    system_node_count: sysNode.size, expected_blackbox_process_start_node_count: 0, expected_blackbox_process_start_node_processes: [],
    unauthorized_system_node_count: sysNode.size, unauthorized_system_node_processes: [...sysNode.values()],
    node_child_count: pkgNode.size + sysNode.size, node_children_seen: [...pkgNode.values(), ...sysNode.values()],
    post_exit_leftover_count: leftovers.length, post_exit_leftover_processes: leftovers,
  };
}

function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 1) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err && typeof err === "object" && "code" in err && err.code === "EPERM";
  }
}

function terminateProcessTree(child) {
  if (!child || child.exitCode !== null) return;
  if (process.platform === "win32" && Number.isInteger(child.pid) && child.pid > 0) {
    const res = spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore", timeout: 10_000 });
    if (res.error || (res.status !== 0 && res.status !== 128 && res.status !== 255)) {
      try { child.kill("SIGKILL"); } catch {}
    }
    return;
  }
  try {
    child.kill("SIGTERM");
  } catch {}
}

/**
 * Evaluates Phase A (Pure startup & steady idle zero-Node verification).
 * Requires strictly 0 packaged Node AND strictly 0 system Node children.
 */
export function assertPhaseAPureStartup(phaseA) {
  const errors = [];
  if (!phaseA || typeof phaseA !== "object") {
    return { ok: false, errors: ["phase_a result is missing"] };
  }
  if (phaseA.version_banner_ok !== true) {
    errors.push(`Phase A: bundled comma-station-pion --version banner invalid (${JSON.stringify(phaseA.version_banner)})`);
  }
  if (phaseA.station_json_ready !== true) {
    errors.push(`Phase A: run/station.json did not become live (${String(phaseA.station_json_reason || "timeout")})`);
  }
  if (phaseA.launcher_exited_early === true) {
    errors.push("Phase A: packaged comma-station launcher exited before steady recheck");
  }
  if (phaseA.live_after_recheck !== true) {
    errors.push("Phase A: packaged launcher and same live Pion run instance were not confirmed alive after steady idle recheck");
  }
  if (phaseA.same_pion_instance_after_recheck !== true) {
    errors.push(
      `Phase A: same live comma-station-pion run instance was not confirmed across ready and recheck frames (ready_pion_pid=${String(phaseA.ready_pion_pid)}, recheck_pion_pid=${String(phaseA.recheck_pion_pid)})`,
    );
  }
  if (!(Number.isInteger(phaseA.ready_pion_pid) && phaseA.ready_pion_pid > 0 && phaseA.recheck_pion_pid === phaseA.ready_pion_pid)) {
    errors.push(
      `Phase A: ready_pion_pid (${String(phaseA.ready_pion_pid)}) and recheck_pion_pid (${String(phaseA.recheck_pion_pid)}) must be the same positive PID`,
    );
  }
  if (phaseA.station_json_consistent !== true) {
    errors.push("Phase A: station.json metadata changed or was not verified consistent between ready and recheck");
  }
  if (phaseA.circuit_breaker_tripped !== false) {
    errors.push("Phase A: engine-circuit-breaker.json was tripped under strict pure-Pion mode");
  }

  const proof = phaseA.process_proof;
  if (!proof || typeof proof !== "object") {
    errors.push("Phase A: process_proof is missing");
  } else {
    if (proof.monitor_ready !== true) {
      errors.push("Phase A: process monitor did not complete readiness handshake before launcher spawn");
    }
    if (proof.monitor_forced_stop === true) {
      errors.push("Phase A: process monitor stalled and required forced termination");
    }
    if (proof.monitor_error_count !== 0) {
      errors.push(`Phase A: process monitor reported ${proof.monitor_error_count} error(s): ${JSON.stringify(proof.monitor_errors)}`);
    }
    if (proof.unresolved_image_pid_count > 0) {
      errors.push(`Phase A: unresolved image path for ${proof.unresolved_image_pid_count} Job Object PID(s): ${JSON.stringify(proof.unresolved_image_pids)}`);
    }
    if (proof.monitor_mode === "win32_job_object") {
      if (!(proof.iocp_new_process_count >= 1)) {
        errors.push(`Phase A: expected >= 1 Job Object process event (got ${String(proof.iocp_new_process_count)})`);
      }
      if (proof.kernel_zero_verified !== true) {
        errors.push(`Phase A: kernel zero-leftover check failed (accounting=${JSON.stringify(proof.kernel_accounting)}, active_zero=${String(proof.iocp_active_process_zero_count)})`);
      }
    } else {
      if (!(proof.non_empty_snapshots_taken >= 2)) {
        errors.push(`Phase A: expected >= 2 non-empty process snapshots (got ${String(proof.non_empty_snapshots_taken)})`);
      }
      if (proof.post_exit_snapshot_non_empty !== true) {
        errors.push("Phase A: post-exit process snapshot was empty");
      }
    }
    if (proof.packaged_node_count !== 0) {
      errors.push(`Phase A: packaged_node_count must be 0 (got ${proof.packaged_node_count}): ${JSON.stringify(proof.packaged_node_processes_seen)}`);
    }
    if (proof.unauthorized_system_node_count !== 0 || proof.system_node_count !== 0) {
      errors.push(`Phase A: system_node_count must be 0 during pure startup/idle (got ${proof.system_node_count}): ${JSON.stringify(proof.unauthorized_system_node_processes)}`);
    }
    if (proof.post_exit_leftover_count !== 0) {
      errors.push(`Phase A: detected ${proof.post_exit_leftover_count} leftover process(es) after exit: ${JSON.stringify(proof.post_exit_leftover_processes)}`);
    }
    const evidence = Array.isArray(proof.launcher_evidence) ? proof.launcher_evidence : [];
    if (evidence.length === 0) {
      errors.push("Phase A: missing launcher_evidence entry");
    } else {
      for (const ev of evidence) {
        if (!ev.observed_run) {
          errors.push(`Phase A: launcher pid=${ev.pid} was never observed executing 'run'`);
        }
        if (!Array.isArray(ev.observed_pion_child_pids) || ev.observed_pion_child_pids.length === 0) {
          errors.push(`Phase A: launcher pid=${ev.pid} never had an observed comma-station-pion child process`);
        }
        if (!ev.exited_at_post_exit) {
          errors.push(`Phase A: launcher pid=${ev.pid} did not cleanly exit before post-exit check`);
        }
      }
    }
  }
  return { ok: errors.length === 0, errors };
}

/**
 * Evaluates all hard assertions for strict installed-package pure-Pion smoke
 * (Phase A + Phase B combined).
 */
export function assertInstalledPionSmoke({
  phaseA = null,
  scoreboard,
  verifyScoreboardExitCode,
  blackboxExitCode,
  launcherPath,
  processProof,
  requirePionChildObserved = true,
  requireAllLaunchersObserved = true,
  caseInsensitive = process.platform === "win32",
}) {
  const errors = [];

  if (phaseA !== null) {
    const paEval = assertPhaseAPureStartup(phaseA);
    if (!paEval.ok) errors.push(...paEval.errors);
  }

  if (blackboxExitCode !== 0) {
    errors.push(`black-box harness exited with code ${String(blackboxExitCode)}`);
  }
  if (verifyScoreboardExitCode !== 0) {
    errors.push(`verify-scoreboard.ts exited with code ${String(verifyScoreboardExitCode)}`);
  }
  if (!scoreboard || typeof scoreboard !== "object" || Array.isArray(scoreboard)) {
    errors.push("scoreboard JSON is missing or not an object");
  } else {
    if (scoreboard.station_engine !== "pion") {
      errors.push(`station_engine must be "pion" (got ${JSON.stringify(scoreboard.station_engine)})`);
    }
    if (scoreboard.station_engine_verified !== true) {
      errors.push(
        `station_engine_verified must be true (got ${JSON.stringify(scoreboard.station_engine_verified)})`,
      );
    }
    if (scoreboard.failed !== 0) {
      errors.push(`scoreboard.failed must be 0 (got ${JSON.stringify(scoreboard.failed)})`);
    }
    if (scoreboard.skipped !== 0) {
      errors.push(`scoreboard.skipped must be 0 (got ${JSON.stringify(scoreboard.skipped)})`);
    }
    if (scoreboard.protocol_checks?.all_passed !== true) {
      errors.push(
        `scoreboard.protocol_checks.all_passed must be true (failures=${JSON.stringify(scoreboard.protocol_checks?.failures)})`,
      );
    }
    if (!Array.isArray(scoreboard.declared_methods) || scoreboard.declared_methods.length === 0) {
      errors.push("scoreboard.declared_methods must be a non-empty array");
    } else if (Array.isArray(scoreboard.methods)) {
      const declaredSet = new Set(scoreboard.declared_methods);
      const activeSet = new Set(
        scoreboard.methods
          .filter((m) => m && (m.status === "passed" || m.status === "env_gated"))
          .map((m) => m.method),
      );
      const missingInActive = [...declaredSet].filter((m) => !activeSet.has(m));
      const extraInActive = [...activeSet].filter((m) => !declaredSet.has(m));
      if (missingInActive.length > 0) {
        errors.push(`declared methods did not pass or env_gate: ${missingInActive.join(", ")}`);
      }
      if (extraInActive.length > 0) {
        errors.push(`passed/env_gated methods missing from declared_methods: ${extraInActive.join(", ")}`);
      }
    }

    const spawned = Array.isArray(scoreboard.spawned_stations) ? scoreboard.spawned_stations : [];
    if (spawned.length === 0) {
      errors.push("scoreboard.spawned_stations must be non-empty");
    } else {
      const normLauncher = normalizeCmpPath(launcherPath, caseInsensitive);
      for (const entry of spawned) {
        const cmd = typeof entry?.command === "string" ? entry.command : "";
        const normCmd = normalizeCmpPath(cmd, caseInsensitive);
        if (normCmd !== normLauncher && !normCmd.startsWith(`${normLauncher} `)) {
          errors.push(
            `spawned station ${String(entry?.profile ?? "<unknown>")} did not use packaged launcher ${launcherPath} (got ${cmd})`,
          );
        }
      }
    }
  }

  if (!processProof || typeof processProof !== "object") {
    errors.push("Phase B: process_proof is missing");
  } else {
    if (processProof.monitor_ready !== true) {
      errors.push("Phase B: process monitor did not complete readiness handshake before launcher spawn");
    }
    if (processProof.monitor_forced_stop === true) {
      errors.push("Phase B: process monitor stalled and required forced termination");
    }
    if (processProof.monitor_error_count !== 0) {
      errors.push(
        `Phase B: process monitor reported ${processProof.monitor_error_count} error(s): ${JSON.stringify(processProof.monitor_errors)}`,
      );
    }
    if (processProof.unresolved_image_pid_count > 0) {
      errors.push(
        `Phase B: unresolved image path for ${processProof.unresolved_image_pid_count} Job Object PID(s): ${JSON.stringify(processProof.unresolved_image_pids)}`,
      );
    }
    if (processProof.monitor_mode === "win32_job_object") {
      if (!(processProof.iocp_new_process_count >= 1)) {
        errors.push(`Phase B: expected >= 1 Job Object process event (got ${String(processProof.iocp_new_process_count)})`);
      }
      if (processProof.kernel_zero_verified !== true) {
        errors.push(
          `Phase B: kernel zero-leftover check failed (accounting=${JSON.stringify(processProof.kernel_accounting)}, active_zero=${String(processProof.iocp_active_process_zero_count)})`,
        );
      }
    } else {
      if (!(processProof.non_empty_snapshots_taken >= 2)) {
        errors.push(
          `Phase B: expected >= 2 non-empty real OS process tree snapshots (got ${String(processProof.non_empty_snapshots_taken)})`,
        );
      }
      if (processProof.post_exit_snapshot_non_empty !== true) {
        errors.push("Phase B: post-exit process snapshot was empty");
      }
    }
    if (processProof.packaged_node_count !== 0 || processProof.packaged_node_exec_count !== 0) {
      errors.push(
        `Phase B: detected ${processProof.packaged_node_count} execution(s) of packaged node/main.js: ${JSON.stringify(processProof.packaged_node_processes_seen)}`,
      );
    }
    if (processProof.system_node_count !== 0) {
      errors.push(`Phase B: system_node_count must be 0 (got ${processProof.system_node_count})`);
    }
    if (processProof.unauthorized_system_node_count !== 0) {
      errors.push(
        `Phase B: detected ${processProof.unauthorized_system_node_count} unauthorized system node.exe child process(es): ${JSON.stringify(processProof.unauthorized_system_node_processes)}`,
      );
    }
    if (processProof.node_child_count !== 0) {
      errors.push(
        `Phase B: detected ${processProof.node_child_count} disallowed node.exe child process(es): ${JSON.stringify(processProof.node_children_seen)}`,
      );
    }
    if (processProof.post_exit_leftover_count !== 0) {
      errors.push(
        `Phase B: detected ${processProof.post_exit_leftover_count} leftover unpacked process(es) after exit: ${JSON.stringify(processProof.post_exit_leftover_processes)}`,
      );
    }
    if (
      requirePionChildObserved &&
      (!Array.isArray(processProof.pion_child_pids_seen) || processProof.pion_child_pids_seen.length === 0)
    ) {
      errors.push("Phase B: process monitor never observed packaged comma-station-pion executable running");
    }

    if (requireAllLaunchersObserved && Array.isArray(scoreboard?.spawned_stations) && scoreboard.spawned_stations.length > 0) {
      const evidenceByPid = new Map(
        (Array.isArray(processProof.launcher_evidence) ? processProof.launcher_evidence : []).map((e) => [e.pid, e]),
      );
      for (const entry of scoreboard.spawned_stations) {
        const pid = entry?.pid;
        const profile = String(entry?.profile ?? "<unknown>");
        const ev = evidenceByPid.get(pid);
        if (!ev) {
          errors.push(`Phase B: missing process-tree evidence for spawned launcher ${profile} (pid=${String(pid)})`);
          continue;
        }
        if (!ev.observed_run) {
          errors.push(
            `Phase B: spawned launcher ${profile} (pid=${String(pid)}) was never observed executing 'run'`,
          );
        }
        if (requirePionChildObserved && (!Array.isArray(ev.observed_pion_child_pids) || ev.observed_pion_child_pids.length === 0)) {
          errors.push(
            `Phase B: spawned launcher ${profile} (pid=${String(pid)}) never had an observed comma-station-pion child process`,
          );
        }
        if (!ev.exited_at_post_exit) {
          errors.push(
            `Phase B: spawned launcher ${profile} (pid=${String(pid)}) was not confirmed exited in post-exit check`,
          );
        }
      }
    }
  }

  return { ok: errors.length === 0, errors };
}

function summarizeScoreboard(sb) {
  if (!sb || typeof sb !== "object") return null;
  return {
    schema_version: sb.schema_version ?? null,
    station_engine: sb.station_engine ?? null,
    station_engine_verified: sb.station_engine_verified ?? false,
    declared_supported_count: sb.declared_supported_count ?? null,
    declared_runnable_count: sb.declared_runnable_count ?? null,
    declared_methods: Array.isArray(sb.declared_methods) ? sb.declared_methods : [],
    total: sb.total ?? null,
    executed: sb.executed ?? null,
    passed: sb.passed ?? null,
    env_gated: sb.env_gated ?? null,
    unsupported: sb.unsupported ?? null,
    failed: sb.failed ?? null,
    skipped: sb.skipped ?? null,
    contract_verified: sb.contract_verified ?? null,
    protocol_all_passed: sb.protocol_checks?.all_passed ?? false,
  };
}

/**
 * Phase A: Pure startup & steady idle verification (no `process_start`).
 * Strictly proves packaged_node_count === 0 AND system_node_count === 0.
 */
export async function runPhaseAPureStartup({
  layout,
  unpackedDir,
  workRoot,
  childEnv,
  pollMs = 150,
  timeoutMs = 30_000,
  holdMs = 500,
  now = Date.now,
  useJobObject = process.platform === "win32",
  jobMonitorFactory = startWinJobMonitor,
  takeSnapshot = takePosixProcessSnapshot,
  monitorFactory = startPosixProcessMonitor,
}) {
  let coldStartVersionMs = 0;
  let versionBanner = "";
  let versionBannerOk = false;

  const phaseADataDir = join(workRoot, "phase-a-data");
  mkdirSync(phaseADataDir, { recursive: true });
  const stationJsonPath = join(phaseADataDir, "run", "station.json");
  const breakerJsonPath = join(phaseADataDir, "run", "engine-circuit-breaker.json");

  let launcherPid = 0;
  let stationJsonReady = false;
  let phaseAReadyMs = null;
  let stationJsonReason = "";
  let stationJsonData = null;
  let launcherExitedEarly = false;
  let liveAfterRecheck = false;
  let readyPionPid = 0;
  let recheckPionPid = 0;
  let samePionInstance = false;
  let stationJsonConsistent = false;
  let processProof = null;
  let monitorErrors = [];
  let rawSnapshots = [];
  let postExitSnapshot = null;

  if (useJobObject) {
    const monitor = jobMonitorFactory();
    let monitorReady = false;
    let readyLauncherTs = null;
    let readyPion = null;
    let expectedDirectSpawns = 0;
    const directPids = [];
    try {
      await monitor.ready;
      monitorReady = true;

      // P1-5: Run --version probe inside the same Job Object for full Phase A zero-Node coverage.
      const verStartPerf = performance.now();
      const verRes = await monitor.spawn({
        exe: layout.pion_binary_path,
        args: ["--version"],
        cwd: workRoot,
        env: childEnv,
        capture: true,
        timeout_ms: 15_000,
        label: "phase-a-version",
      });
      expectedDirectSpawns += 1;
      if (Number.isInteger(verRes.pid) && verRes.pid > 0) directPids.push(verRes.pid);
      coldStartVersionMs = Math.max(0, Math.round(performance.now() - verStartPerf));
      versionBanner = String(verRes.stdout ?? "").trim();
      versionBannerOk = !verRes.error && verRes.exit_code === 0 && PION_VERSION_BANNER_RE.test(versionBanner);

      const launchStartMs = now();
      const launchStartPerf = performance.now();
      const spawned = await monitor.spawn({
        exe: layout.launcher_path,
        args: ["run", "--app", layout.station_app_dir, "--port", "0", "--data", phaseADataDir],
        cwd: workRoot,
        env: childEnv,
        label: "phase-a-launcher",
      });
      expectedDirectSpawns += 1;
      launcherPid = spawned.pid ?? 0;
      if (launcherPid > 0) directPids.push(launcherPid);

      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        const live = await monitor.liveSnapshot();
        if (Array.isArray(live.errors) && live.errors.length > 0) {
          monitorErrors.push(...live.errors);
          stationJsonReason = live.errors[0];
          break;
        }
        const liveProcs = Array.isArray(live.live_processes) ? live.live_processes : [];
        const launcherLive = liveProcs.find((p) => p.pid === launcherPid);
        const pionLive = liveProcs.find(
          (p) =>
            sameExecutablePath(p.image_path, layout.pion_binary_path, true) &&
            (!Number.isInteger(p.ppid) || p.ppid <= 0 || p.ppid === launcherPid),
        );
        if (existsSync(stationJsonPath) && launcherLive && pionLive) {
          try {
            const parsed = JSON.parse(readFileSync(stationJsonPath, "utf8").replace(/^\uFEFF/, ""));
            const check = validateLiveStationJson(parsed, { expectedPid: launcherPid, launchStartMs, nowMs: now() });
            if (check.ok) {
              stationJsonReady = true;
              phaseAReadyMs = Math.max(0, Math.round(performance.now() - launchStartPerf));
              stationJsonData = check;
              readyLauncherTs = launcherLive.ts_ms;
              readyPion = { pid: pionLive.pid, ts_ms: pionLive.ts_ms };
              readyPionPid = pionLive.pid;
              stationJsonReason = "";
              break;
            }
            stationJsonReason = check.reason;
          } catch (err) {
            stationJsonReason = err instanceof Error ? err.message : String(err);
          }
        } else if (live.kernel_accounting && live.kernel_accounting.active_processes === 0) {
          launcherExitedEarly = true;
          stationJsonReason = "launcher exited early before station.json became ready";
          break;
        }
        await new Promise((r) => setTimeout(r, 150));
      }

      if (stationJsonReady && readyPion) {
        await new Promise((r) => setTimeout(r, Math.max(250, holdMs)));
        const live2 = await monitor.liveSnapshot();
        if (Array.isArray(live2.errors) && live2.errors.length > 0) {
          monitorErrors.push(...live2.errors);
          stationJsonReason = live2.errors[0];
        } else if (existsSync(stationJsonPath)) {
          try {
            const parsed2 = JSON.parse(readFileSync(stationJsonPath, "utf8").replace(/^\uFEFF/, ""));
            const check2 = validateLiveStationJson(parsed2, { expectedPid: launcherPid, launchStartMs, nowMs: now() });
            stationJsonConsistent =
              check2.ok &&
              stationJsonData.pid === check2.pid &&
              stationJsonData.startedAt === check2.startedAt &&
              stationJsonData.version === check2.version;
            const liveProcs2 = Array.isArray(live2.live_processes) ? live2.live_processes : [];
            const liveDirectPids2 = Array.isArray(live2.live_direct_pids) ? live2.live_direct_pids : [];
            const launcherStillLive =
              liveProcs2.some((p) => p.pid === launcherPid && p.ts_ms === readyLauncherTs) &&
              liveDirectPids2.includes(launcherPid);
            const matched = liveProcs2.find(
              (p) =>
                p.pid === readyPion.pid &&
                p.ts_ms === readyPion.ts_ms &&
                sameExecutablePath(p.image_path, layout.pion_binary_path, true),
            );
            const activeEnough = (live2.kernel_accounting?.active_processes ?? 0) >= 2;
            samePionInstance = Boolean(matched);
            recheckPionPid = matched
              ? matched.pid
              : (liveProcs2.find((p) => sameExecutablePath(p.image_path, layout.pion_binary_path, true))?.pid ?? 0);
            liveAfterRecheck = stationJsonConsistent && launcherStillLive && samePionInstance && activeEnough;
            if (!liveAfterRecheck) {
              stationJsonReason = !stationJsonConsistent
                ? "station.json changed or became invalid during steady idle recheck"
                : !launcherStillLive
                  ? `launcher pid=${launcherPid} did not remain live during recheck`
                  : !activeEnough
                    ? `expected ActiveProcesses >= 2 during recheck (got ${String(live2.kernel_accounting?.active_processes)})`
                    : `comma-station-pion instance changed during recheck (ready=${readyPionPid}, recheck=${recheckPionPid})`;
            }
          } catch (err) {
            stationJsonReason = err instanceof Error ? err.message : String(err);
          }
        } else {
          launcherExitedEarly = true;
          stationJsonReason = "station.json disappeared during steady idle recheck";
        }
      }
    } catch (err) {
      monitorErrors.push(err instanceof Error ? err.message : String(err));
    } finally {
      if (launcherPid > 0) {
        try {
          await monitor.terminate(launcherPid);
        } catch (err) {
          monitorErrors.push(err instanceof Error ? err.message : String(err));
        }
      }
      const done = await monitor.finish(5000);
      monitorReady = monitorReady || done.monitorReady;
      monitorErrors = [...monitorErrors, ...done.monitorErrors];
      processProof = analyzeWinJobSummary(done.summary, {
        launcherPath: layout.launcher_path,
        pionBinaryPath: layout.pion_binary_path,
        packagedNodePath: layout.packaged_node_path,
        unpackedDir,
        spawnedStations: launcherPid > 0 ? [{ profile: "phase_a_idle", pid: launcherPid }] : [],
        expectedDirectSpawnCount: expectedDirectSpawns,
        expectedDirectPids: directPids,
        allowedDirectNodePid: null,
        monitorReady,
        monitorErrors,
      });
    }
  } else {
    const verStartPerf = performance.now();
    const verRun = spawnSync(layout.pion_binary_path, ["--version"], {
      env: childEnv,
      encoding: "utf8",
      timeout: 15_000,
    });
    coldStartVersionMs = Math.max(0, Math.round(performance.now() - verStartPerf));
    versionBanner = String(verRun.stdout ?? "").trim();
    versionBannerOk = verRun.status === 0 && PION_VERSION_BANNER_RE.test(versionBanner);
    const monitor = monitorFactory({ pollMs });
    let monitorReady = false;
    let child = null;
    try {
      await monitor.ready;
      monitorReady = true;
      const launchStartMs = Date.now();
      const launchStartPerf = performance.now();
      child = spawn(
        layout.launcher_path,
        ["run", "--app", layout.station_app_dir, "--port", "0", "--data", phaseADataDir],
        { cwd: workRoot, env: childEnv, stdio: ["ignore", "pipe", "pipe"] },
      );
      launcherPid = child.pid ?? 0;
      let exited = false;
      child.stdout?.resume();
      child.stderr?.resume();
      child.once("exit", () => { exited = true; });
      const findPion = (snap) =>
        (snap?.processes ?? []).find(
          (p) => sameExecutablePath(p.executablePath ?? "", layout.pion_binary_path, false) && isPionRunCommandLine(p.commandLine ?? ""),
        );
      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        if (existsSync(stationJsonPath) && !exited && pidAlive(launcherPid)) {
          try {
            const parsed = JSON.parse(readFileSync(stationJsonPath, "utf8").replace(/^\uFEFF/, ""));
            const check = validateLiveStationJson(parsed, { expectedPid: launcherPid, launchStartMs });
            const pion = findPion(takeSnapshot());
            if (check.ok && pion) {
              stationJsonReady = true;
              phaseAReadyMs = Math.max(0, Math.round(performance.now() - launchStartPerf));
              stationJsonData = check;
              readyPionPid = pion.pid;
              break;
            }
          } catch {}
        }
        if (exited) { launcherExitedEarly = true; break; }
        await new Promise((r) => setTimeout(r, 150));
      }
      if (stationJsonReady) {
        await new Promise((r) => setTimeout(r, Math.max(250, holdMs)));
        if (!exited && pidAlive(launcherPid) && existsSync(stationJsonPath)) {
          const parsed2 = JSON.parse(readFileSync(stationJsonPath, "utf8").replace(/^\uFEFF/, ""));
          const check2 = validateLiveStationJson(parsed2, { expectedPid: launcherPid, launchStartMs });
          const pion2 = findPion(takeSnapshot());
          stationJsonConsistent = check2.ok && check2.pid === stationJsonData.pid && check2.startedAt === stationJsonData.startedAt && check2.version === stationJsonData.version;
          recheckPionPid = pion2?.pid ?? 0;
          samePionInstance = readyPionPid > 0 && recheckPionPid === readyPionPid;
          liveAfterRecheck = stationJsonConsistent && samePionInstance;
        }
      }
    } catch (err) {
      monitorErrors.push(err instanceof Error ? err.message : String(err));
    } finally {
      if (child && child.exitCode === null) {
        terminateProcessTree(child);
        await new Promise((res) => { const t = setTimeout(res, 5000); child.once("exit", () => { clearTimeout(t); res(); }); });
      }
      const stopped = await monitor.stop();
      rawSnapshots = stopped.snapshots;
      monitorErrors = [...monitorErrors, ...stopped.monitorErrors];
      monitorReady = monitorReady || stopped.monitorReady;
    }
    postExitSnapshot = takeSnapshot();
    processProof = analyzePosixProcessSnapshots(rawSnapshots, {
      launcherPath: layout.launcher_path,
      pionBinaryPath: layout.pion_binary_path,
      packagedNodePath: layout.packaged_node_path,
      packagedMainJsPath: layout.packaged_main_js_path,
      unpackedDir,
      spawnedStations: launcherPid > 0 ? [{ profile: "phase_a_idle", pid: launcherPid }] : [],
      postExitSnapshot,
      monitorReady,
      monitorErrors,
    });
  }

  const circuitBreakerTripped = existsSync(breakerJsonPath);
  const phaseAResult = {
    ok: false,
    version_banner_ok: versionBannerOk,
    version_banner: versionBanner,
    cold_start_version_ms: coldStartVersionMs,
    phase_a_ready_ms: phaseAReadyMs,
    launcher_pid: launcherPid,
    ready_pion_pid: readyPionPid,
    recheck_pion_pid: recheckPionPid,
    same_pion_instance_after_recheck: samePionInstance,
    station_json_consistent: stationJsonConsistent,
    station_json_ready: stationJsonReady,
    station_json: stationJsonData,
    station_json_reason: stationJsonReason,
    launcher_exited_early: launcherExitedEarly,
    live_after_recheck: liveAfterRecheck,
    circuit_breaker_tripped: circuitBreakerTripped,
    process_proof: processProof,
    errors: [],
  };
  const evalA = assertPhaseAPureStartup(phaseAResult);
  phaseAResult.ok = evalA.ok;
  phaseAResult.errors = evalA.errors;

  return { phaseA: phaseAResult, rawSnapshots, postExitSnapshot, monitorErrors };
}

export function resolveNonNodeEchoCommand() {
  for (const name of ["python", "python3", "pwsh", "powershell"]) {
    const python = name.startsWith("python");
    const flags = python ? ["-I", "-u", "-c"] : ["-NoProfile", "-NonInteractive", "-Command"];
    const probe = python ? "import sys; print(sys.executable)" : "[Diagnostics.Process]::GetCurrentProcess().MainModule.FileName";
    const options = { timeout: 5000, encoding: "utf8", windowsHide: true };
    const path = spawnSync(name, [...flags, probe], options);
    const command = path.stdout?.trim();
    if (path.status !== 0 || !command || !isAbsolute(command) || isNodeExecutableName(command)) continue;
    const script = python
      ? "import sys\nprint('ready-line')\nfor line in sys.stdin: print('echo:' + line.rstrip('\\r\\n'))"
      : "[Console]::Out.WriteLine('ready-line'); while ($null -ne ($l = [Console]::In.ReadLine())) { [Console]::Out.WriteLine('echo:' + $l); [Console]::Out.Flush() }";
    const args = [...flags, script];
    const check = spawnSync(command, args, { ...options, input: "ping-stdin\n" });
    if (check.status === 0 && check.stdout.replaceAll("\r", "").trim() === "ready-line\necho:ping-stdin") {
      return { command, args };
    }
  }
  throw new Error("No working Python or PowerShell echo command");
}

export function verifyEnrollment(body, origin, id) {
  assert.equal(body.token, "smoke");
  assert.equal(body.station, id);
  assert.match(body.signature, /^[0-9a-f]{128}$/);
  const key = createPublicKey({
    format: "jwk",
    key: { kty: "OKP", crv: "Ed25519", x: Buffer.from(id, "hex").toString("base64url") },
  });
  const message = Buffer.from(`stillfail-station-enroll-v1:${origin}:smoke:${id}`);
  assert(verify(null, message, key, Buffer.from(body.signature, "hex")), "Invalid enrollment signature");
}

export function checkCodeAct(stdout, direct = false) {
  const reply = JSON.parse(stdout);
  if (direct) assert.equal(reply.type, "done");
  assert.equal(reply.ok, true);
  assert.deepEqual(reply.result, direct ? ["undefined", "undefined", 42] : 42);
}

async function exerciseInstalledCli(layout, data, env, pids, passed, runChild = null) {
  const runner = layout.packaged_runner_path;
  assert(runner, "Missing packaged comma-runner");
  const flags = ["--app", layout.station_app_dir, "--data", data];
  const execute = runChild ?? ((file, args, extra = {}, input = "") => new Promise((resolveOutput, reject) => {
    const child = spawn(file, args, {
      env: { ...env, ...extra }, windowsHide: true,
      stdio: [input ? "pipe" : "ignore", "pipe", "pipe"],
    });
    if (child.pid) pids.push(child.pid);
    let stdout = "";
    let stderr = "";
    let failure;
    const timer = setTimeout(() => {
      failure = "timed out after 20s";
      terminateProcessTree(child);
    }, 20000);
    child.on("error", (error) => { failure ??= error.message; });
    child.stdout.setEncoding("utf8").on("data", (chunk) => {
      if (stdout.length + chunk.length <= 1024 * 1024) stdout += chunk;
      else if (!failure) {
        failure = "stdout exceeded 1 MiB";
        terminateProcessTree(child);
      }
    });
    child.stderr.setEncoding("utf8").on("data", (chunk) => {
      stderr = (stderr + chunk).slice(-8192);
    });
    // Wait for close even if the runner exits before consuming its input.
    child.once("close", (code, signal) => {
      clearTimeout(timer);
      if (failure || code !== 0) {
        reject(new Error(`${basename(file)} exited ${code ?? signal}: ${failure ?? ""} ${stderr.trim()}`));
      } else {
        resolveOutput(stdout.trim());
      }
    });
    if (input) {
      child.stdin.on("error", (error) => {
        if (error.code !== "EPIPE" && error.code !== "EOF") failure ??= error.message;
      });
      child.stdin.end(input);
    }
  }));
  const cli = (args, extra) => execute(layout.launcher_path, [...flags, ...args], extra);
  const id = await cli(["id"]);
  assert.match(id, /^[0-9a-f]{64}$/);
  assert.equal(await cli(["id"]), id);
  assert.equal(statSync(join(data, "mesh", "secret.key")).size, 32);
  passed.push("id");

  const channel = await cli(["channel"]);
  assert.match(channel, /^(stable|beta)$/);
  const next = channel === "beta" ? "stable" : "beta";
  await cli(["channel", next]);
  assert.equal(await cli(["channel"]), next);
  await cli(["channel", channel]);
  assert.equal(await cli(["channel"]), channel);
  passed.push("channel");
  assert.equal(JSON.parse(await cli(["status", "--json"])).running, false);
  passed.push("status");

  let enrolled = false;
  let stubError;
  const server = createServer(async (req, res) => {
    try {
      assert.equal(req.method, "POST");
      let raw = "";
      for await (const chunk of req) raw += chunk;
      const body = JSON.parse(raw);
      res.setHeader("Content-Type", "application/json");
      if (req.url === "/v1/stations/enroll") {
        verifyEnrollment(body, origin, id);
        enrolled = true;
        res.end(JSON.stringify({ workspace: "smoke", workspace_name: "Smoke", name: "station" }));
      } else {
        assert.equal(req.url, "/mcp");
        assert.equal(body.method, "tools/call");
        assert.equal(body.params.name, "salix_tools");
        const content = [{ type: "text", text: '[{"name":"smoke"}]' }];
        res.end(JSON.stringify({ jsonrpc: "2.0", id: body.id, result: { content } }));
      }
    } catch (error) {
      stubError = error;
      res.writeHead(400).end();
    }
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const origin = `http://127.0.0.1:${server.address().port}`;
  try {
    await cli(["enroll", origin, "smoke"]);
    assert(enrolled);
    const cloud = JSON.parse(readFileSync(join(data, "mesh", "cloud.json"), "utf8"));
    assert.equal(cloud.station, id);
    assert.equal(cloud.origin, origin);
    passed.push("enroll");
    const tools = await cli(["comma-client", "tools"], {
      COMMA_STATION_MCP_URL: origin + "/mcp", COMMA_STATION_MCP_TOKEN: "smoke",
    });
    assert.deepEqual(JSON.parse(tools), [{ name: "smoke" }]);
    passed.push("comma-client tools");
    checkCodeAct(await cli(["comma-client", "run", "--code", "return 6 * 7;"], {
      COMMA_CLIENT_CONTROL_URL: origin, COMMA_CLIENT_CONTROL_TOKEN: "smoke",
    }));
    passed.push("comma-client run");
  } catch (error) {
    throw stubError ?? error;
  } finally {
    server.close();
    server.closeAllConnections();
  }
  const status = JSON.parse(await cli(["computer-use", "status"]));
  assert(status && typeof status === "object" && !Array.isArray(status));
  passed.push("computer-use status");
  const init = { type: "init", mode: "browser", timeoutMs: 5000,
    code: "return [typeof process, typeof require, 6 * 7];" };
  checkCodeAct(await execute(runner, ["--code-act"], {}, JSON.stringify(init) + "\n"), true);
  passed.push("runner --code-act");
}

async function runPhaseC(layout, workRoot, unpackedDir, childEnv, pollMs) {
  const data = mkdtempSync(join(workRoot, "phase-c-"));
  const env = { ...childEnv, COMMA_STATION_NODE: "", COMMA_STATION_DATA: data,
    COMMA_RUNNER_BIN: layout.packaged_runner_path, COMMA_STATION_RUNNER: layout.packaged_runner_path };
  for (const key of Object.keys(env)) {
    if (/^(COMMA_CLIENT_|COMMA_STATION_MCP_|COMMA_QCC_|SALIX_CONNECTOR_|COMMA_STATION_CONFIG$|EMBER_CONFIG$)/i.test(key)) delete env[key];
  }
  const pids = [];
  const passed = [];
  const errors = [];
  let proof;

  if (process.platform === "win32") {
    const monitor = startWinJobMonitor();
    let done;
    let directSpawnRequests = 0;
    try {
      await monitor.ready;
      const runChild = async (file, args, extra = {}, input = "") => {
        directSpawnRequests += 1;
        const res = await monitor.spawn({
          exe: file, args, env: { ...env, ...extra }, input, capture: true, timeout_ms: 20_000, label: basename(file),
        });
        if (Number.isInteger(res.pid) && res.pid > 0) pids.push(res.pid);
        if (res.error || res.exit_code !== 0) {
          throw new Error(`${basename(file)} exited ${res.exit_code}: ${res.error ?? ""} ${(res.stderr ?? "").trim()}`);
        }
        return String(res.stdout ?? "").trim();
      };
      await exerciseInstalledCli(layout, data, env, pids, passed, runChild);
    } catch (error) {
      errors.push(error instanceof Error ? error.message : String(error));
    } finally {
      done = await monitor.finish(5000);
    }
    proof = analyzeWinJobSummary(done.summary, {
      launcherPath: layout.launcher_path, pionBinaryPath: layout.pion_binary_path,
      packagedNodePath: layout.packaged_node_path, unpackedDir,
      spawnedStations: pids.map((pid) => ({ profile: "phase_c", pid })),
      expectedDirectSpawnCount: directSpawnRequests,
      expectedDirectPids: pids,
      allowedDirectNodePid: null, monitorReady: done.monitorReady, monitorErrors: done.monitorErrors,
    });
    if (directSpawnRequests === 0 || !proof.monitor_ready || proof.monitor_error_count || proof.unresolved_image_pid_count ||
        !proof.kernel_zero_verified || proof.post_exit_leftover_count) {
      errors.push("Incomplete CLI Job Object evidence or surviving processes");
    }
  } else {
    const monitor = startPosixProcessMonitor({ pollMs });
    let stopped;
    try {
      await monitor.ready;
      await exerciseInstalledCli(layout, data, env, pids, passed);
    } catch (error) {
      errors.push(error instanceof Error ? error.message : String(error));
    } finally {
      stopped = await monitor.stop();
    }
    proof = analyzePosixProcessSnapshots(stopped.snapshots, {
      ...stopped, launcherPath: layout.launcher_path, pionBinaryPath: layout.pion_binary_path,
      packagedNodePath: layout.packaged_node_path, packagedMainJsPath: layout.packaged_main_js_path,
      unpackedDir, spawnedStations: pids.map((pid) => ({ profile: "phase_c", pid })),
      postExitSnapshot: takePosixProcessSnapshot(),
    });
    if (!proof.monitor_ready || proof.monitor_error_count || !proof.running_snapshots_taken ||
        !proof.post_exit_snapshot_non_empty || proof.post_exit_leftover_count) {
      errors.push("Incomplete CLI process evidence or surviving processes");
    }
  }
  if (proof.packaged_node_count !== 0 || proof.unauthorized_system_node_count !== 0 || proof.system_node_count !== 0) {
    errors.push("Detected Node during installed CLI checks");
  }
  return { ok: errors.length === 0, passed, errors, process_proof: proof };
}

/**
 * Full end-to-end installed-package strict Pion smoke runner (Phase A + Phase B + Phase C).
 */
export async function runInstalledPionSmoke(options) {
  const mode = options.mode || "strict";
  if (!VALID_SMOKE_MODES.includes(mode)) {
    throw new Error(`--mode must be one of ${VALID_SMOKE_MODES.join("|")} (got ${String(mode)})`);
  }
  const expectedCommit = typeof options.expectedCommit === "string" ? options.expectedCommit.trim().toLowerCase() : "";
  const repoRoot = resolve(options.repoRoot ?? DEFAULT_REPO_ROOT);
  const workRoot = mkdtempSync(join(tmpdir(), "comma-installed-pion-smoke-"));
  const outDir = resolve(options.outDir || join(workRoot, "out"));
  mkdirSync(outDir, { recursive: true });

  const reportPath = join(outDir, "installed-pion-smoke-report.json");
  const scoreboardPath = join(outDir, "blackbox-scoreboard.json");
  const blackboxLogPath = join(outDir, "blackbox-run.log");
  const snapshotsPath = join(outDir, "process-tree-snapshots.json");

  const report = {
    schema_version: 2,
    ok: false,
    mode,
    started_at: new Date().toISOString(),
    finished_at: "",
    platform: process.platform,
    arch: process.arch,
    feed_url: options.packagePath ? "" : options.feedUrl,
    expected_commit: expectedCommit,
    commit_verified: false,
    pure_bundle_check: null,
    strict_env: {
      mode,
      COMMA_STATION_ENGINE: mode === "strict" ? "pion" : null,
      COMMA_STATION_ENGINE_STRICT: mode === "strict" ? "1" : null,
      COMMA_DESKTOP_CHANNEL: null,
      COMMA_STATION_PION: null,
      COMMA_STATION_NODE: null,
    },
    package: null,
    station_cmd: "",
    phase_a: null,
    phase_b: null,
    phase_c: null,
    blackbox: { exit_code: null },
    verify_scoreboard: { exit_code: null, output: "" },
    scoreboard_summary: null,
    process_proof: null,
    errors: [],
  };

  let rawSnapshotsA = [];
  let postExitSnapshotA = null;
  let monitorErrorsA = [];
  let rawSnapshotsB = [];
  let postExitSnapshotB = null;
  let monitorErrorsB = [];

  try {
    // 1. Resolve & verify package (feed download OR pre-downloaded local file)
    let archivePath;
    let pkgMeta;
    if (options.packagePath) {
      archivePath = resolve(options.packagePath);
      if (!existsSync(archivePath)) throw new Error(`package file does not exist: ${archivePath}`);
      const actualSha = sha256File(archivePath);
      if (options.expectedSha256 && actualSha !== options.expectedSha256.toLowerCase()) {
        throw new Error(
          `package SHA-256 mismatch: got ${actualSha}, expected ${options.expectedSha256.toLowerCase()}`,
        );
      }
      pkgMeta = {
        feed_kind: "local",
        version: "",
        file_name: basename(archivePath),
        sha256: actualSha,
        size: statSync(archivePath).size,
        download_url: "",
      };
    } else {
      const feedAsset = await fetchFeedAsset(options.feedUrl);
      const wantSha = (options.expectedSha256 || feedAsset.sha256).toLowerCase();
      if (options.expectedSha256 && wantSha !== feedAsset.sha256) {
        throw new Error(
          `--expected-sha256 (${wantSha}) disagrees with feed SHA-256 (${feedAsset.sha256})`,
        );
      }
      const dlDest = join(workRoot, "download", feedAsset.file_name);
      const downloaded = await downloadAndVerifyPackage(
        feedAsset.download_url,
        dlDest,
        wantSha,
        feedAsset.size,
      );
      archivePath = downloaded.path;
      pkgMeta = feedAsset;
    }

    // 2. Unpack real package layout & read build.json
    const unpackedDir = join(workRoot, "unpacked");
    extractArchiveSafely(archivePath, unpackedDir);
    const layout = locateInstalledPackageLayout(unpackedDir);
    if (pkgMeta.version && layout.build.version && pkgMeta.version !== layout.build.version) {
      throw new Error(
        `package version mismatch: feed says ${pkgMeta.version} but build.json says ${layout.build.version}`,
      );
    }

    const commitCheck = assertExpectedCommit(layout.build.commit, expectedCommit);
    report.commit_verified = commitCheck.verified;

    if (mode === "pure") {
      const pureCheck = assertPurePionPackageLayout(layout.station_app_dir);
      report.pure_bundle_check = pureCheck;
      if (!pureCheck.ok) {
        throw new Error(
          `pure mode requires all 5 legacy Node artifacts to be absent; still present: ${pureCheck.present_legacy_files.join(", ")}`,
        );
      }
    }

    report.package = {
      version: layout.build.version || pkgMeta.version,
      version_code: layout.build.versionCode,
      commit: layout.build.commit,
      channel: layout.build.channel,
      identity: layout.build.identity,
      file_name: pkgMeta.file_name,
      sha256: pkgMeta.sha256,
      size: pkgMeta.size,
      download_url: pkgMeta.download_url,
      launcher_path: layout.launcher_path,
      pion_binary_path: layout.pion_binary_path,
      station_app_dir: layout.station_app_dir,
    };

    const stationCmd = buildInstalledLauncherStationCmd(layout.launcher_path, layout.station_app_dir);
    report.station_cmd = stationCmd;

    // 3. Prepare mode-specific child environment (no COMMA_STATION_PION / COMMA_STATION_NODE overrides)
    const { childEnv, envReport } = buildSmokeChildEnv({ mode, baseEnv: process.env, layout });
    report.strict_env = envReport;

    // 4. Phase A: Pure startup & steady idle zero-Node verification (packaged=0 AND system=0)
    const phaseARun = await runPhaseAPureStartup({
      layout,
      unpackedDir,
      workRoot,
      childEnv,
      pollMs: options.pollMs ?? 150,
      timeoutMs: options.phaseATimeoutMs ?? 30_000,
      holdMs: options.phaseAHoldMs ?? 500,
    });
    report.phase_a = phaseARun.phaseA;
    rawSnapshotsA = phaseARun.rawSnapshots;
    postExitSnapshotA = phaseARun.postExitSnapshot;
    monitorErrorsA = phaseARun.monitorErrors;

    // 5. Phase B: Run 57-method black-box harness after confirming monitor readiness
    const runTsPath = join(repoRoot, "systems", "station", "test", "blackbox", "run.ts");
    const verifyTsPath = join(repoRoot, "systems", "station", "test", "blackbox", "verify-scoreboard.ts");
    if (!existsSync(runTsPath) || !existsSync(verifyTsPath)) {
      throw new Error(`black-box harness scripts not found under ${repoRoot}`);
    }

    const echo = resolveNonNodeEchoCommand();
    const blackboxArgs = [
      runTsPath,
      "--station-cmd",
      stationCmd,
      "--process-echo-json",
      JSON.stringify(echo),
      "--allow-unsupported",
      "--out",
      scoreboardPath,
      "--log",
      blackboxLogPath,
    ];
    let monitorBReady = false;
    let blackboxExitCode = 1;
    let jobSummaryB = null;
    let harnessPid = null;

    if (process.platform === "win32") {
      const monitorB = startWinJobMonitor();
      try {
        await monitorB.ready;
        monitorBReady = true;
        const res = await monitorB.spawn({
          exe: process.execPath,
          args: blackboxArgs,
          cwd: repoRoot,
          env: childEnv,
          inherit_stdio: true,
          wait: true,
          timeout_ms: 15 * 60 * 1000,
          label: "blackbox-harness",
        });
        harnessPid = Number.isInteger(res.pid) && res.pid > 0 ? res.pid : null;
        blackboxExitCode = Number.isInteger(res.exit_code) ? res.exit_code : 1;
        if (res.error) monitorErrorsB.push(String(res.error));
      } catch (err) {
        monitorErrorsB.push(err instanceof Error ? err.message : String(err));
      } finally {
        const done = await monitorB.finish(5000);
        jobSummaryB = done.summary;
        monitorBReady = monitorBReady || done.monitorReady;
        monitorErrorsB = [...monitorErrorsB, ...done.monitorErrors];
      }
    } else {
      const monitorB = startPosixProcessMonitor({ pollMs: options.pollMs ?? 150 });
      try {
        await monitorB.ready;
        monitorBReady = true;
        blackboxExitCode = await new Promise((resolveExit, rejectExit) => {
          const child = spawn(process.execPath, blackboxArgs, { cwd: repoRoot, env: childEnv, stdio: "inherit" });
          child.once("error", rejectExit);
          child.once("exit", (code, signal) => resolveExit(code ?? (signal ? 1 : 1)));
        });
      } catch (err) {
        monitorErrorsB.push(err instanceof Error ? err.message : String(err));
      } finally {
        const stopped = await monitorB.stop();
        rawSnapshotsB = stopped.snapshots;
        monitorErrorsB = [...monitorErrorsB, ...stopped.monitorErrors];
        monitorBReady = monitorBReady || stopped.monitorReady;
      }
      postExitSnapshotB = takePosixProcessSnapshot();
    }
    report.blackbox.exit_code = blackboxExitCode;

    // 6. Parse scoreboard and run verify-scoreboard.ts --allow-unsupported --match-declared --expect-engine pion
    let scoreboard = null;
    if (existsSync(scoreboardPath)) {
      scoreboard = JSON.parse(readFileSync(scoreboardPath, "utf8"));
      report.scoreboard_summary = summarizeScoreboard(scoreboard);
    }

    const verifyArgs = [
      verifyTsPath,
      scoreboardPath,
      "--allow-unsupported",
      "--match-declared",
      "--expect-engine",
      "pion",
    ];
    if (options.minPassed !== undefined) {
      verifyArgs.push("--min-passed", String(options.minPassed));
    }
    if (existsSync(scoreboardPath)) {
      const verifyRun = spawnSync(process.execPath, verifyArgs, {
        cwd: repoRoot,
        env: childEnv,
        encoding: "utf8",
      });
      report.verify_scoreboard.exit_code = verifyRun.status ?? 1;
      report.verify_scoreboard.output = `${verifyRun.stdout ?? ""}${verifyRun.stderr ?? ""}`.trim();
      if (verifyRun.stdout) process.stdout.write(verifyRun.stdout);
      if (verifyRun.stderr) process.stderr.write(verifyRun.stderr);
    } else {
      report.verify_scoreboard.exit_code = 1;
      report.verify_scoreboard.output = "scoreboard JSON was not produced";
    }

    // 7. Analyze Phase B process proof
    const spawnedStations = Array.isArray(scoreboard?.spawned_stations) ? scoreboard.spawned_stations : [];
    const processProofB =
      process.platform === "win32"
        ? analyzeWinJobSummary(jobSummaryB, {
            launcherPath: layout.launcher_path,
            pionBinaryPath: layout.pion_binary_path,
            packagedNodePath: layout.packaged_node_path,
            unpackedDir,
            spawnedStations,
            expectedDirectSpawnCount: 1,
            expectedDirectPids: harnessPid ? [harnessPid] : [],
            requireHarnessNode: true,
            allowedDirectNodePid: harnessPid,
            allowedDirectNodeLabel: "blackbox-harness",
            monitorReady: monitorBReady,
            monitorErrors: monitorErrorsB,
          })
        : analyzePosixProcessSnapshots(rawSnapshotsB, {
            launcherPath: layout.launcher_path,
            pionBinaryPath: layout.pion_binary_path,
            packagedNodePath: layout.packaged_node_path,
            packagedMainJsPath: layout.packaged_main_js_path,
            unpackedDir,
            spawnedStations,
            postExitSnapshot: postExitSnapshotB,
            monitorReady: monitorBReady,
            monitorErrors: monitorErrorsB,
          });
    report.phase_b = processProofB;
    report.process_proof = processProofB;

    const evaluation = assertInstalledPionSmoke({
      phaseA: report.phase_a,
      scoreboard,
      verifyScoreboardExitCode: report.verify_scoreboard.exit_code,
      blackboxExitCode,
      launcherPath: layout.launcher_path,
      processProof: processProofB,
      requirePionChildObserved: true,
      requireAllLaunchersObserved: true,
    });
    report.errors = evaluation.errors;
    report.phase_c = await runPhaseC(layout, workRoot, unpackedDir, childEnv, options.pollMs ?? 150);
    report.errors.push(...report.phase_c.errors.map((message) => "Phase C: " + message));
    report.ok = evaluation.ok && report.phase_c.ok;
  } catch (err) {
    report.ok = false;
    report.errors.push(err instanceof Error ? err.message : String(err));
  } finally {
    report.finished_at = new Date().toISOString();
    writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`, "utf8");
    const compactSnapshots = [
      ...rawSnapshotsA.map((s) => ({ phase: "phase_a_running", at: s.at, total_processes: s.processes?.length ?? 0 })),
      ...(postExitSnapshotA
        ? [{ phase: "phase_a_post_exit", at: postExitSnapshotA.at, total_processes: postExitSnapshotA.processes?.length ?? 0 }]
        : []),
      ...rawSnapshotsB.map((s) => ({ phase: "phase_b_running", at: s.at, total_processes: s.processes?.length ?? 0 })),
      ...(postExitSnapshotB
        ? [{ phase: "phase_b_post_exit", at: postExitSnapshotB.at, total_processes: postExitSnapshotB.processes?.length ?? 0 }]
        : []),
    ];
    writeFileSync(
      snapshotsPath,
      `${JSON.stringify(
        {
          phase_a: report.phase_a?.process_proof ?? null,
          phase_b: report.phase_b ?? null,
          phase_c: report.phase_c?.process_proof ?? null,
          timeline: compactSnapshots,
          monitor_errors: [
            ...monitorErrorsA, ...monitorErrorsB, ...(report.phase_c?.process_proof?.monitor_errors ?? []),
          ].slice(0, 30),
        },
        null,
        2,
      )}\n`,
      "utf8",
    );
    if (!existsSync(blackboxLogPath)) {
      writeFileSync(blackboxLogPath, "blackbox run did not produce a log file\n", "utf8");
    }
    if (!existsSync(scoreboardPath)) {
      writeFileSync(scoreboardPath, `${JSON.stringify({ error: "scoreboard not generated" }, null, 2)}\n`, "utf8");
    }
    if (!options.keepTmp) {
      rmSync(workRoot, { recursive: true, force: true, maxRetries: 5 });
    }
  }

  return { report, reportPath, scoreboardPath, blackboxLogPath, snapshotsPath };
}

async function main() {
  const cli = parseCliArgs(process.argv.slice(2));
  const { report, reportPath } = await runInstalledPionSmoke(cli);
  const pkg = report.package;
  const sb = report.scoreboard_summary;
  const pa = report.phase_a;
  const pb = report.phase_b;
  const proofs = [pa?.process_proof, pb, report.phase_c?.process_proof];
  const unresolvedPids = proofs.reduce((n, p) => n + (p?.unresolved_image_pid_count ?? 0), 0);
  const allHaveAcct = proofs.every((p) => Number.isInteger(p?.kernel_accounting?.active_processes));
  const activeProcs = allHaveAcct ? proofs.reduce((n, p) => n + p.kernel_accounting.active_processes, 0) : "?";
  const monitorMode = pb?.monitor_mode ?? pa?.process_proof?.monitor_mode ?? "unknown";
  console.log(
    `INSTALLED_PION_SMOKE: ok=${String(report.ok)} mode=${report.mode ?? "strict"} monitor_mode=${monitorMode} version=${pkg?.version ?? "unknown"} commit=${pkg?.commit ?? "unknown"} commit_verified=${String(report.commit_verified)} cold_start_version_ms=${pa?.cold_start_version_ms ?? "?"} phase_a_ready_ms=${pa?.phase_a_ready_ms ?? "?"} phase_a_ok=${String(pa?.ok)} phase_c_ok=${String(report.phase_c?.ok)} phase_a_sys_node=${pa?.process_proof?.system_node_count ?? "?"} engine=${sb?.station_engine ?? "unknown"}(verified=${String(sb?.station_engine_verified)}) declared=${sb?.declared_supported_count ?? "?"} passed=${sb?.passed ?? "?"} env_gated=${sb?.env_gated ?? "?"} failed=${sb?.failed ?? "?"} packaged_node=${pb?.packaged_node_count ?? "?"} unauth_sys_node=${pb?.unauthorized_system_node_count ?? "?"} bb_process_start_node=${pb?.expected_blackbox_process_start_node_count ?? 0} pion_children=${pb?.pion_child_pids_seen?.length ?? "?"} unresolved_pids=${unresolvedPids} active_procs=${activeProcs} report=${reportPath}`,
  );
  if (!report.ok) {
    for (const err of report.errors) {
      console.error(`FAIL: ${err}`);
    }
    process.exitCode = 1;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  main().catch((err) => {
    console.error(`ERROR: ${err instanceof Error ? err.message : String(err)}`);
    process.exitCode = 1;
  });
}
