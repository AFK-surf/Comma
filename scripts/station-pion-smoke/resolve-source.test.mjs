import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import {
  ALLOWED_REPO,
  ARTIFACT_NAME,
  createGhApiClient,
  decideResolveSource,
  formatGithubOutputs,
  PUBLISH_VELOPACK_STEP_NAME,
  PUBLISH_WINDOWS_JOB_NAME,
  runCli,
  UPSTREAM_WORKFLOW_NAME,
  UPSTREAM_WORKFLOW_PATH,
} from "./resolve-source.mjs";

const publishedJob = (id, stepConclusion = "success") => ({
  id,
  name: PUBLISH_WINDOWS_JOB_NAME,
  status: "completed",
  conclusion: "success",
  steps: [
    { name: "Verify artifact checksums, sign the build and publish it to the signed feed of comma/pion/staging-inherit/win-x64", status: "completed", conclusion: "success" },
    { name: PUBLISH_VELOPACK_STEP_NAME, status: "completed", conclusion: stepConclusion },
  ],
});

const baseRun = (overrides) => ({
  name: UPSTREAM_WORKFLOW_NAME,
  path: UPSTREAM_WORKFLOW_PATH,
  event: "push",
  status: "completed",
  head_branch: "main",
  repository: { full_name: ALLOWED_REPO },
  head_repository: { full_name: ALLOWED_REPO },
  ...overrides,
});

// Real GitHub API metadata snapshot for .1317 using hardcoded literal job/step names (independent of implementation constants).
const RUN_1317 = {
  run: baseRun({ id: 52985231499, conclusion: "cancelled", head_sha: "5a66ca192981df3bf1f7e6b53e4f74b78a01ddbe" }),
  jobs: [
    { id: 164053978387, name: "Windows x86_64", status: "completed", conclusion: "success", steps: [] },
    {
      id: 164055303581,
      name: "Publish Windows Staging inherit to R2",
      status: "completed",
      conclusion: "success",
      steps: [
        { name: "Publish the same build to the Velopack feed of comma/pion/staging-inherit/win-x64", status: "completed", conclusion: "success" },
      ],
    },
  ],
  artifacts: [{ id: 18338043828, name: "comma-pion-staging-win-x64-inherit", expired: false }],
};

const RUN_1323 = {
  run: baseRun({ id: 53006425390, conclusion: "failure", head_sha: "ab95202d9985723f27ba8e25c6756591b114dda6" }),
  jobs: [
    { id: 164125155596, name: "Windows x86_64", status: "completed", conclusion: "success", steps: [] },
    { id: 164126750617, name: PUBLISH_WINDOWS_JOB_NAME, status: "completed", conclusion: "skipped", steps: [] },
  ],
  artifacts: [{ id: 18345919517, name: ARTIFACT_NAME, expired: false }],
};

const RUN_1332 = {
  run: baseRun({ id: 53048510862, conclusion: "success", head_sha: "df3d7d66bc14af31be07ca77cfe12a3be17fd2c0" }),
  jobs: [
    { id: 164264907109, name: "Windows x86_64", status: "completed", conclusion: "success", steps: [] },
    publishedJob(164266285127, "success"),
  ],
  artifacts: [{ id: 18362609824, name: ARTIFACT_NAME, expired: false }],
};

// Real manual Staging run (own build, no inherit artifact) that triggered smoke run 53069476569.
const RUN_53068700692 = {
  run: baseRun({
    id: 53068700692,
    event: "workflow_dispatch",
    conclusion: "success",
    head_sha: "df3d7d66bc14af31be07ca77cfe12a3be17fd2c0",
  }),
  jobs: [
    { id: 164332628085, name: "Publish to R2 comma/pion/staging", status: "completed", conclusion: "success", steps: [] },
    { id: 164332630296, name: PUBLISH_WINDOWS_JOB_NAME, status: "completed", conclusion: "skipped", steps: [] },
  ],
  artifacts: [{ id: 18373112360, name: "comma-pion-staging-win-x64", expired: false }],
};

