// The Pion CI gate of comma-pion-desktop-staging.yml (.github/scripts/wait-pion-ci.mjs): which workflows a push
// waits for, the verdict on their runs, and the gate's handling of API failures and newer pushes. No network.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { CANCEL_POLL_S, CANCEL_SUPERSEDE_GRACE_S, decide, FINAL_POLL_RESERVE_MS, filesOf, gate, globRegExp, pushPaths, REGISTER_S, TOTAL_S, triggers } from "../.github/scripts/wait-pion-ci.mjs";

const CI = ".github/workflows/comma-pion-ci.yml";
const WIN = ".github/workflows/comma-pion-windows.yml";
const STATION = ".github/workflows/station.yml";

const ciYaml = `name: X
# a top-level comment
on:
  push:
    branches: [main]
    paths:
      - "clients/pion/**"
      - "clients/**.ts"
      - ".github/workflows/comma-pion-ci.yml"
# another one, between keys
  pull_request:
    paths:
      - "pr-only/**"
jobs: {}
`;
const winYaml = `'on':
  push:
    branches: [main]
    paths:
      - "clients/pion/**"
      - "!clients/pion/**/*_test.pion"
  pull_request:
    paths:
      - "clients/pion/**"
`;
const stationYaml = `on:
  push:
    branches: [main]
    paths:
      - "systems/station/**"
      - "pnpm-lock.yaml"
`;
const yamls = { [CI]: ciYaml, [WIN]: winYaml, [STATION]: stationYaml };

const run = (path, id, status, conclusion = null, extra = {}) => ({
  id,
  path,
  event: "push",
  status,
  conclusion,
  html_url: `https://github.com/o/r/actions/runs/${id}`,
  ...extra,
});

function required(files) {
  return [CI, WIN, STATION].filter((p) => triggers(files, pushPaths(yamls[p])));
}

test("a workflow's push paths, not its pull_request paths, through comments and a quoted on", () => {
  assert.deepEqual(pushPaths(ciYaml), ["clients/pion/**", "clients/**.ts", ".github/workflows/comma-pion-ci.yml"]);
  assert.deepEqual(pushPaths(winYaml), ["clients/pion/**", "!clients/pion/**/*_test.pion"]);
  assert.deepEqual(pushPaths(`"on":\n  push:\n    branches: [main]\n`), null);
  assert.deepEqual(pushPaths(`on:\n  pull_request:\n    paths:\n      - a\n`), []);
});

test("an unsupported paths form is an error, never an empty list", () => {
  assert.throws(() => pushPaths(`on:\n  push:\n    paths: ["a/**"]\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    paths-ignore:\n      - a\n`), /unsupported/);
  assert.throws(() => pushPaths(`on: [push]\n`), /unsupported/);
});

test("quoted keys and list items at the key's own indent", () => {
  assert.deepEqual(pushPaths(`on:\n  'push':\n    "paths":\n    - "a/**"\n    - b/c\n  pull_request:\n    paths:\n      - x\n`), ["a/**", "b/c"]);
  assert.deepEqual(pushPaths(`"on":\n  "push":\n    branches: [main]\n    'paths':\n      - 'q/**'\n`), ["q/**"]);
});

test("a quoted paths-ignore, a flow or block value, or an empty list is an error", () => {
  assert.throws(() => pushPaths(`on:\n  push:\n    'paths-ignore':\n      - a\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    "paths": [a]\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    paths: >\n      a\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    paths:\n      - [a, b]\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    paths:\n      - |\n        a\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    paths:\n      - *anchor\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    paths:\n  pull_request:\n`), /unsupported/);
  assert.throws(() => pushPaths(`on:\n  push:\n    paths:\njobs: {}\n`), /unsupported/);
});

test("glob: ** across directories, **/ for zero or more of them, * within one", () => {
  assert.ok(globRegExp("a/**/b").test("a/b"));
  assert.ok(globRegExp("a/**/b").test("a/x/y/b"));
  assert.ok(!globRegExp("a/**/b").test("a/xb"));
  assert.ok(globRegExp("clients/**.ts").test("clients/p/q.ts"));
  assert.ok(!globRegExp("a/*.yml").test("a/b/c.yml"));
});

