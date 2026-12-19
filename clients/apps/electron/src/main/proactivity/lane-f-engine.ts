// Lane F's decision (REQ-F-03..F-06): privacy/refusal hard gate -> exact-filename 0 ms fast path (T0-A)
// -> thin candidate collection (up to 8 files: working set + token overlap + recent fallback) to the
// server's ranker (T1) under an end-to-end monotonic 4500 ms hard cutoff. Abstains whenever unsure.
import { basename, extname } from "node:path";

import type { MainClock } from "../clock";
import type {
  FunnelStage,
  ProactivityGovernance,
  ProactivityTelemetry,
} from "./arbiter-and-governance";
import {
  isThumbnailCandidate,
  withDeadline,
  type SpotlightProbe,
  type StatProbe,
} from "./file-probes";
import {
  clipBytes,
  HOT_POOL_MAX_CONTEXT_BYTES,
  hotFileRejection,
  type HotFile,
  type HotFilePool,
  type HotFileSource,
  type HotFileStat,
} from "./hot-file-pool";
import {
  fileMatchesTargets,
  parseFileMention,
  spotlightQueryOf,
  type FileMention,
} from "./file-target";
import {
  BROWSER_BUNDLE_IDS,
  MAIL_BUNDLE_IDS,
  laneFEntry,
  hasSendOrFileCue,
  redactOutboundTextSafe,
  redactSensitiveTextSafe,
} from "./scope-and-veto";
import type { WorkingSet } from "./working-set";

export const MAX_CANDIDATES = 8;
export const WORKING_SET_ACTIVE_MS = 10 * 60 * 1000;
export const T0A_WINDOW_MS = 180_000;
export const L0_FRESH_T0_WINDOW_MS = 120_000;
export const MAX_T1_CALLS_PER_SCOPE = 6;
export const MAX_T1_ATTEMPTS_PER_SCOPE = 12;
export const DESKTOP_T1_MIN_GAP_MS = 1_500;
export const MAX_BROWSER_T1_CALLS_PER_SCOPE = 2;
// Match the server's peer-turn horizon and file-thread cache lifetime.
const THREAD_WINDOW_MS = 15 * 60_000;
const THREAD_COOLDOWN_MS = 10_000;
export const T1_BUDGET_MS = 4_500;
export const T1_MIN_REMAINING_MS = 150;

// REQ-F-06 release thresholds, in basis points (also parsed by tools/ranker-bench).
export const T_F_NEED_BP = 6_000;
export const T_F_PICK_BP = 7_500;
export const T_F_MARGIN_BP = 2_000;

const MAX_CANDIDATE_NAME_CODE_POINTS = 120;
const MAX_PRESERVED_EXT_CODE_POINTS = 20;

export function truncateCandidateFileName(
  fileName: string,
  maxCodePoints = MAX_CANDIDATE_NAME_CODE_POINTS
): string {
  const cps = [...fileName];
  if (cps.length <= maxCodePoints) return fileName;
  const dot = cps.lastIndexOf(".");
  if (dot > 0) {
    const ext = cps.slice(dot);
    if (
      ext.length >= 2 &&
      ext.length <= MAX_PRESERVED_EXT_CODE_POINTS &&
      ext.length < maxCodePoints &&
      !/[\s/\\]/u.test(ext.join(""))
    ) {
      return [...cps.slice(0, maxCodePoints - ext.length), ...ext].join("");
    }
  }
  return cps.slice(0, maxCodePoints).join("");
}

const pad2 = (value: number) => String(value).padStart(2, "0");

export function localDate(ms: number) {
  const date = new Date(ms);
  return `${date.getFullYear()}-${pad2(date.getMonth() + 1)}-${pad2(date.getDate())}`;
}

export const READABLE_THREAD_TYPES = [
  "slack",
  "feishu",
  "lark",
  "gmail",
  "outlook",
  "github",
  "linear",
] as const;
export type ReadableThreadAnchorType = (typeof READABLE_THREAD_TYPES)[number];
export interface ThreadAnchor {
  type: ReadableThreadAnchorType;
  key: string;
}

export interface FileDecideRequest {
  anchor?: ThreadAnchor;
  input_text: string;
  app_category: AppCategory;
  local_date: string;
  candidates: {
    id: string;
    name: string;
    ext: string;
    age_sec?: number;
    modified_date: string;
    opened_date?: string;
    front_ago_sec?: number;
    intent: FileDecideIntent;
    edge_match: boolean;
    context?: string;
  }[];
  remaining_budget_ms: number;
}

export interface FileDecideResponse {
  ok?: true;
  need_bp: number;
  pick: string;
  top1_bp: number;
  margin_bp: number;
}

export type FileDecidePort = (
  request: FileDecideRequest,
  signal: AbortSignal
) => Promise<FileDecideResponse | { ok: false; skipped_reason: string } | null>;

