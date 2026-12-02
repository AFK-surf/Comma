// 1:1 port of Monoid's quota normalization, window grouping, status severity, and 13-group profile ordering:
// - client/core-ts/src/present.ts (`leftLevel`, `refillsOf`, `windows`)
// - client/core-ts/src/format.ts (`round`, `refillShort`, `windowMark`, `windowMarks`)
// - apps/mbui/src/sfbase/quota_chip.mbt (`quota_parts`, `quota_mark`, `quota_part_mark`, `quota_group_name`)
// - client/core-ts/src/views/profiles.ts (`GROUPS`, `group`)
// - apps/mbui/src/sfpages/profiles_manage.mbt (`pm_status_of`, `pm_status_sort_key`)
import { messages } from "@comma/i18n";
import type { CmftQuotaWindow, CmftSubscriptionAccount } from "./adminApi";

const MINUTE_MS = 60_000;

export type QuotaLevel = "ok" | "amber" | "red";

export type CmftProfileGroup =
  | "claude"
  | "chatgpt"
  | "grok"
  | "kimi"
  | "opencode"
  | "cursor"
  | "devin"
  | "copilot"
  | "kiro"
  | "agy"
  | "colab"
  | "key"
  | "service";

/** Rust's `f64::round` (rounds half away from zero), matching Monoid `format.ts:27`. */
export function roundHalfAway(v: number): number {
  return v < 0 ? -Math.round(-v) : Math.round(v);
}

/** What a window with `usedPercent` used has left, and its severity level (`present.ts:141`). */
export function leftLevel(usedPercent: number): readonly [number, QuotaLevel] {
  const left = roundHalfAway(Math.max(100 - usedPercent, 0));
  const level: QuotaLevel =
    usedPercent >= 90 ? "red" : usedPercent >= 70 ? "amber" : "ok";
  return [left, level] as const;
}

/** Compact countdown figure on a spent quota chip (`format.ts:144`). */
export function refillShort(resetsAtMs: number, nowMs: number): string {
  const minutes = Math.max(0, roundHalfAway((resetsAtMs - nowMs) / MINUTE_MS));
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) {
    return minutes % 60 ? `${hours}h${minutes % 60}m` : `${hours}h`;
  }
  const days = Math.floor(hours / 24);
  return hours % 24 ? `${days}d${hours % 24}h` : `${days}d`;
}

/** A quota window marked by its length (`5H`, `W`, `M`, `3D`) or model suffix (`format.ts:192`). */
export function windowMark(label: string): readonly [string, number] {
  const of = label.indexOf(" · ");
  if (of >= 0 && label.slice(of + 3).trim() !== "") {
    return [label.slice(of + 3).trim(), windowMark(label.slice(0, of))[1]];
  }
  if (label.startsWith("每月") || label.startsWith("Monthly")) return ["M", 3];
  if (label.startsWith("每周") || label.startsWith("Weekly")) return ["W", 2];
  const lead = (unit: string) => {
    const at = label.indexOf(unit);
    if (at < 0) return null;
    const n = label.slice(0, at);
    return n !== "" && /^[0-9]+$/.test(n) ? n : null;
  };
  const h = lead(" 小时") ?? lead(" hour");
  if (h !== null) return [`${h}H`, 0];
  const d = lead(" 天") ?? lead(" day");
  return d !== null ? [`${d}D`, 1] : [label, 1];
}

/**
 * Disambiguates windows sharing a group suffix (e.g. `5 小时 · Gemini` + `每周 · Gemini` -> `Gemini 5H`, `Gemini W`)
 * and keeps each group's windows together (`format.ts:212`).
 */
