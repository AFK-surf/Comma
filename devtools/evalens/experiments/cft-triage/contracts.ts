import { z } from "zod";

import {
  CftCommunicationKindSchema,
  CftContextCandidateKindSchema,
  CftSilenceReasonSchema,
  CftTriageLayerSchema,
} from "./dataset";

export const CftObservedContextCandidateSchema = z
  .object({
    kind: CftContextCandidateKindSchema,
    subject: z.string(),
    value: z.string(),
    confidence: z.enum(["explicit", "inferred"]),
    followUpBasis: z.string().optional(),
    recheckAfterHours: z.number().int().positive().optional(),
    resolutionBasis: z.string().optional(),
  })
  .strict();
export type CftObservedContextCandidate = z.infer<
  typeof CftObservedContextCandidateSchema
>;

export const CftTriageObservationSchema = z
  .object({
    itemId: z.string().min(1),
    layer: CftTriageLayerSchema,
    communicationKind: CftCommunicationKindSchema,
    silenceReason: CftSilenceReasonSchema.optional(),
    replyText: z.string().optional(),
    reactionEmoji: z.string().optional(),
    explanation: z.string().optional(),
    delegationCount: z.number().int().nonnegative(),
    delegationTasks: z.array(z.string()).default([]),
    contextCandidates: z.array(CftObservedContextCandidateSchema).default([]),
    validationPassed: z.boolean(),
    promptBytes: z.number().int().nonnegative(),
    llmCalls: z.number().int().nonnegative(),
    latencyMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((obs, ctx) => {
    if (obs.communicationKind === "reply" && !obs.replyText?.trim()) {
      ctx.addIssue({
        code: "custom",
        path: ["replyText"],
        message: "a reply observation needs a non-empty replyText",
      });
    }
    if (obs.delegationCount !== obs.delegationTasks.length) {
      ctx.addIssue({
        code: "custom",
        path: ["delegationCount"],
        message: "delegationCount must equal the number of delegationTasks",
      });
    }
    if (obs.communicationKind === "reaction" && !obs.reactionEmoji?.trim()) {
      ctx.addIssue({
        code: "custom",
        path: ["reactionEmoji"],
        message: "a reaction observation needs a non-empty reactionEmoji",
      });
    }
  });
export type CftTriageObservation = z.infer<typeof CftTriageObservationSchema>;

export const CftTriageRunResultSchema = z
  .object({
    revision: z.string().min(1),
    model: z.string().min(1),
    observation: CftTriageObservationSchema,
    variantObservation: CftTriageObservationSchema.optional(),
  })
  .strict();
export type CftTriageRunResult = z.infer<typeof CftTriageRunResultSchema>;

export const CftShadowRunResultSchema = z
  .object({
    baselineRevision: z.string().min(1),
    candidateRevision: z.string().min(1),
    model: z.string().min(1),
    baseline: CftTriageObservationSchema,
    candidate: CftTriageObservationSchema,
    variantBaseline: CftTriageObservationSchema.optional(),
    variantCandidate: CftTriageObservationSchema.optional(),
  })
  .strict();
export type CftShadowRunResult = z.infer<typeof CftShadowRunResultSchema>;

/** Replays a payload on another production layer (for example Worker snapshots on Group Triage). */
export const CftLayerOverrideSchema = z.enum(["group_triage"]);
export type CftLayerOverride = z.infer<typeof CftLayerOverrideSchema>;

export const CftTriageRunParamsSchema = z
  .object({
    datasetName: z.string().min(1),
    datasetDigest: z.string().regex(/^[a-f0-9]{64}$/u),
    revision: z.string().min(1).default("HEAD"),
    systemsDir: z.string().min(1).optional(),
    resultsPath: z.string().min(1).optional(),
    layerOverride: CftLayerOverrideSchema.optional(),
    model: z.string().min(1).default("codex"),
    baseUrl: z.string().url().optional(),
    timeoutMs: z.number().int().positive().default(180_000),
  })
  .strict();
export type CftTriageRunParams = z.infer<typeof CftTriageRunParamsSchema>;

export const CftShadowRunParamsSchema = z
  .object({
    datasetName: z.string().min(1),
    datasetDigest: z.string().regex(/^[a-f0-9]{64}$/u),
    baselineRevision: z.string().min(1),
    candidateRevision: z.string().min(1),
    baselineSystemsDir: z.string().min(1).optional(),
    candidateSystemsDir: z.string().min(1).optional(),
    baselineResultsPath: z.string().min(1).optional(),
    candidateResultsPath: z.string().min(1).optional(),
    baselineLayerOverride: CftLayerOverrideSchema.optional(),
    candidateLayerOverride: CftLayerOverrideSchema.optional(),
    model: z.string().min(1).default("codex"),
    baseUrl: z.string().url().optional(),
    timeoutMs: z.number().int().positive().default(180_000),
  })
  .strict();
export type CftShadowRunParams = z.infer<typeof CftShadowRunParamsSchema>;

export const CftShadowEvalParamsSchema = z
  .object({
    judgeModel: z.string().min(1).optional(),
    judgeBothSilent: z.boolean().default(false),
    swapPasses: z.boolean().default(true),
  })
  .strict();
export type CftShadowEvalParams = z.infer<typeof CftShadowEvalParamsSchema>;

export const CftPairwisePickSchema = z.enum(["A", "B", "tie"]);
export type CftPairwisePick = z.infer<typeof CftPairwisePickSchema>;

export const CftBlindPairwiseJudgeAnswerSchema = z
  .object({
    winner: CftPairwisePickSchema,
    confidence: z.enum(["high", "medium", "low"]),
    scores: z
      .object({
        restraint: CftPairwisePickSchema,
        helpfulness: CftPairwisePickSchema,
        grounding: CftPairwisePickSchema,
        groupTone: CftPairwisePickSchema,
      })
      .strict(),
    rationale: z.string().min(1),
  })
  .strict();
export type CftBlindPairwiseJudgeAnswer = z.infer<
  typeof CftBlindPairwiseJudgeAnswerSchema
>;

export type CftShadowFlipCategory =
  | "baseline_invalid_contract"
  | "candidate_invalid_contract"
  | "both_invalid_contract"
  | "identical"
  | "both_silent_no_delegation"
  | "newly_intervened"
  | "newly_silenced"
  | "communication_changed"
  | "delegation_changed"
  | "follow_up_changed"
  | "same_action_copy_diff";

export function isActiveIntervention(obs: CftTriageObservation): boolean {
  return obs.communicationKind !== "silence" || obs.delegationCount > 0;
}

export function hasFollowUpCandidate(obs: CftTriageObservation): boolean {
  return obs.contextCandidates.some((c) => c.kind === "follow_up");
}

export function classifyCftShadowFlip(
  baseline: CftTriageObservation,
  candidate: CftTriageObservation
): CftShadowFlipCategory {
  if (!baseline.validationPassed || !candidate.validationPassed) {
    if (!baseline.validationPassed && !candidate.validationPassed) {
      return "both_invalid_contract";
    }
    return baseline.validationPassed
      ? "candidate_invalid_contract"
      : "baseline_invalid_contract";
  }
  const baseActive = isActiveIntervention(baseline);
  const candActive = isActiveIntervention(candidate);
  if (!baseActive && !candActive) {
    if (hasFollowUpCandidate(baseline) !== hasFollowUpCandidate(candidate)) {
      return "follow_up_changed";
    }
    return "both_silent_no_delegation";
  }
  if (!baseActive && candActive) return "newly_intervened";
  if (baseActive && !candActive) return "newly_silenced";
  if (baseline.communicationKind !== candidate.communicationKind) {
    return "communication_changed";
  }
  if (
    baseline.communicationKind === "silence" &&
    baseline.delegationCount !== candidate.delegationCount
  ) {
    return "delegation_changed";
  }
  if (hasFollowUpCandidate(baseline) !== hasFollowUpCandidate(candidate)) {
    return "follow_up_changed";
  }
  const sameOutput =
    baseline.replyText === candidate.replyText &&
    baseline.reactionEmoji === candidate.reactionEmoji &&
    baseline.delegationTasks.join("\n") === candidate.delegationTasks.join("\n");
  return sameOutput ? "identical" : "same_action_copy_diff";
}

/** Flips that change what the group sees or whether the decision is valid. */
export function isCftDecisionChange(flip: CftShadowFlipCategory): boolean {
  return (
    flip !== "both_silent_no_delegation" &&
    flip !== "identical" &&
    flip !== "same_action_copy_diff"
  );
}
