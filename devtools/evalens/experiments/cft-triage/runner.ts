import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { z } from "zod";

import {
  CftTriageObservationSchema,
  type CftLayerOverride,
  type CftTriageObservation,
} from "./contracts";
import { payloadItemId, type CftScenarioPayload, type CftTriageLayer } from "./dataset";

const RecordedCftResultsFileSchema = z
  .object({
    revision: z.string().min(1).optional(),
    model: z.string().min(1).optional(),
    observations: z.array(CftTriageObservationSchema).min(1),
  })
  .loose();

const MixCftRunnerOutputSchema = z
  .object({
    observation: CftTriageObservationSchema,
  })
  .strict();

export interface RecordedCftObservations {
  revision?: string;
  model?: string;
  byId: Map<string, CftTriageObservation>;
}

export async function loadRecordedCftObservations(
  resultsPath: string
): Promise<RecordedCftObservations> {
  const rawText = await readFile(resultsPath, "utf8");
  const parsed = RecordedCftResultsFileSchema.parse(JSON.parse(rawText));
  const byId = new Map<string, CftTriageObservation>();
  for (const observation of parsed.observations) {
    if (byId.has(observation.itemId)) {
      throw new Error(
        `recorded results ${resultsPath} contain item ${observation.itemId} more than once`
      );
    }
    byId.set(observation.itemId, observation);
  }
  return {
    ...(parsed.revision ? { revision: parsed.revision } : {}),
    ...(parsed.model ? { model: parsed.model } : {}),
    byId,
  };
}

/**
 * The production layer a payload replays on. Only Worker snapshots can replay on
 * Group Triage: the runner projects them into a `GroupTriageEvaluator` request.
 */
export function resolveCftReplayLayer(
  payload: CftScenarioPayload,
  layerOverride: CftLayerOverride | undefined
): CftTriageLayer {
  if (!layerOverride || layerOverride === payload.layer) return payload.layer;
  if (payload.layer !== "worker_participation") {
    throw new Error(
      `layer override ${layerOverride} cannot replay ${payload.layer} item ${payloadItemId(payload)}`
    );
  }
  return layerOverride;
}

const SLACK_TS_RE = /^\d+(?:\.\d+)?$/u;

/**
 * Checks what a live replay of one payload needs before the BEAM starts or a model
 * is called, and returns the layer it replays on: a native payload needs the
 * `canonical_snapshot_bytes` of `TriageEvaluator.evaluate/2` (redacted datasets drop
 * it and serve only recorded results), and a Worker snapshot projected on Group
 * Triage needs Slack timestamps whose `sent_at_ms` is a positive safe integer.
 */
export function validateCftLiveReplayPayload(
  payload: CftScenarioPayload,
  layerOverride: CftLayerOverride | undefined
): CftTriageLayer {
  const layer = resolveCftReplayLayer(payload, layerOverride);
  const itemId = payloadItemId(payload);
  if (payload.layer === "native_evaluator") {
    const bytes = payload.native.modelInput.canonical_snapshot_bytes;
    if (typeof bytes !== "string" || bytes.length === 0) {
      throw new Error(
        `native_evaluator item ${itemId} has no modelInput.canonical_snapshot_bytes for a live replay`
      );
    }
  }
  if (payload.layer === "worker_participation" && layer === "group_triage") {
    const timestamps = [
      ...payload.worker.messages.map((m) => m.messageTs),
      ...(payload.worker.channelContext?.before ?? []).flatMap((m) =>
        m.ts === undefined ? [] : [m.ts]
      ),
    ];
    const bad = timestamps.find((ts) => {
      const ms = Math.trunc(Number(ts) * 1000);
      return !SLACK_TS_RE.test(ts) || !Number.isSafeInteger(ms) || ms <= 0;
    });
    if (bad !== undefined) {
      throw new Error(
        `worker_participation item ${itemId} has a non-Slack timestamp ${JSON.stringify(bad)} for a group_triage replay`
      );
    }
  }
  return layer;
}

const recordedCache = new Map<string, Promise<RecordedCftObservations>>();

/**
 * Resolves one branch observation from recorded results or a live runner, and
 * rejects an observation of another item or layer so a shadow diff stays matched.
 */
