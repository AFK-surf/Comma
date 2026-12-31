// lanes.sh on this machine's processes and its own timeout (GNU's kills the whole group at the cap, uutils' only the
// command: either way nothing of a lane may be left once it is reaped). The stand-in compiler starts a child, and both
// block on a FIFO no one writes to, unless told to end by itself.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync, execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync, chmodSync, existsSync, readFileSync, readdirSync, rmSync, openSync, closeSync } from "node:fs";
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
  const r = spawnSync("bash", ["-c", `set -euo pipefail
    export RUNNER_TEMP="${dir}" JOB_START_EPOCH=$(( $(date +%s) - 10 )) SOFT_CAP=${cap} PION_CAS_NO_SAVE=false
    . "${lanes}"
    ${script}`], { stdio: ["ignore", out, out] });
  closeSync(out);
  const output = readFileSync(join(dir, "out"), "utf8");
  if (r.error) throw r.error;
  assert.equal(r.status, 0, output);
  assert.doesNotMatch(output, /no such job|unbound variable/);
  return { out: output };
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
  for (const f of readdirSync(dir).filter((name) => name.endsWith(".child"))) {
    try {
      const pid = Number(readFileSync(join(dir, f), "utf8"));
      if (!Number.isSafeInteger(pid) || pid <= 0) continue;
      process.kill(pid, "SIGKILL");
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

test("lanes cut together at the cap are all accounted for after Bash has reported their deaths", { skip: !linux }, (t) => {
  const { dir, pionc } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 12, `
    lane_start good "${dir}/good.out" - "${pionc}" good exit 0
    for n in web harness desktop; do lane_start "$n" "${dir}/$n.out" - "${pionc}" "$n"; done
    # Let Bash observe all three deaths before the next wait, without consuming their statuses.
    for pid in "\${LANE_PID[@]}"; do tail --pid="$pid" -s 0.02 -f /dev/null; done
    while lane_reap_next; do
      [[ $REAPED_PID == "\${LANE_PID[$REAPED_LANE]}" ]]
      echo "reaped $REAPED_LANE $REAPED_RC"
    done
    for n in web harness desktop; do lane_failed "$n"; said "$n" "$n"; done
    if lane_failed good; then exit 1; fi
    lanes_ended
    echo "groups ended"
  `);
  assert.equal(r.out.match(/^reaped /gm)?.length, 4);
  assert.match(r.out, /reaped good 0\n/);
  assert.equal(alive(pidOf(dir, "good.child")), false, "the successful lane left a child");
  for (const n of ["web", "harness", "desktop"]) {
    assert.match(r.out, new RegExp(`reaped ${n} (124|137)\\n`));
    assert.match(r.out, new RegExp(`${n} ended with status (124|137) as it reached the 12s cap`));
    assert.equal(alive(pidOf(dir, n + ".child")), false, n);
  }
  assert.match(r.out, /groups ended/);
});

test("an already finished extra pid is returned before a blocked lane, with each status intact", { skip: !linux }, (t) => {
  const { dir } = setup();
  t.after(() => cleanup(dir));
  sh(dir, 15, `
    lane_start slow "${dir}/slow.out" - cat "${dir}/hold"
    exec 3> "${dir}/hold"
    (exit 17) & extra=$!
    wait "$extra" || [[ $? == 17 ]]
    lane_reap_next "$extra"
    [[ $REAPED_PID == "$extra" && -z $REAPED_LANE && $REAPED_RC == 17 ]]
    exec 3>&-
    lane_reap_next
    [[ $REAPED_LANE == slow && $REAPED_RC == 0 ]]
    lanes_ended
  `);
});

test("an extra pid and lanes finishing together keep distinct success and failure statuses", { skip: !linux }, (t) => {
  const { dir } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 30, `
    (exit 0) & apt=$!
    lane_start good "${dir}/good.out" - true
    lane_start bad "${dir}/bad.out" - bash -c 'exit 127'
    for pid in "$apt" "\${LANE_PID[@]}"; do tail --pid="$pid" -s 0.02 -f /dev/null; done
    jobs > /dev/null
    extra=("$apt")
    while lane_reap_next "\${extra[@]}"; do
      if [[ -z $REAPED_LANE ]]; then [[ $REAPED_PID == "$apt" ]]; extra=(); fi
      echo "reaped \${REAPED_LANE:-apt} $REAPED_RC"
    done
    lane_failed bad
    said bad bad
    lanes_ended
  `);
  assert.deepEqual(r.out.match(/^reaped .+$/gm)?.sort(), ["reaped apt 0", "reaped bad 127", "reaped good 0"]);
  assert.match(r.out, /bad failed \(exit 127\)/);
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
  const { dir } = setup();
  t.after(() => cleanup(dir));
  const r = sh(dir, 20, `
    lane_start hold "${dir}/hold.out" - cat "${dir}/hold"
    exec 3> "${dir}/hold"
    rc=0
    lanes_ended || rc=$?
    echo "rc=$rc"
    exec 3>&-
    lane_reap_next
    lanes_ended
  `);
  assert.match(r.out, /hold: pgrep -g \d+ exit 0/);
  assert.match(r.out, /rc=1/);
});
