// Cross-space proactivity, lane F, in Main: the composition of the sensor, the hot file pool, the engine, the card
// host, the arbiter and governance, and the native-bridge provider Settings uses (`proactivity.*`).
//
// The baseline is that the person's own work is never interrupted: the card never takes focus or keys, every
// failure (a timeout, a budget, a missing permission, a slow disk) is silent, a card leaves as soon as its moment
// does (another window, tab or field, a cleared box, a word that takes the wish back), and Main never waits on the
// disk.
//
// One policy epoch guards everything in flight: any change of what is allowed (settings, pause, lock, sharing,
// account, workspace, exclusions, the sensor connection) moves it, aborts the in-flight cloud call, and a decision
// that started under an older epoch neither sends nor shows anything.
import {
  offProactivityState,
  PROACTIVITY_MAX_BLOCKED_APPS,
  PROACTIVITY_MAX_BLOCKED_WINDOW_PATTERNS,
  type ProactivitySettings,
  type ProactivityState,
} from "@comma/native-bridge";

import type { MainClock } from "../clock";
import {
  ActiveProposalArbiter,
  isPersistedGovernance,
  ProactivityGovernance,
  ProactivityTelemetry,
  type DismissKey,
  type PersistedGovernance,
} from "./arbiter-and-governance";
import type {
  FileCardHostEvent,
  FileCardPlacement,
  FileCardShow,
  ProactiveProposalsShow,
  ProposalActionEvent,
  ProposalClosedEvent,
  ProposalsHeldEvent,
} from "./file-card-host-bridge";
import {
  isThumbnailCandidate,
  type SpotlightProbe,
  type StatProbe,
  type ThumbnailProbe,
} from "./file-probes";
import { fileMatchesTargets, parseFileMention } from "./file-target";
import { HotFilePool, type HotFileSource } from "./hot-file-pool";
import {
  LaneFEngine,
  T1_BUDGET_MS,
  type FileDecidePort,
  type LaneFDecision,
} from "./lane-f-engine";
import { proactivityLabels, type ProactivityLabels } from "./proactivity-labels";
import {
  DEFAULT_PASTE_ADAPTERS,
  SafePaster,
  verifiedPasteAdapter,
  type PasteAdapter,
  type PasteSensor,
  type ShownCardBinding,
} from "./safe-paste-and-toctou";
import {
  ALLOWED_COMPOSER_BUNDLE_IDS,
  anchorVetoed,
  BROWSER_BUNDLE_IDS,
  BULK_PASTE_CHARS,
  ContextTracker,
  hasHardRefusal,
  hardVeto,
  inputTextHash,
  laneFEntry,
  looksLikeBulkPaste,
  MAIL_BUNDLE_IDS,
  MAX_TEXT_CHARS,
  MIN_TEXT_CHARS,
  peerHash,
  scopeKey,
  stableTextDelayMs,
  windowExcluded,
  type DeviceEnvironment,
} from "./scope-and-veto";
import {
  SENSOR_MAX_LINE_BYTES,
  type SensorEvents,
  type SensorSession,
} from "./sensor-bridge";
import type { MainToSensor, SensorFocus, SensorToMain } from "./sensor-protocol";
import { WorkingSet } from "./working-set";
import type { PrewarmedFile } from "./spotlight-prewarm";
import type { AnchorObservation } from "./anchor-trigger";

/** The epochs a file event arrived under; null when it arrived while nothing may enter the pool. */
type AdmissionStamp = { authEpoch: number; policyEpoch: number } | null;

export interface ProactivityProvider {
  state(input: void): Promise<ProactivityState>;
  unmuteApp(input: { bundleId: string }): Promise<{ ok: boolean }>;
  resetCooldowns(input: Record<string, never>): Promise<{ ok: boolean }>;
  openAccessibilityPermission(
    input: Record<string, never>
  ): Promise<{ opened: boolean }>;
  previewFileCard(input: {
    variant: "image" | "file";
    allowAutoPaste: boolean;
    anchorRect?: FileCardShow["anchorRect"] | undefined;
  }): Promise<{ shown: boolean }>;
  pickExcludedApp(
    input: Record<string, never>
  ): Promise<{ bundleId: string; appName: string } | null>;
  setPaused(input: {
    paused: boolean;
  }): Promise<{ ok: boolean; pausedByUser: boolean }>;
}

/**
 * Lanes T and R's view of the sensor (tr-orchestrator.ts): where the person is (the focused window and, when no
 * privacy veto applies, the anchor URL the sensor read), that the clipboard changed, and whether the sensor runs.
 */
export interface AnchorObserver {
  focus(observation: AnchorObservation): void;
  /** A window's frame changed while it was tracked for the rows (optional). */
  windowMoved?(windowId: number, frame: NonNullable<AnchorObservation["frame"]>): void;
  /** A privacy veto: a locked, inactive or shared screen, or a focus a privacy veto covers (`anchorVetoed`). */
  privacyVeto(): void;
  clipboard(): void;
  sensorRunning(running: boolean): void;
}

/** What the app gets while Proactivity cannot run here or the server's flag is off: the off state, and every action refused. */
export const unavailableProactivityProvider: ProactivityProvider = {
  state: async () => offProactivityState,
  unmuteApp: async () => ({ ok: false }),
  resetCooldowns: async () => ({ ok: false }),
  openAccessibilityPermission: async () => ({ opened: false }),
  pickExcludedApp: async () => null,
  setPaused: async () => ({ ok: false, pausedByUser: false }),
  previewFileCard: async () => ({ shown: false }),
};

/**
 * The one gate between the app (the native bridge's `proactivity.*`) and the service: each call goes to `live` only
 * while the server's flag is on for the account (`featureEnabled`), else to `unavailableProactivityProvider`, so
 * nothing the app does while it is off reads or changes anything (mutes, pause, cooldowns, a preview, a permission).
 */
export function gatedProactivityProvider(
  live: (ProactivityProvider & { readonly featureEnabled: boolean }) | undefined
): ProactivityProvider {
  const gate = <K extends keyof ProactivityProvider>(key: K): ProactivityProvider[K] =>
    ((input: Parameters<ProactivityProvider[K]>[0]) => {
      const provider: ProactivityProvider = live?.featureEnabled
        ? live
        : unavailableProactivityProvider;
      return Reflect.apply(provider[key], provider, [input]) as ReturnType<
        ProactivityProvider[K]
      >;
    }) as ProactivityProvider[K];
  return {
    state: gate("state"),
    unmuteApp: gate("unmuteApp"),
    resetCooldowns: gate("resetCooldowns"),
    openAccessibilityPermission: gate("openAccessibilityPermission"),
    pickExcludedApp: gate("pickExcludedApp"),
    setPaused: gate("setPaused"),
    previewFileCard: gate("previewFileCard"),
  };
}

/** A running sensor as the service sees it (`SensorProcess` in production). */
export interface SensorHandle {
  start(): Promise<void>;
  stop(): Promise<void>;
  readonly session: Pick<SensorSession, "send" | "request"> | undefined;
}

/** The card host as the service sees it (`FileCardHostBridge` in production). */
export interface FileCardHostLike {
  show(card: Omit<FileCardShow, "type">, options?: { deadlineMonoMs?: number }): void;
  reposition(
    cardId: string,
    anchorRect: FileCardShow["anchorRect"],
    placement?: FileCardPlacement
  ): void;
  updateMode(cardId: string, primaryActionLabel: string, notice: string): void;
  hide(cardId: string, options?: { immediate?: boolean }): void;
  showProposals(proposals: Omit<ProactiveProposalsShow, "type">): void;
  repositionProposals(
    anchorRect: FileCardShow["anchorRect"],
    targetWindowNumber: number
  ): void;
  hideProposals(options?: { immediate?: boolean }): void;
  quit(): void;
}

/** Lanes R and T's end of the card host (tr-orchestrator.ts): the reader's actions on a row, and rows gone with it. */
export interface ProposalOverlayListener {
  action(event: ProposalActionEvent): void;
  /** A row's time ran out on the card host, which took it down. */
  closed?(event: ProposalClosedEvent): void;
  /** The pointer holds rows on the card host (their time left once let go). */
  held?(event: ProposalsHeldEvent): void;
  /** The host went away with the rows it showed. */
  lost(): void;
}

