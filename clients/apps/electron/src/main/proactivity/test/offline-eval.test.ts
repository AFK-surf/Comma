import { describe, expect, it } from "vitest";

import matrix from "./fixtures/lane-f-generalization.jsonl?raw";
import { testClock } from "./fakes";

import { localDate } from "../lane-f-engine";
import {
  evaluateBlindSet,
  layeredReport,
  liveLaneF,
  parseEvalJsonl,
  parseReplayJsonl,
  replayLaneF,
  REPLAY_NOW,
} from "./offline-eval";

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
            decision: { kind: "shown", file: "f5", via: "T0-A" },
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
      { kind: "shown", file: "q3-roadmap.pdf", via: "T0-A" },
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

describe("the generalization regression fixtures (replayed, the labelled file written into the ranker's answer)", () => {
  it("asks the ranker only with evidence, holds T0 to its strict evidence and sends nothing for a refusal", async () => {
    const samples = await replayLaneF(parseReplayJsonl(matrix));
    const byId = Object.fromEntries(samples.map((sample) => [sample.id, sample]));
    const shown = (id: string, via: string) =>
      expect(byId[id]!.decision, id).toEqual({
        kind: "shown",
        file: byId[id]!.expectedFile,
        via,
      });
    // Weak codes, abbreviations and shared Han pairs reach the ranker, whatever the period.
    for (const id of [
      "week-report",
      "march-invoice",
      "last-year-contract",
      "quarter-code",
      "abbreviation",
      "t0-zero-expansion",
    ])
      shown(id, "T1");
    // Bare `key`, `numbers` and `pages` rule nothing out; code files and names without an extension stay files.
    for (const id of ["key-numbers", "three-pages", "code-file", "no-extension"])
      shown(id, "T1");
    // Two files of one name in two folders both reach the ranker, told apart by their modified dates.
    shown("same-name-two-folders", "T1");
    expect(byId["same-name-two-folders"]!.t1Candidates?.toSorted()).toEqual([
      "Documents/2025/budget.xlsx",
      "Documents/2026/budget.xlsx",
    ]);
    // A single fresh T0 file with an explicit send cue hits the 0 RTT L0 fast path (T0-A); bare "send the xls file" routes to T1.
    for (const id of ["ppt-means-pptx", "untitled-screenshot"]) shown(id, "T0-A");
    shown("xls-means-xlsx", "T1");
    // Token-overlapping target ranks ahead of decoy files.
    expect(byId["modified-date-decoy"]!.t1Candidates?.[0]).toBe("预算-final.xlsx");
    // An offer without a file named reaches the ranker with working set, token overlap, or recent fallback.
    for (const id of [
      "offer-almost-done",
      "offer-first-part",
      "no-noun-quarter-code",
      "no-noun-han-pair",
      "format-word-offer",
      "golden-beyond-recent-8",
      "cross-language-gap",
      "refusal-then-offer",
      "noun-tomorrows-meeting",
      "noun-next-weeks-review",
      "noun-launch-draft-zh",
      "noun-client-quote-zh",
      "noun-the-other-one-zh",
    ])
      shown(id, "T1");
    expect(byId["format-word-offer"]!.t1Candidates).toContain("roadmap.pdf");
    shown("composer-document-and-copied-file", "T1");
    expect(byId["composer-document-and-copied-file"]!.t1Candidates?.toSorted()).toEqual(
      ["Northstar-notes.pdf", "Northstar-report.pdf"]
    );
    expect(byId["golden-beyond-recent-8"]!.t1Candidates?.[0]).toBe("预算-2026.xlsx");
    const abstained = (id: string, reason: string) =>
      expect(byId[id]!.decision, id).toEqual({ kind: "abstained", reason });
    for (const id of [
      "refusal-zh",
      "refusal-en",
      "refusal-zh-no-noun",
      "deferral-tomorrow",
      "deferral-appended",
      "deferral-en-clause-end",
      "deferral-wait-approval",
      "hesitation-en",
      "sent-then-resend",
    ])
      abstained(id, "hard_refusal");
    expect(byId["looking-forward"]!.t1RequestSent, "looking-forward").toBeUndefined();
    expect(byId["looking-forward"]!.decision.kind).toBe("abstained");
    abstained("chatter", "no_evidence");
    expect(evaluateBlindSet(samples).samples).toBe(0);
    const reg = layeredReport(samples, { split: "regression", rankerMeasured: false });
    expect(reg.split).toBe("regression");
    expect(reg.samples).toBe(44);
    expect(reg.candidateRecall).toEqual({ count: 29, of: 30 });
    expect(reg.withoutOpportunity.choices).toBe(0);
  });
});

