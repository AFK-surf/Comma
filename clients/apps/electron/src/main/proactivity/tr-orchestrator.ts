// Lanes T and R in Main (REQ-TR-06, REQ-GOV-01, REQ-ARCH-02/03, REQ-R-02..04, REQ-GOV-05): the natural breakpoints at
// strong anchors become one anchor trigger (and, at a root or ticket anchor, one claim of a ready draft); what comes
// back is checked again on arrival and shown as floating rows beside the focused window (lane F's card host,
// `ProactiveFileCardHost`) as the arbiter allows; the reader's actions there and in the preview window go to
// `/v1/comma/proactive/...` with Main's credential. And the provider of the `proactivity.*` proposal capabilities.
//
// Only a sole-member personal workspace whose owner left automatic messages on sends anything: elsewhere a breakpoint
// is dropped here, with no request (REQ-ARCH-02). One authorization epoch fences it all: a new account or workspace,
// the sensor off or automatic messages off moves it, which aborts every request in flight, clears the preview from
// memory and the rows from the screen, and drops every answer of the old epoch (REQ-ARCH-03).
//
// Proposals are known by `(mailKey, draftRev)`, never by the server's internal `MailInteraction.generation`.
import type {
  LocalCliRuntime,
  ProactiveApplyTarget,
  ProactiveDraftPreview,
  ProactiveDraftPreviewState,
  ProactiveLane,
  ProactiveLocalRunState,
} from "@comma/native-bridge";

import { clockTimeoutSignal, type MainClock } from "../clock";
import {
  AnchorPresence,
  AuthEpochFence,
  type AnchorObservation,
  type Breakpoint,
  type StrongAnchor,
} from "./anchor-trigger";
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
  type LocalRunOrigin,
  type LocalRunPicked,
  type LocalRunRun,
} from "./local-run";
import type { ProactiveApi, ProposalWire } from "./proactive-api";
import type { AnchorObserver } from "./proactivity-service";
import { proposalLabels, type ProposalLabels } from "./proposal-labels";

/** REQ-TR-06: a T proposal shows only while its anchor is in front or was left at most this long ago. */
export const T_ARRIVAL_MAX_AWAY_MS = 180_000;
/** The same anchor is triggered at most once in this long from here (the server's own cooldown is the same). */
export const TRIGGER_COOLDOWN_MS = 5 * 60 * 1000;
/** The same root or ticket anchor asks for a ready draft at most once in this long (the claim's lease). */
export const CLAIM_COOLDOWN_MS = 60_000;
/** No request of the lanes waits longer than this. */
export const REQUEST_TIMEOUT_MS = 10_000;
/**
 * How long a proposal row stays while no one holds it: a glance, not its whole life (the draft stays on the server
 * until it expires, and the owner finds it again among their drafts). The card host counts it, paused under the
 * pointer (`autoDismissMs`), and says when the row left (`proposalClosed`). Its Apply holds it; a failed Apply shows
 * why for `PROPOSAL_FAILED_MS`, a made Task says so, with Open, for `PROPOSAL_CREATED_MS`.
 */
export const PROPOSAL_GLANCE_WINDOW_MS = 30_000;
export const PROPOSAL_FAILED_MS = 6_000;
export const PROPOSAL_CREATED_MS = 4_000;
/**
 * Main takes a row down itself only this long after its time, for a card host that stopped answering: one that
 * answers says when the row left, however long the pointer held it before.
 */
export const PROPOSAL_HOST_GRACE_MS = 10_000;
/** Rows go to another window only once the focus stayed there this long (the last of quick switches). */
export const PROPOSAL_MOVE_SETTLE_MS = 200;
/** At most this many rows are up. */
export const MAX_PROPOSAL_ROWS = 3;
const MAX_COOLDOWNS = 256;
const MAX_SHOWN_HISTORY = 512;