export function windowMarks(
  labels: ReadonlyArray<string>
): ReadonlyArray<readonly [string, number]> {
  const raw = labels.map(windowMark);
  const counts = new Map<string, number>();
  for (const [m] of raw) counts.set(m, (counts.get(m) ?? 0) + 1);
  const groups = new Map<string, number>();
  for (const [m] of raw) {
    if ((counts.get(m) ?? 0) > 1 && !groups.has(m)) groups.set(m, groups.size);
  }
  if (groups.size > 0 && labels.every((l) => l.includes(" · "))) {
    groups.clear();
    for (const [m] of raw) {
      if (!groups.has(m)) groups.set(m, groups.size);
    }
  }
  return labels.map((label, i) => {
    const [m, order] = raw[i]!;
    if (!groups.has(m)) return [m, order] as const;
    const of = label.indexOf(" · ");
    if (of < 0) return [m, order] as const;
    const [len] = windowMark(label.slice(0, of));
    return [`${m} ${len}`, (groups.get(m) ?? 0) * 10 + order] as const;
  });
}

/** Lowercases trailing `5H` -> `5h` and `3D` -> `3d` (`quota_chip.mbt:103`). */
export function normalizeQuotaMark(mark: string): string {
  if (!mark.endsWith("H") && !mark.endsWith("D")) return mark;
  const start = mark.lastIndexOf(" ") + 1;
  const end = mark.length - 1;
  if (start < end && /^[0-9]+$/.test(mark.slice(start, end))) {
    return mark.slice(0, end) + (mark.endsWith("H") ? "h" : "d");
  }
  return mark;
}

/** Strips repeated `group + " "` prefix when `group` is shown as the line heading (`quota_chip.mbt:35`). */
export function quotaPartMark(group: string, mark: string): string {
  const normalized = normalizeQuotaMark(mark);
  const prefix = `${group} `;
  if (group !== "" && normalized.startsWith(prefix)) {
    return normalized.slice(prefix.length);
  }
  return normalized;
}

export interface PresentedQuotaWindow {
  readonly label: string;
  readonly left: number;
  readonly level: QuotaLevel;
  readonly mark: string;
  readonly order: number;
  readonly refillShort: string | undefined;
  readonly resetsAt: number | undefined;
  readonly scope: string;
  readonly usedPercent: number;
}

/** Normalizes raw Monoid quota windows using `windowMarks`, `leftLevel`, and `refillShort` (`present.ts:145`). */
export function presentQuotaWindows(
  windows: ReadonlyArray<CmftQuotaWindow>,
  nowMs: number
): ReadonlyArray<PresentedQuotaWindow> {
  if (windows.length === 0) return [];
  const marks = windowMarks(windows.map((w) => w.label));
  const out = windows.map((w, index) => {
    const [computedMark, order] = marks[index]!;
    const [computedLeft, computedLevel] = leftLevel(w.usedPercent);
    const left =
      typeof w.left === "number" && Number.isFinite(w.left)
        ? roundHalfAway(Math.max(0, Math.min(100, w.left)))
        : computedLeft;
    const level: QuotaLevel =
      w.level === "red" || w.level === "amber" || w.level === "ok"
        ? w.level
        : computedLevel;
    const mark = w.mark?.trim() || computedMark;
    const resetsAt =
      typeof w.resetsAt === "number" && Number.isFinite(w.resetsAt)
        ? w.resetsAt
        : undefined;
    const computedRefill =
      left === 0 && resetsAt !== undefined ? refillShort(resetsAt, nowMs) : undefined;
    const refill = w.refillShort?.trim() || computedRefill;
    return {
      index,
      item: {
        label: w.label,
        left,
        level,
        mark,
        order,
        refillShort: refill,
        resetsAt,
        scope: w.scope?.trim() ?? "",
        usedPercent: w.usedPercent,
      },
    };
  });
  return out
    .toSorted((a, b) =>
      a.item.order !== b.item.order ? a.item.order - b.item.order : a.index - b.index
    )
    .map((entry) => entry.item);
}

function quotaGroupName(w: PresentedQuotaWindow): string {
  const of = w.label.indexOf(" · ");
  if (of >= 0) return w.label.slice(of + 3).trim();
  return w.scope;
}

export interface QuotaPart {
  readonly group: string;
  readonly windows: ReadonlyArray<PresentedQuotaWindow>;
}

