// Lane F's decision (REQ-F-03..F-06): local recall of at most 8 hot files, a local T0 answer when the evidence is
// unique and from a trusted source, otherwise at most one T1 call to the server's ranker with metadata only. The
// engine abstains whenever it is unsure: no card is the default.
import { basename, extname } from "node:path";

import type { MainClock } from "../clock";
import type {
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
  type FileTarget,
} from "./file-target";
import { hasActionVerb, hasFileNoun, redactOutboundText } from "./scope-and-veto";

export const MAX_CANDIDATES = 8;
/** T0-A: how new the one trusted file must be. */
export const T0A_WINDOW_MS = 180_000;
/** REQ-F-05: Jev calls per scope. */
export const MAX_T1_CALLS_PER_SCOPE = 2;
/** REQ-F-06: the whole T1 budget, measured from when the text settled. */
export const T1_BUDGET_MS = 500;
/** Below this the server skips the model anyway; the client does not spend the call. */
export const T1_MIN_REMAINING_MS = 150;

// REQ-F-06 release thresholds, in basis points. These are starting values: calibrate them on the tuning split with
// `offline-eval.ts` (REQ-GOV-02) and freeze them here before the blind split is read. Never tune on the blind split.
export const T_F_NEED_BP = 7_000;
export const T_F_PICK_BP = 7_500;
export const T_F_MARGIN_BP = 2_000;

/** What `POST /v1/comma/proactive/file-decide` receives: redacted text and file metadata, nothing else. */
export interface FileDecideRequest {
  input_text: string;
  app_category: AppCategory;
  candidates: {
    /** `c0`..`c{k-1}`, what the server's `pick` names. */
    id: string;
    name: string;
    ext: string;
    age_sec: number;
    intent: FileDecideIntent;
    edge_match: boolean;
  }[];
  remaining_budget_ms: number;
}
/** The server's answer: `pick` is `c0`..`c{k-1}` or `none`. */
export interface FileDecideResponse {
  need_bp: number;
  pick: string;
  top1_bp: number;
  margin_bp: number;
}
/** Calls the ranker; null for any failure, refusal or skip. Never throws. */
export type FileDecidePort = (
  request: FileDecideRequest,
  signal: AbortSignal
) => Promise<FileDecideResponse | null>;

/** The server's closed `app_category` list (`ProactiveFileDecideEndpoints`). */
export type AppCategory = "chat" | "mail" | "issue" | "doc" | "browser" | "other";
/** The server's closed `intent` list: how the file came to this person. */
export type FileDecideIntent =
  | "screenshot"
  | "clipboard"
  | "download"
  | "comma_attachment"
  | "document"
  | "saved";
/** A candidate's latest source as the server names it; a file Spotlight found is one the person saved. */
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

/** Name parts too common to tell files apart. */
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
  "屏幕快照",
  "副本",
  "未命名",
  "文件",
  "图片",
]);
const IMAGE_EXTENSIONS = new Set([
  "png",
  "jpg",
  "jpeg",
  "webp",
  "heic",
  "gif",
  "tiff",
  "bmp",
]);
const IMAGE_WORDS =
  /(截图|截屏|图片|照片|screenshot|screen\s*shot|image|photo|picture)/i;
const EXTENSION_WORDS =
  /\b(pdf|docx?|xlsx?|pptx?|csv|key|numbers|pages|zip|png|jpe?g|mov|mp4)\b/gi;

function normalize(value: string) {
  return value.normalize("NFKC").toLowerCase();
}

function stem(fileName: string) {
  return fileName.slice(0, fileName.length - extname(fileName).length);
}

function nameTokens(fileName: string) {
  return normalize(stem(fileName))
    .split(/[\s_\-.()[\]{}+,，、。]+|(?<=[a-z])(?=\d)|(?<=\d)(?=[a-z])/u)
    .filter((token) => {
      if (COMMON_TOKENS.has(token)) return false;
      if (/^\d+$/.test(token)) return token.length >= 4 && !/^(19|20)\d\d$/.test(token);
      if (
        /\p{Script=Han}|\p{Script=Hiragana}|\p{Script=Katakana}|\p{Script=Hangul}/u.test(
          token
        )
      )
        return [...token].length >= 2;
      return token.length >= 4;
    });
}

export interface LexicalHit {
  /** The whole name (or its stem) is in the text. */
  fullName: boolean;
  /** Distinctive parts of the name that are in the text. */
  tokens: string[];
  score: number;
}

