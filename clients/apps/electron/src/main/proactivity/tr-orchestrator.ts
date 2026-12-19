// Gate T/R on workspace eligibility and auth epoch. A proposal is identified by mailKey and draftRev.
import { createHash } from "node:crypto";
import type {
  ProactiveApplyTarget,
  ProactiveDraftPreviewState,
  ProactiveLocalRunState,
} from "@comma/native-bridge";

import type { MainClock } from "../clock";
import {
  AnchorPresence,
  AuthEpochFence,
  parseStrongAnchor,
  SELECTION_PAUSE_MS,
  type AnchorObservation,
  type Breakpoint,
  type LocalWritingIntent,
  type LocalWritingPayload,
  type StrongAnchor,
} from "./anchor-trigger";
import { CHAT_APPS, localDate } from "./lane-f-engine";
import {
  BROWSER_BUNDLE_IDS,
  isAllowedBrowserDocOrigin,
  MAIL_BUNDLE_IDS,
  redactSensitiveTextSafe,
} from "./scope-and-veto";
import { CompanionHistory, type DocSource, type LocalDoc } from "./companion-context";
import { withDeadline } from "./file-probes";
import type { ActiveProposalArbiter } from "./arbiter-and-governance";
import type {
  FileCardRect,
  ProactiveProposalFloatItem,
  ProactiveProposalsShow,
  ProposalActionEvent,
} from "./file-card-host-bridge";
import { EphemeralPreviewManager, type AtomicFs } from "./ephemeral-preview-manager";
import {
  LocalRunDomain,
  type LocalCliStationPort,
  type LocalRunAnswer,
  type LocalRunLaunch,
} from "./local-run";
import type {
  DraftHandle,
  DraftReadyEvent,
  ProactiveApi,
  ProposalWire,
} from "./proactive-api";
import { gatedProvider, type AnchorObserver } from "./proactivity-service";
import { proposalLabels, type ProposalLabels } from "./labels";

export const T_ARRIVAL_MAX_AWAY_MS = 180_000;
const TERMINAL_APPLY_FAILURES = new Set(["source_closed", "source_revoked"]);
export const TRIGGER_COOLDOWN_MS = 5 * 60 * 1000;
export const CLAIM_COOLDOWN_MS = 60_000;
export const SAME_VISIT_FALLBACK_CLAIM_MS = 12_000;
export const LOCAL_WRITING_PAUSE_MS = 2_000;
const SSE_HEALTHY_DURATION_MS = 10_000;
const SSE_RECONNECT_BACKOFF_MS = [2_000, 5_000, 15_000, 30_000] as const;
export const REQUEST_TIMEOUT_MS = 10_000;
export const PROPOSAL_GLANCE_WINDOW_MS = 30_000;
export const PROPOSAL_FAILED_MS = 6_000;
export const PROPOSAL_CREATED_MS = 4_000;
export const PROPOSAL_HOST_GRACE_MS = 10_000;
export const PROPOSAL_MOVE_SETTLE_MS = 200;
export const MAX_PROPOSAL_ROWS = 3;
const MAX_COOLDOWNS = 256;
const MAX_SHOWN_HISTORY = 512;
const EXCLUDED_WRITING = new Set([
  ...CHAT_APPS,
  ...MAIL_BUNDLE_IDS,
  ...BROWSER_BUNDLE_IDS,
  ..."com.microsoft.VSCode com.todesktop.230313mzl4w4u92 com.exafunction.windsurf dev.zed.Zed com.apple.dt.Xcode com.apple.Terminal com.googlecode.iterm2 dev.warp.Warp-Stable net.kovidgoyal.kitty com.mitchellh.ghostty org.alacritty".split(
    " "
  ),
]);
const WRITING_STRONG =
  /\bPRD\b|需求文档|设计稿|技术方案|产品方案|需求方案|架构设计|交互设计|立项|需求如下|\bdesign doc\b|\bfeature request\b|\b(?:product|feature|tech(?:nical)?|design|api)\s+spec\b/i;
const WRITING_WEAK =
  /(?:想做一个|想开发|开发一个|写一个|打算做|方案|规划|\bplan to\b|\bbuild a\b|\bproposal\b|\broadmap\b)/i;
const WRITING_DOMAIN =
  /(?:产品|功能|应用|系统|模块|接口|页面|组件|服务|工具|插件|工作流|原型|架构|需求|\b(?:agent|app|ui|api|cli|sdk|feature|tool|service|workflow|system|prototype|spec|prd)\b)/i;
const WRITING_COMPARISON =
  /(?:对比|比较|优缺点|选型|利弊|异同|方案\s*[A-Za-z0-9一二两]\s*(?:vs\.?|和|与|对比)\s*方案|\b(?:compare|comparison|pros\s+and\s+cons|trade-?offs?|versus)\b|\bvs\.?\b)/i;
const WRITING_SUMMARY =
  /(?:总结|摘要|纪要|复盘|要点|行动项|核心结论|会议记录|\b(?:action\s+items?|tl;?dr|summar(?:y|ize|ise)|takeaways?|meeting\s+notes?|recap)\b)/i;
const WRITING_REPLY =
  /(?:帮我回复|回邮件|怎么回|拟一封|草拟回复|回复一下|起草邮件|代写回复|\b(?:reply\s+to|draft\s+(?:an?\s+)?(?:email|reply|response)|respond\s+to|write\s+back)\b)/i;
const WRITING_PROTOTYPE =
  /(?:原型|交互稿|页面草图|低保真|高保真|界面草图|\b(?:wireframes?|prototypes?|mockups?|interactive\s+demo)\b)/i;
const WRITING_REFUSAL =
  /(?:别自动起草|不要自动起草|别帮我写|不用帮我写|不要发|别发|先别发|别管这个|don['\u2019]t draft|do not draft|don['\u2019]t send|do not send|keep private)/i;