/**
 * Splits normalized quota windows into display rows (`quota_chip.mbt:49`):
 * - `<= 1` window: single row
 * - `>= 2` unscoped windows with no scoped windows: balanced into two rows
 * - Multi-window model pools (same `scope` shared by > 1 window): own row with `group` heading
 * - Single-window model caps (`Fable`, `Opus`, `Sonnet`): combined on one row
 */
export function quotaParts(
  windows: ReadonlyArray<PresentedQuotaWindow>
): ReadonlyArray<QuotaPart> {
  if (windows.length === 0) return [];
  if (windows.length === 1) return [{ group: "", windows }];

  const base: PresentedQuotaWindow[] = [];
  const counts = new Map<string, number>();
  const order: string[] = [];

  for (const w of windows) {
    if (w.scope === "") {
      base.push(w);
    } else {
      const c = counts.get(w.scope) ?? 0;
      if (c === 0) order.push(w.scope);
      counts.set(w.scope, c + 1);
    }
  }

  const parts: QuotaPart[] = [];
  if (base.length >= 2 && order.length === 0) {
    const half = Math.floor((base.length + 1) / 2);
    parts.push({ group: "", windows: base.slice(0, half) });
    parts.push({ group: "", windows: base.slice(half) });
  } else if (base.length > 0) {
    parts.push({ group: "", windows: base });
  }

  const hasPool = base.length === 0 && order.some((s) => (counts.get(s) ?? 0) > 1);
  const single: PresentedQuotaWindow[] = [];

  for (const s of order) {
    const groupWins = windows.filter((w) => w.scope === s);
    const first = groupWins[0];
    const gname = first ? quotaGroupName(first) : "";
    if (
      (counts.get(s) ?? 0) > 1 ||
      (hasPool && gname !== "" && first?.mark.startsWith(`${gname} `))
    ) {
      parts.push({ group: gname, windows: groupWins });
    } else {
      for (const w of groupWins) single.push(w);
    }
  }

  if (single.length > 0) {
    parts.push({ group: "", windows: single });
  }

  return parts;
}

/** Maps a CMFT account into one of Monoid's 13 profile groups (`profiles.ts:39`). */
export function accountProfileGroup(
  account: CmftSubscriptionAccount
): CmftProfileGroup {
  const accessKind = account.auth_kind.trim().toLowerCase();
  // CMFT accounts name their Monoid runtime in `metadata.runtime` when the provider alone is ambiguous.
  const runtimeValue = account.metadata?.runtime;
  const runtime =
    typeof runtimeValue === "string" ? runtimeValue.trim().toLowerCase() : "";
  const provider = account.provider.trim().toLowerCase();

  if (accessKind === "service") {
    return provider === "colab" || runtime === "colab" ? "colab" : "service";
  }
  if (accessKind === "api_key" || accessKind === "key") {
    return "key";
  }

  if (runtime === "codex" || runtime === "chatgpt" || provider === "openai") {
    return "chatgpt";
  }
  if (runtime === "grok" || provider === "xai") return "grok";
  if (runtime === "kimi" || runtime === "kimi-code" || provider === "kimi-code") {
    return "kimi";
  }
  if (
    runtime === "opencode" ||
    runtime === "opencode-go" ||
    provider === "opencode-go"
  ) {
    return "opencode";
  }
  if (runtime === "cursor" || provider === "cursor") return "cursor";
  if (runtime === "devin" || provider === "devin") return "devin";
  if (runtime === "copilot" || provider === "copilot") return "copilot";
  if (runtime === "kiro" || provider === "kiro") return "kiro";
  if (
    runtime === "agy" ||
    runtime === "gemini" ||
    provider === "google" ||
    provider === "gemini"
  ) {
    return "agy";
  }
  if (runtime === "colab" || provider === "colab") return "colab";
  return "claude";
}

export interface AccountStatusSummary {
  readonly label: string;
  readonly tone: QuotaLevel;
}