const fetchers = (fx) => ({
  fetchRun: (id) => (assert.equal(String(id), String(fx.run.id)), fx.run),
  fetchJobs: (id) => (assert.equal(String(id), String(fx.run.id)), fx.jobs),
  fetchArtifacts: (id) => (assert.equal(String(id), String(fx.run.id)), fx.artifacts),
});

const decideBoth = (fx, inputMode = "strict") => ({
  wr: decideResolveSource({ eventName: "workflow_run", workflowRun: fx.run, ...fetchers(fx) }),
  manual: decideResolveSource({
    eventName: "workflow_dispatch",
    inputSourceRunId: String(fx.run.id),
    inputMode,
    ...fetchers(fx),
  }),
});

test("real runs Case 1 (.1317 52985231499) & Case 3 (.1332 53048510862): published Windows job + Velopack step + artifact -> should_run=true", () => {
  for (const fx of [RUN_1317, RUN_1332]) {
    const { wr, manual } = decideBoth(fx, "pure");
    assert.equal(wr.exitCode, 0);
    assert.deepEqual(wr.outputs, {
      should_run: "true",
      has_artifact: "true",
      source_run_id: String(fx.run.id),
      expected_commit: fx.run.head_sha,
      smoke_mode: "default",
    });
    assert.equal(manual.exitCode, 0);
    assert.equal(manual.outputs.should_run, "true");
    assert.equal(manual.outputs.smoke_mode, "pure");
  }
});

test("real runs Case 2 (.1323 53006425390) & Case 4 (53068700692): publish job skipped -> skips workflow_run, rejects manual source_run_id", () => {
  for (const fx of [RUN_1323, RUN_53068700692]) {
    const { wr, manual } = decideBoth(fx);
    assert.equal(wr.exitCode, 0);
    assert.equal(wr.outputs.should_run, "false");
    assert.equal(manual.exitCode, 1);
    assert.equal(manual.outputs.should_run, "false");
  }
});

test("Velopack publish step skipped (signed-feed result=newer) -> skips workflow_run with reason, rejects manual source_run_id", () => {
  const newerFx = { ...RUN_1317, jobs: [publishedJob(164055303581, "skipped")] };
  const { wr, manual } = decideBoth(newerFx);
  assert.equal(wr.exitCode, 0);
  assert.equal(wr.outputs.should_run, "false");
  assert.match(wr.summaryLines.join("\n"), /conclusion='skipped'/);
  assert.equal(manual.exitCode, 1);
  assert.match(manual.error, /conclusion='skipped'/);
});

test("workflow_run with empty WR_NAME falls back to fetchRun(runId) and preserves all gates (success + mismatch/failure)", () => {
  let fetched = 0;
  const ok = decideResolveSource({
    eventName: "workflow_run",
    workflowRun: { ...RUN_1317.run, name: "" },
    fetchRun: (id) => {
      fetched += 1;
      assert.equal(String(id), "52985231499");
      return RUN_1317.run;
    },
    fetchJobs: () => RUN_1317.jobs,
    fetchArtifacts: () => RUN_1317.artifacts,
  });
  assert.equal(fetched, 1);
  assert.equal(ok.exitCode, 0);
  assert.equal(ok.outputs.should_run, "true");

  const wrongName = decideResolveSource({
    eventName: "workflow_run",
    workflowRun: { ...RUN_1317.run, name: "" },
    fetchRun: () => ({ ...RUN_1317.run, name: "Other Workflow" }),
    fetchJobs: () => {
      throw new Error("should not fetch jobs");
    },
    fetchArtifacts: () => {
      throw new Error("should not fetch artifacts");
    },
  });
  assert.equal(wrongName.exitCode, 0);
  assert.equal(wrongName.outputs.should_run, "false");

  const badSha = decideResolveSource({
    eventName: "workflow_run",
    workflowRun: { ...RUN_1317.run, name: "" },
    fetchRun: () => ({ ...RUN_1317.run, head_sha: "0".repeat(40) }),
    fetchJobs: () => RUN_1317.jobs,
    fetchArtifacts: () => RUN_1317.artifacts,
  });
  assert.equal(badSha.exitCode, 1);
  assert.equal(
    runCli(
      {
        GITHUB_REPOSITORY: ALLOWED_REPO,
        EVENT_NAME: "workflow_run",
        WR_RUN_ID: "52985231499",
        WR_NAME: "",
        WR_PATH: UPSTREAM_WORKFLOW_PATH,
        WR_STATUS: "completed",
        WR_BRANCH: "main",
        WR_HEAD_SHA: RUN_1317.run.head_sha,
        WR_REPO: ALLOWED_REPO,
        WR_HEAD_REPO: ALLOWED_REPO,
      },
      {
        client: {
          fetchRun: () => {
            throw new Error("gh api 500");
          },
          fetchJobs: () => [],
          fetchArtifacts: () => [],
        },
        writeStderr: () => {},
      },
    ),
    1,
  );
});

