// Lane F's decision (REQ-F-03..F-06): privacy/refusal hard gate -> exact-filename 0 ms fast path (T0-A)
// -> thin candidate collection (up to 8 files: working set + token overlap + recent fallback) to the
// server's ranker (T1) under an end-to-end monotonic 500 ms hard cutoff. Abstains whenever unsure.
import { basename, extname } from "node:path";

import type { MainClock } from "../clock";
import type {
  FunnelStage,
  ProactivityGovernance,
  ProactivityTelemetry,
} from "./arbiter-and-governance";
import { withDeadline, type SpotlightProbe, type StatProbe } from "./file-probes";
import {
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
import { hasHardRefusal, hasSendOrFileCue, redactOutboundText } from "./scope-and-veto";
import type { WorkingSet } from "./working-set";

export const MAX_CANDIDATES = 8;
/** A document in front this recently is in the working set's active cluster. */
export const WORKING_SET_ACTIVE_MS = 10 * 60 * 1000;
/** How new a trusted file must be to count as freshly created. */
export const T0A_WINDOW_MS = 180_000;
/** REQ-F-05: Jev calls per scope. */
export const MAX_T1_CALLS_PER_SCOPE = 2;
/** REQ-F-06: the whole T1 budget, measured monotonically from decision entry / settled text. */
export const T1_BUDGET_MS = 500;
/** Below this the server skips the model anyway; the client does not spend the call. */
export const T1_MIN_REMAINING_MS = 150;

// REQ-F-06 release thresholds, in basis points (also parsed by tools/ranker-bench).
export const T_F_NEED_BP = 6_000;
export const T_F_PICK_BP = 7_500;
export const T_F_MARGIN_BP = 2_000;

const MAX_CANDIDATE_NAME_CODE_POINTS = 120;
const MAX_PRESERVED_EXT_CODE_POINTS = 20;

/** Truncates a T1 candidate filename to `maxCodePoints` while preserving a valid extension (<= 20 code points). */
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

/** This Mac's local calendar date (`YYYY-MM-DD`) of `ms`. */
export function localDate(ms: number) {
  const date = new Date(ms);
  return `${date.getFullYear()}-${pad2(date.getMonth() + 1)}-${pad2(date.getDate())}`;
}

/** What `POST /v1/comma/proactive/file-decide` receives: redacted text and file metadata, nothing else. */
export interface FileDecideRequest {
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
  }[];
  remaining_budget_ms: number;
}

export interface FileDecideResponse {
  need_bp: number;
  pick: string;
  top1_bp: number;
  margin_bp: number;
}

export type FileDecidePort = (
  request: FileDecideRequest,
  signal: AbortSignal
) => Promise<FileDecideResponse | null>;

export type AppCategory = "chat" | "mail" | "issue" | "doc" | "browser" | "other";
export type FileDecideIntent =
  | "screenshot"
  | "clipboard"
  | "download"
  | "comma_attachment"
  | "document"
  | "saved"
  | "recent_doc";

export function fileDecideIntent(source: HotFileSource | undefined): FileDecideIntent {
  switch (source) {
    case "screenshot":
      return "screenshot";
    case "clipboard_file_url":
      return "clipboard";
    case "download_complete":
      return "download";
    case "comma_attachment":
      return "comma_attachment";
    case "ax_document":
      return "document";
    case "spotlight_recent":
      return "recent_doc";
    default:
      return "saved";
  }
}

const ISSUE_APPS = [
  "com.linear",
  "com.atlassian.jira",
  "com.github.GitHubClient",
  "com.height.Height",
];
const CHAT_APPS = [
  "com.tinyspeck.slackmacgap",
  "com.electron.lark",
  "com.larksuite.larkApp",
  "com.bytedance.macos.feishu",
  "com.larksuite.macos.lark",
  "com.tencent.xinWeChat",
  "ru.keepcoder.Telegram",
  "com.apple.MobileSMS",
  "com.hnc.Discord",
  "com.microsoft.teams2",
  "net.whatsapp.WhatsApp",
  "org.whispersystems.signal-desktop",
  "com.tencent.qq",
  "com.alibaba.DingTalkMac",
];
const EMAIL_APPS = [
  "com.apple.mail",
  "com.microsoft.Outlook",
  "com.readdle.SparkDesktop",
];
const BROWSERS = [
  "com.google.Chrome",
  "com.apple.Safari",
  "company.thebrowser.Browser",
  "com.microsoft.edgemac",
  "com.brave.Browser",
  "org.mozilla.firefox",
];

export function appCategory(bundleId: string): AppCategory {
  if (CHAT_APPS.includes(bundleId)) return "chat";
  if (EMAIL_APPS.includes(bundleId)) return "mail";
  if (ISSUE_APPS.includes(bundleId)) return "issue";
  if (BROWSERS.includes(bundleId)) return "browser";
  if (bundleId.startsWith("com.microsoft.") || bundleId.startsWith("com.apple.iWork"))
    return "doc";
  return "other";
}

const COMMON_TOKENS = new Set([
  "screenshot",
  "screen",
  "shot",
  "image",
  "img",
  "file",
  "final",
  "copy",
  "untitled",
  "document",
  "export",
  "scan",
  "photo",
  "download",
  "new",
  "截屏",
  "截图",
  "屏幕",
  "快照",
  "副本",
  "未命",
  "命名",
  "文件",
  "图片",
]);