const ALLOWED_SKIPPED_REASONS = new Set([
  "budget_exhausted",
  "yielded",
  "rate_limited",
  "timeout",
  "no_thread_context",
  "no_peer_turn",
]);

export type AppCategory = "chat" | "mail" | "issue" | "doc" | "browser" | "other";
const intents = {
  screenshot: "screenshot",
  clipboard_file_url: "clipboard",
  download_complete: "download",
  comma_attachment: "comma_attachment",
  ax_document: "document",
  spotlight_recent: "recent_doc",
  user_dir_write: "saved",
} as const satisfies Record<HotFileSource, string>;
export type FileDecideIntent = (typeof intents)[HotFileSource];
export function fileDecideIntent(source: HotFileSource | undefined): FileDecideIntent {
  return intents[source ?? "user_dir_write"];
}

const ISSUE_APPS = [
  "com.linear",
  "com.atlassian.jira",
  "com.github.GitHubClient",
  "com.height.Height",
];
export const CHAT_APPS = [
  "com.tinyspeck.slackmacgap",
  "com.electron.lark",
  "com.larksuite.larkApp",
  "com.bytedance.macos.feishu",
  "com.larksuite.macos.lark",
  "com.tencent.xinWeChat",
  "ru.keepcoder.Telegram",
  "org.telegram.desktop",
  "com.apple.MobileSMS",
  "com.hnc.Discord",
  "com.microsoft.teams2",
  "net.whatsapp.WhatsApp",
  "org.whispersystems.signal-desktop",
  "com.tencent.qq",
  "com.alibaba.DingTalkMac",
];
const DOC_APPS = ["com.apple.Notes", "notion.id", "md.obsidian"];

export function appCategory(bundleId: string): AppCategory {
  if (CHAT_APPS.includes(bundleId)) return "chat";
  if (MAIL_BUNDLE_IDS.has(bundleId)) return "mail";
  if (ISSUE_APPS.includes(bundleId)) return "issue";
  if (BROWSER_BUNDLE_IDS.includes(bundleId)) return "browser";
  if (
    DOC_APPS.includes(bundleId) ||
    bundleId.startsWith("com.microsoft.") ||
    bundleId.startsWith("com.apple.iWork")
  )
    return "doc";
  return "other";
}

const COMMON_TOKENS = new Set(
  "screenshot screen shot image img file final copy untitled document export scan photo download new 截屏 截图 屏幕 快照 副本 未命 命名 文件 图片".split(
    " "
  )
);

const CONTEXT_STOPWORDS = new Set(
  "this that with from have your will about into more what when where here there they them then than been were some just only also very much most such each which their would could should".split(
    " "
  )
);

function hanBigramOverlap(source: string, haystack: string, seen: Set<string>): number {
  let score = 0;
  for (const run of source.match(/\p{Script=Han}{2,}/gu) ?? []) {
    const chars = [...run];
    for (let i = 0; i + 2 <= chars.length; i++) {
      const bigram = chars[i]! + chars[i + 1]!;
      if (
        !COMMON_TOKENS.has(bigram) &&
        !seen.has(bigram) &&
        haystack.includes(bigram)
      ) {
        seen.add(bigram);
        score += 1;
      }
    }
  }
  return score;
}

export function simpleTokenOverlap(text: string, fileName: string): number {
  const haystack = text.normalize("NFKC").toLowerCase();
  const rawStem = fileName
    .slice(0, fileName.length - extname(fileName).length)
    .normalize("NFKC")
    .toLowerCase();
  if (!rawStem) return 0;
  let score = [...rawStem].length >= 3 && haystack.includes(rawStem) ? 3 : 0;
  const seen = new Set<string>();
  for (const run of rawStem.match(/[a-z0-9]{2,}/g) ?? []) {
    if (!COMMON_TOKENS.has(run) && !seen.has(run) && haystack.includes(run)) {
      seen.add(run);
      score += 1;
    }
  }
  return score + hanBigramOverlap(rawStem, haystack, seen);
}

export function contextTokenOverlap(text: string, context?: string): number {
  if (!context) return 0;
  const haystack = text.normalize("NFKC").toLowerCase();
  const stripped = context
    .replace(/\[(?:email|phone|token|secret)\]/gi, " ")
    .normalize("NFKC")
    .toLowerCase();
  const words = new Set(haystack.match(/[a-z0-9]+/g) ?? []);
  const seen = new Set<string>();
  let score = 0;
  for (const w of stripped.match(/[a-z0-9]+/g) ?? []) {
    if (
      (w.length >= 4 || (w.length >= 3 && /\d/.test(w))) &&
      !COMMON_TOKENS.has(w) &&
      !CONTEXT_STOPWORDS.has(w) &&
      !seen.has(w) &&
      words.has(w)
    ) {
      seen.add(w);
      score += 1;
    }
  }
  return score + hanBigramOverlap(stripped, haystack, seen);
}

