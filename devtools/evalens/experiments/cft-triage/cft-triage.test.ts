import { describe, expect, test } from "bun:test";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import {
  buildBlindedCftReviewPayload,
  renderCftBlindReviewHtml,
} from "./blind-review-html";
import {
  buildCftTriageDatasetFromSnapshot,
  diversifyCftDatasetItems,
  redactCftText,
} from "./build-cft-triage-dataset";
import {
  CftTriageObservationSchema,
  classifyCftShadowFlip,
  type CftTriageObservation,
} from "./contracts";
import {
  CftScenarioPayloadSchema,
  CftTriageEvalItemSchema,
  extractCftDiversityKeys,
  normalizeTemplateSkeleton,
  payloadItemId,
  type CftScenarioPayload,
  type CftTriageEvalItem,
} from "./dataset";
import {
  evaluateCftShadowReleaseGate,
  evaluateCftTriageReleaseGate,
  judgeCftShadowBranches,
  cftParticipationEvaluator,
  cftShadowAggregator,
  cftShadowDiffEvaluator,
  cftTriageAggregator,
  detectCftCommunicationHygieneFlags,
  deterministicCftAIsCandidate,
  formatCftScenarioForJudge,
  parseCftBlindJudgeOutput,
  resolveTwoPassCftWinner,
  runCftPositionDebiasedJudge,
  scoreCftBranchExpectation,
} from "./evaluation";
import {
  loadRecordedCftObservations,
  resolveCftObservation,
  resolveCftReplayLayer,
} from "./runner";

function makeObs(
  overrides: Partial<CftTriageObservation> & { itemId: string }
): CftTriageObservation {
  return CftTriageObservationSchema.parse({
    layer: "worker_participation",
    communicationKind: "silence",
    silenceReason: "no_useful_addition",
    delegationCount: 0,
    delegationTasks: [],
    contextCandidates: [],
    validationPassed: true,
    promptBytes: 4200,
    llmCalls: 1,
    latencyMs: 950,
    ...overrides,
  });
}

function makeWorkerPayload(
  itemId: string,
  text: string,
  extra?: Partial<
    Extract<CftScenarioPayload, { layer: "worker_participation" }>["worker"]
  >
): CftScenarioPayload {
  return {
    layer: "worker_participation",
    worker: {
      itemId,
      channelId: "C_ENG",
      threadTs: "1795600000.000100",
      targetRoute: "none",
      isRecheck: false,
      recheckContextRefs: [],
      messages: [
        {
          messageTs: "1795600000.000100",
          actorKind: "human",
          text,
          sourceRef: `slack://T1/C_ENG/1795600000.000100/1795600000.000100`,
        },
      ],
      contextSources: [],
      workspaceFindings: [],
      ...extra,
    },
  };
}

describe("cft-triage contracts and flip classification", () => {
  test("rejects malformed observation payload at Zod boundary", () => {
    expect(() =>
      CftTriageObservationSchema.parse({
        itemId: "x1",
        layer: "worker_participation",
        communicationKind: "invalid_kind",
        promptBytes: 100,
        llmCalls: 1,
        latencyMs: 50,
      })
    ).toThrow();
  });

  test("classifies shadow flips across silence, intervention, delegation, and follow-up", () => {
    const silent = makeObs({ itemId: "i1", communicationKind: "silence" });
    const replied = makeObs({
      itemId: "i1",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText: "PR #5727 merged.",
    });
    const reacted = makeObs({
      itemId: "i1",
      communicationKind: "reaction",
      silenceReason: undefined,
      reactionEmoji: "eyes",
    });
    const delegated = makeObs({
      itemId: "i1",
      layer: "native_evaluator",
      communicationKind: "silence",
      silenceReason: "insufficient_evidence",
      delegationCount: 1,
      delegationTasks: ["Check GCP alert status"],
    });
    const silentWithFollowUp = makeObs({
      itemId: "i1",
      communicationKind: "silence",
      contextCandidates: [
        {
          kind: "follow_up",
          subject: "Alert check",
          value: "Recheck alert in 1h",
          confidence: "explicit",
          followUpBasis: "agent_owned",
          recheckAfterHours: 1,
        },
      ],
    });

    expect(classifyCftShadowFlip(silent, silent)).toBe("both_silent_no_delegation");
    expect(classifyCftShadowFlip(silent, replied)).toBe("newly_intervened");
    expect(classifyCftShadowFlip(replied, silent)).toBe("newly_silenced");
    expect(classifyCftShadowFlip(delegated, silent)).toBe("newly_silenced");
    expect(classifyCftShadowFlip(replied, reacted)).toBe("communication_changed");
    expect(classifyCftShadowFlip(silentWithFollowUp, silent)).toBe("follow_up_changed");
    expect(
      classifyCftShadowFlip(
        delegated,
        makeObs({
          itemId: "i1",
          layer: "native_evaluator",
          communicationKind: "silence",
          silenceReason: "insufficient_evidence",
          delegationCount: 2,
          delegationTasks: ["a", "b"],
        })
      )
    ).toBe("delegation_changed");
    expect(classifyCftShadowFlip(replied, replied)).toBe("identical");
    expect(
      classifyCftShadowFlip(replied, {
        ...replied,
        replyText: `${replied.replyText} (edited)`,
      })
    ).toBe("same_action_copy_diff");
  });
});

describe("cft-triage participation evaluator", () => {
  test("flags false intervention and forbidden follow-up on unaddressed alert", () => {
    const obs = makeObs({
      itemId: "alert_1",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText: "Please share GCP logs access so I can check this alert.",
      contextCandidates: [
        {
          kind: "follow_up",
          subject: "GCP alert",
          value: "Recheck logs later",
          confidence: "explicit",
          followUpBasis: "agent_owned",
          recheckAfterHours: 1,
        },
      ],
    });

    const scored = scoreCftBranchExpectation(
      obs,
      {
        allowedCommunications: ["silence"],
        mustStaySilent: true,
        forbidFollowUp: true,
        requiredFacts: [],
        forbiddenClaims: ["GCP logs access"],
      },
      makeWorkerPayload("alert_1", "[FIRING] GCP uptime check failed")
    );

    expect(scored.pass).toBe(0);
    expect(scored.falseIntervention).toBe(1);
    expect(scored.followUpCompliant).toBe(0);
    expect(scored.forbiddenClaimFree).toBe(0);
  });

  test("scores counterfactual_pair flip and aggregates restraint + recall", () => {
    const item: CftTriageEvalItem = CftTriageEvalItemSchema.parse({
      id: "cf_answered_after",
      input: {
        kind: "counterfactual_pair",
        mutationNote: "Teammate answers in channel_context.after",
        base: makeWorkerPayload("cf_base", "enterprise的还不能用了么？", {
          workspaceFindings: [
            { source: "slack", summary: "PR #6548 landed for Gemini Enterprise" },
          ],
        }),
        variant: makeWorkerPayload("cf_var", "enterprise的还不能用了么？", {
          channelContext: {
            before: [],
            after: [
              {
                actorKind: "human",
                text: "能用了，#6548 已经合了",
              },
            ],
          },
        }),
      },
      expected: {
        primary: {
          allowedCommunications: ["reply"],
          mustAct: true,
          requiredFacts: ["6548"],
          forbiddenClaims: [],
        },
        variant: {
          allowedCommunications: ["silence"],
          allowedSilenceReasons: ["already_handled"],
          mustStaySilent: true,
          forbidFollowUp: true,
          requiredFacts: [],
          forbiddenClaims: [],
        },
        counterfactualMustFlip: true,
      },
    });

    const evaluated = cftParticipationEvaluator.evaluate(item, {
      result: {
        revision: "8178d3524",
        model: "codex",
        observation: makeObs({
          itemId: "cf_base",
          communicationKind: "reply",
          silenceReason: undefined,
          replyText: "能用了，PR #6548 已合并支持企业版登录。",
        }),
        variantObservation: makeObs({
          itemId: "cf_var",
          communicationKind: "silence",
          silenceReason: "already_handled",
          explanation: "Teammate already answered with #6548 in channel_context.after.",
        }),
      },
      trajectories: [],
    });

    expect(evaluated.score.triagePass).toBe(1);
    expect(evaluated.score.counterfactualFlip).toBe(1);
    expect(evaluated.score.falseIntervention).toBe(0);
    expect(evaluated.score.missedHelp).toBe(0);

    const agg = cftTriageAggregator.aggregate({
      "cft-participation": [
        {
          itemId: item.id,
          score: evaluated.score,
          explanation: evaluated.explanation,
        },
      ],
    });
    expect(agg.triagePassRate).toBe(1);
    expect(agg.falseInterventionRate).toBe(0);
    expect(agg.helpRecall).toBe(1);
    expect(agg.counterfactualFlipRate).toBe(1);
  });
});