test("which workflows a push triggers", () => {
  assert.deepEqual(required(["clients/pion/packages/comma_app/src/a.pion"]), [CI, WIN]);
  assert.deepEqual(required(["clients/packages/core/src/x.ts"]), [CI]);
  assert.deepEqual(required(["clients/pion/packages/comma_app/src/a_test.pion"]), [CI]);
  assert.deepEqual(required(["clients/pion/a_test.pion"]), [CI]);
  assert.deepEqual(required(["systems/station/src/main.ts"]), [STATION]);
  assert.deepEqual(required(["clients/pion/a.pion", "systems/station/src/main.ts"]), [CI, WIN, STATION]);
  assert.deepEqual(required(["docs/x.md"]), []);
});

// The repository's own workflow files: each push filter parses, and a push triggers what its paths say.
test("the repository's workflows: Station gates a station change, and station tests publish nothing", () => {
  const read = (p) => pushPaths(readFileSync(new URL(`../${p}`, import.meta.url), "utf8"));
  const real = (files) => [CI, WIN, STATION].filter((p) => triggers(files, read(p)));
  assert.deepEqual(real(["systems/station/src/connector/connector.ts"]), [STATION]);
  assert.deepEqual(real(["clients/pion/packages/comma_app/src/a.pion", "systems/station/src/connector/connector.ts"]), [CI, WIN, STATION]);
  const staging = read(".github/workflows/comma-pion-desktop-staging.yml");
  assert.equal(triggers(["systems/station/src/foo.ts"], staging), true);
  assert.equal(triggers(["systems/station/test/foo.test.ts"], staging), false);
  assert.equal(triggers(["systems/station/test/fixtures/a.json", "systems/station/src/b.test.ts"], staging), false);
  assert.equal(triggers(["systems/station/test/foo.test.ts", "systems/station/src/foo.ts"], staging), true);
  assert.deepEqual(real(["systems/station/native/qcc-driver/src/qcc_win_hooks.hpp"]), [STATION]);
  assert.equal(triggers(["systems/station/native/qcc-driver/src/qcc_win_hooks.hpp"], staging), true);
});

test("a rename's old path counts", () => {
  const files = filesOf({ files: [{ filename: "systems/x.ts", previous_filename: "clients/pion/x.pion" }] });
  assert.deepEqual(files, ["systems/x.ts", "clients/pion/x.pion"]);
  assert.deepEqual(required(files), [CI, WIN]);
});

test("both workflows triggered and green: pass", () => {
  const v = decide({ runs: [run(CI, 1, "completed", "success"), run(WIN, 2, "completed", "success")], required: [CI, WIN], elapsedS: 90 });
  assert.equal(v.verdict, "pass");
});

test("one red run fails at once, the other still running", () => {
  const v = decide({ runs: [run(CI, 1, "completed", "failure"), run(WIN, 2, "in_progress")], required: [CI, WIN], elapsedS: 30 });
  assert.equal(v.verdict, "fail");
  assert.match(v.lines[0], /Comma Pion CI: failure https:\/\/github.com\/o\/r\/actions\/runs\/1/);
});

test("a timed-out or cancelled run fails", () => {
  for (const c of ["timed_out", "cancelled", "action_required"]) {
    assert.equal(decide({ runs: [run(WIN, 2, "completed", c)], required: [WIN], elapsedS: 10 }).verdict, "fail");
  }
});

test("only systems/station changed: Station must run green; red or never registered fails", () => {
  const req = required(["systems/station/src/connector/connector.ts"]);
  assert.equal(decide({ runs: [], required: req, elapsedS: 0 }).verdict, "wait");
  assert.equal(decide({ runs: [run(STATION, 3, "completed", "success")], required: req, elapsedS: 300 }).verdict, "pass");
  const red = decide({ runs: [run(STATION, 3, "completed", "failure")], required: req, elapsedS: 300 });
  assert.equal(red.verdict, "fail");
  assert.match(red.lines[0], /^Station: failure/);
  const missing = decide({ runs: [], required: req, elapsedS: REGISTER_S });
  assert.equal(missing.verdict, "fail");
  assert.match(missing.lines[0], /^Station: no push run/);
});

