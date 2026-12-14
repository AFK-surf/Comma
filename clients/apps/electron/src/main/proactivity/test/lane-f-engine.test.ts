import { describe, expect, it } from "vitest";

import { ProactivityGovernance, ProactivityTelemetry } from "../arbiter-and-governance";
import { createSpotlightProbe } from "../file-probes";
import { fileMatchesTargets, parseFileMention } from "../file-target";
import { HotFilePool, type HotFileSource } from "../hot-file-pool";
import {
  appCategory,
  contextTokenOverlap,
  DESKTOP_T1_MIN_GAP_MS,
  fileDecideIntent,
  LaneFEngine,
  localDate,
  MAX_BROWSER_T1_CALLS_PER_SCOPE,
  MAX_T1_ATTEMPTS_PER_SCOPE,
  MAX_T1_CALLS_PER_SCOPE,
  simpleTokenOverlap,
  T_F_MARGIN_BP,
  T_F_NEED_BP,
  T_F_PICK_BP,
  truncateCandidateFileName,
  T1_BUDGET_MS,
  type FileDecideRequest,
  type FileDecideResponse,
  type LaneFInput,
} from "../lane-f-engine";
import { laneFEntry } from "../scope-and-veto";
import type { WorkingSet } from "../working-set";
import { HOME, testClock } from "./fakes";

function setup({
  answer,
  spotlight = [],
  mtimes = {},
  workingSet,
  monotonic,
}: {
  answer?: (
    request: FileDecideRequest
  ) => Promise<FileDecideResponse | null> | FileDecideResponse | null;
  spotlight?: string[];
  mtimes?: Record<string, number>;
  workingSet?: Pick<WorkingSet, "frontAgoMs">;
  monotonic?: () => number;
} = {}) {
  const clock = testClock();
  const engineClock = monotonic
    ? {
        now: () => clock.now(),
        monotonicNowMs: monotonic,
        setTimer: (ms: number, run: () => void) => clock.setTimer(ms, run),
      }
    : clock;
  const pool = new HotFilePool({ clock, homeDirectory: HOME });
  const recallPool = new HotFilePool({ clock, homeDirectory: HOME });
  const governance = new ProactivityGovernance(clock);
  const telemetry = new ProactivityTelemetry(clock);
  const requests: FileDecideRequest[] = [];
  const missing = new Set<string>();
  const engine = new LaneFEngine({
    clock: engineClock,
    pool,
    recallPool,
    governance,
    telemetry,
    homeDirectory: HOME,
    ...(workingSet ? { workingSet } : {}),
    statProbe: async (path) =>
      missing.has(path)
        ? null
        : {
            inodeKey: path,
            mtimeMs: mtimes[path.split("/").pop()!] ?? clock.now(),
          },
    spotlight: async () => ({ paths: spotlight, truncated: false }),
    ...(answer
      ? {
          fileDecide: (request) => {
            requests.push(request);
            return Promise.resolve(answer(request));
          },
        }
      : {}),
  });
  const add = (
    name: string,
    source: HotFileSource = "download_complete",
    dir = "Downloads",
    to?: HotFilePool
  ) => {
    const path = `${HOME}/${dir}/${name}`;
    (to ?? pool).admit({ path, source });
    return path;
  };
  const input = (text: string, overrides: Partial<LaneFInput> = {}): LaneFInput => ({
    text,
    appBundleId: "com.tinyspeck.slackmacgap",
    placeLabels: [],
    scopeKey: "scope-1",
    settledAtMs: clock.now(),
    guard: { authEpoch: 0, contextEpoch: 1, windowId: 42, inputTextHash: "h" },
    isGuardCurrent: () => true,
    isDismissed: () => false,
    localOnly: false,
    localMatchEnabled: true,
    cloudRankEnabled: true,
    ...overrides,
  });
  return {
    clock,
    pool,
    recallPool,
    governance,
    telemetry,
    engine,
    requests,
    missing,
    add,
    input,
  };
}

const sure: FileDecideResponse = {
  need_bp: T_F_NEED_BP,
  pick: "c0",
  top1_bp: T_F_PICK_BP,
  margin_bp: T_F_MARGIN_BP,
};

const pick =
  (name: string) =>
  (request: FileDecideRequest): FileDecideResponse => {
    const index = request.candidates.findIndex((c) => c.name === name);
    return { ...sure, pick: index >= 0 ? `c${index}` : "none" };
  };