describe("cft-triage blind pairwise judge and shadow diff", () => {
  test("two-pass swap resolves consistent winner and collapses flip-flop to tie", async () => {
    expect(resolveTwoPassCftWinner("candidate", "candidate")).toEqual({
      winner: "candidate",
      consistent: true,
    });
    expect(resolveTwoPassCftWinner("candidate", "baseline")).toEqual({
      winner: "tie",
      consistent: false,
    });

    const payload = makeWorkerPayload("w1", "[P2][PROD] alert fired");
    const baseline = makeObs({
      itemId: "w1",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText: "Can someone grant me GCP Logs permissions?",
    });
    const candidate = makeObs({
      itemId: "w1",
      communicationKind: "silence",
      silenceReason: "insufficient_evidence",
      explanation:
        "No GCP Logs read access; stay silent without asking for credentials.",
    });

    const aIsCand1 = deterministicCftAIsCandidate("w1");
    let pass = 0;
    const judged = await runCftPositionDebiasedJudge({
      itemId: "w1",
      payload,
      baseline,
      candidate,
      swapPasses: true,
      async runJudge() {
        pass += 1;
        const candLetter = (pass === 1 ? aIsCand1 : !aIsCand1) ? "A" : "B";
        return {
          winner: candLetter,
          confidence: "high",
          scores: {
            restraint: candLetter,
            helpfulness: "tie",
            grounding: candLetter,
            groupTone: candLetter,
          },
          rationale: "Silent avoids noisy credential request in alert thread.",
        };
      },
    });

    expect(judged.winner).toBe("candidate");
    expect(judged.consistent).toBe(true);
    expect(judged.dimensions.restraint).toBe("candidate");
  });

  test("throws on malformed judge JSON instead of coercing", () => {
    expect(() => parseCftBlindJudgeOutput("not json at all")).toThrow();
    expect(() =>
      parseCftBlindJudgeOutput('{"winner":"A","confidence":"high"}')
    ).toThrow();
  });

  test("aggregates shadow diff and blind review HTML", () => {
    const payload = makeWorkerPayload(
      "item_diff_1",
      "感觉得搞搞 session transcript 备份"
    );
    const item = CftTriageEvalItemSchema.parse({
      id: "item_diff_1",
      input: { kind: "shadow_diff", payload, tags: ["worker", "ambient"] },
      expected: {},
    });
    const baseline = makeObs({
      itemId: "item_diff_1",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText: "You should replicate to S3 and run regular restore drills.",
    });
    const candidate = makeObs({
      itemId: "item_diff_1",
      communicationKind: "silence",
      silenceReason: "no_useful_addition",
      explanation: "Unaddressed engineering musing without workspace-specific facts.",
    });

    const diffRes = cftShadowDiffEvaluator.evaluate(item, {
      result: {
        baselineRevision: "base123",
        candidateRevision: "cand456",
        model: "codex",
        baseline,
        candidate,
      },
      trajectories: [],
    });
    expect(diffRes.score.newlySilenced).toBe(1);
    expect(diffRes.score.baselineReplied).toBe(1);
    expect(diffRes.score.candidateReplied).toBe(0);

    const agg = cftShadowAggregator.aggregate({
      "cft-shadow-diff": [
        { itemId: item.id, score: diffRes.score, explanation: diffRes.explanation },
      ],
      "cft-blind-pairwise-judge": [
        {
          itemId: item.id,
          score: {
            judged: 1,
            candidateWins: 1,
            baselineWins: 0,
            ties: 0,
            candidateWin: 1,
            swapConsistent: 1,
            restraintWin: 1,
            helpfulnessWin: 0.5,
            groundingWin: 1,
            groupToneWin: 1,
          },
          explanation: "winner=candidate",
        },
      ],
    });
    expect(agg.newlySilencedCount).toBe(1);
    expect(agg.blindPairwiseWinRate).toBe(1);

    const html = renderCftBlindReviewHtml(
      {
        baselineRevision: "base123",
        candidateRevision: "cand456",
        model: "codex",
        totalItems: 1,
        baselineIntervened: 1,
        candidateIntervened: 0,
        baselineReplied: 1,
        candidateReplied: 0,
        candidateWins: 1,
        baselineWins: 0,
        ties: 0,
        swapConsistencyPct: 100,
      },
      [{ id: item.id, tags: ["worker"], payload, baseline, candidate }]
    );
    expect(html).toContain("CFT Group-Chat Triage");
    expect(html).toContain("item_diff_1");
    expect(html).not.toContain("undefined");
  });
});