test("a change to nothing any of them run on, and no run: pass at once", () => {
  assert.equal(decide({ runs: [], required: required(["docs/x.md"]), elapsedS: 0 }).verdict, "pass");
});

test("not triggered by the paths, but a run of the commit exists: it is waited for, red fails", () => {
  assert.equal(decide({ runs: [run(CI, 1, "in_progress")], required: [], elapsedS: 0 }).verdict, "wait");
  assert.equal(decide({ runs: [run(CI, 1, "completed", "success")], required: [], elapsedS: 30 }).verdict, "pass");
  assert.equal(decide({ runs: [run(CI, 1, "completed", "failure")], required: [], elapsedS: 30 }).verdict, "fail");
});

test("a newer run (a rerun) that is green replaces an older red one", () => {
  assert.equal(decide({ runs: [run(CI, 1, "completed", "failure"), run(CI, 5, "completed", "success")], required: [CI], elapsedS: 20 }).verdict, "pass");
  assert.equal(decide({ runs: [run(CI, 1, "completed", "success", { run_attempt: 2 })], required: [CI], elapsedS: 20 }).verdict, "pass");
});

test("a triggered workflow with no run: wait, then fail after the registration window", () => {
  assert.equal(decide({ runs: [], required: [CI], elapsedS: REGISTER_S - 15 }).verdict, "wait");
  const v = decide({ runs: [], required: [CI], elapsedS: REGISTER_S });
  assert.equal(v.verdict, "fail");
  assert.match(v.lines[0], /no push run/);
});

test("a run still pending at the time limit fails", () => {
  assert.equal(decide({ runs: [run(CI, 1, "in_progress")], required: [CI], elapsedS: TOTAL_S - 15 }).verdict, "wait");
  assert.equal(decide({ runs: [run(CI, 1, "in_progress")], required: [CI], elapsedS: TOTAL_S }).verdict, "fail");
});

test("runs of other workflows and events are ignored", () => {
  const other = run(".github/workflows/client-checks.yml", 9, "completed", "failure");
  const pr = { ...run(CI, 10, "completed", "failure"), event: "pull_request" };
  assert.equal(decide({ runs: [other, pr, run(CI, 1, "completed", "success")], required: [CI], elapsedS: 5 }).verdict, "pass");
});

// gate() over a scripted API: `routes` maps a path prefix to a list of responses (an Error is thrown), the last one
// repeated; a function response is called with the clock ({ now, advance }: a slow call); a clock that moves only by
// sleep and such calls.
function harness(routes, { selfWorkflow = "", runNumber = 0, before = "def" } = {}) {
  let t = 0;
  const sleeps = [];
  const calls = [];
  const out = [];
  const logs = [];
  const summaries = [];
  const timeouts = [];
  const api = async (path, { timeoutMs } = {}) => {
    calls.push(path);
    timeouts.push(timeoutMs);
    const key = Object.keys(routes).find((k) => path.startsWith(k));
    if (!key) throw new Error(`unexpected ${path}`);
    const list = routes[key];
    const r = list.length > 1 ? list.shift() : list[0];
    if (r instanceof Error) throw r;
    return typeof r === "function" ? r({ now: () => t, advance: (ms) => (t += ms) }) : r;
  };
  const opts = {
    api,
    sleep: async (ms) => {
      sleeps.push(ms);
      t += ms;
    },
    now: () => t,
    log: (s) => logs.push(s),
    output: (l) => out.push(l),
    summary: (l) => summaries.push(l),
    readFile: (p) => yamls[p],
    repo: "o/r",
    sha: "abc",
    before,
    selfWorkflow,
    runNumber,
    backoffMs: 1,
  };
  return { run: () => gate(opts), calls, out, logs, summaries, sleeps, timeouts, now: () => t };
}
const http = (status) => Object.assign(new Error(`HTTP ${status}`), { status });
const wfRuns = (wf, ...runs) => ({ [`repos/o/r/actions/workflows/${wf}/runs`]: [{ workflow_runs: runs }] });

