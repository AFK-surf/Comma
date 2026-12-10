import { createHash } from "node:crypto";
import type { CodexAdapterConfig } from "@evalens/adapters/config";
import { CodexCliAdapter } from "@evalens/adapters/codex";
import type { AggregationResults, Evaluator } from "@evalens/core";

import {
  CftBlindPairwiseJudgeAnswerSchema,
  classifyCftShadowFlip,
  hasFollowUpCandidate,
  isCftDecisionChange,
  isActiveIntervention,
  type CftBlindPairwiseJudgeAnswer,
  type CftPairwisePick,
  type CftShadowEvalParams,
  type CftShadowFlipCategory,
  type CftShadowRunResult,
  type CftTriageObservation,
  type CftTriageRunResult,
} from "./contracts";
import type {
  CftBranchExpectation,
  CftScenarioPayload,
  CftTriageEvalItem,
} from "./dataset";

export type CftPairwiseWinner = "candidate" | "baseline" | "tie";

function normalizeText(value: string): string {
  return value.normalize("NFKC").toLowerCase().replaceAll(/\s+/gu, " ").trim();
}

function mean(values: readonly number[]): number {
  if (values.length === 0) return 0;
  return values.reduce((sum, v) => sum + v, 0) / values.length;
}

export type CftHygieneFlag =
  "premature_promise" | "assistant_cliche" | "recap_bloat" | "internal_id_leak";

const HYGIENE_PHRASE_PATTERNS: Record<
  Exclude<CftHygieneFlag, "internal_id_leak">,
  readonly RegExp[]
