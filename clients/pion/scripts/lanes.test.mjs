// lanes.sh on this machine's processes and its own timeout (GNU's kills the whole group at the cap, uutils' only the
// command: either way nothing of a lane may be left once it is reaped). The stand-in compiler starts a child, and both
// block on a FIFO no one writes to, unless told to end by itself.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync, execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync, chmodSync, existsSync, readFileSync, rmSync, openSync, closeSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const lanes = join(dirname(fileURLToPath(import.meta.url)), "lanes.sh");
const linux = process.platform === "linux";

// (pionc <name> [exit <status>]: writes <name>.ran, starts a child, then ends with <status> or blocks)
function setup() {
  const dir = mkdtempSync(join(tmpdir(), "lanes-"));
  execFileSync("mkfifo", [join(dir, "hold")]);
  const pionc = join(dir, "pionc");
  writeFileSync(pionc, `#!/usr/bin/env bash
echo ran > "${dir}/$1.ran"
cat "${dir}/hold" &
echo $! > "${dir}/$1.child"
[ "\${2:-}" = exit ] && exit "$3"
cat "${dir}/hold"
`);
  chmodSync(pionc, 0o755);
  return { dir, pionc };
}

// (a bash script with lanes.sh sourced and the cap given as seconds after a start 10s ago; its output in a file, not a
// pipe, so a process it left cannot keep this test waiting)
function sh(dir, cap, script) {
  const out = openSync(join(dir, "out"), "w");
  const r = spawnSync("bash", ["-c", `export RUNNER_TEMP="${dir}" JOB_START_EPOCH=$(( $(date +%s) - 10 )) SOFT_CAP=${cap} PION_CAS_NO_SAVE=false; . "${lanes}"; ${script}`], { stdio: ["ignore", out, out] });
  closeSync(out);
  return { status: r.status, out: readFileSync(join(dir, "out"), "utf8") };
}

function alive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function pidOf(dir, name) {
  return Number(readFileSync(join(dir, name), "utf8"));
}

function cleanup(dir) {
  for (const f of ["cut.child", "left.child", "a.child", "b.child", "hold.child", "group"]) {
    try {
      const pid = Number(readFileSync(join(dir, f), "utf8"));
      process.kill(f === "group" ? -pid : pid, "SIGKILL");
    } catch {}
  }
  rmSync(dir, { recursive: true, force: true });
}

test("a lane cut at the cap leaves nothing of its group and is said to have reached it", { skip: !linux }, (t) => {
  const { dir, pionc } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 12, `lane_start cut "${dir}/cut.out" - "${pionc}" cut; lane_reap_next; echo "rc=$REAPED_RC"; said cut "the stand-in"; lanes_ended && echo "groups ended"`);
  assert.match(r.out, /rc=(124|137)\n/);
  assert.match(r.out, /the stand-in ended with status (124|137) as it reached the 12s cap this job gives its lanes, after running \ds: it gives no test result\. Whether this run's progress was saved/);
  assert.match(r.out, /groups ended/);
  assert.equal(alive(pidOf(dir, "cut.child")), false, "the stand-in's child still runs");
});

test("what a lane left running in its group when it ended is ended when it is reaped", { skip: !linux }, (t) => {
  const { dir, pionc } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 300, `lane_start left "${dir}/left.out" - "${pionc}" left exit 0; lane_reap_next; echo "rc=$REAPED_RC"; lanes_ended && echo "groups ended"`);
  assert.match(r.out, /rc=0\n/);
  assert.match(r.out, /groups ended/);
  assert.equal(alive(pidOf(dir, "left.child")), false, "the child it left still runs");
});

test("a lane that ends by itself with 124 before another reaches the cap is said to fail", { skip: !linux }, (t) => {
  const { dir, pionc } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 12, `lane_start b "${dir}/b.out" - "${pionc}" b; lane_start a "${dir}/a.out" - "${pionc}" a exit 124; lane_reap_next; lane_reap_next; said a "lane a"; said b "lane b"`);
  assert.match(r.out, /lane a failed \(exit 124\)/);
  assert.match(r.out, /lane b ended with status (124|137) as it reached the 12s cap/);
});

test("a lane that fails before the cap is said to fail", { skip: !linux }, (t) => {
  const { dir, pionc } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 300, `lane_start a "${dir}/a.out" - "${pionc}" a exit 7; lane_reap_next; said a "the stand-in"`);
  assert.match(r.out, /the stand-in failed \(exit 7\)/);
});

test("a lane is not started when the cap has passed at the check before it", { skip: !linux }, (t) => {
  const { dir, pionc } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 5, `lane_start late "${dir}/late.out" - "${pionc}" late; lane_reap_next || echo "none to reap"; said late "the stand-in"; lanes_ended && echo "groups ended"`);
  assert.equal(existsSync(join(dir, "late.ran")), false, "the stand-in ran");
  assert.match(r.out, /none to reap/);
  assert.match(r.out, /the stand-in was not run: the 5s cap this job gives its lanes had passed when it was to start/);
  assert.match(r.out, /groups ended/);
});

test("every started lane is in the permit's check, its group not taken for ended while a process is in it", { skip: !linux }, (t) => {
  const { dir, pionc } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 300, `lane_start hold "${dir}/hold.out" - "${pionc}" hold; echo "\${LANE_PID[hold]}" > "${dir}/group"; until [ -s "${dir}/hold.child" ]; do :; done; lanes_ended; echo "rc=$?"`);
  assert.match(r.out, /hold: pgrep -g \d+ exit 0/);
  assert.match(r.out, /rc=1/);
});