/**
 * Returns true when a non-API-key (OAuth / session) account was previously handed off
 * to a sandbox and cannot be directly assigned without first rotating/re-importing its credential.
 * - Without `targetSandboxId`: true when unassigned and handed off to a prior sandbox.
 * - With `targetSandboxId`: true when handed off to a different sandbox than `targetSandboxId`.
 */
export function accountNeedsReimport(
  account: CmftSubscriptionAccount,
  targetSandboxId?: string | null
): boolean {
  const kind = account.auth_kind.trim().toLowerCase();
  if (kind === "api_key" || kind === "key") return false;
  const handedOff = account.handed_off_sandbox_id?.trim();
  if (!handedOff) return false;
  if (targetSandboxId !== undefined && targetSandboxId !== null) {
    return handedOff !== targetSandboxId;
  }
  return !account.sandbox_id;
}

/**
 * Returns true when an unassigned account needs credential rotation before it can be assigned
 * (signed out, errored, or previously handed off to another sandbox).
 */
export function unassignedAccountNeedsRotate(
  account: CmftSubscriptionAccount,
  nowMs: number
): boolean {
  if (accountNeedsReimport(account)) return true;
  const qState = account.quota?.state?.trim().toLowerCase();
  if (qState === "signed_out" || qState === "error") return true;
  const rateLimited = isAccountRateLimited(account, nowMs);
  return !rateLimited && Boolean(account.last_error?.trim());
}

/**
 * Returns the normalized quota windows to display when an account shows fill-chips,
 * or an empty array when it should show a status text label instead.
 */
export function accountDisplayWindows(
  account: CmftSubscriptionAccount,
  nowMs: number
): ReadonlyArray<PresentedQuotaWindow> {
  const qState = account.quota?.state?.trim().toLowerCase();
  const rateLimited = isAccountRateLimited(account, nowMs);
  if (
    qState === "signed_out" ||
    qState === "error" ||
    (!rateLimited && Boolean(account.last_error?.trim())) ||
    accountNeedsReimport(account)
  ) {
    return [];
  }
  const raw = account.quota?.windows;
  if (raw && raw.length > 0 && (!qState || qState === "ok")) {
    return presentQuotaWindows(raw, nowMs);
  }
  return [];
}

function isAccountRateLimited(
  account: CmftSubscriptionAccount,
  nowMs: number
): boolean {
  return (
    typeof account.rate_limit_until_ms === "number" &&
    account.rate_limit_until_ms > nowMs
  );
}

/**
 * Mirrors Monoid's `pm_status_of` (`profiles_manage.mbt:51`):
 * derives status strictly from native `account.quota`, `account.last_error`,
 * `account.rate_limit_until_ms`, `account.handed_off_sandbox_id`, and `account.enabled`;
 * prefers account-wide windows (`scope == ""`) so a single model pool limit does not mark the whole account red.
 */
