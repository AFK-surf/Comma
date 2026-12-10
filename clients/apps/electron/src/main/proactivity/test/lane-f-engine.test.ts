import { describe, expect, it } from "vitest";

import { ProactivityGovernance, ProactivityTelemetry } from "../arbiter-and-governance";
import { HotFilePool, type HotFileSource } from "../hot-file-pool";
import {
  appCategory,
  LaneFEngine,
  type FileDecideRequest,
  type FileDecideResponse,
  type LaneFInput,
} from "../lane-f-engine";
import { HOME, testClock } from "./fakes";

function setup({
  answer,
  spotlight = [],
}: {
  answer?: (
    request: FileDecideRequest
  ) => FileDecideResponse | null | Promise<FileDecideResponse | null>;
  spotlight?: string[];
} = {}) {
  const clock = testClock();
  const pool = new HotFilePool({ clock, homeDirectory: HOME });
  const governance = new ProactivityGovernance(clock);
  const requests: FileDecideRequest[] = [];
  const missing = new Set<string>();
  const engine = new LaneFEngine({
    clock,
    pool,
    governance,
    telemetry: new ProactivityTelemetry(clock),
    homeDirectory: HOME,
    statProbe: async (path) =>
      missing.has(path) ? null : { inodeKey: `1:${path.length}`, mtimeMs: 1 },
    spotlight: async () => spotlight,
    ...(answer
      ? {
          fileDecide: async (request: FileDecideRequest) => {
            requests.push(request);
            return answer(request);
          },
        }
      : {}),
  });
  const add = (name: string, source: HotFileSource, directory = "Downloads") =>
    pool.admit({
      path: `${HOME}/${directory}/${name}`,
      source,
      sourceEdge: "com.tinyspeck.slackmacgap",
    });
  let current = true;
  const input = (text: string, overrides: Partial<LaneFInput> = {}): LaneFInput => ({
    text,
    appBundleId: "com.tinyspeck.slackmacgap",
    placeLabels: ["com.tinyspeck.slackmacgap"],
    scopeKey: "scope-1",
    settledAtMs: clock.now(),
    guard: { authEpoch: 0, contextEpoch: 1, windowId: 42, inputTextHash: "h" },
    isGuardCurrent: () => current,
    isDismissed: () => false,
    localOnly: false,
    localMatchEnabled: true,
    cloudRankEnabled: true,
    ...overrides,
  });
  return {
    clock,
    pool,
    governance,
    engine,
    requests,
    missing,
    add,
    input,
    moveContext: () => {
      current = false;
    },
  };
}

const ignore = () => undefined;
const sure: FileDecideResponse = {
  need_bp: 9_000,
  pick: "c0",
  top1_bp: 9_000,
  margin_bp: 5_000,
};

