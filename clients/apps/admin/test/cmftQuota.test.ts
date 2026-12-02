import { describe, expect, it } from "vitest";
import type { CmftSubscriptionAccount } from "../src/adminApi";
import {
  accountDisplayWindows,
  accountHasIssue,
  accountNeedsReimport,
  accountProfileGroup,
  accountStatusOf,
  accountStatusSortKey,
  alignQuotaWindows,
  computeQuotaCompactGroup,
  leftLevel,
  normalizeQuotaMark,
  presentQuotaWindows,
  quotaCompactOrder,
  quotaCompactTabularSample,
  quotaPartMark,
  quotaParts,
  refillShort,
  unassignedAccountNeedsRotate,
  windowMarks,
} from "../src/cmftQuota";

const NOW = 1_796_100_000_000;

function makeAccount(
  overrides: Partial<CmftSubscriptionAccount> = {}
): CmftSubscriptionAccount {
  return {
    id: "acct_1",
    pool_id: "pool_1",
    sandbox_id: "sbx_1",
    sandbox_name: "cmft-acme-core-01",
    project_id: "prj_1",
    station_id: "st_1",
    label: "dev1@example.com",
    provider: "anthropic",
    auth_kind: "oauth_token",
    credential_fingerprint: "9f2a",
    enabled: true,
    last_error: null,
    rate_limit_until_ms: null,
    last_reported_at: "2026-12-01T03:00:00Z",
    metadata: {},
    created_at: "2026-11-20T00:00:00Z",
    updated_at: "2026-12-01T03:00:00Z",
    ...overrides,
  };
}