export interface Candidate {
  file: HotFile;
  stat: HotFileStat;
  viaSpotlight: boolean;
}

export type LaneFDecision =
  | { kind: "show"; via: "T0-A" | "T1"; candidate: Candidate }
  | {
      kind: "abstain";
      reason: string;
      timedOut?: true;
    };

export interface DecisionGuard {
  authEpoch: number;
  contextEpoch: number;
  windowId: number | null;
  inputTextHash: string;
}

export interface LaneFInput {
  anchor?: ThreadAnchor;
  text: string;
  appBundleId: string;
  placeLabels: string[];
  scopeKey: string;
  settledAtMs: number;
  settledAtMonoMs?: number;
  guard: DecisionGuard;
  isGuardCurrent: (guard: DecisionGuard) => boolean;
  isDismissed: (path: string) => boolean;
  localOnly: boolean;
  localMatchEnabled: boolean;
  cloudRankEnabled: boolean;
  mayCallCloud?: () => boolean;
  signal?: AbortSignal;
}

export class LaneFEngine {
  readonly #clock: MainClock;
  readonly #pool: HotFilePool;
  readonly #statProbe: StatProbe;
  readonly #spotlight: SpotlightProbe;
  readonly #fileDecide: FileDecidePort | undefined;
  readonly #onT1Candidates: ((candidates: readonly Candidate[]) => void) | undefined;
  readonly #governance: ProactivityGovernance;
  readonly #telemetry: ProactivityTelemetry;
  readonly #homeDirectory: string;
  readonly #realpath: (path: string) => Promise<string | null>;
  // Keep passive events out of T0. They may inform T1 or explicitly authorized excerpts.
  readonly #recallPool: HotFilePool | undefined;
  readonly #workingSet: Pick<WorkingSet, "frontAgoMs"> | undefined;
  readonly #t1CallsByScope = new Map<
    string,
    { starts: number[]; readyAt: number; attempts: number }
  >();

  constructor(deps: {
    clock: MainClock;
    pool: HotFilePool;
    statProbe: StatProbe;
    spotlight: SpotlightProbe;
    fileDecide?: FileDecidePort | undefined;
    onT1Candidates?: (candidates: readonly Candidate[]) => void;
    governance: ProactivityGovernance;
    telemetry: ProactivityTelemetry;
    homeDirectory: string;
    realpath?: (path: string) => Promise<string | null>;
    recallPool?: HotFilePool | undefined;
    workingSet?: Pick<WorkingSet, "frontAgoMs"> | undefined;
  }) {
    this.#clock = deps.clock;
    this.#pool = deps.pool;
    this.#statProbe = deps.statProbe;
    this.#spotlight = deps.spotlight;
    this.#fileDecide = deps.fileDecide;
    this.#onT1Candidates = deps.onT1Candidates;
    this.#governance = deps.governance;
    this.#telemetry = deps.telemetry;
    this.#homeDirectory = deps.homeDirectory;
    this.#realpath = deps.realpath ?? (async (path) => path);
    this.#recallPool = deps.recallPool;
    this.#workingSet = deps.workingSet;
  }

  reset() {
    this.#t1CallsByScope.clear();
  }