const SELECTION_CODE_HINT =
  /(?:^\s*(?:import|export|const|let|var|function|class|def|fn|pub|struct|enum|return|if\s*\(|for\s*\(|while\s*\()|\{\s*\n|\}\s*;|=>\s*\{)/m;
const SELECTION_REPLY_HINT =
  /(?:[?？]|\b(?:hi|hello|dear|re:|subject:)\b|你好|您好|请问|麻烦|回复)/i;
const SELECTION_TABLE_OR_VS = /(?:\|[^|\n]+\||\bvs\.?\b|对比)/i;
const SELECTION_PROSE_STRUCTURE = /[，。！？；,.!?;:：\-\n•·]/;

const cleanUtf8 = (raw: string, max: number) => {
  const s = raw
    .replace(/[\r\n\t]+/g, " ")
    .replace(/\p{Cc}/gu, "")
    .trim();
  return Buffer.from(s, "utf8")
    .subarray(0, max)
    .toString("utf8")
    .replace(/\uFFFD+$/u, "")
    .trim();
};

/**
 * Deterministic <50ms multi-intent classifier for local writing and text selections.
 * Returns null on refusal, short text (<12 UTF-8 bytes), or non-substantive input.
 */
export function classifyLocalWritingIntent(
  rawText: string,
  options?: { selectionMode?: boolean }
): LocalWritingIntent | null {
  const text = cleanUtf8(rawText, 2_000);
  if (WRITING_REFUSAL.test(text)) return null;
  const bytes = Buffer.byteLength(text, "utf8");
  if (bytes < 12) return null;
  if (WRITING_COMPARISON.test(text)) return "comparison";
  if (WRITING_SUMMARY.test(text)) return "summary";
  if (WRITING_REPLY.test(text)) return "reply_draft";
  if (WRITING_PROTOTYPE.test(text)) return "prototype";
  if (
    WRITING_STRONG.test(text) ||
    (WRITING_WEAK.test(text) && WRITING_DOMAIN.test(text))
  )
    return "prd";
  if (options?.selectionMode && bytes >= 40) {
    if (SELECTION_CODE_HINT.test(rawText)) return null;
    const words = text.split(/\s+/).filter(Boolean).length;
    const cjkChars = (text.match(/[\u4E00-\u9FFF]/g) ?? []).length;
    const hasStructure =
      SELECTION_PROSE_STRUCTURE.test(text) || words >= 6 || cjkChars >= 15;
    if (!hasStructure) return null;
    if (SELECTION_TABLE_OR_VS.test(text)) return "comparison";
    if (SELECTION_REPLY_HINT.test(text)) return "reply_draft";
    return "summary";
  }
  return null;
}
const sha256 = (v: string) => createHash("sha256").update(v).digest("hex");

type PreviewCommands = Pick<
  EphemeralPreviewManager,
  | "previewDraft"
  | "saveDraftLocal"
  | "discardDraft"
  | "undoDiscardDraft"
  | "openExternalSource"
>;
type LocalCommands = Pick<
  LocalRunDomain,
  | "refreshLocalRun"
  | "setLocalCliPreference"
  | "pickTargetDirectory"
  | "saveLocalCliChoice"
  | "clearLocalCliChoice"
  | "runOnThisMac"
>;

export interface ProactiveProposalsProvider extends PreviewCommands, LocalCommands {
  applyProposal(input: ApplyInput & { target: ProactiveApplyTarget }): Promise<{
    ok: boolean;
    taskId?: string;
    conversationId?: string;
    recovered?: boolean;
    errorCode?: string;
  }>;
  dismissProposal(
    input: Parameters<ProactiveApi["dismiss"]>[0]
  ): Promise<{ ok: boolean }>;
  listDrafts(input: { workspaceId: string }): Promise<{
    ok: boolean;
    drafts: DraftHandle[];
    errorCode?: string;
  }>;
  localRun(input: void): Promise<ProactiveLocalRunState>;
  activePreview(input: void): Promise<ProactiveDraftPreviewState>;
}

export type ProposalOverlay = Omit<ProactiveProposalsShow, "type" | "appearance">;

export interface ProposalOverlaySink {
  setProposalOverlay(
    overlay: ProposalOverlay | null,
    options?: { immediate?: boolean }
  ): void;
}

export {
  LOCAL_CLI_CONFIRMATION_MS,
  newActionGeneration,
  type LocalCliStationPort,
  type LocalCliStationPreference,
} from "./local-run";

type ApplyTarget =
  | ProactiveApplyTarget
  | (Omit<LocalRunLaunch, "draft"> & { kind: "station" });

export interface ProactiveProposalsPlatform {
  fallbackRect: () => FileCardRect;
  chooseSavePath: (suggestedFileName: string) => Promise<string | null>;
  openExternal: (url: string) => Promise<void>;
  chooseDirectory?: () => Promise<string | null>;
  createPreviewWindow?: (onClosed: () => void) => { open(): void; close(): void };
  openTask?: (task: MadeTask) => void;
}

const skipped = async () => ({ ok: false });
function declined(errorCode: string): ProactiveProposalsProvider {
  const refused = async () => ({ ok: false as const, errorCode });
  return {
    previewDraft: refused,
    saveDraftLocal: refused,
    discardDraft: skipped,
    undoDiscardDraft: refused,
    applyProposal: refused,
    dismissProposal: skipped,
    openExternalSource: skipped,
    listDrafts: async () => ({ ok: false, drafts: [], errorCode }),
    refreshLocalRun: refused,
    setLocalCliPreference: refused,
    pickTargetDirectory: refused,
    saveLocalCliChoice: refused,
    clearLocalCliChoice: refused,
    runOnThisMac: refused,
    localRun: async () => ({ scope: null }),
    activePreview: async () => ({ status: "none" }),
  };
}
export const unavailableProactiveProposalsProvider = declined("unavailable");

export function gatedProactiveProposalsProvider(live: {
  readonly provider: ProactiveProposalsProvider;
  readonly featureEnabled: boolean;
}): ProactiveProposalsProvider {
  return gatedProvider(unavailableProactiveProposalsProvider, () =>
    live.featureEnabled ? live.provider : undefined
  );
}

export type DropReason =
  | "ineligible"
  | "no_device"
  | "cooldown"
  | "stale_epoch"
  | "expired"
  | "t_arrival_stale"
  | "suppressed"
  | "duplicate"
  | "privacy"
  | "already_shown"
  | "r_not_at_anchor"
  | "skipped";

export interface ProactiveProposalsDeps extends Omit<
  ProactiveProposalsPlatform,
  "createPreviewWindow"
> {
  companionContextEnabled?: boolean;
  clock: MainClock;
  api: ProactiveApi;
  overlay: ProposalOverlaySink;
  arbiter: Pick<
    ActiveProposalArbiter,
    "requestProposalFloat" | "setProposalFloatVisible" | "onProposalFloatPreempted"
  >;
  deviceId: (workspaceId: string) => string | undefined;
  userId: () => string | undefined;
  publishPreview: (state: ProactiveDraftPreviewState) => void;
  localRunNames?: () =>
    | { userDisplay: string; workspaceName: string; deviceName: string }
    | undefined;
  publishLocalRun?: (state: ProactiveLocalRunState) => void;
  openPreviewWindow?: () => void;
  closePreviewWindow?: () => void;
  station: LocalCliStationPort;
  newActionGeneration?: () => string;
  labels?: () => ProposalLabels;
  onDrop?: (reason: DropReason) => void;
  requestTimeoutMs?: number;
  glanceMs?: number;
  fs?: AtomicFs;
  tempSuffix?: () => string;
}

type ApplyInput = Omit<Parameters<ProactiveApi["applyTask"]>[0], "target"> & {
  target: ApplyTarget;
};

type ApplyAnswer =
  | { ok: true; taskId: string; conversationId: string; recovered: boolean }
  | { ok: false; errorCode: string; refused: boolean };

export interface MadeTask {
  workspaceId: string;
  groupId?: string | undefined;
  conversationId: string;
}

interface ShownProposal {
  item: ProactiveProposalFloatItem;
  anchorKey: string | undefined;
  requireAtAnchor: boolean;
  arrivedAtMs: number;
  cancelExpiry: () => void;
  made?: MadeTask;
}

const ABORTED = declined("aborted");
const OUTCOME_UNKNOWN = { ok: false, errorCode: "outcome_unknown" } as const;
const isOutcomeUnknown = (answer: unknown) =>
  typeof answer === "object" &&
  answer !== null &&
  (answer as { errorCode?: unknown }).errorCode === OUTCOME_UNKNOWN.errorCode;

export class ProactiveProposalsService
  implements ProactiveProposalsProvider, AnchorObserver
{
  readonly #deps: ProactiveProposalsDeps;
  readonly #clock: MainClock;
  readonly #fence = new AuthEpochFence();
  readonly #presence = new AnchorPresence();
  readonly #history = new CompanionHistory();
  #docs: DocSource | undefined;

  setDocSource(source: DocSource | undefined) {
    this.#docs = source;
  }
  readonly #preview: EphemeralPreviewManager;
  #identity: { sessionId: string | undefined; workspaceId: string | undefined } = {
    sessionId: undefined,
    workspaceId: undefined,
  };
  #identityGeneration = 0;
  #eligibility = {
    identityGeneration: -1,
    soleMemberPersonal: false,
    automaticMessages: false,
  };
  #sensorRunning = false;
  #featureEnabled = false;
  #serverIneligible = false;
  readonly #shown = new Map<string, ShownProposal>();
  readonly #triggered = new Map<string, number>();
  readonly #claimed = new Map<string, number>();
  readonly #inFlight = new Set<string>();
  #cancelIdle: (() => void) | undefined;
  #visitEpoch = 0;
  #followUp:
    | {
        anchor: StrongAnchor;
        anchorKey: string;
        rootKey: string | null;
        abort: AbortController;
        cancel?: (() => void) | undefined;
        armFallback: () => void;
        claimNow: () => void;
      }
    | undefined;
  readonly #rootKeyToAnchor = new Map<string, StrongAnchor>();
  readonly #sseClaimInFlight = new Set<string>();
  readonly #sseClaimedDrafts = new Set<string>();
  #sseConnected = false;
  #sseRefused = false;
  #sseConnectedAtMs: number | null = null;
  #sseHadEvent = false;
  #sseLastStopAtMs = Number.NEGATIVE_INFINITY;
  #sseAbort: AbortController | undefined;
  #sseReconnectCancel: (() => void) | undefined;
  #sseBackoffAttempt = 0;
  #selectionBounds: FileCardRect | null = null;
  #localWritingAnchorKey: string | null = null;
  #localWritingWindowId: number | null = null;
  #localWritingPending: { key: string; cancel: () => void } | undefined;
  readonly #localWritingTriggeredHash = new Map<string, string>();
  readonly #localWritingWindowCooldown = new Map<number, number>();
  #localWritingDaily = { day: "", count: 0 };
  #privacy = false;
  #breakpointAbort = new AbortController();
  #lastFlushAtMs = Number.NEGATIVE_INFINITY;
  readonly #shownHistory = new Set<string>();
  readonly #localRun: LocalRunDomain;

  // Fence every reply. Only an ambiguous launch outcome may cross an epoch change.
  readonly provider: ProactiveProposalsProvider = Object.fromEntries(
    (Object.keys(ABORTED) as (keyof ProactiveProposalsProvider)[]).map((name) => [
      name,
      async (input: never) => {
        const epoch = this.#fence.epoch;
        const answer = await (this[name] as (input: never) => Promise<unknown>).call(
          this,
          input
        );
        if (this.#fence.isCurrent(epoch)) return answer;
        return name === "runOnThisMac" && isOutcomeUnknown(answer)
          ? OUTCOME_UNKNOWN
          : (ABORTED[name] as (arg: never) => Promise<unknown>)(input);
      },
    ])
  ) as unknown as ProactiveProposalsProvider;

  constructor(deps: ProactiveProposalsDeps) {
    this.#deps = deps;
    this.#clock = deps.clock;
    this.#localRun = new LocalRunDomain({
      clock: deps.clock,
      station: deps.station,
      scope: () => this.#localRunScope(),
      previewDraft: () => {
        const state = this.#preview.state();
        const preview = state.status === "open" ? state.preview : undefined;
        return state.workspaceId && preview
          ? {
              workspaceId: state.workspaceId,
              draftId: preview.draftId,
              draftRev: preview.draftRev,
              mailKey: preview.mailKey,
              intentEpoch: preview.intentEpoch,
            }
          : undefined;
      },
      launch: (launch) => this.#launchHere(launch),
      publish: (state) => deps.publishLocalRun?.(state),
      ...(deps.chooseDirectory ? { chooseDirectory: deps.chooseDirectory } : {}),
      ...(deps.newActionGeneration
        ? { newActionGeneration: deps.newActionGeneration }
        : {}),
    });
    this.#preview = new EphemeralPreviewManager({
      clock: deps.clock,
      api: deps.api,
      fence: this.#fence,
      isCurrentWorkspace: (workspaceId) => this.#isCurrentWorkspace(workspaceId),
      publish: (state) => deps.publishPreview(state),
      // A discard's undo lives in the rows alone.
      undoChanged: () => this.#publishSlot(),
      chooseSavePath: deps.chooseSavePath,
      openExternal: deps.openExternal,
      // The preview window opens and closes with the manager's preview alone.
      ...(deps.openPreviewWindow ? { openWindow: deps.openPreviewWindow } : {}),
      ...(deps.closePreviewWindow ? { closeWindow: deps.closePreviewWindow } : {}),
      ...(deps.fs ? { fs: deps.fs } : {}),
      ...(deps.tempSuffix ? { tempSuffix: deps.tempSuffix } : {}),
    });
    // An F card or an explicit surface came: the rows, an undo too, leave now, with no exit animation.
    deps.arbiter.onProposalFloatPreempted(() => {
      this.#dropRows();
      this.#hideOverlay({ immediate: true });
    });
  }

  get workspaceId() {
    return this.#identity.workspaceId;
  }

  get authEpoch() {
    return this.#fence.epoch;
  }

  get shownProposals(): ProactiveProposalFloatItem[] {
    return this.#ordered().map((shown) => shown.item);
  }

  get preview() {
    return this.#preview;
  }

  get acceptsAnchors() {
    return this.#enabled();
  }

  #enabled() {
    return (
      this.#featureEnabled &&
      !!this.#identity.sessionId &&
      !!this.#identity.workspaceId &&
      this.#sensorRunning &&
      this.#eligibility.identityGeneration === this.#identityGeneration &&
      this.#eligibility.soleMemberPersonal &&
      this.#eligibility.automaticMessages &&
      !this.#serverIneligible
    );
  }

  #isCurrentWorkspace(workspaceId: string) {
    return !!this.#identity.sessionId && this.#identity.workspaceId === workspaceId;
  }

  #revoke() {
    this.#fence.bump();
    this.#serverIneligible = false;
    this.#sseRefused = false;
    this.#stopSse(true);
    this.#selectionBounds = null;
    this.#endVisit();
    this.#presence.reset();
    this.#history.clear();
    this.#triggered.clear();
    this.#claimed.clear();
    this.#rootKeyToAnchor.clear();
    this.#sseClaimInFlight.clear();
    this.#sseClaimedDrafts.clear();
    this.#shownHistory.clear();
    this.#inFlight.clear();
    this.#cancelLocalWriting(true);
    this.#localWritingTriggeredHash.clear();
    this.#localWritingWindowCooldown.clear();
    this.#localWritingDaily = { day: "", count: 0 };
    // The preview, and its window, end with the epoch.
    this.#preview.reset();
    this.#clearProposals();
  }

  setAuthorization(identity: {
    sessionId: string | undefined;
    workspaceId: string | undefined;
  }) {
    const changed =
      identity.sessionId !== this.#identity.sessionId ||
      identity.workspaceId !== this.#identity.workspaceId;
    this.#identity = { ...identity };
    if (!changed) return;
    this.#identityGeneration++;
    this.#revoke();
    this.#localRun.scopeChanged();
    this.#syncSse();
  }

  #localRunScope() {
    const userId = this.#deps.userId();
    const workspaceId = this.#identity.workspaceId;
    const names = this.#deps.localRunNames?.();
    if (
      !this.#featureEnabled ||
      !this.#identity.sessionId ||
      !userId ||
      !workspaceId ||
      !names
    )
      return undefined;
    const deviceId = this.#deps.deviceId(workspaceId);
    if (!deviceId) return undefined;
    return { userId, workspaceId, deviceId, ...names };
  }

  localRunScopeChanged() {
    this.#localRun.scopeChanged();
  }

  setEligibility(next: { soleMemberPersonal: boolean; automaticMessages: boolean }) {
    const before = this.#enabled();
    this.#eligibility = { identityGeneration: this.#identityGeneration, ...next };
    this.#sseRefused = false;
    if (before && !this.#enabled()) this.#revoke();
    else this.#syncSse();
  }

  sensorRunning(running: boolean) {
    const before = this.#enabled();
    this.#sensorRunning = running;
    if (!before && this.#enabled()) this.#sseRefused = false;
    if (before && !this.#enabled()) this.#revoke();
    else this.#syncSse();
  }

  setFeatureEnabled(enabled: boolean) {
    if (enabled === this.#featureEnabled) return;
    this.#featureEnabled = enabled;
    if (!enabled) this.#revoke();
    else {
      this.#sseRefused = false;
      this.#syncSse();
    }
    this.#localRun.scopeChanged();
  }

  get featureEnabled() {
    return this.#featureEnabled;
  }

  focus(observation: AnchorObservation) {
    // A focus without a privacy veto ends the one in force (ProactivityService sends a vetoed focus as `privacyVeto`).
    this.#privacy = false;
    this.#selectionBounds = observation.selectionBounds ?? null;
    const now = this.#clock.now();
    this.#flushSoon(now);
    if (!this.#enabled()) return;
    this.#syncSse();
    const prevWindowId = this.#presence.currentWindowId;
    const breakpoint = this.#presence.observe(observation, now);
    this.#observeLocalWriting(observation);
    if (
      breakpoint ||
      prevWindowId !== this.#presence.currentWindowId ||
      (this.#followUp && !this.#inFront(this.#followUp.anchorKey))
    ) {
      this.#visitEpoch++;
      this.#cancelFollowUp();
    }
    // An R row (or an R that fell back to T) whose anchor is no longer in front leaves quietly, whatever its state: no
    // dismiss is sent, and an Apply on its way goes on to make its Task (its result shows nowhere else).
    for (const shown of this.#shown.values())
      if (
        (shown.item.lane === "R" || shown.requireAtAnchor) &&
        shown.anchorKey &&
        !this.#inFront(shown.anchorKey)
      )
        this.#remove(shown.item.mailKey);
    // What is still up (T rows, an undo) follows the focused window, to another display too: once the focus settles.
    this.#follow();
    this.#armIdle(now);
    if (breakpoint) void this.#onBreakpoint(breakpoint);
  }

  windowMoved(windowId: number, frame: NonNullable<AnchorObservation["frame"]>) {
    this.#presence.moved(windowId, frame);
    if (this.#placement?.targetWindowNumber === windowId)
      this.#placement = { ...this.#placement, anchorRect: frame };
  }

  #focused() {
    return {
      anchorRect: this.#presence.currentFrame ?? this.#deps.fallbackRect(),
      targetWindowNumber: this.#presence.currentWindowId ?? 0,
    };
  }

  #follow() {
    if (this.#shown.size === 0 && !this.#preview.undoBanner) return;
    const placed = this.#placement;
    const next = this.#focused();
    this.#cancelMove?.();
    if (!placed || placed.targetWindowNumber === next.targetWindowNumber) {
      this.#cancelMove = undefined;
      if (!placed) this.#publishSlot();
      else this.#placement = next;
      return;
    }
    this.#cancelMove = this.#clock.setTimer(PROPOSAL_MOVE_SETTLE_MS, () => {
      this.#cancelMove = undefined;
      if (this.#placement === undefined) return;
      this.#placement = this.#focused();
      this.#publishSlot();
    });
  }

  clipboard() {
    if (this.#enabled() && !this.#privacy) this.#presence.noteClipboardChange();
  }

  privacyVeto() {
    this.#privacy = true;
    this.#selectionBounds = null;
    this.#stopSse(false);
    this.#rootKeyToAnchor.clear();
    this.#sseClaimInFlight.clear();
    this.#sseClaimedDrafts.clear();
    this.#history.clear();
    this.#breakpointAbort.abort(new DOMException("A privacy veto came.", "AbortError"));
    this.#breakpointAbort = new AbortController();
    this.#cancelLocalWriting(true);
    this.#endVisit();
    this.#presence.interrupt(this.#clock.now());
    this.#clearProposals();
  }

  #inFront(anchorKey: string): boolean {
    return (
      this.#presence.inFront(anchorKey) || this.#localWritingAnchorKey === anchorKey
    );
  }

  #cancelLocalWriting(clearAnchor = false) {
    this.#localWritingPending?.cancel();
    this.#localWritingPending = undefined;
    if (clearAnchor) {
      this.#localWritingAnchorKey = null;
      this.#localWritingWindowId = null;
    }
  }

  #observeLocalWriting(obs: AnchorObservation) {
    const parsedUrl = obs.url ? parseStrongAnchor(obs.url) : null;
    const docAnchor =
      parsedUrl?.ok &&
      (parsedUrl.anchor.type === "notion" || parsedUrl.anchor.type === "drive")
        ? parsedUrl.anchor
        : null;
    if (parsedUrl?.ok && !docAnchor) return this.#cancelLocalWriting(true);
    const lw = obs.localWriting;
    if (!lw) {
      const sameWin =
        obs.windowId !== null && obs.windowId === this.#localWritingWindowId;
      return this.#cancelLocalWriting(!sameWin);
    }
    const id = lw.bundleId;
    const isAllowedBrowserDoc =
      BROWSER_BUNDLE_IDS.includes(id) &&
      (isAllowedBrowserDocOrigin(obs.pageOrigin, obs.url) || docAnchor !== null);
    if (
      (!isAllowedBrowserDoc && EXCLUDED_WRITING.has(id)) ||
      id.startsWith("com.jetbrains.")
    )
      return this.#cancelLocalWriting(true);
    const app_name = cleanUtf8(lw.appName, 80);
    const title = lw.title ? cleanUtf8(lw.title, 160) : "";
    const targetAnchor: StrongAnchor = docAnchor ?? {
      type: "desktop_note",
      key: `desktop_note:${sha256(`${id}\0${title || String(obs.windowId ?? "")}`).slice(0, 32)}`,
      documentEdge: false,
    };
    const anchorKey = targetAnchor.key;
    if (this.#localWritingAnchorKey !== anchorKey) this.#cancelLocalWriting(false);
    this.#localWritingAnchorKey = anchorKey;
    this.#localWritingWindowId = obs.windowId;
    const redacted = redactSensitiveTextSafe(lw.text);
    if (!redacted.ok) return this.#cancelLocalWriting(false);
    const text = cleanUtf8(redacted.text, 2_000);
    const selectionMode = lw.selectionMode === true;
    const intent = classifyLocalWritingIntent(text, { selectionMode });
    if (!app_name || !intent) return this.#cancelLocalWriting(false);
    const hash = sha256(
      `${app_name}\0${title}\0${selectionMode ? "1" : "0"}\0${intent}\0${text}`
    );
    if (this.#localWritingTriggeredHash.get(anchorKey) === hash)
      return this.#cancelLocalWriting(false);
    const key = `${obs.windowId ?? ""}:${lw.elementHash ?? ""}:${anchorKey}:${hash}`;
    if (this.#localWritingPending?.key === key) return;
    this.#cancelLocalWriting(false);
    const epoch = this.#fence.epoch;
    const delayMs = selectionMode ? SELECTION_PAUSE_MS : LOCAL_WRITING_PAUSE_MS;
    const breakpointKind = selectionMode ? "selection_pause" : "idle_pause";
    const cancel = this.#clock.setTimer(delayMs, () => {
      this.#localWritingPending = undefined;
      if (!this.#fence.isCurrent(epoch) || !this.#enabled() || this.#privacy) return;
      if (this.#localWritingAnchorKey !== anchorKey) return;
      const ws = this.#identity.workspaceId;
      if (!ws || !this.#deps.deviceId(ws)) return;
      const now = this.#clock.now();
      const last = this.#triggered.get(anchorKey);
      if (last !== undefined && now - last < TRIGGER_COOLDOWN_MS) return;
      const day = localDate(now);
      if (this.#localWritingDaily.day !== day)
        this.#localWritingDaily = { day, count: 0 };
      if (this.#localWritingDaily.count >= 6) return;
      if (
        obs.windowId !== null &&
        !this.#takeCooldown(
          this.#localWritingWindowCooldown,
          obs.windowId,
          TRIGGER_COOLDOWN_MS,
          now
        )
      )
        return;
      this.#localWritingDaily.count++;
      this.#localWritingTriggeredHash.delete(anchorKey);
      this.#localWritingTriggeredHash.set(anchorKey, hash);
      if (this.#localWritingTriggeredHash.size > MAX_COOLDOWNS)
        this.#localWritingTriggeredHash.delete(
          this.#localWritingTriggeredHash.keys().next().value!
        );
      void this.#onBreakpoint(
        {
          anchor: targetAnchor,
          kind: breakpointKind,
          frame: obs.frame,
        },
        {
          app_name,
          ...(title ? { title } : {}),
          text,
          ...(selectionMode ? { selection_mode: true } : {}),
          intent_hint: intent,
        }
      );
    });
    this.#localWritingPending = { key, cancel };
  }

  #flushSoon(now: number) {
    if (!this.#identity.sessionId || now - this.#lastFlushAtMs < 5_000) return;
    this.#lastFlushAtMs = now;
    void this.#preview.flushPendingDiscards();
  }

  // A new visit to the same anchor must not inherit a pending claim.
  #endVisit() {
    this.#cancelIdle?.();
    this.#cancelIdle = undefined;
    this.#visitEpoch++;
    this.#cancelFollowUp();
  }

  #armIdle(now: number) {
    this.#cancelIdle?.();
    this.#cancelIdle = undefined;
    const due = this.#presence.idleDueIn(now);
    if (due === null) return;
    const epoch = this.#fence.epoch;
    this.#cancelIdle = this.#clock.setTimer(due, () => {
      this.#cancelIdle = undefined;
      if (!this.#fence.isCurrent(epoch) || !this.#enabled()) return;
      const breakpoint = this.#presence.idle(this.#clock.now());
      if (breakpoint) void this.#onBreakpoint(breakpoint);
    });
  }

  #signal(extra?: AbortSignal) {
    return this.#fence.requestSignal(
      this.#clock,
      this.#deps.requestTimeoutMs ?? REQUEST_TIMEOUT_MS,
      extra
    );
  }

  #takeCooldown<K>(map: Map<K, number>, key: K, ms: number, now: number) {
    const last = map.get(key);
    if (last !== undefined && now - last < ms) return false;
    map.delete(key);
    map.set(key, now);
    while (map.size > MAX_COOLDOWNS) map.delete(map.keys().next().value!);
    return true;
  }

  async #onBreakpoint(breakpoint: Breakpoint, localWriting?: LocalWritingPayload) {
    const drop = this.#deps.onDrop ?? (() => undefined);
    if (!this.#enabled()) return drop("ineligible");
    if (this.#privacy) return drop("privacy");
    const breakpointAbort = this.#breakpointAbort;
    const workspaceId = this.#identity.workspaceId!;
    const deviceId = this.#deps.deviceId(workspaceId);
    if (!deviceId) return drop("no_device");
    const { anchor } = breakpoint;
    const context = this.#deps.companionContextEnabled ?? true;
    if (context && anchor.type !== "desktop_note")
      this.#history.visit(anchor, this.#clock.now());
    const epoch = this.#fence.epoch;
    const visitEpoch = this.#visitEpoch;
    const now = this.#clock.now();
    const base = {
      workspace_id: workspaceId,
      anchor_type: anchor.type,
      anchor_key: anchor.key,
      device_id: deviceId,
      auth_epoch: epoch,
      client_ts: now,
    };
    // Claim only on an idle pause at a root or ticket, never on departure or at a shared document.
    if (
      !localWriting &&
      !anchor.documentEdge &&
      breakpoint.kind === "idle_pause" &&
      this.#takeCooldown(this.#claimed, anchor.key, CLAIM_COOLDOWN_MS, now)
    ) {
      const claimed = await this.#deps.api.claim(
        base,
        this.#signal(breakpointAbort.signal)
      );
      if (!this.#fence.isCurrent(epoch)) return drop("stale_epoch");
      if (breakpointAbort.signal.aborted || this.#privacy) return drop("privacy");
      if (claimed.ok && claimed.value.ok && claimed.value.proposal) {
        this.#receive(claimed.value.proposal, anchor, epoch);
        return;
      }
    }
    if (
      !this.#takeCooldown(
        this.#triggered,
        anchor.key,
        TRIGGER_COOLDOWN_MS,
        this.#clock.now()
      )
    )
      return drop("cooldown");
    let docs: LocalDoc[] = [];
    if (context && this.#docs) {
      const stop = new AbortController();
      const signal = AbortSignal.any([
        this.#fence.signal,
        breakpointAbort.signal,
        stop.signal,
      ]);
      docs = await withDeadline(this.#clock, 200, this.#docs(signal), [], () =>
        stop.abort()
      );
      if (!this.#fence.isCurrent(epoch) || !this.#enabled()) return drop("stale_epoch");
      if (breakpointAbort.signal.aborted || this.#privacy) return drop("privacy");
    }
    const companions = context
      ? this.#history.recent(anchor.key, this.#clock.now())
      : [];
    const answer = await this.#deps.api.anchorTrigger(
      {
        ...base,
        breakpoint_kind: breakpoint.kind,
        client_ts: this.#clock.now(),
        ...(companions.length ? { companion_anchors: companions } : {}),
        ...(docs.length ? { local_docs: docs } : {}),
        ...(localWriting ? { local_writing: localWriting } : {}),
      },
      this.#signal(breakpointAbort.signal)
    );
    if (!this.#fence.isCurrent(epoch)) return drop("stale_epoch");
    if (breakpointAbort.signal.aborted || this.#privacy) return drop("privacy");
    if (!answer.ok) return drop("skipped");
    // Only the workspace's own ineligibility silences it: a source not connected, a document edge, a stale subject or
    // an abstention concerns that one anchor, and every other source goes on.
    if (answer.value.skippedReason === "not_eligible") {
      // Another member joined, or the owner turned automatic messages off elsewhere: silent until the epoch moves.
      this.#serverIneligible = true;
      return drop("ineligible");
    }
    if (answer.value.rootKey) {
      this.#rememberRootKey(answer.value.rootKey, anchor);
    }
    if (
      (breakpoint.kind === "idle_pause" || breakpoint.kind === "selection_pause") &&
      answer.value.ok &&
      answer.value.skippedReason === null &&
      !answer.value.proposal &&
      answer.value.lane === "R" &&
      (!anchor.documentEdge || !!localWriting) &&
      this.#visitEpoch === visitEpoch &&
      this.#inFront(anchor.key)
    ) {
      this.#scheduleSameVisitClaim(
        anchor,
        answer.value.rootKey ?? null,
        workspaceId,
        deviceId,
        epoch,
        visitEpoch,
        breakpointAbort
      );
      return;
    }
    if (!answer.value.ok || !answer.value.proposal) return drop("skipped");
    this.#receive(answer.value.proposal, anchor, epoch);
  }

  #cancelFollowUp() {
    const seq = this.#followUp;
    if (!seq) return;
    this.#followUp = undefined;
    seq.cancel?.();
    seq.abort.abort();
  }

  #hasShownAnchor(anchorKey: string) {
    for (const shown of this.#shown.values())
      if (shown.anchorKey === anchorKey) return true;
    return false;
  }

  #rememberRootKey(rootKey: string, anchor: StrongAnchor) {
    this.#rootKeyToAnchor.delete(rootKey);
    this.#rootKeyToAnchor.set(rootKey, anchor);
    while (this.#rootKeyToAnchor.size > 64) {
      this.#rootKeyToAnchor.delete(this.#rootKeyToAnchor.keys().next().value!);
    }
  }

  // Stop on a visit change, even if the next visit has the same anchor key.
  #scheduleSameVisitClaim(
    anchor: StrongAnchor,
    rootKey: string | null,
    workspaceId: string,
    deviceId: string,
    epoch: number,
    visitEpoch: number,
    breakpointAbort: AbortController
  ) {
    this.#cancelFollowUp();
    const abort = new AbortController();
    const stillValid = () =>
      this.#followUp?.abort === abort &&
      this.#visitEpoch === visitEpoch &&
      this.#fence.isCurrent(epoch) &&
      this.#enabled() &&
      !this.#privacy &&
      !breakpointAbort.signal.aborted &&
      !abort.signal.aborted &&
      this.#inFront(anchor.key) &&
      !this.#hasShownAnchor(anchor.key);
    const stop = () => {
      if (this.#followUp?.abort === abort) this.#cancelFollowUp();
    };
    let inFlight = false;
    let done = false;
    const runClaim = async () => {
      if (inFlight || done) return;
      if (!stillValid()) return stop();
      if (this.#deps.arbiter.requestProposalFloat() === "suppressed") return stop();
      inFlight = true;
      try {
        const claimed = await this.#deps.api.claim(
          {
            workspace_id: workspaceId,
            anchor_type: anchor.type,
            anchor_key: anchor.key,
            device_id: deviceId,
            auth_epoch: epoch,
            client_ts: this.#clock.now(),
          },
          this.#signal(AbortSignal.any([breakpointAbort.signal, abort.signal]))
        );
        if (!stillValid()) return stop();
        if (!claimed.ok) return stop();
        if (claimed.value.ok && claimed.value.proposal) {
          stop();
          this.#receive(claimed.value.proposal, anchor, epoch);
          return;
        }
        if (claimed.value.skippedReason === "not_eligible")
          this.#serverIneligible = true;
        stop();
      } finally {
        inFlight = false;
        done = true;
      }
    };
    const seq = {
      anchor,
      anchorKey: anchor.key,
      rootKey,
      abort,
      cancel: undefined as (() => void) | undefined,
      armFallback: () => {
        if (inFlight || done || !stillValid() || seq.cancel) return;
        seq.cancel = this.#clock.setTimer(SAME_VISIT_FALLBACK_CLAIM_MS, () => {
          seq.cancel = undefined;
          void runClaim();
        });
      },
      claimNow: () => {
        seq.cancel?.();
        seq.cancel = undefined;
        void runClaim();
      },
    };
    this.#followUp = seq;
    // When SSE is healthy, rely on push `draft_ready` with zero polling timers.
    // Only arm a single bounded fallback claim when SSE is disconnected.
    if (!this.#sseConnected) seq.armFallback();
  }

  #stopSse(resetBackoff: boolean) {
    this.#sseReconnectCancel?.();
    this.#sseReconnectCancel = undefined;
    const hadActive = this.#sseAbort !== undefined;
    const now = this.#clock.now();
    if (this.#sseAbort) {
      this.#sseAbort.abort();
      this.#sseAbort = undefined;
    }
    if (resetBackoff) {
      this.#sseBackoffAttempt = 0;
      this.#sseLastStopAtMs = Number.NEGATIVE_INFINITY;
    } else if (hadActive) {
      const healthy =
        this.#sseConnected &&
        (this.#sseHadEvent ||
          (this.#sseConnectedAtMs !== null &&
            now - this.#sseConnectedAtMs >= SSE_HEALTHY_DURATION_MS));
      if (!healthy) {
        this.#sseBackoffAttempt = Math.min(
          this.#sseBackoffAttempt + 1,
          SSE_RECONNECT_BACKOFF_MS.length
        );
        this.#sseLastStopAtMs = now;
      } else {
        this.#sseBackoffAttempt = 0;
      }
    }
    this.#sseConnected = false;
    this.#sseConnectedAtMs = null;
    this.#sseHadEvent = false;
  }

  #syncSse() {
    if (!this.#enabled() || this.#privacy || !this.#deps.api.subscribeEvents) {
      this.#stopSse(!this.#enabled());
      return;
    }
    if (this.#sseRefused) return;
    if (this.#sseAbort || this.#sseReconnectCancel) return;
    if (this.#sseBackoffAttempt > 0) {
      const backoff =
        SSE_RECONNECT_BACKOFF_MS[
          Math.min(this.#sseBackoffAttempt - 1, SSE_RECONNECT_BACKOFF_MS.length - 1)
        ]!;
      const remaining = this.#sseLastStopAtMs + backoff - this.#clock.now();
      if (remaining > 0) {
        this.#sseReconnectCancel = this.#clock.setTimer(remaining, () => {
          this.#sseReconnectCancel = undefined;
          this.#syncSse();
        });
        return;
      }
    }
    this.#connectSse();
  }

  #connectSse() {
    const subscribe = this.#deps.api.subscribeEvents;
    const workspaceId = this.#identity.workspaceId;
    if (
      !subscribe ||
      !workspaceId ||
      !this.#enabled() ||
      this.#privacy ||
      this.#sseRefused
    )
      return;
    const epoch = this.#fence.epoch;
    const abort = new AbortController();
    this.#sseAbort = abort;
    void subscribe(
      workspaceId,
      {
        onConnected: () => {
          if (this.#sseAbort !== abort || !this.#fence.isCurrent(epoch)) return;
          this.#sseConnected = true;
          this.#sseConnectedAtMs = this.#clock.now();
          this.#sseHadEvent = false;
        },
        onDraftReady: (event) => {
          if (
            this.#sseAbort !== abort ||
            !this.#fence.isCurrent(epoch) ||
            !this.#enabled() ||
            this.#privacy ||
            event.workspaceId !== workspaceId
          )
            return;
          this.#sseHadEvent = true;
          this.#sseBackoffAttempt = 0;
          this.#onSseDraftReady(event);
        },
      },
      AbortSignal.any([this.#fence.signal, abort.signal])
    ).then((result) => {
      if (this.#sseAbort !== abort) return;
      this.#sseAbort = undefined;
      const wasConnected = this.#sseConnected;
      const connectedAt = this.#sseConnectedAtMs;
      const hadEvent = this.#sseHadEvent;
      this.#sseConnected = false;
      this.#sseConnectedAtMs = null;
      this.#sseHadEvent = false;
      if (!this.#fence.isCurrent(epoch) || !this.#enabled() || this.#privacy) return;
      if (
        !result.ok &&
        (result.status === 403 ||
          result.errorCode === "not_eligible" ||
          result.errorCode === "proactivity_unavailable")
      ) {
        this.#sseRefused = true;
        if (result.errorCode === "not_eligible") this.#serverIneligible = true;
        return;
      }
      // SSE dropped while waiting for a same-visit draft: arm single bounded fallback claim.
      this.#followUp?.armFallback();
      const now = this.#clock.now();
      const healthy =
        wasConnected &&
        (hadEvent ||
          (connectedAt !== null && now - connectedAt >= SSE_HEALTHY_DURATION_MS));
      let delayMs: number;
      if (result.ok && healthy) {
        this.#sseBackoffAttempt = 0;
        delayMs = SSE_RECONNECT_BACKOFF_MS[0];
      } else {
        delayMs =
          SSE_RECONNECT_BACKOFF_MS[
            Math.min(this.#sseBackoffAttempt++, SSE_RECONNECT_BACKOFF_MS.length - 1)
          ]!;
      }
      this.#sseLastStopAtMs = now;
      this.#sseReconnectCancel = this.#clock.setTimer(delayMs, () => {
        this.#sseReconnectCancel = undefined;
        this.#syncSse();
      });
    });
  }

  #onSseDraftReady(event: DraftReadyEvent) {
    if (
      this.#followUp &&
      (this.#followUp.rootKey === event.rootKey ||
        this.#followUp.anchorKey === event.rootKey)
    ) {
      this.#followUp.claimNow();
      return;
    }
    const anchor = this.#rootKeyToAnchor.get(event.rootKey);
    if (!anchor || !this.#inFront(anchor.key) || this.#hasShownAnchor(anchor.key))
      return;
    if (this.#sseClaimInFlight.has(anchor.key)) return;
    const draftRevKey = `${event.draftId}:${event.draftRev}`;
    if (this.#sseClaimedDrafts.has(draftRevKey)) return;
    const workspaceId = this.#identity.workspaceId;
    if (!workspaceId) return;
    const deviceId = this.#deps.deviceId(workspaceId);
    if (!deviceId) return;
    const epoch = this.#fence.epoch;
    const breakpointAbort = this.#breakpointAbort;
    this.#sseClaimedDrafts.add(draftRevKey);
    if (this.#sseClaimedDrafts.size > 64) {
      const oldest = this.#sseClaimedDrafts.values().next().value;
      if (oldest !== undefined) this.#sseClaimedDrafts.delete(oldest);
    }
    this.#sseClaimInFlight.add(anchor.key);
    void this.#deps.api
      .claim(
        {
          workspace_id: workspaceId,
          anchor_type: anchor.type,
          anchor_key: anchor.key,
          device_id: deviceId,
          auth_epoch: epoch,
          client_ts: this.#clock.now(),
        },
        this.#signal(breakpointAbort.signal)
      )
      .then((claimed) => {
        if (
          !this.#fence.isCurrent(epoch) ||
          !this.#enabled() ||
          this.#privacy ||
          breakpointAbort.signal.aborted
        )
          return;
        if (claimed.ok && claimed.value.ok && claimed.value.proposal) {
          this.#receive(claimed.value.proposal, anchor, epoch);
        }
      })
      .finally(() => {
        this.#sseClaimInFlight.delete(anchor.key);
      });
  }

  #receive(proposal: ProposalWire, anchor: StrongAnchor, epoch: number) {
    const drop = this.#deps.onDrop ?? (() => undefined);
    if (!this.#fence.isCurrent(epoch) || !this.#enabled()) return drop("stale_epoch");
    // Never onto a protected screen or window.
    if (this.#privacy) return drop("privacy");
    const now = this.#clock.now();
    if (proposal.expiresAtMs <= now) return drop("expired");
    // REQ-TR-06: a T proposal that arrives after the person left its anchor more than 3 minutes ago is not shown. An
    // R draft is shown only while its root or ticket anchor is in front: never on a window the person went to since.
    if (
      proposal.lane === "T" &&
      this.#presence.leftAgoMs(anchor.key, now) > T_ARRIVAL_MAX_AWAY_MS
    )
      return drop("t_arrival_stale");
    // So is an R draft that fell back to T (`requireAtAnchor`).
    if (
      (proposal.lane === "R" || proposal.requireAtAnchor) &&
      !this.#inFront(anchor.key)
    )
      return drop("r_not_at_anchor");
    if (proposal.lane === "R" && !proposal.draftId) return drop("skipped");
    const flight = `${proposal.key}#${proposal.draftRev ?? 0}`;
    const existing = this.#shown.get(proposal.key);
    if (
      this.#inFlight.has(flight) ||
      (existing && (existing.item.draftRev ?? 0) >= (proposal.draftRev ?? 0))
    )
      return drop("duplicate");
    const exposure = `${proposal.key}#${proposal.intentEpoch}#${proposal.draftRev ?? 0}`;
    if (this.#shownHistory.has(exposure)) return drop("already_shown");
    if (this.#deps.arbiter.requestProposalFloat() === "suppressed")
      return drop("suppressed");
    this.#shownHistory.add(exposure);
    while (this.#shownHistory.size > MAX_SHOWN_HISTORY)
      this.#shownHistory.delete(this.#shownHistory.values().next().value!);
    const item = this.#worded({
      id: flight,
      mailKey: proposal.key,
      lane: proposal.lane,
      title: proposal.title,
      subtitle: "",
      primaryActionLabel: "",
      dismissLabel: "",
      ...(proposal.draftId ? { draftId: proposal.draftId } : {}),
      ...(proposal.draftRev ? { draftRev: proposal.draftRev } : {}),
      ...(proposal.artifactKind ? { artifactKind: proposal.artifactKind } : {}),
      intentEpoch: proposal.intentEpoch,
      sourceKind: proposal.sourceKind ?? anchor.type,
    });
    existing?.cancelExpiry();
    const shown: ShownProposal = {
      item,
      anchorKey: anchor.key,
      requireAtAnchor: proposal.lane === "R" || proposal.requireAtAnchor === true,
      arrivedAtMs: now,
      cancelExpiry: () => undefined,
    };
    this.#shown.set(proposal.key, shown);
    if (this.#followUp?.anchorKey === anchor.key) this.#cancelFollowUp();
    // Only the row leaves when its time is up: no dismiss or discard is sent.
    this.#holdFor(
      shown,
      Math.min(
        this.#deps.glanceMs ?? PROPOSAL_GLANCE_WINDOW_MS,
        proposal.expiresAtMs - now
      )
    );
    // At most three: R before T (REQ-GOV-01), the newest first; the rest leave.
    for (const extra of this.#ordered().slice(MAX_PROPOSAL_ROWS)) {
      extra.cancelExpiry();
      this.#shown.delete(extra.item.mailKey);
    }
    this.#publishSlot();
  }

  #worded(
    item: ProactiveProposalFloatItem,
    terminalFailure = false
  ): ProactiveProposalFloatItem {
    const labels = (this.#deps.labels ?? (() => proposalLabels("en")))();
    return {
      ...item,
      subtitle: labels.subtitle(
        item.sourceKind,
        item.lane,
        item.state,
        item.artifactKind
      ),
      primaryActionLabel:
        item.state === "failed" && terminalFailure
          ? ""
          : item.state === "created"
            ? labels.openTask
            : item.lane === "R"
              ? labels.preview
              : labels.createTask,
      dismissLabel: labels.dismiss,
    };
  }

  #holdFor(shown: ShownProposal, ms: number | undefined) {
    shown.cancelExpiry();
    const { autoDismissMs: _was, ...item } = shown.item;
    shown.item = ms === undefined ? item : { ...item, autoDismissMs: Math.max(0, ms) };
    if (ms === undefined) {
      shown.cancelExpiry = () => undefined;
      return;
    }
    this.#backstop(shown, ms);
  }

  #backstop(shown: ShownProposal, ms: number) {
    shown.cancelExpiry();
    shown.cancelExpiry = this.#clock.setTimer(
      Math.max(0, ms) + PROPOSAL_HOST_GRACE_MS,
      () => {
        if (this.#shown.get(shown.item.mailKey) === shown)
          this.#remove(shown.item.mailKey);
      }
    );
  }

  proposalsHeld(event: {
    items: readonly {
      itemId: string;
      mailKey?: string | undefined;
      remainingMs: number;
    }[];
  }) {
    for (const held of event.items) {
      const shown = [...this.#shown.values()].find(
        (entry) => entry.item.id === held.itemId
      );
      if (
        !shown ||
        (held.mailKey !== undefined && held.mailKey !== shown.item.mailKey) ||
        shown.item.autoDismissMs === undefined
      )
        continue;
      this.#backstop(shown, held.remainingMs);
    }
  }

  proposalClosed(event: { itemId: string; mailKey?: string | undefined }) {
    const shown = [...this.#shown.values()].find(
      (entry) => entry.item.id === event.itemId
    );
    if (!shown || (event.mailKey !== undefined && event.mailKey !== shown.item.mailKey))
      return;
    this.#remove(shown.item.mailKey);
  }

  #ordered() {
    return [...this.#shown.values()].toSorted(
      (a, b) =>
        (a.item.lane === b.item.lane ? 0 : a.item.lane === "R" ? -1 : 1) ||
        b.arrivedAtMs - a.arrivedAtMs
    );
  }

  #remove(mailKey: string) {
    const shown = this.#shown.get(mailKey);
    if (!shown) return;
    shown.cancelExpiry();
    this.#shown.delete(mailKey);
    this.#publishSlot();
  }

  #unplace() {
    this.#placement = undefined;
    this.#cancelMove?.();
    this.#cancelMove = undefined;
  }

  proposalOverlayLost() {
    this.#unplace();
    this.#dropRows();
    this.#lastSlot = undefined;
    this.#deps.arbiter.setProposalFloatVisible(false);
  }

  #dropRows() {
    for (const shown of this.#shown.values()) shown.cancelExpiry();
    this.#shown.clear();
  }

  #clearProposals() {
    this.#dropRows();
    this.#publishSlot();
  }

  #lastSlot: string | undefined;
  #placement: { anchorRect: FileCardRect; targetWindowNumber: number } | undefined;
  #cancelMove: (() => void) | undefined;

  #hideOverlay({ immediate = false }: { immediate?: boolean } = {}) {
    this.#unplace();
    this.#deps.arbiter.setProposalFloatVisible(false);
    if (this.#lastSlot === undefined) return;
    this.#lastSlot = undefined;
    this.#deps.overlay.setProposalOverlay(null, immediate ? { immediate: true } : {});
  }

  #publishSlot() {
    const items = this.#ordered().map((shown) => shown.item);
    const undo = this.#preview.undoBanner;
    const labels = (this.#deps.labels ?? (() => proposalLabels("en")))();
    // Nothing, not even an undo, over a protected window, an F card or an explicit surface.
    if (this.#privacy || this.#deps.arbiter.requestProposalFloat() === "suppressed") {
      this.#hideOverlay({ immediate: true });
      return;
    }
    this.#deps.arbiter.setProposalFloatVisible(items.length > 0 || !!undo);
    if (items.length === 0 && !undo) {
      this.#hideOverlay();
      return;
    }
    const overlay: ProposalOverlay = {
      items,
      ...(undo
        ? {
            undoBanner: {
              draftId: undo.draftId,
              draftRev: undo.draftRev,
              rowGeneration: undo.rowGeneration,
              label: labels.discarded,
              undoLabel: labels.undo,
              remainingMs: Math.max(0, undo.expiresAtMs - this.#clock.now()),
            },
          }
        : {}),
      ...(this.#selectionBounds ? { selectionBounds: this.#selectionBounds } : {}),
      ...(this.#placement ??= this.#focused()),
    };
    // The same rows in the same place are not written again (the undo's remaining time alone changes nothing).
    const key = JSON.stringify({ ...overlay, undoBanner: undo && { ...undo } });
    if (key === this.#lastSlot) return;
    this.#lastSlot = key;
    this.#deps.overlay.setProposalOverlay(overlay);
  }

  async onProposalAction(action: ProposalActionEvent): Promise<void> {
    const workspaceId = this.#identity.workspaceId;
    if (!workspaceId || !this.#identity.sessionId) return;
    if (action.action === "undo_discard") {
      if (!action.draftId || !action.rowGeneration) return;
      const undone = await this.#preview.undoDiscardDraft({
        workspaceId,
        draftId: action.draftId,
        rowGeneration: action.rowGeneration,
      });
      // The draft is back: so is its preview, rather than vanishing from memory and the screen alike; a preview of
      // another draft opened since stays as it is.
      if (undone.ok && this.#isCurrentWorkspace(workspaceId) && this.#preview.idle)
        await this.previewDraft({
          workspaceId,
          draftId: action.draftId,
          ...(action.draftRev ? { draftRev: action.draftRev } : {}),
        });
      return;
    }
    const shown = [...this.#shown.values()].find(
      (entry) => entry.item.id === action.itemId
    );
    if (
      !shown ||
      (action.mailKey !== undefined && action.mailKey !== shown.item.mailKey)
    )
      return;
    const { item } = shown;
    // A row whose Task was made: its action opens that Task, its × only takes the row (nothing is sent).
    if (shown.made) {
      if (action.action !== "dismiss") this.#deps.openTask?.(shown.made);
      this.#remove(item.mailKey);
      return;
    }
    if (action.action === "open_task") return;
    if (action.action === "dismiss") {
      await this.dismissProposal({
        workspaceId,
        mailKey: item.mailKey,
        intentEpoch: item.intentEpoch,
        ...(item.draftId ? { draftId: item.draftId } : {}),
      });
      return;
    }
    if (action.action === "preview" && item.lane === "R" && item.draftId) {
      this.#remove(item.mailKey);
      await this.#preview.previewDraft({
        workspaceId,
        draftId: item.draftId,
        draftRev: item.draftRev,
      });
      return;
    }
    if (action.action === "apply") {
      // From a row a Task always runs in the cloud sandbox: a local launch needs its own confirmation. The row shows
      // the Apply (applying, then made with Open, or failed).
      await this.#apply(
        {
          workspaceId,
          mailKey: item.mailKey,
          lane: item.lane,
          ...(item.draftId ? { draftId: item.draftId } : {}),
          ...(item.draftRev ? { draftRev: item.draftRev } : {}),
          intentEpoch: item.intentEpoch,
          target: { kind: "sandbox" },
        },
        "row"
      );
    }
  }

  #setState(
    mailKey: string,
    next:
      | { state: "applying" }
      | { state: "failed"; statusText: string; terminalFailure?: boolean }
      | { state: "created" },
    holdMs: number | undefined
  ) {
    const shown = this.#shown.get(mailKey);
    if (!shown) return;
    const { state: _state, statusText: _text, ...rest } = shown.item;
    const terminalFailure = next.state === "failed" && next.terminalFailure === true;
    const itemNext =
      next.state === "failed"
        ? { state: next.state, statusText: next.statusText }
        : next;
    shown.item = this.#worded({ ...rest, ...itemNext }, terminalFailure);
    this.#holdFor(shown, holdMs);
    this.#publishSlot();
  }

  readonly previewDraft: PreviewCommands["previewDraft"] = (input) =>
    this.#preview.previewDraft(input);

  async saveDraftLocal(input: Parameters<PreviewCommands["saveDraftLocal"]>[0]) {
    const saved = await this.#preview.saveDraftLocal(input);
    if (saved.ok && input.burnAfterSave && saved.errorCode === undefined) {
      for (const shown of this.#shown.values())
        if (shown.item.draftId === input.draftId) this.#remove(shown.item.mailKey);
    }
    return saved;
  }

  readonly discardDraft: PreviewCommands["discardDraft"] = (input) =>
    this.#preview.discardDraft(input);
  readonly undoDiscardDraft: PreviewCommands["undoDiscardDraft"] = (input) =>
    this.#preview.undoDiscardDraft(input);
  readonly openExternalSource: PreviewCommands["openExternalSource"] = (input) =>
    this.#preview.openExternalSource(input);

  previewWindowClosed() {
    void this.#preview.closeWithoutApply();
  }

  applyProposal(input: ApplyInput & { target: ProactiveApplyTarget }) {
    return this.#apply(input, "window").then((answer) =>
      answer.ok ? answer : { ok: false, errorCode: answer.errorCode }
    );
  }

  async #apply(input: ApplyInput, from: "row" | "window"): Promise<ApplyAnswer> {
    if (!this.#isCurrentWorkspace(input.workspaceId))
      return { ok: false, errorCode: "stale_workspace", refused: true };
    if (input.lane === "R" && (!input.draftId || !input.draftRev))
      return { ok: false, errorCode: "draft_required", refused: true };
    if (input.target.kind === "station") {
      if (input.target.deviceId !== this.#deps.deviceId(input.workspaceId))
        return { ok: false, errorCode: "device_mismatch", refused: true };
    }
    // One Apply of one (mailKey, draftRev) at a time: a second click waits for nothing and makes nothing.
    const flight = `${input.mailKey}#${input.draftRev ?? 0}`;
    if (this.#inFlight.has(flight))
      return { ok: false, errorCode: "in_flight", refused: true };
    this.#inFlight.add(flight);
    const epoch = this.#fence.epoch;
    const matchesProposal = (row: ShownProposal | undefined) =>
      row !== undefined &&
      row.item.lane === input.lane &&
      row.item.intentEpoch === input.intentEpoch &&
      row.item.draftId === input.draftId &&
      row.item.draftRev === input.draftRev;
    // Its row, if one is up, says so and stays while the Task is made, whatever its time says.
    if (matchesProposal(this.#shown.get(input.mailKey))) {
      this.#setState(input.mailKey, { state: "applying" }, undefined);
    }
    let result: Awaited<ReturnType<ProactiveApi["applyTask"]>>;
    try {
      result = await this.#deps.api.applyTask(
        {
          workspaceId: input.workspaceId,
          mailKey: input.mailKey,
          lane: input.lane,
          draftId: input.draftId,
          draftRev: input.draftRev,
          intentEpoch: input.intentEpoch,
          target:
            input.target.kind === "sandbox"
              ? { kind: "sandbox" }
              : {
                  kind: "station",
                  device_id: input.target.deviceId,
                  runtime: input.target.runtime,
                  target_dir: input.target.targetDir,
                  action_generation: input.target.actionGeneration,
                },
        },
        this.#signal()
      );
    } finally {
      // A moved epoch already forgot it (and a new epoch's own Apply of the same key is not this one's to clear).
      if (this.#fence.isCurrent(epoch)) this.#inFlight.delete(flight);
    }
    // This request certainly made no Task only as the API call says so: it alone knows whether the request went out
    // and who answered. It says nothing of earlier requests.
    const refused = !result.ok && result.noEffect;
    if (!this.#fence.isCurrent(epoch))
      return { ok: false, errorCode: "aborted", refused };
    let task: {
      taskId: string;
      conversationId: string;
      groupId?: string;
      recovered: boolean;
    };
    if (result.ok) {
      task = result.value;
    } else if (result.errorCode === "already_accepted" && result.existingTask) {
      task = { ...result.existingTask, recovered: true };
    } else {
      // It says why, briefly (counted by the card host, paused under the pointer), then leaves; its × takes it at once.
      if (matchesProposal(this.#shown.get(input.mailKey))) {
        const labels = (this.#deps.labels ?? (() => proposalLabels("en")))();
        this.#setState(
          input.mailKey,
          {
            state: "failed",
            statusText: labels.applyFailed(result.errorCode),
            terminalFailure: TERMINAL_APPLY_FAILURES.has(result.errorCode),
          },
          PROPOSAL_FAILED_MS
        );
      }
      return { ok: false, errorCode: result.errorCode, refused };
    }
    const made: MadeTask = {
      workspaceId: input.workspaceId,
      ...(task.groupId ? { groupId: task.groupId } : {}),
      conversationId: task.conversationId,
    };
    const row = this.#shown.get(input.mailKey);
    const rowMatches = matchesProposal(row);
    // Its preview ends only if it is still the one shown: a draft or revision opened since stays as it is.
    const closedPreview = input.draftId
      ? this.#preview.applied(input.draftId, input.draftRev)
      : false;
    if (from === "row") {
      if (rowMatches && row) {
        row.made = made;
        this.#setState(input.mailKey, { state: "created" }, PROPOSAL_CREATED_MS);
      }
    } else {
      if (rowMatches) this.#remove(input.mailKey);
      if (!input.draftId || closedPreview) this.#deps.openTask?.(made);
    }
    return {
      ok: true,
      taskId: task.taskId,
      conversationId: task.conversationId,
      recovered: task.recovered,
    };
  }

  async dismissProposal(input: Parameters<ProactiveApi["dismiss"]>[0]) {
    if (!this.#isCurrentWorkspace(input.workspaceId)) return { ok: false };
    // Its row leaves at once, whatever the server answers.
    this.#remove(input.mailKey);
    if (input.draftId) this.#preview.applied(input.draftId);
    const epoch = this.#fence.epoch;
    const result = await this.#deps.api.dismiss(input, this.#signal());
    return { ok: result.ok && this.#fence.isCurrent(epoch) };
  }

  async listDrafts(input: { workspaceId: string }) {
    if (!this.#isCurrentWorkspace(input.workspaceId))
      return { ok: false, drafts: [], errorCode: "stale_workspace" };
    const epoch = this.#fence.epoch;
    const result = await this.#deps.api.listActiveDrafts(
      input.workspaceId,
      this.#signal()
    );
    if (!this.#fence.isCurrent(epoch))
      return { ok: false, drafts: [], errorCode: "aborted" };
    return result.ok
      ? { ok: true, drafts: result.value }
      : { ok: false, drafts: [], errorCode: result.errorCode };
  }

  #launchHere({ draft, ...station }: LocalRunLaunch): Promise<LocalRunAnswer> {
    return this.#apply(
      { ...draft, lane: "R", target: { ...station, kind: "station" } },
      "window"
    ).then(
      (answer) =>
        answer.ok
          ? { ok: true }
          : {
              ok: false,
              errorCode: answer.refused ? answer.errorCode : "outcome_unknown",
            },
      () => ({ ok: false, errorCode: "outcome_unknown" })
    );
  }

  readonly refreshLocalRun: LocalCommands["refreshLocalRun"] = (input) =>
    this.#localRun.refreshLocalRun(input);
  readonly setLocalCliPreference: LocalCommands["setLocalCliPreference"] = (input) =>
    this.#localRun.setLocalCliPreference(input);
  readonly pickTargetDirectory: LocalCommands["pickTargetDirectory"] = (input) =>
    this.#localRun.pickTargetDirectory(input);
  readonly saveLocalCliChoice: LocalCommands["saveLocalCliChoice"] = (input) =>
    this.#localRun.saveLocalCliChoice(input);
  readonly clearLocalCliChoice: LocalCommands["clearLocalCliChoice"] = (input) =>
    this.#localRun.clearLocalCliChoice(input);
  readonly runOnThisMac: LocalCommands["runOnThisMac"] = (input) =>
    this.#localRun.runOnThisMac(input);

  async localRun(): Promise<ProactiveLocalRunState> {
    return this.#localRun.state();
  }

  async activePreview(): Promise<ProactiveDraftPreviewState> {
    return this.#preview.state();
  }

  close() {
    this.#revoke();
  }
}