test("hard anomalies fail closed (exit 1) on both paths: renamed publish job drift, main push missing publish job, duplicate jobs, missing Velopack step, expired/missing artifact, bad SHA/ID", () => {
  const renamedDrift = {
    ...RUN_1317,
    jobs: [
      {
        id: 164055303581,
        name: "Publish Windows Staging R2 (renamed)",
        status: "completed",
        conclusion: "success",
        steps: [
          { name: "Publish the same build to the Velopack feed of comma/pion/staging-inherit/win-x64", status: "completed", conclusion: "success" },
        ],
      },
    ],
  };
  const pushMissingJob = {
    ...RUN_1317,
    jobs: [{ id: 164053978387, name: "Windows x86_64", status: "completed", conclusion: "success", steps: [] }],
  };
  const failBoth = [
    renamedDrift,
    pushMissingJob,
    { ...RUN_1317, jobs: [publishedJob(1), publishedJob(2)] },
    { ...RUN_1317, jobs: [{ id: 1, name: PUBLISH_WINDOWS_JOB_NAME, status: "completed", conclusion: "success", steps: [] }] },
    { ...RUN_1317, artifacts: [{ id: 18338043828, name: ARTIFACT_NAME, expired: true }] },
    { ...RUN_1317, artifacts: [] },
    { ...RUN_1317, run: { ...RUN_1317.run, head_sha: "not-a-sha" } },
  ];
  for (const fx of failBoth) {
    const { wr, manual } = decideBoth(fx);
    assert.equal(wr.exitCode, 1);
    assert.equal(manual.exitCode, 1);
  }
  assert.equal(
    decideResolveSource({ eventName: "workflow_dispatch", inputSourceRunId: "123/../x", ...fetchers(RUN_1317) }).exitCode,
    1,
  );
  const client = createGhApiClient({
    execFileSyncImpl: () => {
      throw new Error("must not call gh");
    },
  });
  assert.throws(() => client.fetchJobs("123/../x"), /invalid numeric runId/);
});

test("security gates: non-main branch, foreign repo/head_repo, wrong workflow name/path, non-completed status, failed/cancelled publish job, non-push missing job", () => {
  const skippedAutoRejectedManual = [
    { ...RUN_1317, run: { ...RUN_1317.run, head_branch: "feat/x" } },
    { ...RUN_1317, run: { ...RUN_1317.run, repository: { full_name: "attacker/Cue" } } },
    { ...RUN_1317, run: { ...RUN_1317.run, head_repository: { full_name: "attacker/Cue" } } },
    { ...RUN_1317, run: { ...RUN_1317.run, head_repository: null } },
    { ...RUN_1317, run: { ...RUN_1317.run, name: "Other Workflow" } },
    { ...RUN_1317, run: { ...RUN_1317.run, path: ".github/workflows/evil.yml" } },
    { ...RUN_1317, run: { ...RUN_1317.run, status: "in_progress" } },
    { ...RUN_1317, jobs: [{ id: 1, name: PUBLISH_WINDOWS_JOB_NAME, status: "completed", conclusion: "failure", steps: [] }] },
    { ...RUN_1317, jobs: [{ id: 1, name: PUBLISH_WINDOWS_JOB_NAME, status: "completed", conclusion: "cancelled", steps: [] }] },
    { ...RUN_53068700692, jobs: [{ id: 1, name: "Windows x86_64", status: "completed", conclusion: "success", steps: [] }] },
  ];
  for (const fx of skippedAutoRejectedManual) {
    const { wr, manual } = decideBoth(fx);
    assert.equal(wr.exitCode, 0);
    assert.equal(wr.outputs.should_run, "false");
    assert.equal(manual.exitCode, 1);
  }
});

