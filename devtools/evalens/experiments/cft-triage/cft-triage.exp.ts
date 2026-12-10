import path from "node:path";
import { defineExperiment, NoParamsSchema } from "@evalens/core";

import {
  CftTriageRunParamsSchema,
  CftTriageRunResultSchema,
  type CftTriageRunResult,
} from "./contracts";
import { loadCftTriageDataset, type CftTriageEvalItem } from "./dataset";
import {
  cftParticipationEvaluator,
  cftTriageAggregator,
  type CftTriageEvaluators,
} from "./evaluation";
import { resolveCftObservation } from "./runner";

const DEFAULT_RUNNER_SCRIPT = path.resolve(
  import.meta.dirname,
  "./cft_triage_replay_runner.exs"
);

export default defineExperiment<
  CftTriageEvalItem,
  CftTriageRunResult,
  CftTriageEvaluators,
  typeof CftTriageRunParamsSchema,
  typeof NoParamsSchema,
  readonly [],
  readonly []
>({
  name: "cft-triage",
  description:
    "Evaluates Comma for Teams (CFT) group-chat Triage participation restraint, helpfulness, delegation/follow-up discipline, communication hygiene, and counterfactual sensitivity across Worker participation, native TriageEvaluator, and Group Triage lanes.",
  metadata: {
    tags: ["comma", "cft", "triage", "restraint", "group-chat"],
  },
  params: { run: CftTriageRunParamsSchema, eval: NoParamsSchema },
  adapters: { run: [], eval: [] },
  datasetLoader: loadCftTriageDataset,
  async runItem(item, context) {
    const { params } = context;
    const primaryPayload =
      item.input.kind === "counterfactual_pair" ? item.input.base : item.input.payload;
    const variantPayload =
      item.input.kind === "counterfactual_pair" ? item.input.variant : undefined;

    if (!params.resultsPath && !params.systemsDir) {
      throw new Error(
        "either run.systemsDir or run.resultsPath is required for cft-triage"
      );
    }
    const branch = {
      ...(params.layerOverride ? { layerOverride: params.layerOverride } : {}),
      ...(params.resultsPath ? { resultsPath: params.resultsPath } : {}),
      ...(params.systemsDir ? { systemsDir: params.systemsDir } : {}),
      runnerScriptPath: DEFAULT_RUNNER_SCRIPT,
      model: params.model,
      ...(params.revision !== "HEAD" ? { revision: params.revision } : {}),
      ...(params.baseUrl ? { baseUrl: params.baseUrl } : {}),
      timeoutMs: params.timeoutMs,
    };

    const [observation, variantObservation] = await Promise.all([
      resolveCftObservation({ ...branch, payload: primaryPayload, label: "run" }),
      variantPayload
        ? resolveCftObservation({
            ...branch,
            payload: variantPayload,
            label: "variant",
          })
        : undefined,
    ]);

    return {
      result: CftTriageRunResultSchema.parse({
        revision: params.revision,
        model: params.model,
        observation,
        ...(variantObservation ? { variantObservation } : {}),
      }),
      trajectories: [],
    };
  },
  evaluators: [cftParticipationEvaluator],
  aggregator: cftTriageAggregator,
});