export interface ProactiveProposalsProvider {
  previewDraft(input: {
    workspaceId: string;
    draftId: string;
    draftRev?: number;
  }): Promise<{
    ok: boolean;
    preview?: ProactiveDraftPreview;
    errorCode?: string;
    retryable?: boolean;
  }>;
  saveDraftLocal(input: {
    workspaceId: string;
    draftId: string;
    draftRev: number;
    suggestedFileName: string;
    burnAfterSave: boolean;
  }): Promise<{
    ok: boolean;
    savedPath?: string;
    canceled?: boolean;
    errorCode?: string;
  }>;
  discardDraft(input: {
    workspaceId: string;
    draftId: string;
    draftRev: number;
  }): Promise<{
    ok: boolean;
    rowGeneration?: number;
    burnAtMs?: number;
    undoWindowMs?: number;
  }>;
  undoDiscardDraft(input: {
    workspaceId: string;
    draftId: string;
    rowGeneration: number;
  }): Promise<{ ok: boolean; errorCode?: string }>;
  applyProposal(input: {
    workspaceId: string;
    mailKey: string;
    lane: ProactiveLane;
    draftId?: string | undefined;
    draftRev?: number | undefined;
    intentEpoch: string;
    target: ProactiveApplyTarget;
  }): Promise<{
    ok: boolean;
    taskId?: string;
    conversationId?: string;
    recovered?: boolean;
    errorCode?: string;
  }>;
  dismissProposal(input: {
    workspaceId: string;
    mailKey: string;
    intentEpoch: string;
    draftId?: string | undefined;
  }): Promise<{ ok: boolean }>;
  openExternalSource(input: { url: string }): Promise<{ ok: boolean }>;
  listDrafts(input: { workspaceId: string }): Promise<{
    ok: boolean;
    drafts: {
      draftId: string;
      draftRev: number;
      rootKey: string;
      mailKey: string;
      title: string;
      expiresAtMs: number;
    }[];
    errorCode?: string;
  }>;
  /** REQ-GOV-05's local run domain (local-run.ts): every command names its origin and answers only ok or why not. */
  refreshLocalRun(input: LocalRunOrigin): Promise<LocalRunAnswer>;
  setLocalCliPreference(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      enabled: boolean;
      revision?: number | undefined;
    }
  ): Promise<LocalRunAnswer>;
  pickTargetDirectory(input: LocalRunOrigin): Promise<LocalRunPicked>;
  saveLocalCliChoice(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      targetDir: string;
      revision: number;
    }
  ): Promise<LocalRunAnswer>;
  clearLocalCliChoice(input: LocalRunOrigin): Promise<LocalRunAnswer>;
  runOnThisMac(input: LocalRunRun): Promise<LocalRunAnswer>;
  /** The snapshot of the current local run scope the renderer draws (`proactivity.localRun`). */
  localRun(input: void): Promise<ProactiveLocalRunState>;
  activePreview(input: void): Promise<ProactiveDraftPreviewState>;
}

/** The rows as the card host shows them; the window's appearance is the card host's own to fill. */
export type ProposalOverlay = Omit<ProactiveProposalsShow, "type" | "appearance">;

/** Where the rows go (ProactivityService's card host); null takes them down. */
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

/** Where Main's Apply makes the Task: the window's sandbox, or this computer with a confirmation Main just recorded. */
type ApplyTarget =
  | ProactiveApplyTarget
  | {
      kind: "station";
      deviceId: string;
      runtime: LocalCliRuntime;
      targetDir: string;
      actionGeneration: string;
    };

/** What lanes T and R need of Electron (index.ts gives it on macOS). */
export interface ProactiveProposalsPlatform {
  /** Where rows go when the focused window's frame is unknown: the main display's visible area. */
  fallbackRect: () => FileCardRect;
  chooseSavePath: (suggestedFileName: string) => Promise<string | null>;
  openExternal: (url: string) => Promise<void>;
  /** The native folder chooser for a local launch's working directory: the chosen path, or null when cancelled. */
  chooseDirectory?: () => Promise<string | null>;
  /** The memory-only preview window (preview-window.ts); `onClosed` when the person closes it. */
  createPreviewWindow?: (onClosed: () => void) => { open(): void; close(): void };
  /** Brings Comma's main window forward on a Task an Apply made. */
  openTask?: (task: MadeTask) => void;
}

/** Where lanes T and R are not available (no macOS sensor, tests): nothing is read or sent. */
export const unavailableProactiveProposalsProvider: ProactiveProposalsProvider = {
  previewDraft: async () => ({ ok: false, errorCode: "unavailable" }),
  saveDraftLocal: async () => ({ ok: false, errorCode: "unavailable" }),
  discardDraft: async () => ({ ok: false }),
  undoDiscardDraft: async () => ({ ok: false, errorCode: "unavailable" }),
  applyProposal: async () => ({ ok: false, errorCode: "unavailable" }),
  dismissProposal: async () => ({ ok: false }),
  openExternalSource: async () => ({ ok: false }),
  listDrafts: async () => ({ ok: false, drafts: [], errorCode: "unavailable" }),
  refreshLocalRun: async () => ({ ok: false, errorCode: "unavailable" }),
  setLocalCliPreference: async () => ({ ok: false, errorCode: "unavailable" }),
  pickTargetDirectory: async () => ({ ok: false, errorCode: "unavailable" }),
  saveLocalCliChoice: async () => ({ ok: false, errorCode: "unavailable" }),
  clearLocalCliChoice: async () => ({ ok: false, errorCode: "unavailable" }),
  runOnThisMac: async () => ({ ok: false, errorCode: "unavailable" }),
  localRun: async () => ({ scope: null }),
  activePreview: async () => ({ status: "none" }),
};

