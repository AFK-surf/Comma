import assert from "node:assert/strict";
import { test } from "node:test";
import { POLL_S, REGISTER_S, TOTAL_S, waitWindowsParts } from "../.github/scripts/wait-pion-ci.mjs";

const env = { GITHUB_EVENT_NAME: "push", GITHUB_REF: "refs/heads/main", GITHUB_REPOSITORY: "o/r", GITHUB_SHA: "abc" };
const part = "launcher:win32-x64";

function scenario(statuses, probes = [part], overrides = {}, recent = []) {
  let time = 0;
  let calls = 0;
  let recentCalls = 0;
  const options = {
    env: { ...env, ...overrides },
    log() {},
    now: () => time,
    sleep: async (ms) => { time += ms; },
    missing(parts) {
      assert.deepEqual(parts, ["launcher"]);
      assert.ok(probes.length, "unexpected R2 probe");
      const result = probes.length > 1 ? probes.shift() : probes[0];
      if (result instanceof Error) throw result;
      return result;
    },
    async read(path) {
      if (path === "repos/o/r/actions/workflows/station.yml/runs?event=push&branch=main&per_page=10") {
        recentCalls++;
        return { workflow_runs: recent };
      }
      assert.equal(path, "repos/o/r/actions/workflows/station.yml/runs?head_sha=abc&event=push&branch=main&per_page=100");
      const state = statuses[Math.min(calls++, statuses.length - 1)];
      if (state instanceof Error) throw state;
      const run = { path: ".github/workflows/station.yml", event: "push", id: 2, status: "completed", conclusion: state };
      return { workflow_runs: state ? [
        { ...run, id: 1, conclusion: "failure" },
        state === "in_progress" ? { ...run, status: state, conclusion: null } : run,
      ] : [] };
    },
  };
  return { wait: () => waitWindowsParts(["launcher"], options), calls: () => calls, recentCalls: () => recentCalls, seconds: () => time / 1000 };
}

test("a warm R2 needs no Actions calls or sleeps", async () => {
  const s = scenario([], [""]);
  await s.wait();
  assert.equal(s.calls(), 0);
  assert.equal(s.seconds(), 0);
});

test("PR, queue, manual and other branch builds do not even probe R2", async () => {
  for (const overrides of [
    { GITHUB_EVENT_NAME: "pull_request" },
    { GITHUB_EVENT_NAME: "workflow_dispatch" },
    { GITHUB_REF: "refs/heads/garden-mq/123" },
    { GITHUB_REF: "refs/heads/topic" },
  ]) {
    const s = scenario([], [], overrides);
    await s.wait();
    assert.equal(s.calls(), 0);
  }
});

test("late registration, running, then success requires a fresh R2 hit", async () => {
  const s = scenario([null, "in_progress", "success"], [part, part, part, ""]);
  await s.wait();
  assert.equal(s.calls(), 3);
  assert.equal(s.seconds(), 2 * POLL_S);
});

test("publication unblocks the build while other Station jobs run", async () => {
  const s = scenario(["in_progress"], [part, ""]);
  await s.wait();
  assert.equal(s.calls(), 1);
});

for (const result of ["failure", "cancelled"]) {
  test(`Station ${result} cannot invalidate parts already published`, async () => {
    const s = scenario([result], [part, ""]);
    await s.wait();
    assert.equal(s.seconds(), 0);
  });

  test(`Station ${result} fails without sleeping if the key is still missing`, async () => {
    const s = scenario([result]);
    await assert.rejects(s.wait(), new RegExp(result));
    assert.equal(s.seconds(), 0);
  });
}

test("a push without Station stops at the registration deadline", async () => {
  const s = scenario([null]);
  await assert.rejects(s.wait(), /No Station push run for abc/);
  assert.equal(s.seconds(), REGISTER_S);
});

test("success with a missing key names the absent artifact", async () => {
  await assert.rejects(scenario(["success"]).wait(), /succeeded.*launcher:win32-x64/);
});

test("a stalled publisher has a finite polling budget", async () => {
  const s = scenario(["in_progress"]);
  await assert.rejects(s.wait(), /Timed out/);
  assert.equal(s.calls(), TOTAL_S / POLL_S);
});

test("R2 probe errors and transient Actions errors retry without accepting an unknown key", async () => {
  const r2 = Object.assign(new Error("R2 unavailable"), { status: 1 });
  const github = Object.assign(new Error("Actions unavailable"), { status: 503 });
  const s = scenario([github, "success", "success"], [r2, part, part, r2, part, ""]);
  await s.wait();
  assert.equal(s.calls(), 3);
  assert.equal(s.seconds(), 3 * POLL_S);
});

test("a push without its own run notices publication during registration", async () => {
  const s = scenario([null], [part, ""]);
  await s.wait();
  assert.equal(s.calls(), 1);
  assert.equal(s.seconds(), POLL_S);
});

for (const state of [null, "cancelled"]) {
  test(`an earlier main publisher outlives registration when this run is ${state ?? "absent"}`, async () => {
    const probes = Array(REGISTER_S / POLL_S + 1).fill(part);
    const s = scenario([state], [...probes, ""], {}, [
      { id: 2, status: "completed" },
      { id: 1, head_sha: "earlier", status: "in_progress" },
    ]);
    await s.wait();
    assert.ok(s.recentCalls() > 0);
    assert.equal(s.seconds(), REGISTER_S + POLL_S);
  });
}

test("a completed earlier publisher cannot extend the registration window", async () => {
  const s = scenario([null], [part], {}, [{ id: 1, status: "completed" }]);
  await assert.rejects(s.wait(), /No Station push run/);
  assert.equal(s.recentCalls(), 1);
  assert.equal(s.seconds(), REGISTER_S);
});

test("a last-minute publication wins over a registration error", async () => {
  const probes = Array(REGISTER_S / POLL_S + 1).fill(part);
  const s = scenario([null], [...probes, ""]);
  await s.wait();
  assert.equal(s.seconds(), REGISTER_S);
});