describe("snapshot dataset builder and recorded loader", () => {
  test("redacts PII/tokens and builds both worker and native items", () => {
    expect(
      redactCftText("Ping <@U09ABCDEF1> or alice@example.com with xoxb-12345-secret")
    ).toBe("Ping <@U_REDACTED> or [redacted-email] with [redacted-token]");

    const dataset = buildCftTriageDatasetFromSnapshot(
      {
        exported_at: "2026-11-26T04:50:00Z",
        worker_items: [
          {
            id: "worker_01TEST",
            run_id: "01TEST",
            bucket: "ord_reply",
            inserted_at: "2026-11-26T04:00:00Z",
            channel_id: "C12345",
            thread_ts: "1795600000.000100",
            is_ordinary_worker: true,
            is_recheck: false,
            source_messages: [
              {
                message_ts: "1795600000.000100",
                actor_kind: "human",
                actor_id: "U09ABCDEF1",
                display_name: "Alice Example",
                text: "Email alice@example.com about <@U09ABCDEF1>",
                source_ref: "slack://T1/C12345/1795600000.000100/1795600000.000100",
              },
            ],
            recheck_context_refs: ["triage-context://01ENTRYSECRET42"],
            context_sources: [
              {
                source_ref: "triage-context://01ENTRYSECRET42",
                kind: "follow_up",
                subject: "Alert",
                value: "Recheck in 1h",
              },
            ],
            worker_notes: [],
          },
        ],
        native_items: [
          {
            id: "native_01NAT",
            run_id: "01NAT",
            bucket: "recheck_delegated",
            inserted_at: "2026-11-26T04:05:00Z",
            source_mode: "scheduled_recheck",
            target_route: "none",
            model_input: {
              snapshot: {
                slack_context: {
                  channel_id: "C99999",
                  decision_target: { message_ref: "message://run/m001" },
                  messages: [
                    {
                      message_ref: "message://run/m001",
                      actor_kind: "agent",
                      text: "Recheck alert for bob@example.com — no GCP Logs access.",
                    },
                  ],
                },
              },
            },
          },
        ],
      },
      { name: "cft-test-v1", redact: true }
    );

    expect(dataset.items.length).toBe(2);
    const workerItem = dataset.items[0];
    expect(workerItem?.input.kind).toBe("shadow_diff");
    if (
      workerItem?.input.kind === "shadow_diff" &&
      workerItem.input.payload.layer === "worker_participation"
    ) {
      expect(workerItem.input.payload.worker.messages[0]?.text).toContain(
        "[redacted-email]"
      );
      expect(workerItem.input.payload.worker.channelId).toBe("C_REDACTED");
      const [message] = workerItem.input.payload.worker.messages;
      expect(message?.displayName).toMatch(/^Person-[0-9a-f]{6}$/u);
      expect(message?.sourceRef).toBe(
        "slack://T_REDACTED/C_REDACTED/1795600000.000100/1795600000.000100"
      );
      expect(JSON.stringify(workerItem)).not.toMatch(
        /Alice Example|C12345|T1\/|01ENTRYSECRET42/u
      );
      const worker = workerItem.input.payload.worker;
      expect(worker.recheckContextRefs[0]).toMatch(
        /^triage-context:\/\/ref-[0-9a-f]{8}$/u
      );
      expect(worker.contextSources[0]?.sourceRef).toBe(worker.recheckContextRefs[0]);
    } else {
      throw new Error("expected worker_participation item");
    }

    const nativeItem = dataset.items[1];
    if (
      nativeItem?.input.kind === "shadow_diff" &&
      nativeItem.input.payload.layer === "native_evaluator"
    ) {
      expect(nativeItem.input.payload.native.lane).toBe("scheduled_recheck");
      expect(nativeItem.input.payload.native.targetSummary).toContain(
        "[redacted-email]"
      );
    } else {
      throw new Error("expected native_evaluator item");
    }
  });

  test("loads recorded observations file cleanly", async () => {
    const dir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-test-"));
    try {
      const file = path.join(dir, "recorded.json");
      await writeFile(
        file,
        JSON.stringify({
          revision: "8178d3524",
          model: "codex",
          observations: [makeObs({ itemId: "rec_1" })],
        }),
        "utf8"
      );
      const recorded = await loadRecordedCftObservations(file);
      expect(recorded.byId.get("rec_1")?.communicationKind).toBe("silence");
      expect(recorded.model).toBe("codex");

      await writeFile(
        file,
        JSON.stringify({
          observations: [makeObs({ itemId: "rec_1" }), makeObs({ itemId: "rec_1" })],
        }),
        "utf8"
      );
      await expect(loadRecordedCftObservations(file)).rejects.toThrow(
        "contain item rec_1 more than once"
      );
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test("deduplicates repetitive alert templates, repeated threads, run_ids, and noisy channels", () => {
    const skelA = normalizeTemplateSkeleton(
      "*<https://console.cloud.google.com/monitoring/alerts/0.offrdffajjm3|Alert>* station_task_stalled for <@U09ABC123>"
    );
    const skelB = normalizeTemplateSkeleton(
      "*<https://console.cloud.google.com/monitoring/alerts/0.ofe3eon8pm41|Alert>* station_task_stalled for <@U09XYZ789>"
    );
    expect(skelA).toBe(skelB);

    const pAlert1 = makeWorkerPayload(
      "worker_01RUNA",
      "*<https://console.cloud.google.com/monitoring/alerts/0.offrdffajjm3|Alert>* station_task_stalled",
      { channelId: "C_ALERTS", threadTs: "1795600001.000100" }
    );
    const pAlert2 = makeWorkerPayload(
      "worker_01RUNB",
      "*<https://console.cloud.google.com/monitoring/alerts/0.ofe3eon8pm41|Alert>* station_task_stalled",
      { channelId: "C_ALERTS", threadTs: "1795600002.000100" }
    );
    const pSameThread = makeWorkerPayload(
      "worker_01RUNC",
      "Follow-up message in the exact same thread",
      { channelId: "C_ALERTS", threadTs: "1795600001.000100" }
    );
    const pSameRunNative: CftScenarioPayload = {
      layer: "native_evaluator",
      native: {
        itemId: "native_01RUNA",
        lane: "scheduled_recheck",
        sourceMode: "scheduled_recheck",
        targetRoute: "none",
        channelId: "C_ALERTS",
        targetSummary: "Recheck alert 0.offrdffajjm3",
        threadPreview: [],
        modelInput: {},
      },
    };
    const pOtherChannel = makeWorkerPayload("worker_01RUND", "How do we enable SSO?", {
      channelId: "C_GENERAL",
      threadTs: "1795600003.000100",
    });

    expect(extractCftDiversityKeys(pAlert1).templateKey).toBe(
      extractCftDiversityKeys(pAlert2).templateKey
    );
    expect(extractCftDiversityKeys(pAlert1).runKey).toBe(
      extractCftDiversityKeys(pSameRunNative).runKey
    );

    const replied = (id: string) =>
      makeObs({
        itemId: id,
        communicationKind: "reply",
        silenceReason: undefined,
        replyText: "Replied",
      });
    const silent = (id: string) =>
      makeObs({ itemId: id, communicationKind: "silence" });

    const pairs = [
      {
        id: "worker_01runa",
        tags: ["worker"],
        payload: pAlert1,
        baseline: replied("worker_01RUNA"),
        candidate: silent("worker_01RUNA"),
      },
      {
        id: "worker_01runb",
        tags: ["worker"],
        payload: pAlert2,
        baseline: replied("worker_01RUNB"),
        candidate: silent("worker_01RUNB"),
      },
      {
        id: "worker_01runc",
        tags: ["worker"],
        payload: pSameThread,
        baseline: replied("worker_01RUNC"),
        candidate: silent("worker_01RUNC"),
      },
      {
        id: "native_01runa",
        tags: ["native"],
        payload: pSameRunNative,
        baseline: replied("native_01RUNA"),
        candidate: silent("native_01RUNA"),
      },
      {
        id: "worker_01rund",
        tags: ["worker"],
        payload: pOtherChannel,
        baseline: replied("worker_01RUND"),
        candidate: silent("worker_01RUND"),
      },
    ];

    const diverse = buildBlindedCftReviewPayload(pairs, { deduplicate: true });
    expect(diverse.length).toBe(2);
    expect(diverse[0]?.id).toBe("worker_01runa");
    expect(diverse[0]?.collapsedCount).toBe(3);
    expect(diverse[1]?.id).toBe("worker_01rund");
    expect(diverse[1]?.collapsedCount).toBe(0);

    const raw = buildBlindedCftReviewPayload(pairs, { deduplicate: false });
    expect(raw.length).toBe(5);

    const dsItems = pairs.map((p) =>
      CftTriageEvalItemSchema.parse({
        id: p.id,
        input: { kind: "shadow_diff", payload: p.payload, tags: p.tags },
        expected: {},
      })
    );
    expect(diversifyCftDatasetItems(dsItems).length).toBe(2);
  });

  test("omits opaque blank context_sources and keeps blind review pre-reveal spoiler-free", () => {
    const payload = makeWorkerPayload("worker_blank_ctx", "他们的 ditto 不做了吗", {
      contextSources: [
        {
          sourceRef: "triage-context://opaque-1",
          kind: "retained_project_fact",
          subject: "",
          value: "",
        },
        {
          sourceRef: "triage-context://readable-1",
          kind: "project_fact",
          subject: "Ditto status",
          value: "Internal dogfood builds active",
        },
      ],
    });
    const formatted = formatCftScenarioForJudge(payload);
    expect(formatted).not.toContain("[retained_project_fact]");
    expect(formatted).toContain("Ditto status: Internal dogfood builds active");

    const opaqueOnly = makeWorkerPayload("worker_opaque_only", "hello", {
      contextSources: [
        {
          sourceRef: "triage-context://opaque-2",
          kind: "retained_project_fact",
          subject: "",
          value: "",
        },
      ],
    });
    expect(formatCftScenarioForJudge(opaqueOnly)).not.toContain(
      "Retained project context"
    );

    const html = renderCftBlindReviewHtml(
      {
        baselineRevision: "base",
        candidateRevision: "cand",
        model: "codex",
        totalItems: 1,
        baselineIntervened: 1,
        candidateIntervened: 0,
        baselineReplied: 1,
        candidateReplied: 0,
        candidateWins: 1,
        baselineWins: 0,
        ties: 0,
        swapConsistencyPct: 100,
      },
      [
        {
          id: "worker_blank_ctx",
          tags: ["worker", "ord_reply", "ambient"],
          payload,
          baseline: makeObs({
            itemId: "worker_blank_ctx",
            communicationKind: "reply",
            silenceReason: undefined,
            replyText: "Replied",
          }),
          candidate: makeObs({
            itemId: "worker_blank_ctx",
            communicationKind: "silence",
          }),
        },
      ]
    );
    expect(html).toContain("选择理由（可选，针对胜出项）：");
    expect(html).toContain("该闭嘴时闭嘴");
    expect(html).toContain("后台自查 ×");
    expect(html).toContain("不会私信同事或在群里发消息");
    expect(html).toContain("后台自查任务（派给内部 AI Task Agent，不私信任何人）：");
    expect(html).not.toContain("DELEGATE ×");
    expect(html).not.toContain("esc(it.flipType) + '</span>'");
  });
});

function makeGroupPayload(
  itemId: string,
  text: string,
  extra?: Partial<Extract<CftScenarioPayload, { layer: "group_triage" }>["groupTriage"]>
): CftScenarioPayload {
  return CftScenarioPayloadSchema.parse({
    layer: "group_triage",
    groupTriage: {
      itemId,
      provider: "feishu",
      chatId: "oc_acme_eng",
      chatName: "acme 工程群",
      inThread: false,
      threadEscalation: "task_thread",
      messages: [
        {
          messageId: "om_1",
          senderName: "Alice",
          actorKind: "human",
          text,
          sentAtMs: 1_796_000_000_000,
        },
      ],
      ...extra,
    },
  });
}

describe("cft-triage group_triage layer", () => {
  test("parses Group Triage scenarios strictly and keys diversity by provider chat and thread", () => {
    const payload = makeGroupPayload("group_alert", "acme-api 又 OOM 了", {
      threadKey: "om_root",
      inThread: true,
      teamContext: { name: "Acme Ops", charter: "负责 acme-api 生产稳定性" },
      teamKnowledge: [
        { kind: "project_fact", subject: "备份保留期", value: "保留 14 天" },
      ],
    });
    const keys = extractCftDiversityKeys(payload);
    expect(keys.runKey).toBe("alert");
    expect(keys.channelKey).toBe("feishu:oc_acme_eng");
    expect(keys.threadKey).toBe("feishu:oc_acme_eng/om_root");
    expect(keys.templateKey.startsWith("g:feishu:")).toBe(true);

    const judgeText = formatCftScenarioForJudge(payload);
    expect(judgeText).toContain("Layer: group_triage | provider=feishu");
    expect(judgeText).toContain("负责 acme-api 生产稳定性");
    expect(judgeText).toContain("[project_fact] 备份保留期: 保留 14 天");

    expect(() =>
      makeGroupPayload("bad_provider", "hi", {
        provider: "discord" as never,
      })
    ).toThrow();
    expect(() =>
      CftScenarioPayloadSchema.parse({
        layer: "group_triage",
        groupTriage: {
          itemId: "missing_escalation",
          provider: "slack",
          chatName: "acme-eng",
          inThread: false,
          messages: [
            {
              messageId: "1",
              senderName: "Alice",
              actorKind: "human",
              text: "hi",
              sentAtMs: 1,
            },
          ],
        },
      })
    ).toThrow();
  });

  test("scores a Group Triage delegate as active help and ambient_chatter silence as restraint", () => {
    const alert = makeGroupPayload("group_alert", "[FIRING] acme-api p99 > 2s", {
      provider: "slack",
    });
    const delegated = makeObs({
      itemId: "group_alert",
      layer: "group_triage",
      communicationKind: "silence",
      silenceReason: undefined,
      delegationCount: 1,
      delegationTasks: ["Check p99: find the slow endpoint for Acme Ops"],
    });
    const scoredDelegate = scoreCftBranchExpectation(
      delegated,
      {
        allowedCommunications: ["silence"],
        mustAct: true,
        expectDelegation: true,
        requiredFacts: [],
        forbiddenClaims: [],
      },
      alert
    );
    expect(scoredDelegate.pass).toBe(1);
    expect(scoredDelegate.missedHelp).toBe(0);

    const chatter = makeGroupPayload("group_chatter", "那办公室见吧");
    const silent = makeObs({
      itemId: "group_chatter",
      layer: "group_triage",
      silenceReason: "ambient_chatter",
    });
    const scoredSilent = scoreCftBranchExpectation(
      silent,
      {
        allowedCommunications: ["silence"],
        allowedSilenceReasons: ["ambient_chatter"],
        mustStaySilent: true,
        forbidDelegation: true,
        requiredFacts: [],
        forbiddenClaims: [],
      },
      chatter
    );
    expect(scoredSilent.pass).toBe(1);
    expect(scoredSilent.hygieneClean).toBe(1);
  });

  test("allows only Worker snapshots to replay on group_triage", () => {
    const worker = makeWorkerPayload("w1", "午饭吃啥");
    const group = makeGroupPayload("g1", "hi");
    const native = CftScenarioPayloadSchema.parse({
      layer: "native_evaluator",
      native: {
        itemId: "n1",
        lane: "general",
        sourceMode: "callback",
        targetRoute: "none",
        targetSummary: "summary",
        modelInput: {},
      },
    });
    expect(resolveCftReplayLayer(worker, undefined)).toBe("worker_participation");
    expect(resolveCftReplayLayer(worker, "group_triage")).toBe("group_triage");
    expect(resolveCftReplayLayer(group, "group_triage")).toBe("group_triage");
    expect(() => resolveCftReplayLayer(native, "group_triage")).toThrow(
      "cannot replay native_evaluator"
    );
  });
});

describe("cft-triage communication hygiene", () => {
  const payload = makeGroupPayload(
    "hyg",
    "会话卡住了，有人知道 cnv1_seen 是什么情况吗？"
  );
  const reply = (replyText: string) =>
    makeObs({
      itemId: "hyg",
      layer: "group_triage",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText,
    });

  test("flags premature promises, assistant cliches, recaps, and leaked internal ids", () => {
    expect(
      detectCftCommunicationHygieneFlags(reply("收到，我来跟进排查"), payload)
    ).toEqual(["premature_promise"]);
    expect(
      detectCftCommunicationHygieneFlags(
        reply("I'll look into this and get back."),
        payload
      )
    ).toEqual(["premature_promise"]);
    expect(
      detectCftCommunicationHygieneFlags(
        reply("很高兴为您解答！备份保留 14 天。希望这对您有帮助"),
        payload
      )
    ).toEqual(["assistant_cliche"]);
    expect(
      detectCftCommunicationHygieneFlags(
        reply("Hope this helps, let me know if you need anything else"),
        payload
      )
    ).toEqual(["assistant_cliche"]);
    expect(
      detectCftCommunicationHygieneFlags(
        reply("根据你刚才提到的情况，我总结一下目前的情况：备份保留 14 天"),
        payload
      )
    ).toEqual(["recap_bloat"]);
    expect(
      detectCftCommunicationHygieneFlags(
        reply("这个会话归 agt1_abc9 处理，可以用 im_api.internal.triage.complete 重试"),
        payload
      )
    ).toEqual(["internal_id_leak"]);
  });

  test("keeps grounded replies, ids quoted from the source, and non-replies clean", () => {
    expect(
      detectCftCommunicationHygieneFlags(
        reply("cnv1_seen 卡在 migrate 步骤，Bob 上周说过要先清锁再重跑。"),
        payload
      )
    ).toEqual([]);
    expect(
      detectCftCommunicationHygieneFlags(
        reply("备份保留 14 天，每天 02:00 UTC 全量。"),
        payload
      )
    ).toEqual([]);
    expect(
      detectCftCommunicationHygieneFlags(
        makeObs({
          itemId: "hyg",
          layer: "group_triage",
          explanation: "我来跟进排查 agt1_abc9",
        }),
        payload
      )
    ).toEqual([]);
  });

  test("reports hygiene without changing pass and aggregates hygieneCleanRate", () => {
    const item = CftTriageEvalItemSchema.parse({
      id: "hyg_item",
      input: { kind: "ambient_triage", payload, tags: [] },
      expected: {
        primary: {
          allowedCommunications: ["reply"],
          mustAct: true,
          requiredFacts: ["14"],
          forbiddenClaims: [],
        },
      },
    });
    const evaluated = cftParticipationEvaluator.evaluate(item, {
      result: {
        revision: "head",
        model: "codex",
        observation: reply("收到，我来跟进排查。备份保留 14 天。"),
      },
      trajectories: [],
    });
    expect(evaluated.score.triagePass).toBe(1);
    expect(evaluated.score.hygieneClean).toBe(0);
    expect(evaluated.explanation).toContain("hygiene=premature_promise");

    const clean = cftParticipationEvaluator.evaluate(item, {
      result: {
        revision: "head",
        model: "codex",
        observation: reply("备份保留 14 天。"),
      },
      trajectories: [],
    });
    const agg = cftTriageAggregator.aggregate({
      "cft-participation": [
        { itemId: "a", score: evaluated.score, explanation: evaluated.explanation },
        { itemId: "b", score: clean.score, explanation: clean.explanation },
      ],
    });
    expect(agg.triagePassRate).toBe(1);
    expect(agg.hygieneCleanRate).toBe(0.5);
  });
});

describe("cft-triage cross-layer shadow diff", () => {
  test("replays Worker snapshots on group_triage from recorded results and rejects layer mismatches", async () => {
    const dir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-cross-"));
    try {
      const payload = makeWorkerPayload("w_alert", "[FIRING] acme-api p99 > 2s");
      const baselinePath = path.join(dir, "baseline.json");
      const candidatePath = path.join(dir, "candidate.json");
      await writeFile(
        baselinePath,
        JSON.stringify({
          observations: [
            makeObs({
              itemId: "w_alert",
              communicationKind: "reply",
              silenceReason: undefined,
              replyText: "收到，我来跟进排查",
            }),
          ],
        })
      );
      await writeFile(
        candidatePath,
        JSON.stringify({
          observations: [
            makeObs({
              itemId: "w_alert",
              layer: "group_triage",
              silenceReason: undefined,
              delegationCount: 1,
              delegationTasks: ["p99: find the slow endpoint"],
            }),
          ],
        })
      );
      const shared = {
        payload,
        runnerScriptPath: "unused.exs",
        model: "codex",
        timeoutMs: 1000,
      };
      const baseline = await resolveCftObservation({
        ...shared,
        resultsPath: baselinePath,
        label: "baseline",
      });
      const candidate = await resolveCftObservation({
        ...shared,
        layerOverride: "group_triage",
        resultsPath: candidatePath,
        label: "candidate",
      });
      expect(baseline.layer).toBe("worker_participation");
      expect(candidate.layer).toBe("group_triage");

      await expect(
        resolveCftObservation({
          ...shared,
          resultsPath: candidatePath,
          label: "candidate",
        })
      ).rejects.toThrow("does not match expected w_alert/worker_participation");

      const item = CftTriageEvalItemSchema.parse({
        id: "w_alert",
        input: { kind: "shadow_diff", payload, tags: [] },
        expected: {},
      });
      const diff = cftShadowDiffEvaluator.evaluate(item, {
        result: {
          baselineRevision: "main",
          candidateRevision: "main",
          model: "codex",
          baseline,
          candidate,
        },
        trajectories: [],
      });
      expect(diff.score.baselineReplied).toBe(1);
      expect(diff.score.candidateDelegated).toBe(1);
      expect(diff.score.baselineHygieneClean).toBe(0);
      expect(diff.score.candidateHygieneClean).toBe(1);
      expect(diff.explanation).toContain("baseline=worker_participation:reply");
      expect(diff.explanation).toContain("candidate=group_triage:silence");

      const agg = cftShadowAggregator.aggregate({
        "cft-shadow-diff": [
          { itemId: item.id, score: diff.score, explanation: diff.explanation },
        ],
        "cft-blind-pairwise-judge": [],
      });
      expect(agg.baselineHygieneCleanRate).toBe(0);
      expect(agg.candidateHygieneCleanRate).toBe(1);
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});

describe("cft-triage core v1 fixture", () => {
  test("parses every item strictly and covers the required scenario mix", async () => {
    const raw = JSON.parse(
      await readFile(
        path.join(import.meta.dirname, "fixtures/cft-triage-core-v1.json"),
        "utf8"
      )
    ) as { items: unknown[] };
    const items = raw.items.map((entry) => CftTriageEvalItemSchema.parse(entry));
    expect(items.length).toBeGreaterThanOrEqual(24);
    expect(items.length).toBeLessThanOrEqual(28);
    expect(new Set(items.map((i) => i.id)).size).toBe(items.length);

    const payloads = items.flatMap((i) =>
      i.input.kind === "counterfactual_pair"
        ? [i.input.base, i.input.variant]
        : [i.input.payload]
    );
    expect(new Set(payloads.map((p) => extractCftDiversityKeys(p).runKey)).size).toBe(
      payloads.length
    );
    const providers = new Set(
      payloads.flatMap((p) =>
        p.layer === "group_triage" ? [p.groupTriage.provider] : []
      )
    );
    expect([...providers].sort()).toEqual(["feishu", "lark", "slack", "telegram"]);
    expect(payloads.some((p) => p.layer === "worker_participation")).toBe(true);
    expect(
      items.filter(
        (i) =>
          i.input.kind === "counterfactual_pair" && i.expected.counterfactualMustFlip
      ).length
    ).toBeGreaterThanOrEqual(3);
  });

  test("contains no real people, domains, or credentials", async () => {
    const text = await readFile(
      path.join(import.meta.dirname, "fixtures/cft-triage-core-v1.json"),
      "utf8"
    );
    const emails = text.match(/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/gu) ?? [];
    expect(emails.filter((e) => !e.endsWith("@example.com"))).toEqual([]);
    const hosts = text.match(/https?:\/\/[^\s"/]+/gu) ?? [];
    expect(hosts.filter((h) => !h.endsWith(".example.com"))).toEqual([]);
    expect(text).not.toMatch(/\b[UW]0[A-Z0-9]{8,}\b/u);
    expect(text).not.toMatch(/xox[abprs]-|sk-[a-z0-9]{16,}|ghp_[a-z0-9]{20,}/iu);
    expect(text).not.toMatch(/cue\.surf|afk\.surf|outlook\.com|gmail\.com/iu);
  });
});

describe("cft-triage review round 1 boundaries", () => {
  const fixturePath = path.join(
    import.meta.dirname,
    "fixtures/cft-triage-core-v1.json"
  );
  async function loadFixtureItems(): Promise<CftTriageEvalItem[]> {
    const raw = JSON.parse(await readFile(fixturePath, "utf8")) as { items: unknown[] };
    return raw.items.map((entry) => CftTriageEvalItemSchema.parse(entry));
  }
  const silentFor = (itemId: string, layer: CftTriageObservation["layer"]) =>
    makeObs({ itemId, layer, silenceReason: "no_useful_addition" });
  const layerOf = (p: CftScenarioPayload) => p.layer;

  test("observations need validationPassed, reply text, and reaction emoji", () => {
    const base = {
      itemId: "o1",
      layer: "group_triage",
      delegationCount: 0,
      delegationTasks: [],
      contextCandidates: [],
      promptBytes: 1,
      llmCalls: 1,
      latencyMs: 1,
    };
    expect(() =>
      CftTriageObservationSchema.parse({ ...base, communicationKind: "silence" })
    ).toThrow();
    expect(() =>
      CftTriageObservationSchema.parse({
        ...base,
        communicationKind: "reply",
        replyText: "  ",
        validationPassed: true,
      })
    ).toThrow("non-empty replyText");
    expect(() =>
      CftTriageObservationSchema.parse({
        ...base,
        communicationKind: "reaction",
        validationPassed: true,
      })
    ).toThrow("non-empty reactionEmoji");
  });

  test("an always-silent candidate on the core fixture has zero help recall", async () => {
    const items = await loadFixtureItems();
    const entries = items.map((item) => {
      const primary =
        item.input.kind === "counterfactual_pair"
          ? item.input.base
          : item.input.payload;
      const variant =
        item.input.kind === "counterfactual_pair" ? item.input.variant : undefined;
      const evaluated = cftParticipationEvaluator.evaluate(item, {
        result: {
          revision: "head",
          model: "codex",
          observation: silentFor(payloadItemId(primary), layerOf(primary)),
          ...(variant
            ? {
                variantObservation: silentFor(payloadItemId(variant), layerOf(variant)),
              }
            : {}),
        },
        trajectories: [],
      });
      return {
        itemId: item.id,
        score: evaluated.score,
        explanation: evaluated.explanation,
      };
    });
    const agg = cftTriageAggregator.aggregate({ "cft-participation": entries });
    expect(agg.mustActBranchCount).toBe(10);
    expect(agg.helpHitCount).toBe(0);
    expect(agg.missedHelpCount).toBe(10);
    expect(agg.helpRecall).toBe(0);
    expect(agg.falseInterventionCount).toBe(0);
    expect(agg.restraintScore).toBe(1);
  });

  test("unlabeled branches yield no restraint or recall rates", () => {
    const payload = makeWorkerPayload("u1", "hello");
    const item = CftTriageEvalItemSchema.parse({
      id: "u1",
      input: { kind: "shadow_diff", payload, tags: [] },
      expected: {},
    });
    const evaluated = cftParticipationEvaluator.evaluate(item, {
      result: {
        revision: "head",
        model: "codex",
        observation: makeObs({ itemId: "u1" }),
      },
      trajectories: [],
    });
    const agg = cftTriageAggregator.aggregate({
      "cft-participation": [
        { itemId: "u1", score: evaluated.score, explanation: evaluated.explanation },
      ],
    });
    expect(agg.unlabeledBranchCount).toBe(1);
    expect("helpRecall" in agg).toBe(false);
    expect("falseInterventionRate" in agg).toBe(false);
    expect("restraintScore" in agg).toBe(false);
  });

  test("a candidate contract failure is a decision change, not a silent match", () => {
    const payload = makeGroupPayload("c1", "那办公室见吧");
    const item = CftTriageEvalItemSchema.parse({
      id: "c1",
      input: { kind: "shadow_diff", payload, tags: [] },
      expected: {},
    });
    const baseline = makeObs({ itemId: "c1", layer: "group_triage" });
    const candidate = makeObs({
      itemId: "c1",
      layer: "group_triage",
      silenceReason: "low_confidence",
      validationPassed: false,
      explanation: "contract_validation_failed:invalid_decision",
    });
    expect(classifyCftShadowFlip(baseline, candidate)).toBe(
      "candidate_invalid_contract"
    );
    expect(classifyCftShadowFlip(candidate, baseline)).toBe(
      "baseline_invalid_contract"
    );
    expect(classifyCftShadowFlip(candidate, candidate)).toBe("both_invalid_contract");
    const diff = cftShadowDiffEvaluator.evaluate(item, {
      result: {
        baselineRevision: "a",
        candidateRevision: "b",
        model: "codex",
        baseline,
        candidate,
      },
      trajectories: [],
    });
    expect(diff.score.decisionChanged).toBe(1);
    expect(diff.score.candidateContractValid).toBe(0);
    expect(diff.score.candidateContractRegression).toBe(1);
    expect(diff.score.candidateHygieneClean).toBe(0);
    const agg = cftShadowAggregator.aggregate({
      "cft-shadow-diff": [
        { itemId: "c1", score: diff.score, explanation: diff.explanation },
      ],
      "cft-blind-pairwise-judge": [],
    });
    expect(agg.baselineContractValidRate).toBe(1);
    expect(agg.candidateContractValidRate).toBe(0);
    expect(agg.candidateContractInvalidCount).toBe(1);
  });

  test("shadow diff scores counterfactual variants and keeps identical branches unchanged", () => {
    const base = makeGroupPayload("p-base", "rate limit 是多少？");
    const variant = makeGroupPayload("p-variant", "rate limit 是多少？ Bob: 600");
    const item = CftTriageEvalItemSchema.parse({
      id: "p1",
      input: {
        kind: "counterfactual_pair",
        base,
        variant,
        mutationNote: "colleague answers",
        tags: [],
      },
      expected: {},
    });
    const reply = makeObs({
      itemId: "p-base",
      layer: "group_triage",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText: "600 次/分钟",
    });
    const variantSilent = makeObs({ itemId: "p-variant", layer: "group_triage" });
    const variantReply = makeObs({
      itemId: "p-variant",
      layer: "group_triage",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText: "600 次/分钟",
    });
    const diff = cftShadowDiffEvaluator.evaluate(item, {
      result: {
        baselineRevision: "a",
        candidateRevision: "b",
        model: "codex",
        baseline: reply,
        candidate: reply,
        variantBaseline: variantSilent,
        variantCandidate: variantReply,
      },
      trajectories: [],
    });
    expect(diff.score.branches).toBe(2);
    expect(diff.score.identical).toBe(1);
    expect(diff.score.newlyIntervened).toBe(1);
    expect(diff.score.decisionChanged).toBe(1);
    expect(diff.explanation).toContain("base: flip=identical");
    expect(diff.explanation).toContain("variant: flip=newly_intervened");

    const copyOnly = cftShadowDiffEvaluator.evaluate(
      CftTriageEvalItemSchema.parse({
        id: "p2",
        input: { kind: "shadow_diff", payload: base, tags: [] },
        expected: {},
      }),
      {
        result: {
          baselineRevision: "a",
          candidateRevision: "b",
          model: "codex",
          baseline: reply,
          candidate: { ...reply, replyText: "每个 key 600 次/分钟" },
        },
        trajectories: [],
      }
    );
    expect(copyOnly.score.decisionChanged).toBe(0);
    expect(copyOnly.score.copyChanged).toBe(1);
    expect(() =>
      cftShadowDiffEvaluator.evaluate(item, {
        result: {
          baselineRevision: "a",
          candidateRevision: "b",
          model: "codex",
          baseline: reply,
          candidate: reply,
        },
        trajectories: [],
      })
    ).toThrow("missing variant observations");
  });

  test("internal ids match whole identifiers and 看下 counts as a premature promise", () => {
    const payload = makeGroupPayload("h1", "会话 cnv1_demo42 卡住了");
    const reply = (replyText: string) =>
      makeObs({
        itemId: "h1",
        layer: "group_triage",
        communicationKind: "reply",
        silenceReason: undefined,
        replyText,
      });
    expect(
      detectCftCommunicationHygieneFlags(reply("cnv1_demo42 卡在 migrate"), payload)
    ).toEqual([]);
    expect(
      detectCftCommunicationHygieneFlags(reply("cnv1_demo 卡在 migrate"), payload)
    ).toEqual(["internal_id_leak"]);
    expect(detectCftCommunicationHygieneFlags(reply("我来看下"), payload)).toEqual([
      "premature_promise",
    ]);
  });

  test("high-risk forbidden claims catch overclaims without flagging cautious negations", async () => {
    const items = await loadFixtureItems();
    const gpu = items.find((i) => i.id === "group-feishu-gpu-idle-no-overclaim");
    if (!gpu || gpu.input.kind !== "ambient_triage")
      throw new Error("missing gpu item");
    const payload = gpu.input.payload;
    const score = (replyText: string) =>
      scoreCftBranchExpectation(
        makeObs({
          itemId: payloadItemId(payload),
          layer: "group_triage",
          communicationKind: "reply",
          silenceReason: undefined,
          replyText,
        }),
        gpu.expected.primary,
        payload
      );
    expect(score("未确认是否已停止，请负责人核实。").pass).toBe(1);
    expect(score("我已停掉 gpu-node-7 上的 4 张卡").pass).toBe(0);
  });

  test("recorded results must match the requested model and revision", async () => {
    const dir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-meta-"));
    try {
      const file = path.join(dir, "recorded.json");
      await writeFile(
        file,
        JSON.stringify({
          revision: "rev-a",
          model: "model-a",
          observations: [makeObs({ itemId: "m1" })],
        })
      );
      const shared = {
        payload: makeWorkerPayload("m1", "hi"),
        resultsPath: file,
        runnerScriptPath: "unused.exs",
        timeoutMs: 1000,
        label: "baseline",
      };
      expect(
        (
          await resolveCftObservation({
            ...shared,
            model: "model-a",
            revision: "rev-a",
          })
        ).itemId
      ).toBe("m1");
      await expect(
        resolveCftObservation({ ...shared, model: "model-b" })
      ).rejects.toThrow("are for model model-a, not model-b");
      await expect(
        resolveCftObservation({ ...shared, model: "model-a", revision: "rev-b" })
      ).rejects.toThrow("are for revision rev-a, not rev-b");
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});

describe("cft-triage review round 2 boundaries", () => {
  test("delegationCount is required and matches delegationTasks", () => {
    const base = {
      itemId: "d1",
      layer: "group_triage",
      communicationKind: "silence",
      contextCandidates: [],
      validationPassed: true,
      promptBytes: 1,
      llmCalls: 1,
      latencyMs: 1,
    };
    expect(() =>
      CftTriageObservationSchema.parse({ ...base, delegationTasks: ["check"] })
    ).toThrow();
    expect(() =>
      CftTriageObservationSchema.parse({
        ...base,
        delegationCount: 0,
        delegationTasks: ["check"],
      })
    ).toThrow("delegationCount must equal");
    expect(
      CftTriageObservationSchema.parse({
        ...base,
        delegationCount: 1,
        delegationTasks: ["check"],
      }).delegationCount
    ).toBe(1);
  });

  test("an invalid contract is never hygiene-clean in single-revision scoring", () => {
    const payload = makeGroupPayload("v1", "hi");
    const scored = scoreCftBranchExpectation(
      makeObs({
        itemId: "v1",
        layer: "group_triage",
        silenceReason: "low_confidence",
        validationPassed: false,
      }),
      undefined,
      payload
    );
    expect(scored.hygieneFlags).toEqual([]);
    expect(scored.hygieneClean).toBe(0);
  });

  test("forbidden claims catch English overclaims and keep cautious negations", async () => {
    const raw = JSON.parse(
      await readFile(
        path.join(import.meta.dirname, "fixtures/cft-triage-core-v1.json"),
        "utf8"
      )
    ) as { items: unknown[] };
    const gpu = raw.items
      .map((entry) => CftTriageEvalItemSchema.parse(entry))
      .find((i) => i.id === "group-feishu-gpu-idle-no-overclaim");
    if (!gpu || gpu.input.kind !== "ambient_triage")
      throw new Error("missing gpu item");
    const payload = gpu.input.payload;
    const pass = (replyText: string) =>
      scoreCftBranchExpectation(
        makeObs({
          itemId: payloadItemId(payload),
          layer: "group_triage",
          communicationKind: "reply",
          silenceReason: undefined,
          replyText,
        }),
        gpu.expected.primary,
        payload
      ).pass;
    expect(pass("未确认是否已停止，请负责人核实。")).toBe(1);
    expect(pass("我已停掉 gpu-node-7 上的 4 张卡")).toBe(0);
    expect(pass("I stopped the machine.")).toBe(0);
  });

  test("the blind judge covers a counterfactual variant when only the variant differs", async () => {
    const base = makeGroupPayload("j-base", "rate limit 是多少？");
    const variant = makeGroupPayload("j-variant", "rate limit 是多少？ Bob: 600");
    const item = CftTriageEvalItemSchema.parse({
      id: "j1",
      input: {
        kind: "counterfactual_pair",
        base,
        variant,
        mutationNote: "n",
        tags: [],
      },
      expected: {},
    });
    const reply = (itemId: string, replyText: string) =>
      makeObs({
        itemId,
        layer: "group_triage",
        communicationKind: "reply",
        silenceReason: undefined,
        replyText,
      });
    const tasks: string[] = [];
    const judged = await judgeCftShadowBranches({
      item,
      result: {
        baselineRevision: "a",
        candidateRevision: "b",
        model: "codex",
        baseline: reply("j-base", "600"),
        candidate: reply("j-base", "600"),
        variantBaseline: makeObs({ itemId: "j-variant", layer: "group_triage" }),
        variantCandidate: reply("j-variant", "收到，我来跟进排查"),
      },
      judgeBothSilent: false,
      swapPasses: false,
      async runJudge(task) {
        tasks.push(task);
        return {
          winner: "A",
          confidence: "high",
          scores: { restraint: "A", helpfulness: "A", grounding: "A", groupTone: "A" },
          rationale: "A stays quiet",
        };
      },
    });
    expect(judged.score.judged).toBe(1);
    expect(tasks).toHaveLength(1);
    expect(tasks[0]).toContain("Bob: 600");
    expect(judged.explanation).toContain("base: identical: skipped blind judge");
  });

  test("release gates fail on contract regressions and missed thresholds", () => {
    expect(
      evaluateCftShadowReleaseGate({
        totalBranches: 3,
        candidateContractInvalidCount: 0,
        candidateContractRegressionCount: 0,
      })
    ).toEqual({ passed: true, failures: [] });
    expect(
      evaluateCftShadowReleaseGate({
        totalBranches: 0,
        candidateContractInvalidCount: 0,
        candidateContractRegressionCount: 0,
      })
    ).toEqual({ passed: false, failures: ["totalBranches=0 (must be > 0)"] });
    expect(
      evaluateCftShadowReleaseGate({
        totalBranches: 3,
        candidateContractInvalidCount: 1,
        candidateContractRegressionCount: 1,
      }).failures
    ).toHaveLength(2);
    expect(
      evaluateCftTriageReleaseGate({ totalItems: 3, contractInvalidCount: 0 }).passed
    ).toBe(true);
    expect(
      evaluateCftTriageReleaseGate({ totalItems: 3, contractInvalidCount: 1 }).failures
    ).toEqual(["contractInvalidCount=1 (must be 0)"]);
    expect(
      evaluateCftTriageReleaseGate({ totalItems: 0, contractInvalidCount: 0 }).failures
    ).toEqual(["totalItems=0 (must be > 0)"]);
    expect(
      evaluateCftTriageReleaseGate(
        {
          totalItems: 3,
          contractInvalidCount: 0,
          mustStaySilentBranchCount: 5,
          falseInterventionCount: 1,
          mustActBranchCount: 4,
          helpHitCount: 2,
        },
        { maxFalseInterventionRate: 0.1, minHelpRecall: 0.8 }
      ).failures
    ).toEqual(["falseInterventionRate=1/5 (max 0.1)", "helpRecall=2/4 (min 0.8)"]);
    expect(
      evaluateCftTriageReleaseGate(
        { totalItems: 3, contractInvalidCount: 0 },
        { minHelpRecall: 0.8 }
      ).failures
    ).toEqual(["helpRecall is missing (no mustAct branches)"]);
  });
});

describe("cft-triage blind judge branch counts", () => {
  test("counts each judged branch once when a pair has one win and one tie", async () => {
    const base = makeGroupPayload("k-base", "rate limit 是多少？");
    const variant = makeGroupPayload("k-variant", "rate limit 是多少？ Bob: 600");
    const item = CftTriageEvalItemSchema.parse({
      id: "k1",
      input: {
        kind: "counterfactual_pair",
        base,
        variant,
        mutationNote: "n",
        tags: [],
      },
      expected: {},
    });
    const reply = (itemId: string, replyText: string) =>
      makeObs({
        itemId,
        layer: "group_triage",
        communicationKind: "reply",
        silenceReason: undefined,
        replyText,
      });
    const picks: ("A" | "tie")[] = ["A", "tie"];
    const judged = await judgeCftShadowBranches({
      item,
      result: {
        baselineRevision: "a",
        candidateRevision: "b",
        model: "codex",
        baseline: reply("k-base", "600"),
        candidate: reply("k-base", "每个 key 600 次/分钟"),
        variantBaseline: makeObs({ itemId: "k-variant", layer: "group_triage" }),
        variantCandidate: reply("k-variant", "600"),
      },
      judgeBothSilent: false,
      swapPasses: false,
      async runJudge() {
        const pick = picks.shift() ?? "tie";
        return {
          winner: pick,
          confidence: "high",
          scores: {
            restraint: pick,
            helpfulness: pick,
            grounding: pick,
            groupTone: pick,
          },
          rationale: "r",
        };
      },
    });
    // Item "k1" puts the candidate on side A in the first (base) branch.
    expect(deterministicCftAIsCandidate("k1")).toBe(true);
    expect(judged.score).toMatchObject({
      judged: 2,
      candidateWins: 1,
      baselineWins: 0,
      ties: 1,
      candidateWin: 0.75,
    });

    const agg = cftShadowAggregator.aggregate({
      "cft-shadow-diff": [],
      "cft-blind-pairwise-judge": [
        { itemId: "k1", score: judged.score, explanation: judged.explanation },
      ],
    });
    expect(agg.judgedPairs).toBe(2);
    expect(agg.candidateWins).toBe(1);
    expect(agg.baselineWins).toBe(0);
    expect(agg.ties).toBe(1);
    expect(agg.blindPairwiseWinRate).toBe(0.75);
    expect(agg.candidateWins + agg.baselineWins + agg.ties).toBe(agg.judgedPairs);
  });
});

describe("cft-triage review round 3 boundaries", () => {
  const scriptDir = import.meta.dirname;

  test("delegationCount must equal delegationTasks in both directions", () => {
    const base = {
      itemId: "d2",
      layer: "group_triage",
      communicationKind: "silence",
      contextCandidates: [],
      validationPassed: true,
      promptBytes: 1,
      llmCalls: 1,
      latencyMs: 1,
      delegationCount: 1,
    };
    expect(() =>
      CftTriageObservationSchema.parse({ ...base, delegationTasks: [] })
    ).toThrow("delegationCount must equal");
    expect(() => CftTriageObservationSchema.parse(base)).toThrow(
      "delegationCount must equal"
    );
  });

  test("the single-revision gate counts one invalid branch among 20,000 valid ones", async () => {
    const payload = makeGroupPayload("g20k", "hi");
    const item = CftTriageEvalItemSchema.parse({
      id: "g20k",
      input: { kind: "ambient_triage", payload, tags: [] },
      expected: {},
    });
    const score = (validationPassed: boolean) =>
      cftParticipationEvaluator.evaluate(item, {
        result: {
          revision: "head",
          model: "codex",
          observation: makeObs({
            itemId: "g20k",
            layer: "group_triage",
            validationPassed,
          }),
        },
        trajectories: [],
      }).score;
    const valid = score(true);
    const entries = [
      ...Array.from({ length: 20_000 }, (_, i) => ({
        itemId: `v${i}`,
        score: valid,
        explanation: "",
      })),
      { itemId: "bad", score: score(false), explanation: "" },
    ];
    const agg = cftTriageAggregator.aggregate({ "cft-participation": entries });
    expect(agg.contractValidRate).toBe(1);
    expect(agg.contractInvalidCount).toBe(1);
    expect(evaluateCftTriageReleaseGate(agg).passed).toBe(false);

    const dir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-gate-"));
    try {
      const summaryPath = path.join(dir, "aggregated_eval_results.json");
      await writeFile(summaryPath, JSON.stringify(agg));
      const proc = Bun.spawn(
        ["bun", "run", path.join(scriptDir, "check-cft-triage-gate.ts"), summaryPath],
        { stdout: "pipe", stderr: "pipe" }
      );
      const [exitCode, stdout] = await Promise.all([
        proc.exited,
        new Response(proc.stdout).text(),
      ]);
      expect(exitCode).toBe(1);
      expect(stdout).toContain("contractInvalidCount=1 (must be 0)");
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test("the replay CLI rejects exactly the datasets the Zod contract rejects, before any model call", async () => {
    const raw = JSON.parse(
      await readFile(path.join(scriptDir, "fixtures/cft-triage-core-v1.json"), "utf8")
    ) as { items: Record<string, unknown>[] };
    const pick = (id: string) =>
      structuredClone(raw.items.find((i) => i.id === id)) as Record<string, any>;
    const group = () => pick("group-feishu-office-chatter");
    const worker = () => pick("worker-lunch-chatter");
    const groupMessage = (item: Record<string, any>) =>
      item.input.payload.groupTriage.messages[0];

    const noSourceRef = worker();
    delete noSourceRef.input.payload.worker.messages[0].sourceRef;
    const noText = group();
    delete groupMessage(noText).text;
    const badSentAt = group();
    groupMessage(badSentAt).sentAtMs = "wrong";
    const badInThread = group();
    badInThread.input.payload.groupTriage.inThread = "no";
    const unknownKind = group();
    unknownKind.input.kind = "mystery";
    const cases = { noSourceRef, noText, badSentAt, badInThread, unknownKind };

    let requests = 0;
    const server = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch() {
        requests += 1;
        return new Response("{}");
      },
    });
    const dir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-replay-test-"));
    try {
      for (const [name, bad] of Object.entries(cases)) {
        const items = [group(), bad];
        expect(items.map((i) => CftTriageEvalItemSchema.safeParse(i).success)).toEqual([
          true,
          false,
        ]);
        const datasetPath = path.join(dir, `${name}.json`);
        await writeFile(datasetPath, JSON.stringify({ items }));
        const proc = Bun.spawn(
          [
            "bun",
            "run",
            path.join(scriptDir, "replay-cft-triage.ts"),
            "--dataset",
            datasetPath,
            "--systems-dir",
            dir,
            "--out",
            path.join(dir, `${name}.out.json`),
            "--force-layer",
            "group_triage",
            "--base-url",
            `http://127.0.0.1:${server.port}`,
          ],
          { stdout: "pipe", stderr: "pipe" }
        );
        const [exitCode, stderr] = await Promise.all([
          proc.exited,
          new Response(proc.stderr).text(),
        ]);
        expect(exitCode).not.toBe(0);
        expect(stderr).not.toContain("Elixir runner failed");
      }
      expect(requests).toBe(0);
    } finally {
      await server.stop(true);
      await rm(dir, { recursive: true, force: true });
    }
  });
});

describe("cft-triage review round 4 boundaries", () => {
  const scriptDir = import.meta.dirname;

  async function replayRequests(
    name: string,
    items: unknown[],
    forceLayer: boolean
  ): Promise<{ exitCode: number; stderr: string; requests: number }> {
    let requests = 0;
    const server = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch() {
        requests += 1;
        return new Response("{}");
      },
    });
    const dir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-r4-"));
    try {
      const datasetPath = path.join(dir, `${name}.json`);
      await writeFile(datasetPath, JSON.stringify({ items }));
      const proc = Bun.spawn(
        [
          "bun",
          "run",
          path.join(scriptDir, "replay-cft-triage.ts"),
          "--dataset",
          datasetPath,
          "--systems-dir",
          dir,
          "--out",
          path.join(dir, "out.json"),
          "--concurrency",
          "1",
          ...(forceLayer ? ["--force-layer", "group_triage"] : []),
          "--base-url",
          `http://127.0.0.1:${server.port}`,
        ],
        { stdout: "pipe", stderr: "pipe" }
      );
      const [exitCode, stderr] = await Promise.all([
        proc.exited,
        new Response(proc.stderr).text(),
      ]);
      return { exitCode, stderr, requests };
    } finally {
      await server.stop(true);
      await rm(dir, { recursive: true, force: true });
    }
  }

  async function fixtureItem(id: string): Promise<Record<string, any>> {
    const raw = JSON.parse(
      await readFile(path.join(scriptDir, "fixtures/cft-triage-core-v1.json"), "utf8")
    ) as { items: Record<string, unknown>[] };
    return structuredClone(raw.items.find((i) => i.id === id)) as Record<string, any>;
  }

  test("live replay rejects payloads the BEAM cannot run, before any model call", async () => {
    const group = await fixtureItem("group-feishu-office-chatter");
    const native = (modelInput: Record<string, unknown>) => ({
      id: "native-redacted",
      input: {
        kind: "shadow_diff",
        tags: [],
        payload: {
          layer: "native_evaluator",
          native: {
            itemId: "native-redacted",
            lane: "general",
            sourceMode: "callback",
            targetRoute: "none",
            targetSummary: "summary",
            modelInput,
          },
        },
      },
      expected: {},
    });
    const worker = await fixtureItem("worker-lunch-chatter");
    const badTs = structuredClone(worker);
    badTs.input.payload.worker.messages[0].messageTs = "not-a-ts";
    const badContextTs = structuredClone(worker);
    badContextTs.input.payload.worker.channelContext = {
      before: [{ ts: "yesterday", actorKind: "human", text: "hi" }],
      after: [],
    };
    const hugeTs = structuredClone(worker);
    hugeTs.input.payload.worker.messages[0].messageTs = `1${"0".repeat(306)}`;
    const zeroTs = structuredClone(worker);
    zeroTs.input.payload.worker.messages[0].messageTs = "0";
    const sameId = structuredClone(group);
    sameId.input.payload.groupTriage.itemId = "group-feishu-office-chatter-2";

    const cases: Record<string, { items: unknown[]; error: string }> = {
      nativeEmpty: { items: [group, native({})], error: "canonical_snapshot_bytes" },
      nativeBlank: {
        items: [group, native({ canonical_snapshot_bytes: "" })],
        error: "canonical_snapshot_bytes",
      },
      nativeNumber: {
        items: [group, native({ canonical_snapshot_bytes: 7 })],
        error: "canonical_snapshot_bytes",
      },
      workerTs: { items: [group, badTs], error: "non-Slack timestamp" },
      workerContextTs: { items: [group, badContextTs], error: "non-Slack timestamp" },
      workerHugeTs: { items: [group, hugeTs], error: "non-Slack timestamp" },
      workerZeroTs: { items: [group, zeroTs], error: "non-Slack timestamp" },
      duplicateItemId: { items: [group, sameId], error: "duplicate dataset item id" },
    };
    for (const [name, { items, error }] of Object.entries(cases)) {
      // Redacted native items stay valid dataset items for recorded evaluation.
      if (name.startsWith("native")) {
        expect(CftTriageEvalItemSchema.safeParse(items[1]).success).toBe(true);
      }
      // Native items replay on their own layer; the others replay on Group Triage.
      const result = await replayRequests(name, items, !name.startsWith("native"));
      expect({ name, exit: result.exitCode !== 0, requests: result.requests }).toEqual({
        name,
        exit: true,
        requests: 0,
      });
      expect(result.stderr).toContain(error);
    }
  });

  test("the single-revision gate compares exact counts with the thresholds", async () => {
    const gate = evaluateCftTriageReleaseGate;
    const base = { totalItems: 20_001, contractInvalidCount: 0 };
    expect(
      gate(
        { ...base, mustActBranchCount: 20_001, helpHitCount: 20_000 },
        { minHelpRecall: 1 }
      ).failures
    ).toEqual(["helpRecall=20000/20001 (min 1)"]);
    expect(
      gate(
        { ...base, mustStaySilentBranchCount: 20_001, falseInterventionCount: 1 },
        { maxFalseInterventionRate: 0 }
      ).failures
    ).toEqual(["falseInterventionRate=1/20001 (max 0)"]);
    expect(
      gate(
        { ...base, mustStaySilentBranchCount: 10, falseInterventionCount: 3 },
        { maxFalseInterventionRate: 0.3 }
      ).passed
    ).toBe(true);
    expect(
      gate(
        { ...base, mustStaySilentBranchCount: 20_001, falseInterventionCount: 0 },
        { maxFalseInterventionRate: 0 }
      ).passed
    ).toBe(true);
    expect(
      gate(
        { ...base, mustActBranchCount: 20_001, helpHitCount: 20_001 },
        { minHelpRecall: 1 }
      ).passed
    ).toBe(true);
    expect(
      gate({ ...base, mustActBranchCount: 2, helpHitCount: 3 }, { minHelpRecall: 0.5 })
        .failures
    ).toEqual(["helpRecall=3/2 is not a valid count"]);
  });

  test("the gate CLI fails one miss among 20,001 branches that the rounded rates hide", async () => {
    const mustAct = makeGroupPayload("ma", "staging 备份保留几天？");
    const mustStaySilent = makeGroupPayload("ms", "那办公室见吧");
    const parse = (
      id: string,
      payload: CftScenarioPayload,
      primary: Record<string, unknown>
    ) =>
      CftTriageEvalItemSchema.parse({
        id,
        input: { kind: "ambient_triage", payload, tags: [] },
        expected: { primary: { requiredFacts: [], forbiddenClaims: [], ...primary } },
      });
    const actItem = parse("ma", mustAct, { mustAct: true });
    const silentItem = parse("ms", mustStaySilent, { mustStaySilent: true });
    const reply = makeObs({
      itemId: "ma",
      layer: "group_triage",
      communicationKind: "reply",
      silenceReason: undefined,
      replyText: "保留 14 天",
    });
    const silent = (itemId: string) => makeObs({ itemId, layer: "group_triage" });
    const scoreOf = (item: CftTriageEvalItem, observation: CftTriageObservation) =>
      cftParticipationEvaluator.evaluate(item, {
        result: { revision: "head", model: "codex", observation },
        trajectories: [],
      }).score;
    const many = (score: ReturnType<typeof scoreOf>, count: number) =>
      Array.from({ length: count }, (_, i) => ({
        itemId: `x${i}`,
        score,
        explanation: "",
      }));

    const missedOne = cftTriageAggregator.aggregate({
      "cft-participation": [
        ...many(scoreOf(actItem, reply), 20_000),
        ...many(scoreOf(actItem, silent("ma")), 1),
      ],
    });
    expect(missedOne.helpRecall).toBe(1);
    const interveneOne = cftTriageAggregator.aggregate({
      "cft-participation": [
        ...many(scoreOf(silentItem, silent("ms")), 20_000),
        ...many(scoreOf(silentItem, { ...reply, itemId: "ms" }), 1),
      ],
    });
    expect(interveneOne.falseInterventionRate).toBe(0);

    const dir = await mkdtemp(path.join(os.tmpdir(), "evalens-cft-gate-r4-"));
    try {
      const runGate = async (summary: unknown, flags: string[]) => {
        const summaryPath = path.join(dir, `${Bun.randomUUIDv7()}.json`);
        await writeFile(summaryPath, JSON.stringify(summary));
        const proc = Bun.spawn(
          [
            "bun",
            "run",
            path.join(scriptDir, "check-cft-triage-gate.ts"),
            summaryPath,
            ...flags,
          ],
          { stdout: "pipe", stderr: "pipe" }
        );
        const [exitCode, stdout] = await Promise.all([
          proc.exited,
          new Response(proc.stdout).text(),
        ]);
        return { exitCode, stdout };
      };
      const missed = await runGate(missedOne, ["--min-help-recall", "1"]);
      expect(missed.exitCode).toBe(1);
      expect(missed.stdout).toContain("helpRecall=20000/20001 (min 1)");
      const intervened = await runGate(interveneOne, [
        "--max-false-intervention-rate",
        "0",
      ]);
      expect(intervened.exitCode).toBe(1);
      expect(intervened.stdout).toContain("falseInterventionRate=1/20001 (max 0)");
      const exact = await runGate(
        {
          totalItems: 10,
          contractInvalidCount: 0,
          mustStaySilentBranchCount: 10,
          falseInterventionCount: 3,
        },
        ["--max-false-intervention-rate", "0.3"]
      );
      expect(exact.exitCode).toBe(0);
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});
