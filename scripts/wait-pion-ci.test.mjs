// The Pion CI gate of comma-pion-desktop-staging.yml (.github/scripts/wait-pion-ci.mjs): which workflows a push
// waits for, the verdict on their runs, and the gate's handling of API failures and newer pushes. No network.
import assert from "node:assert/strict";
import { test } from "node:test";
import { decide, filesOf, gate, globRegExp, pushPaths, REGISTER_S, TOTAL_S, triggers } from "../.github/scripts/wait-pion-ci.mjs";

const CI = ".github/workflows/comma-pion-ci.yml";
const WIN = ".github/workflows/comma-pion-windows.yml";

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
const yamls = { [CI]: ciYaml, [WIN]: winYaml };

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
  return [CI, WIN].filter((p) => triggers(files, pushPaths(yamls[p])));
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
  assert.deepEqual(required(["systems/station/src/main.ts"]), []);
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

test("only systems/station changed and no run: pass at once", () => {
  assert.equal(decide({ runs: [], required: required(["systems/station/a.ts"]), elapsedS: 0 }).verdict, "pass");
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
// repeated; a clock that moves only by sleep.
function harness(routes, { selfWorkflow = "", runNumber = 0, before = "def" } = {}) {
  let t = 0;
  const calls = [];
  const out = [];
  const logs = [];
  const api = async (path) => {
    calls.push(path);
    const key = Object.keys(routes).find((k) => path.startsWith(k));
    if (!key) throw new Error(`unexpected ${path}`);
    const list = routes[key];
    const r = list.length > 1 ? list.shift() : list[0];
    if (r instanceof Error) throw r;
    return typeof r === "function" ? r() : r;
  };
  const opts = {
    api,
    sleep: async (ms) => {
      t += ms;
    },
    now: () => t,
    log: (s) => logs.push(s),
    output: (l) => out.push(l),
    readFile: (p) => yamls[p],
    repo: "o/r",
    sha: "abc",
    before,
    selfWorkflow,
    runNumber,
    backoffMs: 1,
  };
  return { run: () => gate(opts), calls, out, logs };
}
const http = (status) => Object.assign(new Error(`HTTP ${status}`), { status });
const wfRuns = (wf, ...runs) => ({ [`repos/o/r/actions/workflows/${wf}/runs`]: [{ workflow_runs: runs }] });

test("a compare that keeps failing fails the gate, never a pass on fewer files", async () => {
  const h = harness({
    "repos/o/r/compare/": [http(503)],
    "repos/o/r/commits/": [{ files: [{ filename: "systems/station/a.ts" }] }],
    ...wfRuns("comma-pion-ci.yml"),
    ...wfRuns("comma-pion-windows.yml"),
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
  });
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.ok(h.logs.some((l) => /Comma Pion CI: in_progress/.test(l)));
});

test("only station changed, a CI run of the commit goes red: fail", async () => {
  const h = harness({
    "repos/o/r/compare/": [{ files: [{ filename: "systems/station/a.ts" }] }],
    "repos/o/r/actions/workflows/comma-pion-ci.yml/runs": [{ workflow_runs: [run(CI, 1, "in_progress")] }, { workflow_runs: [run(CI, 1, "completed", "failure")] }],
    ...wfRuns("comma-pion-windows.yml"),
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
      ...wfRuns("comma-pion-desktop-staging.yml", { run_number: 40 }, { run_number: 39 }),
    },
    { selfWorkflow: "comma-pion-desktop-staging.yml", runNumber: 40 },
  );
  assert.deepEqual(await h.run(), { code: 0, proceed: true });
  assert.deepEqual(h.out, ["proceed=true"]);
});