describe("liveLaneF", () => {
  it("sends each moment's one T1 request to the given endpoint and scores its answers", async () => {
    const calls: { url: string; auth: string | null; body: Record<string, unknown> }[] =
      [];
    const samples = await liveLaneF(
      parseReplayJsonl(
        jsonl([
          {
            id: "q4",
            split: "blind",
            opportunity: true,
            expectedFile: "Q4-budget.xlsx",
            text: "把 Q4 的预算表格发给你",
            appBundleId: "com.tinyspeck.slackmacgap",
            files: [
              { name: "Q4-budget.xlsx", source: "user_dir_write", ageSec: 3_600 },
            ],
          },
          {
            id: "skipped",
            split: "blind",
            opportunity: true,
            expectedFile: "roadmap.docx",
            text: "send the roadmap file",
            appBundleId: "com.tinyspeck.slackmacgap",
            files: [{ name: "roadmap.docx", source: "user_dir_write", ageSec: 3_600 }],
          },
        ])
      ),
      {
        url: "https://ranker.invalid/v1/comma/proactive/file-decide",
        token: "t",
        workspaceId: "w1",
        clock: testClock(),
        fetch: async (url, init) => {
          const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
          calls.push({
            url: String(url),
            auth: new Headers(init?.headers).get("authorization"),
            body,
          });
          const answer = (body["input_text"] as string).includes("Q4")
            ? { ok: true, need_bp: 9_000, pick: "c0", top1_bp: 9_000, margin_bp: 5_000 }
            : { ok: false, skipped_reason: "yielded" };
          return new Response(JSON.stringify(answer));
        },
      }
    );
    expect(calls).toHaveLength(2);
    expect(calls[0]).toMatchObject({
      url: "https://ranker.invalid/v1/comma/proactive/file-decide",
      auth: "Bearer t",
      body: { workspace_id: "w1", local_date: localDate(REPLAY_NOW) },
    });
    expect(
      layeredReport(samples, { split: "blind", rankerMeasured: true })
    ).toMatchObject({
      candidateRecall: { count: 2, of: 2 },
      ranker: {
        precision: { count: 1, of: 1 },
        recallOfReached: { count: 1, of: 2 },
        unclassified: { count: 1, of: 2 },
      },
      hostTimely: "unmeasured",
    });
  });

  it("measures candidate recall with no ranker to ask, tells two files of one name and date apart, and takes no blind case with a recorded answer", async () => {
    // Recall is the engine's own work: a case with no ranker still counts the file local recall found.
    const noRanker = await replayLaneF(
      parseReplayJsonl(
        jsonl([
          {
            id: "abbr-no-ranker",
            split: "blind",
            opportunity: true,
            expectedFile: "PRD-checkout.md",
            text: "PRD 文档发你",
            appBundleId: "com.tinyspeck.slackmacgap",
            files: [
              { name: "PRD-checkout.md", source: "user_dir_write", ageSec: 3_600 },
            ],
          },
        ])
      )
    );
    expect(
      layeredReport(noRanker, { split: "blind", rankerMeasured: false })
    ).toMatchObject({
      candidateRecall: { count: 1, of: 1 },
      ranker: "unmeasured",
    });

    // Candidates that local recall had ready are no request: with no ranker none leaves, with one it does.
    const chatter = {
      id: "no-opportunity",
      split: "regression",
      opportunity: false,
      text: "PRD 文档发你",
      appBundleId: "com.tinyspeck.slackmacgap",
      files: [{ name: "PRD-checkout.md", source: "user_dir_write", ageSec: 3_600 }],
    };
    const cost = async (ranker: object) =>
      layeredReport(
        await replayLaneF(parseReplayJsonl(jsonl([{ ...chatter, ...ranker }]))),
        {
          split: "regression",
          rankerMeasured: false,
        }
      ).withoutOpportunity;
    expect(await cost({})).toEqual({
      moments: 1,
      choices: 0,
      t1CandidateSets: 1,
      t1Requests: 0,
    });
    expect(await cost({ ranker: { answer: null, latencyMs: 100 } })).toEqual({
      moments: 1,
      choices: 0,
      t1CandidateSets: 1,
      t1Requests: 1,
    });

    // The replay's dates are this Mac's calendar dates: its "now" is 15 May, and a file modified 15 days ago is of
    // 30 April in every time zone, so "last month" holds it before 8 newer files of May.
    expect(localDate(REPLAY_NOW)).toBe("2026-05-15");
    const lastMonth = await replayLaneF(
      parseReplayJsonl(
        jsonl([
          {
            id: "last-month",
            split: "regression",
            opportunity: true,
            expectedFile: "ZX3-april.pdf",
            text: "send the ZX3 file from last month",
            appBundleId: "com.tinyspeck.slackmacgap",
            files: [
              {
                name: "ZX3-april.pdf",
                source: "user_dir_write",
                ageSec: 9_000,
                modifiedDaysAgo: 15,
              },
              ...Array.from({ length: 8 }, (_, index) => ({
                name: `ZX3-may-${index}.pdf`,
                source: "user_dir_write",
                ageSec: 3_600 + index,
                modifiedDaysAgo: 3,
              })),
            ],
          },
        ])
      )
    );
    expect(lastMonth[0]!.t1Candidates).toHaveLength(8);

    // The ranker reads an age in whole minutes: two files alike but for a second of age are one to it, so a
    // recorded answer can pick neither.
    const tie = (ageSec: number) =>
      replayLaneF(
        parseReplayJsonl(
          jsonl([
            {
              id: "one-second-apart",
              split: "regression",
              opportunity: true,
              expectedFile: "Documents/A/budget.xlsx",
              text: "send the budget file",
              appBundleId: "com.tinyspeck.slackmacgap",
              files: [
                {
                  name: "budget.xlsx",
                  dir: "Documents/A",
                  source: "user_dir_write",
                  ageSec: 1_000,
                  modifiedDaysAgo: 2,
                },
                {
                  name: "budget.xlsx",
                  dir: "Documents/B",
                  source: "user_dir_write",
                  ageSec,
                  modifiedDaysAgo: 2,
                },
              ],
              ranker: {
                answer: {
                  need_bp: 9_000,
                  pickFile: "Documents/A/budget.xlsx",
                  top1_bp: 9_000,
                  margin_bp: 5_000,
                },
                latencyMs: 100,
              },
            },
          ])
        )
      );
    expect((await tie(1_001))[0]!.decision).toEqual({
      kind: "abstained",
      reason: "t1_below_threshold",
    });
    expect((await tie(2_000))[0]!.decision).toMatchObject({
      kind: "shown",
      file: "Documents/A/budget.xlsx",
    });

    // Two files of one name and modified date in two folders: the report knows which one each candidate is.
    const sameMtime = await liveLaneF(
      parseReplayJsonl(
        jsonl([
          {
            id: "same-name-same-mtime",
            split: "blind",
            opportunity: true,
            expectedFile: "Documents/A/budget.xlsx",
            text: "send the budget file",
            appBundleId: "com.tinyspeck.slackmacgap",
            files: [
              {
                name: "budget.xlsx",
                dir: "Documents/A",
                source: "user_dir_write",
                ageSec: 1_000,
                modifiedDaysAgo: 2,
              },
              {
                name: "budget.xlsx",
                dir: "Documents/B",
                source: "user_dir_write",
                ageSec: 2_000,
                modifiedDaysAgo: 2,
              },
            ],
          },
        ])
      ),
      {
        url: "https://ranker.invalid/v1/comma/proactive/file-decide",
        token: "t",
        workspaceId: "w1",
        clock: testClock(),
        fetch: async () =>
          new Response(
            JSON.stringify({
              ok: true,
              need_bp: 9_000,
              pick: "c0",
              top1_bp: 9_000,
              margin_bp: 5_000,
            })
          ),
      }
    );
    expect(
      layeredReport(sameMtime, { split: "blind", rankerMeasured: true })
    ).toMatchObject({
      candidateRecall: { count: 1, of: 1 },
      ranker: { precision: { count: 1, of: 1 }, recallOfReached: { count: 1, of: 1 } },
    });

    // A recorded answer is written by whoever wrote the case, so a blind case may carry none.
    expect(() =>
      parseReplayJsonl(
        jsonl([
          {
            id: "cheating-blind",
            split: "blind",
            opportunity: true,
            expectedFile: "PRD-checkout.md",
            text: "PRD 文档发你",
            appBundleId: "com.tinyspeck.slackmacgap",
            files: [
              { name: "PRD-checkout.md", source: "user_dir_write", ageSec: 3_600 },
            ],
            ranker: {
              answer: {
                need_bp: 9_000,
                pickFile: "PRD-checkout.md",
                top1_bp: 9_000,
                margin_bp: 5_000,
              },
              latencyMs: 100,
            },
          },
        ])
      )
    ).toThrow(/a blind case carries no recorded ranker answer/);
  });

  it("takes a window's document only with where the focus was, and no other file with it", () => {
    const moment = (file: Record<string, unknown>) =>
      jsonl([
        {
          id: "focus-of-the-document",
          split: "regression",
          opportunity: false,
          text: "发你",
          appBundleId: "com.tinyspeck.slackmacgap",
          files: [file],
        },
      ]);
    expect(() =>
      parseReplayJsonl(moment({ name: "plan.pdf", source: "ax_document", ageSec: 30 }))
    ).toThrow(
      /case focus-of-the-document: the window's document plan\.pdf needs composerFocus/
    );
    expect(() =>
      parseReplayJsonl(
        moment({
          name: "plan.pdf",
          source: "user_dir_write",
          ageSec: 30,
          composerFocus: false,
        })
      )
    ).toThrow(
      /case focus-of-the-document: plan\.pdf \(user_dir_write\) takes no composerFocus/
    );
    expect(
      parseReplayJsonl(
        moment({
          name: "plan.pdf",
          source: "ax_document",
          ageSec: 30,
          composerFocus: true,
        })
      )
    ).toHaveLength(1);
  });
});