export function lexicalHit(text: string, fileName: string): LexicalHit {
  const haystack = normalize(text);
  const name = normalize(fileName);
  const nameStem = normalize(stem(fileName));
  const fullName =
    haystack.includes(name) ||
    ([...nameStem].length >= 3 && haystack.includes(nameStem));
  const tokens = nameTokens(fileName).filter((token) => haystack.includes(token));
  return { fullName, tokens, score: (fullName ? 100 : 0) + tokens.length * 10 };
}

/** The text asks for a kind of file this one is not (a screenshot, but it is a PDF): it cannot be the one. */
export function kindContradicts(text: string, ext: string) {
  const wantsImage = IMAGE_WORDS.test(text);
  const named = [...text.matchAll(EXTENSION_WORDS)].map((match) =>
    match[1]!.toLowerCase().replace("jpeg", "jpg")
  );
  const extension = ext === "jpeg" ? "jpg" : ext;
  if (named.length > 0)
    return !named.some((word) => word === extension || word.startsWith(extension));
  if (wantsImage) return !IMAGE_EXTENSIONS.has(extension);
  return false;
}

/** The hit of a file the text names outright. */
const EXACT_HIT: LexicalHit = { fullName: true, tokens: [], score: 100 };

export interface Candidate {
  file: HotFile;
  hit: LexicalHit;
  stat: HotFileStat;
  viaSpotlight: boolean;
}

export type LaneFDecision =
  | { kind: "show"; via: "T0-A" | "T0-B" | "T1"; candidate: Candidate }
  | { kind: "abstain"; reason: string };

/** What the decision is bound to; the T1 answer counts only while all of it still holds. */
export interface DecisionGuard {
  authEpoch: number;
  contextEpoch: number;
  windowId: number | null;
  inputTextHash: string;
}

export interface LaneFInput {
  text: string;
  appBundleId: string;
  /** Labels that tie a file to this place (the app id, the conversation), for `edge_match`. */
  placeLabels: string[];
  scopeKey: string;
  /** When the text settled (the decision's clock starts). */
  settledAtMs: number;
  guard: DecisionGuard;
  isGuardCurrent: (guard: DecisionGuard) => boolean;
  isDismissed: (path: string) => boolean;
  /** The text holds a bulk paste of someone's text: nothing may leave this Mac. */
  localOnly: boolean;
  localMatchEnabled: boolean;
  cloudRankEnabled: boolean;
  /**
   * Checked right before the T1 request leaves: the policy (switches, pause, environment, epoch) still allows a
   * cloud call. False abstains without sending.
   */
  mayCallCloud?: () => boolean;
  /** Aborts an in-flight T1 request when the policy changes. */
  signal?: AbortSignal;
}

export class LaneFEngine {
  readonly #clock: MainClock;
  readonly #pool: HotFilePool;
  readonly #statProbe: StatProbe;
  readonly #spotlight: SpotlightProbe;
  readonly #fileDecide: FileDecidePort | undefined;
  readonly #governance: ProactivityGovernance;
  readonly #telemetry: ProactivityTelemetry;
  readonly #homeDirectory: string;
  readonly #realpath: (path: string) => Promise<string | null>;
  /** T1 calls per scope key (bounded: cleared with the auth epoch, and capped). */
  readonly #t1CallsByScope = new Map<string, number>();

  constructor(deps: {
    clock: MainClock;
    pool: HotFilePool;
    statProbe: StatProbe;
    spotlight: SpotlightProbe;
    fileDecide?: FileDecidePort | undefined;
    governance: ProactivityGovernance;
    telemetry: ProactivityTelemetry;
    homeDirectory: string;
    /** The canonical path (links resolved), or null when it cannot be resolved in time. */
    realpath?: (path: string) => Promise<string | null>;
  }) {
    this.#clock = deps.clock;
    this.#pool = deps.pool;
    this.#statProbe = deps.statProbe;
    this.#spotlight = deps.spotlight;
    this.#fileDecide = deps.fileDecide;
    this.#governance = deps.governance;
    this.#telemetry = deps.telemetry;
    this.#homeDirectory = deps.homeDirectory;
    this.#realpath = deps.realpath ?? (async (path) => path);
  }

  /** Forgets per-scope counters (a new auth epoch). */
  reset() {
    this.#t1CallsByScope.clear();
  }

