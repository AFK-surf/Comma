#!/usr/bin/env node
// Runs a packaged app's `--mesh-probe` and holds it to a clean pass:
//
//   node check-mesh-probe.mjs <app executable>
//
// It passes only when the probe said `"ok":true`, named the endpoint it bound, and ran to a clean end (exit 0, no
// signal: the probe prints its answer before it closes the mesh, so a crash on closing fails here). Exit 0 then; 1
// otherwise, with the probe's output and what it means.
import { spawnSync } from "node:child_process";

const [exe] = process.argv.slice(2);
if (!exe) {
  console.error("usage: check-mesh-probe.mjs <app executable>");
  process.exit(2);
}

const WHAT_IT_PROVES =
  "check-mesh-probe: the probe starts the app's mesh and binds an endpoint with no relay, Salix or DHT: it dials " +
  "nothing and waits for no public network. It can fail for a reason of this runner's (no local UDP endpoint could " +
  "be made): keep these diagnostics and run it again before taking it for a damaged package. Passing proves the mesh " +
  "starts on this runner, not that a person reaches a real station.";

const run = spawnSync(exe, ["--mesh-probe"], { encoding: "utf8", timeout: 60_000 });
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
if (typeof said.endpoint !== "string" || said.endpoint === "") fail("the probe named no endpoint");
console.log("check-mesh-probe: ok, the packaged app starts its mesh and binds an endpoint");