test("multi-page --paginate --slurp jobs and artifacts flatten cleanly", () => {
  const calls = [];
  const client = createGhApiClient({
    execFileSyncImpl: (cmd, args) => {
      calls.push([cmd, ...args]);
      const url = args[args.length - 1];
      if (url.includes("/jobs")) {
        return JSON.stringify([
          { jobs: [{ id: 1, name: "Windows x86_64", status: "completed", conclusion: "success", steps: [] }] },
          { jobs: [publishedJob(164055303581, "success")] },
        ]);
      }
      if (url.includes("/artifacts")) {
        return JSON.stringify([
          { artifacts: [{ id: 1, name: "other", expired: false }] },
          { artifacts: [{ id: 18338043828, name: ARTIFACT_NAME, expired: false }] },
        ]);
      }
      return JSON.stringify(RUN_1317.run);
    },
  });
  const res = decideResolveSource({
    eventName: "workflow_dispatch",
    inputSourceRunId: "52985231499",
    ...client,
  });
  assert.equal(res.exitCode, 0);
  assert.equal(res.outputs.should_run, "true");
  assert.ok(calls.some((c) => c.includes("--paginate") && c.includes("--slurp") && c.at(-1).includes("/jobs")));
  assert.ok(calls.some((c) => c.includes("--paginate") && c.includes("--slurp") && c.at(-1).includes("/artifacts")));
});

test("CLI writes GITHUB_OUTPUT / GITHUB_STEP_SUMMARY, falls back to feed when source_run_id empty, and rejects missing repo or multiline values", () => {
  assert.throws(() => formatGithubOutputs({ expected_commit: "abc\nevil=1" }), /unsafe multiline/);
  assert.equal(runCli({ GITHUB_REPOSITORY: "", EVENT_NAME: "workflow_dispatch" }, { client: fetchers(RUN_1317), writeStderr: () => {} }), 1);

  const dir = mkdtempSync(join(tmpdir(), "resolve-source-cli-"));
  try {
    const out = join(dir, "out");
    const sum = join(dir, "sum");
    const rc = runCli(
      {
        GITHUB_REPOSITORY: ALLOWED_REPO,
        EVENT_NAME: "workflow_run",
        WR_RUN_ID: String(RUN_1317.run.id),
        WR_NAME: RUN_1317.run.name,
        WR_PATH: RUN_1317.run.path,
        WR_STATUS: RUN_1317.run.status,
        WR_CONCLUSION: RUN_1317.run.conclusion,
        WR_EVENT: RUN_1317.run.event,
        WR_BRANCH: RUN_1317.run.head_branch,
        WR_HEAD_SHA: RUN_1317.run.head_sha,
        WR_REPO: RUN_1317.run.repository.full_name,
        WR_HEAD_REPO: RUN_1317.run.head_repository.full_name,
        GITHUB_OUTPUT: out,
        GITHUB_STEP_SUMMARY: sum,
      },
      { client: fetchers(RUN_1317), writeStderr: () => {} },
    );
    assert.equal(rc, 0);
    assert.match(readFileSync(out, "utf8"), /^should_run=true$/m);
    assert.match(readFileSync(sum, "utf8"), /Velopack publish step = `success`/);

    const out2 = join(dir, "out2");
    const rc2 = runCli(
      { GITHUB_REPOSITORY: ALLOWED_REPO, EVENT_NAME: "workflow_dispatch", INPUT_SOURCE_RUN_ID: "", INPUT_MODE: "strict", GITHUB_OUTPUT: out2 },
      { client: fetchers(RUN_1317), writeStderr: () => {} },
    );
    assert.equal(rc2, 0);
    assert.match(readFileSync(out2, "utf8"), /^has_artifact=false$/m);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
