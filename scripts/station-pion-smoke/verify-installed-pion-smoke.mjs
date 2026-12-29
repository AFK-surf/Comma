#!/usr/bin/env node
/**
 * Strict installed-package pure-Pion Station smoke verifier.
 *
 * Reads the latest Windows Staging package from a public feed (or verifies a
 * pre-downloaded local package), validates SHA-256, unpacks the real package
 * directory structure, reads build.json commit metadata, and runs two-phase
 * strict pure-Pion verification through the package's own bundled
 * `comma-station.exe` launcher with:
 *   COMMA_STATION_ENGINE=pion
 *   COMMA_STATION_ENGINE_STRICT=1
 *   COMMA_STATION_PION / COMMA_STATION_NODE unset
 *
 * Two-phase hard assertions (fail-closed):
 *   Phase A (Pure startup & steady idle, no `process_start` invoked):
 *     1. Bundled `comma-station-pion` `--version` advertises `run`.
 *     2. Bundled `comma-station` launcher writes live `run/station.json` matching
 *        the launcher's own PID and startup timestamp, stays alive after a steady
 *        recheck window, and does not trip `engine-circuit-breaker.json`.
 *     3. Strictly `packaged_node_count === 0` AND `system_node_count === 0`.
 *     4. Real OS process monitor is confirmed ready before spawn, records 0 errors
 *        and 0 sampling gaps, observes the launcher `run` + Pion child, and proves
 *        0 post-exit leftovers.
 *
 *   Phase B (57-method Station black-box conformance harness):
 *     1. `systems/station/test/blackbox/run.ts` and
 *        `verify-scoreboard.ts --allow-unsupported --match-declared --expect-engine pion`
 *        pass with `station_engine === "pion"`, `station_engine_verified === true`,
 *        bidirectional `declared_methods` parity, and `failed === 0`.
 *     2. Strictly `packaged_node_count === 0` across the entire run.
 *     3. Cross-frame cumulative PID attribution (exited launcher/intermediate PIDs
 *        remain tracked for the full window so surviving child `node.exe` processes
 *        cannot escape).
 *     4. Only the black-box `process_start` scenario's own host `node.exe -e ...`
 *        echo child (matched strictly by host `process.execPath` + exact echo
 *        script fingerprint, never packaged Node / `station/main.js`) is exempted
 *        and explicitly counted in `expected_blackbox_process_start_node_count`;
 *        any other system `node.exe` fails closed (`unauthorized_system_node_count === 0`).
 *     5. Every spawned launcher in `scoreboard.spawned_stations` has positive
 *        observed `run` command-line evidence (not `--version`), observed
 *        `comma-station-pion` child evidence, and clean post-exit termination.
 *
 * Read-only: never writes to remote feeds, R2, or release state.
 */
import { createHash } from "node:crypto";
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
import { basename, dirname, join, relative, resolve } from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
export const DEFAULT_REPO_ROOT = resolve(HERE, "../..");
export const DEFAULT_STAGING_FEED_URL =
  "https://cue-release.afk.surf/comma/pion/staging-inherit/win-x64/releases.staging.json";
const USER_AGENT = "comma-station-installed-smoke/2.0";
const HEX40 = /^[0-9a-f]{40}$/;
const HEX64 = /^[0-9a-fA-F]{64}$/;
const PION_VERSION_BANNER_RE = /^comma-station-pion\s+\S+\s+roles:\S+\s+commands:\S*\brun\b/;

/**
 * Parses CLI arguments for verify-installed-pion-smoke.mjs.
 */