  async decide(input: LaneFInput): Promise<LaneFDecision> {
    // T0 (the local answer) and T1 (the server's ranker) are separate switches; local recall feeds both.
    if (!input.localMatchEnabled && !input.cloudRankEnabled)
      return { kind: "abstain", reason: "local_match_off" };
    const text = input.text;
    const live = this.#pool
      .entries()
      .filter((file) => !kindContradicts(text, file.ext));
    const mention = parseFileMention(text);
    return mention.hasExplicitMention
      ? this.#decideNamed(input, live, mention.targets)
      : this.#decideUnnamed(input, live);
  }

  /**
   * The text names a file (`blue.pdf`, a quoted name): only that exact file may be offered — from the pool, else
   * from Spotlight — and nothing at all when it is not found. No word or stem of another name counts.
   */
  async #decideNamed(
    input: LaneFInput,
    live: HotFile[],
    targets: FileTarget[]
  ): Promise<LaneFDecision> {
    const text = input.text;
    // A mention whose bounds are not proven names no file this may offer.
    if (targets.length === 0)
      return { kind: "abstain", reason: "named_file_not_found" };
    const exact = (fileName: string) => fileMatchesTargets(fileName, text, targets);
    const named = live
      .filter((file) => exact(file.fileName) && !input.isDismissed(file.path))
      .slice(0, MAX_CANDIDATES)
      .map((file) => ({ file, hit: EXACT_HIT }));
    let candidates = await this.#verify(named, false);
    if (!input.isGuardCurrent(input.guard))
      return { kind: "abstain", reason: "context_moved" };
    if (candidates.length === 0) {
      const started = this.#clock.now();
      const found = await this.#spotlightCandidates(
        spotlightQueryOf(targets),
        (fileName) => exact(fileName)
      );
      this.#telemetry.latency("f_spotlight", this.#clock.now() - started);
      if (!input.isGuardCurrent(input.guard))
        return { kind: "abstain", reason: "context_moved" };
      // One dismissal filter over every source, so a dismissed file never comes back through Spotlight.
      candidates = found
        .filter((entry) => !input.isDismissed(entry.file.path))
        .slice(0, MAX_CANDIDATES);
    }
    if (candidates.length === 0)
      return { kind: "abstain", reason: "named_file_not_found" };
    // T0-B: exactly one file carries the name, from a trusted source or found by Spotlight under that exact name.
    const only = candidates.length === 1 ? candidates[0]! : undefined;
    if (
      input.localMatchEnabled &&
      only &&
      (only.file.tier === "T0" || only.viaSpotlight)
    )
      return { kind: "show", via: "T0-B", candidate: only };
    return this.#rankRemotely(input, candidates);
  }

  async #decideUnnamed(input: LaneFInput, live: HotFile[]): Promise<LaneFDecision> {
    const now = this.#clock.now();
    const text = input.text;
    const scored = live
      .filter((file) => !input.isDismissed(file.path))
      .map((file) => ({ file, hit: lexicalHit(text, file.fileName) }))
      .filter(
        ({ file, hit }) =>
          hit.score > 0 ||
          (file.tier === "T0" &&
            file.t0SeenMs !== null &&
            now - file.t0SeenMs <= T0A_WINDOW_MS)
      )
      .toSorted(
        (a, b) => b.hit.score - a.hit.score || b.file.lastSeenMs - a.file.lastSeenMs
      )
      .slice(0, MAX_CANDIDATES);
    const candidates = await this.#verify(scored, false);
    if (!input.isGuardCurrent(input.guard))
      return { kind: "abstain", reason: "context_moved" };

    // T0-A: an action, a file object and exactly one trusted new file that was never offered.
    if (input.localMatchEnabled && hasActionVerb(text) && hasFileNoun(text)) {
      const fresh = live.filter(
        (file) =>
          file.tier === "T0" &&
          !file.recommended &&
          !input.isDismissed(file.path) &&
          file.t0SeenMs !== null &&
          now - file.t0SeenMs <= T0A_WINDOW_MS
      );
      if (fresh.length === 1) {
        const candidate = candidates.find(
          (entry) => entry.file.path === fresh[0]!.path
        );
        if (candidate) return { kind: "show", via: "T0-A", candidate };
      }
    }

    // T0-B without a written name: one trusted file is meant by distinctive parts of its name only it has, and no
    // other file matches at all.
    const strong = candidates.filter((entry) => isStrongHit(entry, candidates));
    const lexical = candidates.filter((entry) => entry.hit.score > 0);
    if (
      input.localMatchEnabled &&
      strong.length === 1 &&
      lexical.length === 1 &&
      strong[0]!.file.tier === "T0"
    )
      return { kind: "show", via: "T0-B", candidate: strong[0]! };

    return this.#rankRemotely(input, candidates);
  }

  async #rankRemotely(
    input: LaneFInput,
    candidates: Candidate[]
  ): Promise<LaneFDecision> {
    if (!input.cloudRankEnabled) return { kind: "abstain", reason: "t1_off" };
    if (input.localOnly) return { kind: "abstain", reason: "bulk_paste_local_only" };
    if (!this.#fileDecide) return { kind: "abstain", reason: "t1_unavailable" };
    if (candidates.length === 0) return { kind: "abstain", reason: "no_candidates" };
    const calls = this.#t1CallsByScope.get(input.scopeKey) ?? 0;
    if (calls >= MAX_T1_CALLS_PER_SCOPE)
      return { kind: "abstain", reason: "t1_scope_limit" };
    const remaining = T1_BUDGET_MS - (this.#clock.now() - input.settledAtMs);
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
      candidates: candidates.map(({ file }, index) => ({
        id: `c${index}`,
        name: [...file.fileName].slice(0, 120).join(""),
        ext: file.ext.slice(0, 16),
        age_sec: Math.max(0, Math.floor((now - file.lastSeenMs) / 1000)),
        intent: fileDecideIntent(file.sources[file.sources.length - 1]),
        edge_match: file.sourceEdges.some((edge) => input.placeLabels.includes(edge)),
      })),
      remaining_budget_ms: Math.floor(remaining),
    };
    const controller = new AbortController();
    const abort = () => controller.abort();
    input.signal?.addEventListener("abort", abort, { once: true });
    const started = this.#clock.now();
    const response = await withDeadline(
      this.#clock,
      remaining,
      this.#fileDecide(request, controller.signal).catch(() => null),
      null,
      () => controller.abort()
    );
    input.signal?.removeEventListener("abort", abort);
    this.#telemetry.latency("f_t1_end_to_end", this.#clock.now() - started);
    if (input.signal?.aborted) return { kind: "abstain", reason: "policy_changed" };
    if (!response) return { kind: "abstain", reason: "t1_no_answer" };
    if (this.#clock.now() - input.settledAtMs > T1_BUDGET_MS)
      return { kind: "abstain", reason: "t1_late" };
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

  async #verify(
    scored: { file: HotFile; hit: LexicalHit }[],
    viaSpotlight: boolean
  ): Promise<Candidate[]> {
    const probed = await Promise.all(
      scored.map(async (entry) => ({
        ...entry,
        stat: await this.#statProbe(entry.file.path),
      }))
    );
    const out: Candidate[] = [];
    for (const entry of probed) {
      if (!entry.stat) continue;
      if (!viaSpotlight) this.#pool.setStat(entry.file.path, entry.stat);
      out.push({ file: entry.file, hit: entry.hit, stat: entry.stat, viaSpotlight });
    }
    return out;
  }

  async #spotlightCandidates(
    query: string | null,
    accept: (fileName: string) => boolean
  ): Promise<Candidate[]> {
    if (!query) return [];
    const now = this.#clock.now();
    // The exclusions apply to where a path really leads: a link into `.ssh` is a file in `.ssh`.
    const canonical = await Promise.all(
      (await this.#spotlight(query)).map((path) => this.#realpath(path))
    );
    const paths = [...new Set(canonical)].filter(
      (path): path is string =>
        path !== null &&
        hotFileRejection(path, {
          homeDirectory: this.#homeDirectory,
          tmpDirectories: [],
        }) === null &&
        !this.#pool.get(path) &&
        accept(basename(path))
    );
    const scored = paths.map((path) => {
      const fileName = basename(path);
      const file: HotFile = {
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
      };
      return { file, hit: EXACT_HIT };
    });
    return this.#verify(scored, true);
  }
}

/** A full name, or a distinctive token (6+ characters, or two tokens) no other candidate shares. */
function isStrongHit(entry: Candidate, all: readonly Candidate[]) {
  if (entry.hit.fullName) return true;
  const distinctive = entry.hit.tokens.filter(
    (token) => !all.some((other) => other !== entry && other.hit.tokens.includes(token))
  );
  return distinctive.some((token) => [...token].length >= 6) || distinctive.length >= 2;
}
