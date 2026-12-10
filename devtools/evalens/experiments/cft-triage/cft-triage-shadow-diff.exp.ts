import path from "node:path";
import { defineExperiment } from "@evalens/core";

import {
  CftShadowEvalParamsSchema,
  CftShadowRunParamsSchema,
  CftShadowRunResultSchema,
  type CftShadowRunResult,
} from "./contracts";
import {
  loadCftTriageDataset,
  type CftScenarioPayload,
  type CftTriageEvalItem,
} from "./dataset";
import {
  cftBlindPairwiseJudgeEvaluator,
  cftShadowAggregator,
  cftShadowDiffEvaluator,
  type CftShadowEvaluators,
} from "./evaluation";
import { resolveCftObservation } from "./runner";

const DEFAULT_RUNNER_SCRIPT = path.resolve(
  import.meta.dirname,
  "./cft_triage_replay_runner.exs"
);

export default defineExperiment<
  CftTriageEvalItem,
  CftShadowRunResult,
  CftShadowEvaluators,
  typeof CftShadowRunParamsSchema,
  typeof CftShadowEvalParamsSchema,
  readonly [],
  readonly ["codex"]
>({
  name: "cft-triage-shadow-diff",
  description:
    "Compares Baseline vs Candidate Comma for Teams (CFT) group-chat Triage revisions or layers on matched snapshots with intervention/delegation/follow-up/hygiene diffs and two-pass position-debiased blind A/B judging.",
  metadata: {
    tags: ["comma", "cft", "triage", "shadow-diff", "pairwise", "blind-ab"],
  },
  params: {
    run: CftShadowRunParamsSchema,
    eval: CftShadowEvalParamsSchema,
  },
  adapters: { run: [], eval: ["codex"] },
  datasetLoader: loadCftTriageDataset,
  async runItem(item, context) {
    const { params } = context;
    const payloads =
      item.input.kind === "counterfactual_pair"
        ? [item.input.base, item.input.variant]
        : [item.input.payload];
    const shared = {
      runnerScriptPath: DEFAULT_RUNNER_SCRIPT,
      model: params.model,
      ...(params.baseUrl ? { baseUrl: params.baseUrl } : {}),
      timeoutMs: params.timeoutMs,
    };

    const resolvePair = (payload: CftScenarioPayload) =>
      Promise.all([
        resolveCftObservation({
          ...shared,
          payload,
          revision: params.baselineRevision,
          ...(params.baselineLayerOverride
            ? { layerOverride: params.baselineLayerOverride }
            : {}),
          ...(params.baselineResultsPath
            ? { resultsPath: params.baselineResultsPath }
            : {}),
          ...(params.baselineSystemsDir
            ? { systemsDir: params.baselineSystemsDir }
            : {}),
          label: "baseline",
        }),
        resolveCftObservation({
          ...shared,
          payload,
          revision: params.candidateRevision,
          ...(params.candidateLayerOverride
            ? { layerOverride: params.candidateLayerOverride }
            : {}),
          ...(params.candidateResultsPath
            ? { resultsPath: params.candidateResultsPath }
            : {}),
          ...(params.candidateSystemsDir
            ? { systemsDir: params.candidateSystemsDir }
            : {}),
          label: "candidate",
        }),
      ]);
    const [[baseline, candidate], variant] = await Promise.all([
      resolvePair(payloads[0]!),
      payloads[1] ? resolvePair(payloads[1]) : undefined,
    ]);

    return {
      result: CftShadowRunResultSchema.parse({
        baselineRevision: params.baselineRevision,
        candidateRevision: params.candidateRevision,
        model: params.model,
        baseline,
        candidate,
        ...(variant
          ? { variantBaseline: variant[0], variantCandidate: variant[1] }
          : {}),
      }),
      trajectories: [],
    };
  },
  evaluators: [cftShadowDiffEvaluator, cftBlindPairwiseJudgeEvaluator],
  aggregator: cftShadowAggregator,
});
