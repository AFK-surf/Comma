import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const pwsh = (file, ...args) => spawnSync("pwsh", ["-NoProfile", "-File", fileURLToPath(new URL(file, import.meta.url)), ...args], { encoding: "utf8" });
const skip = spawnSync("pwsh", ["--version"]).status === 0 ? false : "no pwsh here: the drill workflow's plan job runs the same check (preflight.mjs)";

test("hand-verify: a good computer gets the receipt, each thing gone wrong stops the run without one", { skip }, () => {
  const run = pwsh("hand-verify-check.ps1");
  assert.equal(run.status, 0, run.stderr || run.stdout);
});

test("lsun-batch-verify: nothing not seen is said to have passed, and whatever goes wrong nothing is left behind", { skip }, () => {
  const run = pwsh("lsun-batch-verify-check.ps1");
  assert.equal(run.status, 0, run.stderr || run.stdout);
});

test("lsun-batch-verify: a run that cannot begin ends with 2 and says why", { skip }, () => {
  const run = pwsh("lsun-batch-verify.ps1", "-CheckKit", "-NoAutoDownload");
  assert.equal(run.status, 2);
  assert.match(run.stdout, /NOT RUN: -CandidatePackage: no file/);
});

test("hand-verify: a run that cannot begin ends with 1, says why and prints no receipt", { skip }, () => {
  const run = pwsh("hand-verify.ps1", "-ExpectedVersion", "2.0.0-pion.6");
  assert.equal(run.status, 1);
  assert.match(run.stdout, /NOT PASSED: .+\n.*the installed Comma was not changed/);
  assert.doesNotMatch(run.stdout, /REAL_WINDOWS_RECEIPT/);
});