  #monotonicNow(): number {
    return this.#clock.monotonicNowMs?.() ?? this.#clock.now();
  }

  async decide(input: LaneFInput): Promise<LaneFDecision> {
    const startedMonoMs = input.settledAtMonoMs ?? this.#monotonicNow();
    const elapsedMs = () => Math.max(0, this.#monotonicNow() - startedMonoMs);
    let settled = false;
    const settle = (stage: Parameters<ProactivityTelemetry["funnel"]>[0]) => {
      if (settled) return;
      settled = true;
      this.#telemetry.funnel("decided");
      this.#telemetry.funnel(stage);
    };
    const onAbort = () => settle("abstained_other");
    if (input.signal?.aborted) onAbort();
    else input.signal?.addEventListener("abort", onAbort, { once: true });
    try {
      const decision = await this.#decide(input, elapsedMs);
      settle(funnelStageOf(decision));
      return decision;
    } finally {
      input.signal?.removeEventListener("abort", onAbort);
    }
  }

  async #decide(input: LaneFInput, elapsedMs: () => number): Promise<LaneFDecision> {
    if (!input.localMatchEnabled && !input.cloudRankEnabled)
      return { kind: "abstain", reason: "local_match_off" };
    const entry = laneFEntry(input.text, !!input.anchor && input.cloudRankEnabled);
    if (entry.kind === "length") return { kind: "abstain", reason: "length" };
    if (entry.kind === "refused") return { kind: "abstain", reason: "hard_refusal" };
    const mention = parseFileMention(input.text);
    return mention.hasExplicitMention
      ? this.#decideNamed(input, mention, elapsedMs)
      : this.#decideUnnamed(input, elapsedMs);
  }

  async #decideNamed(
    input: LaneFInput,
    mention: FileMention,
    elapsedMs: () => number
  ): Promise<LaneFDecision> {
    const { targets } = mention;
    const exact = (fileName: string) =>
      fileMatchesTargets(fileName, input.text, targets);
    const allNamed = this.#pool
      .entries()
      .filter((file) => exact(file.fileName) && !input.isDismissed(file.path));
    let truncated = allNamed.length > MAX_CANDIDATES;
    let candidates = await this.#verify(allNamed.slice(0, MAX_CANDIDATES), false);
    if (!input.isGuardCurrent(input.guard))
      return { kind: "abstain", reason: "context_moved" };
    const query = mention.spotlightQuery ?? spotlightQueryOf(targets);
    if (candidates.length === 0 && query) {
      const started = this.#monotonicNow();
      const found = await this.#spotlightCandidates(query, exact, input.isDismissed);
      this.#telemetry.latency("f_spotlight", this.#monotonicNow() - started);
      if (!input.isGuardCurrent(input.guard))
        return { kind: "abstain", reason: "context_moved" };
      candidates = found.candidates;
      truncated = truncated || found.truncated;
    }
    const only = candidates.length === 1 ? candidates[0]! : undefined;
    if (
      input.localMatchEnabled &&
      !truncated &&
      mention.mentionCount <= 1 &&
      targets.length <= 1 &&
      only &&
      (only.file.tier === "T0" || only.viaSpotlight)
    ) {
      this.#telemetry.funnel("t0_exact_selected");
      return { kind: "show", via: "T0-A", candidate: only };
    }

    if (input.cloudRankEnabled) {
      const seen = new Set(candidates.map((entry) => entry.file.path));
      const extra = (this.#recallPool?.entries() ?? [])
        .filter(
          (file) =>
            exact(file.fileName) &&
            !seen.has(file.path) &&
            !input.isDismissed(file.path)
        )
        .slice(0, Math.max(0, MAX_CANDIDATES - candidates.length));
      if (extra.length > 0) {
        candidates = [...candidates, ...(await this.#verify(extra, false))];
        if (!input.isGuardCurrent(input.guard))
          return { kind: "abstain", reason: "context_moved" };
      }
    }
    if (candidates.length === 0)
      return { kind: "abstain", reason: "named_file_not_found" };
    return this.#rankRemotely(input, candidates, elapsedMs);
  }

  async #decideUnnamed(
    input: LaneFInput,
    elapsedMs: () => number
  ): Promise<LaneFDecision> {
    const now = this.#clock.now();
    const find = (at: number) =>
      findUniqueFreshT0(this.#pool.entries(), at, input.isDismissed);
    const freshT0 =
      input.localMatchEnabled &&
      input.text.trim().length > 0 &&
      hasStrongL0SendCue(input.text)
        ? find(now)
        : null;
    if (freshT0 && matchesL0ForFile(input.text, freshT0)) {
      const hotRev = this.#pool.rev;
      const verifiedL0 = await this.#verify([freshT0], false, hotRev);
      if (!input.isGuardCurrent(input.guard))
        return { kind: "abstain", reason: "context_moved" };
      const postFresh = find(this.#clock.now());
      if (
        verifiedL0.length === 1 &&
        this.#pool.rev === hotRev &&
        postFresh &&
        postFresh.path === verifiedL0[0]!.file.path &&
        matchesL0ForFile(input.text, postFresh)
      ) {
        this.#telemetry.funnel("t0_l0_selected");
        return { kind: "show", via: "T0-A", candidate: verifiedL0[0]! };
      }
    }
    if (!input.cloudRankEnabled) return { kind: "abstain", reason: "t1_off" };
    if (input.localOnly) return { kind: "abstain", reason: "bulk_paste_local_only" };

    const byPath = new Map<string, HotFile>();
    for (const file of [
      ...this.#pool.entries(),
      ...(this.#recallPool?.entries() ?? []),
    ]) {
      if (!byPath.has(file.path) && !input.isDismissed(file.path))
        byPath.set(file.path, file);
    }
    const files = [...byPath.values()];
    if (files.length === 0) return { kind: "abstain", reason: "no_evidence" };

    const isFresh = (file: HotFile, atMs: number) =>
      file.tier === "T0" &&
      file.t0SeenMs !== null &&
      atMs - file.t0SeenMs <= T0A_WINDOW_MS;
    const frontAgo = (file: HotFile) => this.#workingSet?.frontAgoMs(file.path) ?? null;
    const isWorking = (file: HotFile) => {
      const ago = frontAgo(file);
      return isFresh(file, now) || (ago !== null && ago <= WORKING_SET_ACTIVE_MS);
    };
    const scored = files.map((file) => ({
      file,
      fresh: isFresh(file, now),
      working: isWorking(file),
      frontAgo: frontAgo(file) ?? Infinity,
      nameOverlap: simpleTokenOverlap(input.text, file.fileName),
      ctxOverlap: contextTokenOverlap(input.text, file.context),
      recency: Math.max(file.modifiedAtMs ?? 0, file.openedAtMs ?? 0, file.lastSeenMs),
    }));

    const admitted =
      !!input.anchor ||
      scored.some((s) => s.fresh) ||
      hasSendOrFileCue(input.text) ||
      scored.some((s) => s.nameOverlap > 0 || s.ctxOverlap > 0);
    if (!admitted) return { kind: "abstain", reason: "no_evidence" };

    // Priority: 1. working set (fresh / recently in front) -> 2. filename overlap -> 3. context overlap -> 4. recent fallback.
    const ranked = scored.toSorted((a, b) => {
      if (a.working !== b.working) return a.working ? -1 : 1;
      if (a.working && b.working) {
        if (a.fresh !== b.fresh) return a.fresh ? -1 : 1;
        if (a.frontAgo !== b.frontAgo) return a.frontAgo - b.frontAgo;
        return b.file.lastSeenMs - a.file.lastSeenMs;
      }
      if (a.nameOverlap > 0 !== b.nameOverlap > 0) return a.nameOverlap > 0 ? -1 : 1;
      if (a.nameOverlap !== b.nameOverlap) return b.nameOverlap - a.nameOverlap;
      if (a.ctxOverlap > 0 !== b.ctxOverlap > 0) return a.ctxOverlap > 0 ? -1 : 1;
      if (a.ctxOverlap !== b.ctxOverlap) return b.ctxOverlap - a.ctxOverlap;
      return b.recency - a.recency || b.file.lastSeenMs - a.file.lastSeenMs;
    });

    const verified = await this.#verify(
      ranked.slice(0, MAX_CANDIDATES * 2).map((s) => s.file),
      false
    );
    if (!input.isGuardCurrent(input.guard))
      return { kind: "abstain", reason: "context_moved" };
    const candidates = verified.slice(0, MAX_CANDIDATES);
    if (candidates.length === 0) return { kind: "abstain", reason: "no_candidates" };
    const postProbeNow = this.#clock.now();
    if (
      !input.anchor &&
      !hasSendOrFileCue(input.text) &&
      !candidates.some(
        (c) =>
          isFresh(c.file, postProbeNow) ||
          simpleTokenOverlap(input.text, c.file.fileName) > 0 ||
          contextTokenOverlap(input.text, c.file.context) > 0
      )
    )
      return { kind: "abstain", reason: "no_evidence" };
    return this.#rankRemotely(input, candidates, elapsedMs);
  }

  async #rankRemotely(
    input: LaneFInput,
    candidates: Candidate[],
    elapsedMs: () => number
  ): Promise<LaneFDecision> {
    if (!input.cloudRankEnabled) return { kind: "abstain", reason: "t1_off" };
    if (input.localOnly) return { kind: "abstain", reason: "bulk_paste_local_only" };
    if (candidates.length === 0) return { kind: "abstain", reason: "no_candidates" };
    this.#onT1Candidates?.(candidates);
    if (!this.#fileDecide) return { kind: "abstain", reason: "t1_unavailable" };
    const browser = input.anchor && BROWSER_BUNDLE_IDS.includes(input.appBundleId);
    const at = this.#monotonicNow();
    const calls = this.#t1CallsByScope.get(input.scopeKey) ?? {
      starts: [],
      readyAt: 0,
      attempts: 0,
    };
    if (at < calls.readyAt) return { kind: "abstain", reason: "t1_scope_limit" };
    if (browser) {
      calls.starts = calls.starts.filter((start) => at - start < THREAD_WINDOW_MS);
    } else if (calls.attempts >= MAX_T1_ATTEMPTS_PER_SCOPE) {
      return { kind: "abstain", reason: "t1_scope_limit" };
    }
    const scopeLimit = browser
      ? MAX_BROWSER_T1_CALLS_PER_SCOPE
      : MAX_T1_CALLS_PER_SCOPE;
    if (calls.starts.length >= scopeLimit)
      return { kind: "abstain", reason: "t1_scope_limit" };
    const remaining = T1_BUDGET_MS - elapsedMs();
    if (remaining < T1_MIN_REMAINING_MS)
      return { kind: "abstain", reason: "t1_budget" };
    if (input.mayCallCloud && !input.mayCallCloud())
      return { kind: "abstain", reason: "policy_changed" };
    if (input.signal?.aborted) return { kind: "abstain", reason: "policy_changed" };
    const redactedInput = redactOutboundTextSafe(input.text);
    if (!redactedInput.ok) return { kind: "abstain", reason: "redaction_blocked" };
    if (!this.#governance.takeT1Call())
      return { kind: "abstain", reason: "t1_daily_limit" };
    const callToken = at;
    calls.starts.push(callToken);
    if (!browser) calls.attempts += 1;
    const refundScopeCall = (throttle: boolean) => {
      const idx = calls.starts.lastIndexOf(callToken);
      if (idx >= 0) calls.starts.splice(idx, 1);
      if (throttle && !browser)
        calls.readyAt = this.#monotonicNow() + DESKTOP_T1_MIN_GAP_MS;
    };
    if (browser) calls.readyAt = at + T1_BUDGET_MS + THREAD_COOLDOWN_MS;
    this.#t1CallsByScope.delete(input.scopeKey);
    this.#t1CallsByScope.set(input.scopeKey, calls);
    if (this.#t1CallsByScope.size > 512)
      this.#t1CallsByScope.delete(this.#t1CallsByScope.keys().next().value!);

    const now = this.#clock.now();
    const request: FileDecideRequest = {
      ...(input.anchor ? { anchor: input.anchor } : {}),
      input_text: redactedInput.text,
      app_category: appCategory(input.appBundleId),
      local_date: localDate(now),
      candidates: candidates.map(({ file, stat, viaSpotlight }, index) => ({
        id: `c${index}`,
        name: truncateCandidateFileName(file.fileName),
        ext: [...file.ext].slice(0, 16).join(""),
        ...(viaSpotlight ||
        file.sources.every((source) => source === "spotlight_recent")
          ? {}
          : { age_sec: Math.max(0, Math.floor((now - file.lastSeenMs) / 1000)) }),
        modified_date: localDate(stat.mtimeMs),
        ...(file.openedAtMs === null
          ? {}
          : { opened_date: localDate(file.openedAtMs) }),
        ...frontAgoField(this.#workingSet?.frontAgoMs(file.path) ?? null),
        intent: fileDecideIntent(file.sources[file.sources.length - 1]),
        edge_match: file.sourceEdges.some((edge) => input.placeLabels.includes(edge)),
        ...candidateContextField(file.context),
      })),
      remaining_budget_ms: Math.floor(remaining),
    };
    const controller = new AbortController();
    const abort = () => controller.abort();
    input.signal?.addEventListener("abort", abort, { once: true });
    const started = this.#monotonicNow();
    this.#telemetry.funnel("t1_sent");
    let late = false;
    const response = await withDeadline(
      this.#clock,
      remaining,
      this.#fileDecide(request, controller.signal).catch(() => null),
      null,
      () => {
        late = true;
        controller.abort();
      }
    );
    if (browser) calls.readyAt = this.#monotonicNow() + THREAD_COOLDOWN_MS;
    input.signal?.removeEventListener("abort", abort);
    this.#telemetry.latency("f_t1_end_to_end", this.#monotonicNow() - started);
    if (input.signal?.aborted) {
      refundScopeCall(false);
      return { kind: "abstain", reason: "policy_changed" };
    }
    if (!response) {
      if (!browser || late) refundScopeCall(true);
      return late
        ? { kind: "abstain", reason: "t1_timeout", timedOut: true }
        : { kind: "abstain", reason: "t1_no_answer" };
    }
    if (response.ok === false) {
      if (!browser) refundScopeCall(true);
      const code = ALLOWED_SKIPPED_REASONS.has(response.skipped_reason)
        ? response.skipped_reason
        : "unknown";
      return { kind: "abstain", reason: `t1_skipped:${code}` };
    }
    if (!input.isGuardCurrent(input.guard)) {
      refundScopeCall(false);
      return { kind: "abstain", reason: "context_moved" };
    }
    const pick = /^c(\d)$/.exec(response.pick);
    const index = pick ? Number(pick[1]) : -1;
    if (
      response.need_bp >= T_F_NEED_BP &&
      response.pick !== "none" &&
      index >= 0 &&
      index < candidates.length &&
      response.top1_bp >= T_F_PICK_BP &&
      response.margin_bp >= T_F_MARGIN_BP
    )
      return { kind: "show", via: "T1", candidate: candidates[index]! };
    return { kind: "abstain", reason: "t1_below_threshold" };
  }

  async #verify(
    files: HotFile[],
    viaSpotlight: boolean,
    expectedHotRev?: number
  ): Promise<Candidate[]> {
    const probed = await Promise.all(
      files.map(async (file) => ({ file, stat: await this.#statProbe(file.path) }))
    );
    const out: Candidate[] = [];
    for (const entry of probed) {
      if (!entry.stat) continue;
      if (
        !viaSpotlight &&
        (expectedHotRev === undefined || this.#pool.rev === expectedHotRev)
      )
        this.#pool.setStat(entry.file.path, entry.stat);
      out.push({ file: entry.file, stat: entry.stat, viaSpotlight });
    }
    return out;
  }

  async #spotlightCandidates(
    query: string | null,
    accept: (fileName: string) => boolean,
    isDismissed: (path: string) => boolean
  ): Promise<{ candidates: Candidate[]; truncated: boolean }> {
    if (!query) return { candidates: [], truncated: false };
    const now = this.#clock.now();
    const result = await this.#spotlight(query);
    const canonical = await Promise.all(
      result.paths.map((path) => this.#realpath(path))
    );
    const paths = [...new Set(canonical)].filter(
      (path): path is string =>
        path !== null &&
        hotFileRejection(path, {
          homeDirectory: this.#homeDirectory,
          tmpDirectories: [],
        }) === null &&
        !this.#pool.get(path) &&
        !isDismissed(path) &&
        accept(basename(path))
    );
    const truncated = result.truncated || paths.length > MAX_CANDIDATES;
    const files: HotFile[] = paths.slice(0, MAX_CANDIDATES).map((path) => {
      const fileName = basename(path);
      return {
        path,
        fileName,
        ext: extname(fileName).slice(1).toLowerCase(),
        tier: "T1",
        sources: [],
        firstSeenMs: now,
        lastSeenMs: now,
        t0SeenMs: null,
        sourceEdges: [],
        stat: null,
        recommended: false,
        openedAtMs: null,
        modifiedAtMs: null,
      };
    });
    return { candidates: await this.#verify(files, true), truncated };
  }
}

export function isL0FreshT0(file: HotFile, atMs: number): boolean {
  return (
    file.tier === "T0" &&
    file.t0SeenMs !== null &&
    atMs - file.t0SeenMs <= L0_FRESH_T0_WINDOW_MS &&
    file.t0SeenMs <= atMs + 5_000
  );
}

function findUniqueFreshT0(
  entries: readonly HotFile[],
  now: number,
  isDismissed: (p: string) => boolean
) {
  let found: HotFile | null = null;
  for (const f of entries) {
    if (!isL0FreshT0(f, now) || isDismissed(f.path)) continue;
    if (found) return null;
    found = f;
  }
  return found;
}

const L0_QUESTION_BLOCK =
  /[?？]|(?:怎么|如何|咋|能不能|能否|要不|吗|可以(?:发|传|给|帮))|\b(?:how to|can i|can you|could you|should i|would you|will you|do you|did you|have you|are you|thanks for|thank you for)\b/i;
const L0_CN_NON_SEND = /沙发|开发|头发|出发|爆发|启发|研发|批发/g;
const L0_CN_ACTION =
  /发(?:你|给你|一下|过去|过来|出来|张|一张|份|个)|传(?:你|给你|一下|过去)|附(?:上|个|一下)|贴(?:一下|给你)|甩你|转(?:你|给你)|给你看|同步给你/;
const L0_EN_IDIOM = /\b(?:please (?:see|find) attached|attached (?:is|are|here))\b/i;
const L0_EN_BIND =
  /(?:^(?:sending|attaching|attach|sharing|uploading)|(?:^| )(?:here's|here (?:is|are)|(?:i'll|i will) (?:send|attach|share)|(?:i'm|i am) (?:sending|attaching|sharing|uploading))) (?:(?:you|over) )?(?:(?:the|my|our|this|that|an?) )?([a-z0-9]+)(?=$| )/g;

const L0_EXT_FAMILIES: readonly [string, RegExp][] = [
  ["video", /^(?:mp4|mov|m4v|avi|mkv|webm)$/],
  ["audio", /^(?:m4a|mp3|wav)$/],
  ["archive", /^(?:zip|tar|gz|tgz|7z|rar)$/],
  ["sheet", /^(?:xls|xlsx|csv|tsv|numbers|ods)$/],
  ["slide", /^(?:ppt|pptx|key|odp)$/],
  ["doc", /^(?:doc|docx|pages|rtf|txt|md|markdown|odt|epub)$/],
];
const L0_OBJECTS: readonly [string, RegExp | null, string][] = [
  [
    "image",
    /截图|截屏|图片|照片|原图|配图|大图|长图|发张图|发一张图|发个图|附个图/,
    " screenshot image photo picture png jpg jpeg webp heic gif ",
  ],
  ["video", /视频|录屏/, " video recording mp4 mov m4v avi mkv webm "],
  ["audio", /录音|音频/, " audio mp3 m4a wav "],
  ["archive", /压缩包/, " archive zip tar gz tgz 7z rar "],
  ["pdf", null, " pdf "],
  ["sheet", /表格/, " spreadsheet sheet xls xlsx csv "],
  ["slide", /幻灯片/, " slide deck ppt pptx "],
  [
    "doc",
    /文档|合同|报价|发票|简历|账单|报告|方案/,
    " doc document docx contract invoice resume report ",
  ],
  ["any", /文件|附件/, " file attachment "],
];
const L0_DOTTED_EXT =
  /(?:^|[\s，。！？；：、（）,;:!?()[\]])\.([a-z][a-z0-9]{1,8})(?![a-z0-9_])/giu;
const l0Compat = (fam: string, req: string) =>
  req === "any" || req === fam || (fam === "pdf" && req === "doc");
const asciiTokens = (s: string) =>
  (s.match(/[A-Za-z0-9]+(?:'[A-Za-z0-9]+)*/g) ?? []).map((w) => w.toLowerCase());
const l0EnFam = (w: string) =>
  L0_OBJECTS.find(
    ([, , en]) =>
      en.includes(` ${w} `) ||
      (w !== "audios" && w.endsWith("s") && en.includes(` ${w.slice(0, -1)} `))
  )?.[0];
const hasDottedExtConflict = (text: string, ext: string) =>
  [...text.matchAll(L0_DOTTED_EXT)].some((m) => m[1]!.toLowerCase() !== ext);

function evalL0Text(text: string, fam: string | null): boolean {
  const norm = text.replace(/[\u2018\u2019\u201B\u02BC\uFF07]/g, "'");
  if (L0_QUESTION_BLOCK.test(norm)) return false;
  const bad = (r: string) => !!fam && !l0Compat(fam, r);
  let hit = false;
  for (const c of norm.split(/[，。！？；,;\r\n!]|\.(?=[ \t\r\n]|$)/)) {
    const toks = asciiTokens(c);
    const fams = L0_OBJECTS.filter(
      ([f, re]) => re?.test(c) || toks.some((w) => l0EnFam(w) === f)
    ).map(([f]) => f);
    if (
      (L0_CN_ACTION.test(c.replace(L0_CN_NON_SEND, " ")) && fams.length > 0) ||
      L0_EN_IDIOM.test(c)
    ) {
      hit = true;
      if (fams.some(bad)) return false;
    }
    for (const m of toks.join(" ").matchAll(L0_EN_BIND)) {
      const req = l0EnFam(m[1]!);
      if (req && ((hit = true), req === "any" ? fams.some(bad) : bad(req)))
        return false;
    }
  }
  return hit;
}
export const hasStrongL0SendCue = (text: string) => evalL0Text(text, null);
export const matchesL0ForFile = (text: string, file: HotFile) =>
  !hasDottedExtConflict(text, file.ext) && evalL0Text(text, fileFamilyOf(file));

function fileFamilyOf(file: HotFile): string {
  if (isThumbnailCandidate(file.ext) || file.sources.includes("screenshot"))
    return "image";
  if (file.ext === "pdf") return "pdf";
  for (const [fam, re] of L0_EXT_FAMILIES) if (re.test(file.ext)) return fam;
  return "other";
}

export function hasL0MediaConflict(text: string, file: HotFile): boolean {
  if (hasDottedExtConflict(text, file.ext)) return true;
  const fam = fileFamilyOf(file);
  const toks = asciiTokens(text);
  const reqs = L0_OBJECTS.flatMap(([f, re]) =>
    f !== "any" && (re?.test(text) || toks.some((w) => l0EnFam(w) === f)) ? [f] : []
  );
  return reqs.length > 0 && !reqs.some((r) => l0Compat(fam, r));
}

function frontAgoField(ms: number | null) {
  return ms === null ? {} : { front_ago_sec: Math.max(0, Math.floor(ms / 1000)) };
}

function candidateContextField(context?: string) {
  if (!context) return {};
  const redacted = redactSensitiveTextSafe(context);
  if (!redacted.ok) return {};
  const clean = clipBytes(
    redacted.text.replace(/[\p{Cc}\s]+/gu, " ").trim(),
    HOT_POOL_MAX_CONTEXT_BYTES
  ).trim();
  return clean ? { context: clean } : {};
}

function funnelStageOf(decision: LaneFDecision): FunnelStage {
  if (decision.kind === "show")
    return decision.via === "T1" ? "t1_selected" : "t0_selected";
  if (decision.reason.startsWith("t1_skipped:")) return "t1_skipped";
  switch (decision.reason) {
    case "hard_refusal":
      return "hard_refusal";
    case "no_candidates":
    case "named_file_not_found":
      return "no_candidates";
    case "no_evidence":
      return "no_evidence";
    case "t1_scope_limit":
    case "t1_daily_limit":
    case "t1_budget":
      return "t1_budget_cap";
    case "t1_below_threshold":
      return "t1_abstained";
    case "t1_late":
    case "t1_timeout":
      return "t1_timeout";
    case "t1_no_answer":
      return decision.timedOut ? "t1_timeout" : "t1_no_answer";
    default:
      return "abstained_other";
  }
}
