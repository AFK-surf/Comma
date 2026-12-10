import { describe, expect, it } from "vitest";

import {
  evaluateBlindSet,
  parseEvalJsonl,
  parseReplayJsonl,
  replayLaneF,
} from "../offline-eval";

const jsonl = (lines: unknown[]) =>
  lines.map((line) => JSON.stringify(line)).join("\n");

describe("evaluateBlindSet", () => {
  it("scores the ranking on the blind split, and delivery only from live evidence", () => {
    const report = evaluateBlindSet(
      parseEvalJsonl(
        jsonl([
          {
            id: "1",
            split: "blind",
            opportunity: true,
            expectedFile: "f1",
            decision: { kind: "shown", file: "f1", via: "T0-A" },
            live: { shownLatencyMs: 40, opportunityDeadlineMs: 5_000 },
          },
          {
            id: "2",
            split: "blind",
            opportunity: true,
            expectedFile: "f2",
            decision: { kind: "shown", file: "f9", via: "T1" },
            live: { shownLatencyMs: 300, opportunityDeadlineMs: 5_000 },
          },
          {
            id: "3",
            split: "blind",
            opportunity: true,
            expectedFile: "f3",
            decision: { kind: "abstained", reason: "t1_below_threshold" },
            live: { shownLatencyMs: null, opportunityDeadlineMs: 5_000 },
          },
          {
            id: "4",
            split: "blind",
            opportunity: false,
            decision: { kind: "abstained", reason: "no_candidates" },
          },
          {
            id: "5",
            split: "tuning",
            opportunity: true,
            expectedFile: "f5",
            decision: { kind: "shown", file: "f5", via: "T0-B" },
          },
        ])
      )
    );
    expect(report).toMatchObject({
      samples: 4,
      ranking: {
        selectedCount: 2,
        correctMatchRate: 0.5,
        abstentionShare: { t1_below_threshold: 0.5, no_candidates: 0.5 },
        byVia: { "T0-A": { selected: 1, correct: 1 }, T1: { selected: 1, correct: 0 } },
      },
      liveDelivery: { exposures: 2, correctTimely: 1, deliveryLatencyMs: { count: 2 } },
    });
    expect(report.liveDelivery.timelyRecall).toBeCloseTo(1 / 3);
  });
});

describe("replayLaneF", () => {
  it("runs labelled moments through the real engine and claims no delivery for them", async () => {
    const cases = [
      {
        id: "named",
        split: "blind",
        opportunity: true,
        expectedFile: "q3-roadmap.pdf",
        text: "attaching q3-roadmap.pdf",
        appBundleId: "com.tinyspeck.slackmacgap",
        files: [{ name: "q3-roadmap.pdf", source: "download_complete", ageSec: 30 }],
      },
      {
        id: "slow-ranker",
        split: "blind",
        opportunity: true,
        expectedFile: "budget.xlsx",
        text: "send the budget file",
        appBundleId: "com.tinyspeck.slackmacgap",
        localMatchEnabled: false,
        files: [
          { name: "budget.xlsx", source: "user_dir_write", ageSec: 600 },
          { name: "budget-old.xlsx", source: "user_dir_write", ageSec: 900 },
        ],
        ranker: { answer: null, latencyMs: 700 },
      },
    ];
    const samples = await replayLaneF(parseReplayJsonl(jsonl(cases)));
    expect(samples.map((sample) => sample.decision)).toEqual([
      { kind: "shown", file: "q3-roadmap.pdf", via: "T0-B" },
      { kind: "abstained", reason: "t1_no_answer" },
    ]);
    const report = evaluateBlindSet(samples);
    expect(report.ranking).toMatchObject({
      selectedCount: 1,
      correctMatchRate: 1,
      timeoutShare: 0.5,
    });
    expect(report.ranking.engineDecisionLatencyMs?.count).toBe(2);
    expect(report.liveDelivery).toEqual({
      exposures: null,
      correctTimely: null,
      timelyRecall: null,
      deliveryLatencyMs: null,
    });
  });
});