export function accountStatusOf(
  account: CmftSubscriptionAccount,
  nowMs: number
): AccountStatusSummary {
  const qState = account.quota?.state?.trim().toLowerCase();
  const rateLimited = isAccountRateLimited(account, nowMs);

  if (qState === "signed_out") {
    return {
      label: messages.admin_cmft_status_sign_in_required(),
      tone: "red",
    };
  }
  if (qState === "error" || (!rateLimited && Boolean(account.last_error?.trim()))) {
    return { label: messages.admin_cmft_status_issue(), tone: "red" };
  }
  if (accountNeedsReimport(account)) {
    return {
      label: messages.admin_cmft_status_reimport_required(),
      tone: "amber",
    };
  }
  if (!account.enabled) {
    return { label: messages.admin_cmft_disabled(), tone: "amber" };
  }
  if (rateLimited) {
    return {
      label: messages.admin_cmft_status_rate_limited(),
      tone: "red",
    };
  }

  const windows = accountDisplayWindows(account, nowMs);
  if (windows.length > 0) {
    const acctWs = windows.filter((w) => w.scope === "");
    const ws = acctWs.length > 0 ? acctWs : windows;
    let bestRank = -1;
    let lowLeft = 101;
    let lowMark = "";
    let lowTone: QuotaLevel = "ok";

    for (const w of ws) {
      const rank = w.level === "red" ? 2 : w.level === "amber" ? 1 : 0;
      if (rank > bestRank || (rank === bestRank && w.left < lowLeft)) {
        bestRank = rank;
        lowLeft = w.left;
        lowMark = normalizeQuotaMark(w.mark);
        lowTone = w.level;
      }
    }

    if (lowLeft <= 100) {
      const shortMark =
        lowMark.length > 4 ? (lowMark.split(" ").at(-1) ?? "") : lowMark;
      const label =
        shortMark !== "" && shortMark.length <= 4
          ? `${shortMark} ${lowLeft}%`
          : `${lowLeft}%`;
      return { label, tone: lowTone };
    }
  }

  if (qState === "ok" && account.quota?.creditsText) {
    const detail = account.quota.detail?.trim();
    return {
      label: detail
        ? `${account.quota.creditsText} · ${detail}`
        : account.quota.creditsText,
      tone: "ok",
    };
  }

  const grp = accountProfileGroup(account);
  if (grp !== "key") {
    if (!account.quota) {
      return { label: messages.admin_cmft_status_unchecked(), tone: "ok" };
    }
    if (account.quota.detail?.trim()) {
      return { label: account.quota.detail.trim(), tone: "ok" };
    }
    if (qState === "unsupported") {
      return { label: messages.admin_cmft_status_unsupported(), tone: "ok" };
    }
    if (qState && qState !== "ok") {
      return { label: messages.admin_cmft_status_unknown(), tone: "ok" };
    }
  }

  return { label: messages.admin_cmft_status_ok(), tone: "ok" };
}

/**
 * Mirrors Monoid's `pm_status_sort_key` (`profiles_manage.mbt:211`):
 * `[0, 0]` red (most urgent) -> `[1, left]` amber -> `[2, left]` ok with quota -> `[3, 101]` ok without quota.
 */
export function accountStatusSortKey(
  account: CmftSubscriptionAccount,
  nowMs: number
): readonly [number, number] {
  const qState = account.quota?.state?.trim().toLowerCase();
  const rateLimited = isAccountRateLimited(account, nowMs);

  if (
    qState === "signed_out" ||
    qState === "error" ||
    (!rateLimited && Boolean(account.last_error?.trim()))
  ) {
    return [0, 0];
  }
  if (accountNeedsReimport(account)) {
    return [1, 0];
  }
  if (!account.enabled) {
    return [1, 100];
  }
  if (rateLimited) {
    return [0, 0];
  }

  const windows = accountDisplayWindows(account, nowMs);
  if (windows.length > 0) {
    const acctWs = windows.filter((w) => w.scope === "");
    const ws = acctWs.length > 0 ? acctWs : windows;
    let bestRank = 3;
    let lowLeft = 101;
    for (const w of ws) {
      const rank = w.level === "red" ? 0 : w.level === "amber" ? 1 : 2;
      if (rank < bestRank || (rank === bestRank && w.left < lowLeft)) {
        bestRank = rank;
        lowLeft = w.left;
      }
    }
    if (lowLeft <= 100) {
      return [bestRank, lowLeft];
    }
  }

  return [3, 101];
}

export function accountHasIssue(
  account: CmftSubscriptionAccount,
  nowMs: number
): boolean {
  return (
    accountStatusOf(account, nowMs).tone !== "ok" ||
    !account.enabled ||
    accountNeedsReimport(account)
  );
}

// ── Group-level column alignment (1:1 port of Monoid `quota_node.mbt:725-880`) ──

export interface QuotaCompactGroup {
  readonly columns: ReadonlyArray<string>;
  readonly colWidths: ReadonlyArray<number>;
  readonly poolLabelW: number;
  readonly poolColumns: ReadonlyArray<string>;
  readonly poolColWidths: ReadonlyArray<number>;
}