test("a compare that keeps failing fails the gate, never a pass on fewer files", async () => {
  const h = harness({
    "repos/o/r/compare/": [http(503)],
    "repos/o/r/commits/": [{ files: [{ filename: "systems/station/a.ts" }] }],
    ...wfRuns("comma-pion-ci.yml"),
    ...wfRuns("comma-pion-windows.yml"),
    ...wfRuns("station.yml"),
  });
  await assert.rejects(h.run(), /compare def\.\.\.abc failed/);
  assert.equal(h.calls.filter((c) => c.includes("/compare/")).length, 4);
  assert.ok(!h.calls.some((c) => c.includes("/commits/")));
  assert.deepEqual(h.out, []);
});

test("a compare that fails once and then answers: the gate goes on", async () => {
  const h = harness({
    "repos/o/r/compare/": [http(503), { files: [{ filename: "clients/pion/a.pion" }] }],
    ...wfRuns("comma-pion-ci.yml", run(CI, 1, "completed", "success")),
    ...wfRuns("comma-pion-windows.yml", run(WIN, 2, "completed", "success")),
    ...wfRuns("station.yml"),
  });
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.deepEqual(h.out, ["proceed=true"]);
});

test("a push with no before reads the commit's own files", async () => {
  const h = harness(
    {
      "repos/o/r/commits/": [{ files: [{ filename: "systems/station/a.ts" }] }],
      ...wfRuns("comma-pion-ci.yml"),
      ...wfRuns("comma-pion-windows.yml"),
      ...wfRuns("station.yml", run(STATION, 3, "completed", "success")),
    },
    { before: "0000000000000000000000000000000000000000" },
  );
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.ok(h.calls[0].startsWith("repos/o/r/commits/abc"));
});

test("only station changed, a CI run of the commit in progress: waited for, then green passes", async () => {
  const h = harness({
    "repos/o/r/compare/": [{ files: [{ filename: "systems/station/a.ts" }] }],
    "repos/o/r/actions/workflows/comma-pion-ci.yml/runs": [{ workflow_runs: [run(CI, 1, "in_progress")] }, { workflow_runs: [run(CI, 1, "completed", "success")] }],
    ...wfRuns("comma-pion-windows.yml"),
    ...wfRuns("station.yml", run(STATION, 3, "completed", "success")),
  });
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.ok(h.logs.some((l) => /Comma Pion CI: in_progress/.test(l)));
});

test("only station changed, a CI run of the commit goes red: fail", async () => {
  const h = harness({
    "repos/o/r/compare/": [{ files: [{ filename: "systems/station/a.ts" }] }],
    "repos/o/r/actions/workflows/comma-pion-ci.yml/runs": [{ workflow_runs: [run(CI, 1, "in_progress")] }, { workflow_runs: [run(CI, 1, "completed", "failure")] }],
    ...wfRuns("comma-pion-windows.yml"),
    ...wfRuns("station.yml"),
  });
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.deepEqual(h.out, []);
});

test("a newer main push run of this workflow: proceed=false, exit 0", async () => {
  const h = harness(
    {
      "repos/o/r/compare/": [{ files: [{ filename: "clients/pion/a.pion" }] }],
      ...wfRuns("comma-pion-ci.yml", run(CI, 1, "in_progress")),
      ...wfRuns("comma-pion-windows.yml", run(WIN, 2, "in_progress")),
      ...wfRuns("station.yml"),
      ...wfRuns("comma-pion-desktop-staging.yml", { run_number: 41 }, { run_number: 40 }),
    },
    { selfWorkflow: "comma-pion-desktop-staging.yml", runNumber: 40 },
  );
  assert.deepEqual(await h.run(), { code: 0, proceed: false });
  assert.deepEqual(h.out, ["proceed=false"]);
  assert.ok(h.logs.includes("superseded by newer main push run #41; skipping windows"));
});

test("no newer run of this workflow: proceed=true once green", async () => {
  const h = harness(
    {
      "repos/o/r/compare/": [{ files: [{ filename: "clients/pion/a.pion" }] }],
      ...wfRuns("comma-pion-ci.yml", run(CI, 1, "completed", "success")),
      ...wfRuns("comma-pion-windows.yml", run(WIN, 2, "completed", "success")),
      ...wfRuns("station.yml"),
      ...wfRuns("comma-pion-desktop-staging.yml", { run_number: 40 }, { run_number: 39 }),
    },
    { selfWorkflow: "comma-pion-desktop-staging.yml", runNumber: 40 },
  );
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.deepEqual(h.out, ["proceed=true"]);
});