export async function resolveCftObservation(options: {
  payload: CftScenarioPayload;
  layerOverride?: CftLayerOverride;
  resultsPath?: string;
  systemsDir?: string;
  runnerScriptPath: string;
  model: string;
  /** The expected revision of recorded results; omit to accept any. */
  revision?: string;
  baseUrl?: string;
  timeoutMs: number;
  label: string;
}): Promise<CftTriageObservation> {
  const itemId = payloadItemId(options.payload);
  const layer = resolveCftReplayLayer(options.payload, options.layerOverride);
  let observation: CftTriageObservation;

  if (options.resultsPath) {
    let recorded = recordedCache.get(options.resultsPath);
    if (!recorded) {
      recorded = loadRecordedCftObservations(options.resultsPath);
      recordedCache.set(options.resultsPath, recorded);
    }
    const file = await recorded;
    if (file.model && file.model !== options.model) {
      throw new Error(
        `${options.label} recorded results ${options.resultsPath} are for model ${file.model}, not ${options.model}`
      );
    }
    if (file.revision && options.revision && file.revision !== options.revision) {
      throw new Error(
        `${options.label} recorded results ${options.resultsPath} are for revision ${file.revision}, not ${options.revision}`
      );
    }
    const found = file.byId.get(itemId);
    if (!found) {
      throw new Error(
        `${options.label} recorded results ${options.resultsPath} missing item ${itemId}`
      );
    }
    observation = found;
  } else if (options.systemsDir) {
    observation = await executeCftScenario({
      systemsDir: options.systemsDir,
      runnerScriptPath: options.runnerScriptPath,
      payload: options.payload,
      ...(options.layerOverride && layer !== options.payload.layer
        ? { forceLayer: options.layerOverride }
        : {}),
      model: options.model,
      ...(options.baseUrl ? { baseUrl: options.baseUrl } : {}),
      timeoutMs: options.timeoutMs,
    });
  } else {
    throw new Error(
      `${options.label}: either a systems directory or a recorded results path is required`
    );
  }

  if (observation.itemId !== itemId || observation.layer !== layer) {
    throw new Error(
      `${options.label} observation ${observation.itemId}/${observation.layer} does not match expected ${itemId}/${layer}`
    );
  }
  return observation;
}

export interface ExecuteCftScenarioOptions {
  systemsDir: string;
  runnerScriptPath: string;
  payload: CftScenarioPayload;
  forceLayer?: CftLayerOverride;
  model: string;
  baseUrl?: string;
  timeoutMs: number;
}

export async function executeCftScenario(
  options: ExecuteCftScenarioOptions
): Promise<CftTriageObservation> {
  validateCftLiveReplayPayload(options.payload, options.forceLayer);
  const workDir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-triage-"));
  const inputPath = path.join(workDir, "input.json");
  const outputPath = path.join(workDir, "output.json");

  await writeFile(inputPath, JSON.stringify(options.payload), "utf8");
  try {
    const args = [
      "mix",
      "run",
      "--no-start",
      "--no-compile",
      options.runnerScriptPath,
      "--input",
      inputPath,
      "--out",
      outputPath,
      "--model",
      options.model,
    ];
    if (options.baseUrl) {
      args.push("--base-url", options.baseUrl);
    }
    if (options.forceLayer) {
      args.push("--force-layer", options.forceLayer);
    }

    const proc = Bun.spawn(args, {
      cwd: options.systemsDir,
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, MIX_ENV: process.env.MIX_ENV ?? "test" },
    });

    const timer = setTimeout(() => {
      proc.kill();
    }, options.timeoutMs);

    try {
      const [exitCode, stderr] = await Promise.all([
        proc.exited,
        new Response(proc.stderr).text(),
      ]);
      if (exitCode !== 0) {
        throw new Error(
          `cft-triage Elixir runner failed (exit ${exitCode}): ${stderr.slice(-600)}`
        );
      }
    } finally {
      clearTimeout(timer);
    }

    const rawOut = await readFile(outputPath, "utf8");
    const parsed = MixCftRunnerOutputSchema.parse(JSON.parse(rawOut));
    return parsed.observation;
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
}