/**
 * The one gate between the app (the native bridge's `proactivity.*` of lanes T and R) and the service: each call goes
 * to the service's epoch exit (`provider`) only while the server's flag is on for the account, else to
 * `unavailableProactiveProposalsProvider`, as lane F's `gatedProactivityProvider` does.
 */
export function gatedProactiveProposalsProvider(live: {
  readonly provider: ProactiveProposalsProvider;
  readonly featureEnabled: boolean;
}): ProactiveProposalsProvider {
  return Object.fromEntries(
    (
      Object.keys(
        unavailableProactiveProposalsProvider
      ) as (keyof ProactiveProposalsProvider)[]
    ).map((name) => [
      name,
      (input: never) => {
        const provider = live.featureEnabled
          ? live.provider
          : unavailableProactiveProposalsProvider;
        return (provider[name] as (input: never) => unknown).call(provider, input);
      },
    ])
  ) as unknown as ProactiveProposalsProvider;
}

/** Why a proposal or a breakpoint was dropped: a fixed vocabulary, never text. */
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

export interface ProactiveProposalsDeps {
  clock: MainClock;
  api: ProactiveApi;
  overlay: ProposalOverlaySink;
  arbiter: Pick<
    ActiveProposalArbiter,
    "requestProposalFloat" | "setProposalFloatVisible" | "onProposalFloatPreempted"
  >;
  /** This computer's device id in a workspace (the connector's), or undefined when it has none. */
  deviceId: (workspaceId: string) => string | undefined;
  /** The signed-in account's user id, or undefined. */
  userId: () => string | undefined;
  /** Where rows go when the focused window's frame is unknown: the main display's visible area. */
  fallbackRect: () => FileCardRect;
  publishPreview: (state: ProactiveDraftPreviewState) => void;
  chooseSavePath: (suggestedFileName: string) => Promise<string | null>;
  openExternal: (url: string) => Promise<void>;
  chooseDirectory?: () => Promise<string | null>;
  /**
   * What a local run discloses (REQ-GOV-05): who acts, in which workspace, on which computer. Undefined when unknown
   * (no local run then).
   */
  localRunNames?: () =>
    | { userDisplay: string; workspaceName: string; deviceName: string }
    | undefined;
  /** The local run snapshot, to every window (`proactivity.localRun`). */
  publishLocalRun?: (state: ProactiveLocalRunState) => void;
  /** Opens (or focuses) the memory-only preview window; closes it. Only the preview manager calls them. */
  openPreviewWindow?: () => void;
  closePreviewWindow?: () => void;
  station: LocalCliStationPort;
  /** A new one-time `action_generation` (`lcg_` and 32 random hex digits). */
  newActionGeneration?: () => string;
  labels?: () => ProposalLabels;
  /** Brings Comma's main window forward on a made Task (its group when known, else the Tasks list). */
  openTask?: (task: MadeTask) => void;
  onDrop?: (reason: DropReason) => void;
  /** How long a request may take (REQUEST_TIMEOUT_MS). */
  requestTimeoutMs?: number;
  /** How long a proposal row stays up (PROPOSAL_GLANCE_WINDOW_MS). */
  glanceMs?: number;
  fs?: AtomicFs;
  tempSuffix?: () => string;
}

interface ApplyInput {
  workspaceId: string;
  mailKey: string;
  lane: ProactiveLane;
  draftId?: string | undefined;
  draftRev?: number | undefined;
  intentEpoch: string;
  target: ApplyTarget;
}

/**
 * How an Apply ended; a failure says whether this request certainly made no Task (`refused`), not whether an earlier
 * one did.
 */
type ApplyAnswer =
  | { ok: true; taskId: string; conversationId: string; recovered: boolean }
  | { ok: false; errorCode: string; refused: boolean };