// The pass's summary line: what the paths required, what they skipped, and what ran anyway.
const passWith = (files, ci, win, station) =>
  harness({
    "repos/o/r/compare/": [{ files: files.map((filename) => ({ filename })) }],
    ...wfRuns("comma-pion-ci.yml", ...ci),
    ...wfRuns("comma-pion-windows.yml", ...win),
    ...wfRuns("station.yml", ...station),
  });
const summaryOf = (h) => h.logs.filter((l) => l.startsWith("wait-pion-ci-summary: "));

test("summary: a change none of them run on skips all three by path", async () => {
  const h = passWith([".github/workflows/comma-pion-desktop-staging.yml"], [], [], []);
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  const line = "wait-pion-ci-summary: required=[] skipped_by_path=[Comma Pion CI,Comma Pion Windows,Station] observed_extra=[]";
  assert.deepEqual(summaryOf(h), [line]);
  assert.deepEqual(h.summaries, [line]);
});

test("summary: some required, the rest skipped by path", async () => {
  const h = passWith(["clients/pion/a.pion"], [run(CI, 1, "completed", "success")], [run(WIN, 2, "completed", "success")], []);
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.deepEqual(h.summaries, ["wait-pion-ci-summary: required=[Comma Pion CI,Comma Pion Windows] skipped_by_path=[Station] observed_extra=[]"]);
});

test("summary: a run the paths did not ask for, waited for and green, is not skipped by path", async () => {
  const h = passWith(["systems/station/a.ts"], [run(CI, 1, "completed", "success")], [], [run(STATION, 3, "completed", "success")]);
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.deepEqual(h.summaries, ["wait-pion-ci-summary: required=[Station] skipped_by_path=[Comma Pion Windows] observed_extra=[Comma Pion CI]"]);
});

test("summary: none when the gate fails or a newer push supersedes it", async () => {
  const red = passWith(["clients/pion/a.pion"], [run(CI, 1, "completed", "failure")], [run(WIN, 2, "completed", "success")], []);
  assert.equal((await red.run()).code, 1);
  assert.deepEqual(red.summaries, []);
  const newer = harness(
    {
      "repos/o/r/compare/": [{ files: [{ filename: "clients/pion/a.pion" }] }],
      ...wfRuns("comma-pion-ci.yml", run(CI, 1, "completed", "success")),
      ...wfRuns("comma-pion-windows.yml", run(WIN, 2, "completed", "success")),
      ...wfRuns("station.yml"),
      ...wfRuns("comma-pion-desktop-staging.yml", { run_number: 41 }),
    },
    { selfWorkflow: "comma-pion-desktop-staging.yml", runNumber: 40 },
  );
  assert.deepEqual(await newer.run(), { code: 0, proceed: false });
  assert.deepEqual(newer.summaries, []);
});

// A newer push to main cancels this commit's runs, sometimes before this workflow's newer run registers.
const SELF = "comma-pion-desktop-staging.yml";
const cancelGate = (win, selfRuns, { ci = [run(CI, 1, "completed", "success")], selfWorkflow = SELF } = {}) =>
  harness(
    {
      "repos/o/r/compare/": [{ files: [{ filename: "clients/pion/a.pion" }] }],
      ...wfRuns("comma-pion-ci.yml", ...ci),
      "repos/o/r/actions/workflows/comma-pion-windows.yml/runs": win.map((r) => ({ workflow_runs: [r] })),
      ...wfRuns("station.yml"),
      [`repos/o/r/actions/workflows/${SELF}/runs`]: selfRuns.map((list) => ({ workflow_runs: list })),
    },
    { selfWorkflow, runNumber: 40 },
  );