describe("LaneFEngine Step 1: exact-filename 0 ms fast path (T0-A)", () => {
  it("shows a unique trusted file named with its extension at 0 ms without calling T1", async () => {
    const t = setup({ answer: () => sure });
    t.add("Q4-budget.xlsx", "download_complete");
    const decision = await t.engine.decide(t.input("Please attach Q4-budget.xlsx"));
    expect(decision).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "Q4-budget.xlsx" } },
    });
    expect(t.requests).toHaveLength(0);
  });

  it("never offers another file when an explicit file name is missing", async () => {
    const t = setup({ answer: () => sure });
    t.add("red.pdf", "download_complete");
    const decision = await t.engine.decide(t.input("Please attach blue.pdf"));
    expect(decision).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(t.requests).toHaveLength(0);
  });

  it("matches quoted names with extensions, brackets, plus signs, and Spotlight exact hits", async () => {
    const t = setup({
      spotlight: [`${HOME}/Documents/Final [Q4]+2.pdf`],
    });
    const decision = await t.engine.decide(t.input("Sending “Final [Q4]+2.pdf” now"));
    expect(decision).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "Final [Q4]+2.pdf" }, viaSpotlight: true },
    });
  });

  it("does not bring a dismissed or stat-missing file back through Spotlight", async () => {
    const path = `${HOME}/Documents/blue.pdf`;
    const t = setup({ spotlight: [path] });
    expect(
      await t.engine.decide(
        t.input("Please attach blue.pdf", { isDismissed: (p) => p === path })
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });

    const missing = setup();
    missing.add("blue.pdf");
    missing.missing.add(`${HOME}/Downloads/blue.pdf`);
    expect(
      await missing.engine.decide(missing.input("Please attach blue.pdf"))
    ).toEqual({
      kind: "abstain",
      reason: "named_file_not_found",
    });
  });

  it("blocks hard refusals from both T0-A and T1 even when a fresh or named file exists", async () => {
    const t = setup({ answer: () => sure });
    t.add("Screenshot 1.png", "screenshot", "Desktop");
    t.add("red.pdf", "download_complete");

    expect(laneFEntry("先不发了，看下这个")).toEqual({ kind: "refused" });
    expect(await t.engine.decide(t.input("先不发了，看下这个"))).toEqual({
      kind: "abstain",
      reason: "hard_refusal",
    });
    expect(await t.engine.decide(t.input("Please don't attach red.pdf"))).toEqual({
      kind: "abstain",
      reason: "hard_refusal",
    });
    expect(t.requests).toHaveLength(0);
  });

  it("preserves NFC filename identity, treats generic extensions as named, and matches standalone CJK filenames", async () => {
    // 1. NFC vs NFKC: Q².pdf must not fold to Q2.pdf.
    const nfc = setup({ answer: () => sure });
    nfc.add("Q2.pdf", "download_complete");
    expect(await nfc.engine.decide(nfc.input("Please attach Q².pdf"))).toEqual({
      kind: "abstain",
      reason: "named_file_not_found",
    });
    expect(nfc.requests).toHaveLength(0);
    expect(await nfc.engine.decide(nfc.input("Please attach Q2.pdf"))).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "Q2.pdf" } },
    });

    // 2. Generic extension (`missing.xml`) is treated as named -> named_file_not_found, 0 requests.
    const xml = setup({ answer: () => sure });
    xml.add("report.pdf", "download_complete");
    expect(await xml.engine.decide(xml.input("Please attach missing.xml"))).toEqual({
      kind: "abstain",
      reason: "named_file_not_found",
    });
    expect(xml.requests).toHaveLength(0);
    // Web domains (`example.io`, `app.dev`) and `e.g.`/`v1.2` do NOT falsely trigger named_file_not_found.
    expect(
      await xml.engine.decide(xml.input("Send report for example.io (e.g. v1.2)"))
    ).toMatchObject({ kind: "show", via: "T1" });

    // 3. Standalone CJK filename without quotes hits T0-A directly.
    const cjk = setup({ answer: () => sure });
    cjk.add("报告.pdf", "download_complete");
    expect(await cjk.engine.decide(cjk.input("报告.pdf"))).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "报告.pdf" } },
    });
    expect(cjk.requests).toHaveLength(0);

    // 4. Quoted 1-char / >8-char extensions and `@`-bearing filenames are named -> named_file_not_found, 0 requests;
    //    bare/punctuated/quoted emails are excluded and still reach T1.
    const edge = setup({ answer: () => sure });
    edge.add("report.pdf", "download_complete");
    for (const missingNamed of [
      "Please attach “main.c”",
      "Please attach “diagram.drawiofile”",
      "Please attach report@2.pdf",
    ]) {
      expect(await edge.engine.decide(edge.input(missingNamed)), missingNamed).toEqual({
        kind: "abstain",
        reason: "named_file_not_found",
      });
    }
    expect(edge.requests).toHaveLength(0);
    for (const emailText of [
      "send report to lin@example.com, please",
      "send report to “lin@example.com”",
    ]) {
      expect(await edge.engine.decide(edge.input(emailText)), emailText).toMatchObject({
        kind: "show",
        via: "T1",
      });
    }

    // 5. Single-source exclusion & leading-space disk basename preservation:
    //    email/domain-named disk files must not match via nameWrittenWhole, and " report.pdf" != "report.pdf".
    const emailFile = setup({ answer: () => sure });
    emailFile.add("lin@example.com", "download_complete");
    expect(
      await emailFile.engine.decide(
        emailFile.input("Send lin@example.com the file “report.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(emailFile.requests).toHaveLength(0);

    const domainFile = setup({ answer: () => sure });
    domainFile.add("example.com", "download_complete");
    expect(
      await domainFile.engine.decide(
        domainFile.input("Send example.com the file “report.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(domainFile.requests).toHaveLength(0);

    const leadingSpace = setup({ answer: () => sure });
    leadingSpace.add(" report.pdf", "download_complete");
    expect(
      await leadingSpace.engine.decide(leadingSpace.input("Please attach report.pdf"))
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(leadingSpace.requests).toHaveLength(0);

    // Positive controls: exact single-token and multi-word unquoted names still hit T0-A.
    const multiWord = setup({ answer: () => sure });
    multiWord.add("Final Q4 Budget.pdf", "download_complete");
    expect(
      await multiWord.engine.decide(multiWord.input("Please send Final Q4 Budget.pdf"))
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "Final Q4 Budget.pdf" } },
    });
    expect(multiWord.requests).toHaveLength(0);
  });

  it("enforces single-NFC span invariant across quote boundaries, URLs, emails, punctuation, and leading spaces", async () => {
    // 1. Quotes must never be rewritten into spaces or treated as unquoted word boundaries.
    for (const poolFile of ["Final Report.pdf", "Report.pdf"]) {
      const t = setup({ answer: () => sure });
      t.add(poolFile, "download_complete");
      expect(
        await t.engine.decide(t.input("Please attach Final“Q4”Report.pdf")),
        poolFile
      ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
      expect(t.requests).toHaveLength(0);
    }

    // 2. Quoted CJK filename surrounded by CJK text hits T0-A directly.
    const quotedCjk = setup({ answer: () => sure });
    quotedCjk.add("报告.pdf", "download_complete");
    expect(
      await quotedCjk.engine.decide(quotedCjk.input("请发“报告.pdf”给我"))
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "报告.pdf" } },
    });
    expect(quotedCjk.requests).toHaveLength(0);

    // 3. Full URL (including query/path) contributes 0 to mentions; a following standalone file is still matched.
    expect(parseFileMention("Send https://example.com/?report.pdf")).toEqual({
      hasExplicitMention: false,
      mentionCount: 0,
      targets: [],
      spotlightQuery: null,
    });
    const afterUrl = setup({ answer: () => sure });
    afterUrl.add("other.pdf", "download_complete");
    afterUrl.add("report.pdf", "download_complete");
    expect(
      await afterUrl.engine.decide(
        afterUrl.input("Send https://example.com/?other.pdf and report.pdf")
      )
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "report.pdf" } },
    });
    expect(afterUrl.requests).toHaveLength(0);

    // 4. Multi-word disk name overlapping an excluded email must never match.
    const multiWordEmail = setup({ answer: () => sure });
    multiWordEmail.add("to lin@example.com", "download_complete");
    expect(
      await multiWordEmail.engine.decide(
        multiWordEmail.input("Send to lin@example.com the file “report.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(multiWordEmail.requests).toHaveLength(0);

    // 5. Unquoted filename followed by CJK comma hits T0-A directly.
    const cjkComma = setup({ answer: () => sure });
    cjkComma.add("report.pdf", "download_complete");
    expect(
      await cjkComma.engine.decide(cjkComma.input("发你 report.pdf，谢谢"))
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "report.pdf" } },
    });
    expect(cjkComma.requests).toHaveLength(0);

    // 6. Quoted filename preserves leading spaces verbatim (" report.pdf" != "report.pdf").
    const quotedSpace = setup({ answer: () => sure });
    quotedSpace.add(" report.pdf", "download_complete");
    quotedSpace.add("report.pdf", "download_complete");
    expect(
      await quotedSpace.engine.decide(quotedSpace.input("Please attach “ report.pdf”"))
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: " report.pdf" } },
    });
    expect(quotedSpace.requests).toHaveLength(0);
  });

  it("handles balanced URL parens, leading-underscore/long quoted names, multi-file uniqueness, and contractions", async () => {
    // 1. Balanced parens inside URL keep entire URL excluded; outer closing paren is trimmed.
    const urlParen = setup({ answer: () => sure });
    urlParen.add("report.pdf", "download_complete");
    expect(
      await urlParen.engine.decide(
        urlParen.input("Send https://example.com/view(v2)?report.pdf and “agenda.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(urlParen.requests).toHaveLength(0);
    expect(
      parseFileMention("(https://example.com/?report.pdf)").hasExplicitMention
    ).toBe(false);

    // 2. Leading `_` filenames and 121-char quoted filenames are treated as explicit mentions -> named_file_not_found.
    const underscoreAndLong = setup({ answer: () => sure });
    underscoreAndLong.add("report.pdf", "download_complete");
    const longQuotedName = `${"x".repeat(119)}.q`; // 121 chars
    for (const text of [
      "Please attach _missing.pdf",
      `Please attach “${longQuotedName}”`,
    ]) {
      expect(
        await underscoreAndLong.engine.decide(underscoreAndLong.input(text)),
        text
      ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    }
    expect(underscoreAndLong.requests).toHaveLength(0);

    // 3. Two explicit filenames in one message never T0-A straight to one; routes to T1 instead.
    const multiFile = setup({ answer: pick("report.pdf") });
    multiFile.add("report.pdf", "download_complete");
    multiFile.add("budget.pdf", "download_complete");
    expect(
      await multiFile.engine.decide(
        multiFile.input("Please attach report.pdf or budget.pdf")
      )
    ).toMatchObject({ kind: "show", via: "T1" });
    expect(multiFile.requests).toHaveLength(1);

    // 4. Contractions like "Here's" / "Here’s" preserve apostrophe and hit T0-A.
    for (const text of ["Here's report.pdf", "Here’s report.pdf"]) {
      const contraction = setup({ answer: () => sure });
      contraction.add("report.pdf", "download_complete");
      expect(
        await contraction.engine.decide(contraction.input(text)),
        text
      ).toMatchObject({
        kind: "show",
        via: "T0-A",
        candidate: { file: { fileName: "report.pdf" } },
      });
      expect(contraction.requests).toHaveLength(0);
    }

    // 5. RFC 3986 apostrophe in URL stays excluded; emoji and leading-dot filenames are recognized as explicit mentions.
    const urlApostrophe = setup({ answer: () => sure });
    urlApostrophe.add("report.pdf", "download_complete");
    expect(
      await urlApostrophe.engine.decide(
        urlApostrophe.input(
          "Send https://example.org/O'Brien?report.pdf and “agenda.pdf”"
        )
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(urlApostrophe.requests).toHaveLength(0);

    const specialStarts = setup({ answer: () => sure });
    specialStarts.add("report.pdf", "download_complete");
    for (const text of ["Please attach 📊budget.pdf", "Please attach .cover.pdf"]) {
      expect(
        await specialStarts.engine.decide(specialStarts.input(text)),
        text
      ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    }
    expect(specialStarts.requests).toHaveLength(0);

    const dotMention = parseFileMention("Please attach .cover.pdf");
    expect(dotMention).toEqual({
      hasExplicitMention: true,
      mentionCount: 1,
      targets: [{ kind: "file_name", name: ".cover.pdf", start: 14, end: 24 }],
      spotlightQuery: ".cover.pdf",
    });
    expect(
      fileMatchesTargets(".cover.pdf", "Please attach .cover.pdf", dotMention.targets)
    ).toBe(true);

    const emojiFile = setup({ answer: () => sure });
    emojiFile.add("📊budget.pdf", "download_complete");
    expect(
      await emojiFile.engine.decide(emojiFile.input("Please attach 📊budget.pdf"))
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "📊budget.pdf" } },
    });
    expect(emojiFile.requests).toHaveLength(0);

    // 6. RFC 5322 apostrophe in quoted/unquoted email is excluded.
    const quotedEmailOk = setup({ answer: () => sure });
    quotedEmailOk.add("agenda.pdf", "download_complete");
    expect(
      await quotedEmailOk.engine.decide(
        quotedEmailOk.input("Send to “o'brien@example.com” the file “agenda.pdf”")
      )
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "agenda.pdf" } },
    });
    expect(quotedEmailOk.requests).toHaveLength(0);

    const quotedEmailOnly = setup({ answer: () => sure });
    quotedEmailOnly.add("o'brien@example.com", "download_complete");
    expect(
      await quotedEmailOnly.engine.decide(
        quotedEmailOnly.input("Send to “o'brien@example.com” the file “agenda.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(quotedEmailOnly.requests).toHaveLength(0);

    // 7. Schemeless web domain link with path/query is excluded end-to-end.
    const schemelessUrl = setup({ answer: () => sure });
    schemelessUrl.add("report.pdf", "download_complete");
    expect(
      await schemelessUrl.engine.decide(
        schemelessUrl.input("Send example.org/view?report.pdf and “agenda.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(schemelessUrl.requests).toHaveLength(0);

    // 8. Unquoted multi-word filename cold-queries Spotlight when hot pool is empty,
    //    filtering out unrelated Spotlight hits via the same exact multi-word span matcher.
    const spotlightMulti = setup({
      answer: () => sure,
      spotlight: [
        `${HOME}/Documents/Other Budget.pdf`,
        `${HOME}/Documents/Final Q4 Budget.pdf`,
      ],
    });
    expect(
      await spotlightMulti.engine.decide(
        spotlightMulti.input("Please attach Final Q4 Budget.pdf")
      )
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "Final Q4 Budget.pdf" }, viaSpotlight: true },
    });
    expect(spotlightMulti.requests).toHaveLength(0);

    // 9. Schemeless host:port/path URL is excluded, while a space-bearing quoted filename
    //    starting with a domain#tag is NOT misclassified as a link.
    const hostPortUrl = setup({ answer: () => sure });
    hostPortUrl.add("report.pdf", "download_complete");
    expect(
      await hostPortUrl.engine.decide(
        hostPortUrl.input("Send example.org:8443/view?report.pdf and “agenda.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(hostPortUrl.requests).toHaveLength(0);

    const quotedDomainMissing = setup({ answer: () => sure });
    quotedDomainMissing.add("unrelated.pdf", "download_complete");
    expect(
      await quotedDomainMissing.engine.decide(
        quotedDomainMissing.input("Please attach “example.org#42 Q4 report.pdf”")
      )
    ).toEqual({ kind: "abstain", reason: "named_file_not_found" });
    expect(quotedDomainMissing.requests).toHaveLength(0);

    const quotedDomainHit = setup({ answer: () => sure });
    quotedDomainHit.add("example.org#42 Q4 report.pdf", "download_complete");
    expect(
      await quotedDomainHit.engine.decide(
        quotedDomainHit.input("Please attach “example.org#42 Q4 report.pdf”")
      )
    ).toMatchObject({
      kind: "show",
      via: "T0-A",
      candidate: { file: { fileName: "example.org#42 Q4 report.pdf" } },
    });
    expect(quotedDomainHit.requests).toHaveLength(0);
  });

  it("never infers T0-A uniqueness when createSpotlightProbe truncates > 4 results", async () => {
    // 5 Spotlight hits for report.pdf; #1 and #5 exist on disk, #2..#4 fail stat.
    const clock = testClock();
    const paths5 = Array.from(
      { length: 5 },
      (_, i) => `${HOME}/Documents/d${i + 1}/report.pdf`
    );
    const probe5 = createSpotlightProbe(clock, {
      homeDirectory: HOME,
      run: async () => paths5.join("\n"),
    });
    const engine5 = new LaneFEngine({
      clock,
      pool: new HotFilePool({ clock, homeDirectory: HOME }),
      governance: new ProactivityGovernance(clock),
      telemetry: new ProactivityTelemetry(clock),
      homeDirectory: HOME,
      statProbe: async (p) =>
        p === paths5[0] || p === paths5[4]
          ? { inodeKey: p, mtimeMs: clock.now() }
          : null,
      spotlight: probe5,
    });
    expect(
      await engine5.decide({
        text: "Please attach report.pdf",
        appBundleId: "com.tinyspeck.slackmacgap",
        placeLabels: [],
        scopeKey: "s1",
        settledAtMs: clock.now(),
        settledAtMonoMs: clock.monotonicNowMs(),
        guard: { authEpoch: 0, contextEpoch: 1, windowId: 42, inputTextHash: "h" },
        isGuardCurrent: () => true,
        isDismissed: () => false,
        localOnly: false,
        localMatchEnabled: true,
        cloudRankEnabled: false,
      })
    ).toEqual({ kind: "abstain", reason: "t1_off" });

    // Control: 4 Spotlight hits where only #1 survives -> not truncated -> T0-A fires.
    const paths4 = paths5.slice(0, 4);
    const probe4 = createSpotlightProbe(clock, {
      homeDirectory: HOME,
      run: async () => paths4.join("\n"),
    });
    const engine4 = new LaneFEngine({
      clock,
      pool: new HotFilePool({ clock, homeDirectory: HOME }),
      governance: new ProactivityGovernance(clock),
      telemetry: new ProactivityTelemetry(clock),
      homeDirectory: HOME,
      statProbe: async (p) =>
        p === paths4[0] ? { inodeKey: p, mtimeMs: clock.now() } : null,
      spotlight: probe4,
    });
    expect(
      await engine4.decide({
        text: "Please attach report.pdf",
        appBundleId: "com.tinyspeck.slackmacgap",
        placeLabels: [],
        scopeKey: "s1",
        settledAtMs: clock.now(),
        settledAtMonoMs: clock.monotonicNowMs(),
        guard: { authEpoch: 0, contextEpoch: 1, windowId: 42, inputTextHash: "h" },
        isGuardCurrent: () => true,
        isDismissed: () => false,
        localOnly: false,
        localMatchEnabled: true,
        cloudRankEnabled: false,
      })
    ).toMatchObject({ kind: "show", via: "T0-A" });
  });

  it("never infers T0-A uniqueness from a truncated match list (> 8 candidates)", async () => {
    // 9 trusted paths named report.pdf; only #1 and #9 exist on disk (#2..#8 missing).
    // Truncating to 8 before stat would falsely see 1 survivor and fire T0-A.
    const t = setup({ answer: () => sure });
    for (let i = 1; i <= 9; i++) {
      const path = t.add("report.pdf", "download_complete", `Downloads/d${i}`);
      if (i >= 2 && i <= 8) t.missing.add(path);
    }
    expect(
      await t.engine.decide(
        t.input("Please attach report.pdf", { cloudRankEnabled: false })
      )
    ).toEqual({ kind: "abstain", reason: "t1_off" });

    // Control: 8 paths with only 1 survivor is not truncated -> T0-A fires.
    const ok = setup({ answer: () => sure });
    for (let i = 1; i <= 8; i++) {
      const path = ok.add("report.pdf", "download_complete", `Downloads/d${i}`);
      if (i >= 2) ok.missing.add(path);
    }
    expect(
      await ok.engine.decide(
        ok.input("Please attach report.pdf", { cloudRankEnabled: false })
      )
    ).toMatchObject({ kind: "show", via: "T0-A" });
  });

  it("re-checks freshness with current clock after stat probe completes", async () => {
    // Enters decide at 179,990 ms (fresh), stat probe takes 60 ms -> 180,050 ms (expired).
    const clock = testClock();
    const pool = new HotFilePool({ clock, homeDirectory: HOME });
    pool.admit({ path: `${HOME}/Desktop/shot.png`, source: "screenshot" });
    await clock.advanceTo(clock.now() + 179_990);
    const requests: FileDecideRequest[] = [];
    const engine = new LaneFEngine({
      clock,
      pool,
      governance: new ProactivityGovernance(clock),
      telemetry: new ProactivityTelemetry(clock),
      homeDirectory: HOME,
      statProbe: async (path) => {
        await clock.advanceTo(clock.now() + 60);
        return { inodeKey: path, mtimeMs: clock.now() };
      },
      spotlight: async () => ({ paths: [], truncated: false }),
      fileDecide: async (req) => {
        requests.push(req);
        return sure;
      },
    });
    expect(
      await engine.decide({
        text: "嗯嗯不错",
        appBundleId: "com.tinyspeck.slackmacgap",
        placeLabels: [],
        scopeKey: "s1",
        settledAtMs: clock.now(),
        settledAtMonoMs: clock.monotonicNowMs(),
        guard: { authEpoch: 0, contextEpoch: 1, windowId: 42, inputTextHash: "h" },
        isGuardCurrent: () => true,
        isDismissed: () => false,
        localOnly: false,
        localMatchEnabled: true,
        cloudRankEnabled: true,
      })
    ).toEqual({ kind: "abstain", reason: "no_evidence" });
    expect(requests).toHaveLength(0);
  });
});

describe("LaneFEngine Step 2: thin candidate collection (up to 8 slots)", () => {
  it("abstains on pure chitchat with no fresh file and no token overlap", async () => {
    const t = setup({ answer: () => sure });
    t.add("Q4-budget.xlsx", "download_complete");
    await t.clock.advanceTo(t.clock.now() + 600_000);
    expect(await t.engine.decide(t.input("哈哈好的收到"))).toEqual({
      kind: "abstain",
      reason: "no_evidence",
    });
    expect(t.requests).toHaveLength(0);
  });

  it("admits on a freshly made trusted file even without send or file cues", async () => {
    const t = setup({ answer: pick("Screenshot 1.png") });
    t.add("Screenshot 1.png", "screenshot", "Desktop");
    expect(await t.engine.decide(t.input("看看怎么样"))).toMatchObject({
      kind: "show",
      via: "T1",
      candidate: { file: { fileName: "Screenshot 1.png" } },
    });
    expect(t.requests).toHaveLength(1);
    expect(t.requests[0]!.candidates.map((c) => c.name)).toContain("Screenshot 1.png");
  });

  it("fills up to 8 slots: working set first, then token overlap, then recent fallback across pools", async () => {
    const frontPath = `${HOME}/Documents/active-front.pdf`;
    const t = setup({
      answer: () => ({ ...sure, pick: "none" }),
      workingSet: { frontAgoMs: (p) => (p === frontPath ? 30_000 : null) },
    });
    // 1. Old recent fallback files in recallPool (cross-language / relative-time candidates)
    for (let i = 1; i <= 7; i++) {
      t.add(`recent-${i}.pdf`, "spotlight_recent", "Documents", t.recallPool);
      await t.clock.advanceTo(t.clock.now() + 1_000);
    }
    // 2. Token overlap file
    t.add("Q4-budget.xlsx", "spotlight_recent", "Documents", t.recallPool);
    // 3. Working set (in front within 10 min)
    t.add("active-front.pdf", "ax_document", "Documents", t.recallPool);
    await t.clock.advanceTo(t.clock.now() + 600_000);
    // 4. Fresh trusted file
    t.add("fresh-shot.png", "screenshot", "Desktop");

    await t.engine.decide(t.input("把 Q4 预算发你"));
    expect(t.requests).toHaveLength(1);
    const names = t.requests[0]!.candidates.map((c) => c.name);
    expect(names).toHaveLength(8);
    expect(names[0]).toBe("fresh-shot.png");
    expect(names[1]).toBe("active-front.pdf");
    expect(names[2]).toBe("Q4-budget.xlsx");
    // Remaining 5 slots filled by most recent fallback files.
    expect(names.slice(3)).toEqual([
      "recent-7.pdf",
      "recent-6.pdf",
      "recent-5.pdf",
      "recent-4.pdf",
      "recent-3.pdf",
    ]);
  });

  it("computes simpleTokenOverlap for ASCII tokens and Han bigrams while ignoring common tokens", () => {
    expect(simpleTokenOverlap("发你 Q4 预算", "Q4-预算表.xlsx")).toBeGreaterThan(0);
    expect(simpleTokenOverlap("screenshot", "Screenshot 2026.png")).toBe(0);
  });
});

describe("LaneFEngine Step 3: model decision and monotonic 500 ms hard cutoff", () => {
  it("sends only redacted text and file metadata, and enforces thresholds and closed lists", async () => {
    const t = setup({ answer: () => sure });
    t.add("report.pdf", "download_complete");
    await t.clock.advanceTo(t.clock.now() + 600_000);

    const decision = await t.engine.decide(
      t.input("send report to lin@example.com with sk-proj-abcdefghijklmnopqrstuvwx")
    );
    expect(decision).toMatchObject({ kind: "show", via: "T1" });
    expect(t.requests[0]!.input_text).toBe("send report to [email] with [secret]");
    expect(t.requests[0]!.local_date).toBe(localDate(t.clock.now()));
    expect(appCategory("com.tinyspeck.slackmacgap")).toBe("chat");
    expect(appCategory("org.telegram.desktop")).toBe("chat");
    expect(appCategory("com.apple.mail")).toBe("mail");
    expect(appCategory("com.linear")).toBe("issue");
    expect(fileDecideIntent("spotlight_recent")).toBe("recent_doc");

    // Below threshold abstains.
    const low = setup({ answer: () => ({ ...sure, need_bp: T_F_NEED_BP - 1 }) });
    low.add("report.pdf");
    expect(await low.engine.decide(low.input("把报告发你"))).toEqual({
      kind: "abstain",
      reason: "t1_below_threshold",
    });
  });

  it("enforces pure monotonic T1_BUDGET_MS hard cutoff regardless of wall-clock jumps", async () => {
    // 1. Pre-spent monotonic budget (< 150 ms left) -> abstains t1_budget without sending.
    let tightMono = 5_000;
    const tight = setup({ monotonic: () => tightMono, answer: () => sure });
    tight.add("a.pdf");
    expect(
      await tight.engine.decide(
        tight.input("发你", { settledAtMonoMs: tightMono - (T1_BUDGET_MS - 100) })
      )
    ).toEqual({ kind: "abstain", reason: "t1_budget" });
    expect(tight.requests).toHaveLength(0);

    // 2. Wall clock jumps +10 s and -10 s while monotonic clock only moves 100 ms -> T1 still succeeds.
    for (const wallJump of [10_000, -10_000]) {
      let wallOffset = 0;
      let mono = 10_000;
      const clock = testClock();
      const pool = new HotFilePool({ clock, homeDirectory: HOME });
      pool.admit({ path: `${HOME}/Downloads/a.pdf`, source: "download_complete" });
      const requests: FileDecideRequest[] = [];
      const engine = new LaneFEngine({
        clock: {
          now: () => clock.now() + wallOffset,
          monotonicNowMs: () => mono,
          setTimer: (ms, run) => clock.setTimer(ms, run),
        },
        pool,
        governance: new ProactivityGovernance(clock),
        telemetry: new ProactivityTelemetry(clock),
        homeDirectory: HOME,
        statProbe: async (path) => ({ inodeKey: path, mtimeMs: clock.now() }),
        spotlight: async () => ({ paths: [], truncated: false }),
        fileDecide: async (req) => {
          requests.push(req);
          return sure;
        },
      });
      const settledAtMs = clock.now();
      const settledAtMonoMs = mono;
      wallOffset = wallJump;
      mono += 100;
      const decision = await engine.decide({
        text: "发你",
        appBundleId: "com.tinyspeck.slackmacgap",
        placeLabels: [],
        scopeKey: "s1",
        settledAtMs,
        settledAtMonoMs,
        guard: { authEpoch: 0, contextEpoch: 1, windowId: 42, inputTextHash: "h" },
        isGuardCurrent: () => true,
        isDismissed: () => false,
        localOnly: false,
        localMatchEnabled: true,
        cloudRankEnabled: true,
      });
      expect(decision, `wallJump=${wallJump}`).toMatchObject({
        kind: "show",
        via: "T1",
      });
      expect(requests).toHaveLength(1);
      expect(requests[0]!.remaining_budget_ms).toBe(T1_BUDGET_MS - 100);
    }

    // 3. Already-arrived valid answer with intact guard is shown even if monotonic clock passed T1_BUDGET_MS;
    // only an unanswered deadline expiry abstains with t1_timeout.
    let mono = 1_000;
    const lateArrived = setup({
      monotonic: () => mono,
      answer: async () => {
        mono += T1_BUDGET_MS + 1;
        return sure;
      },
    });
    lateArrived.add("a.pdf");
    expect(
      await lateArrived.engine.decide(
        lateArrived.input("发你", { settledAtMonoMs: mono })
      )
    ).toMatchObject({
      kind: "show",
      via: "T1",
    });

    const neverAnswered = setup({
      answer: () => new Promise<FileDecideResponse | null>(() => undefined),
    });
    neverAnswered.add("a.pdf");
    const pendingTimeout = neverAnswered.engine.decide(neverAnswered.input("发你"));
    await neverAnswered.clock.advanceTo(neverAnswered.clock.now());
    await neverAnswered.clock.advanceTo(neverAnswered.clock.now() + T1_BUDGET_MS);
    expect(await pendingTimeout).toEqual({
      kind: "abstain",
      reason: "t1_timeout",
      timedOut: true,
    });
  });

  it("blocks a browser thread during a request and starts its cooldown at completion", async () => {
    const answer = Promise.withResolvers<FileDecideResponse>();
    const t = setup({ answer: () => answer.promise });
    t.add("a.pdf");
    const rank = () =>
      t.engine.decide(
        t.input("", {
          appBundleId: "com.google.Chrome",
          anchor: { type: "github", key: "github:acme/api/issues/7" },
        })
      );
    const pending = rank();
    await t.clock.advanceTo(t.clock.now());
    expect(t.requests).toHaveLength(1);
    await t.clock.advanceTo(t.clock.now() + 100);
    expect(await rank()).toMatchObject({ reason: "t1_scope_limit" });
    answer.resolve(sure);
    await pending;
    await t.clock.advanceTo(t.clock.now() + 9_999);
    expect(await rank()).toMatchObject({ reason: "t1_scope_limit" });
    await t.clock.advanceTo(t.clock.now() + 1);
    await rank();
    expect(t.requests).toHaveLength(2);
    expect(t.governance.stats().t1Calls).toBe(2);
  });

  it("releases the browser thread after the deadline and cooldown if dispatch throws synchronously", async () => {
    let first = true;
    const t = setup({
      answer: () => {
        if (first) {
          first = false;
          throw new Error("dispatch failed");
        }
        return sure;
      },
    });
    t.add("a.pdf");
    const rank = () =>
      t.engine.decide(
        t.input("", {
          appBundleId: "com.google.Chrome",
          anchor: { type: "github", key: "github:acme/api/issues/7" },
        })
      );
    await expect(rank()).rejects.toThrow("dispatch failed");
    await t.clock.advanceTo(t.clock.now() + T1_BUDGET_MS + 10_000);
    expect(await rank()).toMatchObject({ kind: "show" });
    expect(t.requests).toHaveLength(2);
  });

  it("respects scope limit, daily limit, bulk paste localOnly, context_moved, and t1_off", async () => {
    const t = setup({ answer: () => sure });
    t.add("a.pdf");
    expect(await t.engine.decide(t.input("发你", { cloudRankEnabled: false }))).toEqual(
      {
        kind: "abstain",
        reason: "t1_off",
      }
    );
    expect(await t.engine.decide(t.input("发你", { localOnly: true }))).toEqual({
      kind: "abstain",
      reason: "bulk_paste_local_only",
    });
    expect(
      await t.engine.decide(t.input("发你", { isGuardCurrent: () => false }))
    ).toEqual({ kind: "abstain", reason: "context_moved" });

    // Desktop scope limit = MAX_T1_CALLS_PER_SCOPE (6)
    for (let i = 0; i < MAX_T1_CALLS_PER_SCOPE; i++)
      expect(await t.engine.decide(t.input("发你"))).toMatchObject({ kind: "show" });
    expect(await t.engine.decide(t.input("发你"))).toEqual({
      kind: "abstain",
      reason: "t1_scope_limit",
    });

    // Browser anchor scope limit stays at MAX_BROWSER_T1_CALLS_PER_SCOPE (2)
    const browserRank = () =>
      t.engine.decide(
        t.input("", {
          appBundleId: "com.google.Chrome",
          scopeKey: "browser-scope",
          anchor: { type: "github", key: "github:acme/api/issues/9" },
        })
      );
    for (let i = 0; i < MAX_BROWSER_T1_CALLS_PER_SCOPE; i++) {
      expect(await browserRank()).toMatchObject({ kind: "show" });
      await t.clock.advanceTo(t.clock.now() + 10_000);
    }
    expect(await browserRank()).toEqual({ kind: "abstain", reason: "t1_scope_limit" });
  });

  it("refunds scope quota on aborted, context_moved, null, and timed-out T1 calls", async () => {
    let mode: "abort" | "moved" | "null" | "timeout" | "show" = "abort";
    const pendingTimeout = Promise.withResolvers<FileDecideResponse | null>();
    const t = setup({
      answer: () => {
        if (mode === "null") return null;
        if (mode === "timeout") return pendingTimeout.promise;
        return sure;
      },
    });
    t.add("a.pdf");

    // 1. Aborted in flight -> policy_changed, refunds scope call without desktop cooldown
    const ac = new AbortController();
    const pAbort = t.engine.decide(t.input("发你", { signal: ac.signal }));
    ac.abort();
    expect(await pAbort).toEqual({ kind: "abstain", reason: "policy_changed" });

    // 2. Guard moved before response -> context_moved, refunds scope call without desktop cooldown
    mode = "moved";
    let guardCurrent = true;
    const pMoved = t.engine.decide(
      t.input("发你", { isGuardCurrent: () => guardCurrent })
    );
    guardCurrent = false;
    expect(await pMoved).toEqual({ kind: "abstain", reason: "context_moved" });

    // 3. Non-timeout null response -> t1_no_answer, refunds scope call with cooldown
    mode = "null";
    expect(await t.engine.decide(t.input("发你"))).toEqual({
      kind: "abstain",
      reason: "t1_no_answer",
    });
    await t.clock.advanceTo(t.clock.now() + DESKTOP_T1_MIN_GAP_MS);

    // 4. Client timeout -> t1_timeout with timedOut: true, refunds scope call
    mode = "timeout";
    const pTimeout = t.engine.decide(t.input("发你"));
    await t.clock.advanceTo(t.clock.now());
    await t.clock.advanceTo(t.clock.now() + T1_BUDGET_MS + 1);
    expect(await pTimeout).toEqual({
      kind: "abstain",
      reason: "t1_timeout",
      timedOut: true,
    });
    expect(t.telemetry.funnelSnapshot().t1_timeout).toBe(1);
    expect(t.telemetry.funnelSnapshot().t1_no_answer).toBe(1);
    await t.clock.advanceTo(t.clock.now() + DESKTOP_T1_MIN_GAP_MS);

    // None of the 4 non-answering calls consumed the 6-call desktop scope quota.
    mode = "show";
    for (let i = 0; i < MAX_T1_CALLS_PER_SCOPE; i++)
      expect(await t.engine.decide(t.input("发你"))).toMatchObject({ kind: "show" });
    expect(await t.engine.decide(t.input("发你"))).toEqual({
      kind: "abstain",
      reason: "t1_scope_limit",
    });
  });

  it("caps refunded desktop T1 retries with min gap and MAX_T1_ATTEMPTS_PER_SCOPE", async () => {
    let calls = 0;
    const t = setup({
      answer: () => {
        calls++;
        return null;
      },
    });
    t.add("a.pdf");

    expect(await t.engine.decide(t.input("发你"))).toEqual({
      kind: "abstain",
      reason: "t1_no_answer",
    });
    // Immediate retry after a desktop refund is throttled until DESKTOP_T1_MIN_GAP_MS elapses.
    expect(await t.engine.decide(t.input("发你"))).toEqual({
      kind: "abstain",
      reason: "t1_scope_limit",
    });
    expect(calls).toBe(1);

    for (let i = 1; i < MAX_T1_ATTEMPTS_PER_SCOPE; i++) {
      await t.clock.advanceTo(t.clock.now() + DESKTOP_T1_MIN_GAP_MS);
      expect(await t.engine.decide(t.input("发你"))).toEqual({
        kind: "abstain",
        reason: "t1_no_answer",
      });
    }
    expect(calls).toBe(MAX_T1_ATTEMPTS_PER_SCOPE);

    // 13th attempt is blocked even after waiting the cooldown gap.
    await t.clock.advanceTo(t.clock.now() + DESKTOP_T1_MIN_GAP_MS * 2);
    expect(await t.engine.decide(t.input("发你"))).toEqual({
      kind: "abstain",
      reason: "t1_scope_limit",
    });
    expect(calls).toBe(MAX_T1_ATTEMPTS_PER_SCOPE);
  });

  it("preserves valid extensions when truncating T1 candidate filenames over 120 code points", async () => {
    // Direct unit checks across CJK, English, no-extension, pseudo-extension, and dotfile boundaries.
    const zhPure = `${"财务季度预算汇总".repeat(16)}.pdf`;
    const zhTruncated = truncateCandidateFileName(zhPure);
    expect([...zhTruncated].length).toBe(120);
    expect(zhTruncated.endsWith(".pdf")).toBe(true);

    const exactBoundary = `${"a".repeat(115)}.xlsx`;
    expect(truncateCandidateFileName(exactBoundary)).toBe(exactBoundary);

    const noExt = "a".repeat(135);
    expect(truncateCandidateFileName(noExt)).toBe("a".repeat(120));

    const longPseudoExt = `${"report".repeat(20)}.${"x".repeat(25)}`;
    expect(truncateCandidateFileName(longPseudoExt)).toBe(
      [...longPseudoExt].slice(0, 120).join("")
    );

    const dotFile = `.${"h".repeat(130)}`;
    expect(truncateCandidateFileName(dotFile)).toBe(
      [...dotFile].slice(0, 120).join("")
    );

    // End-to-end T1 request candidate name check (valid <=255-byte filenames admitted to pool).
    const enLong = `${"quarterly-revenue-report-".repeat(5)}final.xlsx`;
    const zhMixed = `财务季度预算表_${"q4_budget_".repeat(12)}final.pdf`;
    const t = setup({ answer: () => sure });
    t.add(enLong, "download_complete");
    t.add(zhMixed, "download_complete");
    t.add(noExt, "download_complete");
    t.add(longPseudoExt, "download_complete");

    await t.engine.decide(t.input("发你这个表"));
    expect(t.requests).toHaveLength(1);
    const names = t.requests[0]!.candidates.map((c) => c.name);
    for (const name of names) {
      expect([...name].length).toBeLessThanOrEqual(120);
    }

    const enName = names.find((n) => n.startsWith("quarterly-revenue-report-"))!;
    expect([...enName].length).toBe(120);
    expect(enName.endsWith(".xlsx")).toBe(true);

    const zhName = names.find((n) => n.startsWith("财务季度预算表_"))!;
    expect([...zhName].length).toBe(120);
    expect(zhName.endsWith(".pdf")).toBe(true);

    const noExtName = names.find((n) => n.startsWith("aaaa"))!;
    expect(noExtName).toBe("a".repeat(120));

    const pseudoExtName = names.find((n) => n.startsWith("reportreport"))!;
    expect(pseudoExtName).toBe([...longPseudoExt].slice(0, 120).join(""));
  });

  it("truncates candidate ext by Unicode code points so supplementary characters never split into lone surrogates", async () => {
    const emojiExtFile = `${"a".repeat(130)}.${"b".repeat(15)}📊`;
    const t = setup({ answer: () => sure });
    t.add(emojiExtFile, "download_complete");
    t.add("other.pdf", "download_complete");

    await t.engine.decide(t.input("发你这个文件"));
    expect(t.requests).toHaveLength(1);
    const req = t.requests[0]!;
    expect(req.candidates).toHaveLength(2);
    for (const candidate of req.candidates) {
      expect(candidate.name.isWellFormed()).toBe(true);
      expect(candidate.ext.isWellFormed()).toBe(true);
      expect([...candidate.name].length).toBeLessThanOrEqual(120);
      expect([...candidate.ext].length).toBeLessThanOrEqual(16);
    }
    const emojiCandidate = req.candidates.find((c) => c.name.startsWith("aaaa"))!;
    expect(emojiCandidate.ext).toBe(`${"b".repeat(15)}📊`);
    expect(emojiCandidate.name.endsWith(`.${"b".repeat(15)}📊`)).toBe(true);
    expect(JSON.parse(JSON.stringify(req))).toEqual(req);
  });

  it("maps notes, doc editors and unknown apps to valid app categories", () => {
    for (const bundleId of [
      "com.apple.Notes",
      "notion.id",
      "md.obsidian",
      "com.apple.iWork.Pages",
      "com.microsoft.Word",
    ]) {
      expect(appCategory(bundleId)).toBe("doc");
    }
    expect(appCategory("com.vivaldi.Vivaldi")).toBe("browser");
    expect(appCategory("com.todesktop.230313mzl4w4u92")).toBe("other");
  });

  it("admits T1 via screenshot context token overlap without false triggers and preserves filename priority", async () => {
    const t = setup({ answer: () => sure });
    const shotPath = `${HOME}/Desktop/Screenshot 2026-05-01.png`;
    t.pool.admit({
      path: shotPath,
      source: "screenshot",
      context: "Sign in to GitHub on port 80 [email] ECONNREFUSED\u00005432",
    });
    // Advance past the 3-minute T0-A freshness window so admission relies on context token overlap.
    await t.clock.advanceTo(t.clock.now() + 10 * 60 * 1000);

    // No false triggers on short/stopword/redaction-placeholder words.
    for (const casual of [
      "good morning team",
      "talk to you soon",
      "send me an email",
    ]) {
      expect(contextTokenOverlap(casual, t.pool.get(shotPath)?.context)).toBe(0);
    }
    const abstain = await t.engine.decide(t.input("good morning team"));
    expect(abstain).toEqual({ kind: "abstain", reason: "no_evidence" });
    expect(t.requests).toHaveLength(0);

    // Real whole-word token matches and strips C0 control characters.
    const decision = await t.engine.decide(t.input("刚遇到 ECONNREFUSED 怎么修"));
    expect(decision).toMatchObject({ kind: "show", via: "T1" });
    expect(t.requests).toHaveLength(1);
    expect(t.requests[0]!.candidates[0]?.context).toBe(
      "Sign in to GitHub on port 80 [email] ECONNREFUSED 5432"
    );

    // Filename overlap outranks context-only screenshots so real docs are not pushed out of Top-8.
    const t2 = setup({ answer: () => sure });
    for (let i = 0; i < 8; i++) {
      t2.pool.admit({
        path: `${HOME}/Desktop/Screenshot-${i}.png`,
        source: "screenshot",
        context: "GitHub deployment error",
      });
    }
    t2.pool.admit({
      path: `${HOME}/Downloads/github-runbook.pdf`,
      source: "download_complete",
    });
    await t2.clock.advanceTo(t2.clock.now() + 10 * 60 * 1000);
    await t2.engine.decide(t2.input("check github details"));
    expect(t2.requests[0]!.candidates[0]?.name).toBe("github-runbook.pdf");
  });
});