export interface AlignedQuotaSlot {
  readonly mark: string;
  readonly window: PresentedQuotaWindow | null;
}

export interface QuotaSlotMeasure {
  readonly measureChip: (
    markText: string,
    figureSample: string,
    isRefill: boolean
  ) => number;
  readonly measurePoolLabel: (poolName: string) => number;
}

const FIXED_COMPACT_COLUMNS = ["5h", "W", "M"] as const;

/** Canonical column order (`5h`, `W`, `M`, then remaining marks in first-seen order; `quota_node.mbt:742`). */
export function quotaCompactOrder(seen: ReadonlyArray<string>): string[] {
  const out: string[] = [];
  for (const fixed of FIXED_COMPACT_COLUMNS) {
    if (seen.includes(fixed)) {
      out.push(fixed);
    }
  }
  for (const mk of seen) {
    if (!out.includes(mk)) {
      out.push(mk);
    }
  }
  return out;
}

/** Normalizes ASCII digits to `'8'` for tabular-figure width stability (`quota_node.mbt:759`). */
export function quotaCompactTabularSample(value: string): string {
  return value.replaceAll(/[0-9]/g, "8");
}

export function quotaWindowIsRefill(w: PresentedQuotaWindow): boolean {
  return w.left === 0 && Boolean(w.refillShort);
}

export function quotaWindowFigure(w: PresentedQuotaWindow): string {
  if (w.left === 0 && w.refillShort) {
    return w.refillShort;
  }
  return `${Math.max(0, Math.min(100, w.left))}%`;
}

let cachedMeasureContext: CanvasRenderingContext2D | null | undefined;

function getMeasureContext(): CanvasRenderingContext2D | null {
  if (cachedMeasureContext !== undefined) return cachedMeasureContext;
  if (typeof document === "undefined") {
    cachedMeasureContext = null;
    return null;
  }
  try {
    const canvas = document.createElement("canvas");
    cachedMeasureContext = canvas.getContext("2d");
  } catch {
    cachedMeasureContext = null;
  }
  return cachedMeasureContext;
}

function resolveBodyFontFamily(): string {
  if (typeof window !== "undefined" && typeof document !== "undefined") {
    const family = window.getComputedStyle(document.body).fontFamily.trim();
    if (family) return family;
  }
  return "ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, sans-serif";
}

function measureTextPx(text: string, weight: number, sizePx: number): number {
  const ctx = getMeasureContext();
  if (ctx) {
    ctx.font = `${weight} ${sizePx}px ${resolveBodyFontFamily()}`;
    return ctx.measureText(text).width;
  }
  // Deterministic fallback for non-canvas environments (Node / jsdom).
  return text.length * sizePx * 0.62;
}

export function defaultQuotaSlotMeasure(): QuotaSlotMeasure {
  return {
    measureChip: (markText, figureSample, isRefill) => {
      const markW = measureTextPx(markText, 500, 12);
      const figText = isRefill ? `↻ ${figureSample}` : figureSample;
      const figW = measureTextPx(figText, 550, 12);
      // 18px horizontal padding (9px * 2) + 4px flex gap + 2px tabular slack.
      return Math.ceil(markW + 4 + figW + 18 + 2);
    },
    measurePoolLabel: (poolName) => {
      if (!poolName) return 0;
      return Math.ceil(measureTextPx(poolName, 450, 12) + 2);
    },
  };
}

/**
 * Computes a provider group's aligned compact quota layout (`quota_node.mbt:778`):
 * - Non-pooled rows share `columns` (`5h`, `W`, `M`, then remaining marks) and per-column `colWidths`.
 * - Multi-pool rows (e.g. Google `Gemini` + `Claude / GPT`) share `poolLabelW`, `poolColumns`, and `poolColWidths`.
 */