export function parseCliArgs(argv) {
  const out = {
    feedUrl: DEFAULT_STAGING_FEED_URL,
    packagePath: "",
    expectedSha256: "",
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
    if (val === undefined || val === "" || val.startsWith("--")) {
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
        "Usage: node scripts/station-pion-smoke/verify-installed-pion-smoke.mjs [--feed-url <url>] [--package <archive>] [--expected-sha256 <64hex>] [--out-dir <dir>] [--min-passed <N>] [--poll-ms <ms>] [--keep-tmp]",
      );
      process.exit(0);
    } else {
      throw new Error(`unknown argument: ${arg}`);
    }
  }
  if (out.expectedSha256 && !HEX64.test(out.expectedSha256)) {
    throw new Error(`--expected-sha256 must be 64 hex digits (got ${out.expectedSha256})`);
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
 * Returns true when an OS process snapshot is degraded and lacks parent-PID
 * attribution (e.g. Windows CIM failure falling back to Get-Process with ppid=0).
 * Degraded snapshots can NEVER serve as strict zero-Node proof.
 */
export function isSnapshotDegraded(snap) {
  if (!snap || typeof snap !== "object") return false;
  if (snap.cim_degraded === true || snap.parent_pid_available === false) return true;
  const procs = Array.isArray(snap.processes) ? snap.processes : [];
  if (procs.length === 0) return false;
  if (procs.some((p) => p && (p.parentPidKnown === false || p.parent_pid_known === false))) return true;
  if (procs.length >= 2 && procs.every((p) => !p || !Number.isInteger(p.ppid) || p.ppid <= 0)) {
    return true;
  }
  return false;
}

/**
 * Extracts the exact authorized `process_start` child PID and `desktop_instance`
 * launcher PID from the black-box scoreboard. Returns nulls when `process_start`
 * did not pass with a valid `process_start_ok` PID (zero exemptions allowed).
 */
export function extractAuthorizedBlackboxProcessStart(scoreboard) {
  let desktopLauncherPid = null;
  if (Array.isArray(scoreboard?.spawned_stations)) {
    const desk = scoreboard.spawned_stations.find(
      (s) => s && s.profile === "desktop_instance" && Number.isInteger(s.pid) && s.pid > 0,
    );
    if (desk) desktopLauncherPid = desk.pid;
  }
  let authorizedPid = null;
  if (Array.isArray(scoreboard?.methods)) {
    const procStart = scoreboard.methods.find((m) => m && m.method === "process_start");
    if (procStart && procStart.status === "passed" && Array.isArray(procStart.checks)) {
      const okCheck = procStart.checks.find((c) => c && c.name === "process_start_ok" && c.ok === true);
      if (okCheck && typeof okCheck.detail === "string" && okCheck.detail.trim()) {
        try {
          const detail = JSON.parse(okCheck.detail);
          if (
            detail &&
            typeof detail === "object" &&
            detail.process_name === "bb-echo-proc" &&
            detail.status === "running" &&
            Number.isInteger(detail.pid) &&
            detail.pid > 0
          ) {
            authorizedPid = detail.pid;
          }
        } catch {}
      }
    }
  }
  return { authorizedPid, desktopLauncherPid };
}

/**
 * Finds all live `comma-station-pion` `run` child/descendant processes running under
 * `launcherPid` in a single non-degraded OS process snapshot.
 */
export function findLivePionRunChildren(
  snapshot,
  { launcherPid, launcherPath = "", pionBinaryPath, caseInsensitive = process.platform === "win32" },
) {
  if (!Number.isInteger(launcherPid) || launcherPid <= 0) {
    return { degraded: false, launcherAlive: false, children: [] };
  }
  if (!snapshot || !Array.isArray(snapshot.processes) || snapshot.processes.length === 0) {
    return { degraded: false, launcherAlive: false, children: [] };
  }
  if (isSnapshotDegraded(snapshot)) {
    return { degraded: true, launcherAlive: false, children: [] };
  }
  const byPid = new Map();
  const childrenByParent = new Map();
  for (const proc of snapshot.processes) {
    if (!proc || !Number.isInteger(proc.pid) || proc.pid <= 0) continue;
    byPid.set(proc.pid, proc);
    const ppid = Number.isInteger(proc.ppid) ? proc.ppid : 0;
    if (ppid > 0) {
      let list = childrenByParent.get(ppid);
      if (!list) {
        list = [];
        childrenByParent.set(ppid, list);
      }
      list.push(proc);
    }
  }
  const launcherProc = byPid.get(launcherPid);
  if (!launcherProc) {
    return { degraded: false, launcherAlive: false, children: [] };
  }
  const lExe = launcherProc.executablePath ?? launcherProc.exe ?? "";
  const lCmd = launcherProc.commandLine ?? "";
  const launcherPathOk = !launcherPath || sameExecutablePath(lExe, launcherPath, caseInsensitive);
  if (!launcherPathOk || !isLauncherRunCommandLine(lCmd)) {
    return { degraded: false, launcherAlive: false, children: [] };
  }
  const queue = [launcherPid];
  const visited = new Set([launcherPid]);
  const livePion = [];
  while (queue.length > 0) {
    const cur = queue.shift();
    for (const kid of childrenByParent.get(cur) ?? []) {
      if (visited.has(kid.pid)) continue;
      visited.add(kid.pid);
      queue.push(kid.pid);
      const exePath = kid.executablePath ?? kid.exe ?? "";
      const cmdLine = kid.commandLine ?? "";
      if (sameExecutablePath(exePath, pionBinaryPath, caseInsensitive) && isPionRunCommandLine(cmdLine)) {
        livePion.push({
          pid: kid.pid,
          ppid: kid.ppid ?? cur,
          commandLine: cmdLine,
          creationDate: typeof kid.creationDate === "string" ? kid.creationDate : "",
        });
      }
    }
  }
  livePion.sort((a, b) => a.pid - b.pid);
  return { degraded: false, launcherAlive: true, children: livePion };
}

/**
 * Pure steady-state recheck evaluator for Phase A:
 * verifies that BOTH ready and recheck frames are non-degraded, `station.json`
 * matches the live launcher with unchanged `pid`/`startedAt`/`version`, and the
 * exact same live `comma-station-pion` `run` instance (same PID + creationDate)
 * is still running at recheck.
 */
export function evaluatePhaseARecheck({
  readySnapshot,
  recheckSnapshot,
  readyStationJson,
  recheckStationJson,
  launcherPid,
  launcherPath = "",
  pionBinaryPath,
  priorSyncDegradedCount = 0,
  caseInsensitive = process.platform === "win32",
}) {
  const priorDegraded =
    Number.isInteger(priorSyncDegradedCount) && priorSyncDegradedCount > 0 ? priorSyncDegradedCount : 0;
  if (!readyStationJson?.ok) {
    return {
      ok: false,
      ready_pion_pid: 0,
      recheck_pion_pid: 0,
      same_pion_instance_after_recheck: false,
      station_json_consistent: false,
      degraded_snapshot: priorDegraded > 0,
      degraded_snapshot_count: priorDegraded,
      reason: readyStationJson?.reason || "ready station.json invalid",
    };
  }
  if (!recheckStationJson?.ok) {
    return {
      ok: false,
      ready_pion_pid: 0,
      recheck_pion_pid: 0,
      same_pion_instance_after_recheck: false,
      station_json_consistent: false,
      degraded_snapshot: priorDegraded > 0,
      degraded_snapshot_count: priorDegraded,
      reason: recheckStationJson?.reason || "recheck station.json invalid",
    };
  }
  const stationJsonConsistent =
    readyStationJson.pid === recheckStationJson.pid &&
    readyStationJson.startedAt === recheckStationJson.startedAt &&
    readyStationJson.version === recheckStationJson.version;

  const readyLive = findLivePionRunChildren(readySnapshot, {
    launcherPid,
    launcherPath,
    pionBinaryPath,
    caseInsensitive,
  });
  const recheckLive = findLivePionRunChildren(recheckSnapshot, {
    launcherPid,
    launcherPath,
    pionBinaryPath,
    caseInsensitive,
  });
  const totalDegraded = priorDegraded + (readyLive.degraded ? 1 : 0) + (recheckLive.degraded ? 1 : 0);

  if (totalDegraded > 0) {
    return {
      ok: false,
      ready_pion_pid: 0,
      recheck_pion_pid: 0,
      same_pion_instance_after_recheck: false,
      station_json_consistent: stationJsonConsistent,
      degraded_snapshot: true,
      degraded_snapshot_count: totalDegraded,
      reason: `CIM-degraded snapshot without parent PID attribution (count=${totalDegraded})`,
    };
  }
  if (!readyLive.launcherAlive || readyLive.children.length === 0) {
    return {
      ok: false,
      ready_pion_pid: 0,
      recheck_pion_pid: recheckLive.children[0]?.pid ?? 0,
      same_pion_instance_after_recheck: false,
      station_json_consistent: stationJsonConsistent,
      degraded_snapshot: false,
      degraded_snapshot_count: 0,
      reason: "no live comma-station-pion run child observed at ready frame",
    };
  }
  const readyChild = readyLive.children[0];
  if (!recheckLive.launcherAlive || recheckLive.children.length === 0) {
    return {
      ok: false,
      ready_pion_pid: readyChild.pid,
      recheck_pion_pid: 0,
      same_pion_instance_after_recheck: false,
      station_json_consistent: stationJsonConsistent,
      degraded_snapshot: false,
      degraded_snapshot_count: 0,
      reason: `live comma-station-pion run child pid=${readyChild.pid} disappeared before recheck frame`,
    };
  }
  const readyCreated = typeof readyChild.creationDate === "string" ? readyChild.creationDate.trim() : "";
  const matched =
    readyCreated.length > 0
      ? recheckLive.children.find((c) => {
          const recheckCreated = typeof c.creationDate === "string" ? c.creationDate.trim() : "";
          return c.pid === readyChild.pid && recheckCreated.length > 0 && recheckCreated === readyCreated;
        })
      : null;
  const samePion = Boolean(matched);
  const recheckPid = matched ? matched.pid : recheckLive.children[0].pid;
  const recheckCreatedAny =
    typeof (matched ?? recheckLive.children[0])?.creationDate === "string"
      ? (matched ?? recheckLive.children[0]).creationDate.trim()
      : "";
  const ok = stationJsonConsistent && samePion;
  const reason = ok
    ? ""
    : !stationJsonConsistent
      ? `station.json changed between ready and recheck (startedAt ${readyStationJson.startedAt} -> ${recheckStationJson.startedAt})`
      : !readyCreated || !recheckCreatedAny
        ? `missing creationDate for comma-station-pion run instance (ready='${readyCreated}', recheck='${recheckCreatedAny}')`
        : `comma-station-pion run instance changed between ready (pid=${readyChild.pid}, created=${readyCreated}) and recheck (pid=${recheckPid}, created=${recheckCreatedAny})`;

  return {
    ok,
    ready_pion_pid: readyChild.pid,
    recheck_pion_pid: recheckPid,
    same_pion_instance_after_recheck: samePion,
    station_json_consistent: stationJsonConsistent,
    degraded_snapshot: false,
    degraded_snapshot_count: 0,
    reason,
  };
}

/**
 * Narrowly identifies ONLY the exact host `node.exe -e ...` child intentionally spawned
 * by `systems/station/test/blackbox/scenarios.ts` (`process_start` / `bb-echo-proc`).
 * Strictly bound to:
 *   1. `authorizedProcessStartPid` from `process_start_ok` scoreboard result,
 *   2. `desktopLauncherPid` (`desktop_instance` ownership),
 *   3. host `node.exe` path + exact `-e` echo script args.
 * Never exempts packaged Node, `station/main.js`, any file inside `unpackedDir`,
 * any process under `workload` / other profiles, or any extra/unknown PID.
 */
export function isExpectedBlackboxProcessStartNode(
  proc,
  {
    allowBlackboxProcessStart = false,
    unpackedDir = "",
    packagedNodePath = "",
    packagedMainJsPath = "",
    hostNodePath = "",
    authorizedProcessStartPid = null,
    desktopLauncherPid = null,
    rootLauncherPid = null,
    caseInsensitive = process.platform === "win32",
  } = {},
) {
  if (!allowBlackboxProcessStart) return false;
  if (!proc || typeof proc !== "object") return false;
  if (!Number.isInteger(authorizedProcessStartPid) || authorizedProcessStartPid <= 0) return false;
  if (proc.pid !== authorizedProcessStartPid) return false;
  if (!Number.isInteger(desktopLauncherPid) || desktopLauncherPid <= 0) return false;
  if (rootLauncherPid !== desktopLauncherPid) return false;

  const exePath = proc.executablePath ?? proc.exe ?? "";
  const procName = proc.name ?? "";
  const cmdLine = typeof proc.commandLine === "string" ? proc.commandLine : "";
  if (!isNodeExecutableName(exePath) && !isNodeExecutableName(procName)) return false;
  if (!exePath.trim() || !cmdLine.trim()) return false;

  // Hard red line: never exempt anything inside unpackedDir or referencing packaged Node/main.js.
  if (isPathInside(exePath, unpackedDir, caseInsensitive)) return false;
  const normCmd = normalizeCmpPath(cmdLine, caseInsensitive);
  const normPkgNode = normalizeCmpPath(packagedNodePath, caseInsensitive);
  const normPkgMain = normalizeCmpPath(packagedMainJsPath, caseInsensitive);
  if (normPkgNode && (sameExecutablePath(exePath, packagedNodePath, caseInsensitive) || normCmd.includes(normPkgNode))) {
    return false;
  }
  if (normPkgMain && normCmd.includes(normPkgMain)) return false;
  if (/(?:^|\/)station\/main\.js\b/i.test(normCmd)) return false;

  if (hostNodePath && !sameExecutablePath(exePath, hostNodePath, caseInsensitive)) {
    return false;
  }

  // Must match the exact `process_start` `-e` echo script from scenarios.ts:378-395.
  const hasEvalFlag = /(?:^|\s)-e(?:\s|$)/.test(cmdLine);
  const hasEchoFingerprint =
    cmdLine.includes("ready-line") &&
    cmdLine.includes("echo:") &&
    cmdLine.includes("process.stdout.write") &&
    cmdLine.includes("process.stdin.resume()");
  return hasEvalFlag && hasEchoFingerprint;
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
 * Pure process-tree analyzer for OS snapshots taken during and after execution.
 *
 * Uses cross-frame cumulative PID sets (`knownLauncherPids` and
 * `knownDescendantPids`) retained for the entire monitoring window so an exited
 * parent launcher or intermediate process can NEVER hide a still-running
 * `node.exe` descendant in a later snapshot.
 */
export function analyzeProcessSnapshots(
  snapshots,
  {
    launcherPath,
    pionBinaryPath,
    packagedNodePath = "",
    packagedMainJsPath = "",
    unpackedDir,
    spawnedLauncherPids = [],
    spawnedStations = null,
    postExitSnapshot = null,
    allowBlackboxProcessStart = false,
    hostNodePath = "",
    authorizedProcessStartPid = null,
    desktopLauncherPid = null,
    monitorReady = true,
    monitorErrors = [],
    monitorStoppedAt = null,
    monitorForcedStop = false,
    extraDegradedSnapshotCount = 0,
    maxSamplingGapMs = 15_000,
    caseInsensitive = process.platform === "win32",
  },
) {
  const expectedStations = Array.isArray(spawnedStations)
    ? spawnedStations
        .filter((s) => s && Number.isInteger(s.pid) && s.pid > 0)
        .map((s) => ({ profile: String(s.profile ?? ""), pid: s.pid }))
    : spawnedLauncherPids
        .filter((pid) => Number.isInteger(pid) && pid > 0)
        .map((pid) => ({ profile: "", pid }));

  const effectiveDesktopLauncherPid =
    Number.isInteger(desktopLauncherPid) && desktopLauncherPid > 0
      ? desktopLauncherPid
      : (expectedStations.find((s) => s.profile === "desktop_instance")?.pid ?? null);

  // Cross-frame cumulative sets (never pruned when a parent exits!)
  const knownLauncherPids = new Set(expectedStations.map((s) => s.pid));
  const knownDescendantPids = new Set();
  const descendantRootLauncher = new Map(); // descendantPid -> rootLauncherPid

  const launcherPidsSeen = new Set();
  const launcherRunPidsSeen = new Set();
  const pionChildPidsSeen = new Set();
  const pionChildrenByLauncher = new Map(); // launcherPid -> Set<pionRunPid>
  const packagedNodeSeen = new Map();
  const expectedBlackboxNodeSeen = new Map();
  const unauthorizedSystemNodeSeen = new Map();
  const degradedSnapshots = [];

  const normMainJs = normalizeCmpPath(packagedMainJsPath, caseInsensitive);
  const normPkgNode = normalizeCmpPath(packagedNodePath, caseInsensitive);

  const recordPionForLauncher = (launcherPid, pionPid) => {
    pionChildPidsSeen.add(pionPid);
    if (Number.isInteger(launcherPid) && launcherPid > 0) {
      let set = pionChildrenByLauncher.get(launcherPid);
      if (!set) {
        set = new Set();
        pionChildrenByLauncher.set(launcherPid, set);
      }
      set.add(pionPid);
    }
  };

  let emptyRunningSnapshots = 0;
  let nonEmptyRunningSnapshots = 0;

  const inspectSnapshot = (snap, { isPostExit = false } = {}) => {
    const procs = Array.isArray(snap?.processes) ? snap.processes : [];
    if (!isPostExit) {
      if (procs.length === 0) emptyRunningSnapshots++;
      else nonEmptyRunningSnapshots++;
    }
    if (isSnapshotDegraded(snap)) {
      degradedSnapshots.push({
        at: snap?.at ?? "",
        phase: isPostExit ? "post_exit" : "running",
        process_count: procs.length,
        reason: "missing_parent_pid_attribution",
      });
    }

    const byPid = new Map();
    const childrenByParent = new Map();
    for (const proc of procs) {
      if (!proc || !Number.isInteger(proc.pid) || proc.pid <= 0) continue;
      byPid.set(proc.pid, proc);
      const ppid = Number.isInteger(proc.ppid) ? proc.ppid : 0;
      if (ppid > 0) {
        let list = childrenByParent.get(ppid);
        if (!list) {
          list = [];
          childrenByParent.set(ppid, list);
        }
        list.push(proc);
      }
    }

    for (const proc of procs) {
      if (!proc || !Number.isInteger(proc.pid)) continue;
      const exePath = proc.executablePath ?? proc.exe ?? "";
      const cmdLine = proc.commandLine ?? "";
      const procName = proc.name ?? "";
      const normCmd = normalizeCmpPath(cmdLine, caseInsensitive);

      // Global hard red line: any packaged node.exe, station/main.js, or node inside unpackedDir.
      const ranPackagedNode =
        (normPkgNode && (sameExecutablePath(exePath, packagedNodePath, caseInsensitive) || normCmd.includes(normPkgNode))) ||
        (isPathInside(exePath, unpackedDir, caseInsensitive) &&
          (isNodeExecutableName(exePath) || isNodeExecutableName(procName)));
      const ranPackagedMainJs = Boolean(normMainJs) && normCmd.includes(normMainJs);

      if (ranPackagedNode || ranPackagedMainJs) {
        packagedNodeSeen.set(proc.pid, {
          pid: proc.pid,
          ppid: proc.ppid ?? null,
          name: procName || basename(exePath || ""),
          executablePath: exePath,
          commandLine: cmdLine,
          at: snap.at ?? "",
          reason: ranPackagedNode ? "packaged_node_exe" : "packaged_main_js",
        });
      }

      if (
        knownLauncherPids.has(proc.pid) ||
        sameExecutablePath(exePath, launcherPath, caseInsensitive)
      ) {
        knownLauncherPids.add(proc.pid);
        launcherPidsSeen.add(proc.pid);
        if (isLauncherRunCommandLine(cmdLine)) {
          launcherRunPidsSeen.add(proc.pid);
        }
      }
    }

    const inspectDescendantNode = (proc, effectiveRoot, relation) => {
      const exePath = proc.executablePath ?? proc.exe ?? "";
      const procName = proc.name ?? "";
      const cmdLine = proc.commandLine ?? "";

      if (sameExecutablePath(exePath, pionBinaryPath, caseInsensitive) && isPionRunCommandLine(cmdLine)) {
        recordPionForLauncher(effectiveRoot, proc.pid);
      }

      if (isNodeExecutableName(exePath) || isNodeExecutableName(procName)) {
        // Packaged node already counted in packagedNodeSeen; classify non-packaged system node.
        const isPackaged =
          packagedNodeSeen.has(proc.pid) ||
          isPathInside(exePath, unpackedDir, caseInsensitive) ||
          (normPkgNode && sameExecutablePath(exePath, packagedNodePath, caseInsensitive));
        if (!isPackaged) {
          const entry = {
            pid: proc.pid,
            ppid: proc.ppid ?? null,
            root_launcher_pid: effectiveRoot || null,
            name: procName || basename(exePath),
            executablePath: exePath,
            commandLine: cmdLine,
            at: snap.at ?? "",
            relation,
          };
          if (
            isExpectedBlackboxProcessStartNode(proc, {
              allowBlackboxProcessStart,
              unpackedDir,
              packagedNodePath,
              packagedMainJsPath,
              hostNodePath,
              authorizedProcessStartPid,
              desktopLauncherPid: effectiveDesktopLauncherPid,
              rootLauncherPid: effectiveRoot,
              caseInsensitive,
            })
          ) {
            expectedBlackboxNodeSeen.set(proc.pid, {
              ...entry,
              exemption: "blackbox_process_start_echo",
            });
          } else {
            unauthorizedSystemNodeSeen.set(proc.pid, entry);
          }
        }
      }
    };

    const visited = new Set();
    const drainQueue = (queue, { updateRootLauncher }) => {
      while (queue.length > 0) {
        const { pid: parentPid, rootLauncher } = queue.shift();
        const kids = childrenByParent.get(parentPid) ?? [];
        for (const kid of kids) {
          if (visited.has(kid.pid)) continue;
          visited.add(kid.pid);
          knownDescendantPids.add(kid.pid);
          if (rootLauncher > 0 && (updateRootLauncher || !descendantRootLauncher.has(kid.pid))) {
            descendantRootLauncher.set(kid.pid, rootLauncher);
          }
          const effectiveRoot = descendantRootLauncher.get(kid.pid) ?? rootLauncher;
          queue.push({ pid: kid.pid, rootLauncher: effectiveRoot });

          const relation = byPid.has(parentPid) ? "launcher_descendant" : "launcher_descendant_parent_exited";
          inspectDescendantNode(kid, effectiveRoot, relation);
        }
      }
    };

    // Pass 1: BFS rooted ONLY at knownLauncherPids so every live descendant
    // reachable from a launcher in this frame is re-checked with its latest
    // executablePath/name/commandLine and re-attributed to its current root
    // launcher (handles PID reuse across launchers and first-frame empty
    // commandLine / --version probes).
    const launcherQueue = [];
    for (const lid of knownLauncherPids) {
      if (!visited.has(lid)) {
        visited.add(lid);
        launcherQueue.push({ pid: lid, rootLauncher: lid });
      }
    }
    drainQueue(launcherQueue, { updateRootLauncher: true });

    // Pass 2: For previously observed descendants not reached in Pass 1 (parent
    // launcher exited or parent chain broken), re-check the still-alive node
    // itself before continuing BFS into its children.
    const orphanQueue = [];
    for (const dpid of [...knownDescendantPids]) {
      if (visited.has(dpid)) continue;
      visited.add(dpid);
      const effectiveRoot = descendantRootLauncher.get(dpid) ?? 0;
      const liveProc = byPid.get(dpid);
      if (liveProc) {
        inspectDescendantNode(liveProc, effectiveRoot, "launcher_descendant_parent_exited");
      }
      orphanQueue.push({ pid: dpid, rootLauncher: effectiveRoot });
    }
    drainQueue(orphanQueue, { updateRootLauncher: false });
  };

  const validSnapshots = Array.isArray(snapshots) ? snapshots : [];
  const samplingGaps = [];
  let prevMs = null;
  for (const snap of validSnapshots) {
    inspectSnapshot(snap, { isPostExit: false });
    const ts = typeof snap?.at === "string" ? Date.parse(snap.at) : NaN;
    if (Number.isFinite(ts)) {
      if (prevMs !== null && ts - prevMs > maxSamplingGapMs) {
        samplingGaps.push({ from_ms: prevMs, to_ms: ts, gap_ms: ts - prevMs, kind: "inter_frame" });
      }
      prevMs = ts;
    }
  }

  // Tail sampling-stall check: verify the interval between the last running snapshot
  // and monitor stop / post-exit snapshot did not stall beyond maxSamplingGapMs.
  if (prevMs !== null) {
    const tailEndpoints = [];
    const stopMs = typeof monitorStoppedAt === "string" ? Date.parse(monitorStoppedAt) : NaN;
    if (Number.isFinite(stopMs)) tailEndpoints.push({ kind: "tail_monitor_stop", ts: stopMs });
    const postMs = typeof postExitSnapshot?.at === "string" ? Date.parse(postExitSnapshot.at) : NaN;
    if (Number.isFinite(postMs)) tailEndpoints.push({ kind: "tail_post_exit", ts: postMs });
    for (const end of tailEndpoints) {
      if (end.ts - prevMs > maxSamplingGapMs) {
        samplingGaps.push({ from_ms: prevMs, to_ms: end.ts, gap_ms: end.ts - prevMs, kind: end.kind });
      }
    }
  }

  const postExitProcs = Array.isArray(postExitSnapshot?.processes) ? postExitSnapshot.processes : [];
  const postExitSnapshotNonEmpty = postExitProcs.length > 0;
  const postExitPidSet = new Set(
    postExitProcs.filter((p) => p && Number.isInteger(p.pid) && p.pid > 0).map((p) => p.pid),
  );
  if (postExitSnapshot) {
    inspectSnapshot(postExitSnapshot, { isPostExit: true });
  }

  const postExitLeftovers = [];
  for (const proc of postExitProcs) {
    if (!proc || !Number.isInteger(proc.pid)) continue;
    const exePath = proc.executablePath ?? proc.exe ?? "";
    if (
      knownLauncherPids.has(proc.pid) ||
      knownDescendantPids.has(proc.pid) ||
      isPathInside(exePath, unpackedDir, caseInsensitive) ||
      sameExecutablePath(exePath, launcherPath, caseInsensitive) ||
      sameExecutablePath(exePath, pionBinaryPath, caseInsensitive)
    ) {
      postExitLeftovers.push({
        pid: proc.pid,
        ppid: proc.ppid ?? null,
        name: proc.name ?? basename(exePath),
        executablePath: exePath,
      });
    }
  }

  const launcherEvidence = expectedStations.map(({ profile, pid }) => {
    const pionSet = pionChildrenByLauncher.get(pid);
    return {
      profile,
      pid,
      observed_launcher: launcherPidsSeen.has(pid),
      observed_run: launcherRunPidsSeen.has(pid),
      observed_pion_child_pids: pionSet ? [...pionSet].sort((a, b) => a - b) : [],
      exited_at_post_exit: postExitSnapshotNonEmpty ? !postExitPidSet.has(pid) : false,
    };
  });

  const packagedNodeExecs = [...packagedNodeSeen.values()];
  const expectedBlackboxNodes = [...expectedBlackboxNodeSeen.values()];
  const unauthorizedSystemNodes = [...unauthorizedSystemNodeSeen.values()];
  const allSystemNodes = [...expectedBlackboxNodes, ...unauthorizedSystemNodes];
  const disallowedNodeChildren = [...packagedNodeExecs, ...unauthorizedSystemNodes];

  const pionByLauncherObj = {};
  for (const [lid, set] of pionChildrenByLauncher.entries()) {
    pionByLauncherObj[String(lid)] = [...set].sort((a, b) => a - b);
  }

  const normalizedMonitorErrors = Array.isArray(monitorErrors) ? monitorErrors.map(String) : [];
  if (monitorForcedStop === true && !normalizedMonitorErrors.some((e) => e.includes("forced"))) {
    normalizedMonitorErrors.push("process monitor stalled and required forced termination");
  }

  const extraDegraded =
    Number.isInteger(extraDegradedSnapshotCount) && extraDegradedSnapshotCount > 0 ? extraDegradedSnapshotCount : 0;

  return {
    monitor_ready: Boolean(monitorReady),
    monitor_forced_stop: Boolean(monitorForcedStop),
    monitor_error_count: normalizedMonitorErrors.length,
    monitor_errors: normalizedMonitorErrors.slice(0, 20),
    sampling_gap_count: samplingGaps.length,
    sampling_gaps: samplingGaps.slice(0, 10),
    degraded_snapshot_count: degradedSnapshots.length + extraDegraded,
    degraded_snapshots: degradedSnapshots.slice(0, 10),
    snapshots_taken: validSnapshots.length + (postExitSnapshot ? 1 : 0),
    running_snapshots_taken: validSnapshots.length,
    non_empty_snapshots_taken: nonEmptyRunningSnapshots + (postExitSnapshotNonEmpty ? 1 : 0),
    empty_running_snapshots: emptyRunningSnapshots,
    post_exit_snapshot_non_empty: postExitSnapshotNonEmpty,
    launcher_pids_seen: [...launcherPidsSeen].sort((a, b) => a - b),
    launcher_run_pids_seen: [...launcherRunPidsSeen].sort((a, b) => a - b),
    pion_child_pids_seen: [...pionChildPidsSeen].sort((a, b) => a - b),
    pion_children_by_launcher: pionByLauncherObj,
    launcher_evidence: launcherEvidence,
    packaged_node_count: packagedNodeExecs.length,
    packaged_node_exec_count: packagedNodeExecs.length,
    packaged_node_processes_seen: packagedNodeExecs,
    system_node_count: allSystemNodes.length,
    expected_blackbox_process_start_node_count: expectedBlackboxNodes.length,
    expected_blackbox_process_start_node_processes: expectedBlackboxNodes,
    unauthorized_system_node_count: unauthorizedSystemNodes.length,
    unauthorized_system_node_processes: unauthorizedSystemNodes,
    node_child_count: disallowedNodeChildren.length,
    node_children_seen: disallowedNodeChildren,
    post_exit_leftover_count: postExitLeftovers.length,
    post_exit_leftover_processes: postExitLeftovers,
  };
}

/**
 * Captures one synchronous OS process table snapshot.
 */
export function takeProcessSnapshotSync() {
  const at = new Date().toISOString();
  if (process.platform === "win32") {
    const cmd =
      "$ErrorActionPreference='Stop';" +
      "$p=@(Get-CimInstance Win32_Process -ErrorAction Stop | ForEach-Object { [ordered]@{ pid=[int]$_.ProcessId; ppid=[int]$_.ParentProcessId; name=[string]$_.Name; executablePath=[string]$_.ExecutablePath; commandLine=[string]$_.CommandLine; creationDate=$(if ($_.CreationDate) { $_.CreationDate.ToUniversalTime().ToString('o') } else { '' }); parentPidKnown=$true } });" +
      "ConvertTo-Json -InputObject $p -Depth 3 -Compress";
    const shell = spawnSync("pwsh", ["-NoProfile", "-NonInteractive", "-Command", cmd], {
      encoding: "utf8",
      maxBuffer: 32 * 1024 * 1024,
    });
    const run = shell.error
      ? spawnSync("powershell", ["-NoProfile", "-NonInteractive", "-Command", cmd], {
          encoding: "utf8",
          maxBuffer: 32 * 1024 * 1024,
        })
      : shell;
    if (run.error || run.status !== 0) {
      throw new Error(`Windows process snapshot failed: ${run.error?.message || run.stderr || run.stdout}`);
    }
    const text = (run.stdout || "").trim();
    const parsed = text ? JSON.parse(text) : [];
    return { at, processes: Array.isArray(parsed) ? parsed : [parsed] };
  }
  const run = spawnSync("ps", ["-axo", "pid=,ppid=,comm=,args="], {
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
  });
  if (run.error || run.status !== 0) {
    throw new Error(`POSIX process snapshot failed: ${run.error?.message || run.stderr}`);
  }
  const processes = [];
  for (const raw of (run.stdout || "").split(/\r?\n/)) {
    const line = raw.trim();
    if (!line) continue;
    const m = /^(\d+)\s+(\d+)\s+(\S+)\s*(.*)$/.exec(line);
    if (!m) continue;
    const cmd = m[4] || m[3];
    const argv0 = cmd.split(/\s+/, 1)[0] ?? m[3];
    processes.push({
      pid: Number(m[1]),
      ppid: Number(m[2]),
      name: basename(m[3]),
      executablePath: argv0,
      commandLine: cmd,
    });
  }
  return { at, processes };
}

/**
 * Builds the PowerShell process-tree monitor invocation passing `pollMs` via
 * `COMMA_SMOKE_POLL_MS` (never positional args after `-Command`).
 */
export function buildPwshMonitorInvocation(pollMs, shell = "pwsh", baseEnv = process.env, stopFile = "") {
  if (!Number.isInteger(pollMs) || pollMs < 25) {
    throw new Error(`pollMs must be an integer >= 25 (got ${String(pollMs)})`);
  }
  const psLoop = `
$ErrorActionPreference = 'Stop'
$rawPoll = $env:COMMA_SMOKE_POLL_MS
if (-not $rawPoll -or -not ($rawPoll -match '^\\d+$') -or [int]$rawPoll -lt 25) {
  throw "COMMA_SMOKE_POLL_MS must be an integer >= 25 (got '$rawPoll')"
}
$pollMs = [int]$rawPoll
$stopFile = $env:COMMA_SMOKE_STOP_FILE
$emit = {
  param([string]$kind)
  $procs = @(Get-CimInstance Win32_Process -ErrorAction Stop | ForEach-Object {
    [ordered]@{
      pid = [int]$_.ProcessId
      ppid = [int]$_.ParentProcessId
      name = [string]$_.Name
      executablePath = [string]$_.ExecutablePath
      commandLine = [string]$_.CommandLine
      creationDate = $(if ($_.CreationDate) { $_.CreationDate.ToUniversalTime().ToString('o') } else { '' })
      parentPidKnown = $true
    }
  })
  $snap = [ordered]@{ type = $kind; at = [DateTime]::UtcNow.ToString('o'); poll_ms = $pollMs; parent_pid_available = $true; cim_degraded = $false; processes = $procs }
  [Console]::Out.WriteLine((ConvertTo-Json -InputObject $snap -Depth 4 -Compress))
  [Console]::Out.Flush()
}
& $emit 'ready'
while ($true) {
  if ($stopFile -and [System.IO.File]::Exists($stopFile)) {
    & $emit 'final'
    break
  }
  Start-Sleep -Milliseconds $pollMs
  if ($stopFile -and [System.IO.File]::Exists($stopFile)) {
    & $emit 'final'
    break
  }
  & $emit 'snapshot'
}
`;
  const env = {
    ...baseEnv,
    COMMA_SMOKE_POLL_MS: String(pollMs),
  };
  if (stopFile) {
    env.COMMA_SMOKE_STOP_FILE = stopFile;
  }
  return {
    command: shell,
    args: ["-NoProfile", "-NonInteractive", "-Command", psLoop],
    env,
  };
}

/**
 * Starts a persistent background OS process-tree monitor with an explicit
 * `ready` handshake promise that MUST resolve before spawning any launcher.
 * Any monitor error, empty snapshot, or unexpected exit is recorded and
 * causes fail-closed evaluation.
 */
export function startProcessTreeMonitor({ pollMs = 150, readyTimeoutMs = 15_000 } = {}) {
  const snapshots = [];
  const monitorErrors = [];
  let monitorReady = false;
  let stopping = false;

  if (process.platform === "win32") {
    const shell = spawnSync("pwsh", ["--version"]).status === 0 ? "pwsh" : "powershell";
    const stopFile = join(tmpdir(), `comma-smoke-stop-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}.flag`);
    const inv = buildPwshMonitorInvocation(pollMs, shell, process.env, stopFile);
    const child = spawn(inv.command, inv.args, {
      env: inv.env,
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
    });

    let resolveReady;
    let rejectReady;
    const ready = new Promise((res, rej) => {
      resolveReady = res;
      rejectReady = rej;
    });
    const readyTimer = setTimeout(() => {
      if (!monitorReady) {
        const msg = `process monitor failed to become ready within ${readyTimeoutMs}ms`;
        monitorErrors.push(msg);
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
        try {
          const parsed = JSON.parse(line);
          const procs = Array.isArray(parsed?.processes) ? parsed.processes : [];
          if (procs.length === 0) {
            monitorErrors.push(`monitor produced empty process snapshot at ${String(parsed?.at ?? "")}`);
          }
          snapshots.push({
            at: parsed.at,
            processes: procs,
            cim_degraded: parsed?.cim_degraded === true,
            parent_pid_available: parsed?.parent_pid_available !== false,
          });
          if (!monitorReady && parsed?.type === "ready" && procs.length > 0) {
            if (parsed.poll_ms !== pollMs) {
              monitorErrors.push(`monitor poll_ms mismatch: got ${String(parsed.poll_ms)}, expected ${pollMs}`);
            }
            monitorReady = true;
            clearTimeout(readyTimer);
            resolveReady({ pollMs: parsed.poll_ms, initialProcessCount: procs.length });
          }
        } catch (err) {
          monitorErrors.push(`monitor JSON parse error: ${err instanceof Error ? err.message : String(err)}`);
        }
      }
    });
    child.stderr.on("data", (chunk) => {
      const msg = chunk.toString("utf8").trim();
      if (msg) monitorErrors.push(`monitor stderr: ${msg}`);
    });
    child.on("error", (err) => {
      const msg = `monitor spawn error: ${err.message}`;
      monitorErrors.push(msg);
      if (!monitorReady) {
        clearTimeout(readyTimer);
        rejectReady(new Error(msg));
      }
    });
    child.on("exit", (code, signal) => {
      if (!stopping) {
        const msg = `monitor exited unexpectedly before stop (code=${String(code)}, signal=${String(signal)})`;
        monitorErrors.push(msg);
        if (!monitorReady) {
          clearTimeout(readyTimer);
          rejectReady(new Error(msg));
        }
      }
    });

    return {
      ready,
      async stop() {
        stopping = true;
        const monitorStoppedAt = new Date().toISOString();
        clearTimeout(readyTimer);
        let monitorForcedStop = false;
        try {
          if (!child.killed && child.exitCode === null) {
            try {
              writeFileSync(stopFile, "stop\n", "utf8");
            } catch {}
            const graceMs = Math.max(2000, pollMs * 4);
            const exitedCleanly = await new Promise((res) => {
              const t = setTimeout(() => res(false), graceMs);
              child.once("exit", (code) => {
                clearTimeout(t);
                res(code === 0);
              });
            });
            if (!exitedCleanly) {
              monitorForcedStop = true;
              terminateProcessTree(child);
              monitorErrors.push("process monitor stalled and required forced termination");
            }
          }
        } finally {
          rmSync(stopFile, { force: true });
        }
        return { snapshots, monitorErrors, monitorReady, monitorStoppedAt, monitorForcedStop };
      },
    };
  }

  // POSIX monitor using periodic ps snapshots with immediate readiness capture.
  const sample = () => {
    if (stopping) return null;
    try {
      const snap = takeProcessSnapshotSync();
      if (!Array.isArray(snap.processes) || snap.processes.length === 0) {
        monitorErrors.push(`monitor produced empty process snapshot at ${snap.at}`);
      }
      snapshots.push(snap);
      return snap;
    } catch (err) {
      monitorErrors.push(err instanceof Error ? err.message : String(err));
      return null;
    }
  };
  const initial = sample();
  const ready =
    initial && initial.processes.length > 0
      ? ((monitorReady = true), Promise.resolve({ pollMs, initialProcessCount: initial.processes.length }))
      : Promise.reject(new Error(`POSIX process monitor failed initial readiness capture: ${monitorErrors.join("; ")}`));
  const timer = setInterval(sample, pollMs);
  return {
    ready,
    async stop() {
      stopping = true;
      clearInterval(timer);
      const monitorStoppedAt = new Date().toISOString();
      try {
        const finalSnap = takeProcessSnapshotSync();
        if (!Array.isArray(finalSnap.processes) || finalSnap.processes.length === 0) {
          monitorErrors.push(`monitor produced empty process snapshot at ${finalSnap.at}`);
        }
        snapshots.push(finalSnap);
      } catch (err) {
        monitorErrors.push(err instanceof Error ? err.message : String(err));
      }
      return { snapshots, monitorErrors, monitorReady, monitorStoppedAt, monitorForcedStop: false };
    },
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
    spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore" });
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
    if (proof.sampling_gap_count !== 0) {
      errors.push(`Phase A: process monitor experienced ${proof.sampling_gap_count} sampling gap(s): ${JSON.stringify(proof.sampling_gaps)}`);
    }
    if (proof.degraded_snapshot_count !== 0) {
      errors.push(`Phase A: process monitor recorded ${proof.degraded_snapshot_count} CIM-degraded snapshot(s) without parent PID attribution`);
    }
    if (!(proof.non_empty_snapshots_taken >= 2)) {
      errors.push(`Phase A: expected >= 2 non-empty process snapshots (got ${String(proof.non_empty_snapshots_taken)})`);
    }
    if (proof.post_exit_snapshot_non_empty !== true) {
      errors.push("Phase A: post-exit process snapshot was empty");
    }
    if (proof.packaged_node_count !== 0) {
      errors.push(`Phase A: packaged_node_count must be 0 (got ${proof.packaged_node_count}): ${JSON.stringify(proof.packaged_node_processes_seen)}`);
    }
    if (proof.system_node_count !== 0) {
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
          errors.push(`Phase A: launcher pid=${ev.pid} was never observed executing 'run' in process snapshots`);
        }
        if (!Array.isArray(ev.observed_pion_child_pids) || ev.observed_pion_child_pids.length === 0) {
          errors.push(`Phase A: launcher pid=${ev.pid} never had an observed comma-station-pion child process`);
        }
        if (!ev.exited_at_post_exit) {
          errors.push(`Phase A: launcher pid=${ev.pid} did not cleanly exit before post-exit snapshot`);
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
    if (processProof.sampling_gap_count !== 0) {
      errors.push(
        `Phase B: process monitor experienced ${processProof.sampling_gap_count} sampling gap(s): ${JSON.stringify(processProof.sampling_gaps)}`,
      );
    }
    if (processProof.degraded_snapshot_count !== 0) {
      errors.push(
        `Phase B: process monitor recorded ${processProof.degraded_snapshot_count} CIM-degraded snapshot(s) without parent PID attribution`,
      );
    }
    if (!(processProof.non_empty_snapshots_taken >= 2)) {
      errors.push(
        `Phase B: expected >= 2 non-empty real OS process tree snapshots (got ${String(processProof.non_empty_snapshots_taken)})`,
      );
    }
    if (processProof.post_exit_snapshot_non_empty !== true) {
      errors.push("Phase B: post-exit process snapshot was empty");
    }
    if (processProof.packaged_node_count !== 0 || processProof.packaged_node_exec_count !== 0) {
      errors.push(
        `Phase B: detected ${processProof.packaged_node_count} execution(s) of packaged node/main.js: ${JSON.stringify(processProof.packaged_node_processes_seen)}`,
      );
    }
    if (processProof.unauthorized_system_node_count !== 0) {
      errors.push(
        `Phase B: detected ${processProof.unauthorized_system_node_count} unauthorized system node.exe child process(es) under packaged launcher: ${JSON.stringify(processProof.unauthorized_system_node_processes)}`,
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
      errors.push("Phase B: process tree snapshots never observed packaged comma-station-pion executable running under launcher");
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
            `Phase B: spawned launcher ${profile} (pid=${String(pid)}) was never observed executing 'run' in process snapshots`,
          );
        }
        if (requirePionChildObserved && (!Array.isArray(ev.observed_pion_child_pids) || ev.observed_pion_child_pids.length === 0)) {
          errors.push(
            `Phase B: spawned launcher ${profile} (pid=${String(pid)}) never had an observed comma-station-pion child process`,
          );
        }
        if (!ev.exited_at_post_exit) {
          errors.push(
            `Phase B: spawned launcher ${profile} (pid=${String(pid)}) was not confirmed exited in post-exit snapshot`,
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
  takeSnapshot = takeProcessSnapshotSync,
  monitorFactory = startProcessTreeMonitor,
}) {
  const verRun = spawnSync(layout.pion_binary_path, ["--version"], {
    env: childEnv,
    encoding: "utf8",
    timeout: 15_000,
  });
  const versionBanner = String(verRun.stdout ?? "").trim();
  const versionBannerOk = verRun.status === 0 && PION_VERSION_BANNER_RE.test(versionBanner);

  const phaseADataDir = join(workRoot, "phase-a-data");
  mkdirSync(phaseADataDir, { recursive: true });
  const stationJsonPath = join(phaseADataDir, "run", "station.json");
  const breakerJsonPath = join(phaseADataDir, "run", "engine-circuit-breaker.json");

  const monitor = monitorFactory({ pollMs });
  let monitorReady = false;
  let monitorStoppedAt = null;
  let monitorForcedStop = false;
  let rawSnapshots = [];
  let monitorErrors = [];
  let postExitSnapshot = null;
  let readySnapshot = null;
  let recheckSnapshot = null;
  let syncDegradedSnapshotCount = 0;
  let launcherPid = 0;
  let stationJsonReady = false;
  let stationJsonReason = "";
  let stationJsonData = null;
  let launcherExitedEarly = false;
  let liveAfterRecheck = false;
  let recheckOutcome = {
    ok: false,
    ready_pion_pid: 0,
    recheck_pion_pid: 0,
    same_pion_instance_after_recheck: false,
    station_json_consistent: false,
    degraded_snapshot: false,
    reason: "not evaluated",
  };
  let child = null;

  try {
    await monitor.ready;
    monitorReady = true;

    const launchStartMs = Date.now();
    child = spawn(
      layout.launcher_path,
      ["run", "--app", layout.station_app_dir, "--port", "0", "--data", phaseADataDir],
      {
        cwd: workRoot,
        env: childEnv,
        stdio: ["ignore", "pipe", "pipe"],
        windowsHide: true,
      },
    );
    launcherPid = child.pid ?? 0;
    let exited = false;
    child.stdout?.resume();
    child.stderr?.resume();
    child.once("exit", () => {
      exited = true;
    });

    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (existsSync(stationJsonPath)) {
        try {
          const parsed = JSON.parse(readFileSync(stationJsonPath, "utf8").replace(/^\uFEFF/, ""));
          const check = validateLiveStationJson(parsed, { expectedPid: launcherPid, launchStartMs });
          if (check.ok && !exited && pidAlive(launcherPid)) {
            const snapNow = takeSnapshot();
            const liveNow = findLivePionRunChildren(snapNow, {
              launcherPid,
              launcherPath: layout.launcher_path,
              pionBinaryPath: layout.pion_binary_path,
            });
            if (liveNow.degraded) {
              syncDegradedSnapshotCount += 1;
              stationJsonReason = "CIM-degraded snapshot without parent PID attribution";
            } else if (liveNow.launcherAlive && liveNow.children.length > 0) {
              stationJsonReady = true;
              stationJsonData = check;
              readySnapshot = snapNow;
              stationJsonReason = "";
              break;
            } else {
              stationJsonReason = "station.json present but live comma-station-pion run child not yet observed";
            }
          } else {
            stationJsonReason = check.reason || "launcher not alive when station.json appeared";
          }
        } catch (err) {
          stationJsonReason = err instanceof Error ? err.message : String(err);
        }
      }
      if (exited) {
        launcherExitedEarly = true;
        stationJsonReason = stationJsonReason || `launcher exited early (code=${String(child.exitCode)})`;
        break;
      }
      await new Promise((r) => setTimeout(r, 150));
    }

    if (stationJsonReady && readySnapshot) {
      await new Promise((r) => setTimeout(r, Math.max(250, holdMs)));
      if (!exited && pidAlive(launcherPid) && existsSync(stationJsonPath)) {
        try {
          const parsed2 = JSON.parse(readFileSync(stationJsonPath, "utf8").replace(/^\uFEFF/, ""));
          const check2 = validateLiveStationJson(parsed2, { expectedPid: launcherPid, launchStartMs });
          recheckSnapshot = takeSnapshot();
          const priorSyncDegraded = syncDegradedSnapshotCount;
          if (isSnapshotDegraded(recheckSnapshot)) {
            syncDegradedSnapshotCount += 1;
          }
          recheckOutcome = evaluatePhaseARecheck({
            readySnapshot,
            recheckSnapshot,
            readyStationJson: stationJsonData,
            recheckStationJson: check2,
            launcherPid,
            launcherPath: layout.launcher_path,
            pionBinaryPath: layout.pion_binary_path,
            priorSyncDegradedCount: priorSyncDegraded,
          });
          liveAfterRecheck = recheckOutcome.ok;
          if (!recheckOutcome.ok) stationJsonReason = recheckOutcome.reason;
        } catch (err) {
          stationJsonReason = err instanceof Error ? err.message : String(err);
        }
      } else {
        launcherExitedEarly = exited;
        stationJsonReason = "launcher exited or station.json disappeared during steady idle recheck";
      }
    }
  } catch (err) {
    monitorErrors.push(err instanceof Error ? err.message : String(err));
  } finally {
    if (child && child.exitCode === null) {
      terminateProcessTree(child);
      await new Promise((res) => {
        const t = setTimeout(res, 5000);
        child.once("exit", () => {
          clearTimeout(t);
          res();
        });
      });
    }
    const stopped = await monitor.stop();
    rawSnapshots = stopped.snapshots;
    monitorErrors = [...monitorErrors, ...stopped.monitorErrors];
    monitorReady = monitorReady || stopped.monitorReady;
    monitorStoppedAt = stopped.monitorStoppedAt ?? null;
    monitorForcedStop = Boolean(stopped.monitorForcedStop);
  }

  postExitSnapshot = takeSnapshot();
  const circuitBreakerTripped = existsSync(breakerJsonPath);

  const processProof = analyzeProcessSnapshots(rawSnapshots, {
    launcherPath: layout.launcher_path,
    pionBinaryPath: layout.pion_binary_path,
    packagedNodePath: layout.packaged_node_path,
    packagedMainJsPath: layout.packaged_main_js_path,
    unpackedDir,
    spawnedStations: launcherPid > 0 ? [{ profile: "phase_a_idle", pid: launcherPid }] : [],
    postExitSnapshot,
    allowBlackboxProcessStart: false,
    hostNodePath: process.execPath,
    monitorReady,
    monitorErrors,
    monitorStoppedAt,
    monitorForcedStop,
    extraDegradedSnapshotCount: syncDegradedSnapshotCount,
  });

  const phaseAResult = {
    ok: false,
    version_banner_ok: versionBannerOk,
    version_banner: versionBanner,
    launcher_pid: launcherPid,
    ready_pion_pid: recheckOutcome.ready_pion_pid,
    recheck_pion_pid: recheckOutcome.recheck_pion_pid,
    same_pion_instance_after_recheck: recheckOutcome.same_pion_instance_after_recheck,
    station_json_consistent: recheckOutcome.station_json_consistent,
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

/**
 * Full end-to-end installed-package strict Pion smoke runner (Phase A + Phase B).
 */
export async function runInstalledPionSmoke(options) {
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
    started_at: new Date().toISOString(),
    finished_at: "",
    platform: process.platform,
    arch: process.arch,
    feed_url: options.packagePath ? "" : options.feedUrl,
    strict_env: {
      COMMA_STATION_ENGINE: "pion",
      COMMA_STATION_ENGINE_STRICT: "1",
      COMMA_STATION_PION: null,
      COMMA_STATION_NODE: null,
    },
    package: null,
    station_cmd: "",
    phase_a: null,
    phase_b: null,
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

    // 3. Prepare strict pure-Pion child environment (no COMMA_STATION_PION / COMMA_STATION_NODE overrides)
    const childEnv = { ...process.env };
    childEnv.COMMA_STATION_ENGINE = "pion";
    childEnv.COMMA_STATION_ENGINE_STRICT = "1";
    delete childEnv.COMMA_STATION_PION;
    delete childEnv.COMMA_STATION_NODE;
    if (layout.packaged_runner_path && !childEnv.COMMA_STATION_RUNNER) {
      childEnv.COMMA_STATION_RUNNER = layout.packaged_runner_path;
    }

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

    const monitorB = startProcessTreeMonitor({ pollMs: options.pollMs ?? 150 });
    let monitorBReady = false;
    let monitorBStoppedAt = null;
    let monitorBForcedStop = false;
    let blackboxExitCode = 1;
    try {
      await monitorB.ready;
      monitorBReady = true;
      blackboxExitCode = await new Promise((resolveExit, rejectExit) => {
        const child = spawn(
          process.execPath,
          [
            runTsPath,
            "--station-cmd",
            stationCmd,
            "--allow-unsupported",
            "--out",
            scoreboardPath,
            "--log",
            blackboxLogPath,
          ],
          {
            cwd: repoRoot,
            env: childEnv,
            stdio: "inherit",
          },
        );
        child.once("error", rejectExit);
        child.once("exit", (code, signal) => {
          resolveExit(code ?? (signal ? 1 : 1));
        });
      });
    } catch (err) {
      monitorErrorsB.push(err instanceof Error ? err.message : String(err));
    } finally {
      const stopped = await monitorB.stop();
      rawSnapshotsB = stopped.snapshots;
      monitorErrorsB = [...monitorErrorsB, ...stopped.monitorErrors];
      monitorBReady = monitorBReady || stopped.monitorReady;
      monitorBStoppedAt = stopped.monitorStoppedAt ?? null;
      monitorBForcedStop = Boolean(stopped.monitorForcedStop);
    }

    postExitSnapshotB = takeProcessSnapshotSync();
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

    // 7. Analyze Phase B process tree snapshots (exact process_start PID + desktop_instance ownership only)
    const spawnedStations = Array.isArray(scoreboard?.spawned_stations) ? scoreboard.spawned_stations : [];
    const { authorizedPid: authorizedProcessStartPid, desktopLauncherPid } =
      extractAuthorizedBlackboxProcessStart(scoreboard);
    const processProofB = analyzeProcessSnapshots(rawSnapshotsB, {
      launcherPath: layout.launcher_path,
      pionBinaryPath: layout.pion_binary_path,
      packagedNodePath: layout.packaged_node_path,
      packagedMainJsPath: layout.packaged_main_js_path,
      unpackedDir,
      spawnedStations,
      postExitSnapshot: postExitSnapshotB,
      allowBlackboxProcessStart: true,
      hostNodePath: process.execPath,
      authorizedProcessStartPid,
      desktopLauncherPid,
      monitorReady: monitorBReady,
      monitorErrors: monitorErrorsB,
      monitorStoppedAt: monitorBStoppedAt,
      monitorForcedStop: monitorBForcedStop,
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
    report.ok = evaluation.ok;
    report.errors = evaluation.errors;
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
          timeline: compactSnapshots,
          monitor_errors: [...monitorErrorsA, ...monitorErrorsB].slice(0, 30),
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
  console.log(
    `INSTALLED_PION_SMOKE: ok=${String(report.ok)} version=${pkg?.version ?? "unknown"} commit=${pkg?.commit ?? "unknown"} phase_a_ok=${String(pa?.ok)} phase_a_sys_node=${pa?.process_proof?.system_node_count ?? "?"} engine=${sb?.station_engine ?? "unknown"}(verified=${String(sb?.station_engine_verified)}) declared=${sb?.declared_supported_count ?? "?"} passed=${sb?.passed ?? "?"} env_gated=${sb?.env_gated ?? "?"} failed=${sb?.failed ?? "?"} packaged_node=${pb?.packaged_node_count ?? "?"} unauth_sys_node=${pb?.unauthorized_system_node_count ?? "?"} bb_process_start_node=${pb?.expected_blackbox_process_start_node_count ?? 0} pion_children=${pb?.pion_child_pids_seen?.length ?? "?"} report=${reportPath}`,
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