/** Simple token/bigram overlap between input text and a file name stem (for T1 admission & ordering). */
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
  for (const run of rawStem.match(/\p{Script=Han}{2,}/gu) ?? []) {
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

export interface Candidate {
  file: HotFile;
  stat: HotFileStat;
  viaSpotlight: boolean;
}

export type LaneFDecision =
  | { kind: "show"; via: "T0-A" | "T0-B" | "T1"; candidate: Candidate }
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
  readonly #recallPool: HotFilePool | undefined;
  readonly #workingSet: Pick<WorkingSet, "frontAgoMs"> | undefined;
  readonly #t1CallsByScope = new Map<string, number>();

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
    this.#telemetry.funnel("decided");
    const decision = await this.#decide(input, elapsedMs);
    this.#telemetry.funnel(funnelStageOf(decision));
    return decision;
  }

  async #decide(input: LaneFInput, elapsedMs: () => number): Promise<LaneFDecision> {
    if (!input.localMatchEnabled && !input.cloudRankEnabled)
      return { kind: "abstain", reason: "local_match_off" };
    if (hasHardRefusal(input.text)) return { kind: "abstain", reason: "hard_refusal" };
    const mention = parseFileMention(input.text);
    return mention.hasExplicitMention
      ? this.#decideNamed(input, mention, elapsedMs)
      : this.#decideUnnamed(input, elapsedMs);
  }

  /** Step 1: explicit file name with extension -> 0 ms local T0-A fast path when unique. */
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
    )
      return { kind: "show", via: "T0-A", candidate: only };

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

  /** Step 2: thin candidate collection (working set + token overlap + recent fallback, up to 8 slots). */
  async #decideUnnamed(
    input: LaneFInput,
    elapsedMs: () => number
  ): Promise<LaneFDecision> {
    if (!input.cloudRankEnabled) return { kind: "abstain", reason: "t1_off" };
    if (input.localOnly) return { kind: "abstain", reason: "bulk_paste_local_only" };

    const now = this.#clock.now();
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
      overlap: simpleTokenOverlap(input.text, file.fileName),
      recency: Math.max(file.modifiedAtMs ?? 0, file.openedAtMs ?? 0, file.lastSeenMs),
    }));

    const admitted =
      scored.some((s) => s.fresh) ||
      hasSendOrFileCue(input.text) ||
      scored.some((s) => s.overlap > 0);
    if (!admitted) return { kind: "abstain", reason: "no_evidence" };

    // Priority: 1. working set (fresh / recently in front) -> 2. token overlap -> 3. recent fallback.
    const ranked = scored.toSorted((a, b) => {
      if (a.working !== b.working) return a.working ? -1 : 1;
      if (a.working && b.working) {
        if (a.fresh !== b.fresh) return a.fresh ? -1 : 1;
        if (a.frontAgo !== b.frontAgo) return a.frontAgo - b.frontAgo;
        return b.file.lastSeenMs - a.file.lastSeenMs;
      }
      if (a.overlap > 0 !== b.overlap > 0) return a.overlap > 0 ? -1 : 1;
      if (a.overlap !== b.overlap) return b.overlap - a.overlap;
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
      !hasSendOrFileCue(input.text) &&
      !candidates.some(
        (c) =>
          isFresh(c.file, postProbeNow) ||
          simpleTokenOverlap(input.text, c.file.fileName) > 0
      )
    )
      return { kind: "abstain", reason: "no_evidence" };
    return this.#rankRemotely(input, candidates, elapsedMs);
  }

  /** Step 3: model decision under end-to-end monotonic 500 ms hard cutoff. */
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
    const calls = this.#t1CallsByScope.get(input.scopeKey) ?? 0;
    if (calls >= MAX_T1_CALLS_PER_SCOPE)
      return { kind: "abstain", reason: "t1_scope_limit" };
    const remaining = T1_BUDGET_MS - elapsedMs();
    if (remaining < T1_MIN_REMAINING_MS)
      return { kind: "abstain", reason: "t1_budget" };
    if (input.mayCallCloud && !input.mayCallCloud())
      return { kind: "abstain", reason: "policy_changed" };
    if (input.signal?.aborted) return { kind: "abstain", reason: "policy_changed" };
    if (!this.#governance.takeT1Call())
      return { kind: "abstain", reason: "t1_daily_limit" };
    if (this.#t1CallsByScope.size > 512) this.#t1CallsByScope.clear();
    this.#t1CallsByScope.set(input.scopeKey, calls + 1);

    const now = this.#clock.now();
    const request: FileDecideRequest = {
      input_text: redactOutboundText(input.text),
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
    input.signal?.removeEventListener("abort", abort);
    this.#telemetry.latency("f_t1_end_to_end", this.#monotonicNow() - started);
    if (input.signal?.aborted) return { kind: "abstain", reason: "policy_changed" };
    if (!response)
      return late
        ? { kind: "abstain", reason: "t1_no_answer", timedOut: true }
        : { kind: "abstain", reason: "t1_no_answer" };
    if (elapsedMs() > T1_BUDGET_MS) return { kind: "abstain", reason: "t1_late" };
    if (!input.isGuardCurrent(input.guard))
      return { kind: "abstain", reason: "context_moved" };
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

  async #verify(files: HotFile[], viaSpotlight: boolean): Promise<Candidate[]> {
    const probed = await Promise.all(
      files.map(async (file) => ({ file, stat: await this.#statProbe(file.path) }))
    );
    const out: Candidate[] = [];
    for (const entry of probed) {
      if (!entry.stat) continue;
      if (!viaSpotlight) this.#pool.setStat(entry.file.path, entry.stat);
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

function frontAgoField(ms: number | null) {
  return ms === null ? {} : { front_ago_sec: Math.max(0, Math.floor(ms / 1000)) };
}

function funnelStageOf(decision: LaneFDecision): FunnelStage {
  if (decision.kind === "show") return decision.via === "T1" ? "t1_shown" : "t0_direct";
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
      return "t1_timeout";
    case "t1_no_answer":
      return decision.timedOut ? "t1_timeout" : "t1_no_answer";
    default:
      return "abstained_other";
  }
}