export function computeQuotaCompactGroup(
  accounts: ReadonlyArray<CmftSubscriptionAccount>,
  nowMs: number,
  measure: QuotaSlotMeasure = defaultQuotaSlotMeasure()
): QuotaCompactGroup {
  const nonPoolSeen: string[] = [];
  const poolSeen: string[] = [];
  let poolLabelW = 0;

  const entries: Array<{
    isPooled: boolean;
    parts: ReadonlyArray<QuotaPart>;
    windows: ReadonlyArray<PresentedQuotaWindow>;
  }> = [];

  for (const account of accounts) {
    const windows = accountDisplayWindows(account, nowMs);
    if (windows.length === 0) continue;
    const parts = quotaParts(windows);
    const isPooled = parts.some((p) => p.group !== "");
    entries.push({ isPooled, parts, windows });

    if (isPooled) {
      for (const p of parts) {
        if (p.group !== "") {
          poolLabelW = Math.max(poolLabelW, measure.measurePoolLabel(p.group));
        }
        for (const w of p.windows) {
          const mk = quotaPartMark(p.group, w.mark);
          if (mk !== "" && !poolSeen.includes(mk)) {
            poolSeen.push(mk);
          }
        }
      }
    } else {
      for (const w of windows) {
        const mk = normalizeQuotaMark(w.mark);
        if (mk !== "" && !nonPoolSeen.includes(mk)) {
          nonPoolSeen.push(mk);
        }
      }
    }
  }

  const columns = quotaCompactOrder(nonPoolSeen);
  const poolColumns = quotaCompactOrder(poolSeen);
  const colWidths = columns.map(() => 0);
  const poolColWidths = poolColumns.map(() => 0);

  const slotW = (mk: string, w: PresentedQuotaWindow): number => {
    const sample = quotaCompactTabularSample(quotaWindowFigure(w));
    return measure.measureChip(mk, sample, quotaWindowIsRefill(w));
  };

  for (const entry of entries) {
    if (entry.isPooled) {
      for (const p of entry.parts) {
        for (const w of p.windows) {
          const mk = quotaPartMark(p.group, w.mark);
          const idx = poolColumns.indexOf(mk);
          if (idx >= 0) {
            poolColWidths[idx] = Math.max(poolColWidths[idx]!, slotW(mk, w));
          }
        }
      }
    } else {
      for (const w of entry.windows) {
        const mk = normalizeQuotaMark(w.mark);
        const idx = columns.indexOf(mk);
        if (idx >= 0) {
          colWidths[idx] = Math.max(colWidths[idx]!, slotW(mk, w));
        }
      }
    }
  }

  return {
    columns,
    colWidths,
    poolLabelW,
    poolColumns,
    poolColWidths,
  };
}

/**
 * Aligns a row's quota windows to a provider group's canonical `columns` order (`quota_node.mbt:853`):
 * - Missing leading or intermediate columns become `{ mark, window: null }` placeholders;
 * - Trailing empty columns after the row's last present window are trimmed;
 * - Any window whose mark is not in `columns` is appended at the end.
 */
export function alignQuotaWindows(
  windows: ReadonlyArray<PresentedQuotaWindow>,
  columns: ReadonlyArray<string>,
  markOf: (w: PresentedQuotaWindow) => string = (w) => normalizeQuotaMark(w.mark)
): AlignedQuotaSlot[] {
  if (columns.length === 0) {
    return windows.map((w) => ({ mark: markOf(w), window: w }));
  }

  const used = windows.map(() => false);
  const out: AlignedQuotaSlot[] = [];

  for (const col of columns) {
    let found: PresentedQuotaWindow | null = null;
    for (let i = 0; i < windows.length; i++) {
      if (!used[i] && markOf(windows[i]!) === col) {
        used[i] = true;
        found = windows[i]!;
        break;
      }
    }
    out.push({ mark: col, window: found });
  }

  for (let i = 0; i < windows.length; i++) {
    if (!used[i]) {
      const w = windows[i]!;
      out.push({ mark: markOf(w), window: w });
    }
  }

  let last = out.length;
  while (last > 0 && out[last - 1]!.window === null) {
    last -= 1;
  }
  if (last < out.length) {
    out.length = last;
  }

  return out;
}
