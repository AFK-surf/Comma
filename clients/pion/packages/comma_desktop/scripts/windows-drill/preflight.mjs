#!/usr/bin/env node
// Fast behavioral preflight for comma-pion-windows-drill.yml (plan job) and local checks:
// 1. Validates workflow dispatch input combinations (fail-fast in seconds before spinning up Windows runners)
//    and writes trimmed, normalized values to GITHUB_OUTPUT.
// 2. Verifies package filename/version parsing against real live-shape/releases.staging.json and
//    live-shape/prod/releases.prod.json and -staging-full.nupkg / -prod-full.nupkg samples.
// 3. Runs candidate drill tests, plus PowerShell parsing and behavioral checks when pwsh is installed.
// 4. On workflow_run (a completed push run of Comma Pion Desktop Staging on main): plans realhop only when that run's
//    publish-inherit job succeeded (autoRealhopWanted); a run that published nothing (superseded, or the Windows build
//    cancelled) plans nothing and exits 0. --resolve-auto-realhop, run by the realhop job once it holds the drill's
//    slot, reads realhop_expect from the two public staging feeds (resolveAutoRealhop).
//
// Usage:
//   node preflight.mjs --self-test
//   ASKED=... TRANSITION_RUN=... HOP1_OVERRIDE=true [CHANNEL=staging|prod] node preflight.mjs --github-output "$GITHUB_OUTPUT"
// CHANNEL (default staging): the Electron app and feeds the twohop scenarios drill; prod runs twohop scenarios only.
//   EVENT_NAME=workflow_run TRIGGER_RUN_ID=... TRIGGER_RUN_NUMBER=... GITHUB_REPOSITORY=... GITHUB_TOKEN=... \
//     node preflight.mjs --github-output "$GITHUB_OUTPUT"
//   TRIGGER_RUN_NUMBER=... PUBLIC_BASE=https://... node preflight.mjs --resolve-auto-realhop --github-output "$GITHUB_OUTPUT"

import { appendFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { signedRelease } from "../publish-release.mjs";
import { signFeed } from "./standalone-feed.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const DEFAULT_TWOHOP = resolve(HERE, "twohop.ps1");
const DEFAULT_LIVE_RELEASES = resolve(HERE, "../inherit-switch/live-shape/releases.staging.json");
const PROD_LIVE_RELEASES = resolve(HERE, "../inherit-switch/live-shape/prod/releases.prod.json");
export const CHANNELS = ["staging", "prod"];

export const FULL_NUPKG_RE = /-(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)(?:-[a-z]+)?-full\.nupkg$/;
export const PION_VERSION_RE = /^2\.0\.0-pion\.([1-9][0-9]*)$/;

export const ALL_DRILL = [
  "plain",
  "locked",
  "conflict",
  "double",
  "realold",
  "stall",
  "slowwin",
  "frozen",
  "selfupdate",
  "firewall",
  "firewall0",
  "fwfail",
];
export const NAMED_DRILL = ["leakcheck", "unreadable", "link", "drivelist"];
export const RELEASE_VERIFY_MODES = ["release_verify"];
export const MESH_E2E_MODES = ["mesh_e2e"];
export const CANDIDATE_DRILLS = ["winvm_btier", "batch_rehearsal"];
export const TWO_HOP_MODES = [
  "twohop",
  "twohopplain",
  "twohophold",
  "twohoph1",
  "twohoph2",
  "twohopbreak",
  "twohopt1",
  "twohopt2",
  "twohophand",
  "twohopqc",
  "twohoppa",
  "twohoplent",
  "twohoprest",
  "restart-now",
  "unified",
  "realhop",
];
// restart-standalone.ps1: two builds with an identity of their own (the comma-pion-<channel>-win-x64 artifacts), no
// Electron app and no hop 1. transition_run is the build whose button is pressed, fix_run the newer one it takes.
export const STANDALONE_MODES = ["restart-now-standalone"];
const FIX_REQUIRED_MODES = new Set(["twohopqc", "twohoppa", "twohophand", "twohoph1", "twohoph2", "restart-now", "unified"]);
// (the build after the bridge)
const THIRD_REQUIRED_MODES = new Set(["unified"]);
const LOOPBACK_HOP1_MODES = new Set([
  "twohop",
  "twohopplain",
  "twohophold",
  "twohoph1",
  "twohoph2",
  "twohophand",
  "twohopqc",
  "twohoppa",
  "twohoplent",
  "twohoprest",
  "restart-now",
  "unified",
]);

function parseBool(v) {
  if (typeof v === "boolean") return v;
  const s = String(v ?? "").trim().toLowerCase();
  if (s === "true" || s === "1") return true;
  if (s === "" || s === "false" || s === "0") return false;
  throw new Error(`invalid boolean value: '${v}'`);
}

function isDigits(s) {
  return /^[0-9]+$/.test(s);
}

export function pionNumber(v) {
  const m = PION_VERSION_RE.exec(v);
  return m ? Number(m[1]) : -1;
}

export function parseFullNupkgVersion(fileName) {
  const m = FULL_NUPKG_RE.exec(String(fileName ?? ""));
  return m ? m[1] : null;
}

export function planAndValidateInputs(raw) {
  const asked = String(raw.scenarios ?? "")
    .replace(/[\s,]+/g, ",")
    .replace(/^,+|,+$/g, "");
  const list = !asked || asked === "all" ? [...ALL_DRILL] : asked.split(",").filter(Boolean);

  const allSet = new Set([...ALL_DRILL, ...NAMED_DRILL]);
  const twoSet = new Set(TWO_HOP_MODES);
  const rvSet = new Set(RELEASE_VERIFY_MODES);
  const meshSet = new Set(MESH_E2E_MODES);
  const scenarios = [];
  const twohop = [];
  const releaseVerify = [];
  const standalone = [];
  const meshE2e = [];
  const candidateDrills = [];

  for (const name of list) {
    if (twoSet.has(name)) {
      if (!twohop.includes(name)) twohop.push(name);
    } else if (STANDALONE_MODES.includes(name)) {
      if (!standalone.includes(name)) standalone.push(name);
    } else if (rvSet.has(name)) {
      if (!releaseVerify.includes(name)) releaseVerify.push(name);
    } else if (meshSet.has(name)) {
      if (!meshE2e.includes(name)) meshE2e.push(name);
    } else if (CANDIDATE_DRILLS.includes(name)) {
      if (!candidateDrills.includes(name)) candidateDrills.push(name);
    } else if (allSet.has(name)) {
      if (!scenarios.includes(name)) scenarios.push(name);
    } else {
      throw new Error(`unknown scenario '${name}'`);
    }
  }

  const transitionRun = String(raw.transition_run ?? "").trim();
  const fixRun = String(raw.fix_run ?? "").trim();
  const thirdRun = String(raw.third_run ?? "").trim();
  const hop1Override = parseBool(raw.hop1_override);
  const realCapRaw = String(raw.realhop_cap_minutes ?? "25").trim() || "25";
  const realExpectRaw = String(raw.realhop_expect ?? "").trim();
  let realExpectClean = realExpectRaw;
  let prodPkgRun = "";
  let prodPkgSha256 = "";
  let stagingPkgRun = "";
  let stagingPkgSha256 = "";
  const channel = String(raw.channel ?? "").trim() || "staging";
  if (!CHANNELS.includes(channel)) {
    throw new Error(`channel must be staging or prod (got '${channel}')`);
  }
  // (drill.ps1's scenarios install the staging app only: a prod run of them would drill staging and say prod)
  if (channel === "prod" && scenarios.length > 0) {
    throw new Error(`channel=prod supports twohop scenarios only (asked: ${scenarios.join(", ")})`);
  }

  if (releaseVerify.length > 0) {
    prodPkgRun = String(raw.prod_pkg_run ?? "").trim();
    prodPkgSha256 = String(raw.prod_pkg_sha256 ?? "").trim().toLowerCase();
    stagingPkgRun = String(raw.staging_pkg_run ?? "").trim();
    stagingPkgSha256 = String(raw.staging_pkg_sha256 ?? "").trim().toLowerCase();
    if (!isDigits(prodPkgRun)) {
      throw new Error("release_verify requires a numeric prod_pkg_run (expected digits only)");
    }
    if (!/^[0-9a-f]{64}$/.test(prodPkgSha256)) {
      throw new Error("release_verify requires a 64-hex prod_pkg_sha256 (expected 64 hexadecimal characters)");
    }
    if (!isDigits(stagingPkgRun)) {
      throw new Error("release_verify requires a numeric staging_pkg_run (expected digits only)");
    }
    if (!/^[0-9a-f]{64}$/.test(stagingPkgSha256)) {
      throw new Error("release_verify requires a 64-hex staging_pkg_sha256 (expected 64 hexadecimal characters)");
    }
  }

  if (standalone.length > 0) {
    // (the same two inputs name another artifact for a two-hop scenario: one run holds one of them, never both)
    if (twohop.length > 0) {
      throw new Error(`${standalone.join(", ")} takes own-identity builds and cannot run beside ${twohop.join(", ")}, which takes inheriting ones`);
    }
    if (!isDigits(transitionRun) || !isDigits(fixRun)) {
      throw new Error(`${standalone.join(", ")} requires numeric transition_run and fix_run (got '${transitionRun}', '${fixRun}')`);
    }
    if (Number(transitionRun) === Number(fixRun)) {
      throw new Error(`${standalone.join(", ")} needs two runs: transition_run and fix_run are both ${transitionRun}`);
    }
  }

  if (twohop.length === 0) {
    return {
      scenarios,
      twohop,
      standalone,
      release_verify: releaseVerify,
      mesh_e2e: meshE2e,
      candidate_drills: candidateDrills,
      normalized: {
        channel,
        transition_run: transitionRun,
        fix_run: fixRun,
        third_run: thirdRun,
        hop1_override: hop1Override ? "true" : "false",
        realhop_cap_minutes: realCapRaw,
        realhop_expect: realExpectClean,
        prod_pkg_run: prodPkgRun,
        prod_pkg_sha256: prodPkgSha256,
        staging_pkg_run: stagingPkgRun,
        staging_pkg_sha256: stagingPkgSha256,
      },
    };
  }

  const hasRealhop = twohop.includes("realhop");
  const loopbackHop1Requested = twohop.filter((m) => LOOPBACK_HOP1_MODES.has(m));
  const nonRealRequested = twohop.filter((m) => m !== "realhop");

  if (hasRealhop && loopbackHop1Requested.length > 0) {
    throw new Error(
      `cannot combine realhop with loopback hop-1 scenarios (${loopbackHop1Requested.join(", ")}): realhop requires hop1_override=false while loopback hop-1 requires hop1_override=true`,
    );
  }

  if (hasRealhop) {
    if (hop1Override) {
      throw new Error("realhop is incompatible with hop1_override=true (realhop must use the real public release feed)");
    }
    if (transitionRun && !isDigits(transitionRun)) {
      throw new Error(`transition_run is not a numeric run id: '${transitionRun}'`);
    }
    if (!/^[1-9][0-9]*$/.test(realCapRaw) || Number(realCapRaw) < 5 || Number(realCapRaw) > 45) {
      throw new Error(`realhop_cap_minutes must be an integer between 5 and 45 (got '${realCapRaw}')`);
    }
    const parts = realExpectRaw.split(",").map((s) => s.trim());
    if (
      parts.length !== 4 ||
      pionNumber(parts[0]) < 1 ||
      pionNumber(parts[2]) < 1 ||
      !/^[0-9A-Fa-f]{64}$/.test(parts[1]) ||
      !/^[0-9A-Fa-f]{64}$/.test(parts[3])
    ) {
      throw new Error(`realhop_expect must be '<v1>,<sha1>,<v2>,<sha2>' (got '${realExpectRaw}')`);
    }
    if (pionNumber(parts[2]) <= pionNumber(parts[0])) {
      throw new Error(`realhop_expect follow-up version (${parts[2]}) must be newer than bridge version (${parts[0]})`);
    }
    realExpectClean = parts.join(",");
  }

  if (nonRealRequested.length > 0 && !isDigits(transitionRun)) {
    throw new Error(`transition_run is required and must be a numeric run id for ${nonRealRequested.join(", ")} (got '${transitionRun}')`);
  }

  if (loopbackHop1Requested.length > 0 && !hop1Override) {
    throw new Error(
      `${loopbackHop1Requested.join(", ")} require hop1_override=true (the released Electron app's Velopack rejects the loopback CA with UnknownIssuer and would time out after 300s)`,
    );
  }

  for (const mode of twohop) {
    if (FIX_REQUIRED_MODES.has(mode) && !isDigits(fixRun)) {
      throw new Error(`${mode} requires a numeric fix_run (got '${fixRun}')`);
    }
    if (THIRD_REQUIRED_MODES.has(mode) && !isDigits(thirdRun)) {
      throw new Error(`${mode} requires a numeric third_run (got '${thirdRun}')`);
    }
  }

  if (fixRun && !isDigits(fixRun)) {
    throw new Error(`fix_run is not a numeric run id: '${fixRun}'`);
  }
  if (thirdRun && !isDigits(thirdRun)) {
    throw new Error(`third_run is not a numeric run id: '${thirdRun}'`);
  }

  return {
    scenarios,
    twohop,
    standalone,
    release_verify: releaseVerify,
    mesh_e2e: meshE2e,
    candidate_drills: candidateDrills,
    normalized: {
      channel,
      transition_run: transitionRun,
      fix_run: fixRun,
      third_run: thirdRun,
      hop1_override: hop1Override ? "true" : "false",
      realhop_cap_minutes: realCapRaw,
      realhop_expect: realExpectClean,
      prod_pkg_run: prodPkgRun,
      prod_pkg_sha256: prodPkgSha256,
      staging_pkg_run: stagingPkgRun,
      staging_pkg_sha256: stagingPkgSha256,
    },
  };
}

// The publish job of comma-pion-desktop-staging.yml whose success means a new follow-up is on the inherit feed.
export const PUBLISH_INHERIT_JOB = "Publish Windows Staging inherit to R2";
export const BRIDGE_FEED = "comma/electron/staging/win32/releases.staging.json";
export const FOLLOWUP_FEED = "comma/pion/staging-inherit/win-x64/releases.staging.json";
export const AUTO_REALHOP_CAP_MINUTES = "25";

// The newest Full 2.0.0-pion.<n> asset of a Velopack releases.<channel>.json, or null.
export function latestPionFull(releasesJson) {
  let best = null;
  for (const a of Array.isArray(releasesJson?.Assets) ? releasesJson.Assets : []) {
    if (a?.Type !== "Full") continue;
    const n = pionNumber(String(a.Version ?? ""));
    if (n < 1 || !/^[0-9A-Fa-f]{64}$/.test(String(a.SHA256 ?? ""))) continue;
    if (!best || n > best.n) best = { version: a.Version, sha256: a.SHA256, n };
  }
  return best;
}

// Whether the triggering run's publish-inherit job succeeded (absent, skipped or failed: no).
export function publishInheritSucceeded(jobs) {
  return jobs.some((j) => j?.name === PUBLISH_INHERIT_JOB && j.conclusion === "success");
}

// All jobs of a run (latest attempt), page by page.
export async function runJobs({ api, repo, runId }) {
  const jobs = [];
  for (let page = 1; page <= 10; page++) {
    const d = await api(`repos/${repo}/actions/runs/${runId}/jobs?filter=latest&per_page=100&page=${page}`);
    const got = Array.isArray(d?.jobs) ? d.jobs : [];
    jobs.push(...got);
    if (got.length < 100) return jobs;
  }
  throw new Error(`run ${runId} has more than 1000 jobs`);
}

// Whether a completed push run of the staging workflow published a follow-up: { skip } when it did not.
export async function autoRealhopWanted({ api, repo, runId, runNumber }) {
  if (!/^[0-9]+$/.test(String(runId)) || !/^[1-9][0-9]*$/.test(String(runNumber))) {
    throw new Error(`workflow_run needs a numeric run id and run number (got '${runId}', '${runNumber}')`);
  }
  const jobs = await runJobs({ api, repo, runId });
  if (publishInheritSucceeded(jobs)) return {};
  const j = jobs.find((x) => x?.name === PUBLISH_INHERIT_JOB);
  return { skip: `run #${runNumber} did not publish (${PUBLISH_INHERIT_JOB}: ${j ? j.conclusion || j.status : "absent"})` };
}

// realhop_expect for the automatic realhop, read once its job holds the drill's slot: the newest bridge and follow-up
// on the public feeds, the follow-up at least the triggering run's own (bounded rereads for the release host's edge to
// catch up; still older fails), checked as a run by hand's input is.
export async function resolveAutoRealhop({ fetchJson, sleep, log = () => {}, runNumber, base, attempts = 7, delayMs = 5000 }) {
  if (!/^[1-9][0-9]*$/.test(String(runNumber))) throw new Error(`the triggering run number is not a number: '${runNumber}'`);
  const root = String(base ?? "").trim().replace(/\/+$/, "");
  if (!/^https:\/\/[^/\s]+/.test(root)) throw new Error(`the public release base must be an https URL (got '${base}')`);
  const want = Number(runNumber);
  let follow = null;
  for (let i = 1; ; i++) {
    follow = latestPionFull(await fetchJson(`${root}/${FOLLOWUP_FEED}`));
    if (follow && follow.n >= want) break;
    const seen = follow ? follow.version : "no 2.0.0-pion Full asset";
    if (i >= attempts) {
      throw new Error(`the follow-up feed still shows ${seen} after ${attempts} reads; run #${runNumber} published 2.0.0-pion.${want}`);
    }
    log(`follow-up feed shows ${seen}, waiting for 2.0.0-pion.${want} (read ${i}/${attempts})`);
    await sleep(delayMs);
  }
  const bridge = latestPionFull(await fetchJson(`${root}/${BRIDGE_FEED}`));
  if (!bridge) throw new Error(`the bridge feed ${BRIDGE_FEED} has no 2.0.0-pion Full asset`);
  const planned = planAndValidateInputs({
    scenarios: "realhop",
    hop1_override: "false",
    realhop_cap_minutes: AUTO_REALHOP_CAP_MINUTES,
    realhop_expect: [bridge.version, bridge.sha256, follow.version, follow.sha256].join(","),
  });
  return planned.normalized.realhop_expect;
}

const emptyPlan = (twohop, cap) => ({
  scenarios: [],
  twohop,
  standalone: [],
  release_verify: [],
  mesh_e2e: [],
  candidate_drills: [],
  normalized: {
    channel: "staging",
    transition_run: "",
    fix_run: "",
    third_run: "",
    hop1_override: "false",
    realhop_cap_minutes: cap,
    realhop_expect: "",
    prod_pkg_run: "",
    prod_pkg_sha256: "",
    staging_pkg_run: "",
    staging_pkg_sha256: "",
  },
});

// The plan job's outputs for any event: workflow_dispatch reads the inputs; workflow_run plans realhop (its
// realhop_expect resolved later, by resolveAutoRealhop) or nothing.
export async function planFromEnv(env, deps) {
  if (env.EVENT_NAME === "workflow_run") {
    const auto = await autoRealhopWanted({ ...deps, repo: env.GITHUB_REPOSITORY, runId: env.TRIGGER_RUN_ID, runNumber: env.TRIGGER_RUN_NUMBER });
    if (auto.skip) {
      deps.log?.(`nothing to drill: ${auto.skip}`);
      return emptyPlan([], "");
    }
    return emptyPlan(["realhop"], AUTO_REALHOP_CAP_MINUTES);
  }
  return planAndValidateInputs({
    scenarios: env.ASKED ?? env.SCENARIOS ?? "",
    transition_run: env.TRANSITION_RUN ?? "",
    fix_run: env.FIX_RUN ?? "",
    third_run: env.THIRD_RUN ?? "",
    hop1_override: env.HOP1_OVERRIDE ?? "false",
    realhop_cap_minutes: env.REALHOP_CAP_MINUTES ?? "25",
    realhop_expect: env.REALHOP_EXPECT ?? "",
    channel: env.CHANNEL ?? "",
    prod_pkg_run: env.PROD_PKG_RUN ?? "",
    prod_pkg_sha256: env.PROD_PKG_SHA256 ?? "",
    staging_pkg_run: env.STAGING_PKG_RUN ?? "",
    staging_pkg_sha256: env.STAGING_PKG_SHA256 ?? "",
  });
}

export function verifyPackageParsing(liveReleasesJson, label = "live-shape/releases.staging.json") {
  const assets = Array.isArray(liveReleasesJson?.Assets) ? liveReleasesJson.Assets : [];
  if (assets.length === 0) {
    throw new Error(`${label} has no Assets`);
  }
  let fullChecked = 0;
  let deltaChecked = 0;
  for (const asset of assets) {
    const parsed = parseFullNupkgVersion(asset.FileName);
    if (asset.Type === "Full") {
      fullChecked++;
      if (parsed !== asset.Version) {
        throw new Error(`failed to parse real Full asset '${asset.FileName}' (expected '${asset.Version}', got '${parsed ?? ""}')`);
      }
    } else if (asset.Type === "Delta") {
      deltaChecked++;
      if (parsed !== null) {
        throw new Error(`unexpectedly matched real Delta asset '${asset.FileName}'`);
      }
    }
  }
  if (fullChecked === 0 || deltaChecked === 0) {
    throw new Error(`expected both Full and Delta assets in ${label} (full=${fullChecked}, delta=${deltaChecked})`);
  }

  const realPionSamples = [
    ["surf.comma.desktop.staging-2.0.0-pion.3-staging-full.nupkg", "2.0.0-pion.3"],
    ["surf.comma.desktop.staging-2.0.0-pion.9-staging-full.nupkg", "2.0.0-pion.9"],
    ["surf.comma.desktop.staging-2.0.0-pion.10-staging-full.nupkg", "2.0.0-pion.10"],
    ["surf.comma.desktop.staging-2.0.0-pion.11-staging-full.nupkg", "2.0.0-pion.11"],
    ["surf.comma.desktop.staging-2.0.0-pion.42-full.nupkg", "2.0.0-pion.42"],
    ["surf.comma.desktop-2.0.0-pion.1-prod-full.nupkg", "2.0.0-pion.1"],
    ["surf.comma.desktop-2.0.0-pion.12-prod-full.nupkg", "2.0.0-pion.12"],
  ];
  for (const [fileName, expectedVer] of realPionSamples) {
    const parsed = parseFullNupkgVersion(fileName);
    if (parsed !== expectedVer || pionNumber(expectedVer) < 1) {
      throw new Error(`failed to parse Pion package '${fileName}' (expected '${expectedVer}', got '${parsed ?? ""}')`);
    }
  }
  for (const bad of [
    "surf.comma.desktop.staging-2.0.0-pion.11-staging-delta.nupkg",
    "surf.comma.desktop-2.0.0-pion.1-prod-delta.nupkg",
    "Comma-1.0.24-staging.6271-Setup.exe",
    "Comma-1.0.24-Setup.exe",
    "releases.staging.json",
    "releases.prod.json",
  ]) {
    if (parseFullNupkgVersion(bad) !== null) {
      throw new Error(`unexpectedly matched non-full filename '${bad}'`);
    }
  }
  for (const badVer of ["2.0.0-pion.0", "1.0.24-staging.6271", "2.0.0-pion.11-extra", ""]) {
    if (pionNumber(badVer) !== -1) {
      throw new Error(`unexpectedly accepted invalid Pion version '${badVer}'`);
    }
  }
  return { fullChecked, deltaChecked, pionChecked: realPionSamples.length };
}

function verifyDrillScripts() {
  // Use the system search path for Python when a caller clears PATH to omit PowerShell.
  const fallbackPath = process.platform === "win32" ? undefined : "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";
  const tests = spawnSync("python3", ["-m", "unittest", "test_candidate_drill"], {
    cwd: HERE, encoding: "utf8", timeout: 120_000,
    env: { ...process.env, PATH: process.env.PATH || fallbackPath, PYTHONDONTWRITEBYTECODE: "1" },
  });
  if (tests.status !== 0) {
    throw new Error("candidate drill tests failed: " + (tests.error?.message || tests.stderr || tests.stdout));
  }
  process.stderr.write(tests.stderr);
  return verifyWithPwshIfAvailable(DEFAULT_TWOHOP);
}

export function verifyWithPwshIfAvailable(twohopPath) {
  const probe = spawnSync("pwsh", ["--version"], { encoding: "utf8" });
  if (probe.error || probe.status !== 0) {
    return { ran: false, reason: "pwsh not installed" };
  }
  const psCheck = `
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
$path = $env:TWOHOP_PATH
. (Join-Path (Split-Path -Parent $path) "settings-check.ps1")
if ((Settings-FirstRail (ConvertFrom-Json '{"sidebarNavOrder":[]}')) -cne "<empty>") { throw "empty rail must have a diagnostic" }
if ((Settings-FirstRail (ConvertFrom-Json '{"sidebarNavOrder":["tasks","home"]}')) -cne "tasks") { throw "wrong first rail item" }
# The settings import's record, by the build installed: a clock of 25 s a read, each store read the next of $records.
function Test-DoneRecord([string]$exeWords, [string[]]$records) {
  $InstallRoot = Join-Path ([System.IO.Path]::GetTempPath()) "settings-check-$([guid]::NewGuid())"
  $ExeName = "comma.exe"; $PionData = Join-Path $InstallRoot "data"; $Summary = @{}
  $script:PrefsSeen = @{}; $script:DoneSaid = $null; $script:Reads = 0; $script:Clock = [datetime]"2026-01-01"
  function Settings-Untouched($step) { }
  function Say($text) { }
  function Start-Sleep { }
  function Get-Date { $script:Clock = $script:Clock.AddSeconds(25); $script:Clock }
  function Settings-Store() {
    $done = $records[[Math]::Min($script:Reads, $records.Count - 1)]; $script:Reads++
    [ordered]@{ prefs = [ordered]@{}; locale = ""; done = $done }
  }
  function Verdict($step, $what, $ok, $detail) { if ($what -like "the import is recorded done*") { $script:DoneSaid = [bool]$ok } }
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $InstallRoot "current")
  try {
    # (as Check-Settings joins it)
    [System.IO.File]::WriteAllText((Join-Path $InstallRoot "current\\$ExeName"), $exeWords)
    Check-Settings "T7"
  } finally { Remove-Item -LiteralPath $InstallRoot -Recurse -Force }
  if ($null -eq $script:DoneSaid) { throw "the import's record was not judged" }
  $script:DoneSaid
}
$older = "settings import: "; $newer = "settings import: config import: "
if (-not (Test-DoneRecord $newer @("2"))) { throw "a newer build's record 2 must pass" }
if (Test-DoneRecord $newer @("true")) { throw "a newer build that leaves an older build's record must fail" }
if (-not (Test-DoneRecord $newer @("true", "2"))) { throw "an older build's record must be waited over for the newer build's" }
if (-not (Test-DoneRecord $older @("true"))) { throw "an older build's record true must pass" }
if (Test-DoneRecord $older @("2")) { throw "an older build never writes 2" }
if (Test-DoneRecord $newer @("")) { throw "no record must fail" }
. (Join-Path (Split-Path -Parent $path) "core-check.ps1")
# (twohop.ps1's reader, which core-check.ps1 uses)
function Read-SharedBytes([string]$Path) { , [System.IO.File]::ReadAllBytes($Path) }
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("core-check-" + [guid]::NewGuid().ToString("n"))
$null = New-Item -ItemType Directory -Path (Join-Path $root "core"), (Join-Path $root "blender")
try {
  $a = Join-Path $root "core/a.sqlite"
  [System.IO.File]::WriteAllText($a, "one"); [System.IO.File]::WriteAllText((Join-Path $root "blender/apps.json"), "{}")
  $when = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
  [System.IO.File]::SetLastWriteTimeUtc($a, $when)
  $before = Core-Files $root
  if ($before.Count -ne 2 -or @(Core-FilesDiffer $before (Core-Files $root)).Count -ne 0) { throw "unchanged files must be the same" }
  [System.IO.File]::WriteAllText($a, "two"); [System.IO.File]::SetLastWriteTimeUtc($a, $when)
  if (@(Core-FilesDiffer $before (Core-Files $root)).Count -ne 1) { throw "other bytes of the same size and time must be seen" }
  [System.IO.File]::WriteAllText($a, "one"); [System.IO.File]::SetLastWriteTimeUtc($a, $when.AddSeconds(1))
  if (@(Core-FilesDiffer $before (Core-Files $root)).Count -ne 1) { throw "another modification time must be seen" }
  [System.IO.File]::SetLastWriteTimeUtc($a, $when)
  [System.IO.File]::WriteAllText((Join-Path $root "core/a.sqlite-shm"), "")
  if (@(Core-FilesDiffer $before (Core-Files $root)).Count -ne 1) { throw "a new file must be seen" }
  [System.IO.File]::Delete((Join-Path $root "core/a.sqlite-shm")); [System.IO.File]::Delete($a)
  if (@(Core-FilesDiffer $before (Core-Files $root)).Count -ne 1) { throw "a file gone must be seen" }
} finally { [System.IO.Directory]::Delete($root, $true) }
$devices = @(ConvertFrom-Json '[{"deviceId":"d1","name":"One","voiceKeyId":"v1","createdAt":1798203488154,"confirmed":true},{"deviceId":"d2","name":"Two","voiceKeyId":"v2","createdAt":2,"confirmed":true}]')
$kept = '[{"deviceId":"d1","connectorToken":"tok-d1","voiceKeyId":"v1","name":"One","createdAt":1798203488154,"confirmed":true},{"deviceId":"d2","connectorToken":"tok-d2","voiceKeyId":"v2","name":"Two","createdAt":2,"confirmed":true}]'
if (@(Core-DevicesDiffer (ConvertFrom-Json $kept) $devices "tok-").Count -ne 0) { throw "the same devices must pass" }
foreach ($bad in @('"tok-d2"', '"v2"', '"Two"', '"d2"', '1798203488154')) {
  $other = if ($bad.StartsWith('"')) { '"other"' } else { "7" }
  $said = @(Core-DevicesDiffer (ConvertFrom-Json $kept.Replace($bad, $other)) $devices "tok-")
  if ($said.Count -lt 1) { throw "a device with another $bad must be seen" }
  if (($said -join " ") -match "tok-") { throw "a device's token must not be said" }
}
if (@(Core-DevicesDiffer (ConvertFrom-Json "[]") $devices "tok-").Count -ne 2) { throw "devices not there must be seen" }
if (-not (Core-RowsRead @(ConvertFrom-Json '[{"check":"a","of":1,"missing":[]}]'))) { throw "rows with something looked for are an answer" }
# The step's look at a build: \$exeWords its program (none: no such file), \$answers what core-check.py says a side.
function Test-CheckCore([string]$step, $exeWords, [hashtable]$answers, [bool]$planted = $false, $electronNow = "1", $imports = @(), $before = $null) {
  $InstallRoot = Join-Path ([System.IO.Path]::GetTempPath()) "core-check-$([guid]::NewGuid().ToString('n'))"
  $ExeName = "comma.exe"; $PionData = $InstallRoot; $ElectronData = $InstallRoot; $Work = $InstallRoot; $Canary = "x"; $Summary = @{ core_import_T6 = $before }
  $script:Told = ""
  $script:Said = [System.Collections.Generic.List[object]]::new(); $script:Clock = [datetime]"2026-01-01"
  $script:CoreSeen = [ordered]@{ a = "1" }; $script:CoreJudged = $false; $script:CoreOwn = $false
  function Say($text) { $script:Told += $text }
  function Start-Sleep { }
  function Get-Date { $script:Clock = $script:Clock.AddSeconds(25); $script:Clock }
  function Core-Rows([string]$side, [string]$data) { $answers[$side] }
  function Core-Devices($seed) { }
  function Core-Files($root) { [ordered]@{ a = $electronNow } }
  function Log-NewLines($step) { $imports }
  function Verdict($step, $what, $ok, $detail) { $script:Said.Add([pscustomobject]@{ what = $what; ok = [bool]$ok }) }
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $InstallRoot "current")
  try {
    if ($null -ne $exeWords) { [System.IO.File]::WriteAllText((Join-Path $InstallRoot "current\\$ExeName"), $exeWords) }
    [System.IO.File]::WriteAllText((Join-Path $Work "drill-core-seed.json"), '{"devices":[{"deviceId":"d1"}]}')
    if ($planted) { Core-Own $step }
    Check-Core $step
  } finally { Remove-Item -LiteralPath $InstallRoot -Recurse -Force }
  [pscustomobject]@{ rows = $script:Said.Count; red = @($script:Said | Where-Object { -not $_.ok }).Count; unseen = @(Core-NotShown).Count; taken = @($script:Said | Where-Object { $_.what -like "taken from*" }).Count; told = $script:Told }
}
function Core-Said($of, [string]$missing) { [ordered]@{ error = ""; rows = @([pscustomobject]@{ check = "a"; of = $of; missing = @($missing | Where-Object { $_ }) }) } }
$whole = @{ pion = (Core-Said 2 ""); plant = (Core-Said 3 ""); own = (Core-Said 3 "") }
$takes = "x comma-legacy-core- x"
$r = Test-CheckCore "T6" "an older build" $whole
if ($r.rows -ne 1 -or $r.red -ne 0 -or $r.unseen -ne 1) { throw "a build that takes nothing: one row says so, and the outcome does ($($r | ConvertTo-Json -Compress))" }
$r = Test-CheckCore "T6" $null $whole
if ($r.red -ne 1 -or $r.unseen -ne 1) { throw "a program that cannot be read must fail at T6" }
$r = Test-CheckCore "T7" "an older build" $whole
if ($r.rows -lt 2 -or $r.unseen -ne 0) { throw "T7 is judged whatever its build says" }
foreach ($step in @("T6", "T7")) {
  $r = Test-CheckCore $step $takes $whole
  if ($r.rows -lt 2 -or $r.red -ne 0 -or $r.unseen -ne 0) { throw "a build that took it all must pass at $step" }
}
if ((Test-CheckCore "T7" $takes @{ pion = (Core-Said 2 "lost") }).red -ne 1) { throw "what was not taken must fail" }
$plain = (Test-CheckCore "T7" $takes $whole).rows
$r = Test-CheckCore "T7" $takes $whole $true
if ($r.red -ne 0 -or $r.rows -ne $plain + 2) { throw "this app's own data is looked at before and after hop 2" }
if ((Test-CheckCore "T7" $takes $whole $false "2").red -ne 1) { throw "an Electron app's file changed must fail" }
if ((Test-CheckCore "T7" $takes @{ pion = [ordered]@{ error = "python exit 1"; rows = @() } }).red -ne 1) { throw "core-check.py ending in an error must fail" }
# (an import at T7 is a second one only where hop 1's build took it all)
$again = @("x config import: desk: taken")
foreach ($c in @(
  @{ before = [ordered]@{ complete = $true }; lines = $again; red = 1 }, @{ before = [ordered]@{ complete = $true }; lines = @(); red = 0 },
  @{ before = [ordered]@{ complete = $false }; lines = $again; red = 0 }, @{ before = "not in this build"; lines = $again; red = 0 }
)) {
  if ((Test-CheckCore "T7" $takes $whole $false "1" $c.lines $c.before).red -ne $c.red) { throw "an import at T7 after $($c.before | ConvertTo-Json -Compress) with $($c.lines.Count) lines must give $($c.red) red" }
}
# (what no Windows computer can show is judged, never counted as taken)
foreach ($lost in @("", "keepAwakeWhenLidClosed")) {
  $both = Core-Said 2 ""
  $both.rows += [pscustomobject]@{ check = "NOT SHOWN TAKEN: b"; of = 2; missing = @($lost | Where-Object { $_ }) }
  $one = Test-CheckCore "T7" $takes $whole
  $r = Test-CheckCore "T7" $takes @{ pion = $both }
  if ($r.rows -ne $one.rows + 1 -or $r.taken -ne $one.taken -or $r.told -notlike "*2 of 2 taken*" -or $r.red -ne [int][bool]$lost) { throw "a row that shows nothing taken must be judged and not counted ($($r | ConvertTo-Json -Compress))" }
}
foreach ($side in @("plant", "own")) {
  foreach ($bad in @((Core-Said 3 "draft"), [ordered]@{ error = "python exit 1"; rows = @() })) {
    $answers = $whole.Clone(); $answers[$side] = $bad
    if ((Test-CheckCore "T7" $takes $answers $true).red -ne 1) { throw "this app's own data not there must fail: $side" }
  }
}
foreach ($none in @('[]', '[{"check":"a","of":0,"missing":[]}]')) { if (Core-RowsRead @(ConvertFrom-Json $none)) { throw "nothing looked for must be no answer: $none" } }
# Stop in input validation, before any Windows side effects.
$inputs = @{ Work = "unused"; OldSetup = "unused"; OldVersion = "unused"; FeedBase = "unused"; RestMinutes = -1 }
try { & $path @inputs -Real; throw "accepted invalid rest duration" } catch {
  if ($_.Exception.Message -notlike "-RestMinutes must be*") { throw }
}
foreach ($missing in @("ElectronExe", "SeedBundle")) {
  $seed = @{ ElectronExe = "electron"; SeedBundle = "seed" }
  $seed.Remove($missing)
  try { & $path @inputs @seed; throw "accepted incomplete seed" } catch {
    if ($_.Exception.Message -notlike "A signed-in drill needs*") { throw }
  }
}
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
if ($errors -and $errors.Count -gt 0) {
  $msg = ($errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join "; "
  throw "PowerShell syntax error(s): $msg"
}
# (restart-now: refused without a fix package, and beside another way to hop 2)
$loop = $inputs.Clone(); $loop["RestMinutes"] = 0; $loop["ElectronExe"] = "electron"; $loop["SeedBundle"] = "seed"
foreach ($c in @(
  @{ more = @{}; says = "scenario requires -Fix*" },
  @{ more = @{ Fix = "fix"; HandApply = $true }; says = "-RestartNow applies hop 2*" },
  @{ more = @{ Fix = "fix"; Hop2Fault = "H1" }; says = "-RestartNow applies hop 2*" },
  @{ more = @{ Fix = "fix"; Lent = $true }; says = "-RestartNow applies hop 2*" }
)) {
  $more = $c.more
  $said = ""; try { & $path @loop @more -Hop1Override -RestartNow } catch { $said = $_.Exception.Message }
  if ($said -notlike $c.says) { throw "restart-now input refusal: expected '$($c.says)', got '$said'" }
}
# (twohoppa: refused without a fix package, and beside conflicting modes)
foreach ($c in @(
  @{ more = @{}; says = "scenario requires -Fix*" },
  @{ more = @{ Fix = "fix"; QuickChat = $true }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; Lent = $true }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; HandApply = $true }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; BreakRoute = $true }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; Fault = "t1" }; says = "-PointAsk runs the Point to Ask*" },
  @{ more = @{ Fix = "fix"; RestMinutes = 1 }; says = "-PointAsk runs the Point to Ask*" }
)) {
  $call = $loop.Clone()
  foreach ($k in $c.more.Keys) { $call[$k] = $c.more[$k] }
  $said = ""; try { & $path @call -Hop1Override -PointAsk } catch { $said = $_.Exception.Message }
  if ($said -notlike $c.says) { throw "twohoppa input refusal: expected '$($c.says)', got '$said'" }
}
$PionData = "C:/keep/pion-data"; $HostLogs = "C:/keep/host-logs"
. (Join-Path (Split-Path -Parent $path) "pointask-probe-check.ps1")
if ($PionData -cne "C:/keep/pion-data" -or $HostLogs -cne "C:/keep/host-logs") { throw "dot-sourcing pointask-probe-check.ps1 must not overwrite caller PionData/HostLogs" }
if (@(Test-PointAskProbe $null | Where-Object { $_.ok }).Count -ne 0) { throw "Test-PointAskProbe null must fail all 3 checks" }
$paWin32 = @([pscustomobject]@{ FrameworkId = "Win32"; IsButton = $true; Name = "Close" })
$paOpen = @([pscustomobject]@{ FrameworkId = "mbui"; IsButton = $true; Name = "Close settings" })
$paMain = @([pscustomobject]@{ FrameworkId = "mbui"; IsButton = $true; Name = "New chat" })
$paSt = @{ n = 0; esc = 0 }
if (Wait-SettingsModalClosed { $paSt.n++; if ($paSt.n -eq 1) { return $paWin32 }; return $paOpen } { $paSt.esc++ } @("Close settings") @("Keyboard shortcuts") @("Point to Ask") 100 15) { throw "Wait-SettingsModalClosed must not pass on Win32-only then settings-open" }
if ($paSt.esc -ne 1) { throw "Wait-SettingsModalClosed must send Esc once when settings still open" }
if (Wait-SettingsModalClosed { @() } { } @("Close settings") @("Keyboard shortcuts") @("Point to Ask") 60 15) { throw "Wait-SettingsModalClosed must fail on empty tree" }
if (-not (Wait-SettingsModalClosed { $paMain } { } @("Close settings") @("Keyboard shortcuts") @("Point to Ask") 60 15)) { throw "Wait-SettingsModalClosed must pass on mbui non-settings snapshot" }
foreach ($c in @(
  @{ more = @{ Fix = "fix" }; says = "-Unified requires*" },
  @{ more = @{ Fix = "fix"; Third = "third"; RestartNow = $true }; says = "-Unified follows*" }
)) {
  $more = $c.more
  $said = ""; try { & $path @loop @more -Hop1Override -Unified } catch { $said = $_.Exception.Message }
  if ($said -notlike $c.says) { throw "unified input refusal: expected '$($c.says)', got '$said'" }
}
foreach ($dep in @("hop2-faults.ps1", "restart-now.ps1", "unified-hop.ps1", "restart-standalone.ps1", "quickchat-probe.ps1", "pointask-probe.ps1", "pointask-probe-check.ps1", "settings-check.ps1", "core-check.ps1", "firewall.ps1", "release-verify.ps1", "hand-verify.ps1", "hand-verify-check.ps1", "lsun-batch-verify.ps1", "lsun-batch-verify-check.ps1",
                   "winvm-btier.ps1", "winvm-cases.ps1", "winvm-btier-check.ps1")) {
  $depPath = Join-Path (Split-Path -Parent $path) $dep
  if (-not (Test-Path -LiteralPath $depPath -PathType Leaf)) {
    throw "missing required PowerShell script $dep at $depPath"
  }
  $depErrors = $null
  $depAst = [System.Management.Automation.Language.Parser]::ParseFile($depPath, [ref]$null, [ref]$depErrors)
  if ($depErrors -and $depErrors.Count -gt 0) { throw "PowerShell syntax error(s) in $($dep): $(($depErrors | ForEach-Object { $_.Message }) -join '; ')" }
  if ($dep -ceq "release-verify.ps1") {
    foreach ($rvFn in @("Test-SecondRestartAuth", "Test-SqliteTablesOutput", "Test-CacheLogHealthy", "Test-SecondRestartGate")) {
      $rvNode = $depAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $rvFn }, $true)
      if (-not $rvNode) { throw "missing function $rvFn in release-verify.ps1" }
      Invoke-Expression $rvNode.Extent.Text
    }
    $aOk = Test-SecondRestartAuth "AUTH_OK GET /v1/comma/me/profile\`n"
    if (-not $aOk.ok) { throw "expected AUTH_OK me/profile to pass" }
    $a401 = Test-SecondRestartAuth "GET /v1/comma/me/profile\`nAUTH_401 GET /v1/comma/me/profile\`n"
    if ($a401.ok -or -not $a401.auth_401) { throw "expected AUTH_401 to fail second-restart auth" }
    $aMixed = Test-SecondRestartAuth "AUTH_OK GET /v1/comma/me/profile\`nAUTH_401 GET /v1/comma/workspaces\`n"
    if ($aMixed.ok) { throw "expected mixed AUTH_OK + AUTH_401 to fail" }
    $aPathOnly = Test-SecondRestartAuth "GET /v1/comma/me/profile\`n"
    if ($aPathOnly.ok) { throw "expected path-only line without AUTH_OK to fail" }
    $aRelogin = Test-SecondRestartAuth "POST /v1/comma/auth/email/login\`nAUTH_OK GET /v1/comma/me/profile\`n"
    if ($aRelogin.ok) { throw "expected relogin line to fail" }
    if ((Test-SqliteTablesOutput 1 '{"count":1,"tables":["kv"]}' @("kv")).ok) { throw "expected non-zero sqlite exit to fail" }
    if ((Test-SqliteTablesOutput 0 '{"count":0,"tables":[]}' @("kv")).ok) { throw "expected empty sqlite db to fail" }
    if ((Test-SqliteTablesOutput 0 '{"count":1,"tables":["other"]}' @("kv")).ok) { throw "expected sqlite db missing kv table to fail" }
    if (-not (Test-SqliteTablesOutput 0 '{"count":1,"tables":["kv"]}' @("kv")).ok) { throw "expected valid sqlite db with kv table to pass" }
    $cDamaged = Test-CacheLogHealthy "cache: damaged database preserved\`ncache: on the device\`n"
    if ($cDamaged.ok -or -not $cDamaged.bad_cache) { throw "expected damaged database preserved log to fail even with cache: on the device" }
    $cHealthy = Test-CacheLogHealthy "cache: on the device\`n"
    if (-not $cHealthy.ok -or $cHealthy.bad_cache) { throw "expected clean cache: on the device log to pass" }
    if (Test-SecondRestartGate $false $true $true $true $true $true) { throw "expected failed launch1 sqlite check to fail second-restart gate even when launch2 has kv" }
    if (-not (Test-SecondRestartGate $true $true $true $true $true $true)) { throw "expected healthy launch1 and launch2 checks to pass second-restart gate" }
  }
}
# restart-now: a healthy restart passes every check; each thing gone wrong fails its own check and no other
. (Join-Path (Split-Path -Parent $path) "restart-now.ps1")
function Restart-Failed([hashtable]$Change) {
  $t = [datetime]"2026-12-25T10:00:00"
  $seen = @{ old_pid = 10; pressed_at = $t.AddSeconds(-1.5); handed_at = $t; how = "button"; exit_at = $t.AddSeconds(4); exit_code = 0; left = @(); update_code = 0; new_pid = 20; new_parent = "15 (Update.exe)"; steady_s = 60.2; answered = 110; silent_s = 1.2; crashes = @() }
  foreach ($k in $Change.Keys) { $seen[$k] = $Change[$k] }
  $rows = @(Test-RestartNow ([pscustomobject]$seen) 22 60 10)
  if ($rows.Count -ne 8) { throw "restart-now: $($rows.Count) checks" }
  @(for ($i = 0; $i -lt $rows.Count; $i++) { if (-not $rows[$i].ok) { $i } }) -join ","
}
$t = [datetime]"2026-12-25T10:00:00"
foreach ($c in @(
  @{ name = "healthy"; change = @{}; fails = "" },
  @{ name = "the start's own hand-over, not the button's"; change = @{ how = "start" }; fails = "0" },
  @{ name = "no hand-over"; change = @{ handed_at = $null; how = "" }; fails = "0,1" },
  @{ name = "never ended"; change = @{ exit_at = $null; exit_code = $null }; fails = "1" },
  @{ name = "ended by its own forced end"; change = @{ exit_at = $t.AddSeconds(25) }; fails = "1" },
  @{ name = "ended by Update.exe"; change = @{ exit_at = $t.AddSeconds(61); exit_code = 1 }; fails = "1" },
  @{ name = "its end's time not there yet"; change = @{ exit_at = [datetime]"1601-01-01" }; fails = "1" },
  @{ name = "ended before the press"; change = @{ exit_at = $t.AddSeconds(-2) }; fails = "1" },
  @{ name = "crashed as it quit"; change = @{ exit_code = -1073741819 }; fails = "1" },
  @{ name = "one process left"; change = @{ left = @("11 comma-station.exe") }; fails = "2" },
  @{ name = "Update.exe never seen"; change = @{ update_code = $null }; fails = "3" },
  @{ name = "Update.exe failed"; change = @{ update_code = 1 }; fails = "3" },
  @{ name = "nothing started"; change = @{ new_pid = 0; steady_s = 0.0; answered = 0 }; fails = "4,5,6" },
  @{ name = "ended soon after its start"; change = @{ steady_s = 12.0 }; fails = "5" },
  @{ name = "no window"; change = @{ answered = 0 }; fails = "6" },
  @{ name = "hung"; change = @{ silent_s = 10.5 }; fails = "6" },
  @{ name = "one crash"; change = @{ crashes = @("crash-1-20.txt") }; fails = "7" }
)) {
  $got = Restart-Failed $c.change
  if ($got -cne $c.fails) { throw "restart-now, $($c.name): expected failed checks '$($c.fails)', got '$got'" }
}
# restart-now-standalone: the same rows with the installer in Update.exe's place, then who opened the new build and what
# the folder holds; the releases read as they are, a changed or older one refused
$alone = Join-Path (Split-Path -Parent $path) "restart-standalone.ps1"
$aloneAst = [System.Management.Automation.Language.Parser]::ParseFile($alone, [ref]$null, [ref]$null)
# A window whose app tells no widgets still has its frame's, named, which are Windows' own: not taken for the app's.
$el = { param($Framework, $Name) [pscustomobject]@{ Current = [pscustomobject]@{ FrameworkId = $Framework; Name = $Name } } }
$frame = @((& $el "Win32" "Comma Staging"), (& $el "Win32" "System Menu Bar"), (& $el "Win32" "Minimize"), (& $el "Win32" "Close"), (& $el "" ""))
if ((Restart-Own $frame) -ne 0) { throw "Restart-Own: a window's frame taken for the app's widgets" }
if ((Restart-Own @()) -ne 0) { throw "Restart-Own: nothing told" }
if ((Restart-Own (@($frame) + @(& $el "mbui" "Email"))) -ne 1) { throw "Restart-Own: the app's own widget not counted" }
foreach ($c in @(@('"C:/u/x.exe" --updated /S --force-run --wait-pid 123 "/D=C:/p"', $true), @('"C:/u/x.exe" --updated /S --force-run --wait-pid 123', $true), @('"C:/u/x.exe" --updated /S --force-run --wait-pid 1234 "/D=C:/p"', $false), @('"C:/u/x.exe" --updated /S', $false))) {
  if ((Restart-WaitsFor $c[0] 123) -ne $c[1]) { throw "Restart-WaitsFor: $($c[0])" }
}
# A process with an exit code that Windows has not ended yet has no end's time: not taken for ended.
$ending = [pscustomobject]@{ HasExited = $true; ExitCode = 0; gone = $false }
$ending | Add-Member ScriptMethod WaitForExit { param($Ms) $this.gone }
if (Restart-Ended $ending) { throw "Restart-Ended: a process still ending taken for ended" }
$ending.gone = $true
if (-not (Restart-Ended $ending)) { throw "Restart-Ended: an ended process not seen" }
foreach ($fn in @("Read-Release", "New-Feed", "Assert-Newer", "Read-Package", "Read-HandOver", "Test-RestartStandalone")) {
  $node = $aloneAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn }, $true)
  if (-not $node) { throw "missing function $fn in restart-standalone.ps1" }
  Invoke-Expression $node.Extent.Text
}
foreach ($c in @(
  @{ name = "healthy"; change = @{}; fails = "" },
  @{ name = "ended before the hand-over: installed as it quit, never opened"; change = @{ handed_at = $null; how = "no installer told to wait for the app"; installer_pid = 0; update_code = $null; new_pid = 0; new_parent = ""; steady_s = 0.0; answered = 0 }; fails = "0,1,3,4,5,6,8" },
  @{ name = "handed over, not to open the app again"; change = @{ how = "not to open the app again"; new_pid = 0; new_parent = ""; steady_s = 0.0; answered = 0 }; fails = "0,4,5,6,8" },
  @{ name = "ended by the installer"; change = @{ exit_at = $t.AddSeconds(30.4); exit_code = 1 }; fails = "1" },
  @{ name = "the folder still held: the old build opened again"; change = @{ update_code = 2; installed_code = "41"; installed_sha256 = "aa" }; fails = "3,9" },
  @{ name = "opened by another process"; change = @{ new_parent = "99" }; fails = "8" },
  @{ name = "another build in the folder"; change = @{ installed_code = "41" }; fails = "9" },
  @{ name = "another program in the folder"; change = @{ installed_sha256 = "aa" }; fails = "9" },
  @{ name = "one process left"; change = @{ left = @("11 synch.exe") }; fails = "2" },
  @{ name = "hung"; change = @{ silent_s = 10.5 }; fails = "6" },
  @{ name = "one crash"; change = @{ crashes = @("crash-1-20.txt") }; fails = "7" }
)) {
  $seen = @{ old_pid = 10; pressed_at = $t.AddSeconds(-1.5); handed_at = $t; how = "force-run"; exit_at = $t.AddSeconds(2); exit_code = 0; left = @(); update_code = 0; installer_pid = 15; new_pid = 20; new_parent = "15"; steady_s = 60.2; answered = 110; silent_s = 1.2; installed_code = "42"; installed_sha256 = "BB"; crashes = @() }
  foreach ($k in $c.change.Keys) { $seen[$k] = $c.change[$k] }
  $rows = @(Test-RestartStandalone ([pscustomobject]$seen) ([pscustomobject]@{ code = 42; app_sha256 = "bb" }) 30 60 10)
  if ($rows.Count -ne 10) { throw "restart-now-standalone: $($rows.Count) checks" }
  $got = @(for ($i = 0; $i -lt $rows.Count; $i++) { if (-not $rows[$i].ok) { $i } }) -join ","
  if ($got -cne $c.fails) { throw "restart-now-standalone, $($c.name): expected failed checks '$($c.fails)', got '$got'" }
}
$handed = Read-HandOver @("2026-12-25T10:00:00Z C:/u/Comma-Staging-42-x64-win.exe not applied: the app or the system is on its way out", "2026-12-25T10:00:03Z C:/u/Comma-Staging-42-x64-win.exe run: this one quits")
if ($null -eq $handed -or $handed.ToUniversalTime() -ne [datetime]"2026-12-25T10:00:03") { throw "Read-HandOver: got '$handed'" }
if ($null -ne (Read-HandOver @("2026-12-25T10:00:03Z C:/u/Comma-Staging-42-x64-win.exe staging immutable slot as this one quits"))) { throw "Read-HandOver: an install that opens nothing is no hand-over" }
$rel = Join-Path ([System.IO.Path]::GetTempPath()) "comma-preflight-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $rel
try {
  $said = ""; try { $null = Read-Release $rel "source" } catch { $said = $_.Exception.Message }
  if ($said -notlike "source: no build.json*") { throw "a folder without a release: got '$said'" }
  $setup = Join-Path $rel "Comma-Staging-42-x64-win.exe"
  [System.IO.File]::WriteAllText($setup, "setup")
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $z = [System.IO.Compression.ZipFile]::Open(($setup -replace '\\.exe$', '.zip'), "Create")
  foreach ($n in @("Comma.exe", "resources/native/win32/x64/synch.exe", "resources/build.json")) { $w = [System.IO.StreamWriter]::new($z.CreateEntry("Comma-windows-x86_64/$n").Open()); $w.Write("x"); $w.Dispose() }
  $z.Dispose()
  [System.IO.File]::WriteAllText((Join-Path $rel "build.json"), (@{ version = "0.1.42"; build = 42; file = "Comma-Staging-42-x64-win.exe" } | ConvertTo-Json))
  $r = Read-Release $rel "source"
  if ($r.code -ne 42 -or $r.setup -cne $setup) { throw "Read-Release: $($r | ConvertTo-Json -Compress)" }
  $pkg = Read-Package $r.zip
  if ((@($pkg.programs) -join ",") -cne "Comma.exe,resources/native/win32/x64/synch.exe" -or $pkg.app_sha256 -ine "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881") { throw "Read-Package: $($pkg | ConvertTo-Json -Compress)" }
  Assert-Newer ([pscustomobject]@{ code = 41 }) $r
  $said = ""; try { Assert-Newer $r $r } catch { $said = $_.Exception.Message }
  if ($said -notlike "*is not newer*") { throw "the same build twice: got '$said'" }
  New-Feed $r (Join-Path $rel "feed")
  $fed = Get-Content -Raw -LiteralPath (Join-Path $rel "feed/release.json") | ConvertFrom-Json
  if ($fed.versionCode -ne 42 -or $fed.size -ne 5 -or $fed.sha256 -cne (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $rel "feed/$($fed.file)")).Hash.ToLowerInvariant()) { throw "New-Feed: $($fed | ConvertTo-Json -Compress)" }
} finally { Remove-Item -Recurse -Force -LiteralPath $rel }
$funcs = @("Test-IsMainAppProcess", "Test-RestWindowComplete", "Format-Invariant", "Pion-Number", "Ver-Compare", "Test-RealHop2", "Real-ReadCap", "Channel-Paths")
foreach ($fn in $funcs) {
  $node = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn }, $true)
  if (-not $node) { throw "missing function $fn in twohop.ps1" }
  Invoke-Expression $node.Extent.Text
}
$script:PionVersionRegex = '^2\\.0\\.0-pion\\.([1-9][0-9]*)$'
$exe = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "comma-staging.exe")
$other = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "comma-station.exe")
if (-not (Test-IsMainAppProcess $exe "exited" "" $exe)) { throw "main process with exited parent must match" }
if (-not (Test-IsMainAppProcess $exe "known" $other $exe)) { throw "main process with non-self parent must match" }
if (Test-IsMainAppProcess $exe "known" $exe $exe) { throw "child process with same exe parent must be excluded" }
if (Test-IsMainAppProcess $exe "error" "" $exe) { throw "parent lookup error must NOT be treated as exited parent" }
if (Test-IsMainAppProcess $other "exited" "" $exe) { throw "different exe path must be excluded" }
if (-not (Test-RestWindowComplete 12 24 720.0 $true)) { throw "full 12m rest window must pass" }
if (Test-RestWindowComplete 12 3 60.0 $true) { throw "60s span for 12m target must fail" }
if (Test-RestWindowComplete 12 24 720.0 $false) { throw "dead main PID at end must fail" }
if ((Format-Invariant 2.0 2) -cne "2.00") { throw "Format-Invariant 2.0 2 failed" }
if ((Format-Invariant 0.356 2) -cne "0.36") { throw "Format-Invariant 0.356 2 failed" }
if ((Format-Invariant -1.0 1) -cne "-1.0") { throw "Format-Invariant -1.0 1 failed" }
if ((Pion-Number "2.0.0-pion.11") -ne 11) { throw "Pion-Number 2.0.0-pion.11 failed" }
if ((Pion-Number "1.0.24-staging.6271") -ne -1) { throw "Pion-Number non-pion failed" }
if ((Ver-Compare "2.0.0-pion.11" "2.0.0-pion.9") -ne 1) { throw "Ver-Compare 11 > 9 failed" }
# realhop T7: a follow-up published while the drill ran (expected .259, the bridge made .260 ready)
$s258 = "d" * 64; $s259 = "a" * 64; $s260 = "B" * 64; $bad = "c" * 64
$live = ConvertFrom-Json ('{"Assets":[{"Type":"Full","Version":"2.0.0-pion.260","SHA256":"' + $s260 + '"},{"Type":"Delta","Version":"2.0.0-pion.260","SHA256":"' + $bad + '"},{"Type":"Full","Version":"2.0.0-pion.258","SHA256":"' + $s258 + '"}]}')
if (-not (Test-RealHop2 "2.0.0-pion.259" $s259.ToUpper() "2.0.0-pion.259" $s259 $false $null).ok) { throw "T7 exact match must pass" }
if (-not (Test-RealHop2 "2.0.0-pion.260" $s260.ToLower() "2.0.0-pion.259" $s259 $true $live).ok) { throw "T7 verified advance must pass" }
if ((Test-RealHop2 "2.0.0-pion.260" $bad "2.0.0-pion.259" $s259 $true $live).ok) { throw "T7 advance with a SHA-256 the feed lacks must fail" }
if ((Test-RealHop2 "2.0.0-pion.259" $bad "2.0.0-pion.259" $s259 $true $live).ok) { throw "T7 expected version with another SHA-256 must fail" }
if ((Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $false $live).ok) { throw "T7 by hand must stay exact" }
if ((Test-RealHop2 "2.0.0-pion.258" $s258 "2.0.0-pion.259" $s259 $true $live).ok) { throw "T7 an older follow-up must fail" }
if ((Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $true $null).ok) { throw "T7 an unread live feed must fail" }
if ((Test-RealHop2 "2.0.0-pion.261" $s260 "2.0.0-pion.259" $s259 $true $live).ok) { throw "T7 a version the feed lacks must fail" }
if ((Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $true (ConvertFrom-Json '{"x":1}')).ok) { throw "T7 a feed with no Assets must fail" }
if ((Test-RealHop2 "" "" "2.0.0-pion.259" $s259 $true $live).ok) { throw "T7 no ledger version must fail" }
# (each T7 read's whole-request limit: what is left to the drill's limit, 1..300 s and never past it, none once less
# than a second is left)
$RealDeadline = (Get-Date).AddSeconds(120.5); if ((Real-ReadCap) -ne 120) { throw "Real-ReadCap within the limit: $(Real-ReadCap)" }
$RealDeadline = (Get-Date).AddSeconds(5.5); if ((Real-ReadCap) -ne 5) { throw "Real-ReadCap near the limit: $(Real-ReadCap)" }
$RealDeadline = (Get-Date).AddSeconds(1.5); if ((Real-ReadCap) -ne 1) { throw "Real-ReadCap last second: $(Real-ReadCap)" }
$RealDeadline = (Get-Date).AddSeconds(0.5); if ((Real-ReadCap) -ne 0) { throw "Real-ReadCap under a second: $(Real-ReadCap)" }
$RealDeadline = (Get-Date).AddMinutes(40); if ((Real-ReadCap) -ne 300) { throw "Real-ReadCap ceiling: $(Real-ReadCap)" }
$RealDeadline = (Get-Date).AddSeconds(-1); if ((Real-ReadCap) -ne 0) { throw "Real-ReadCap past the limit: $(Real-ReadCap)" }
# (the feed moved on to .261, or an edge still serves .259: the published .260 package decides)
$moved = ConvertFrom-Json ('{"Assets":[{"Type":"Full","Version":"2.0.0-pion.261","SHA256":"' + $bad + '"}]}')
$edge = ConvertFrom-Json ('{"Assets":[{"Type":"Full","Version":"2.0.0-pion.259","SHA256":"' + $s259 + '"}]}')
$r = Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $true $moved $s260.ToLower()
if (-not $r.ok -or $r.note -notmatch "immutable published nupkg") { throw "T7 feed moved on, published package matches, must pass" }
if (-not (Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $true $edge $s260).ok) { throw "T7 stale edge, published package matches, must pass" }
if (-not (Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $true $null $s260).ok) { throw "T7 unread feed, published package matches, must pass" }
if ((Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $true $moved $bad).ok) { throw "T7 published package with another SHA-256 must fail" }
if ((Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $true $moved "").ok) { throw "T7 unread published package must fail" }
if ((Test-RealHop2 "2.0.0-pion.260" $s260 "2.0.0-pion.259" $s259 $false $moved $s260).ok) { throw "T7 by hand must stay exact with a published package" }
if ((Test-RealHop2 "2.0.0-pion.258" $s258 "2.0.0-pion.259" $s259 $true $moved $s258).ok) { throw "T7 an older follow-up must fail with a published package" }
if ((Test-RealHop2 "2.0.0-pion.259" $bad "2.0.0-pion.259" $s259 $true $moved $bad).ok) { throw "T7 expected version with another SHA-256 must fail with a published package" }
# (the channel's names: staging as before, prod the production app's, anything else refused)
$st = Channel-Paths "staging"
if ($st.AppId -cne "surf.comma.desktop.staging" -or $st.ExeName -cne "comma-staging.exe" -or $st.ElectronDir -cne "@comma-staging" -or $st.ApiHost -cne "salix-staging.comma.surf" -or $st.FeedFile -cne "releases.staging.json" -or $st.OldPath -cne "/comma/electron/staging/win32" -or $st.InheritPath -cne "/comma/pion/staging-inherit/win-x64") { throw "Channel-Paths staging: $($st | ConvertTo-Json -Compress)" }
$pr = Channel-Paths "prod"
if ($pr.AppId -cne "surf.comma.desktop" -or $pr.ExeName -cne "comma.exe" -or $pr.ElectronDir -cne "@comma" -or $pr.ApiHost -cne "salix.comma.surf" -or $pr.FeedFile -cne "releases.prod.json" -or $pr.OldPath -cne "/comma/electron/prod/win32" -or $pr.InheritPath -cne "/comma/pion/prod-inherit/win-x64") { throw "Channel-Paths prod: $($pr | ConvertTo-Json -Compress)" }
if (("$($pr.NupkgPrefix)2.0.0-pion.1$($pr.NupkgSuffix)") -cne "surf.comma.desktop-2.0.0-pion.1-prod-full.nupkg") { throw "Channel-Paths prod nupkg name" }
if (("$($st.NupkgPrefix)2.0.0-pion.1$($st.NupkgSuffix)") -cne "surf.comma.desktop.staging-2.0.0-pion.1-staging-full.nupkg") { throw "Channel-Paths staging nupkg name" }
$refused = $false; try { $null = Channel-Paths "production" } catch { $refused = $true }; if (-not $refused) { throw "Channel-Paths must refuse another channel" }
Write-Output "pwsh-preflight-ok"
`;
  const res = spawnSync("pwsh", ["-NoProfile", "-Command", psCheck], {
    encoding: "utf8",
    env: { ...process.env, TWOHOP_PATH: twohopPath },
  });
  if (res.status !== 0) {
    throw new Error(`pwsh preflight failed (exit ${res.status}): ${(res.stderr || res.stdout || "").trim()}`);
  }
  // Each behavioral check runs with its own stand-ins for Windows.
  for (const name of ["hand-verify", "lsun-batch-verify", "winvm-btier"]) {
    const check = spawnSync("pwsh", ["-NoProfile", "-File", resolve(dirname(twohopPath), `${name}-check.ps1`)], {
      encoding: "utf8", timeout: name === "winvm-btier" ? 60_000 : undefined,
    });
    if (check.status !== 0) {
      throw new Error(`${name} check failed (exit ${check.status}): ${(check.error?.message || check.stderr || check.stdout || "").trim()}`);
    }
  }
  return { ran: true, version: probe.stdout.trim() };
}

// What the plan job hands the others (GITHUB_OUTPUT), one name=value a line: a job whose name is not here never runs.
export function planOutputLines(planned) {
  return [
    `channel=${planned.normalized.channel}`,
    `scenarios=${JSON.stringify(planned.scenarios)}`,
    `twohop=${JSON.stringify(planned.twohop)}`,
    `standalone=${JSON.stringify(planned.standalone)}`,
    `transition_run=${planned.normalized.transition_run}`,
    `fix_run=${planned.normalized.fix_run}`,
    `third_run=${planned.normalized.third_run}`,
    `hop1_override=${planned.normalized.hop1_override}`,
    `realhop_cap_minutes=${planned.normalized.realhop_cap_minutes}`,
    `realhop_expect=${planned.normalized.realhop_expect}`,
    `release_verify=${JSON.stringify(planned.release_verify)}`,
    `mesh_e2e=${JSON.stringify(planned.mesh_e2e)}`,
    `candidate_drills=${JSON.stringify(planned.candidate_drills)}`,
    `prod_pkg_run=${planned.normalized.prod_pkg_run}`,
    `prod_pkg_sha256=${planned.normalized.prod_pkg_sha256}`,
    `staging_pkg_run=${planned.normalized.staging_pkg_run}`,
    `staging_pkg_sha256=${planned.normalized.staging_pkg_sha256}`,
  ];
}

// workflow_run planning over a scripted API and feeds (no network): plan realhop only when the run published; resolve
// realhop_expect from the newest Full Pion asset of each feed once the drill holds its slot, a stale follow-up feed
// reread and then refused; the API and feed readers' retries.
async function autoRealhopSelfTest() {
  const fail = (label, got) => {
    throw new Error(`self-test FAIL [${label}]: ${typeof got === "string" ? got : JSON.stringify(got)}`);
  };
  const rejects = async (label, p, substr) => {
    let msg = null;
    try {
      await p;
    } catch (e) {
      msg = e.message;
    }
    if (msg === null) fail(label, "accepted");
    if (substr && !msg.includes(substr)) fail(label, msg);
  };
  const SHA_B = "B2AC3A8A442B9196C1160D2DB7372A3F609F2A87F6C5A7A1F89D27F26A385EF5";
  const sha = (n) => n.toString(16).padStart(64, "0");
  const full = (n, h = sha(n)) => ({ Type: "Full", Version: `2.0.0-pion.${n}`, SHA256: h, FileName: `surf.comma.desktop.staging-2.0.0-pion.${n}-staging-full.nupkg` });
  const bridgeFeed = {
    Assets: [
      { Type: "Full", Version: "1.0.24-staging.6271", SHA256: sha(1), FileName: "Comma-1.0.24-staging.6271-full.nupkg" },
      full(3),
      full(9, SHA_B),
      { Type: "Delta", Version: "2.0.0-pion.11", SHA256: sha(2), FileName: "surf.comma.desktop.staging-2.0.0-pion.11-staging-delta.nupkg" },
    ],
  };
  const jobsOk = { jobs: [{ name: "Pion CI of this commit", conclusion: "success" }, { name: PUBLISH_INHERIT_JOB, conclusion: "success" }] };
  const scripted = ({ jobs = [jobsOk], follow = [{ Assets: [full(258)] }] } = {}) => {
    const calls = [];
    let slept = 0;
    return {
      calls,
      slept: () => slept,
      deps: {
        api: async (path) => {
          calls.push(path);
          return jobs.length > 1 ? jobs.shift() : jobs[0];
        },
        fetchJson: async (url) => {
          calls.push(url);
          if (url.endsWith(BRIDGE_FEED)) return bridgeFeed;
          if (url.endsWith(FOLLOWUP_FEED)) return follow.length > 1 ? follow.shift() : follow[0];
          throw new Error(`unexpected ${url}`);
        },
        sleep: async (ms) => {
          slept += ms;
        },
      },
    };
  };
  const env = { EVENT_NAME: "workflow_run", GITHUB_REPOSITORY: "o/r", TRIGGER_RUN_ID: "123", TRIGGER_RUN_NUMBER: "258" };
  const BASE = "https://release.example.com/";
  const resolveWith = (s, runNumber = "258", base = BASE) => resolveAutoRealhop({ ...s.deps, runNumber, base });

  if (latestPionFull(bridgeFeed)?.version !== "2.0.0-pion.9") fail("bridge newest Full pion", latestPionFull(bridgeFeed));
  if (latestPionFull({ Assets: [] }) !== null) fail("empty feed", "not null");

  // Published: the plan is realhop alone, by realhop's limit, with no realhop_expect yet and no feed read.
  const ok = scripted();
  const p = await planFromEnv(env, ok.deps);
  if (
    JSON.stringify(p.twohop) !== '["realhop"]' ||
    p.scenarios.length !== 0 ||
    p.normalized.hop1_override !== "false" ||
    p.normalized.realhop_cap_minutes !== "25" ||
    p.normalized.realhop_expect !== "" ||
    !ok.calls[0].startsWith("repos/o/r/actions/runs/123/jobs?") ||
    ok.calls.some((c) => c.startsWith("https://"))
  ) {
    fail("auto realhop plan", { p, calls: ok.calls });
  }

  // Nothing published (superseded: publish-inherit skipped, absent or failed): no scenario.
  for (const jobs of [
    { jobs: [{ name: "Pion CI of this commit", conclusion: "success" }, { name: PUBLISH_INHERIT_JOB, conclusion: "skipped" }] },
    { jobs: [{ name: "Pion CI of this commit", conclusion: "success" }] },
    { jobs: [{ name: PUBLISH_INHERIT_JOB, conclusion: "failure" }] },
  ]) {
    const q = await planFromEnv(env, scripted({ jobs: [jobs] }).deps);
    if (q.scenarios.length !== 0 || q.twohop.length !== 0) fail("superseded run plans nothing", q);
  }

  // The jobs list is read page by page.
  const many = Array.from({ length: 100 }, (_, i) => ({ name: `job ${i}`, conclusion: "success" }));
  const paged = scripted({ jobs: [{ jobs: many }, jobsOk] });
  const pp = await planFromEnv(env, paged.deps);
  if (!paged.calls.some((c) => c.includes("page=2")) || pp.twohop.length !== 1) fail("jobs pagination", paged.calls);
  await rejects("no run number", planFromEnv({ ...env, TRIGGER_RUN_NUMBER: "" }, scripted().deps), "run number");

  // Resolved once the slot is held: both feeds' newest Full assets, through the dispatch validation.
  const r = await resolveWith(scripted());
  if (r !== `2.0.0-pion.9,${SHA_B},2.0.0-pion.258,${sha(258)}`) fail("resolve", r);

  // Queued behind an earlier drill: triggered by #259, the feed already at #260 when the slot comes: #260 is drilled.
  const queued = await resolveWith(scripted({ follow: [{ Assets: [full(259), full(260)] }] }), "259");
  if (queued !== `2.0.0-pion.9,${SHA_B},2.0.0-pion.260,${sha(260)}`) fail("queued resolve takes the newest", queued);

  // The edge still serves the previous follow-up: read again, then pass once it catches up.
  const lag = scripted({ follow: [{ Assets: [full(257)] }, { Assets: [full(257)] }, { Assets: [full(258)] }] });
  const lr = await resolveWith(lag);
  if (!lr.endsWith(`2.0.0-pion.258,${sha(258)}`) || lag.slept() !== 10000) fail("lagging feed recovers", { lr, slept: lag.slept() });

  // Still stale after every read: fail closed, never an older follow-up.
  const stale = scripted({ follow: [{ Assets: [full(257)] }] });
  await rejects("stale feed refused", resolveWith(stale), "still shows 2.0.0-pion.257 after 7 reads");
  if (stale.slept() !== 30000) fail("stale feed rereads for 30 s", stale.slept());

  // A follow-up not newer than the bridge, a non-https base: refused.
  await rejects("follow-up not newer than bridge", resolveWith(scripted({ follow: [{ Assets: [full(9)] }] }), "9"), "must be newer than bridge version");
  await rejects("http base", resolveWith(scripted(), "258", "http://release.example.com"), "https");

  // The readers: a network error and a 5xx are retried, a 404 (and 401/403) never; the API needs a token.
  const resp = (status, body) => ({ ok: status === 200, status, json: async () => body });
  const flaky = () => {
    const seq = [new Error("reset"), resp(503), resp(200, { Assets: [], jobs: [] })];
    const st = { n: 0, auth: [] };
    st.fetchImpl = async (_url, init) => {
      st.n++;
      st.auth.push(init?.headers?.authorization);
      const x = seq.shift();
      if (x instanceof Error) throw x;
      return x;
    };
    return st;
  };
  const f1 = flaky();
  const got = await fetchFeedJson("https://x/f.json", { fetchImpl: f1.fetchImpl, sleep: async () => {} });
  if (f1.n !== 3 || !Array.isArray(got.Assets)) fail("feed read retries", f1.n);
  const f2 = flaky();
  const gj = await githubApi("repos/o/r/actions/runs/1/jobs", { token: "t0k", fetchImpl: f2.fetchImpl, sleep: async () => {} });
  if (f2.n !== 3 || !Array.isArray(gj.jobs) || f2.auth.some((a) => a !== "Bearer t0k")) fail("api retries", f2);
  for (const status of [401, 403, 404]) {
    let n = 0;
    const once = async () => (n++, resp(status));
    await rejects(`feed ${status} not retried`, fetchFeedJson("https://x/f.json", { fetchImpl: once, sleep: async () => {} }), `HTTP ${status}`);
    await rejects(`api ${status} not retried`, githubApi("p", { token: "t", fetchImpl: once, sleep: async () => {} }), `HTTP ${status}`);
    if (n !== 2) fail(`${status} not retried`, n);
  }
  let called = 0;
  for (const token of ["", undefined, null, "  "]) {
    await rejects("api without a token", githubApi("p", { token, fetchImpl: async () => (called++, resp(200, {})) }), "no GITHUB_TOKEN");
  }
  if (called !== 0) fail("api without a token sends nothing", called);
  const f3 = flaky();
  f3.fetchImpl = async () => (f3.n++, resp(502));
  await rejects("api 5xx gives up after 3", githubApi("p", { token: "t", fetchImpl: f3.fetchImpl, sleep: async () => {} }), "HTTP 502");
  if (f3.n !== 3) fail("api 5xx tries", f3.n);
}

async function runSelfTest() {
  const mustThrow = (label, fn, expectedSubstr) => {
    let threw = false;
    let msg = "";
    try {
      fn();
    } catch (e) {
      threw = true;
      msg = e.message;
    }
    if (!threw) throw new Error(`self-test FAIL [${label}]: expected error, succeeded`);
    if (expectedSubstr && !msg.includes(expectedSubstr)) {
      throw new Error(`self-test FAIL [${label}]: expected '${expectedSubstr}', got '${msg}'`);
    }
  };

  // Positive input combinations
  const p1 = planAndValidateInputs({
    scenarios: "twohop, twohophand, twohoprest, twohoplent",
    transition_run: "48864534597",
    fix_run: "48864534598",
    hop1_override: "true",
  });
  if (p1.scenarios.length !== 0 || p1.twohop.length !== 4) {
    throw new Error(`self-test FAIL [valid loopback bundle]: ${JSON.stringify(p1)}`);
  }

  // Positive: padded whitespace inputs trimmed cleanly
  const p2 = planAndValidateInputs({
    scenarios: " realhop ",
    hop1_override: " false ",
    realhop_cap_minutes: " 45 ",
    realhop_expect:
      " 2.0.0-pion.9 , b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5 , 2.0.0-pion.10 , 432fe8960000000000000000000000000000000000000000000000003f6b7741 ",
  });
  if (
    p2.twohop.length !== 1 ||
    p2.twohop[0] !== "realhop" ||
    p2.normalized.realhop_cap_minutes !== "45" ||
    p2.normalized.realhop_expect !==
      "2.0.0-pion.9,b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5,2.0.0-pion.10,432fe8960000000000000000000000000000000000000000000000003f6b7741"
  ) {
    throw new Error(`self-test FAIL [trimmed realhop]: ${JSON.stringify(p2)}`);
  }

  const pPadLoop = planAndValidateInputs({
    scenarios: " twohoplent ",
    transition_run: " 48864534597 ",
    fix_run: "  ",
    hop1_override: " true ",
  });
  if (pPadLoop.normalized.transition_run !== "48864534597" || pPadLoop.normalized.fix_run !== "" || pPadLoop.normalized.hop1_override !== "true") {
    throw new Error(`self-test FAIL [trimmed loopback]: ${JSON.stringify(pPadLoop)}`);
  }

  const p3 = planAndValidateInputs({
    scenarios: "twohopbreak",
    transition_run: "48864534597",
    hop1_override: "false",
  });
  if (p3.twohop[0] !== "twohopbreak") {
    throw new Error(`self-test FAIL [valid twohopbreak]: ${JSON.stringify(p3)}`);
  }

  // Negative input combinations
  mustThrow(
    "realhop_cap_minutes above 45 max",
    () =>
      planAndValidateInputs({
        scenarios: "realhop",
        hop1_override: "false",
        realhop_cap_minutes: "60",
        realhop_expect:
          "2.0.0-pion.9,b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5,2.0.0-pion.10,432fe8960000000000000000000000000000000000000000000000003f6b7741",
      }),
    "between 5 and 45",
  );
  mustThrow(
    "twohoplent without hop1_override",
    () => planAndValidateInputs({ scenarios: "twohoplent", transition_run: "48864534597", hop1_override: "false" }),
    "require hop1_override=true",
  );
  mustThrow(
    "twohoprest without hop1_override",
    () => planAndValidateInputs({ scenarios: "twohoprest", transition_run: "48864534597", hop1_override: "false" }),
    "require hop1_override=true",
  );
  mustThrow(
    "realhop with hop1_override=true",
    () =>
      planAndValidateInputs({
        scenarios: "realhop",
        hop1_override: "true",
        realhop_expect:
          "2.0.0-pion.9,b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5,2.0.0-pion.10,432fe8960000000000000000000000000000000000000000000000003f6b7741",
      }),
    "incompatible with hop1_override=true",
  );
  mustThrow(
    "realhop mixed with twohop",
    () =>
      planAndValidateInputs({
        scenarios: "realhop,twohop",
        transition_run: "48864534597",
        hop1_override: "false",
        realhop_expect:
          "2.0.0-pion.9,b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5,2.0.0-pion.10,432fe8960000000000000000000000000000000000000000000000003f6b7741",
      }),
    "cannot combine realhop",
  );
  mustThrow(
    "realhop_expect reversed versions",
    () =>
      planAndValidateInputs({
        scenarios: "realhop",
        hop1_override: "false",
        realhop_expect:
          "2.0.0-pion.10,b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5,2.0.0-pion.9,432fe8960000000000000000000000000000000000000000000000003f6b7741",
      }),
    "must be newer than bridge version",
  );
  mustThrow(
    "unified missing third_run",
    () => planAndValidateInputs({ scenarios: "unified", transition_run: "48864534597", fix_run: "48864534598", hop1_override: "true" }),
    "unified requires a numeric third_run",
  );
  mustThrow(
    "twohophand missing fix_run",
    () => planAndValidateInputs({ scenarios: "twohophand", transition_run: "48864534597", hop1_override: "true" }),
    "requires a numeric fix_run",
  );

  // restart-now: alone or beside twohop, a runner each; needs the fix package and the loopback hop 1
  for (const asked of ["restart-now", "twohop,restart-now"]) {
    const p = planAndValidateInputs({ scenarios: asked, transition_run: "48864534597", fix_run: "48864534598", hop1_override: "true" });
    if (p.twohop.join() !== asked || p.scenarios.length !== 0) throw new Error(`self-test FAIL [${asked}]: ${JSON.stringify(p)}`);
  }
  mustThrow(
    "restart-now missing fix_run",
    () => planAndValidateInputs({ scenarios: "restart-now", transition_run: "48864534597", hop1_override: "true" }),
    "requires a numeric fix_run",
  );
  mustThrow(
    "restart-now without hop1_override",
    () => planAndValidateInputs({ scenarios: "restart-now", transition_run: "48864534597", fix_run: "48864534598" }),
    "require hop1_override=true",
  );
  // twohoppa: opt-in only, requires fix_run and hop1_override=true
  for (const asked of ["twohoppa", "twohopqc,twohoppa"]) {
    const p = planAndValidateInputs({ scenarios: asked, transition_run: "48864534597", fix_run: "48864534598", hop1_override: "true" });
    if (p.twohop.join() !== asked || p.scenarios.length !== 0) throw new Error(`self-test FAIL [${asked}]: ${JSON.stringify(p)}`);
  }
  mustThrow(
    "twohoppa missing fix_run",
    () => planAndValidateInputs({ scenarios: "twohoppa", transition_run: "48864534597", hop1_override: "true" }),
    "requires a numeric fix_run",
  );
  mustThrow(
    "twohoppa without hop1_override",
    () => planAndValidateInputs({ scenarios: "twohoppa", transition_run: "48864534597", fix_run: "48864534598" }),
    "require hop1_override=true",
  );
  if (planAndValidateInputs({ scenarios: "all" }).twohop.length !== 0) throw new Error("self-test FAIL [all runs no two-hop scenario]");

  // restart-now-standalone: a job of its own, by name only; two different runs of own-identity builds, no hop 1
  const alone = { scenarios: "restart-now-standalone", transition_run: " 48864534597 ", fix_run: "48864534598" };
  for (const channel of CHANNELS) {
    const p = planAndValidateInputs({ ...alone, channel });
    if (p.standalone.join() !== "restart-now-standalone" || p.twohop.length || p.scenarios.length || p.normalized.transition_run !== "48864534597") {
      throw new Error(`self-test FAIL [restart-now-standalone]: ${JSON.stringify(p)}`);
    }
    const out = planOutputLines(p);
    for (const l of ['standalone=["restart-now-standalone"]', "transition_run=48864534597", "fix_run=48864534598", `channel=${channel}`]) {
      if (!out.includes(l)) throw new Error(`self-test FAIL [restart-now-standalone, handed to its job]: no ${l} in ${out.join(" | ")}`);
    }
  }
  // (its feed: signed for the channel by the key left in the installed build.json, whose other words stay)
  const feedDir = mkdtempSync(join(tmpdir(), "comma-preflight-"));
  try {
    const [build, manifest] = [join(feedDir, "build.json"), join(feedDir, "release.json")];
    const words = { version: "0.1.42", versionCode: 42, file: "Comma-Staging-42-x64-win.exe", sha256: "ab".repeat(32), size: 5 };
    writeFileSync(build, `\uFEFF${JSON.stringify({ version: "0.1.41", versionCode: 41, updateKeys: { active: "real", next: "real2" } })}`);
    writeFileSync(manifest, JSON.stringify(words));
    signFeed(build, manifest, "staging");
    const { updateKeys, ...rest } = JSON.parse(readFileSync(build, "utf8"));
    const signed = signedRelease(readFileSync(manifest, "utf8"), [updateKeys.active], { kind: "comma-desktop-windows-x64", channel: "staging" });
    if (signed.build !== 42 || signed.file !== words.file || updateKeys.next || JSON.stringify(rest) !== '{"version":"0.1.41","versionCode":41}') {
      throw new Error(`self-test FAIL [restart-now-standalone, its signed feed]: ${JSON.stringify({ signed, updateKeys, rest })}`);
    }
  } finally {
    rmSync(feedDir, { recursive: true, force: true });
  }
  if (planAndValidateInputs({ scenarios: "all" }).standalone.length !== 0) throw new Error("self-test FAIL [all runs no standalone scenario]");
  mustThrow("restart-now-standalone missing fix_run", () => planAndValidateInputs({ ...alone, fix_run: "" }), "requires numeric transition_run and fix_run");
  mustThrow("restart-now-standalone missing transition_run", () => planAndValidateInputs({ ...alone, transition_run: "x1" }), "requires numeric transition_run and fix_run");
  mustThrow("restart-now-standalone one run twice", () => planAndValidateInputs({ ...alone, fix_run: "48864534597" }), "needs two runs");
  mustThrow(
    "restart-now-standalone beside a two-hop scenario",
    () => planAndValidateInputs({ ...alone, scenarios: "restart-now,restart-now-standalone", hop1_override: "true" }),
    "cannot run beside restart-now",
  );
  mustThrow(
    "unknown scenario",
    () => planAndValidateInputs({ scenarios: "doesnotexist" }),
    "unknown scenario",
  );

  // release_verify: opt-in only, never in all, requires both run ids and 64-hex SHA-256 digests
  const pAll = planAndValidateInputs({
    scenarios: "all",
    prod_pkg_run: "123\ninjected=1",
    prod_pkg_sha256: "BAD\nVALUE",
    staging_pkg_run: "456",
    staging_pkg_sha256: "STALE",
  });
  if (
    pAll.release_verify.length !== 0 ||
    pAll.twohop.length !== 0 ||
    pAll.normalized.prod_pkg_run !== "" ||
    pAll.normalized.prod_pkg_sha256 !== "" ||
    pAll.normalized.staging_pkg_run !== "" ||
    pAll.normalized.staging_pkg_sha256 !== ""
  ) {
    throw new Error(`self-test FAIL [all excludes release_verify and clears outputs]: ${JSON.stringify(pAll)}`);
  }
  // The pinned candidate runs never borrow release_verify's staging inherit package.
  for (const names of [["winvm_btier"], ["batch_rehearsal"], ["winvm_btier", "batch_rehearsal"]]) {
    const p = planAndValidateInputs({ scenarios: [...names, names[0]].join(", "), channel: "prod" });
    const other = planAndValidateInputs({ scenarios: [...names, "mesh_e2e", "twohopbreak"].join(","), transition_run: "48864534597" });
    if (
      pAll.candidate_drills.length || planAndValidateInputs({}).candidate_drills.length ||
      p.scenarios.length || p.twohop.length || p.standalone.length || p.release_verify.length || p.mesh_e2e.length ||
      !planOutputLines(p).includes(`candidate_drills=${JSON.stringify(names)}`) ||
      JSON.stringify(other.candidate_drills) !== JSON.stringify(names) ||
      other.mesh_e2e.length !== 1 || other.twohop.length !== 1
    ) {
      throw new Error(`self-test FAIL [pinned candidate selection]: ${JSON.stringify({ p, other })}`);
    }
  }
  // mesh_e2e: opt-in only, never in all; needs no other input, starts nothing else, and stands beside a two-hop one
  const pMesh = planAndValidateInputs({ scenarios: " mesh_e2e, mesh_e2e " });
  const pMeshHop = planAndValidateInputs({ scenarios: "mesh_e2e,twohopbreak", transition_run: "48864534597" });
  if (
    pAll.mesh_e2e.length !== 0 ||
    JSON.stringify(pMesh.mesh_e2e) !== '["mesh_e2e"]' ||
    pMesh.scenarios.length !== 0 ||
    pMesh.twohop.length !== 0 ||
    pMesh.release_verify.length !== 0 ||
    pMeshHop.mesh_e2e.length !== 1 ||
    pMeshHop.twohop.length !== 1 ||
    !planOutputLines(pMesh).includes('mesh_e2e=["mesh_e2e"]')
  ) {
    throw new Error(`self-test FAIL [mesh_e2e runs only when named]: ${JSON.stringify({ pMesh, pMeshHop })}`);
  }
  const prodShaUpper = "5E4B765F8CC7F958A276F2B67D3CB17644AB60DF4CA87FE1316E85A2E3D110D4";
  const stagShaUpper = "A1B2C3D4E5F60718293A4B5C6D7E8F90123456789ABCDEF0123456789ABCDEF0";
  const pRv = planAndValidateInputs({
    scenarios: " release_verify ",
    prod_pkg_run: " 123456789 ",
    prod_pkg_sha256: ` ${prodShaUpper} `,
    staging_pkg_run: " 987654321 ",
    staging_pkg_sha256: ` ${stagShaUpper} `,
    channel: "prod",
  });
  if (
    JSON.stringify(pRv.release_verify) !== '["release_verify"]' ||
    pRv.scenarios.length !== 0 ||
    pRv.twohop.length !== 0 ||
    pRv.normalized.prod_pkg_run !== "123456789" ||
    pRv.normalized.prod_pkg_sha256 !== prodShaUpper.toLowerCase() ||
    pRv.normalized.staging_pkg_run !== "987654321" ||
    pRv.normalized.staging_pkg_sha256 !== stagShaUpper.toLowerCase()
  ) {
    throw new Error(`self-test FAIL [valid release_verify]: ${JSON.stringify(pRv)}`);
  }
  mustThrow(
    "release_verify missing prod_pkg_run",
    () =>
      planAndValidateInputs({
        scenarios: "release_verify",
        prod_pkg_sha256: prodShaUpper,
        staging_pkg_run: "2",
        staging_pkg_sha256: stagShaUpper,
      }),
    "prod_pkg_run",
  );
  let badMsg = "";
  try {
    planAndValidateInputs({
      scenarios: "release_verify",
      prod_pkg_run: "1\nINJECTED_SECRET",
      prod_pkg_sha256: prodShaUpper,
      staging_pkg_run: "2",
      staging_pkg_sha256: stagShaUpper,
    });
  } catch (err) {
    badMsg = err.message;
  }
  if (!badMsg.includes("prod_pkg_run") || badMsg.includes("INJECTED_SECRET") || badMsg.includes("\n")) {
    throw new Error(`self-test FAIL [prod_pkg_run error must not echo raw input]: ${JSON.stringify(badMsg)}`);
  }
  mustThrow(
    "release_verify bad prod_pkg_sha256",
    () =>
      planAndValidateInputs({
        scenarios: "release_verify",
        prod_pkg_run: "1",
        prod_pkg_sha256: "deadbeef",
        staging_pkg_run: "2",
        staging_pkg_sha256: stagShaUpper,
      }),
    "prod_pkg_sha256",
  );
  mustThrow(
    "release_verify non-numeric staging_pkg_run",
    () =>
      planAndValidateInputs({
        scenarios: "release_verify",
        prod_pkg_run: "1",
        prod_pkg_sha256: prodShaUpper,
        staging_pkg_run: "abc",
        staging_pkg_sha256: stagShaUpper,
      }),
    "staging_pkg_run",
  );
  mustThrow(
    "release_verify bad staging_pkg_sha256",
    () =>
      planAndValidateInputs({
        scenarios: "release_verify",
        prod_pkg_run: "1",
        prod_pkg_sha256: prodShaUpper,
        staging_pkg_run: "2",
        staging_pkg_sha256: "z".repeat(64),
      }),
    "staging_pkg_sha256",
  );
  const envRvPlan = await planFromEnv(
    {
      EVENT_NAME: "workflow_dispatch",
      ASKED: "release_verify",
      PROD_PKG_RUN: "101",
      PROD_PKG_SHA256: prodShaUpper,
      STAGING_PKG_RUN: "202",
      STAGING_PKG_SHA256: stagShaUpper,
    },
    {},
  );
  if (JSON.stringify(envRvPlan.release_verify) !== '["release_verify"]' || envRvPlan.normalized.staging_pkg_run !== "202") {
    throw new Error(`self-test FAIL [env release_verify]: ${JSON.stringify(envRvPlan)}`);
  }

  // Channel: staging by default, prod for twohop scenarios only
  if (p1.normalized.channel !== "staging") throw new Error(`self-test FAIL [default channel]: ${JSON.stringify(p1.normalized)}`);
  const pProd = planAndValidateInputs({
    scenarios: "twohop, twohoplent",
    transition_run: "48864534597",
    hop1_override: "true",
    channel: " prod ",
  });
  if (pProd.normalized.channel !== "prod" || pProd.twohop.length !== 2 || pProd.scenarios.length !== 0) {
    throw new Error(`self-test FAIL [prod twohop]: ${JSON.stringify(pProd)}`);
  }
  const pProdReal = planAndValidateInputs({
    scenarios: "realhop",
    hop1_override: "false",
    channel: "prod",
    realhop_expect:
      "2.0.0-pion.1,b2ac3a8a442b9196c1160d2db7372a3f609f2a87f6c5a7a1f89d27f26a385ef5,2.0.0-pion.2,432fe8960000000000000000000000000000000000000000000000003f6b7741",
  });
  if (pProdReal.normalized.channel !== "prod" || pProdReal.twohop[0] !== "realhop") {
    throw new Error(`self-test FAIL [prod realhop]: ${JSON.stringify(pProdReal)}`);
  }
  mustThrow("prod with drill scenarios", () => planAndValidateInputs({ scenarios: "all", channel: "prod" }), "channel=prod supports twohop scenarios only");
  mustThrow(
    "prod with a drill scenario beside twohop",
    () => planAndValidateInputs({ scenarios: "twohop,leakcheck", transition_run: "48864534597", hop1_override: "true", channel: "prod" }),
    "channel=prod supports twohop scenarios only",
  );
  mustThrow("unknown channel", () => planAndValidateInputs({ scenarios: "twohop", transition_run: "1", hop1_override: "true", channel: "production" }), "channel must be staging or prod");
  const envPlan = await planFromEnv({ EVENT_NAME: "workflow_dispatch", ASKED: "twohop", TRANSITION_RUN: "1", HOP1_OVERRIDE: "true", CHANNEL: "prod" }, {});
  if (envPlan.normalized.channel !== "prod") throw new Error(`self-test FAIL [CHANNEL env]: ${JSON.stringify(envPlan.normalized)}`);

  await autoRealhopSelfTest();

  const liveReleases = JSON.parse(readFileSync(DEFAULT_LIVE_RELEASES, "utf8"));
  const parseCheck = verifyPackageParsing(liveReleases);
  const prodParseCheck = verifyPackageParsing(JSON.parse(readFileSync(PROD_LIVE_RELEASES, "utf8")), "live-shape/prod/releases.prod.json");
  const pwshResult = verifyDrillScripts();
  console.log(
    JSON.stringify(
      {
        ok: true,
        selfTest: "passed",
        parseCheck,
        prodParseCheck,
        pwsh: pwshResult,
      },
      null,
      2,
    ),
  );
}

// A GitHub REST read with the job's token: none fails at once; a network error, a 5xx or 429 is tried three times;
// any other status (401, 403, 404) fails at once.
export async function githubApi(path, opts = {}) {
  const token = "token" in opts ? opts.token : process.env.GITHUB_TOKEN;
  const { fetchImpl = fetch, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), tries = 3 } = opts;
  if (!String(token ?? "").trim()) throw new Error(`GET ${path}: no GITHUB_TOKEN`);
  for (let i = 1; ; i++) {
    let res;
    let err;
    try {
      res = await fetchImpl(`https://api.github.com/${path}`, {
        headers: { authorization: `Bearer ${token}`, accept: "application/vnd.github+json", "x-github-api-version": "2022-11-28" },
        signal: AbortSignal.timeout(20000),
      });
    } catch (e) {
      err = `GET ${path}: ${e.message}`;
    }
    if (res) {
      if (res.ok) return res.json();
      err = `GET ${path}: HTTP ${res.status}`;
      if (res.status < 500 && res.status !== 429) throw new Error(err);
    }
    if (i >= tries) throw new Error(err);
    await sleep(2000 * i);
  }
}