describe("LaneFEngine T0", () => {
  it("never offers the newest file for a text that names another one (Please attach blue.pdf)", async () => {
    const t = setup();
    t.add("red.pdf", "download_complete");
    expect(await t.engine.decide(t.input("Please attach blue.pdf"))).toEqual({
      kind: "abstain",
      reason: "named_file_not_found",
    });
    const u = setup({ spotlight: [`${HOME}/Documents/blue.pdf`] });
    u.add("red.pdf", "download_complete");
    expect(await u.engine.decide(u.input("Please attach blue.pdf"))).toMatchObject({
      kind: "show",
      via: "T0-B",
      candidate: { file: { fileName: "blue.pdf" } },
    });
  });

  it("never takes a word of another name for the named file (budget.pdf is not budget-v2.pdf)", async () => {
    const t = setup();
    t.add("budget.pdf", "download_complete");
    expect(await t.engine.decide(t.input("Please attach budget-v2.pdf"))).toEqual({
      kind: "abstain",
      reason: "named_file_not_found",
    });
    // A name with spaces, quoted in full, is the file.
    const u = setup();
    u.add("Q4 Review.pdf", "download_complete");
    expect(
      await u.engine.decide(u.input("Please attach “Q4 Review.pdf”"))
    ).toMatchObject({
      kind: "show",
      via: "T0-B",
    });
  });

  it("reads a quoted name whole, and keeps file extensions that are also domains", async () => {
    const t = setup();
    t.add("budget.pdf", "download_complete");
    expect(await t.engine.decide(t.input("Please attach “Q4 budget.pdf”"))).toEqual({
      kind: "abstain",
      reason: "named_file_not_found",
    });
    const u = setup();
    u.add("other.ai", "download_complete");
    expect(await u.engine.decide(u.input("Please attach the file logo.ai"))).toEqual({
      kind: "abstain",
      reason: "named_file_not_found",
    });
  });

  it("reads a named file whole, brackets and plus signs included", async () => {
    for (const [pool, text, expected] of [
      ["unrelated.pdf", "Please attach Budget (2).pdf", null],
      // A name with spaces is named by quoting it; unquoted it cannot be told from the words before it.
      ["Budget (2).pdf", "Please attach “Budget (2).pdf”", "Budget (2).pdf"],
      ["Budget (2).pdf", "Please attach Budget (2).pdf", null],
      ["Q4 Budget.pdf", "Please attach Final Q4 Budget.pdf", null],
      [
        "Final Q4 Budget.pdf",
        "Please attach “Final Q4 Budget.pdf”",
        "Final Q4 Budget.pdf",
      ],
      // A name glued to CJK text has no proven bounds: a mention that offers nothing.
      ["red.pdf", "请把blue.pdf发给我", null],
      ["blue.pdf", "请把blue.pdf发给我", null],
      ["blue.pdf", "Please attach 项目blue.pdf", null],
      ["blue.pdf", "请把 blue.pdf 发给我", "blue.pdf"],
      ["blue.pdf", "请把“blue.pdf”发给我", "blue.pdf"],
      // A word before the name that could be part of it (`Q4`, `Statement of`, `Guide to the`) leaves bounds unproven.
      ["Budget.pdf", "Please attach Final Q4 Budget.pdf", null],
      ["Work.pdf", "Please attach Statement of Work.pdf", null],
      ["Notes.pdf", "Please attach Quarterly Review Notes.pdf", null],
      ["Notes.pdf", "Please attach Notes.pdf", "Notes.pdf"],
      [
        "Quarterly Review Notes.pdf",
        "Please attach “Quarterly Review Notes.pdf”",
        "Quarterly Review Notes.pdf",
      ],
      ["Galaxy.pdf", "Please attach Guide to the Galaxy.pdf", null],
      ["Smith.pdf", "Please attach Dr. Smith.pdf", null],
      ["John.pdf", "Please attach Smith, John.pdf", null],
      ["Work.pdf", "Please attach Work.pdf", "Work.pdf"],
      // A quoted name that already carries an extension matches only that exact name, never a compound extension.
      ["logo.ai.zip", "Please attach “logo.ai”", null],
      ["logo.ai", "Please attach “logo.ai”", "logo.ai"],
      ["blue.pdf", "Please attach blue.pdf", "blue.pdf"],
      ["logo.ai", "Please attach the file logo.ai", "logo.ai"],
      ["draft.pdf", "Please attach budget+draft.pdf", null],
      ["budget+draft.pdf", "Please attach budget+draft.pdf", "budget+draft.pdf"],
      // A bracketed tail is no name of its own; an inner extension is not the token's end.
      ["(2).pdf", "Please attach Budget (2).pdf", null],
      ["budget.pdf", "Please attach budget.pdf.zip", null],
      ["budget.pdf", "Please attach budget.pdf.", "budget.pdf"],
    ] as const) {
      const t = setup();
      t.add(pool, "download_complete");
      const decision = await t.engine.decide(t.input(text));
      if (expected === null)
        expect(decision).toEqual({ kind: "abstain", reason: "named_file_not_found" });
      else
        expect(decision).toMatchObject({
          kind: "show",
          via: "T0-B",
          candidate: { file: { fileName: expected } },
        });
    }
  });

  it("does not bring a dismissed file back through Spotlight", async () => {
    const t = setup({ spotlight: [`${HOME}/Documents/blue.pdf`] });
    expect(
      await t.engine.decide(
        t.input("Please attach blue.pdf", {
          isDismissed: (path) => path === `${HOME}/Documents/blue.pdf`,
        })
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
  });

  it("offers the one screenshot just taken when the person says to send it (T0-A)", async () => {
    const t = setup();
    t.add("Screenshot 2026-01-15 at 12.00.00.png", "screenshot", "Desktop");
    const decision = await t.engine.decide(t.input("我把截图发你"));
    expect(decision).toMatchObject({ kind: "show", via: "T0-A" });
  });

  it("does not treat an autosaved or synced file as just made, nor 'look at this' as a send", async () => {
    const t = setup();
    t.add("report.png", "user_dir_write", "Documents");
    expect(await t.engine.decide(t.input("我把截图发你"))).toMatchObject({
      kind: "abstain",
    });
    const u = setup();
    u.add("Screenshot 1.png", "screenshot", "Desktop");
    expect(await u.engine.decide(u.input("看一下这个"))).toMatchObject({
      kind: "abstain",
    });
  });

  it("stays quiet when two new files compete or the one was already offered", async () => {
    const t = setup();
    t.add("Screenshot 1.png", "screenshot", "Desktop");
    t.add("Screenshot 2.png", "screenshot", "Desktop");
    expect(await t.engine.decide(t.input("send the screenshot"))).toMatchObject({
      kind: "abstain",
    });
    const u = setup();
    u.add("Screenshot 1.png", "screenshot", "Desktop");
    u.pool.markRecommended(`${HOME}/Desktop/Screenshot 1.png`);
    expect(await u.engine.decide(u.input("send the screenshot"))).toMatchObject({
      kind: "abstain",
    });
  });

  it("offers the one file named outright from a trusted source (T0-B)", async () => {
    const t = setup();
    t.add("Q3-roadmap-v2.pdf", "download_complete");
    t.add("invoice.pdf", "download_complete");
    await t.clock.advanceTo(t.clock.now() + 600_000);
    const decision = await t.engine.decide(
      t.input("I'll attach Q3-roadmap-v2.pdf here")
    );
    expect(decision).toMatchObject({ kind: "show", via: "T0-B" });
  });

  it("never offers a file whose stat failed (gone or on a slow volume)", async () => {
    const t = setup();
    t.add("Screenshot 1.png", "screenshot", "Desktop");
    t.missing.add(`${HOME}/Desktop/Screenshot 1.png`);
    expect(await t.engine.decide(t.input("我把截图发你"))).toMatchObject({
      kind: "abstain",
    });
  });
});

describe("LaneFEngine T1", () => {
  it("sends only redacted text and file metadata, and shows the ranker's confident pick", async () => {
    const t = setup({ answer: () => sure });
    t.add("budget.xlsx", "user_dir_write", "Documents");
    t.add("budget-old.xlsx", "user_dir_write", "Documents");
    const decision = await t.engine.decide(
      t.input("send lin@example.com the budget file", {
        appBundleId: "com.tinyspeck.slackmacgap",
      })
    );
    expect(decision).toMatchObject({ kind: "show", via: "T1" });
    expect(t.requests).toHaveLength(1);
    const request = t.requests[0]!;
    expect(Object.keys(request).toSorted()).toEqual(
      ["app_category", "candidates", "input_text", "remaining_budget_ms"].toSorted()
    );
    expect(request.input_text).toBe("send [email] the budget file");
    expect(request.app_category).toBe("chat");
    expect(request.remaining_budget_ms).toBeLessThanOrEqual(500);
    expect(request.candidates.map((candidate) => candidate.id)).toEqual(["c0", "c1"]);
    expect(request.candidates.map((candidate) => candidate.intent)).toEqual([
      "saved",
      "saved",
    ]);
    for (const candidate of request.candidates)
      expect(Object.keys(candidate).toSorted()).toEqual([
        "age_sec",
        "edge_match",
        "ext",
        "id",
        "intent",
        "name",
      ]);
  });

  it("names every source and app in the server's closed lists", async () => {
    const t = setup({ answer: () => ({ ...sure, pick: "none" }) });
    t.add("budget-a.xlsx", "screenshot");
    t.add("budget-b.xlsx", "clipboard_file_url");
    t.add("budget-c.xlsx", "download_complete");
    t.add("budget-d.xlsx", "comma_attachment");
    t.add("budget-e.xlsx", "ax_document");
    t.add("budget-f.xlsx", "user_dir_write");
    await t.clock.advanceTo(t.clock.now() + 600_000);
    await t.engine.decide(t.input("send the budget file"));
    expect(
      t.requests[0]!.candidates.map((candidate) => candidate.intent).toSorted()
    ).toEqual([
      "clipboard",
      "comma_attachment",
      "document",
      "download",
      "saved",
      "screenshot",
    ]);
    expect(appCategory("com.apple.mail")).toBe("mail");
    expect(appCategory("com.microsoft.Word")).toBe("doc");
    expect(appCategory("com.linear")).toBe("issue");
    expect(appCategory("com.tinyspeck.slackmacgap")).toBe("chat");
  });

  it("still ranks remotely with the local answer off, and stays quiet with both off", async () => {
    const t = setup({ answer: () => sure });
    t.add("Screenshot 1.png", "screenshot", "Desktop");
    expect(
      await t.engine.decide(t.input("我把截图发你", { localMatchEnabled: false }))
    ).toMatchObject({ kind: "show", via: "T1" });
    expect(t.requests).toHaveLength(1);
    expect(
      await t.engine.decide(
        t.input("我把截图发你", {
          scopeKey: "s2",
          localMatchEnabled: false,
          cloudRankEnabled: false,
        })
      )
    ).toMatchObject({ kind: "abstain", reason: "local_match_off" });
    expect(t.requests).toHaveLength(1);
  });

  it("abstains below any threshold or on 'none'", async () => {
    for (const answer of [
      { ...sure, need_bp: 6_000 },
      { ...sure, pick: "none" },
      { ...sure, top1_bp: 7_000 },
      { ...sure, margin_bp: 1_000 },
    ]) {
      const t = setup({ answer: () => answer });
      t.add("budget.xlsx", "user_dir_write", "Documents");
      expect(await t.engine.decide(t.input("send the budget file"))).toMatchObject({
        kind: "abstain",
        reason: "t1_below_threshold",
      });
    }
  });

  it("drops an answer that arrives after the context moved", async () => {
    let move: () => void = ignore;
    const t = setup({
      answer: () => {
        move();
        return sure;
      },
    });
    move = t.moveContext;
    t.add("budget.xlsx", "user_dir_write", "Documents");
    expect(await t.engine.decide(t.input("send the budget file"))).toMatchObject({
      kind: "abstain",
      reason: "context_moved",
    });
  });

  it("drops an answer past the 500 ms budget and never calls with under 150 ms left", async () => {
    const t = setup({ answer: () => new Promise(() => undefined) });
    t.add("budget.xlsx", "user_dir_write", "Documents");
    const pending = t.engine.decide(t.input("send the budget file"));
    // The call is under way (its deadline timer set) before the time passes.
    await t.clock.advanceTo(t.clock.now());
    await t.clock.advanceTo(t.clock.now() + 500);
    expect(await pending).toMatchObject({ kind: "abstain", reason: "t1_no_answer" });

    const u = setup({ answer: () => sure });
    u.add("budget.xlsx", "user_dir_write", "Documents");
    const settledAtMs = u.clock.now();
    await u.clock.advanceTo(settledAtMs + 360);
    expect(
      await u.engine.decide(u.input("send the budget file", { settledAtMs }))
    ).toMatchObject({
      kind: "abstain",
      reason: "t1_budget",
    });
    expect(u.requests).toHaveLength(0);
  });

  it("calls at most twice per scope, never with T1 off, and keeps a bulk paste local", async () => {
    const t = setup({ answer: () => ({ ...sure, pick: "none" }) });
    t.add("budget.xlsx", "user_dir_write", "Documents");
    for (let i = 0; i < 3; i++) await t.engine.decide(t.input("send the budget file"));
    expect(t.requests).toHaveLength(2);
    expect(
      await t.engine.decide(
        t.input("send the budget file", { scopeKey: "s2", cloudRankEnabled: false })
      )
    ).toMatchObject({ reason: "t1_off" });
    expect(
      await t.engine.decide(
        t.input("send the budget file", { scopeKey: "s3", localOnly: true })
      )
    ).toMatchObject({ reason: "bulk_paste_local_only" });
    expect(t.requests).toHaveLength(2);
  });

  it("stops at the daily T1 limit", async () => {
    const t = setup({ answer: () => ({ ...sure, pick: "none" }) });
    t.add("budget.xlsx", "user_dir_write", "Documents");
    for (let i = 0; i < 120; i++) expect(t.governance.takeT1Call()).toBe(true);
    expect(await t.engine.decide(t.input("send the budget file"))).toMatchObject({
      reason: "t1_daily_limit",
    });
    expect(t.requests).toHaveLength(0);
  });
});