export interface ProactivityServiceDeps {
  clock: MainClock;
  homeDirectory: string;
  tmpDirectories?: readonly string[];
  createSensor: (
    events: SensorEvents,
    onFailure: (reason: "launch_failed" | "hello_timeout") => void
  ) => SensorHandle;
  createCardHost: (onEvent: (event: FileCardHostEvent) => void) => FileCardHostLike;
  statProbe: StatProbe;
  spotlight: SpotlightProbe;
  thumbnail: ThumbnailProbe;
  /** The canonical path (links resolved), or null when it cannot be resolved in 30 ms. Identity by default. */
  realpath?: (path: string) => Promise<string | null>;
  fileDecide?: FileDecidePort | undefined;
  /** Starts the directory watchers; returns their stop. */
  watchFiles?: (
    onFile: (path: string, source: HotFileSource, stamp: AdmissionStamp) => void,
    stamp: () => AdmissionStamp
  ) => (() => void) & { reset?(): void };
  /**
   * Reads Spotlight's record of the files used lately once (`spotlight-prewarm.ts`), in the background, when the
   * service asks (`#prewarmIfDue`): `onFile` gets each file once, one after another, and is awaited. `stop` ends it;
   * `done` settles when it has ended, stopped or not.
   */
  prewarmFiles?: (onFile: (file: PrewarmedFile) => Promise<void>) => {
    stop: () => void;
    done: Promise<void>;
  };
  /** Asks macOS for the Computer Use helper's Accessibility grant only (never Screen Recording). */
  openAccessibilityPermission: () => Promise<boolean>;
  /** The macOS app chooser for Settings' excluded apps. */
  pickApp?: () => Promise<{ bundleId: string; appName: string } | null>;
  /** Copies a file for the card's Copy when the sensor cannot (Electron's clipboard). */
  copyFileFallback?: (path: string) => Promise<boolean>;
  publish: (state: ProactivityState) => void;
  /** Device-level budgets and mute ends kept across restarts (no paths, no text). */
  governanceStore?: {
    load(): Promise<unknown>;
    save(state: PersistedGovernance): void;
  };
  appearance?: () => FileCardShow["appearance"];
  labels?: () => ProactivityLabels;
  pasteAdapters?: readonly PasteAdapter[];
  /** Where Settings' preview goes when the page gives no box: inside the focused Comma window. */
  previewAnchor?: () => FileCardShow["anchorRect"] | undefined;
  /** A 144-pixel sample image (PNG, base64) made in memory for the preview's image card. */
  sampleThumbnail?: () => string | null;
}

/**
 * The Mac's state until this sensor connection reports it: as if locked, so nothing of a frame is read or kept and
 * nothing is admitted, sent or shown. Not screen sharing, so Settings does not flash a share pause at start.
 */
const ENVIRONMENT_UNREPORTED: DeviceEnvironment = {
  locked: true,
  sessionActive: false,
  screenSharing: false,
};

/** How many times Main starts a sensor that went away before it stays in `error`. */
const MAX_SENSOR_RESTARTS = 3;
const SENSOR_RESTART_DELAY_MS = 5_000;
/** A sensor that stayed connected this long has its restart count cleared. */
export const SENSOR_STABLE_MS = 30_000;
/** A suggestion leaves by itself after this long without the pointer on it (the host times it). */
export const CARD_AUTO_DISMISS_MS = 10_000;
/**
 * The same file shown again in the same window this soon after the card that was charged for it is the same
 * interruption (a one-off failed read withdrew it, or it timed out while the person kept writing): it costs no daily
 * budget. Measured from that charged card, so an endless run of re-shows is not free.
 */
export const REPEAT_SHOW_FREE_MS = 60_000;
/** Charged cards remembered for REPEAT_SHOW_FREE_MS at most, this many at most (the oldest go first). */
const MAX_CHARGED_REMEMBERED = 64;
/** Settings' preview card does the same after this long. */
export const PREVIEW_AUTO_DISMISS_MS = 8_000;
/** How long Main waits for the host to say a card is on screen before it lets the card go. */
export const SHOWN_RECEIPT_TIMEOUT_MS = 1_500;

interface VisibleCard {
  binding: ShownCardBinding;
  via: Extract<LaneFDecision, { kind: "show" }>["via"];
  dismissKey: DismissKey;
  appName: string;
  mode: "attach" | "copy_or_drag";
  /** Only the Settings preview: never pasted, copied or counted. */
  preview: boolean;
  thumbnail: string | null;
  /** The host said it is on screen; until then it costs no budget. */
  shown: boolean;
  /** When the text settled and when its last key came, for the honest latencies. */
  settledAtMs: number;
  deadlineMonoMs?: number | undefined;
  lastKeyAtMs: number;
  anchorRect: FileCardShow["anchorRect"];
  placement?: FileCardPlacement | undefined;
  cancelTimer?: (() => void) | undefined;
}

/** The ranker's own pool (`#recallPool`): at most this many files (a 500-path warm-up and the documents in front). */
export const RECALL_POOL_MAX_ENTRIES = 800;
export const RECALL_POOL_MAX_BYTES = 1024 * 1024;

/**
 * Folders whose files macOS asks the person about before an app reads one: Desktop, Documents, iCloud Drive and other
 * volumes. Downloads is no such folder here: Main already reads it (`file-intent-watchers.ts`).
 */
export function inAskingFolder(path: string, homeDirectory: string) {
  return [
    `${homeDirectory}/Desktop/`,
    `${homeDirectory}/Documents/`,
    `${homeDirectory}/Library/Mobile Documents/`,
    "/Volumes/",
  ].some((folder) => path.startsWith(folder));
}

