#!/usr/bin/env node
// Runs a packaged app's `--mesh-probe` and holds it to the package's own mesh library:
//
//   node check-mesh-probe.mjs <app executable> <the package's mesh library file>
//
// The probe is run without COMMA_MESH_LIB (which the app would try first), so a library elsewhere on the build machine
// cannot stand in for the packaged one. It passes only when the probe ran to a clean end (exit 0, no signal: the probe
// prints its answer before it closes the mesh, so a crash on closing fails here), said `"ok":true`, and loaded, by its
// real path, the package's file. Exit 0 then; 1 otherwise, with the probe's output and what it means.
import { spawnSync } from "node:child_process";
import { realpathSync } from "node:fs";
import { resolve } from "node:path";

const [exe, expected] = process.argv.slice(2);
if (!exe || !expected) {
  console.error("usage: check-mesh-probe.mjs <app executable> <the package's mesh library file>");
  process.exit(2);
}

const WHAT_IT_PROVES =
  "check-mesh-probe: the probe loads the package's mesh library and binds an endpoint with no relay, Salix off, " +
  "relay disabled and no DHT on the native side: it dials nothing and waits for no public network. It can fail for " +
  "a reason of this runner's (no local UDP endpoint could be made): keep these diagnostics and run it again before " +
  "taking it for a damaged library. Passing proves the library loads and starts on this runner, not that a person " +
  "reaches a real station.";

const env = { ...process.env };
delete env.COMMA_MESH_LIB;
const run = spawnSync(exe, ["--mesh-probe"], { encoding: "utf8", env, timeout: 60_000 });
const out = (run.stdout ?? "").trim();
console.log(out);
if (run.stderr) console.error(run.stderr.trim());

const fail = (why) => {
  console.error(`check-mesh-probe: ${why} (exit ${run.status ?? run.signal ?? run.error?.message})`);
  console.error(WHAT_IT_PROVES);
  process.exit(1);
};

// (it ran, and ended cleanly: its answer is printed before the mesh closes, and a crash there must not pass)
if (run.error) fail(`the probe did not run: ${run.error.message}`);
if (run.signal) fail(`the probe was ended by ${run.signal}`);
if (run.status !== 0) fail("the probe did not end cleanly");

const line = out.split(/\r?\n/).reverse().find((l) => l.trim().startsWith("{"));
if (!line) fail("the probe printed no JSON");
let said;
try {
  said = JSON.parse(line);
} catch {
  fail(`the probe's output is not JSON: ${line}`);
}
if (said.ok !== true) fail(`the probe said ${JSON.stringify(said)}`);
if (typeof said.library !== "string" || said.library === "") fail("the probe named no library");

const real = (p) => {
  try {
    return realpathSync.native(resolve(p));
  } catch {
    return null;
  }
};
const loaded = real(said.library);
const packaged = real(expected);
if (!packaged) fail(`the package's library is not at ${expected}`);
const same =
  process.platform === "win32"
    ? loaded?.toLowerCase() === packaged.toLowerCase()
    : loaded === packaged;
if (!same) fail(`the probe loaded ${said.library}, not the package's ${expected}`);
console.log(`check-mesh-probe: ok, the package's library (${packaged}) loads and binds an endpoint`);