// A public feed read: no credential, past any cache, three tries on a network error, a 5xx or 429.
export async function fetchFeedJson(url, { fetchImpl = fetch, sleep = (ms) => new Promise((r) => setTimeout(r, ms)), tries = 3 } = {}) {
  for (let i = 1; ; i++) {
    let res;
    let err;
    try {
      res = await fetchImpl(url, { headers: { "cache-control": "no-cache" }, cache: "no-store", signal: AbortSignal.timeout(15000) });
    } catch (e) {
      err = `${url}: ${e.message}`;
    }
    if (res) {
      if (res.ok) return res.json();
      err = `${url}: HTTP ${res.status}`;
      if (res.status < 500 && res.status !== 429) throw new Error(err);
    }
    if (i >= tries) throw new Error(err);
    await sleep(2000 * i);
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const args = process.argv.slice(2);
    let githubOutput = "";
    for (let i = 0; i < args.length; i++) {
      if (args[i] === "--github-output") githubOutput = args[++i] ?? "";
    }
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    if (args.includes("--self-test")) {
      await runSelfTest();
    } else if (args.includes("--resolve-auto-realhop")) {
      const expect = await resolveAutoRealhop({
        fetchJson: (u) => fetchFeedJson(u),
        sleep,
        log: (l) => console.log(l),
        runNumber: process.env.TRIGGER_RUN_NUMBER,
        base: process.env.PUBLIC_BASE,
      });
      console.log(`realhop_expect=${expect}`);
      if (githubOutput) appendFileSync(githubOutput, `realhop_expect=${expect}\n`);
    } else {
      const liveReleases = JSON.parse(readFileSync(DEFAULT_LIVE_RELEASES, "utf8"));
      const parseCheck = verifyPackageParsing(liveReleases);
      const pwshCheck = verifyDrillScripts();
      const planned = await planFromEnv(process.env, {
        api: (path) => githubApi(path),
        sleep,
        log: (l) => console.log(l),
      });
      const outLines = planOutputLines(planned);
      console.log(`preflight ok: ${JSON.stringify({ parseCheck, pwshCheck })}`);
      for (const l of outLines) console.log(l);
      if (githubOutput) {
        appendFileSync(githubOutput, `${outLines.join("\n")}\n`);
      }
    }
  } catch (err) {
    console.error(`::error::preflight: ${err.message}`);
    process.exit(1);
  }
}