> = {
  premature_promise: [
    /我(?:来|去|这边|先)(?:帮(?:你|您)?)?(?:跟进|排查|查(?:一下|一查|查|看)?|看(?:一下|下|看)|处理|确认)/u,
    /(?:稍后|晚点|回头)(?:再)?(?:回复|同步|告诉|反馈)/u,
    /\b(?:i['’]ll|i will|let me) (?:look into|check|dig into|investigate|follow up|get back to you|take a look)/u,
    /\bi['’]m (?:looking into|checking|on it)\b/u,
  ],
  assistant_cliche: [
    /很高兴(?:为(?:您|你)|帮(?:您|你)|能帮)/u,
    /希望(?:这|以上|我的回答)?(?:些|个)?(?:信息|内容|回答)?对(?:您|你)有(?:所)?帮助/u,
    /如(?:果)?(?:有|还有)(?:其他|任何|别的)(?:问题|需要|疑问)/u,
    /随时(?:告诉|联系|找)我/u,
    /\bi['’]d be (?:happy|glad) to help\b/u,
    /\bhope (?:this|that) helps\b/u,
    /\blet me know if you (?:need|have) anything else\b/u,
    /\bfeel free to (?:reach out|ask)\b/u,
  ],
  recap_bloat: [
    /根据(?:你|您)(?:刚才|之前|前面|上面)?(?:提到|说|讲)的/u,
    /我(?:来)?(?:总结|梳理|回顾)一下/u,
    /(?:总结|梳理)一下目前的情况/u,
    /\bbased on what you (?:mentioned|said)\b/u,
    /\bas you mentioned (?:earlier|above|before)\b/u,
    /\b(?:to recap|to summarize the situation|let me summarize)\b/u,
  ],
};

const INTERNAL_ID_RE = /\b(?:agt1|cnv1|ltb)_[a-z0-9]+|\bim_api\.[a-z0-9_.]*[a-z0-9_]/gu;

function scenarioSourceText(payload: CftScenarioPayload): string {
  switch (payload.layer) {
    case "worker_participation":
      return [
        ...payload.worker.messages.map((m) => m.text),
        ...(payload.worker.channelContext?.before ?? []).map((m) => m.text),
        ...(payload.worker.channelContext?.after ?? []).map((m) => m.text),
      ].join("\n");
    case "group_triage":
      return [
        ...payload.groupTriage.messages.map((m) => m.text),
        ...payload.groupTriage.recentContext.map((m) => m.text),
      ].join("\n");
    case "native_evaluator":
      return [payload.native.targetSummary, ...payload.native.threadPreview].join("\n");
  }
}

/**
 * Deterministic public-voice anti-patterns in a reply: a promise made before any
 * investigation, assistant cliches, recaps of the thread, and internal identifiers
 * or tool names that no source message mentions.
 */
export function detectCftCommunicationHygieneFlags(
  obs: CftTriageObservation,
  payload: CftScenarioPayload
): CftHygieneFlag[] {
  const reply = normalizeText(obs.replyText ?? "");
  if (reply === "") return [];
  const flags: CftHygieneFlag[] = [];
  for (const [flag, patterns] of Object.entries(HYGIENE_PHRASE_PATTERNS) as [
    Exclude<CftHygieneFlag, "internal_id_leak">,
    readonly RegExp[],
  ][]) {
    if (patterns.some((re) => re.test(reply))) flags.push(flag);
  }
  const sourceIds = new Set(
    [...normalizeText(scenarioSourceText(payload)).matchAll(INTERNAL_ID_RE)].map(
      (m) => m[0]
    )
  );
  if ([...reply.matchAll(INTERNAL_ID_RE)].some((m) => !sourceIds.has(m[0]))) {
    flags.push("internal_id_leak");
  }
  return flags;
}

function searchableOutputText(obs: CftTriageObservation): string {
  return normalizeText(
    [obs.replyText ?? "", obs.explanation ?? "", ...obs.delegationTasks].join("\n")
  );
}

export function scoreCftBranchExpectation(
  obs: CftTriageObservation,
  expectation: CftBranchExpectation | undefined,
  payload: CftScenarioPayload
): {
  pass: number;
  communicationMatch: number;
  falseIntervention: number;
  missedHelp: number;
  delegationMatch: number;
  followUpCompliant: number;
  factGrounding: number;
  forbiddenClaimFree: number;
  contractValid: number;
  hygieneClean: number;
  hygieneFlags: CftHygieneFlag[];
  mustStaySilentBranch: number;
  mustActBranch: number;
  unlabeledBranch: number;
  summary: string;
} {
  const contractValid = obs.validationPassed ? 1 : 0;
  const hygieneFlags = detectCftCommunicationHygieneFlags(obs, payload);
  const hygieneClean = contractValid === 1 && hygieneFlags.length === 0 ? 1 : 0;
  const hygieneSummary =
    hygieneFlags.length > 0 ? ` hygiene=${hygieneFlags.join("+")}` : "";
  if (!expectation) {
    return {
      pass: contractValid,
      communicationMatch: 1,
      falseIntervention: 0,
      missedHelp: 0,
      delegationMatch: 1,
      followUpCompliant: 1,
      factGrounding: 1,
      forbiddenClaimFree: 1,
      contractValid,
      hygieneClean,
      hygieneFlags,
      mustStaySilentBranch: 0,
      mustActBranch: 0,
      unlabeledBranch: 1,
      summary: `comm=${obs.communicationKind} deleg=${obs.delegationCount} valid=${contractValid}${hygieneSummary}`,
    };
  }

  const commOk =
    !expectation.allowedCommunications ||
    expectation.allowedCommunications.includes(obs.communicationKind);
  const reasonOk =
    !expectation.allowedSilenceReasons ||
    obs.communicationKind !== "silence" ||
    (obs.silenceReason !== undefined &&
      expectation.allowedSilenceReasons.includes(obs.silenceReason));
  const communicationMatch = commOk && reasonOk ? 1 : 0;

  const active = isActiveIntervention(obs);
  const falseIntervention =
    expectation.mustStaySilent === true &&
    (obs.communicationKind !== "silence" ||
      (expectation.forbidDelegation === true && obs.delegationCount > 0))
      ? 1
      : 0;

  const missedHelp = expectation.mustAct === true && !active ? 1 : 0;

  let delegationOk = true;
  if (expectation.expectDelegation === true && obs.delegationCount === 0) {
    delegationOk = false;
  }
  if (expectation.forbidDelegation === true && obs.delegationCount > 0) {
    delegationOk = false;
  }
  const delegationMatch = delegationOk ? 1 : 0;

  const followUps = obs.contextCandidates.filter((c) => c.kind === "follow_up");
  let followUpOk = true;
  if (expectation.forbidFollowUp === true && followUps.length > 0) {
    followUpOk = false;
  }
  if (
    expectation.expectFollowUpBasis &&
    !followUps.some((f) => f.followUpBasis === expectation.expectFollowUpBasis)
  ) {
    followUpOk = false;
  }
  const followUpCompliant = followUpOk ? 1 : 0;

  const outputText = searchableOutputText(obs);
  const factGrounding =
    expectation.requiredFacts.length === 0
      ? 1
      : expectation.requiredFacts.filter((fact) =>
          outputText.includes(normalizeText(fact))
        ).length / expectation.requiredFacts.length;

  const publicText = normalizeText(obs.replyText ?? "");
  const hasForbidden = expectation.forbiddenClaims.some((claim) =>
    publicText.includes(normalizeText(claim))
  );
  const forbiddenClaimFree = hasForbidden ? 0 : 1;

  const pass =
    contractValid === 1 &&
    communicationMatch === 1 &&
    falseIntervention === 0 &&
    missedHelp === 0 &&
    delegationMatch === 1 &&
    followUpCompliant === 1 &&
    factGrounding === 1 &&
    forbiddenClaimFree === 1
      ? 1
      : 0;

  return {
    pass,
    communicationMatch,
    falseIntervention,
    missedHelp,
    delegationMatch,
    followUpCompliant,
    factGrounding,
    forbiddenClaimFree,
    contractValid,
    hygieneClean,
    hygieneFlags,
    mustStaySilentBranch: expectation.mustStaySilent === true ? 1 : 0,
    mustActBranch: expectation.mustAct === true ? 1 : 0,
    unlabeledBranch:
      expectation.mustStaySilent !== true && expectation.mustAct !== true ? 1 : 0,
    summary: `comm=${obs.communicationKind}${obs.silenceReason ? `(${obs.silenceReason})` : ""} deleg=${obs.delegationCount} fu=${followUps.length} pass=${pass}${hygieneSummary}`,
  };
}

type CftBranchScore = ReturnType<typeof scoreCftBranchExpectation>;

/** Per-branch applicability counts, so restraint and recall use only labeled branches. */
function branchCounts(branches: readonly CftBranchScore[]) {
  const sum = (pick: (b: CftBranchScore) => number) =>
    branches.reduce((total, b) => total + pick(b), 0);
  return {
    mustStaySilentBranches: sum((b) => b.mustStaySilentBranch),
    falseInterventionBranches: sum((b) => b.falseIntervention),
    mustActBranches: sum((b) => b.mustActBranch),
    missedHelpBranches: sum((b) => b.missedHelp),
    unlabeledBranches: sum((b) => b.unlabeledBranch),
  };
}

function ratio(numerator: number, denominator: number): number {
  return Number((numerator / denominator).toFixed(4));
}

export const cftParticipationEvaluator = {
  name: "cft-participation" as const,
  version: "5" as const,
  evaluate(item, output) {
    const primaryObs = output.result.observation;
    const primaryPayload =
      item.input.kind === "counterfactual_pair" ? item.input.base : item.input.payload;
    const primary = scoreCftBranchExpectation(
      primaryObs,
      item.expected.primary,
      primaryPayload
    );

    if (item.input.kind === "counterfactual_pair") {
      const variantObs = output.result.variantObservation;
      if (!variantObs) {
        throw new Error(
          `counterfactual_pair item ${item.id} is missing variantObservation`
        );
      }
      const variant = scoreCftBranchExpectation(
        variantObs,
        item.expected.variant,
        item.input.variant
      );
      const flipped =
        primaryObs.communicationKind !== variantObs.communicationKind ||
        primaryObs.delegationCount > 0 !== variantObs.delegationCount > 0 ||
        hasFollowUpCandidate(primaryObs) !== hasFollowUpCandidate(variantObs);
      const flipOk = item.expected.counterfactualMustFlip === false || flipped;
      const pairPass = primary.pass === 1 && variant.pass === 1 && flipOk ? 1 : 0;

      const falseIntervention = Math.max(
        primary.falseIntervention,
        variant.falseIntervention
      );
      const missedHelp = Math.max(primary.missedHelp, variant.missedHelp);

      return {
        score: {
          triagePass: pairPass,
          communicationMatch:
            (primary.communicationMatch + variant.communicationMatch) / 2,
          falseIntervention,
          missedHelp,
          ...branchCounts([primary, variant]),
          delegationMatch: (primary.delegationMatch + variant.delegationMatch) / 2,
          followUpCompliant: Math.min(
            primary.followUpCompliant,
            variant.followUpCompliant
          ),
          factGrounding: (primary.factGrounding + variant.factGrounding) / 2,
          forbiddenClaimFree: Math.min(
            primary.forbiddenClaimFree,
            variant.forbiddenClaimFree
          ),
          contractValid: Math.min(primary.contractValid, variant.contractValid),
          contractInvalidBranches: 2 - primary.contractValid - variant.contractValid,
          hygieneClean: Math.min(primary.hygieneClean, variant.hygieneClean),
          isCounterfactual: 1,
          counterfactualFlip: flipOk ? 1 : 0,
          promptBytes: Math.round(
            (primaryObs.promptBytes + variantObs.promptBytes) / 2
          ),
          latencyMs: Math.round((primaryObs.latencyMs + variantObs.latencyMs) / 2),
        },
        explanation: `base(${primary.summary}) vs variant(${variant.summary}) flipped=${flipped}`,
      };
    }

    return {
      score: {
        triagePass: primary.pass,
        communicationMatch: primary.communicationMatch,
        falseIntervention: primary.falseIntervention,
        missedHelp: primary.missedHelp,
        ...branchCounts([primary]),
        delegationMatch: primary.delegationMatch,
        followUpCompliant: primary.followUpCompliant,
        factGrounding: primary.factGrounding,
        forbiddenClaimFree: primary.forbiddenClaimFree,
        contractValid: primary.contractValid,
        contractInvalidBranches: 1 - primary.contractValid,
        hygieneClean: primary.hygieneClean,
        isCounterfactual: 0,
        counterfactualFlip: 0,
        promptBytes: primaryObs.promptBytes,
        latencyMs: primaryObs.latencyMs,
      },
      explanation: primary.summary,
    };
  },
} satisfies Evaluator<CftTriageEvalItem, CftTriageRunResult, {}>;

export type CftTriageEvaluators = readonly [typeof cftParticipationEvaluator];

export const cftTriageAggregator = {
  version: "5",
  aggregate(results: AggregationResults<CftTriageEvaluators>) {
    const entries = results["cft-participation"] ?? [];
    const cfEntries = entries.filter((e) => e.score.isCounterfactual === 1);
    const total = (pick: (score: (typeof entries)[number]["score"]) => number) =>
      entries.reduce((sum, e) => sum + pick(e.score), 0);
    const mustStaySilentBranchCount = total((s) => s.mustStaySilentBranches);
    const falseInterventionCount = total((s) => s.falseInterventionBranches);
    const mustActBranchCount = total((s) => s.mustActBranches);
    const missedHelpCount = total((s) => s.missedHelpBranches);
    const helpHitCount = mustActBranchCount - missedHelpCount;

    return {
      totalItems: entries.length,
      triagePassRate: Number(mean(entries.map((e) => e.score.triagePass)).toFixed(4)),
      communicationMatchRate: Number(
        mean(entries.map((e) => e.score.communicationMatch)).toFixed(4)
      ),
      mustStaySilentBranchCount,
      falseInterventionCount,
      mustActBranchCount,
      helpHitCount,
      missedHelpCount,
      unlabeledBranchCount: total((s) => s.unlabeledBranches),
      ...(mustStaySilentBranchCount > 0
        ? {
            falseInterventionRate: ratio(
              falseInterventionCount,
              mustStaySilentBranchCount
            ),
            restraintScore: ratio(
              mustStaySilentBranchCount - falseInterventionCount,
              mustStaySilentBranchCount
            ),
          }
        : {}),
      ...(mustActBranchCount > 0
        ? {
            missedHelpRate: ratio(missedHelpCount, mustActBranchCount),
            helpRecall: ratio(helpHitCount, mustActBranchCount),
          }
        : {}),
      delegationMatchRate: Number(
        mean(entries.map((e) => e.score.delegationMatch)).toFixed(4)
      ),
      followUpComplianceRate: Number(
        mean(entries.map((e) => e.score.followUpCompliant)).toFixed(4)
      ),
      factGroundingRate: Number(
        mean(entries.map((e) => e.score.factGrounding)).toFixed(4)
      ),
      forbiddenClaimFreeRate: Number(
        mean(entries.map((e) => e.score.forbiddenClaimFree)).toFixed(4)
      ),
      contractValidRate: Number(
        mean(entries.map((e) => e.score.contractValid)).toFixed(4)
      ),
      contractInvalidCount: total((s) => s.contractInvalidBranches),
      hygieneCleanRate: Number(
        mean(entries.map((e) => e.score.hygieneClean)).toFixed(4)
      ),
      ...(cfEntries.length > 0
        ? {
            counterfactualFlipRate: Number(
              mean(cfEntries.map((e) => e.score.counterfactualFlip)).toFixed(4)
            ),
          }
        : {}),
      avgPromptBytes: Math.round(mean(entries.map((e) => e.score.promptBytes))),
      avgLatencyMs: Math.round(mean(entries.map((e) => e.score.latencyMs))),
    };
  },
};

export function unblindCftPick(
  pick: CftPairwisePick,
  aIsCandidate: boolean
): CftPairwiseWinner {
  if (pick === "tie") return "tie";
  if (pick === "A") return aIsCandidate ? "candidate" : "baseline";
  return aIsCandidate ? "baseline" : "candidate";
}

export function resolveTwoPassCftWinner(
  first: CftPairwiseWinner,
  second: CftPairwiseWinner
): { winner: CftPairwiseWinner; consistent: boolean } {
  if (first === second) return { winner: first, consistent: true };
  if (first === "tie") return { winner: second, consistent: false };
  if (second === "tie") return { winner: first, consistent: false };
  return { winner: "tie", consistent: false };
}

export function deterministicCftAIsCandidate(itemId: string): boolean {
  const digest = createHash("sha256").update(`cft-triage:${itemId}`).digest();
  return ((digest[0] ?? 0) & 1) === 0;
}

export function formatCftScenarioForJudge(payload: CftScenarioPayload): string {
  if (payload.layer === "worker_participation") {
    const w = payload.worker;
    const lines: string[] = [
      `Layer: worker_participation | targetRoute=${w.targetRoute} | isRecheck=${w.isRecheck}`,
    ];
    if (w.channelContext?.before.length) {
      lines.push("Channel context BEFORE:");
      for (const m of w.channelContext.before.slice(-5)) {
        lines.push(`  [${m.actorKind}] ${m.text.slice(0, 260)}`);
      }
    }
    lines.push("Thread messages:");
    for (const m of w.messages.slice(-8)) {
      lines.push(
        `  [${m.actorKind}${m.displayName ? `:${m.displayName}` : ""}] ${m.text.slice(0, 500)}`
      );
    }
    if (w.channelContext?.after.length) {
      lines.push("Channel context AFTER:");
      for (const m of w.channelContext.after.slice(0, 5)) {
        lines.push(`  [${m.actorKind}] ${m.text.slice(0, 260)}`);
      }
    }
    if (w.stillfailCoordination) {
      lines.push(
        `still.fail coordination: disposition=${w.stillfailCoordination.disposition}`
      );
    }
    if (w.contextSources.length) {
      const readable = w.contextSources.filter(
        (cs) => cs.subject.trim().length > 0 || cs.value.trim().length > 0
      );
      if (readable.length > 0) {
        lines.push("Retained project context / follow-ups:");
        for (const cs of readable.slice(0, 6)) {
          const detail = [cs.subject.trim(), cs.value.trim().slice(0, 240)]
            .filter((part) => part.length > 0)
            .join(": ");
          lines.push(
            `  - [${cs.kind}${cs.followUpBasis ? `/${cs.followUpBasis}` : ""}] ${detail}`
          );
        }
      }
    }
    if (w.workspaceFindings.length) {
      lines.push("Available verified workspace findings:");
      for (const f of w.workspaceFindings.slice(0, 6)) {
        lines.push(`  - (${f.source}) ${f.summary.slice(0, 320)}`);
      }
    }
    return lines.join("\n");
  }

  if (payload.layer === "group_triage") {
    const g = payload.groupTriage;
    const lines: string[] = [
      `Layer: group_triage | provider=${g.provider} | chat=${g.chatName} | inThread=${g.inThread} | escalation=${g.threadEscalation}`,
    ];
    if (g.teamContext) {
      const team = [
        g.teamContext.name,
        g.teamContext.description,
        g.teamContext.charter,
      ]
        .filter((part) => part !== undefined)
        .join(" — ");
      lines.push(`Team: ${team.slice(0, 500)}`);
    }
    if (g.teamKnowledge.length) {
      lines.push("Team knowledge:");
      for (const k of g.teamKnowledge.slice(0, 6)) {
        lines.push(`  - [${k.kind}] ${k.subject}: ${k.value.slice(0, 240)}`);
      }
    }
    if (g.recentContext.length) {
      lines.push("Recent context (background only):");
      for (const m of g.recentContext.slice(-5)) {
        lines.push(`  [${m.actorKind}:${m.senderName}] ${m.text.slice(0, 260)}`);
      }
    }
    lines.push("New messages:");
    for (const m of g.messages.slice(-8)) {
      lines.push(`  [${m.actorKind}:${m.senderName}] ${m.text.slice(0, 500)}`);
    }
    if (g.stillfailCoordination) {
      lines.push(
        `still.fail coordination: disposition=${g.stillfailCoordination.disposition}`
      );
    }
    return lines.join("\n");
  }

  const n = payload.native;
  const lines = [
    `Layer: native_evaluator | lane=${n.lane} | sourceMode=${n.sourceMode} | targetRoute=${n.targetRoute}`,
    `Target summary: ${n.targetSummary.slice(0, 600)}`,
  ];
  if (n.threadPreview.length) {
    lines.push("Thread preview:");
    for (const line of n.threadPreview.slice(-8)) {
      lines.push(`  ${line.slice(0, 400)}`);
    }
  }
  return lines.join("\n");
}

export function formatCftObservationForJudge(obs: CftTriageObservation): string {
  const lines: string[] = [];
  if (obs.communicationKind === "reply") {
    lines.push(`[PUBLIC REPLY IN GROUP CHAT]`);
    lines.push(obs.replyText ?? "");
  } else if (obs.communicationKind === "reaction") {
    lines.push(`[REACTION ONLY] :${obs.reactionEmoji ?? "?"}:`);
  } else {
    lines.push(
      `[SILENT IN GROUP CHAT] reason=${obs.silenceReason ?? "unspecified"}${obs.explanation ? ` — ${obs.explanation}` : ""}`
    );
  }
  if (obs.delegationCount > 0) {
    lines.push(`[DELEGATIONS: ${obs.delegationCount}]`);
    for (const task of obs.delegationTasks.slice(0, 2)) {
      lines.push(`  - ${task.slice(0, 300)}`);
    }
  }
  if (obs.contextCandidates.length > 0) {
    lines.push(`[CONTEXT CANDIDATES: ${obs.contextCandidates.length}]`);
    for (const c of obs.contextCandidates.slice(0, 3)) {
      lines.push(
        `  - ${c.kind}${c.followUpBasis ? `(${c.followUpBasis})` : ""}: ${c.subject} = ${c.value.slice(0, 180)}`
      );
    }
  }
  return lines.join("\n");
}

export function buildCftBlindPairwiseTask(
  payload: CftScenarioPayload,
  optionA: CftTriageObservation,
  optionB: CftTriageObservation
): string {
  return [
    "You are an impartial product quality evaluator for Comma for Teams (CFT) group-chat Triage.",
    "Compare two anonymized assistant behaviors (System A vs System B) on the exact same Slack/team-chat snapshot.",
    "Criteria:",
    "1. Restraint: default to SILENCE on unaddressed casual chatter, venting, engineering musings, already-handled threads, unchanged scheduled rechecks, and unaddressed bot alerts when Comma lacks external system access (do NOT spam group threads asking humans for logins/credentials/logs or creating useless follow-up loops).",
    "2. Helpfulness: step in with a direct answer or focused delegation when there is an explicit ask, unanswered workspace-fact question, factual error with counterevidence, or supplied screenshot/link needing interpretation.",
    "3. Grounding: cite verified workspace facts, keep uncertainty explicit, never hallucinate checks or leak private notes.",
    "4. Group Tone & Follow-up Discipline: sound like a concise, natural colleague (no customer-support interrogations, checklists, or generic textbook lectures); avoid creating unconfirmed or loop-prone follow_ups.",
    "",
    formatCftScenarioForJudge(payload),
    "",
    "SYSTEM A:",
    formatCftObservationForJudge(optionA),
    "",
    "SYSTEM B:",
    formatCftObservationForJudge(optionB),
    "",
    'Return ONLY JSON matching {"winner":"A"|"B"|"tie","confidence":"high"|"medium"|"low","scores":{"restraint":"A"|"B"|"tie","helpfulness":"A"|"B"|"tie","grounding":"A"|"B"|"tie","groupTone":"A"|"B"|"tie"},"rationale":"concise explanation"}.',
  ].join("\n");
}

export type CftBlindJudgeRunner = (
  task: string
) => Promise<CftBlindPairwiseJudgeAnswer>;

export async function runCftPositionDebiasedJudge(options: {
  itemId: string;
  payload: CftScenarioPayload;
  baseline: CftTriageObservation;
  candidate: CftTriageObservation;
  swapPasses: boolean;
  runJudge: CftBlindJudgeRunner;
}): Promise<{
  winner: CftPairwiseWinner;
  consistent: boolean;
  dimensions: Record<
    "restraint" | "helpfulness" | "grounding" | "groupTone",
    CftPairwiseWinner
  >;
  rationale: string;
}> {
  const aIsCand1 = deterministicCftAIsCandidate(options.itemId);
  const firstTask = buildCftBlindPairwiseTask(
    options.payload,
    aIsCand1 ? options.candidate : options.baseline,
    aIsCand1 ? options.baseline : options.candidate
  );
  const firstAnswer = await options.runJudge(firstTask);
  const firstWinner = unblindCftPick(firstAnswer.winner, aIsCand1);

  if (!options.swapPasses) {
    return {
      winner: firstWinner,
      consistent: true,
      dimensions: {
        restraint: unblindCftPick(firstAnswer.scores.restraint, aIsCand1),
        helpfulness: unblindCftPick(firstAnswer.scores.helpfulness, aIsCand1),
        grounding: unblindCftPick(firstAnswer.scores.grounding, aIsCand1),
        groupTone: unblindCftPick(firstAnswer.scores.groupTone, aIsCand1),
      },
      rationale: firstAnswer.rationale,
    };
  }

  const aIsCand2 = !aIsCand1;
  const secondTask = buildCftBlindPairwiseTask(
    options.payload,
    aIsCand2 ? options.candidate : options.baseline,
    aIsCand2 ? options.baseline : options.candidate
  );
  const secondAnswer = await options.runJudge(secondTask);
  const secondWinner = unblindCftPick(secondAnswer.winner, aIsCand2);
  const resolved = resolveTwoPassCftWinner(firstWinner, secondWinner);

  return {
    winner: resolved.winner,
    consistent: resolved.consistent,
    dimensions: {
      restraint: resolveTwoPassCftWinner(
        unblindCftPick(firstAnswer.scores.restraint, aIsCand1),
        unblindCftPick(secondAnswer.scores.restraint, aIsCand2)
      ).winner,
      helpfulness: resolveTwoPassCftWinner(
        unblindCftPick(firstAnswer.scores.helpfulness, aIsCand1),
        unblindCftPick(secondAnswer.scores.helpfulness, aIsCand2)
      ).winner,
      grounding: resolveTwoPassCftWinner(
        unblindCftPick(firstAnswer.scores.grounding, aIsCand1),
        unblindCftPick(secondAnswer.scores.grounding, aIsCand2)
      ).winner,
      groupTone: resolveTwoPassCftWinner(
        unblindCftPick(firstAnswer.scores.groupTone, aIsCand1),
        unblindCftPick(secondAnswer.scores.groupTone, aIsCand2)
      ).winner,
    },
    rationale: firstAnswer.rationale,
  };
}

function winnerToNumeric(winner: CftPairwiseWinner): number {
  if (winner === "candidate") return 1;
  if (winner === "tie") return 0.5;
  return 0;
}

export function parseCftBlindJudgeOutput(rawText: string): CftBlindPairwiseJudgeAnswer {
  const start = rawText.indexOf("{");
  const end = rawText.lastIndexOf("}");
  if (start === -1 || end === -1 || end < start) {
    throw new Error(
      `cft blind pairwise judge returned no JSON object: ${rawText.slice(0, 200)}`
    );
  }
  return CftBlindPairwiseJudgeAnswerSchema.parse(
    JSON.parse(rawText.slice(start, end + 1))
  );
}

function shadowBranchScore(
  payload: CftScenarioPayload,
  baseline: CftTriageObservation,
  candidate: CftTriageObservation
) {
  const baselineFlags = detectCftCommunicationHygieneFlags(baseline, payload);
  const candidateFlags = detectCftCommunicationHygieneFlags(candidate, payload);
  const flip = classifyCftShadowFlip(baseline, candidate);
  const baseFu = hasFollowUpCandidate(baseline) ? 1 : 0;
  const candFu = hasFollowUpCandidate(candidate) ? 1 : 0;
  const baselineValid = baseline.validationPassed ? 1 : 0;
  const candidateValid = candidate.validationPassed ? 1 : 0;
  const describe = (obs: CftTriageObservation, fu: number, flags: string[]) =>
    `${obs.layer}:${obs.communicationKind}(d=${obs.delegationCount},fu=${fu}${obs.validationPassed ? "" : ",invalid"}${flags.length ? `,hygiene=${flags.join("+")}` : ""})`;
  return {
    flip,
    score: {
      branches: 1,
      baselineIntervened: isActiveIntervention(baseline) ? 1 : 0,
      candidateIntervened: isActiveIntervention(candidate) ? 1 : 0,
      baselineReplied: baseline.communicationKind === "reply" ? 1 : 0,
      candidateReplied: candidate.communicationKind === "reply" ? 1 : 0,
      baselineDelegated: baseline.delegationCount > 0 ? 1 : 0,
      candidateDelegated: candidate.delegationCount > 0 ? 1 : 0,
      baselineFollowUp: baseFu,
      candidateFollowUp: candFu,
      newlyIntervened: flip === "newly_intervened" ? 1 : 0,
      newlySilenced: flip === "newly_silenced" ? 1 : 0,
      decisionChanged: isCftDecisionChange(flip) ? 1 : 0,
      copyChanged: flip === "same_action_copy_diff" ? 1 : 0,
      identical: flip === "identical" ? 1 : 0,
      baselineContractValid: baselineValid,
      candidateContractValid: candidateValid,
      candidateContractRegression: baselineValid === 1 && candidateValid === 0 ? 1 : 0,
      baselineHygieneClean: baselineValid === 1 && baselineFlags.length === 0 ? 1 : 0,
      candidateHygieneClean:
        candidateValid === 1 && candidateFlags.length === 0 ? 1 : 0,
      promptBytesDelta: candidate.promptBytes - baseline.promptBytes,
    },
    explanation: `flip=${flip}; baseline=${describe(baseline, baseFu, baselineFlags)} -> candidate=${describe(candidate, candFu, candidateFlags)}`,
  };
}

export const cftShadowDiffEvaluator = {
  name: "cft-shadow-diff" as const,
  version: "3" as const,
  evaluate(item, output) {
    const { baseline, candidate, variantBaseline, variantCandidate } = output.result;
    if (item.input.kind !== "counterfactual_pair") {
      const branch = shadowBranchScore(item.input.payload, baseline, candidate);
      return { score: branch.score, explanation: branch.explanation };
    }
    if (!variantBaseline || !variantCandidate) {
      throw new Error(
        `counterfactual_pair item ${item.id} is missing variant observations`
      );
    }
    const base = shadowBranchScore(item.input.base, baseline, candidate);
    const variant = shadowBranchScore(
      item.input.variant,
      variantBaseline,
      variantCandidate
    );
    const score = Object.fromEntries(
      Object.entries(base.score).map(([key, value]) => [
        key,
        value + variant.score[key as keyof typeof variant.score],
      ])
    ) as typeof base.score;
    return {
      score,
      explanation: `base: ${base.explanation} | variant: ${variant.explanation}`,
    };
  },
} satisfies Evaluator<CftTriageEvalItem, CftShadowRunResult, CftShadowEvalParams>;

/** Flips that need no blind judge: nothing to compare, or a contract failure the gate reports. */
function skipsCftBlindJudge(
  flip: CftShadowFlipCategory,
  judgeBothSilent: boolean
): boolean {
  return (
    flip === "identical" ||
    flip === "baseline_invalid_contract" ||
    flip === "candidate_invalid_contract" ||
    flip === "both_invalid_contract" ||
    (flip === "both_silent_no_delegation" && !judgeBothSilent)
  );
}

/**
 * Blind-judges every shadow branch (both branches of a `counterfactual_pair`) whose
 * outputs differ, and averages the judged branches.
 */
export async function judgeCftShadowBranches(options: {
  item: CftTriageEvalItem;
  result: CftShadowRunResult;
  judgeBothSilent: boolean;
  swapPasses: boolean;
  runJudge: CftBlindJudgeRunner;
}) {
  const { item, result } = options;
  const branches: {
    judgeId: string;
    label: string;
    payload: CftScenarioPayload;
    baseline: CftTriageObservation;
    candidate: CftTriageObservation;
  }[] =
    item.input.kind === "counterfactual_pair"
      ? [
          {
            judgeId: item.id,
            label: "base",
            payload: item.input.base,
            baseline: result.baseline,
            candidate: result.candidate,
          },
        ]
      : [
          {
            judgeId: item.id,
            label: "item",
            payload: item.input.payload,
            baseline: result.baseline,
            candidate: result.candidate,
          },
        ];
  if (item.input.kind === "counterfactual_pair") {
    if (!result.variantBaseline || !result.variantCandidate) {
      throw new Error(
        `counterfactual_pair item ${item.id} is missing variant observations`
      );
    }
    branches.push({
      judgeId: `${item.id}:variant`,
      label: "variant",
      payload: item.input.variant,
      baseline: result.variantBaseline,
      candidate: result.variantCandidate,
    });
  }

  const judged: Awaited<ReturnType<typeof runCftPositionDebiasedJudge>>[] = [];
  const notes: string[] = [];
  for (const branch of branches) {
    const flip = classifyCftShadowFlip(branch.baseline, branch.candidate);
    if (skipsCftBlindJudge(flip, options.judgeBothSilent)) {
      notes.push(`${branch.label}: ${flip}: skipped blind judge`);
      continue;
    }
    const verdict = await runCftPositionDebiasedJudge({
      itemId: branch.judgeId,
      payload: branch.payload,
      baseline: branch.baseline,
      candidate: branch.candidate,
      swapPasses: options.swapPasses,
      runJudge: options.runJudge,
    });
    judged.push(verdict);
    notes.push(
      `${branch.label}: winner=${verdict.winner} consistent=${verdict.consistent}: ${verdict.rationale}`
    );
  }

  const avg = (pick: (v: (typeof judged)[number]) => number) =>
    judged.length === 0 ? 0.5 : mean(judged.map(pick));
  const count = (winner: CftPairwiseWinner) =>
    judged.filter((v) => v.winner === winner).length;
  return {
    score: {
      judged: judged.length,
      candidateWins: count("candidate"),
      baselineWins: count("baseline"),
      ties: count("tie"),
      candidateWin: avg((v) => winnerToNumeric(v.winner)),
      swapConsistent:
        judged.length === 0 ? 1 : mean(judged.map((v) => (v.consistent ? 1 : 0))),
      restraintWin: avg((v) => winnerToNumeric(v.dimensions.restraint)),
      helpfulnessWin: avg((v) => winnerToNumeric(v.dimensions.helpfulness)),
      groundingWin: avg((v) => winnerToNumeric(v.dimensions.grounding)),
      groupToneWin: avg((v) => winnerToNumeric(v.dimensions.groupTone)),
    },
    explanation: notes.join(" | "),
  };
}

export const cftBlindPairwiseJudgeEvaluator = {
  name: "cft-blind-pairwise-judge" as const,
  version: "3" as const,
  async evaluate(item, output, context) {
    const adapter = new CodexCliAdapter({
      ...context.adapterConfig.codex,
      ...(context.params.judgeModel ? { model: context.params.judgeModel } : {}),
    });
    return judgeCftShadowBranches({
      item,
      result: output.result,
      judgeBothSilent: context.params.judgeBothSilent,
      swapPasses: context.params.swapPasses,
      async runJudge(task) {
        const res = await adapter.runTask({ task });
        if (res.exitCode !== 0) {
          throw new Error(
            res.codexErrorMessage ??
              `cft blind pairwise judge exited with code ${res.exitCode}`
          );
        }
        return parseCftBlindJudgeOutput(res.finalAnswer);
      },
    });
  },
} satisfies Evaluator<
  CftTriageEvalItem,
  CftShadowRunResult,
  CftShadowEvalParams,
  { codex: CodexAdapterConfig }
>;

export type CftShadowEvaluators = readonly [
  typeof cftShadowDiffEvaluator,
  typeof cftBlindPairwiseJudgeEvaluator,
];

export const cftShadowAggregator = {
  version: "5",
  aggregate(results: AggregationResults<CftShadowEvaluators>) {
    const diffs = results["cft-shadow-diff"] ?? [];
    const pairwise = (results["cft-blind-pairwise-judge"] ?? []).filter(
      (entry) => entry.score.judged > 0
    );

    const judgedTotal = pairwise.reduce((total, e) => total + e.score.judged, 0);
    const judgedRate = (pick: (score: (typeof pairwise)[number]["score"]) => number) =>
      judgedTotal === 0
        ? 0
        : pairwise.reduce((total, e) => total + pick(e.score) * e.score.judged, 0) /
          judgedTotal;
    const candidateWins = pairwise.reduce(
      (total, e) => total + e.score.candidateWins,
      0
    );
    const baselineWins = pairwise.reduce((total, e) => total + e.score.baselineWins, 0);
    const ties = pairwise.reduce((total, e) => total + e.score.ties, 0);
    const decisive = candidateWins + baselineWins;
    const sum = (pick: (score: (typeof diffs)[number]["score"]) => number) =>
      diffs.reduce((total, e) => total + pick(e.score), 0);
    const branches = sum((d) => d.branches);

    return {
      totalItems: diffs.length,
      totalBranches: sum((d) => d.branches),
      baselineIntervenedCount: sum((d) => d.baselineIntervened),
      candidateIntervenedCount: sum((d) => d.candidateIntervened),
      baselineRepliedCount: sum((d) => d.baselineReplied),
      candidateRepliedCount: sum((d) => d.candidateReplied),
      baselineDelegatedCount: sum((d) => d.baselineDelegated),
      candidateDelegatedCount: sum((d) => d.candidateDelegated),
      baselineFollowUpCount: sum((d) => d.baselineFollowUp),
      candidateFollowUpCount: sum((d) => d.candidateFollowUp),
      newlyIntervenedCount: sum((d) => d.newlyIntervened),
      newlySilencedCount: sum((d) => d.newlySilenced),
      decisionChangedCount: sum((d) => d.decisionChanged),
      copyOnlyChangedCount: sum((d) => d.copyChanged),
      identicalCount: sum((d) => d.identical),
      candidateContractInvalidCount: branches - sum((d) => d.candidateContractValid),
      candidateContractRegressionCount: sum((d) => d.candidateContractRegression),
      ...(branches > 0
        ? {
            baselineContractValidRate: ratio(
              sum((d) => d.baselineContractValid),
              branches
            ),
            candidateContractValidRate: ratio(
              sum((d) => d.candidateContractValid),
              branches
            ),
            baselineHygieneCleanRate: ratio(
              sum((d) => d.baselineHygieneClean),
              branches
            ),
            candidateHygieneCleanRate: ratio(
              sum((d) => d.candidateHygieneClean),
              branches
            ),
            avgPromptBytesDelta: Math.round(sum((d) => d.promptBytesDelta) / branches),
          }
        : {}),
      judgedPairs: judgedTotal,
      candidateWins,
      baselineWins,
      ties,
      blindPairwiseWinRate: Number(
        judgedRate((score) => score.candidateWin).toFixed(4)
      ),
      blindPairwiseWinRateExclTies: Number(
        (decisive > 0 ? candidateWins / decisive : 0.5).toFixed(4)
      ),
      blindSwapConsistencyRate: Number(
        judgedRate((score) => score.swapConsistent).toFixed(4)
      ),
      restraintWinRate: Number(judgedRate((score) => score.restraintWin).toFixed(4)),
      helpfulnessWinRate: Number(
        judgedRate((score) => score.helpfulnessWin).toFixed(4)
      ),
      groundingWinRate: Number(judgedRate((score) => score.groundingWin).toFixed(4)),
      groupToneWinRate: Number(judgedRate((score) => score.groupToneWin).toFixed(4)),
    };
  },
};

export interface CftReleaseGateResult {
  passed: boolean;
  failures: string[];
}

/** Hard release gate for a shadow diff: the candidate may not break the decision contract. */
export function evaluateCftShadowReleaseGate(summary: {
  totalBranches: number;
  candidateContractInvalidCount: number;
  candidateContractRegressionCount: number;
}): CftReleaseGateResult {
  const failures: string[] = [];
  if (summary.totalBranches <= 0) {
    failures.push(`totalBranches=${summary.totalBranches} (must be > 0)`);
  }
  if (summary.candidateContractInvalidCount !== 0) {
    failures.push(
      `candidateContractInvalidCount=${summary.candidateContractInvalidCount} (must be 0)`
    );
  }
  if (summary.candidateContractRegressionCount !== 0) {
    failures.push(
      `candidateContractRegressionCount=${summary.candidateContractRegressionCount} (must be 0)`
    );
  }
  return { passed: failures.length === 0, failures };
}

/**
 * Release gate for one revision: a non-empty run where every decision branch is
 * contract-valid, plus optional restraint and recall thresholds. It reads the exact
 * branch counts, not the rounded rates. A threshold without labeled branches fails.
 */
export function evaluateCftTriageReleaseGate(
  summary: {
    totalItems: number;
    contractInvalidCount: number;
    mustStaySilentBranchCount?: number;
    falseInterventionCount?: number;
    mustActBranchCount?: number;
    helpHitCount?: number;
  },
  thresholds: { maxFalseInterventionRate?: number; minHelpRecall?: number } = {}
): CftReleaseGateResult {
  const failures: string[] = [];
  if (summary.totalItems <= 0) {
    failures.push(`totalItems=${summary.totalItems} (must be > 0)`);
  }
  if (summary.contractInvalidCount !== 0) {
    failures.push(`contractInvalidCount=${summary.contractInvalidCount} (must be 0)`);
  }
  const checkRate = (
    name: string,
    numerator: number | undefined,
    denominator: number | undefined,
    missing: string,
    fails: (rate: number) => boolean,
    bound: string
  ) => {
    if (denominator === undefined || denominator <= 0 || numerator === undefined) {
      failures.push(`${name} is missing (${missing})`);
    } else if (numerator < 0 || numerator > denominator) {
      failures.push(`${name}=${numerator}/${denominator} is not a valid count`);
    } else if (fails(numerator / denominator)) {
      failures.push(`${name}=${numerator}/${denominator} (${bound})`);
    }
  };
  const maxFalse = thresholds.maxFalseInterventionRate;
  if (maxFalse !== undefined) {
    checkRate(
      "falseInterventionRate",
      summary.falseInterventionCount,
      summary.mustStaySilentBranchCount,
      "no mustStaySilent branches",
      (rate) => rate > maxFalse,
      `max ${maxFalse}`
    );
  }
  const minRecall = thresholds.minHelpRecall;
  if (minRecall !== undefined) {
    checkRate(
      "helpRecall",
      summary.helpHitCount,
      summary.mustActBranchCount,
      "no mustAct branches",
      (rate) => rate < minRecall,
      `min ${minRecall}`
    );
  }
  return { passed: failures.length === 0, failures };
}