test("cancelled, then a newer main push run registers within the grace: proceed=false, exit 0, no summary", async () => {
  const h = cancelGate([run(WIN, 2, "completed", "cancelled")], [[{ run_number: 40 }], [{ run_number: 41 }, { run_number: 40 }]]);
  assert.deepEqual(await h.run(), { code: 0, proceed: false });
  assert.deepEqual(h.out, ["proceed=false"]);
  assert.deepEqual(h.summaries, []);
  assert.deepEqual(h.sleeps, [CANCEL_POLL_S * 1000]);
});

test("cancelled and no newer push within the grace (a manual cancel): fail", async () => {
  const h = cancelGate([run(WIN, 2, "completed", "cancelled")], [[{ run_number: 40 }]]);
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.deepEqual(h.out, []);
  assert.equal(h.sleeps.reduce((a, b) => a + b, 0), CANCEL_SUPERSEDE_GRACE_S * 1000 - FINAL_POLL_RESERVE_MS);
  assert.ok(h.logs.some((l) => /::error::Pion CI gate: Comma Pion Windows: cancelled/.test(l)));
});

test("cancelled without --self-workflow: fail at once", async () => {
  const h = cancelGate([run(WIN, 2, "completed", "cancelled")], [[]], { selfWorkflow: "" });
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.deepEqual(h.sleeps, []);
});

test("cancelled and another run failed: fail at once", async () => {
  const h = cancelGate([run(WIN, 2, "completed", "cancelled")], [[{ run_number: 40 }]], { ci: [run(CI, 1, "completed", "failure")] });
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.deepEqual(h.sleeps, []);
  assert.ok(h.logs.some((l) => /::error::Pion CI gate: Comma Pion CI: failure/.test(l)));
});

test("cancelled, then rerun within the grace and green: proceed=true with the summary", async () => {
  const h = cancelGate(
    [run(WIN, 2, "completed", "cancelled"), run(WIN, 2, "in_progress", null, { run_attempt: 2 }), run(WIN, 2, "completed", "success", { run_attempt: 2 })],
    [[{ run_number: 40 }]],
  );
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.deepEqual(h.out, ["proceed=true"]);
  assert.deepEqual(h.summaries, ["wait-pion-ci-summary: required=[Comma Pion CI,Comma Pion Windows] skipped_by_path=[Station] observed_extra=[]"]);
});

// The grace and the total limit are absolute: a failed or slow read never carries the gate past them.
const winBy = (f) => ({ "repos/o/r/actions/workflows/comma-pion-windows.yml/runs": [f] });
const clockGate = (win, { ci = { workflow_runs: [run(CI, 1, "completed", "success")] }, self = { workflow_runs: [{ run_number: 40 }] } } = {}) =>
  harness(
    {
      "repos/o/r/compare/": [{ files: [{ filename: "clients/pion/a.pion" }] }],
      "repos/o/r/actions/workflows/comma-pion-ci.yml/runs": [ci],
      ...winBy(win),
      ...wfRuns("station.yml"),
      [`repos/o/r/actions/workflows/${SELF}/runs`]: [self],
    },
    { selfWorkflow: SELF, runNumber: 40 },
  );

test("cancelled, then a 503 late in the grace: the retry sleeps only to the last poll before the grace's end, then fails", async () => {
  const h = clockGate((c) => {
    if (c.now() === 25000) throw http(503);
    return { workflow_runs: [run(WIN, 2, "completed", "cancelled")] };
  });
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.ok(h.sleeps.every((ms) => ms <= CANCEL_POLL_S * 1000));
  assert.equal(h.now(), CANCEL_SUPERSEDE_GRACE_S * 1000 - FINAL_POLL_RESERVE_MS);
});

test("cancelled first seen 2s before the total limit: the grace ends at the limit", async () => {
  const h = clockGate((c) => {
    if (c.now() === (TOTAL_S - 15) * 1000) c.advance(13000);
    return { workflow_runs: [c.now() < (TOTAL_S - 2) * 1000 ? run(WIN, 2, "in_progress") : run(WIN, 2, "completed", "cancelled")] };
  });
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.equal(h.sleeps.at(-1), 2000 - FINAL_POLL_RESERVE_MS);
  assert.equal(h.now(), TOTAL_S * 1000 - FINAL_POLL_RESERVE_MS);
  assert.deepEqual(h.out, []);
});

