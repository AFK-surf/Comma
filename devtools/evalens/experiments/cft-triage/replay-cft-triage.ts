import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { parseArgs } from "node:util";
import { z } from "zod";

import { CftLayerOverrideSchema } from "./contracts";
import { CftTriageEvalItemSchema, payloadItemId } from "./dataset";
import { loadRecordedCftObservations, validateCftLiveReplayPayload } from "./runner";

// Replays a CFT Triage dataset through the Elixir executor. `dataset.ts` is the only
// input contract: the whole dataset is parsed before the BEAM starts or a model is called.

const { values } = parseArgs({
  args: Bun.argv.slice(2),
  options: {
    dataset: { type: "string" },
    "systems-dir": { type: "string" },
    out: { type: "string" },
    "force-layer": { type: "string" },
    model: { type: "string", default: "codex" },
    revision: { type: "string", default: "HEAD" },
    "base-url": { type: "string" },
    concurrency: { type: "string", default: "4" },
  },
});
if (!values.dataset || !values["systems-dir"] || !values.out) {
  console.error(
    "Usage: bun run experiments/cft-triage/replay-cft-triage.ts --dataset <file> --systems-dir <dir> --out <results.json> [--force-layer group_triage] [--model <m>] [--revision <r>] [--base-url <url>] [--concurrency <n>]"
  );
  process.exit(2);
}

const forceLayer = values["force-layer"]
  ? CftLayerOverrideSchema.parse(values["force-layer"])
  : undefined;
const concurrency = z.coerce.number().int().positive().parse(values.concurrency);
const dataset = z
  .object({ items: z.array(CftTriageEvalItemSchema).min(1) })
  .loose()
  .parse(JSON.parse(await readFile(values.dataset, "utf8")));
const itemIds = new Set(dataset.items.map((item) => item.id));
if (itemIds.size !== dataset.items.length) {
  throw new Error(`dataset ${values.dataset} has a duplicate dataset item id`);
}
const baseUrl = values["base-url"] || process.env.CFT_TRIAGE_EVAL_BASE_URL;
if (!baseUrl) {
  throw new Error("a live replay needs --base-url or CFT_TRIAGE_EVAL_BASE_URL");
}
const payloads = dataset.items.flatMap((item) =>
  item.input.kind === "counterfactual_pair"
    ? [item.input.base, item.input.variant]
    : [item.input.payload]
);
const expectedLayers = new Map(
  payloads.map((p) => [payloadItemId(p), validateCftLiveReplayPayload(p, forceLayer)])
);
if (expectedLayers.size !== payloads.length) {
  throw new Error(`dataset ${values.dataset} repeats a payload itemId`);
}

const workDir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-replay-"));
try {
  const payloadsPath = path.join(workDir, "payloads.json");
  const rawOutPath = path.join(workDir, "observations.json");
  await writeFile(payloadsPath, JSON.stringify(payloads), "utf8");
  const args = [
    "mix",
    "run",
    "--no-start",
    "--no-compile",
    path.resolve(import.meta.dirname, "cft_triage_replay_runner.exs"),
    "--batch-payloads",
    payloadsPath,
    "--out",
    rawOutPath,
    "--model",
    values.model,
    "--revision",
    values.revision,
    "--concurrency",
    String(concurrency),
    "--base-url",
    baseUrl,
    ...(forceLayer ? ["--force-layer", forceLayer] : []),
  ];
  const proc = Bun.spawn(args, {
    cwd: values["systems-dir"],
    stdout: "inherit",
    stderr: "inherit",
    env: { ...process.env, MIX_ENV: process.env.MIX_ENV ?? "test" },
  });
  const exitCode = await proc.exited;
  if (exitCode !== 0)
    throw new Error(`cft-triage Elixir runner failed (exit ${exitCode})`);

  const recorded = await loadRecordedCftObservations(rawOutPath);
  for (const [itemId, layer] of expectedLayers) {
    const observation = recorded.byId.get(itemId);
    if (!observation || observation.layer !== layer) {
      throw new Error(`runner output has no ${layer} observation for ${itemId}`);
    }
  }
  if (recorded.byId.size !== expectedLayers.size) {
    throw new Error("runner output has observations for items outside the dataset");
  }
  await writeFile(
    values.out,
    JSON.stringify(
      {
        revision: values.revision,
        model: values.model,
        observations: [...recorded.byId.values()],
      },
      null,
      2
    ),
    "utf8"
  );
  console.error(
    `[cft-replay] wrote ${recorded.byId.size} observations to ${values.out}`
  );
} finally {
  await rm(workDir, { recursive: true, force: true });
}