describe("cmftQuota (1:1 Monoid logic)", () => {
  it("computes leftLevel thresholds identically to Monoid present.ts:141", () => {
    expect(leftLevel(0)).toEqual([100, "ok"]);
    expect(leftLevel(69.4)).toEqual([31, "ok"]);
    expect(leftLevel(70)).toEqual([30, "amber"]);
    expect(leftLevel(89.9)).toEqual([10, "amber"]);
    expect(leftLevel(90)).toEqual([10, "red"]);
    expect(leftLevel(100)).toEqual([0, "red"]);
    expect(leftLevel(115)).toEqual([0, "red"]);
  });

  it("formats refillShort compact countdowns identically to format.ts:144", () => {
    expect(refillShort(NOW + 42 * 60_000, NOW)).toBe("42m");
    expect(refillShort(NOW + 4 * 60 * 60_000 + 21 * 60_000, NOW)).toBe("4h21m");
    expect(refillShort(NOW + 3 * 60 * 60_000, NOW)).toBe("3h");
    expect(refillShort(NOW + 2 * 24 * 60 * 60_000, NOW)).toBe("2d");
    expect(refillShort(NOW + (2 * 24 + 5) * 60 * 60_000, NOW)).toBe("2d5h");
  });

  it("presents Claude 5H + W + Fable windows and ChatGPT depleted window with refillShort", () => {
    const claude = presentQuotaWindows(
      [
        { label: "每周", usedPercent: 72, scope: "" },
        { label: "每周 · Fable", usedPercent: 48, scope: "fable" },
        { label: "5 小时", usedPercent: 52, scope: "" },
      ],
      NOW
    );
    expect(claude.map((w) => [normalizeQuotaMark(w.mark), w.left, w.level])).toEqual([
      ["5h", 48, "ok"],
      ["W", 28, "amber"],
      ["Fable", 52, "ok"],
    ]);
    // quotaParts keeps unscoped base windows before single-window model caps
    const claudeParts = quotaParts(claude);
    expect(claudeParts).toHaveLength(2);
    expect(claudeParts[0]!.windows.map((w) => normalizeQuotaMark(w.mark))).toEqual([
      "5h",
      "W",
    ]);
    expect(claudeParts[1]!.windows.map((w) => normalizeQuotaMark(w.mark))).toEqual([
      "Fable",
    ]);

    const chatgpt = presentQuotaWindows(
      [
        { label: "5 hours", usedPercent: 0, scope: "" },
        {
          label: "Weekly",
          usedPercent: 100,
          resetsAt: NOW + 2 * 24 * 60 * 60_000,
          scope: "",
        },
      ],
      NOW
    );
    expect(chatgpt[0]).toMatchObject({ left: 100, level: "ok", mark: "5H" });
    expect(chatgpt[1]).toMatchObject({
      left: 0,
      level: "red",
      mark: "W",
      refillShort: "2d",
    });
  });

  it("splits Antigravity multi-pool Gemini + Claude/GPT windows by scope and strips repeated prefix", () => {
    const windows = presentQuotaWindows(
      [
        { label: "5 小时 · Gemini", usedPercent: 24, scope: "gemini" },
        { label: "每周 · Gemini", usedPercent: 32, scope: "gemini" },
        {
          label: "5 小时 · Claude / GPT",
          usedPercent: 100,
          resetsAt: NOW + (4 * 60 + 21) * 60_000,
          scope: "claude_gpt",
        },
        { label: "每周 · Claude / GPT", usedPercent: 51, scope: "claude_gpt" },
      ],
      NOW
    );

    const parts = quotaParts(windows);
    expect(parts).toHaveLength(2);
    expect(parts[0]!.group).toBe("Gemini");
    expect(
      parts[0]!.windows.map((w) => [quotaPartMark(parts[0]!.group, w.mark), w.left])
    ).toEqual([
      ["5h", 76],
      ["W", 68],
    ]);

    expect(parts[1]!.group).toBe("Claude / GPT");
    expect(
      parts[1]!.windows.map((w) => [
        quotaPartMark(parts[1]!.group, w.mark),
        w.left,
        w.refillShort,
      ])
    ).toEqual([
      ["5h", 0, "4h21m"],
      ["W", 49, undefined],
    ]);

    // windowMarks keeps multi-pool marks disambiguated
    expect(
      windowMarks([
        "5 小时 · Gemini",
        "每周 · Gemini",
        "5 小时 · Claude / GPT",
        "每周 · Claude / GPT",
      ]).map(([m]) => m)
    ).toEqual(["Gemini 5H", "Gemini W", "Claude / GPT 5H", "Claude / GPT W"]);
  });

  it("prefers account-wide scope=='' windows for status and sort key so single-model cap does not mark account red", () => {
    const account = makeAccount({
      quota: {
        state: "ok",
        windows: [
          { label: "5 小时", usedPercent: 40, scope: "" },
          { label: "每周", usedPercent: 50, scope: "" },
          { label: "每周 · Fable", usedPercent: 100, scope: "fable" },
        ],
      },
    });
    expect(accountStatusOf(account, NOW)).toEqual({ label: "W 50%", tone: "ok" });
    expect(accountStatusSortKey(account, NOW)).toEqual([2, 50]);
    expect(accountHasIssue(account, NOW)).toBe(false);
  });

  it("derives signed_out, error, rate_limit_until_ms, and unchecked states from native quota/error fields", () => {
    const signedOut = makeAccount({
      quota: { state: "signed_out" },
    });
    expect(accountStatusOf(signedOut, NOW)).toEqual({
      label: "Sign-in required",
      tone: "red",
    });
    expect(accountStatusSortKey(signedOut, NOW)).toEqual([0, 0]);
    expect(accountHasIssue(signedOut, NOW)).toBe(true);

    const errored = makeAccount({ last_error: "upstream_502" });
    expect(accountStatusOf(errored, NOW)).toEqual({
      label: "Needs attention",
      tone: "red",
    });
    expect(accountStatusSortKey(errored, NOW)).toEqual([0, 0]);
    expect(accountHasIssue(errored, NOW)).toBe(true);

    const rateLimited = makeAccount({ rate_limit_until_ms: NOW + 60_000 });
    expect(accountStatusOf(rateLimited, NOW)).toEqual({
      label: "Rate limited",
      tone: "red",
    });
    expect(accountStatusSortKey(rateLimited, NOW)).toEqual([0, 0]);
    expect(accountHasIssue(rateLimited, NOW)).toBe(true);

    const unchecked = makeAccount({ quota: undefined });
    expect(accountDisplayWindows(unchecked, NOW)).toEqual([]);
    expect(accountStatusOf(unchecked, NOW)).toEqual({
      label: "Not checked",
      tone: "ok",
    });
    expect(accountStatusSortKey(unchecked, NOW)).toEqual([3, 101]);
    expect(accountHasIssue(unchecked, NOW)).toBe(false);
  });

  it("treats active 429 rate_limit_until_ms with last_error as rate-limited without hiding quota.windows", () => {
    const active429 = makeAccount({
      last_error: "429 too many requests",
      rate_limit_until_ms: NOW + 120_000,
      quota: {
        state: "ok",
        windows: [
          {
            label: "5 hours",
            usedPercent: 100,
            resetsAt: NOW + 120_000,
            windowMinutes: 300,
            scope: "",
          },
          { label: "Weekly", usedPercent: 45, windowMinutes: 10_080, scope: "" },
        ],
      },
    });
    const windows = accountDisplayWindows(active429, NOW);
    expect(windows).toHaveLength(2);
    expect(windows[0]?.mark).toBe("5H");
    expect(accountStatusOf(active429, NOW)).toEqual({
      label: "Rate limited",
      tone: "red",
    });
    expect(accountStatusSortKey(active429, NOW)).toEqual([0, 0]);
    expect(accountHasIssue(active429, NOW)).toBe(true);

    // Expired rate_limit_until_ms without last_error is no longer rate-limited.
    const expiredCooldown = makeAccount({
      last_error: null,
      rate_limit_until_ms: NOW - 1_000,
      quota: undefined,
    });
    expect(accountStatusOf(expiredCooldown, NOW)).toEqual({
      label: "Not checked",
      tone: "ok",
    });
  });

  it("flags unassigned handed-off OAuth accounts as requiring re-import while leaving API keys and same-sandbox reassignments unaffected", () => {
    const handedOffOauth = makeAccount({
      id: "acct_handed_off",
      auth_kind: "oauth_token",
      sandbox_id: null,
      sandbox_name: null,
      project_id: null,
      station_id: null,
      handed_off_sandbox_id: "sbx_prev",
      quota: {
        state: "ok",
        windows: [{ label: "5 hours", usedPercent: 10, scope: "" }],
      },
    });
    expect(accountNeedsReimport(handedOffOauth)).toBe(true);
    expect(accountNeedsReimport(handedOffOauth, "sbx_other")).toBe(true);
    expect(accountNeedsReimport(handedOffOauth, "sbx_prev")).toBe(false);
    expect(accountHasIssue(handedOffOauth, NOW)).toBe(true);
    expect(unassignedAccountNeedsRotate(handedOffOauth, NOW)).toBe(true);
    expect(accountDisplayWindows(handedOffOauth, NOW)).toEqual([]);
    expect(accountStatusOf(handedOffOauth, NOW)).toEqual({
      label: "Re-import required",
      tone: "amber",
    });
    expect(accountStatusSortKey(handedOffOauth, NOW)).toEqual([1, 0]);

    const assignedSameSandbox = makeAccount({
      ...handedOffOauth,
      sandbox_id: "sbx_prev",
      handed_off_sandbox_id: "sbx_prev",
    });
    expect(accountNeedsReimport(assignedSameSandbox)).toBe(false);
    expect(accountNeedsReimport(assignedSameSandbox, "sbx_prev")).toBe(false);
    expect(accountNeedsReimport(assignedSameSandbox, "sbx_other")).toBe(true);
    expect(accountHasIssue(assignedSameSandbox, NOW)).toBe(false);

    const apiKeyHandedOff = makeAccount({
      ...handedOffOauth,
      auth_kind: "api_key",
      handed_off_sandbox_id: "sbx_prev",
    });
    expect(accountNeedsReimport(apiKeyHandedOff)).toBe(false);
    expect(accountNeedsReimport(apiKeyHandedOff, "sbx_other")).toBe(false);
    expect(accountHasIssue(apiKeyHandedOff, NOW)).toBe(false);
    expect(unassignedAccountNeedsRotate(apiKeyHandedOff, NOW)).toBe(false);
  });

  it("maps accounts into all 13 Monoid profile groups", () => {
    const samples: ReadonlyArray<[CmftSubscriptionAccount, string]> = [
      [
        makeAccount({
          id: "cl",
          auth_kind: "oauth_token",
          provider: "anthropic",
          metadata: { runtime: "claude" },
        }),
        "claude",
      ],
      [
        makeAccount({
          id: "cg",
          auth_kind: "oauth_token",
          provider: "openai",
          metadata: { runtime: "codex" },
        }),
        "chatgpt",
      ],
      [
        makeAccount({
          id: "gr",
          auth_kind: "oauth_token",
          provider: "xai",
          metadata: { runtime: "grok" },
        }),
        "grok",
      ],
      [
        makeAccount({
          id: "km",
          auth_kind: "oauth_token",
          provider: "kimi-code",
          metadata: { runtime: "kimi" },
        }),
        "kimi",
      ],
      [
        makeAccount({
          id: "oc",
          auth_kind: "oauth_token",
          provider: "opencode-go",
          metadata: { runtime: "opencode" },
        }),
        "opencode",
      ],
      [
        makeAccount({
          id: "cu",
          auth_kind: "oauth_token",
          provider: "cursor",
          metadata: { runtime: "cursor" },
        }),
        "cursor",
      ],
      [
        makeAccount({
          id: "dv",
          auth_kind: "oauth_token",
          provider: "cognition",
          metadata: { runtime: "devin" },
        }),
        "devin",
      ],
      [
        makeAccount({
          id: "cp",
          auth_kind: "oauth_token",
          provider: "github",
          metadata: { runtime: "copilot" },
        }),
        "copilot",
      ],
      [
        makeAccount({
          id: "ki",
          auth_kind: "oauth_token",
          provider: "aws",
          metadata: { runtime: "kiro" },
        }),
        "kiro",
      ],
      [
        makeAccount({
          id: "g",
          auth_kind: "oauth_token",
          provider: "google",
          metadata: { runtime: "agy" },
        }),
        "agy",
      ],
      [
        makeAccount({
          id: "co",
          auth_kind: "service",
          provider: "colab",
          metadata: { runtime: "colab" },
        }),
        "colab",
      ],
      [
        makeAccount({
          id: "k",
          auth_kind: "api_key",
          provider: "anthropic",
          metadata: { runtime: "claude" },
        }),
        "key",
      ],
      [
        makeAccount({
          id: "s",
          auth_kind: "service",
          provider: "aws",
          metadata: { runtime: "custom" },
        }),
        "service",
      ],
    ];

    for (const [sample, expected] of samples) {
      expect(accountProfileGroup(sample)).toBe(expected);
    }
  });

  it("orders compact columns with 5h, W, M first and normalizes digits to 8", () => {
    expect(quotaCompactOrder(["Fable", "M", "Sonnet", "W", "5h", "W"])).toEqual([
      "5h",
      "W",
      "M",
      "Fable",
      "Sonnet",
    ]);
    expect(quotaCompactTabularSample("42m")).toBe("88m");
    expect(quotaCompactTabularSample("100%")).toBe("888%");
  });

  it("computes group column widths, inserts absent-slot placeholders, and trims trailing empties", () => {
    const claudeFull = makeAccount({
      id: "acct_full",
      quota: {
        state: "ok",
        windows: [
          {
            label: "5 hours",
            usedPercent: 100,
            resetsAt: NOW + 42 * 60_000,
            windowMinutes: 300,
            scope: "",
          },
          { label: "Weekly", usedPercent: 60, windowMinutes: 10_080, scope: "" },
          {
            label: "Weekly · Fable",
            usedPercent: 20,
            windowMinutes: 10_080,
            scope: "fable",
          },
        ],
      },
    });
    const claudeMissingLeading5h = makeAccount({
      id: "acct_team4",
      quota: {
        state: "ok",
        windows: [
          {
            label: "Weekly",
            usedPercent: 100,
            resetsAt: NOW + 2 * 86_400_000,
            windowMinutes: 10_080,
            scope: "",
          },
          {
            label: "Weekly · Fable",
            usedPercent: 0,
            windowMinutes: 10_080,
            scope: "fable",
          },
        ],
      },
    });
    const claudeOnly5h = makeAccount({
      id: "acct_5h_only",
      quota: {
        state: "ok",
        windows: [{ label: "5 hours", usedPercent: 10, windowMinutes: 300, scope: "" }],
      },
    });
    const claudeMissingMiddleW = makeAccount({
      id: "acct_no_w",
      quota: {
        state: "ok",
        windows: [
          { label: "5 hours", usedPercent: 25, windowMinutes: 300, scope: "" },
          {
            label: "Weekly · Fable",
            usedPercent: 30,
            windowMinutes: 10_080,
            scope: "fable",
          },
        ],
      },
    });
    const uncheckedAccount = makeAccount({
      id: "acct_unchecked",
      quota: undefined,
    });

    // Newly enrolled accounts with no quota yet must render no fill-chips.
    expect(accountDisplayWindows(uncheckedAccount, NOW)).toEqual([]);

    const group = computeQuotaCompactGroup(
      [
        claudeFull,
        claudeMissingLeading5h,
        claudeOnly5h,
        claudeMissingMiddleW,
        uncheckedAccount,
      ],
      NOW,
      {
        measureChip: (mark, fig, isRefill) =>
          mark.length * 8 + fig.length * 8 + (isRefill ? 12 : 0) + 18,
        measurePoolLabel: (pool) => pool.length * 8,
      }
    );

    expect(group.columns).toEqual(["5h", "W", "Fable"]);
    // 5h max comes from "5h" + "88m" (refill) = 16 + 24 + 12 + 18 = 70
    // W max comes from "W" + "8d" (refill) = 8 + 16 + 12 + 18 = 54 vs "W" + "88%" = 8 + 24 + 18 = 50 -> 54
    // Fable max comes from "Fable" + "888%" = 40 + 32 + 18 = 90
    expect(group.colWidths).toEqual([70, 54, 90]);

    // Missing leading 5h produces an absent-slot placeholder so W and Fable stay aligned
    const team4Aligned = alignQuotaWindows(
      accountDisplayWindows(claudeMissingLeading5h, NOW),
      group.columns
    );
    expect(team4Aligned.map((s) => [s.mark, s.window !== null])).toEqual([
      ["5h", false],
      ["W", true],
      ["Fable", true],
    ]);

    // Trailing empty columns are trimmed
    const only5hAligned = alignQuotaWindows(
      accountDisplayWindows(claudeOnly5h, NOW),
      group.columns
    );
    expect(only5hAligned.map((s) => [s.mark, s.window !== null])).toEqual([
      ["5h", true],
    ]);

    // Missing intermediate W produces an absent-slot placeholder between 5h and Fable
    const noWAligned = alignQuotaWindows(
      accountDisplayWindows(claudeMissingMiddleW, NOW),
      group.columns
    );
    expect(noWAligned.map((s) => [s.mark, s.window !== null])).toEqual([
      ["5h", true],
      ["W", false],
      ["Fable", true],
    ]);
  });

  it("computes multi-pool alignment for Google Gemini + Claude / GPT rows", () => {
    const googleA = makeAccount({
      id: "acct_g1",
      metadata: { runtime: "agy" },
      provider: "google",
      quota: {
        state: "ok",
        windows: [
          { label: "5 hours · Gemini", usedPercent: 0, scope: "gemini" },
          { label: "Weekly · Gemini", usedPercent: 20, scope: "gemini" },
          {
            label: "5 hours · Claude / GPT",
            usedPercent: 100,
            resetsAt: NOW + 3 * 3_600_000,
            scope: "claude_gpt",
          },
          { label: "Weekly · Claude / GPT", usedPercent: 40, scope: "claude_gpt" },
        ],
      },
    });
    const googleB = makeAccount({
      id: "acct_g2",
      metadata: { runtime: "agy" },
      provider: "google",
      quota: {
        state: "ok",
        windows: [
          { label: "Weekly · Gemini", usedPercent: 15, scope: "gemini" },
          { label: "5 hours · Gemini", usedPercent: 5, scope: "gemini" },
        ],
      },
    });

    const group = computeQuotaCompactGroup([googleA, googleB], NOW, {
      measureChip: (mark, fig, isRefill) =>
        mark.length * 7 + fig.length * 7 + (isRefill ? 10 : 0) + 18,
      measurePoolLabel: (pool) => pool.length * 7 + 4,
    });

    expect(group.columns).toEqual([]);
    expect(group.poolLabelW).toBe("Claude / GPT".length * 7 + 4);
    expect(group.poolColumns).toEqual(["5h", "W"]);
    expect(group.poolColWidths).toHaveLength(2);
    expect(group.poolColWidths[0]).toBeGreaterThan(0);
    expect(group.poolColWidths[1]).toBeGreaterThan(0);
  });
});