test("cancelled, then a slow read past the grace says the rerun is green: fail, never proceed=true", async () => {
  const h = clockGate((c) => {
    if (c.now() === 0) return { workflow_runs: [run(WIN, 2, "completed", "cancelled")] };
    c.advance(40000);
    return { workflow_runs: [run(WIN, 2, "completed", "success", { run_attempt: 2 })] };
  });
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.deepEqual(h.out, []);
  assert.deepEqual(h.summaries, []);
});

test("a rerun clears the grace, then a slow read ends past the total limit saying green: fail, never proceed=true", async () => {
  const h = clockGate(
    (c) => {
      const t = c.now() / 1000;
      if (t === TOTAL_S - 30) return { workflow_runs: [run(WIN, 2, "completed", "cancelled")] };
      if (t < TOTAL_S - 10) return { workflow_runs: [run(WIN, 2, "in_progress", null, { run_attempt: t > TOTAL_S - 30 ? 2 : 1 })] };
      return { workflow_runs: [run(WIN, 2, "completed", "success", { run_attempt: 2 })] };
    },
    {
      self: (c) => {
        if (c.now() === (TOTAL_S - 10) * 1000) c.advance(13000);
        return { workflow_runs: [{ run_number: 40 }] };
      },
    },
  );
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  assert.equal(h.now(), (TOTAL_S + 3) * 1000);
  assert.deepEqual(h.out, []);
  assert.deepEqual(h.summaries, []);
});

test("cancelled, then slow reads use up the grace: no read past it, each bounded by what is left", async () => {
  const slow = (body) => (c) => {
    if (c.now() >= 5000) c.advance(19000);
    return body;
  };
  const h = clockGate(slow({ workflow_runs: [run(WIN, 2, "completed", "cancelled")] }), { ci: slow({ workflow_runs: [run(CI, 1, "completed", "success")] }) });
  assert.deepEqual(await h.run(), { code: 1, proceed: false });
  // (the compare, the first round's four reads at 0s, then two reads of the second round)
  assert.equal(h.calls.length, 1 + 4 + 2);
  const round = h.calls.length - 2;
  assert.deepEqual(h.calls.slice(round).map((c) => c.split("/")[5]), ["comma-pion-ci.yml", "comma-pion-windows.yml"]);
  assert.deepEqual(h.timeouts.slice(round), [20000, 6000]);
  assert.equal(h.now(), 43000);
  assert.deepEqual(h.out, []);
});

// The last poll before the grace's end is made: a newer push that registers late in the grace still supersedes.
const lastPoll = CANCEL_SUPERSEDE_GRACE_S * 1000 - FINAL_POLL_RESERVE_MS;
const newerAtLastPoll = (c) => ({ workflow_runs: c.now() >= lastPoll ? [{ run_number: 41 }, { run_number: 40 }] : [{ run_number: 40 }] });

test("cancelled through the grace, a newer push read at the last poll: proceed=false, exit 0", async () => {
  const h = clockGate({ workflow_runs: [run(WIN, 2, "completed", "cancelled")] }, { self: newerAtLastPoll });
  assert.deepEqual(await h.run(), { code: 0, proceed: false });
  assert.deepEqual(h.out, ["proceed=false"]);
  assert.equal(h.sleeps.at(-1), CANCEL_POLL_S * 1000 - FINAL_POLL_RESERVE_MS);
  assert.equal(h.now(), lastPoll);
  assert.equal(h.timeouts.at(-1), FINAL_POLL_RESERVE_MS);
});

test("cancelled, a 503 late in the grace, the retry at the last poll reads a newer push: proceed=false, exit 0", async () => {
  const h = clockGate(
    (c) => {
      if (c.now() === 25000) throw http(503);
      return { workflow_runs: [run(WIN, 2, "completed", "cancelled")] };
    },
    { self: newerAtLastPoll },
  );
  assert.deepEqual(await h.run(), { code: 0, proceed: false });
  assert.deepEqual(h.out, ["proceed=false"]);
  assert.equal(h.now(), lastPoll);
  assert.ok(h.logs.some((l) => /HTTP 503; retrying/.test(l)));
});