/** A Task an Apply made, to open in Comma. */
export interface MadeTask {
  workspaceId: string;
  groupId?: string | undefined;
  conversationId: string;
}

interface ShownProposal {
  item: ProactiveProposalFloatItem;
  anchorKey: string | undefined;
  /** Shown only while its anchor is in front (an R draft, or an R that fell back to T). */
  requireAtAnchor: boolean;
  arrivedAtMs: number;
  /** Main's own end of the row, only for a card host that stopped answering (`PROPOSAL_HOST_GRACE_MS`). */
  cancelExpiry: () => void;
  /** The Task its Apply made (`created`): its primary action opens it. */
  made?: MadeTask;
}

/**
 * What each capability answers when the authorization epoch moved while it ran (REQ-ARCH-03): nothing of the old
 * account or workspace (no generation, no draft, no choice, no path).
 */
const ABORTED: {
  [K in keyof ProactiveProposalsProvider]: Awaited<
    ReturnType<ProactiveProposalsProvider[K]>
  >;
} = {
  previewDraft: { ok: false, errorCode: "aborted" },
  saveDraftLocal: { ok: false, errorCode: "aborted" },
  discardDraft: { ok: false },
  undoDiscardDraft: { ok: false, errorCode: "aborted" },
  applyProposal: { ok: false, errorCode: "aborted" },
  dismissProposal: { ok: false },
  openExternalSource: { ok: false },
  listDrafts: { ok: false, drafts: [], errorCode: "aborted" },
  refreshLocalRun: { ok: false, errorCode: "aborted" },
  setLocalCliPreference: { ok: false, errorCode: "aborted" },
  pickTargetDirectory: { ok: false, errorCode: "aborted" },
  saveLocalCliChoice: { ok: false, errorCode: "aborted" },
  clearLocalCliChoice: { ok: false, errorCode: "aborted" },
  runOnThisMac: { ok: false, errorCode: "aborted" },
  localRun: { scope: null },
  activePreview: { status: "none" },
};

