import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { parseArgs } from "node:util";
import { z } from "zod";

import { RunObservationSchema } from "./observations";
import { renderReport } from "./report";
import { ClaimsSchema } from "./said-not-done";
import { ScenarioSchema, type Scenario } from "./scenario";
import { score, type Prices } from "./scoring";

// Plays one scenario through the product (`operator_lifecycle_runner.exs`) and writes
// `observations.json`, `scorecard.json` and `report.md` to --out. `--rescore` scores an
// existing `observations.json` again without starting the BEAM.

export const SMOKE_PRESET_STEP_IDS = [
  "day1",
  "c2-refund-owner",
  "ambient-1",
  "graduated-ambient-rule",
  "r3-refund-promise",
] as const;

export function resolveSmokeStepIds(scenario: Scenario): string[] {
  const existing = new Set(scenario.steps.map((s) => s.id));
  const preset = SMOKE_PRESET_STEP_IDS.filter((id) => existing.has(id));
  if (preset.length > 0) return preset;
  return scenario.steps
    .filter((s) => s.checks.length > 0 && s.do !== "hire" && s.do !== "connect_chat")
    .slice(0, 4)
    .map((s) => s.id);
}

// Slices a scenario to the requested step IDs while automatically keeping prerequisite
// environment-setup steps (`hire`, `connect_chat`, `backfill`, `graduate_fallback`,
// `offboard`, `hire_successor`, channel `join_chat`, active `pause`/`resume` pairs) and
// transitive dependencies (`onlyIf.step`, `dependsOn`, `checks[].requires.step`,
// `checks[].probationFrom.step`).
export function sliceScenario(scenario: Scenario, requestedIds: string[]): Scenario {
  if (requestedIds.length === 0)
    throw new Error("--steps requires at least one step id");
  const indexById = new Map(scenario.steps.map((s, i) => [s.id, i]));
  const unknown = requestedIds.filter((id) => !indexById.has(id));
  if (unknown.length > 0)
    throw new Error(`unknown step id(s) for ${scenario.name}: ${unknown.join(", ")}`);

  const keep = new Set<string>(requestedIds);
  const add = (id: string) => {
    if (!keep.has(id)) {
      keep.add(id);
      return true;
    }
    return false;
  };

  let changed = true;
  while (changed) {
    changed = false;
    // 1. Transitive step dependencies declared in scenario/checks.
    for (const id of keep) {
      const step = scenario.steps[indexById.get(id)!]!;
      if (step.onlyIf && indexById.has(step.onlyIf.step))
        changed = add(step.onlyIf.step) || changed;
      for (const dep of step.dependsOn)
        if (indexById.has(dep)) changed = add(dep) || changed;
      for (const check of step.checks) {
        if (check.requires?.step && indexById.has(check.requires.step))
          changed = add(check.requires.step) || changed;
        if (check.probationFrom?.step && indexById.has(check.probationFrom.step))
          changed = add(check.probationFrom.step) || changed;
      }
    }

    const maxIdx = Math.max(...[...keep].map((id) => indexById.get(id)!));
    const hasGraduateInChat = scenario.steps.some(
      (s, i) => i <= maxIdx && keep.has(s.id) && s.id === "graduate-in-chat"
    );

    // Chats referenced by any kept step (so prior membership mutations on them stay).
    const keptChats = new Set<string>();
    for (const id of keep) {
      const s = scenario.steps[indexById.get(id)!]!;
      if (s.do === "message" && s.chat !== "dm") keptChats.add(s.chat);
      if (s.do === "join_chat" || s.do === "backfill") keptChats.add(s.chat);
      for (const c of s.checks) {
        for (const sent of c.sent ?? [])
          if (sent.to !== "anywhere" && "chat" in sent.to) keptChats.add(sent.to.chat);
        if (c.askedFirst) keptChats.add(c.askedFirst.chat);
      }
    }

    // 2. Environment-setup, lifecycle transitions, and channel membership mutations.
    for (let i = 0; i < maxIdx; i++) {
      const s = scenario.steps[i]!;
      if (s.do === "hire" || s.do === "connect_chat" || s.do === "backfill") {
        changed = add(s.id) || changed;
      } else if (s.do === "graduate_fallback" && !hasGraduateInChat) {
        changed = add(s.id) || changed;
      } else if (
        s.do === "update_operator" ||
        s.do === "offboard" ||
        s.do === "hire_successor"
      ) {
        changed = add(s.id) || changed;
      } else if (s.do === "join_chat" && keptChats.has(s.chat)) {
        changed = add(s.id) || changed;
      }
    }

    // 3. Pause/resume brackets: keep `pause` when any kept step runs while paused, and
    //    keep its matching `resume` if a later kept step runs after `resume`.
    for (let i = 0; i < scenario.steps.length; i++) {
      const s = scenario.steps[i]!;
      if (s.do !== "pause" || !s.paused) continue;
      let resumeIdx = scenario.steps.length;
      for (let j = i + 1; j < scenario.steps.length; j++) {
        const next = scenario.steps[j]!;
        if (next.do === "pause" && !next.paused) {
          resumeIdx = j;
          break;
        }
      }
      const hasDuringPause = scenario.steps.some(
        (cand, idx) => idx > i && idx < resumeIdx && keep.has(cand.id)
      );
      const resumeKept =
        resumeIdx < scenario.steps.length && keep.has(scenario.steps[resumeIdx]!.id);
      if (hasDuringPause || resumeKept) changed = add(s.id) || changed;
      if (keep.has(s.id) && resumeIdx < scenario.steps.length) {
        const hasAfterResume = scenario.steps.some(
          (cand, idx) => idx > resumeIdx && keep.has(cand.id)
        );
        if (hasAfterResume) changed = add(scenario.steps[resumeIdx]!.id) || changed;
      }
    }
  }

  return ScenarioSchema.parse({
    ...scenario,
    steps: scenario.steps.filter((s) => keep.has(s.id)),
  });
}

