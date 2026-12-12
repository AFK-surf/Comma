#!/usr/bin/env node
// Fast behavioral preflight for comma-pion-windows-drill.yml (plan job) and local checks:
// 1. Validates workflow dispatch input combinations (fail-fast in seconds before spinning up Windows runners)
//    and writes trimmed, normalized values to GITHUB_OUTPUT.
// 2. Verifies package filename/version parsing against real live-shape/releases.staging.json and -staging-full.nupkg samples.
// 3. When pwsh is installed (e.g. GitHub ubuntu-latest), runs PowerShell parse + Set-StrictMode behavioral checks.
//
// Usage:
//   node preflight.mjs --self-test
//   ASKED=... TRANSITION_RUN=... HOP1_OVERRIDE=true node preflight.mjs --github-output "$GITHUB_OUTPUT"

import { appendFileSync, readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const DEFAULT_TWOHOP = resolve(HERE, "twohop.ps1");
const DEFAULT_LIVE_RELEASES = resolve(HERE, "../inherit-switch/live-shape/releases.staging.json");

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
  "twohoplent",
  "twohoprest",
  "realhop",
];
const FIX_REQUIRED_MODES = new Set(["twohopqc", "twohophand", "twohoph1", "twohoph2"]);
const LOOPBACK_HOP1_MODES = new Set([
  "twohop",
  "twohopplain",
  "twohophold",
  "twohoph1",
  "twohoph2",
  "twohophand",
  "twohopqc",
  "twohoplent",
  "twohoprest",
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
  const scenarios = [];
  const twohop = [];

  for (const name of list) {
    if (twoSet.has(name)) {
      if (!twohop.includes(name)) twohop.push(name);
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

  if (twohop.length === 0) {
    return {
      scenarios,
      twohop,
      normalized: {
        transition_run: transitionRun,
        fix_run: fixRun,
        third_run: thirdRun,
        hop1_override: hop1Override ? "true" : "false",
        realhop_cap_minutes: realCapRaw,
        realhop_expect: realExpectClean,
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
    normalized: {
      transition_run: transitionRun,
      fix_run: fixRun,
      third_run: thirdRun,
      hop1_override: hop1Override ? "true" : "false",
      realhop_cap_minutes: realCapRaw,
      realhop_expect: realExpectClean,
    },
  };
}

export function verifyPackageParsing(liveReleasesJson) {
  const assets = Array.isArray(liveReleasesJson?.Assets) ? liveReleasesJson.Assets : [];
  if (assets.length === 0) {
    throw new Error("live-shape/releases.staging.json has no Assets");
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
    throw new Error(`expected both Full and Delta assets in live-shape/releases.staging.json (full=${fullChecked}, delta=${deltaChecked})`);
  }

  const realPionSamples = [
    ["surf.comma.desktop.staging-2.0.0-pion.3-staging-full.nupkg", "2.0.0-pion.3"],
    ["surf.comma.desktop.staging-2.0.0-pion.9-staging-full.nupkg", "2.0.0-pion.9"],
    ["surf.comma.desktop.staging-2.0.0-pion.10-staging-full.nupkg", "2.0.0-pion.10"],
    ["surf.comma.desktop.staging-2.0.0-pion.11-staging-full.nupkg", "2.0.0-pion.11"],
    ["surf.comma.desktop.staging-2.0.0-pion.42-full.nupkg", "2.0.0-pion.42"],
  ];
  for (const [fileName, expectedVer] of realPionSamples) {
    const parsed = parseFullNupkgVersion(fileName);
    if (parsed !== expectedVer || pionNumber(expectedVer) < 1) {
      throw new Error(`failed to parse Pion package '${fileName}' (expected '${expectedVer}', got '${parsed ?? ""}')`);
    }
  }
  for (const bad of [
    "surf.comma.desktop.staging-2.0.0-pion.11-staging-delta.nupkg",
    "Comma-1.0.24-staging.6271-Setup.exe",
    "releases.staging.json",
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
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
if ($errors -and $errors.Count -gt 0) {
  $msg = ($errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join "; "
  throw "PowerShell syntax error(s): $msg"
}
$funcs = @("Test-IsMainAppProcess", "Test-RestWindowComplete", "Format-Invariant", "Pion-Number", "Ver-Compare")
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
Write-Output "pwsh-preflight-ok"
`;
  const res = spawnSync("pwsh", ["-NoProfile", "-Command", psCheck], {
    encoding: "utf8",
    env: { ...process.env, TWOHOP_PATH: twohopPath },
  });
  if (res.status !== 0) {
    throw new Error(`pwsh preflight failed (exit ${res.status}): ${(res.stderr || res.stdout || "").trim()}`);
  }
  return { ran: true, version: probe.stdout.trim() };
}

function runSelfTest() {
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
    "twohophand missing fix_run",
    () => planAndValidateInputs({ scenarios: "twohophand", transition_run: "48864534597", hop1_override: "true" }),
    "requires a numeric fix_run",
  );
  mustThrow(
    "unknown scenario",
    () => planAndValidateInputs({ scenarios: "doesnotexist" }),
    "unknown scenario",
  );

  const liveReleases = JSON.parse(readFileSync(DEFAULT_LIVE_RELEASES, "utf8"));
  const parseCheck = verifyPackageParsing(liveReleases);
  const pwshResult = verifyWithPwshIfAvailable(DEFAULT_TWOHOP);
  console.log(
    JSON.stringify(
      {
        ok: true,
        selfTest: "passed",
        parseCheck,
        pwsh: pwshResult,
      },
      null,
      2,
    ),
  );
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const args = process.argv.slice(2);
    if (args.includes("--self-test")) {
      runSelfTest();
    } else {
      let githubOutput = "";
      for (let i = 0; i < args.length; i++) {
        if (args[i] === "--github-output") githubOutput = args[++i] ?? "";
      }
      const liveReleases = JSON.parse(readFileSync(DEFAULT_LIVE_RELEASES, "utf8"));
      const parseCheck = verifyPackageParsing(liveReleases);
      const pwshCheck = verifyWithPwshIfAvailable(DEFAULT_TWOHOP);
      const planned = planAndValidateInputs({
        scenarios: process.env.ASKED ?? process.env.SCENARIOS ?? "",
        transition_run: process.env.TRANSITION_RUN ?? "",
        fix_run: process.env.FIX_RUN ?? "",
        third_run: process.env.THIRD_RUN ?? "",
        hop1_override: process.env.HOP1_OVERRIDE ?? "false",
        realhop_cap_minutes: process.env.REALHOP_CAP_MINUTES ?? "25",
        realhop_expect: process.env.REALHOP_EXPECT ?? "",
      });
      const outLines = [
        `scenarios=${JSON.stringify(planned.scenarios)}`,
        `twohop=${JSON.stringify(planned.twohop)}`,
        `transition_run=${planned.normalized.transition_run}`,
        `fix_run=${planned.normalized.fix_run}`,
        `third_run=${planned.normalized.third_run}`,
        `hop1_override=${planned.normalized.hop1_override}`,
        `realhop_cap_minutes=${planned.normalized.realhop_cap_minutes}`,
        `realhop_expect=${planned.normalized.realhop_expect}`,
      ];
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