/** The commands that may make a Task on this computer, whose `outcome_unknown` passes an epoch that moved. */
const LAUNCHES = new Set<keyof ProactiveProposalsProvider>(["runOnThisMac"]);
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
  readonly #preview: EphemeralPreviewManager;
  #identity: { sessionId: string | undefined; workspaceId: string | undefined } = {
    sessionId: undefined,
    workspaceId: undefined,
  };
  /**
   * Moves whenever the account (its session) or the workspace changes, and only then (the sensor and eligibility move
   * the authorization epoch too, but are no new identity).
   */
  #identityGeneration = 0;
  /**
   * Whether this account's workspace may use lanes T and R, as read for the identity of `identityGeneration`: a value
   * read for another session or workspace counts as off, with nothing to reset it.
   */
  #eligibility = {
    identityGeneration: -1,
    soleMemberPersonal: false,
    automaticMessages: false,
  };
  #sensorRunning = false;
  /** The server's Proactivity flag for the account (`setFeatureEnabled`): off until it says so. */
  #featureEnabled = false;
  /** The server said this workspace is not eligible: nothing more is sent until the epoch moves. */
  #serverIneligible = false;
  readonly #shown = new Map<string, ShownProposal>();
  readonly #triggered = new Map<string, number>();
  readonly #claimed = new Map<string, number>();
  readonly #inFlight = new Set<string>();
  #cancelIdle: (() => void) | undefined;
  /** A privacy veto is in force (a locked or shared screen, a private, excluded or protected window). */
  #privacy = false;
  /** Aborts the breakpoints' trigger and claim requests (a privacy veto), apart from the epoch. */
  #breakpointAbort = new AbortController();
  #lastFlushAtMs = Number.NEGATIVE_INFINITY;
  /**
   * The revisions shown in this epoch (`mailKey#intentEpoch#draftRev`): one proactive showing each. After its glance
   * the owner opens it on demand; a new revision or intent is shown anew.
   */
  readonly #shownHistory = new Set<string>();
  readonly #localRun: LocalRunDomain;

  /**
   * The one way into the capabilities (the native bridge's provider): every call's answer passes the same exit, and
   * an answer from an epoch that moved while it ran is replaced by its `ABORTED` form, whatever the method; except a
   * launch's `outcome_unknown` (a Task may have been made), which carries nothing of the old account or workspace.
   */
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
        return LAUNCHES.has(name) && isOutcomeUnknown(answer)
          ? OUTCOME_UNKNOWN
          : ABORTED[name];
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
      for (const shown of this.#shown.values()) shown.cancelExpiry();
      this.#shown.clear();
      this.#hideOverlay({ immediate: true });
    });
  }

  /** The workspace the lanes are in now. */
  get workspaceId() {
    return this.#identity.workspaceId;
  }

  /** The current authorization epoch (sent as `auth_epoch`). */
  get authEpoch() {
    return this.#fence.epoch;
  }

  /** The rows up now (for tests and diagnostics). */
  get shownProposals(): ProactiveProposalFloatItem[] {
    return this.#ordered().map((shown) => shown.item);
  }

  /** The preview manager's state. */
  get preview() {
    return this.#preview;
  }

  // -- Authorization and eligibility ------------------------------------------------------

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

  /** REQ-ARCH-03: the epoch moves; everything of the old one goes, with no request. */
  #revoke() {
    this.#fence.bump();
    this.#serverIneligible = false;
    this.#cancelIdle?.();
    this.#cancelIdle = undefined;
    this.#presence.reset();
    this.#triggered.clear();
    this.#claimed.clear();
    this.#shownHistory.clear();
    this.#inFlight.clear();
    // The preview, and its window, end with the epoch.
    this.#preview.reset();
    this.#clearProposals();
  }

  /** The signed-in account (its session) and workspace; any change is a new epoch. */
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
  }

  /**
   * The local run scope as of now: the signed-in account, the workspace, this computer's device there, while the
   * server's flag is on. Undefined: no local run here.
   */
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

  /** This computer's device, the account's names or the workspace's may have changed: the local run follows. */
  localRunScopeChanged() {
    this.#localRun.scopeChanged();
  }

  /**
   * Whether the current workspace may use lanes T and R, as just read for the current account and workspace: a
   * personal workspace of one member whose owner has automatic messages on. Turning either off is a new epoch; another
   * account or workspace makes it off until it is read for that one.
   */
  setEligibility(next: { soleMemberPersonal: boolean; automaticMessages: boolean }) {
    const before = this.#enabled();
    this.#eligibility = { identityGeneration: this.#identityGeneration, ...next };
    if (before && !this.#enabled()) this.#revoke();
  }

  sensorRunning(running: boolean) {
    const before = this.#enabled();
    this.#sensorRunning = running;
    if (before && !this.#enabled()) this.#revoke();
  }

  /**
   * The server's Proactivity flag for the account (the client core's workspace list). While it is off nothing of
   * lanes T and R runs: no trigger or claim is sent, no row shows, no preview opens, and every capability is refused
   * before it reaches this service (`gatedProactiveProposalsProvider`). Turned off, it is a new epoch: the rows and
   * the preview (its window too) go at once.
   */
  setFeatureEnabled(enabled: boolean) {
    if (enabled === this.#featureEnabled) return;
    this.#featureEnabled = enabled;
    if (!enabled) this.#revoke();
    this.#localRun.scopeChanged();
  }

  /** Whether the server's Proactivity flag is on for the account (see `setFeatureEnabled`). */
  get featureEnabled() {
    return this.#featureEnabled;
  }

  // -- Breakpoints --------------------------------------------------------------------------

  focus(observation: AnchorObservation) {
    // A focus without a privacy veto ends the one in force (ProactivityService sends a vetoed focus as `privacyVeto`).
    this.#privacy = false;
    const now = this.#clock.now();
    this.#flushSoon(now);
    if (!this.#enabled()) return;
    const breakpoint = this.#presence.observe(observation, now);
    // An R row (or an R that fell back to T) whose anchor is no longer in front leaves quietly, whatever its state: no
    // dismiss is sent, and an Apply on its way goes on to make its Task (its result shows nowhere else).
    for (const shown of this.#shown.values())
      if (
        (shown.item.lane === "R" || shown.requireAtAnchor) &&
        shown.anchorKey &&
        !this.#presence.inFront(shown.anchorKey)
      )
        this.#remove(shown.item.mailKey);
    // What is still up (T rows, an undo) follows the focused window, to another display too: once the focus settles.
    this.#follow();
    this.#armIdle(now);
    if (breakpoint) void this.#onBreakpoint(breakpoint);
  }

  /** The rows' window moved: the next rows written are placed where it is now (the card host moved the current ones). */
  windowMoved(windowId: number, frame: NonNullable<AnchorObservation["frame"]>) {
    this.#presence.moved(windowId, frame);
    if (this.#placement?.targetWindowNumber === windowId)
      this.#placement = { ...this.#placement, anchorRect: frame };
  }

  /** Beside the focused window now (the main display's visible area when its frame is unknown). */
  #focused() {
    return {
      anchorRect: this.#presence.currentFrame ?? this.#deps.fallbackRect(),
      targetWindowNumber: this.#presence.currentWindowId ?? 0,
    };
  }

  /**
   * The rows go to the window the focus went to only once it stayed there `PROPOSAL_MOVE_SETTLE_MS` (quick switches:
   * the last one alone, the card host moving them out and in); back on their own window, they stay. Within their
   * window, its moves are the card host's (`repositionProposals`): nothing is written for them.
   */
  #follow() {
    if (this.#shown.size === 0 && !this.#preview.undoBanner) return;
    const placed = this.#placement;
    const next = this.#focused();
    if (!placed || placed.targetWindowNumber === next.targetWindowNumber) {
      this.#cancelMove?.();
      this.#cancelMove = undefined;
      if (!placed) this.#publishSlot();
      else this.#placement = next;
      return;
    }
    this.#cancelMove?.();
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

  /**
   * A privacy veto (a locked, inactive or shared screen; a private, excluded, full-screen or unjudgeable window; a
   * secure field): every trigger and claim on its way is aborted, the rows leave, and while it lasts
   * nothing is triggered or shown. Going into the protected window is no breakpoint of the anchor left for it.
   */
  privacyVeto() {
    this.#privacy = true;
    this.#breakpointAbort.abort(new DOMException("A privacy veto came.", "AbortError"));
    this.#breakpointAbort = new AbortController();
    this.#cancelIdle?.();
    this.#cancelIdle = undefined;
    this.#presence.interrupt(this.#clock.now());
    this.#clearProposals();
  }

  /** The network may be back: discards that did not get through are sent again, at most every 5 s. */
  #flushSoon(now: number) {
    if (!this.#identity.sessionId || now - this.#lastFlushAtMs < 5_000) return;
    this.#lastFlushAtMs = now;
    void this.#preview.flushPendingDiscards();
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
    return AbortSignal.any([
      this.#fence.signal,
      clockTimeoutSignal(
        this.#clock,
        this.#deps.requestTimeoutMs ?? REQUEST_TIMEOUT_MS
      ),
      ...(extra ? [extra] : []),
    ]);
  }

  /** Whether `key` may go now; when it may, it is marked as gone. */
  #takeCooldown(map: Map<string, number>, key: string, ms: number, now: number) {
    const last = map.get(key);
    if (last !== undefined && now - last < ms) return false;
    map.delete(key);
    map.set(key, now);
    while (map.size > MAX_COOLDOWNS) map.delete(map.keys().next().value!);
    return true;
  }

  async #onBreakpoint(breakpoint: Breakpoint) {
    const drop = this.#deps.onDrop ?? (() => undefined);
    if (!this.#enabled()) return drop("ineligible");
    if (this.#privacy) return drop("privacy");
    const breakpointAbort = this.#breakpointAbort;
    const workspaceId = this.#identity.workspaceId!;
    const deviceId = this.#deps.deviceId(workspaceId);
    if (!deviceId) return drop("no_device");
    const { anchor } = breakpoint;
    const epoch = this.#fence.epoch;
    const now = this.#clock.now();
    const base = {
      workspace_id: workspaceId,
      anchor_type: anchor.type,
      anchor_key: anchor.key,
      device_id: deviceId,
      auth_epoch: epoch,
      client_ts: now,
    };
    // A ready draft is claimed only at its root or a ticket edge: a shared Notion or Drive document claims nothing.
    // And only while the anchor is in front (a pause on it): an R draft is never shown after the person left it, so a
    // breakpoint of leaving claims nothing.
    if (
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
    const answer = await this.#deps.api.anchorTrigger(
      { ...base, breakpoint_kind: breakpoint.kind, client_ts: this.#clock.now() },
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
    if (!answer.value.ok || !answer.value.proposal) return drop("skipped");
    this.#receive(answer.value.proposal, anchor, epoch);
  }

  // -- Proposal rows -------------------------------------------------------------------------

  /** A proposal arrived for `anchor`: checked again now, then shown as the arbiter allows. */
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
      !this.#presence.inFront(anchor.key)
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

  /** A row's words, in the app's language: by its source, lane and state (the server sends only its title). */
  #worded(item: ProactiveProposalFloatItem): ProactiveProposalFloatItem {
    const labels = (this.#deps.labels ?? (() => proposalLabels("en")))();
    return {
      ...item,
      subtitle: labels.subtitle(item.sourceKind, item.lane, item.state),
      primaryActionLabel:
        item.state === "created"
          ? labels.openTask
          : item.lane === "R"
            ? labels.preview
            : labels.createTask,
      dismissLabel: labels.dismiss,
    };
  }

  /**
   * How long the row stays while no one holds it (`autoDismissMs`, counted by the card host), or until Main takes it
   * (undefined). Main ends it itself only well after, for a card host that stopped answering.
   */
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

  /** Main's own end of a row, `ms` from now plus the grace: only for a card host that stopped answering. */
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

  /**
   * The card host holds rows under the pointer (`proposalsHeld`, when the hold starts and every 5 seconds of it): each
   * row it names, still up here and with a time, keeps Main's own end `remainingMs` (what it has left once let go)
   * plus the grace from now. What the host counts (`autoDismissMs`) is never written again for it; a host that stopped
   * answering holds nothing, and its rows end with the grace after their time.
   */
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

  /** The card host's time for a row ran out and it took the row down: it is gone here too. */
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

  /** The rows are down: the next ones go beside the focused window, and no move waits. */
  #unplace() {
    this.#placement = undefined;
    this.#cancelMove?.();
    this.#cancelMove = undefined;
  }

  /** The card host went away with the rows: they are not up any more (a later proposal shows anew). */
  proposalOverlayLost() {
    this.#unplace();
    for (const shown of this.#shown.values()) shown.cancelExpiry();
    this.#shown.clear();
    this.#lastSlot = undefined;
    this.#deps.arbiter.setProposalFloatVisible(false);
  }

  /** Every row leaves now (preempted, or a new epoch). */
  #clearProposals() {
    for (const shown of this.#shown.values()) shown.cancelExpiry();
    this.#shown.clear();
    this.#publishSlot();
  }

  #lastSlot: string | undefined;
  /** The window the rows were last written beside, while they are up. */
  #placement: { anchorRect: FileCardRect; targetWindowNumber: number } | undefined;
  /** A move of the rows to the window the focus went to, waiting for the focus to settle there. */
  #cancelMove: (() => void) | undefined;

  /** Writes the rows (and a discard's undo) beside the focused window, or takes them down. */
  /** Takes the whole block down (rows and undo), when anything of it is up. */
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
      ...(this.#placement ??= this.#focused()),
    };
    // The same rows in the same place are not written again (the undo's remaining time alone changes nothing).
    const key = JSON.stringify({ ...overlay, undoBanner: undo && { ...undo } });
    if (key === this.#lastSlot) return;
    this.#lastSlot = key;
    this.#deps.overlay.setProposalOverlay(overlay);
  }

  /** The card host reports the reader's action on a row (`proposalAction`). */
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

  /** Changes how a shown proposal reads (its Apply's state) and writes the slot. */
  /**
   * Changes how a shown proposal reads (its Apply's state) and how long it then stays while no one holds it
   * (`holdMs`; none: until Main takes it), and writes the rows.
   */
  #setState(
    mailKey: string,
    next:
      | { state: "applying" }
      | { state: "failed"; statusText: string }
      | { state: "created" },
    holdMs: number | undefined
  ) {
    const shown = this.#shown.get(mailKey);
    if (!shown) return;
    const { state: _state, statusText: _text, ...rest } = shown.item;
    shown.item = this.#worded({ ...rest, ...next });
    this.#holdFor(shown, holdMs);
    this.#publishSlot();
  }

  // -- The provider -------------------------------------------------------------------------

  /** Reads the draft into the memory-only preview (whose window the manager opens). */
  previewDraft(input: { workspaceId: string; draftId: string; draftRev?: number }) {
    return this.#preview.previewDraft(input);
  }

  async saveDraftLocal(input: {
    workspaceId: string;
    draftId: string;
    draftRev: number;
    suggestedFileName: string;
    burnAfterSave: boolean;
  }) {
    // Saved and burned, the manager ends that draft's preview (if it is still the one shown); its proposal leaves.
    const saved = await this.#preview.saveDraftLocal(input);
    if (saved.ok && input.burnAfterSave && saved.errorCode === undefined) {
      for (const shown of this.#shown.values())
        if (shown.item.draftId === input.draftId) this.#remove(shown.item.mailKey);
    }
    return saved;
  }

  /**
   * Discard: the manager ends that draft's preview now, before the server answers (offline too; the discard is sent
   * again later), and the 10-second undo stays in the rows alone. Nothing closes when the answer comes.
   */
  discardDraft(input: { workspaceId: string; draftId: string; draftRev: number }) {
    return this.#preview.discardDraft(input);
  }

  undoDiscardDraft(input: {
    workspaceId: string;
    draftId: string;
    rowGeneration: number;
  }) {
    return this.#preview.undoDiscardDraft(input);
  }

  /** The preview window closed: without Apply, the draft is discarded (with its undo). */
  previewWindowClosed() {
    void this.#preview.closeWithoutApply();
  }

  /** The preview window's Apply: once the Task is made, Comma's main window opens on it. */
  applyProposal(input: ApplyInput & { target: ProactiveApplyTarget }) {
    return this.#apply(input, "window").then((answer) =>
      answer.ok
        ? {
            ok: true,
            taskId: answer.taskId,
            conversationId: answer.conversationId,
            recovered: answer.recovered,
          }
        : { ok: false, errorCode: answer.errorCode }
    );
  }

  /**
   * Makes the Task. Its row, if one is up, shows it: applying, then failed (why), or made: from a row, the row says so
   * with Open for a moment; from the preview window, the row leaves and Comma's main window opens on the Task.
   *
   * A failure says whether this request certainly made no Task (`refused`): a check here refused it, or the API call
   * says it had no effect (`noEffect`, decided where the request is sent). It says nothing of earlier requests: the
   * draft's Task may already exist. Any other failure, an epoch that moved while it was under way included, may have
   * made the Task.
   */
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
          { state: "failed", statusText: labels.applyFailed(result.errorCode) },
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

  async dismissProposal(input: {
    workspaceId: string;
    mailKey: string;
    intentEpoch: string;
    draftId?: string | undefined;
  }) {
    if (!this.#isCurrentWorkspace(input.workspaceId)) return { ok: false };
    // Its row leaves at once, whatever the server answers.
    this.#remove(input.mailKey);
    if (input.draftId) this.#preview.applied(input.draftId);
    const epoch = this.#fence.epoch;
    const result = await this.#deps.api.dismiss(input, this.#signal());
    return { ok: result.ok && this.#fence.isCurrent(epoch) };
  }

  /** The owner's active drafts (handles, no text): to open one whose row left. */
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

  /**
   * Makes a draft's Task on this computer with the confirmation the local run domain just recorded. A failure keeps its
   * code only when this request certainly made no Task (an earlier one may have); otherwise it is `outcome_unknown`
   * (this request may have made the Task, and the station then starts it). One that threw may have been sent too.
   */
  #launchHere(launch: LocalRunLaunch): Promise<LocalRunAnswer> {
    return this.#apply(
      {
        workspaceId: launch.draft.workspaceId,
        mailKey: launch.draft.mailKey,
        lane: "R",
        draftId: launch.draft.draftId,
        draftRev: launch.draft.draftRev,
        intentEpoch: launch.draft.intentEpoch,
        target: {
          kind: "station",
          deviceId: launch.deviceId,
          runtime: launch.runtime,
          targetDir: launch.targetDir,
          actionGeneration: launch.actionGeneration,
        },
      },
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

  refreshLocalRun(input: LocalRunOrigin) {
    return this.#localRun.refreshLocalRun(input);
  }

  setLocalCliPreference(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      enabled: boolean;
      revision?: number | undefined;
    }
  ) {
    return this.#localRun.setLocalCliPreference(input);
  }

  pickTargetDirectory(input: LocalRunOrigin) {
    return this.#localRun.pickTargetDirectory(input);
  }

  saveLocalCliChoice(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      targetDir: string;
      revision: number;
    }
  ) {
    return this.#localRun.saveLocalCliChoice(input);
  }

  clearLocalCliChoice(input: LocalRunOrigin) {
    return this.#localRun.clearLocalCliChoice(input);
  }

  runOnThisMac(input: LocalRunRun) {
    return this.#localRun.runOnThisMac(input);
  }

  async localRun(): Promise<ProactiveLocalRunState> {
    return this.#localRun.state();
  }

  openExternalSource(input: { url: string }) {
    return this.#preview.openExternalSource(input);
  }

  async activePreview(): Promise<ProactiveDraftPreviewState> {
    return this.#preview.state();
  }

  close() {
    this.#revoke();
  }
}
