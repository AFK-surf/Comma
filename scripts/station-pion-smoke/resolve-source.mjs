import { execFileSync } from "node:child_process";
import { appendFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

export const ALLOWED_REPO = "AFK-surf/Cue";
export const REQUIRED_BRANCH = "main";
export const UPSTREAM_WORKFLOW_NAME = "Comma Pion Desktop Staging";
export const UPSTREAM_WORKFLOW_PATH = ".github/workflows/comma-pion-desktop-staging.yml";
export const PUBLISH_WINDOWS_JOB_NAME = "Publish Windows Staging inherit to R2";
export const PUBLISH_VELOPACK_STEP_NAME =
  "Publish the same build to the Velopack feed of comma/pion/staging-inherit/win-x64";
export const ARTIFACT_NAME = "comma-pion-staging-win-x64-inherit";
export const ALLOWED_SMOKE_MODES = new Set(["strict", "default", "pure"]);

const NUMERIC_ID_RE = /^[0-9]+$/;
const FULL_SHA_RE = /^[0-9a-fA-F]{40}$/;

const skippedOutputs = (smokeMode) => ({
  should_run: "false",
  has_artifact: "false",
  source_run_id: "",
  expected_commit: "",
  smoke_mode: smokeMode,
});

const failResult = (error, smokeMode = "default") => ({
  ok: false,
  exitCode: 1,
  error,
  summaryLines: [],
  outputs: skippedOutputs(smokeMode),
});

export function parseSlurpedArray(raw, field) {
  const parsed = JSON.parse(String(raw ?? ""));
  const pages = Array.isArray(parsed) ? parsed : [parsed];
  return pages.flatMap((page) => {
    if (!page || typeof page !== "object" || !Array.isArray(page[field])) {
      throw new Error(`paginated response missing array '${field}'`);
    }
    return page[field];
  });
}

export function evaluatePublishWindowsJob(jobs, { event = "" } = {}) {
  if (!Array.isArray(jobs)) return { state: "error", reason: "jobs list is not an array" };
  const matches = jobs.filter((j) => j?.name === PUBLISH_WINDOWS_JOB_NAME);
  if (matches.length > 1) {
    return { state: "error", reason: `found ${matches.length} '${PUBLISH_WINDOWS_JOB_NAME}' jobs (expected 1)` };
  }
  if (matches.length === 0) {
    const drifted = jobs.find(
      (j) =>
        Array.isArray(j?.steps) &&
        j.steps.some((s) => s?.name === PUBLISH_VELOPACK_STEP_NAME && s?.status === "completed" && s?.conclusion === "success"),
    );
    if (drifted) {
      return {
        state: "error",
        reason: `job '${PUBLISH_WINDOWS_JOB_NAME}' missing, but job '${drifted.name ?? ""}' (${drifted.id ?? ""}) ran '${PUBLISH_VELOPACK_STEP_NAME}' successfully (job rename drift)`,
      };
    }
    if (event === "push") {
      return { state: "error", reason: `main push run is missing required job '${PUBLISH_WINDOWS_JOB_NAME}'` };
    }
    return { state: "not_published", reason: `job '${PUBLISH_WINDOWS_JOB_NAME}' not found` };
  }
  const job = matches[0];
  if (job.status !== "completed" || job.conclusion !== "success") {
    return { state: "not_published", job, reason: `job '${PUBLISH_WINDOWS_JOB_NAME}' status='${job.status ?? ""}', conclusion='${job.conclusion ?? ""}'` };
  }
  const steps = Array.isArray(job.steps) ? job.steps : [];
  const stepMatches = steps.filter((s) => s?.name === PUBLISH_VELOPACK_STEP_NAME);
  if (stepMatches.length !== 1) {
    return { state: "error", job, reason: `found ${stepMatches.length} '${PUBLISH_VELOPACK_STEP_NAME}' steps (expected 1)` };
  }
  const step = stepMatches[0];
  if (step.status !== "completed" || step.conclusion !== "success") {
    return { state: "not_published", job, step, reason: `step '${PUBLISH_VELOPACK_STEP_NAME}' status='${step.status ?? ""}', conclusion='${step.conclusion ?? ""}'` };
  }
  return { state: "published", job, step, reason: "published" };
}

export function createGhApiClient({ repo = ALLOWED_REPO, execFileSyncImpl = execFileSync } = {}) {
  const opts = { encoding: "utf8", maxBuffer: 32 * 1024 * 1024 };
  const checkId = (runId) => {
    const id = String(runId ?? "");
    if (!NUMERIC_ID_RE.test(id)) throw new Error(`invalid numeric runId '${id}'`);
    return id;
  };
  return {
    fetchRun: (id) => JSON.parse(execFileSyncImpl("gh", ["api", `repos/${repo}/actions/runs/${checkId(id)}`], opts)),
    fetchJobs: (id) =>
      parseSlurpedArray(execFileSyncImpl("gh", ["api", "--paginate", "--slurp", `repos/${repo}/actions/runs/${checkId(id)}/jobs?filter=latest&per_page=100`], opts), "jobs"),
    fetchArtifacts: (id) =>
      parseSlurpedArray(execFileSyncImpl("gh", ["api", "--paginate", "--slurp", `repos/${repo}/actions/runs/${checkId(id)}/artifacts?per_page=100`], opts), "artifacts"),
  };
}

function resolveRunCandidate({ isAuto, run, smokeMode, fetchRun, fetchJobs, fetchArtifacts }) {
  let target = run ?? {};
  if (isAuto && !String(target.name ?? "")) {
    const rawId = String(target.id ?? "");
    if (
      String(target.path ?? "") === UPSTREAM_WORKFLOW_PATH &&
      String(target.repository?.full_name ?? "") === ALLOWED_REPO &&
      String(target.head_repository?.full_name ?? "") === ALLOWED_REPO &&
      String(target.head_branch ?? "") === REQUIRED_BRANCH &&
      String(target.status ?? "") === "completed"
    ) {
      if (!NUMERIC_ID_RE.test(rawId)) return failResult(`run id must be numeric (got '${rawId}')`, smokeMode);
      const webhookSha = String(target.head_sha ?? "");
      target = fetchRun(rawId) ?? {};
      if (String(target.id ?? "") !== rawId) return failResult(`fetched run id '${target.id ?? ""}' does not match webhook id '${rawId}'`, smokeMode);
      if (webhookSha && String(target.head_sha ?? "") !== webhookSha) {
        return failResult(`fetched run head_sha '${target.head_sha ?? ""}' does not match webhook head_sha '${webhookSha}'`, smokeMode);
      }
    }
  }

  const runId = String(target.id ?? "");
  const name = String(target.name ?? "");
  const path = String(target.path ?? "");
  const status = String(target.status ?? "");
  const conclusion = String(target.conclusion ?? "");
  const event = String(target.event ?? "");
  const branch = String(target.head_branch ?? "");
  const sha = String(target.head_sha ?? "");
  const repo = String(target.repository?.full_name ?? "");
  const headRepo = String(target.head_repository?.full_name ?? "");

  const skipOrFail = (summaryLine, error) =>
    isAuto
      ? { ok: true, exitCode: 0, error: "", summaryLines: ["### Windows Installed Pion Smoke — Skipped", summaryLine], outputs: skippedOutputs(smokeMode) }
      : failResult(error, smokeMode);

  if (
    name !== UPSTREAM_WORKFLOW_NAME ||
    path !== UPSTREAM_WORKFLOW_PATH ||
    repo !== ALLOWED_REPO ||
    headRepo !== ALLOWED_REPO ||
    branch !== REQUIRED_BRANCH ||
    status !== "completed"
  ) {
    return skipOrFail(
      `- Upstream run \`${runId}\` ignored (name=\`${name}\`, path=\`${path}\`, repo=\`${repo}\`, head_repo=\`${headRepo}\`, branch=\`${branch}\`, status=\`${status}\`, conclusion=\`${conclusion}\`).`,
      `source_run_id=${runId} rejected (name='${name}', path='${path}', repo='${repo}', head_repo='${headRepo}', branch='${branch}', status='${status}', conclusion='${conclusion}')`,
    );
  }
  if (!NUMERIC_ID_RE.test(runId)) return failResult(`run id must be numeric (got '${runId}')`, smokeMode);
  if (!FULL_SHA_RE.test(sha)) return failResult(`run ${runId} returned invalid head_sha '${sha}'`, smokeMode);

  const publish = evaluatePublishWindowsJob(fetchJobs(runId), { event });
  if (publish.state === "error") return failResult(`run ${runId} publish check failed: ${publish.reason}`, smokeMode);
  if (publish.state !== "published") {
    return skipOrFail(
      `- Upstream \`${UPSTREAM_WORKFLOW_NAME}\` run \`${runId}\` (\`event=${event}\`, \`conclusion=${conclusion}\`) did not publish Windows Staging inherit (${publish.reason}); skipping smoke.`,
      `source_run_id=${runId} rejected: ${publish.reason} (overall conclusion='${conclusion}')`,
    );
  }

  const artifacts = fetchArtifacts(runId).filter((a) => a?.name === ARTIFACT_NAME && a?.expired === false);
  if (artifacts.length < 1) {
    return failResult(`run ${runId} published Windows Staging inherit (job ${publish.job.id}) but has no non-expired ${ARTIFACT_NAME} artifact`, smokeMode);
  }

  return {
    ok: true,
    exitCode: 0,
    error: "",
    summaryLines: [
      "### Windows Installed Pion Smoke — Source Resolved",
      `- Source \`${UPSTREAM_WORKFLOW_NAME}\` run \`${runId}\` (\`event=${event}\`, \`conclusion=${conclusion}\`): \`${PUBLISH_WINDOWS_JOB_NAME}\` (\`${publish.job.id}\`) and Velopack publish step = \`success\`, artifact \`${ARTIFACT_NAME}\` (\`${artifacts[0].id}\`).`,
      `- Expected commit: \`${sha}\`, mode: \`${smokeMode}\`.`,
    ],
    outputs: { should_run: "true", has_artifact: "true", source_run_id: runId, expected_commit: sha, smoke_mode: smokeMode },
  };
}

export function decideResolveSource({
  eventName,
  githubRepository = ALLOWED_REPO,
  workflowRun = null,
  inputSourceRunId = "",
  inputMode = "strict",
  fetchRun,
  fetchJobs,
  fetchArtifacts,
}) {
  if (githubRepository !== ALLOWED_REPO) return failResult(`unsupported repository '${githubRepository}'; expected '${ALLOWED_REPO}'`);
  if (eventName === "workflow_run") {
    return resolveRunCandidate({ isAuto: true, run: workflowRun, smokeMode: "default", fetchRun, fetchJobs, fetchArtifacts });
  }
  if (eventName !== "workflow_dispatch") return failResult(`unsupported event_name '${eventName}'`);

  const mode = inputMode || "strict";
  if (!ALLOWED_SMOKE_MODES.has(mode)) return failResult(`invalid smoke mode '${mode}'`, "strict");
  if (!inputSourceRunId) {
    return {
      ok: true,
      exitCode: 0,
      error: "",
      summaryLines: ["### Windows Installed Pion Smoke — Feed Fallback", `- Manual dispatch without \`source_run_id\`; using configured feed URL (mode=\`${mode}\`).`],
      outputs: { should_run: "true", has_artifact: "false", source_run_id: "", expected_commit: "", smoke_mode: mode },
    };
  }
  if (!NUMERIC_ID_RE.test(inputSourceRunId)) return failResult(`source_run_id must be a numeric workflow run ID (got '${inputSourceRunId}')`, mode);
  return resolveRunCandidate({ isAuto: false, run: fetchRun(inputSourceRunId), smokeMode: mode, fetchRun, fetchJobs, fetchArtifacts });
}

export function formatGithubOutputs(outputs) {
  return `${Object.entries(outputs).map(([k, v]) => {
    const s = String(v ?? "");
    if (/[\r\n]/.test(k) || /[\r\n]/.test(s)) throw new Error(`unsafe multiline output '${k}'`);
    return `${k}=${s}`;
  }).join("\n")}\n`;
}

export function runCli(env = process.env, deps = {}) {
  const repo = env.GITHUB_REPOSITORY ?? "";
  const client = deps.client ?? createGhApiClient({ repo, execFileSyncImpl: deps.execFileSyncImpl });
  const writeStderr = deps.writeStderr ?? ((msg) => process.stderr.write(msg));
  const workflowRun =
    env.EVENT_NAME === "workflow_run"
      ? {
          id: env.WR_RUN_ID || "", name: env.WR_NAME || "", path: env.WR_PATH || "", status: env.WR_STATUS || "",
          conclusion: env.WR_CONCLUSION || "", event: env.WR_EVENT || "", head_branch: env.WR_BRANCH || "",
          head_sha: env.WR_HEAD_SHA || "", repository: { full_name: env.WR_REPO || "" },
          head_repository: { full_name: env.WR_HEAD_REPO || "" },
        }
      : null;

  let decision;
  try {
    decision = decideResolveSource({
      eventName: env.EVENT_NAME || "", githubRepository: repo, workflowRun,
      inputSourceRunId: env.INPUT_SOURCE_RUN_ID || "", inputMode: env.INPUT_MODE || "strict", ...client,
    });
  } catch (err) {
    writeStderr(`::error::resolve-source failed: ${err instanceof Error ? err.message : err}\n`);
    return 1;
  }

  if (decision.summaryLines.length > 0 && env.GITHUB_STEP_SUMMARY) {
    appendFileSync(env.GITHUB_STEP_SUMMARY, `${decision.summaryLines.join("\n")}\n`, "utf8");
  }
  if (!decision.ok) {
    writeStderr(`::error::${decision.error}\n`);
    return decision.exitCode || 1;
  }
  if (env.GITHUB_OUTPUT) appendFileSync(env.GITHUB_OUTPUT, formatGithubOutputs(decision.outputs), "utf8");
  return 0;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.exitCode = runCli(process.env);
}