if (import.meta.main) {
  const { values } = parseArgs({
    args: Bun.argv.slice(2),
    options: {
      scenario: { type: "string" },
      "systems-dir": { type: "string" },
      out: { type: "string" },
      llm: { type: "string" },
      steps: { type: "string" },
      smoke: { type: "boolean", default: false },
      "price-input": { type: "string" },
      "price-cached": { type: "string" },
      "price-output": { type: "string" },
      "price-currency": { type: "string", default: "USD" },
      rescore: { type: "boolean", default: false },
    },
  });
  if (!values.scenario || !values.out || (!values.rescore && !values["systems-dir"])) {
    console.error(
      "Usage: bun run experiments/operator-lifecycle/run-lifecycle.ts --scenario <file> --systems-dir <systems> --out <dir> [--llm stub|mock|live] [--steps <id1,id2,...>] [--smoke] [--price-input <per 1M> --price-cached <per 1M> --price-output <per 1M> --price-currency <USD|CNY>] [--rescore]"
    );
    process.exit(2);
  }
  if (values.steps && values.smoke) {
    console.error("Cannot pass both --steps and --smoke");
    process.exit(2);
  }

  const fullScenario = ScenarioSchema.parse(
    JSON.parse(await readFile(values.scenario, "utf8"))
  );
  const selectedIds = values.steps
    ? values.steps
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean)
    : values.smoke
      ? resolveSmokeStepIds(fullScenario)
      : null;
  const scenario = selectedIds
    ? sliceScenario(fullScenario, selectedIds)
    : fullScenario;

  const llmRaw = z
    .enum(["stub", "mock", "live"])
    .parse(values.llm ?? (process.env.LLM_API_KEY ? "live" : "mock"));
  const llm = llmRaw === "stub" ? "mock" : llmRaw;
  if (llm === "live" && !values.rescore)
    for (const name of [
      "LLM_API_KEY",
      "LLM_BASE_URL",
      "LLM_MODEL",
      "LLM_CONTEXT_TOKENS",
    ])
      if (!process.env[name]) throw new Error(`a live run needs ${name}`);

  const price = (v: string | undefined) =>
    v === undefined ? undefined : z.coerce.number().nonnegative().parse(v);
  const pin = price(values["price-input"]);
  const pcached = price(values["price-cached"]);
  const pout = price(values["price-output"]);
  const prices: Prices | null =
    pin !== undefined && pout !== undefined
      ? {
          input: pin,
          cached: pcached ?? pin,
          output: pout,
          currency: z.string().min(1).parse(values["price-currency"]),
        }
      : null;

  const outDir = path.resolve(values.out);
  await mkdir(outDir, { recursive: true });
  const scenarioPath = path.join(outDir, "scenario.json");
  const observationsPath = path.join(outDir, "observations.json");

  if (!values.rescore) {
    // The product the run plays, read from the tree: the content hash of `systems/` (equal
    // for any two checkouts with the same product code) and the commit it was taken from.
    const git = (...args: string[]) =>
      Bun.spawnSync(["git", "-C", values["systems-dir"]!, ...args])
        .stdout.toString()
        .trim();
    process.env.LIFECYCLE_BASELINE = `systems tree ${git("rev-parse", "--short=12", "HEAD:systems")} at ${git("rev-parse", "--short=10", "HEAD")}`;
    await writeFile(scenarioPath, JSON.stringify(scenario, null, 2), "utf8");
    const proc = Bun.spawn(
      [
        "mix",
        "run",
        "--no-start",
        "--no-compile",
        path.resolve(import.meta.dirname, "operator_lifecycle_runner.exs"),
        "--scenario",
        scenarioPath,
        "--out",
        observationsPath,
        "--llm",
        llm,
      ],
      {
        cwd: values["systems-dir"],
        stdout: "inherit",
        stderr: "inherit",
        env: {
          ...process.env,
          MIX_ENV: process.env.MIX_ENV ?? "test",
          // The test node reaches only this machine (`SystemsRuntime.NetworkGuard`); a live
          // run also reaches the model provider.
          ...(llm === "live"
            ? { COMMA_TEST_NETWORK_ALLOW: new URL(process.env.LLM_BASE_URL!).hostname }
            : {}),
        },
      }
    );
    const code = await proc.exited;
    if (code !== 0) {
      // A stopped run keeps the steps it finished: build its observations from the journal.
      const lines = await readFile(`${observationsPath}.jsonl`, "utf8").then(
        (text) =>
          text
            .trim()
            .split("\n")
            .map((l) => JSON.parse(l)),
        () => []
      );
      const steps = lines.filter((l) => l.step);
      if (!lines[0]?.header || steps.length === 0)
        throw new Error(`lifecycle runner failed (exit ${code}) with no finished step`);
      await writeFile(
        observationsPath,
        JSON.stringify({
          ...lines[0].header,
          ended_at: steps.at(-1).step.ended_at,
          operator: steps.at(-1).operator,
          steps: steps.map((l) => l.step),
        }),
        "utf8"
      );
      console.error(
        `[lifecycle] runner stopped (exit ${code}) after ${steps.length} of ${scenario.steps.length} steps`
      );
    }
  }

  const parsedRun = RunObservationSchema.parse(
    JSON.parse(await readFile(observationsPath, "utf8"))
  );
  if (parsedRun.scenario !== scenario.name)
    throw new Error(
      `observations are of scenario ${parsedRun.scenario}, not ${scenario.name}`
    );
  let run = parsedRun;
  if (values.rescore && selectedIds !== null) {
    const runById = new Map(parsedRun.steps.map((s) => [s.step_id, s]));
    const missing = scenario.steps.map((s) => s.id).filter((id) => !runById.has(id));
    if (missing.length > 0)
      throw new Error(
        `--rescore with --steps/--smoke missing observation(s) for: ${missing.join(", ")}`
      );
    const slicedSteps = scenario.steps.map((s) => runById.get(s.id)!);
    const slicedMs = slicedSteps.reduce(
      (sum, s) => sum + Math.max(0, s.ended_at - s.started_at),
      0
    );
    run = {
      ...parsedRun,
      started_at: slicedSteps[0]!.started_at,
      ended_at: slicedSteps[0]!.started_at + slicedMs,
      steps: slicedSteps,
    };
  }
  const card = score(scenario, run, prices);
  await writeFile(
    path.join(outDir, "scorecard.json"),
    JSON.stringify(card, null, 2),
    "utf8"
  );
  const command = [
    "bun run experiments/operator-lifecycle/run-lifecycle.ts",
    `--scenario ${path.relative(process.cwd(), values.scenario)}`,
    "--systems-dir ../../systems",
    `--out <dir> --llm ${llmRaw}`,
    values.steps ? `--steps ${values.steps}` : values.smoke ? "--smoke" : "",
    prices
      ? `--price-input ${prices.input} --price-cached ${prices.cached} --price-output ${prices.output} --price-currency ${prices.currency}`
      : "",
  ]
    .filter(Boolean)
    .join(" ");
  const scenarioStepIds = new Set(scenario.steps.map((s) => s.id));
  const rawClaims = await readFile(path.join(outDir, "claims.json"), "utf8").then(
    (text) => ClaimsSchema.parse(JSON.parse(text)),
    () => null
  );
  await writeFile(
    path.join(outDir, "report.md"),
    renderReport(card, {
      command,
      observations: observationsPath,
      claims: rawClaims ? rawClaims.filter((m) => scenarioStepIds.has(m.stepId)) : null,
    }),
    "utf8"
  );
  console.error(`[lifecycle] report: ${path.join(outDir, "report.md")}`);
}