export class ProactivityService implements ProactivityProvider {
  readonly #deps: ProactivityServiceDeps;
  readonly #clock: MainClock;
  readonly #pool: HotFilePool;
  /**
   * Files only the ranker (T1) reads: a window's document in any app that is no composer, and Spotlight's 30-day
   * record. Kept apart so that `#pool`, which the local (T0) answer reads, holds what it always held.
   */
  readonly #recallPool: HotFilePool;
  readonly #governance: ProactivityGovernance;
  readonly #telemetry: ProactivityTelemetry;
  readonly #engine: LaneFEngine;
  /** What was in front lately (memory only; cleared with the pool). */
  readonly #workingSet: WorkingSet;
  readonly #arbiter: ActiveProposalArbiter;
  readonly #tracker = new ContextTracker();
  readonly #adapters: readonly PasteAdapter[];
  readonly #realpath: (path: string) => Promise<string | null>;
  #settings: ProactivitySettings | undefined;
  /** The server's Proactivity flag for the signed-in account; see `setFeatureEnabled`. Off until it says so. */
  #featureEnabled = false;
  /** Each charged card's file and window (with the account) → when it was charged, kept for REPEAT_SHOW_FREE_MS. */
  readonly #charged = new Map<string, number>();
  #paused = false;
  #anchorObserver: AnchorObserver | undefined;
  #proposalListener: ProposalOverlayListener | undefined;
  /** Lanes R and T's rows are up in the card host. */
  #proposalsUp = false;
  /** The window the rows sit beside (tracked by the sensor while they are up), and where it was. */
  #proposalWindow: number | undefined;
  #proposalRect: FileCardShow["anchorRect"] | undefined;
  #sensor: SensorHandle | undefined;
  #cardHost: FileCardHostLike | undefined;
  #stopWatchers: ((() => void) & { reset?(): void }) | undefined;
  /**
   * Spotlight's warm-up is due: at start, and again whenever the pool only the ranker reads is emptied or a batch
   * missed files (`#prewarmIfDue`).
   */
  #prewarmDue = true;
  /** The warm-up batch running, bound to the account it started under. At most one at a time. */
  #prewarm: { authEpoch: number; missed: boolean; stop: () => void } | undefined;
  #status: ProactivityState["sensorStatus"] = "off";
  #accessibilityGranted = false;
  #environment: DeviceEnvironment = ENVIRONMENT_UNREPORTED;
  #lastFocus: SensorFocus | undefined;
  #lastText = "";
  #lastChangeAtMs = 0;
  /** The context epoch whose text held a bulk paste or an existing long draft: it stays on this Mac. */
  #localOnlyEpoch = -1;
  #clipboardChangeCount: number | null = null;
  #cancelDebounce: (() => void) | undefined;
  #card: VisibleCard | undefined;
  #cardSeq = 0;
  #restarts = 0;
  #cancelRestart: (() => void) | undefined;
  #cancelStable: (() => void) | undefined;
  #pasteInFlight = false;
  #policyEpoch = 0;
  /** The latest sensor lifecycle sync; see `#syncSensorLifecycle`. */
  #lifecycleSeq = 0;
  readonly #governanceReady: Promise<void>;
  /** The latest focus passed every hard veto (geometry included); false until one does. */
  #latestFocusEligible = false;
  /** The one decision slot: a decision runs only while its sequence number is current. */
  #decisionSeq = 0;
  #decisionAbort = new AbortController();
  /** The latest frame of the focused box, which a decision in flight shows its card at. */
  #latestAnchor: FileCardShow["anchorRect"] | undefined;
  #identity: { sessionId: string | undefined; workspaceId: string | undefined } = {
    sessionId: undefined,
    workspaceId: undefined,
  };

  constructor(deps: ProactivityServiceDeps) {
    this.#deps = deps;
    this.#clock = deps.clock;
    this.#realpath = deps.realpath ?? (async (path) => path);
    this.#pool = new HotFilePool({
      clock: deps.clock,
      homeDirectory: deps.homeDirectory,
      tmpDirectories: deps.tmpDirectories ?? [],
    });
    this.#recallPool = new HotFilePool({
      clock: deps.clock,
      homeDirectory: deps.homeDirectory,
      tmpDirectories: deps.tmpDirectories ?? [],
      maxEntries: RECALL_POOL_MAX_ENTRIES,
      maxBytes: RECALL_POOL_MAX_BYTES,
    });
    this.#governance = new ProactivityGovernance(deps.clock, (state) =>
      deps.governanceStore?.save(state)
    );
    // Decisions wait for this, so a device already at its daily limit cannot show once more before the file is read.
    this.#governanceReady = (deps.governanceStore?.load() ?? Promise.resolve(undefined))
      .then((state) => {
        if (isPersistedGovernance(state)) {
          this.#governance.restore(state);
          this.#publish();
        }
      })
      .catch(() => undefined);
    this.#telemetry = new ProactivityTelemetry(deps.clock);
    this.#workingSet = new WorkingSet(deps.clock);
    this.#engine = new LaneFEngine({
      clock: deps.clock,
      pool: this.#pool,
      recallPool: this.#recallPool,
      statProbe: deps.statProbe,
      spotlight: deps.spotlight,
      fileDecide: deps.fileDecide,
      governance: this.#governance,
      telemetry: this.#telemetry,
      homeDirectory: deps.homeDirectory,
      realpath: this.#realpath,
      workingSet: this.#workingSet,
    });
    this.#arbiter = new ActiveProposalArbiter({
      hideFileCard: () => this.#hideCard("explicit_surface", { immediate: true }),
    });
    this.#adapters = deps.pasteAdapters ?? DEFAULT_PASTE_ADAPTERS;
  }

  // -- Policy ---------------------------------------------------------------------------

  /** Something that decides what is allowed changed: nothing started before it may send or show. */
  #invalidate() {
    this.#policyEpoch++;
    this.#cancelInFlightDecision();
  }

  /**
   * Ends the decision in flight or waiting for the text to settle: its sequence number is no longer current, its
   * cloud request is aborted, and it neither sends nor shows anything. Every change that may alter eligibility, the
   * target or the person's intent calls this (focus, text, dismiss, accept, hide, policy).
   */
  #cancelInFlightDecision() {
    this.#decisionSeq++;
    this.#decisionAbort.abort();
    this.#decisionAbort = new AbortController();
    this.#cancelPending();
  }

  /** Lane F may read, decide and show now. */
  #policyAllows() {
    const settings = this.#settings;
    return (
      this.#featureEnabled &&
      !!settings?.sensorEnabled &&
      (settings.fileLocalMatchEnabled || settings.fileCloudRankEnabled) &&
      !this.#paused &&
      !!this.#sensor &&
      this.#accessibilityGranted &&
      !!this.#identity.sessionId &&
      !this.#environment.locked &&
      this.#environment.sessionActive &&
      !this.#environment.screenSharing &&
      sensorConfigFits(settings)
    );
  }

  /**
   * The one check before every side effect (a T1 request leaving, a card going up): nothing that decides what is
   * allowed moved since `epoch`, the policy allows lane F, and the latest focus is still eligible.
   */
  #isEligibleForSideEffect(epoch: number) {
    return (
      epoch === this.#policyEpoch && this.#policyAllows() && this.#latestFocusEligible
    );
  }

  /** The current card's place is now excluded by the person's settings. */
  #cardExcluded() {
    const card = this.#card;
    if (!card || card.preview) return false;
    const settings = this.#settings;
    if (!settings) return true;
    if (settings.blockedAppBundleIds.includes(card.binding.appBundleId)) return true;
    const title = card.binding.focusAtShow.window?.title ?? "";
    return settings.blockedWindowPatterns.some((pattern) =>
      windowExcluded(pattern, title)
    );
  }

  // -- Settings and lifetime ----------------------------------------------------------

  /** Applies Settings › Proactivity. Turning the sensor off ends it and forgets everything within 500 ms. */
  async applySettings(settings: ProactivitySettings) {
    const previous = this.#settings;
    this.#settings = settings;
    if (JSON.stringify(previous) !== JSON.stringify(settings)) this.#invalidate();
    if (!this.#policyAllows() || this.#cardExcluded())
      this.#hideCard("settings_changed", { immediate: true });
    const wasRunning = this.#sensor !== undefined;
    await this.#syncSensorLifecycle();
    if (
      wasRunning &&
      this.#sensor &&
      JSON.stringify([
        previous?.blockedAppBundleIds,
        previous?.blockedWindowPatterns,
      ]) !==
        JSON.stringify([settings.blockedAppBundleIds, settings.blockedWindowPatterns])
    )
      this.#configureSensor();
    this.#publish();
    this.#prewarmIfDue();
  }

  /**
   * The one place the sensor is started or stopped (settings, pause, restart after a crash): it runs only while
   * turned on, not paused, and with exclusions it can take whole. Exclusions that do not fit (over the limits, or a
   * configure line it cannot read) stop it and keep the status `error`, never sending part of them.
   */
  async #syncSensorLifecycle() {
    // Only the latest call may commit a state: one that waited on a stop while a newer one ran writes nothing.
    const seq = ++this.#lifecycleSeq;
    const settings = this.#settings;
    if (!this.#featureEnabled || !settings?.sensorEnabled || this.#paused) {
      if (this.#sensor) await this.#stop({ keepPause: true });
      else this.#status = "off";
      return;
    }
    if (!sensorConfigFits(settings)) {
      if (this.#sensor) await this.#stop({ keepPause: true });
      if (seq !== this.#lifecycleSeq) return;
      this.#status = "error";
      this.#publish();
      return;
    }
    if (!this.#sensor) await this.#start();
  }

  /**
   * The server's Proactivity feature flag for the signed-in account (`proactivityEnabled` of the client core's
   * workspace list). While it is off, nothing of Proactivity runs whatever Settings say: no sensor process and no
   * card host, turning it off stops what runs, and the app sees only the off state. The app's own actions are refused
   * before they reach the service (`gatedProactivityProvider`). Turned on, Settings decide.
   */
  async setFeatureEnabled(enabled: boolean) {
    if (enabled === this.#featureEnabled) return;
    this.#featureEnabled = enabled;
    this.#invalidate();
    if (!enabled) {
      this.#hideCard("feature_off", { immediate: true });
      // Lanes T and R's rows go with the card host, at once.
      if (this.#proposalsUp) this.hideProposals({ immediate: true });
      this.#cardHost?.quit();
      this.#cardHost = undefined;
    }
    await this.#syncSensorLifecycle();
    this.#publish();
    this.#prewarmIfDue();
  }

  /** Whether the server's Proactivity flag is on for the account (see `setFeatureEnabled`). */
  get featureEnabled() {
    return this.#featureEnabled;
  }

  /** REQ-ARCH-03: another account or workspace. Drops the pool, in-flight decisions, the card and every dismissal. */
  authorizationChanged() {
    this.#invalidate();
    // Partial downloads seen under the old account never finish into the new one's T0.
    this.#stopWatchers?.reset?.();
    this.#hideCard("auth_changed", { immediate: true });
    this.#governance.bumpAuthEpoch();
    this.#pool.clear();
    this.#recallPool.clear();
    this.#cutPrewarm();
    this.#workingSet.clear();
    this.#engine.reset();
    this.#tracker.reset();
    this.#lastFocus = undefined;
    this.#lastText = "";
    this.#publish();
    this.#prewarmIfDue();
  }

  /** The signed-in account (its session id) and workspace; any change is a new authorization epoch. */
  setAuthorization(identity: {
    sessionId: string | undefined;
    workspaceId: string | undefined;
  }) {
    const changed =
      identity.sessionId !== this.#identity.sessionId ||
      identity.workspaceId !== this.#identity.workspaceId;
    this.#identity = identity;
    if (changed) this.authorizationChanged();
  }

  /** The workspace the T1 call is metered in. */
  get workspaceId() {
    return this.#identity.workspaceId;
  }

  /** An explicit surface (AirDrop, an active Computer Use run) became active or idle. */
  setExplicitSurface(surface: string, active: boolean) {
    this.#arbiter.setExplicit(surface, active);
  }

  /** The one arbiter of lane F and lanes R and T's proposal rows (REQ-GOV-01). */
  get arbiter() {
    return this.#arbiter;
  }

  /** Lanes R and T's rows, beside the focused window, in the card host lane F's card uses (one at a time each). */
  showProposals(proposals: Omit<ProactiveProposalsShow, "type">) {
    this.#proposalsUp = true;
    this.#proposalRect = proposals.anchorRect;
    this.#trackWindow(
      proposals.targetWindowNumber > 0 ? proposals.targetWindowNumber : undefined
    );
    this.#host().showProposals({
      ...proposals,
      appearance: this.#deps.appearance?.() ?? proposals.appearance,
    });
  }

  hideProposals({ immediate = false }: { immediate?: boolean } = {}) {
    if (!this.#proposalsUp) return;
    this.#proposalsUp = false;
    this.#trackWindow(undefined);
    this.#cardHost?.hideProposals({ immediate });
  }

  /** The sensor follows the rows' window while they are up (one window at a time), and stops with them. */
  #trackWindow(windowId: number | undefined) {
    if (windowId === this.#proposalWindow) return;
    this.#proposalWindow = windowId;
    this.#sensor?.session?.send(
      windowId === undefined
        ? { type: "untrack_window" }
        : { type: "track_window", windowId }
    );
  }

  /**
   * The rows' window moved or was resized (a drag, as it happens): the rows move with it, geometry only; nothing of
   * their content or their showing changes. Lanes R and T hear it too, for the next rows they write.
   */
  #onWindowGeometry(message: Extract<SensorToMain, { type: "window_geometry" }>) {
    if (!message.frame) return;
    this.#anchorObserver?.windowMoved?.(message.windowId, message.frame);
    if (!this.#proposalsUp || message.windowId !== this.#proposalWindow) return;
    const rect = this.#proposalRect;
    if (
      rect &&
      rect.x === message.frame.x &&
      rect.y === message.frame.y &&
      rect.width === message.frame.width &&
      rect.height === message.frame.height
    )
      return;
    this.#proposalRect = message.frame;
    this.#cardHost?.repositionProposals(message.frame, message.windowId);
  }

  /** Lanes R and T hear the reader's actions on their rows through this (one listener). */
  setProposalListener(listener: ProposalOverlayListener | undefined) {
    this.#proposalListener = listener;
  }

  /** Lanes T and R follow the sensor through this (one observer). */
  setAnchorObserver(observer: AnchorObserver | undefined) {
    this.#anchorObserver = observer;
    observer?.sensorRunning(
      this.#status !== "off" && this.#status !== "starting" && this.#status !== "error"
    );
  }

  async close() {
    await this.#stop({ keepPause: false });
  }

  async #start() {
    this.#environment = ENVIRONMENT_UNREPORTED;
    this.#status = "starting";
    this.#publish();
    const sensor = this.#deps.createSensor(this.#sensorEvents(), () => {
      if (this.#sensor !== sensor) return;
      // The sensor never came: nothing is watched for it either.
      this.#stopWatchers?.();
      this.#stopWatchers = undefined;
      this.#status = "error";
      this.#publish();
    });
    this.#sensor = sensor;
    this.#stopWatchers = this.#deps.watchFiles?.(
      (path, source, stamp) => void this.#admit(path, source, source, stamp),
      () => this.#admissionStamp()
    );
    try {
      await sensor.start();
    } catch {
      if (this.#sensor === sensor) {
        this.#stopWatchers?.();
        this.#stopWatchers = undefined;
        this.#status = "error";
        this.#publish();
      }
    }
  }

  async #stop({ keepPause }: { keepPause: boolean }) {
    this.#invalidate();
    this.#cancelRestart?.();
    this.#cancelRestart = undefined;
    this.#cancelStable?.();
    this.#cancelStable = undefined;
    this.#hideCard("sensor_off", { immediate: true });
    this.#cardHost?.quit();
    this.#cardHost = undefined;
    this.#proposalsUp = false;
    this.#proposalWindow = undefined;
    this.#stopWatchers?.();
    this.#stopWatchers = undefined;
    const sensor = this.#sensor;
    this.#sensor = undefined;
    this.#governance.bumpAuthEpoch();
    this.#pool.clear();
    this.#recallPool.clear();
    this.#cutPrewarm();
    this.#workingSet.clear();
    this.#engine.reset();
    this.#tracker.reset();
    this.#lastFocus = undefined;
    this.#lastText = "";
    this.#clipboardChangeCount = null;
    this.#environment = ENVIRONMENT_UNREPORTED;
    this.#status = "off";
    this.#restarts = 0;
    if (!keepPause) this.#paused = false;
    this.#anchorObserver?.sensorRunning(false);
    this.#publish();
    await sensor?.stop();
  }

  #sensorEvents(): SensorEvents {
    return {
      hello: (message) => {
        if (this.#accessibilityGranted !== message.accessibilityGranted)
          this.#invalidate();
        this.#accessibilityGranted = message.accessibilityGranted;
        this.#status = this.#runningStatus();
        this.#configureSensor();
        this.#anchorObserver?.sensorRunning(true);
        // Only a sensor that stays up clears the restart count, so a sensor that dies at once cannot restart forever.
        const sensor = this.#sensor;
        this.#cancelStable?.();
        this.#cancelStable = this.#clock.setTimer(SENSOR_STABLE_MS, () => {
          if (this.#sensor === sensor && sensor?.session) this.#restarts = 0;
        });
        this.#publish();
        this.#prewarmIfDue();
      },
      focus: (focus) => this.#onFocus(focus),
      focusMoved: (message) => this.#onFocusMoved(message.focusChangeEpoch),
      clipboard: (message) => this.#onClipboard(message),
      environment: (message) => this.#onEnvironment(message),
      windowGeometry: (message) => this.#onWindowGeometry(message),
      closed: () => this.#onSensorClosed(),
    };
  }

  #onSensorClosed() {
    const sensor = this.#sensor;
    if (!sensor || !this.#settings?.sensorEnabled) return;
    // If disconnect interrupted a pending debounce before it evaluated, clear eligibility dedupe so reconnecting
    // with the same focus and text still evaluates once; completed/abstained frames stay deduped while full focus
    // identity (including sensor focusChangeEpoch) matches (a restarted sensor resetting focusChangeEpoch to 0 is
    // treated as a new focus identity by ContextTracker).
    const hadPendingDebounce = this.#cancelDebounce !== undefined;
    this.#invalidate();
    if (hadPendingDebounce) this.#latestFocusEligible = false;
    this.#environment = ENVIRONMENT_UNREPORTED;
    this.#cancelStable?.();
    this.#cancelStable = undefined;
    this.#hideCard("sensor_closed", { immediate: true });
    this.#anchorObserver?.sensorRunning(false);
    this.#status = "error";
    this.#publish();
    if (this.#restarts >= MAX_SENSOR_RESTARTS) return;
    this.#restarts++;
    this.#cancelRestart = this.#clock.setTimer(SENSOR_RESTART_DELAY_MS, () => {
      if (this.#sensor !== sensor || !this.#settings?.sensorEnabled || this.#paused)
        return;
      void sensor
        .stop()
        .then(() => {
          if (this.#sensor !== sensor) return;
          this.#sensor = undefined;
          this.#stopWatchers?.();
          this.#stopWatchers = undefined;
          return this.#syncSensorLifecycle();
        })
        .catch(() => undefined);
    });
  }

  #runningStatus(): ProactivityState["sensorStatus"] {
    if (!this.#accessibilityGranted) return "permission_required";
    if (this.#environment.screenSharing) return "paused_screen_share";
    return "running";
  }

  #configureSensor() {
    if (this.#settings) this.#sensor?.session?.send(configureMessage(this.#settings));
  }

  // -- Sensor events -------------------------------------------------------------------

  #onEnvironment(message: Extract<SensorToMain, { type: "environment" }>) {
    const next = {
      locked: message.locked,
      sessionActive: message.sessionActive,
      screenSharing: message.screenSharing,
    };
    const changed =
      JSON.stringify(next) !== JSON.stringify(this.#environment) ||
      message.accessibilityGranted !== this.#accessibilityGranted;
    this.#environment = next;
    this.#accessibilityGranted = message.accessibilityGranted;
    this.#arbiter.setExplicit("computer_use", message.computerUseActive);
    if (next.locked || !next.sessionActive || next.screenSharing)
      this.#anchorObserver?.privacyVeto();
    if (changed) this.#invalidate();
    if (!this.#policyAllows()) this.#hideCard("environment", { immediate: true });
    if (this.#status !== "off" && this.#status !== "starting")
      this.#status = this.#runningStatus();
    this.#publish();
    this.#prewarmIfDue();
  }

  #onClipboard(message: Extract<SensorToMain, { type: "clipboard" }>) {
    if (
      this.#clipboardChangeCount !== null &&
      this.#clipboardChangeCount !== message.changeCount
    )
      this.#anchorObserver?.clipboard();
    this.#clipboardChangeCount = message.changeCount;
    const stamp = this.#admissionStamp();
    const edge = this.#lastFocus?.app?.bundleId;
    for (const path of message.filePaths)
      void this.#admit(path, "clipboard_file_url", edge, stamp);
  }

  /**
   * Taken when a file event arrives, before any probe: the epochs it belongs to, or null when nothing may enter the
   * pool now (locked, shared, paused, signed out, sensor off).
   */
  #admissionStamp(): AdmissionStamp {
    if (!this.#policyAllows()) return null;
    return { authEpoch: this.#governance.authEpoch, policyEpoch: this.#policyEpoch };
  }

  /**
   * Admits a file by where it really is (a link is followed before the exclusions apply), only while the epochs it
   * arrived under still hold: an event from before an account or workspace switch never reaches the new pool.
   */
  async #admit(
    path: string,
    source: HotFileSource,
    edge: string | undefined,
    stamp: AdmissionStamp,
    {
      recallOnly = false,
      ...dates
    }: {
      openedAtMs?: number | undefined;
      modifiedAtMs?: number | undefined;
      /** Into the pool only the ranker reads (`#recallPool`). */
      recallOnly?: boolean;
    } = {}
  ): Promise<"offered" | "unresolved" | "dropped"> {
    if (!stamp) return "dropped";
    const canonical = await this.#realpath(path);
    if (
      stamp.policyEpoch !== this.#policyEpoch ||
      stamp.authEpoch !== this.#governance.authEpoch ||
      !this.#policyAllows()
    )
      return "dropped";
    if (!canonical) return "unresolved";
    (recallOnly ? this.#recallPool : this.#pool).admit({
      path: canonical,
      source,
      sourceEdge: edge,
      ...dates,
    });
    if (source === "ax_document")
      this.#workingSet.observeFront({ kind: "file", key: canonical }, edge ?? null);
    if (source === "clipboard_file_url") this.#workingSet.noteClipboard(canonical);
    return "offered";
  }

  /**
   * Starts Spotlight's warm-up when one is due and files may enter the pool now (`#admissionStamp`). Called wherever
   * the policy may have come to allow it (the sensor's hello, settings, the account, the environment, the feature
   * flag) and when a batch ends, stopped or not. At most one batch runs; it is bound to the account it started under
   * and stops at a switch. Each file enters under the stamp of its own moment, as a watcher's event does, into the
   * pool only the ranker reads. A batch that missed a file for the policy, or was stopped, leaves the warm-up due.
   */
  #prewarmIfDue() {
    const start = this.#deps.prewarmFiles;
    if (!start || !this.#prewarmDue || this.#prewarm) return;
    const begun = this.#admissionStamp();
    if (!begun) return;
    this.#prewarmDue = false;
    const batch = { authEpoch: begun.authEpoch, missed: false, stop: () => {} };
    this.#prewarm = batch;
    const admit = async (file: PrewarmedFile) => {
      const dates = { openedAtMs: file.openedAtMs, modifiedAtMs: file.modifiedAtMs };
      // A focus leaving an eligible box moves the policy epoch while the policy still allows: one more try.
      for (let tries = 0; tries < 2; tries++) {
        if (batch.authEpoch !== this.#governance.authEpoch) {
          batch.missed = true;
          batch.stop();
          return;
        }
        const outcome = await this.#admit(
          file.path,
          "spotlight_recent",
          "spotlight_recent",
          this.#admissionStamp(),
          { ...dates, recallOnly: true }
        );
        if (outcome !== "dropped") return;
        if (!this.#policyAllows()) break;
      }
      batch.missed = true;
    };
    const running = start(admit);
    batch.stop = running.stop;
    void running.done
      .catch(() => undefined)
      .then(() => {
        if (this.#prewarm !== batch) return;
        this.#prewarm = undefined;
        if (batch.missed) this.#prewarmDue = true;
        this.#prewarmIfDue();
      });
  }

  /** The pool only the ranker reads was emptied: the batch running stops, and the warm-up is due again. */
  #cutPrewarm() {
    this.#prewarmDue = true;
    if (!this.#prewarm) return;
    this.#prewarm.missed = true;
    this.#prewarm.stop();
  }

  /**
   * The focus left the card's element (the sensor saw it before reading the new one): the card goes in the same
   * message, and the decision in flight with it. The full focus that follows judges the new place.
   */
  #onFocusMoved(focusChangeEpoch: number) {
    if (!this.#sensor) return;
    this.#cancelInFlightDecision();
    const card = this.#card;
    if (
      card &&
      !card.preview &&
      card.binding.focusAtShow.focusChangeEpoch !== focusChangeEpoch
    )
      this.#hideCard("context_changed", { immediate: true });
  }

  #onFocus(raw: SensorFocus) {
    if (!this.#sensor) return;
    // Lane F is for signed-in members only, and nothing is read while paused.
    if (!this.#identity.sessionId || this.#paused) {
      this.#cancelInFlightDecision();
      this.#hideCard("signed_out", { immediate: true });
      this.#lastText = "";
      return;
    }
    // Vetoes first: of a vetoed frame only what identifies the place is kept (to tell a context change), never its
    // text, document or page.
    const veto = hardVeto(raw, this.#environment, this.#vetoSettings());
    const focus = veto ? withoutContent(raw) : raw;
    // Lanes T and R see the window and its anchor URL (never its text), or only that a privacy veto is in force.
    const privacyVetoed = anchorVetoed(raw, this.#environment, this.#vetoSettings());
    if (privacyVetoed) this.#anchorObserver?.privacyVeto();
    else
      this.#anchorObserver?.focus({
        windowId: raw.window?.windowId ?? null,
        url: raw.window?.anchorUrl ?? null,
        frame: raw.window?.frame ?? null,
      });
    const wasEligible = this.#latestFocusEligible;
    this.#latestFocusEligible = veto === null;
    // A focus that stops being eligible (another field, a tiny box, a veto) ends whatever was in flight for it.
    if (wasEligible && veto) this.#invalidate();
    // Any app's window may show a local document (Preview, Keynote, an editor): lane F's pool and the working set take
    // its path when only a composer check stopped the focus, never under a privacy veto. Its stamp is taken after the
    // invalidation above, so leaving a composer for that window keeps the window's document.
    const documentPath = privacyVetoed ? null : (raw.window?.documentPath ?? null);
    // A composer's document enters the pool as it always did; any other app's, only the ranker's pool.
    if (documentPath && raw.app)
      void this.#admit(
        documentPath,
        "ax_document",
        raw.app.bundleId,
        this.#admissionStamp(),
        {
          recallOnly: veto !== null,
        }
      );
    else if (!privacyVetoed) {
      const anchor = raw.window?.anchorUrl;
      this.#workingSet.observeFront(
        anchor ? { kind: "anchor", key: anchor } : null,
        raw.app?.bundleId ?? null
      );
    }
    const previousText = this.#lastText;
    this.#lastFocus = focus;
    const contextChanged = this.#tracker.observe(focus);
    const text = focus.element?.value ?? "";
    if (text !== previousText) this.#lastChangeAtMs = this.#clock.now();
    this.#lastText = text;
    // A long text already in a box this focus found, or a jump of 200+ characters, is someone's pasted text or an
    // existing draft: it stays on this Mac.
    if (
      !veto &&
      (contextChanged
        ? text.length > BULK_PASTE_CHARS
        : looksLikeBulkPaste(previousText, text))
    )
      this.#localOnlyEpoch = this.#tracker.epoch;

    if (!veto) this.#latestAnchor = focus.element?.frame ?? undefined;
    // Only a new context, a new text or a box that just became eligible starts a new decision; a frame that only
    // moved or resized the same box keeps the decision in flight (it shows at the latest frame).
    const newMoment =
      contextChanged || text !== previousText || !wasEligible || veto !== null;
    if (newMoment) this.#cancelInFlightDecision();

    // A card leaves with its moment: another window, tab or field, a cleared box, a veto, a box no longer eligible,
    // a text that now names another file or is too long, or a word that takes the wish back. This runs on the
    // focus message itself, well inside 50 ms; a card that no longer fits the text goes and the text is judged again.
    if (this.#card && !this.#card.preview) {
      const card = this.#card;
      if (contextChanged || veto || focus.window?.windowId !== card.binding.windowId)
        this.#hideCard(contextChanged ? "context_changed" : "vetoed", {
          immediate: true,
        });
      else if (hasHardRefusal(text))
        this.#hideCard("intent_changed", { immediate: true });
      // A ranked card stays only through spacing and punctuation: any other edit, an added clause included ("，等审批
      // 通过以后"), may change what the ranker judged, so the card goes and the settled text is judged again.
      else if (card.via === "T1") {
        if (
          substance(text) !== substance(card.binding.focusAtShow.element?.value ?? "")
        )
          this.#hideCard("text_changed", { immediate: true });
        else this.#follow(card, focus);
      } else if (!cardFitsText(card.binding.fileName, text))
        this.#hideCard("target_changed", { immediate: true });
      else this.#follow(card, focus);
    }
    if (!newMoment || veto || !this.#policyAllows()) return;
    if (this.#card && !this.#card.preview) return;
    const entry = laneFEntry(text);
    if (entry.kind === "length") return;
    const lastKeyAtMs = this.#lastChangeAtMs;
    this.#cancelDebounce = this.#clock.setTimer(stableTextDelayMs(focus), () => {
      this.#cancelDebounce = undefined;
      if (entry.kind === "evaluate") void this.#evaluate(focus, lastKeyAtMs);
      else if (this.#policyAllows()) this.#telemetry.funnel("hard_refusal");
    });
  }

  /** The same box grew or its window moved: the card moves along, with no new entrance and no new budget. */
  #follow(card: VisibleCard, focus: SensorFocus) {
    const box = focus.element?.frame;
    if (!box) return;
    const placement = cardPlacementFor(focus.app?.bundleId, focus.element);
    const frame = placement ? withinWindow(box, focus.window?.frame) : box;
    if (
      sameRect(card.anchorRect, frame) &&
      sameRect(card.placement?.avoidRect ?? null, placement?.avoidRect ?? null)
    )
      return;
    card.anchorRect = frame;
    card.placement = placement;
    this.#cardHost?.reposition(card.binding.cardId, frame, placement);
  }

  #vetoSettings() {
    return {
      blockedAppBundleIds: this.#settings?.blockedAppBundleIds ?? [],
      blockedWindowPatterns: this.#settings?.blockedWindowPatterns ?? [],
    };
  }

  #cancelPending() {
    this.#cancelDebounce?.();
    this.#cancelDebounce = undefined;
  }

  // -- Decision and card -----------------------------------------------------------------

  #currentGuard() {
    return {
      authEpoch: this.#governance.authEpoch,
      contextEpoch: this.#tracker.epoch,
      windowId: this.#lastFocus?.window?.windowId ?? null,
      inputTextHash: inputTextHash(this.#lastText),
    };
  }

  async #evaluate(focus: SensorFocus, lastKeyAtMs: number) {
    const settings = this.#settings;
    const app = focus.app;
    const element = focus.element;
    const windowId = focus.window?.windowId;
    if (!settings || !app || !element?.frame || windowId == null) return;
    const text = element.value ?? "";
    const settledAtMs = this.#clock.now();
    const settledAtMonoMs = this.#clock.monotonicNowMs?.() ?? settledAtMs;
    const guard = this.#currentGuard();
    const policyEpoch = this.#policyEpoch;
    const seq = this.#decisionSeq;
    const signal = this.#decisionAbort.signal;
    const current = () => {
      const now = this.#currentGuard();
      return (
        seq === this.#decisionSeq &&
        this.#isEligibleForSideEffect(policyEpoch) &&
        now.authEpoch === guard.authEpoch &&
        now.contextEpoch === guard.contextEpoch &&
        now.windowId === guard.windowId &&
        now.inputTextHash === guard.inputTextHash
      );
    };
    await this.#governanceReady;
    if (guard.inputTextHash !== inputTextHash(text) || !current()) return;
    const blocked = this.#governance.showBlocked(app.bundleId);
    if (blocked) {
      this.#telemetry.outcome("abstained", { reason: blocked });
      return;
    }
    if (this.#arbiter.explicitActive) {
      this.#telemetry.outcome("abstained", { reason: "explicit_surface" });
      return;
    }
    const key = scopeKey(focus, guard.authEpoch, guard.contextEpoch);
    const peer = peerHash(focus);
    const entry = laneFEntry(text);
    if (entry.kind !== "evaluate") return;
    const decision = await this.#engine.decide({
      text,
      appBundleId: app.bundleId,
      placeLabels: [app.bundleId],
      scopeKey: key,
      settledAtMs,
      settledAtMonoMs,
      guard,
      isGuardCurrent: current,
      isDismissed: (path) =>
        this.#governance.isDismissed({
          authEpoch: guard.authEpoch,
          appBundleId: app.bundleId,
          peerHash: peer,
          canonicalPath: path,
          windowId,
        }),
      localOnly: this.#localOnlyEpoch === guard.contextEpoch,
      localMatchEnabled: settings.fileLocalMatchEnabled,
      cloudRankEnabled: settings.fileCloudRankEnabled,
      // The live switch, not the one the decision started with.
      mayCallCloud: () => current() && !!this.#settings?.fileCloudRankEnabled,
      signal,
    });
    if (decision.kind === "abstain") {
      this.#telemetry.outcome("abstained", { reason: decision.reason });
      return;
    }
    if (!current() || this.#card) {
      this.#telemetry.outcome("abstained", { reason: "context_moved" });
      return;
    }
    if (decision.via !== "T1" && !this.#settings?.fileLocalMatchEnabled) return;
    const { candidate } = decision;
    const isImage = isThumbnailCandidate(candidate.file.ext);
    // A thumbnail reads the image. Reading a file in a folder macOS protects asks the person for that folder (even
    // after `access` said yes, measured on macOS 27), so only a file the person just made, copied or downloaded gets
    // one there; anywhere else, as before.
    const readable =
      candidate.file.tier === "T0" ||
      !inAskingFolder(candidate.file.path, this.#deps.homeDirectory);
    const thumbnail =
      isImage && readable ? await this.#deps.thumbnail(candidate.file.path) : null;
    if (
      decision.via === "T1" &&
      (this.#clock.monotonicNowMs?.() ?? this.#clock.now()) - settledAtMonoMs >
        T1_BUDGET_MS
    ) {
      this.#telemetry.outcome("abstained", { reason: "t1_late" });
      return;
    }
    const dismissKey = {
      authEpoch: guard.authEpoch,
      appBundleId: app.bundleId,
      peerHash: peer,
      canonicalPath: candidate.file.path,
      windowId,
    };
    // The one gate right before the card goes up, after every await: the same decision, the same policy, an
    // eligible focus, no card, not dismissed, and the day's budget and the app's mute still allow it.
    if (!this.#canCommitShow(seq, policyEpoch, dismissKey) || !current()) return;
    if (this.#arbiter.requestFileCard() === "suppressed") {
      this.#telemetry.outcome("abstained", { reason: "explicit_surface" });
      return;
    }
    const labels = this.#labels();
    const adapter = verifiedPasteAdapter(this.#adapters, {
      bundleId: app.bundleId,
      role: element.role,
      version: app.appVersion ?? null,
    });
    const mode = adapter ? "attach" : "copy_or_drag";
    const cardId = `pf-${guard.authEpoch}-${++this.#cardSeq}`;
    const ageMs = this.#clock.now() - candidate.file.lastSeenMs;
    const anchor = this.#latestAnchor ?? element.frame;
    const placement = cardPlacementFor(app.bundleId, element);
    const deadlineMonoMs =
      decision.via === "T1" ? settledAtMonoMs + T1_BUDGET_MS : undefined;
    const card: VisibleCard = {
      binding: {
        cardId,
        path: candidate.file.path,
        fileName: candidate.file.fileName,
        stat: candidate.stat,
        scopeKey: key,
        windowId,
        pid: app.pid,
        appBundleId: app.bundleId,
        elementHash: focus.elementHash,
        clipboardChangeCount: this.#clipboardChangeCount,
        focusAtShow: focus,
      },
      via: decision.via,
      dismissKey,
      appName: app.name,
      mode,
      preview: false,
      thumbnail,
      shown: false,
      settledAtMs,
      deadlineMonoMs,
      lastKeyAtMs,
      anchorRect: placement ? withinWindow(anchor, focus.window?.frame) : anchor,
      placement,
    };
    this.#card = card;
    this.#host().show(
      {
        cardId,
        fileName: candidate.file.fileName,
        fileExtension: candidate.file.ext.toUpperCase(),
        fileKind: isImage ? "image" : "file",
        filePath: candidate.file.path,
        reason: labels.reason(
          decision.via,
          candidate.file.sources[candidate.file.sources.length - 1],
          ageMs
        ),
        sourceLabel: labels.source(
          candidate.file.sources[candidate.file.sources.length - 1]
        ),
        ageLabel: labels.age(ageMs),
        thumbnailPngBase64: thumbnail,
        actionMode: mode,
        primaryActionLabel: mode === "attach" ? labels.attach : labels.copy,
        anchorRect: card.anchorRect,
        ...(card.placement ? { placement: card.placement } : {}),
        targetWindowNumber: windowId,
        appearance: this.#deps.appearance?.() ?? "system",
        dismissLabel: labels.dismiss,
        autoDismissMs: CARD_AUTO_DISMISS_MS,
      },
      deadlineMonoMs !== undefined ? { deadlineMonoMs } : undefined
    );
    this.#awaitShown(card);
  }

  /** A card that the host never confirms on screen is let go without costing budget. */
  #awaitShown(card: VisibleCard) {
    const nowMono = this.#clock.monotonicNowMs?.() ?? this.#clock.now();
    const waitMs =
      card.deadlineMonoMs !== undefined
        ? Math.max(0, Math.min(SHOWN_RECEIPT_TIMEOUT_MS, card.deadlineMonoMs - nowMono))
        : SHOWN_RECEIPT_TIMEOUT_MS;
    card.cancelTimer = this.#clock.setTimer(waitMs, () => {
      if (this.#card === card && !card.shown) {
        if (card.deadlineMonoMs !== undefined) {
          this.#hideCard("t1_late", { immediate: true });
          this.#telemetry.outcome("abstained", { reason: "t1_late" });
        } else {
          this.#hideCard("no_receipt", { immediate: true });
        }
      }
    });
  }

  #onHostEvent(event: FileCardHostEvent) {
    const card = this.#card;
    if (event.type === "proposalAction") {
      this.#proposalListener?.action(event);
      return;
    }
    if (event.type === "proposalClosed") {
      this.#proposalListener?.closed?.(event);
      return;
    }
    if (event.type === "proposalsHeld") {
      this.#proposalListener?.held?.(event);
      return;
    }
    if (event.type === "exited") {
      if (this.#proposalsUp) {
        this.#proposalsUp = false;
        this.#trackWindow(undefined);
        this.#proposalListener?.lost();
      }
      if (card) this.#forgetCard(card, "host_exited");
      return;
    }
    if (!card || card.binding.cardId !== event.cardId) return;
    switch (event.type) {
      case "shown": {
        if (card.shown) return;
        if (
          !card.preview &&
          card.deadlineMonoMs !== undefined &&
          (this.#clock.monotonicNowMs?.() ?? this.#clock.now()) > card.deadlineMonoMs
        ) {
          card.cancelTimer?.();
          card.cancelTimer = undefined;
          this.#hideCard("t1_late", { immediate: true });
          this.#telemetry.outcome("abstained", { reason: "t1_late" });
          return;
        }
        card.shown = true;
        card.cancelTimer?.();
        card.cancelTimer = undefined;
        if (card.preview) return;
        // Only a card the host confirmed ordered in and unoccluded on its first display refresh costs daily budget
        // and records receipt latency; an occluded panel reports `skipped("occluded")` and never reaches here.
        // Because AppKit/display-link cannot prove hardware pixel presentation, `f_t0_stable_to_frame` stays empty
        // in production Main and this receipt is recorded honestly as `f_t0_stable_to_unoccluded_receipt`.
        const now = this.#clock.now();
        const key = JSON.stringify([
          card.dismissKey.authEpoch,
          card.binding.appBundleId,
          card.binding.windowId,
          card.binding.path,
        ]);
        for (const [charged, atMs] of this.#charged)
          if (now - atMs > REPEAT_SHOW_FREE_MS) this.#charged.delete(charged);
        if (!this.#charged.has(key)) {
          this.#governance.recordShown();
          this.#charged.set(key, now);
          if (this.#charged.size > MAX_CHARGED_REMEMBERED)
            this.#charged.delete(this.#charged.keys().next().value!);
        }
        this.#telemetry.latency("f_total_with_debounce", now - card.lastKeyAtMs);
        if (card.via !== "T1")
          this.#telemetry.latency(
            "f_t0_stable_to_unoccluded_receipt",
            now - card.settledAtMs
          );
        this.#telemetry.outcome("shown", { via: card.via });
        this.#publish();
        return;
      }
      case "skipped":
        this.#forgetCard(card, "host_skipped");
        return;
      case "closed":
        // Left alone until it timed out: ignored, which is no rejection (no cooldown, no mute).
        if (event.reason === "timeout" && !card.preview)
          this.#telemetry.outcome("ignored", { via: card.via });
        this.#forgetCard(
          card,
          `host_closed_${event.reason === "timeout" ? "timeout" : "other"}`
        );
        return;
      case "action":
        void this.#onCardAction(card, event.action);
        return;
    }
  }

  #host(): FileCardHostLike {
    this.#cardHost ??= this.#deps.createCardHost((event) => this.#onHostEvent(event));
    return this.#cardHost;
  }

  #labels() {
    return this.#deps.labels?.() ?? proactivityLabels("en");
  }

  /** Main lets the card go without telling the host (it already left the screen or the host is gone). */
  #forgetCard(card: VisibleCard, reason: string) {
    if (this.#card !== card) return;
    this.#card = undefined;
    card.cancelTimer?.();
    card.thumbnail = null;
    this.#arbiter.fileCardHidden();
    if (!card.preview) this.#telemetry.outcome("withdrawn", { reason, via: card.via });
  }

  /** The synchronous gate before `show`: see `#evaluate`. */
  #canCommitShow(seq: number, policyEpoch: number, dismissKey: DismissKey) {
    return (
      seq === this.#decisionSeq &&
      this.#isEligibleForSideEffect(policyEpoch) &&
      this.#card === undefined &&
      !this.#governance.isDismissed(dismissKey) &&
      this.#governance.showBlocked(dismissKey.appBundleId) === null
    );
  }

  #hideCard(reason: string, { immediate }: { immediate: boolean }) {
    const card = this.#card;
    if (!card) return;
    this.#cancelInFlightDecision();
    this.#forgetCard(card, reason);
    this.#cardHost?.hide(card.binding.cardId, { immediate });
  }

  async #onCardAction(
    card: VisibleCard,
    action: "attach" | "copy" | "drag_started" | "dismiss"
  ) {
    if (card.preview) {
      this.#hideCard("preview_done", { immediate: false });
      return;
    }
    switch (action) {
      case "dismiss": {
        this.#cancelInFlightDecision();
        this.#governance.recordRejected(card.dismissKey, card.appName, {
          explicit: true,
        });
        this.#pool.markRecommended(card.binding.path);
        this.#telemetry.outcome("dismissed", { via: card.via });
        this.#hideCard("dismissed", { immediate: false });
        this.#publish();
        return;
      }
      case "drag_started": {
        this.#accept(card);
        return;
      }
      case "copy": {
        const ok = await this.#copy(card.binding.path);
        if (ok && this.#card === card) this.#accept(card);
        return;
      }
      case "attach": {
        if (this.#pasteInFlight) return;
        const adapter = verifiedPasteAdapter(this.#adapters, {
          bundleId: card.binding.appBundleId,
          role: card.binding.focusAtShow.element?.role ?? null,
          version: card.binding.focusAtShow.app?.appVersion ?? null,
        });
        if (card.mode !== "attach" || !adapter) return;
        this.#pasteInFlight = true;
        try {
          const outcome = await this.#paster().attach(card.binding, adapter);
          if (this.#card !== card) return;
          if (outcome.status === "downgraded") {
            const labels = this.#labels();
            card.mode = "copy_or_drag";
            this.#cardHost?.updateMode(
              card.binding.cardId,
              labels.copy,
              labels.attachUnavailable
            );
            return;
          }
          this.#accept(card);
        } finally {
          this.#pasteInFlight = false;
        }
        return;
      }
    }
  }

  #accept(card: VisibleCard) {
    this.#cancelInFlightDecision();
    this.#governance.recordAccepted(card.dismissKey);
    this.#pool.markRecommended(card.binding.path);
    this.#telemetry.outcome("accepted", { via: card.via });
    this.#hideCard("accepted", { immediate: false });
  }

  async #copy(path: string) {
    const session = this.#sensor?.session;
    if (session) {
      const answer = await session.request<
        Extract<SensorToMain, { type: "copy_result" }>
      >((requestId) => ({ type: "copy_file", requestId, path }));
      if (answer?.ok) {
        this.#clipboardChangeCount = answer.changeCount;
        return true;
      }
    }
    return (await this.#deps.copyFileFallback?.(path).catch(() => false)) ?? false;
  }

  #paster() {
    const sensor: PasteSensor = {
      sample: async () => {
        const session = this.#sensor?.session;
        if (!session) return null;
        const focus = await session.request<SensorFocus>((requestId) => ({
          type: "sample",
          requestId,
        }));
        return focus?.type === "focus" ? focus : null;
      },
      pasteFile: async (args) => {
        const session = this.#sensor?.session;
        if (!session) return null;
        const result = await session.request<
          Extract<SensorToMain, { type: "paste_result" }>
        >((requestId) => ({ type: "paste_file", requestId, ...args }));
        if (result?.writtenChangeCount != null)
          this.#clipboardChangeCount = result.writtenChangeCount;
        return result;
      },
      // A restore is its own command: its own request id, the paste's snapshot id.
      restoreClipboard: async (snapshotId) => {
        const result = await this.#sensor?.session?.request<
          Extract<SensorToMain, { type: "restore_result" }>
        >((requestId) => ({ type: "restore_clipboard", requestId, snapshotId }));
        return result?.restored ?? false;
      },
      discardClipboard: (snapshotId) =>
        this.#sensor?.session?.send({ type: "discard_clipboard", snapshotId }),
      clipboardChangeCount: () => this.#clipboardChangeCount,
    };
    return new SafePaster({
      clock: this.#clock,
      sensor,
      statProbe: this.#deps.statProbe,
      scopeKeyOf: (focus) =>
        scopeKey(focus, this.#governance.authEpoch, this.#tracker.epoch),
    });
  }

  // -- Provider ------------------------------------------------------------------------------

  #snapshot(): ProactivityState {
    return {
      sensorStatus: this.#status,
      accessibilityGranted: this.#accessibilityGranted,
      filesAndFoldersScope: "electron_main",
      screenRecordingRequested: false,
      mutedApps: this.#governance.mutedApps().map((mute) => ({
        bundleId: mute.bundleId,
        appName: mute.appName,
        mutedUntilMs: mute.mutedUntilMs,
      })),
      allowlistedPasteApps: this.#adapters.map((adapter) => ({
        bundleId: adapter.bundleId,
        appName: adapter.appName,
        verified: adapter.verified,
      })),
      todayStats: this.#governance.stats(),
      authEpoch: this.#governance.authEpoch,
      pausedByUser: this.#paused,
    };
  }

  #publish() {
    // While the flag is off the app learns only that Proactivity is off, as `gatedProactivityProvider` answers.
    this.#deps.publish(this.#featureEnabled ? this.#snapshot() : offProactivityState);
  }

  /**
   * The pool the local (T0) answer reads, as `path source…` lines (diagnostics): what it holds must not depend on
   * the sources only the ranker reads.
   */
  get localPoolSnapshot(): readonly string[] {
    return this.#pool
      .entries()
      .map((file) => `${file.path} ${file.sources.join(",")} ${file.tier}`);
  }

  /** The pool only the ranker reads, as `path source…` lines (diagnostics). */
  get recallPoolSnapshot(): readonly string[] {
    return this.#recallPool
      .entries()
      .map((file) => `${file.path} ${file.sources.join(",")}`);
  }

  /** How many characters of the current focus's text Main holds (diagnostics): none after a vetoed frame. */
  get heldTextLength() {
    return this.#lastText.length;
  }

  /** The telemetry ring, for diagnostics and the shadow evaluation. */
  get telemetry() {
    return this.#telemetry;
  }

  async state(): Promise<ProactivityState> {
    return this.#snapshot();
  }

  async unmuteApp({ bundleId }: { bundleId: string }) {
    const ok = this.#governance.unmute(bundleId);
    this.#publish();
    return { ok };
  }

  async resetCooldowns() {
    this.#governance.resetCooldowns();
    this.#publish();
    return { ok: true };
  }

  async openAccessibilityPermission() {
    const opened = await this.#deps.openAccessibilityPermission().catch(() => false);
    return { opened };
  }

  async pickExcludedApp() {
    return (await this.#deps.pickApp?.().catch(() => null)) ?? null;
  }

  /**
   * Pauses (or resumes) suggestions from Settings: while paused the sensor process is stopped, so nothing is read,
   * nothing is sent and no card shows. It lasts until resumed or Comma restarts.
   */
  async setPaused({ paused }: { paused: boolean }) {
    if (paused === this.#paused) return { ok: true, pausedByUser: paused };
    this.#paused = paused;
    this.#invalidate();
    await this.#syncSensorLifecycle();
    this.#publish();
    return { ok: true, pausedByUser: this.#paused };
  }

  /**
   * Shows a sample card from Settings with built-in data: no file is read and no paste can happen. It is the
   * person's explicit request, so it takes the place of any suggestion on screen. Any action or 8 s hides it.
   */
  async previewFileCard({
    variant,
    allowAutoPaste,
    anchorRect,
  }: {
    variant: "image" | "file";
    allowAutoPaste: boolean;
    anchorRect?: FileCardShow["anchorRect"] | undefined;
  }) {
    this.#hideCard("preview_replaced", { immediate: true });
    const labels = this.#labels();
    const cardId = `pf-preview-${++this.#cardSeq}`;
    const mode = allowAutoPaste ? "attach" : "copy_or_drag";
    const fileName =
      variant === "image" ? labels.sampleImageName : labels.sampleFileName;
    const ext = variant === "image" ? "png" : "pdf";
    const sampleFocus: SensorFocus = {
      type: "focus",
      seq: 0,
      app: null,
      window: null,
      element: null,
      cjkInputSource: false,
      focusChangeEpoch: 0,
      elementHash: null,
      veto: "no_focus",
    };
    const now = this.#clock.now();
    const anchor = anchorRect ??
      this.#deps.previewAnchor?.() ?? { x: 480, y: 360, width: 480, height: 36 };
    const card: VisibleCard = {
      binding: {
        cardId,
        path: "",
        fileName,
        stat: { inodeKey: "", mtimeMs: 0 },
        scopeKey: "",
        windowId: 0,
        pid: 0,
        appBundleId: "",
        elementHash: null,
        clipboardChangeCount: null,
        focusAtShow: sampleFocus,
      },
      via: "T0-A",
      dismissKey: { authEpoch: -1, appBundleId: "", peerHash: "", canonicalPath: "" },
      appName: "",
      mode,
      preview: true,
      thumbnail: null,
      shown: false,
      settledAtMs: now,
      lastKeyAtMs: now,
      anchorRect: anchor,
    };
    this.#card = card;
    this.#host().show({
      cardId,
      fileName,
      fileExtension: ext.toUpperCase(),
      fileKind: variant,
      filePath: "",
      reason: labels.reason(
        "T0-A",
        variant === "image" ? "screenshot" : "download_complete",
        0
      ),
      sourceLabel: labels.source(
        variant === "image" ? "screenshot" : "download_complete"
      ),
      ageLabel: labels.age(0),
      thumbnailPngBase64:
        variant === "image" ? (this.#deps.sampleThumbnail?.() ?? null) : null,
      actionMode: mode,
      primaryActionLabel: mode === "attach" ? labels.attach : labels.copy,
      anchorRect: anchor,
      targetWindowNumber: 0,
      appearance: this.#deps.appearance?.() ?? "system",
      preview: true,
      dismissLabel: labels.dismiss,
      autoDismissMs: PREVIEW_AUTO_DISMISS_MS,
    });
    this.#awaitShown(card);
    return { shown: true };
  }
}

/** A focus with its text, document and page dropped: what a vetoed frame may leave behind. */
function withoutContent(focus: SensorFocus): SensorFocus {
  return {
    ...focus,
    window: focus.window
      ? { ...focus.window, documentPath: null, pageOrigin: null, anchorUrl: null }
      : null,
    element: focus.element ? { ...focus.element, value: null } : null,
  };
}

/** The text without spacing and punctuation: what a ranked card's text must keep to stay on screen. */
function substance(text: string) {
  return text.replace(/[\p{P}\p{Z}\s]/gu, "");
}

/**
 * Whether a local (T0-A) exact-filename card on screen stays as the text changes: no refusal takes
 * the wish back (`hasHardRefusal`) and the card still fits the text (`cardFitsText`).
 */
export function localCardStays(fileName: string, text: string) {
  return !hasHardRefusal(text) && cardFitsText(fileName, text);
}

/**
 * A local (T0-A) card on screen still fits the text when the text stays within bounds and still
 * names that exact file (and no other file).
 */
export function cardFitsText(fileName: string, text: string) {
  const length = [...text.trim()].length;
  if (length < MIN_TEXT_CHARS || length > MAX_TEXT_CHARS) return false;
  if (hasHardRefusal(text)) return false;
  const mention = parseFileMention(text);
  return (
    mention.hasExplicitMention &&
    mention.mentionCount <= 1 &&
    mention.targets.length <= 1 &&
    fileMatchesTargets(fileName, text, mention.targets)
  );
}

/**
 * A mail body's card sits inside the body, clear of the text in it: outside the body are the format bar and the To,
 * Cc and Subject fields, which the card must never cover. Anywhere else it sits on the box's outer corner.
 */
function cardPlacementFor(
  bundleId: string | undefined,
  element: SensorFocus["element"]
): FileCardPlacement | undefined {
  if (!bundleId || !MAIL_BUNDLE_IDS.has(bundleId) || element?.role !== "AXWebArea")
    return undefined;
  return { kind: "inside", avoidRect: element.textBounds ?? null };
}

/**
 * The part of a mail body inside its window: Apple Mail's web area runs past the window's right and bottom edges
 * (measured: 29pt), so the card's inset is taken from what is on screen.
 */
function withinWindow(
  frame: FileCardShow["anchorRect"],
  window: FileCardShow["anchorRect"] | null | undefined
): FileCardShow["anchorRect"] {
  if (!window) return frame;
  const x = Math.max(frame.x, window.x);
  const y = Math.max(frame.y, window.y);
  const width = Math.min(frame.x + frame.width, window.x + window.width) - x;
  const height = Math.min(frame.y + frame.height, window.y + window.height) - y;
  return width > 0 && height > 0 ? { x, y, width, height } : frame;
}

function sameRect(
  a: FileCardShow["anchorRect"] | null,
  b: FileCardShow["anchorRect"] | null
) {
  if (!a || !b) return a === b;
  return a.x === b.x && a.y === b.y && a.width === b.width && a.height === b.height;
}

/** The sensor's configure for `settings`: the person's lists as they are (never trimmed or cut). */
/** What Main configures the sensor with (exported for the cross-process contract test with the Swift sensor). */
export function configureMessage(
  settings: ProactivitySettings
): Extract<MainToSensor, { type: "configure" }> {
  return {
    type: "configure",
    blockedBundleIds: [...settings.blockedAppBundleIds],
    allowedBundleIds: [...ALLOWED_COMPOSER_BUNDLE_IDS],
    // Browsers: their page's address only (site exclusions, lanes T and R's anchors), never a value: no browser
    // composer origin is allowed, so the sensor vetoes every field in them before reading it.
    browserBundleIds: [...BROWSER_BUNDLE_IDS],
    allowedBrowserOriginHosts: [],
    blockedWindowPatterns: settings.blockedWindowPatterns.map((pattern) =>
      pattern.toLowerCase()
    ),
    webAreaComposerBundleIds: [...MAIL_BUNDLE_IDS],
  };
}

/**
 * The person's exclusions fit the sensor whole: within the list limits (counted before any trimming) and as one
 * configure line it can read. When they do not, Main stops the sensor rather than send part of them.
 */
export function sensorConfigFits(settings: ProactivitySettings) {
  return (
    settings.blockedAppBundleIds.length <= PROACTIVITY_MAX_BLOCKED_APPS &&
    settings.blockedWindowPatterns.length <= PROACTIVITY_MAX_BLOCKED_WINDOW_PATTERNS &&
    Buffer.byteLength(`${JSON.stringify(configureMessage(settings))}\n`) <=
      SENSOR_MAX_LINE_BYTES
  );
}
