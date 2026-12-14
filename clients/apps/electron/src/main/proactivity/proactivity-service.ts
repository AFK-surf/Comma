// A policy epoch invalidates pending file decisions on changes to consent, privacy, identity or sensor state.
import { basename, dirname } from "node:path";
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
  FileCardHostBridge,
  FileCardPlacement,
  FileCardShow,
  ProactiveProposalsShow,
  ProposalActionEvent,
  ProposalClosedEvent,
  ProposalsHeldEvent,
} from "./file-card-host-bridge";
import {
  withDeadline,
  isThumbnailCandidate,
  THUMBNAIL_TIMEOUT_MS,
  type SpotlightProbe,
  type StatProbe,
  type ThumbnailProbe,
} from "./file-probes";
import { fileMatchesTargets, parseFileMention } from "./file-target";
import {
  clipBytes,
  HOT_POOL_MAX_CONTEXT_BYTES,
  HotFilePool,
  tierOfSource,
  type HotFileSource,
} from "./hot-file-pool";
import {
  LaneFEngine,
  READABLE_THREAD_TYPES,
  T1_BUDGET_MS,
  type FileDecidePort,
  type LaneFDecision,
  type ThreadAnchor,
} from "./lane-f-engine";
import { proactivityLabels, type ProactivityLabels } from "./labels";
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
  isBuiltInBlockedBundleId,
  laneFEntry,
  looksLikeBulkPaste,
  MAX_TEXT_CHARS,
  MIN_TEXT_CHARS,
  peerHash,
  PRIVATE_WINDOW_TITLE_MARKERS,
  redactSensitiveText,
  scopeKey,
  stableTextDelayMs,
  WEB_AREA_COMPOSER_BUNDLE_IDS,
  windowExcluded,
  type DeviceEnvironment,
} from "./scope-and-veto";
import {
  SENSOR_MAX_LINE_BYTES,
  UNREADABLE_FOCUS,
  type SensorEvents,
  type SensorSession,
} from "./sensor-bridge";
import type { MainToSensor, SensorFocus, SensorToMain } from "./sensor-protocol";
import { WorkingSet } from "./working-set";
import type { PrewarmedFile } from "./spotlight-prewarm";
import {
  allowedDocRoot,
  collectAuthorizedLocalDocs,
  fitsAnchorKey,
  type DocSource,
} from "./companion-context";
import {
  parseStrongAnchor,
  slackArchive,
  slackThread,
  type SlackChannel,
  type AnchorObservation,
} from "./anchor-trigger";

type AdmissionStamp = { authEpoch: number; admissionEpoch: number } | null;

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
  pickAuthorizedDocFolder(
    input: Record<string, never>
  ): Promise<{ path: string } | null>;
  pickExcludedApp(
    input: Record<string, never>
  ): Promise<{ bundleId: string; appName: string } | null>;
  setPaused(input: {
    paused: boolean;
  }): Promise<{ ok: boolean; pausedByUser: boolean }>;
}

export interface AnchorObserver {
  setDocSource?(source: DocSource | undefined): void;
  focus(observation: AnchorObservation): void;
  windowMoved?(windowId: number, frame: NonNullable<AnchorObservation["frame"]>): void;
  readonly acceptsAnchors?: boolean;
  privacyVeto(): void;
  clipboard(): void;
  sensorRunning(running: boolean): void;
}

export const unavailableProactivityProvider: ProactivityProvider = {
  state: async () => offProactivityState,
  unmuteApp: async () => ({ ok: false }),
  resetCooldowns: async () => ({ ok: false }),
  openAccessibilityPermission: async () => ({ opened: false }),
  pickAuthorizedDocFolder: async () => null,
  pickExcludedApp: async () => null,
  setPaused: async () => ({ ok: false, pausedByUser: false }),
  previewFileCard: async () => ({ shown: false }),
};

// Enumerate the explicit fallback contract, never the service. Recheck the flag on every call.
export function gatedProvider<T extends Record<keyof T, (input: never) => unknown>>(
  fallback: T,
  active: () => T | undefined
): T {
  const methods = (Object.keys(fallback) as (keyof T)[]).map((key) => [
    key,
    (input: never) => {
      const provider = active() ?? fallback;
      return provider[key].call(provider, input);
    },
  ]);
  return Object.fromEntries(methods) as T;
}

export function gatedProactivityProvider(
  live: (ProactivityProvider & { readonly featureEnabled: boolean }) | undefined
): ProactivityProvider {
  return gatedProvider(unavailableProactivityProvider, () =>
    live?.featureEnabled ? live : undefined
  );
}

export interface SensorHandle {
  start(): Promise<void>;
  stop(): Promise<void>;
  readonly session: Pick<SensorSession, "send" | "request"> | undefined;
}

export type FileCardHostLike = Pick<
  FileCardHostBridge,
  | "show"
  | "reposition"
  | "updateMode"
  | "hide"
  | "showProposals"
  | "repositionProposals"
  | "hideProposals"
  | "quit"
> &
  Partial<Pick<FileCardHostBridge, "ocrImage">>;

export interface ProposalOverlayListener {
  action(event: ProposalActionEvent): void;
  closed?(event: ProposalClosedEvent): void;
  held?(event: ProposalsHeldEvent): void;
  lost(): void;
}

export interface ProactivityServiceDeps {
  // Explicit consent to use excerpts. Watching metadata grants no content access.
  authorizedDocRoots?: () => readonly string[];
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
  realpath?: (path: string) => Promise<string | null>;
  resolveSlack?:
    | ReturnType<typeof import("./proactive-api").createSlackResolver>
    | undefined;
  fileDecide?: FileDecidePort | undefined;
  watchFiles?: (
    onFile: (path: string, source: HotFileSource, stamp: AdmissionStamp) => void,
    stamp: () => AdmissionStamp
  ) => (() => void) & { reset?(): void };
  prewarmFiles?: (onFile: (file: PrewarmedFile) => Promise<void>) => {
    stop: () => void;
    done: Promise<void>;
  };
  openAccessibilityPermission: () => Promise<boolean>;
  pickDocFolder?: () => Promise<string | null>;
  onDocFolderPicked?: (path: string) => void;
  pickApp?: () => Promise<{ bundleId: string; appName: string } | null>;
  copyFileFallback?: (path: string) => Promise<boolean>;
  publish: (state: ProactivityState) => void;
  governanceStore?: {
    load(): Promise<unknown>;
    save(state: PersistedGovernance): void;
  };
  appearance?: () => FileCardShow["appearance"];
  labels?: () => ProactivityLabels;
  pasteAdapters?: readonly PasteAdapter[];
  previewAnchor?: () => FileCardShow["anchorRect"] | undefined;
  sampleThumbnail?: () => string | null;
  /** Status-only diagnostic hook: never pass user text, window titles, paths, OCR, or URLs. */
  logDiag?: (
    event: string,
    fields: Record<string, string | number | boolean | null>
  ) => void;
}

const ENVIRONMENT_UNREPORTED: DeviceEnvironment = {
  locked: true,
  sessionActive: false,
  screenSharing: false,
};

const MAX_SENSOR_RESTARTS = 3;
const SENSOR_RESTART_DELAY_MS = 5_000;
export const SENSOR_STABLE_MS = 30_000;
export const CARD_AUTO_DISMISS_MS = 10_000;
export const REPEAT_SHOW_FREE_MS = 60_000;
const MAX_CHARGED_REMEMBERED = 64;
export const PREVIEW_AUTO_DISMISS_MS = 8_000;
export const SHOWN_RECEIPT_TIMEOUT_MS = 1_500;

interface VisibleCard {
  binding: ShownCardBinding;
  via: Extract<LaneFDecision, { kind: "show" }>["via"];
  dismissKey: DismissKey;
  appName: string;
  mode: "attach" | "copy_or_drag";
  preview: boolean;
  shown: boolean;
  settledAtMs: number;
  lastKeyAtMs: number;
  anchorRect: FileCardShow["anchorRect"];
  placement?: FileCardPlacement | undefined;
  moment?: { contextEpoch: number; inputTextHash: string } | undefined;
  cancelTimer?: (() => void) | undefined;
}

export const RECALL_POOL_MAX_ENTRIES = 800;
export const RECALL_POOL_MAX_BYTES = 1024 * 1024;

function cleanScreenshotText(s: string) {
  return redactSensitiveText(s)
    .replace(/[\p{Cc}\s]+/gu, " ")
    .trim();
}

function formatScreenshotContext(
  parts: (string | null | undefined)[],
  ocr?: string | null
) {
  const label = cleanScreenshotText(parts.filter(Boolean).join(" - "));
  const body = ocr ? cleanScreenshotText(ocr) : "";
  const text = body
    ? [label && clipBytes(label, 48), body].filter(Boolean).join(": ")
    : label;
  return clipBytes(text, HOT_POOL_MAX_CONTEXT_BYTES).trim() || undefined;
}

function screenshotBlocked(
  msg: Extract<SensorToMain, { type: "clipboard_screenshot" }>,
  settings: ProactivitySettings | undefined
) {
  const bid = msg.bundleId;
  const title = msg.windowTitle ?? "";
  const lower = title.toLowerCase();
  return (
    !bid ||
    isBuiltInBlockedBundleId(bid) ||
    !!settings?.blockedAppBundleIds.includes(bid) ||
    PRIVATE_WINDOW_TITLE_MARKERS.some((m) => lower.includes(m)) ||
    !!settings?.blockedWindowPatterns.some((p) => windowExcluded(p, title))
  );
}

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
  // Keep passive events out of T0. They may inform T1 or explicitly authorized excerpts.
  readonly #recallPool: HotFilePool;
  readonly #governance: ProactivityGovernance;
  readonly #telemetry: ProactivityTelemetry;
  readonly #engine: LaneFEngine;
  readonly #workingSet: WorkingSet;
  readonly #arbiter: ActiveProposalArbiter;
  readonly #tracker = new ContextTracker();
  readonly #adapters: readonly PasteAdapter[];
  readonly #realpath: (path: string) => Promise<string | null>;
  #settings: ProactivitySettings | undefined;
  #featureEnabled = false;
  readonly #charged = new Map<string, number>();
  #paused = false;
  #anchorObserver: AnchorObserver | undefined;
  #proposalListener: ProposalOverlayListener | undefined;
  #proposalsUp = false;
  #proposalWindow: number | undefined;
  #proposalRect: FileCardShow["anchorRect"] | undefined;
  #sensor: SensorHandle | undefined;
  #cardHost: FileCardHostLike | undefined;
  #stopWatchers: ((() => void) & { reset?(): void }) | undefined;
  #prewarmDue = true;
  #prewarm: { authEpoch: number; missed: boolean; stop: () => void } | undefined;
  #status: ProactivityState["sensorStatus"] = "off";
  #accessibilityGranted = false;
  #environment: DeviceEnvironment = ENVIRONMENT_UNREPORTED;
  #lastFocus: SensorFocus | undefined;
  #lastText = "";
  #lastChangeAtMs = 0;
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
  #admissionEpoch = 0;
  #docReads = new AbortController();
  #lifecycleSeq = 0;
  readonly #governanceReady: Promise<void>;
  #latestFocusEligible = false;
  // Even identical text can belong to a newer decision.
  #decisionSeq = 0;
  #activeEvalSeq: number | undefined;
  #pendingOcrReeval:
    | { authEpoch: number; contextEpoch: number; inputTextHash: string }
    | undefined;
  #shownMoment: { contextEpoch: number; inputTextHash: string } | undefined;
  // A number is the monotonic retry time for a failed lookup. Map order tracks last use.
  readonly #slack = new Map<string, SlackChannel | number | "pending">();
  #sensorPid: number | undefined;
  #ocrSeq = 0;
  readonly #ocrPending = new Map<
    string,
    { path: string; authEpoch: number; label?: string; cancel: () => void }
  >();
  #pendingSlack: { key: string; raw: SensorFocus } | undefined;
  #lastFocusDiagKey = "";
  #lastFocusDiag:
    | {
        bundleId: string | null;
        role: string | null;
        veto: string | null;
        eligible: boolean;
      }
    | undefined;
  #lastEvalDiag:
    | { decision: "show" | "abstain"; reason: string; atMs: number }
    | undefined;
  #decisionAbort = new AbortController();
  #identity: { sessionId: string | undefined; workspaceId: string | undefined } = {
    sessionId: undefined,
    workspaceId: undefined,
  };

  constructor(deps: ProactivityServiceDeps) {
    this.#deps = deps;
    this.#clock = deps.clock;
    this.#realpath = deps.realpath ?? (async (path) => path);
    const poolOptions = {
      clock: deps.clock,
      homeDirectory: deps.homeDirectory,
      tmpDirectories: deps.tmpDirectories ?? [],
    };
    this.#pool = new HotFilePool(poolOptions);
    this.#recallPool = new HotFilePool({
      ...poolOptions,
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
      hideFileCard: () => this.#hideCard("explicit_surface"),
    });
    this.#adapters = deps.pasteAdapters ?? DEFAULT_PASTE_ADAPTERS;
  }

  #invalidate({ admission = true } = {}) {
    this.#policyEpoch++;
    if (admission) this.#admissionEpoch++;
    this.#shownMoment = undefined;
    if (this.#card) this.#card.moment = undefined;
    this.#docReads.abort();
    this.#docReads = new AbortController();
    this.#cancelInFlightDecision();
  }

  #cancelInFlightDecision() {
    this.#pendingSlack = undefined;
    this.#activeEvalSeq = undefined;
    this.#pendingOcrReeval = undefined;
    this.#decisionSeq++;
    this.#decisionAbort.abort();
    this.#decisionAbort = new AbortController();
    this.#cancelDebounce?.();
    this.#cancelDebounce = undefined;
  }

  // This controls metadata access. Side effects also require a current epoch and eligible focus.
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

  #isEligibleForSideEffect(epoch: number) {
    return (
      epoch === this.#policyEpoch && this.#policyAllows() && this.#latestFocusEligible
    );
  }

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

  async applySettings(settings: ProactivitySettings) {
    const previous = this.#settings;
    this.#settings = settings;
    if (JSON.stringify(previous) !== JSON.stringify(settings)) this.#invalidate();
    if (
      !this.#policyAllows() ||
      this.#cardExcluded() ||
      (this.#card?.via === "T1" && !settings.fileCloudRankEnabled)
    )
      this.#hideCard("settings_changed");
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

  // Only the latest transition may restart the sensor after an asynchronous stop.
  async #syncSensorLifecycle() {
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

  async setFeatureEnabled(enabled: boolean) {
    if (enabled === this.#featureEnabled) return;
    this.#featureEnabled = enabled;
    this.#invalidate();
    if (!enabled) {
      this.#hideCard("feature_off");
      // Lanes T and R's rows go with the card host, at once.
      if (this.#proposalsUp) this.hideProposals({ immediate: true });
      this.#cardHost?.quit();
      this.#cardHost = undefined;
    }
    await this.#syncSensorLifecycle();
    this.#publish();
    this.#prewarmIfDue();
  }

  get featureEnabled() {
    return this.#featureEnabled;
  }

  #resetContext() {
    this.#governance.bumpAuthEpoch();
    this.#pool.clear();
    this.#recallPool.clear();
    this.#cutPrewarm();
    this.#workingSet.clear();
    this.#slack.clear();
    this.#clearPendingOcr();
    this.#engine.reset();
    this.#tracker.reset();
    this.#lastFocus = undefined;
    this.#lastText = "";
    this.#lastFocusDiagKey = "";
    this.#lastFocusDiag = undefined;
    this.#lastEvalDiag = undefined;
  }

  authorizationChanged() {
    this.#invalidate();
    // Partial downloads seen under the old account never finish into the new one's T0.
    this.#stopWatchers?.reset?.();
    this.#hideCard("auth_changed");
    this.#resetContext();
    this.#publish();
    this.#prewarmIfDue();
  }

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

  get workspaceId() {
    return this.#identity.workspaceId;
  }

  setExplicitSurface(surface: string, active: boolean) {
    this.#arbiter.setExplicit(surface, active);
  }

  get arbiter() {
    return this.#arbiter;
  }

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

  #trackWindow(windowId: number | undefined) {
    if (windowId === this.#proposalWindow) return;
    this.#proposalWindow = windowId;
    this.#sensor?.session?.send(
      windowId === undefined
        ? { type: "untrack_window" }
        : { type: "track_window", windowId }
    );
  }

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

  setProposalListener(listener: ProposalOverlayListener | undefined) {
    this.#proposalListener = listener;
  }

  setAnchorObserver(observer: AnchorObserver | undefined) {
    this.#anchorObserver?.setDocSource?.(undefined);
    this.#anchorObserver = observer;
    const roots =
      this.#deps.authorizedDocRoots ??
      (() =>
        this.#settings?.authorizedDocRoots.filter((root) =>
          allowedDocRoot(root, this.#deps.homeDirectory)
        ) ?? []);
    observer?.setDocSource?.(async (signal) => {
      const epoch = this.#policyEpoch;
      const allowed = () =>
        epoch === this.#policyEpoch &&
        this.#anchorObserver === observer &&
        this.#policyAllows()
          ? roots()
          : [];
      if (!allowed().length) return [];
      const docs = await collectAuthorizedLocalDocs(
        [...this.#pool.entries(), ...this.#recallPool.entries()].filter(
          (file) => file.directPath
        ),
        allowed,
        this.#deps.clock.now(),
        AbortSignal.any([signal, this.#docReads.signal])
      );
      return !signal.aborted && allowed().length ? docs : [];
    });
    observer?.sensorRunning(
      this.#status !== "off" && this.#status !== "starting" && this.#status !== "error"
    );
  }

  async close() {
    await this.#stop({ keepPause: false });
  }

  #stopWatching() {
    this.#stopWatchers?.();
    this.#stopWatchers = undefined;
  }

  async #start() {
    this.#environment = ENVIRONMENT_UNREPORTED;
    this.#status = "starting";
    this.#publish();
    const sensor = this.#deps.createSensor(this.#sensorEvents(), () => {
      if (this.#sensor !== sensor) return;
      // The sensor never came: nothing is watched for it either.
      this.#stopWatching();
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
        this.#stopWatching();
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
    this.#hideCard("sensor_off");
    this.#cardHost?.quit();
    this.#cardHost = undefined;
    this.#proposalsUp = false;
    this.#proposalWindow = undefined;
    this.#stopWatching();
    const sensor = this.#sensor;
    this.#sensor = undefined;
    this.#sensorPid = undefined;
    this.#resetContext();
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
        this.#sensorPid = message.pid;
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
      clipboardScreenshot: (message) => this.#onClipboardScreenshot(message),
      environment: (message) => this.#onEnvironment(message),
      windowGeometry: (message) => this.#onWindowGeometry(message),
      closed: () => this.#onSensorClosed(),
    };
  }

  #onSensorClosed() {
    const sensor = this.#sensor;
    if (!sensor || !this.#settings?.sensorEnabled) return;
    // Retry interrupted debounces on reconnect. Keep completed decisions deduplicated.
    const hadPendingDebounce = this.#cancelDebounce !== undefined;
    this.#invalidate();
    this.#sensorPid = undefined;
    this.#clearPendingOcr();
    if (hadPendingDebounce) this.#latestFocusEligible = false;
    this.#environment = ENVIRONMENT_UNREPORTED;
    this.#cancelStable?.();
    this.#cancelStable = undefined;
    this.#hideCard("sensor_closed");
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
          this.#stopWatching();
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
    if (!this.#policyAllows()) this.#hideCard("environment");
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

  #clearPendingOcr() {
    for (const item of this.#ocrPending.values()) item.cancel();
    this.#ocrPending.clear();
    this.#pendingOcrReeval = undefined;
  }

  #logAdmit(source: HotFileSource, admitted: boolean, reason: string) {
    if (source === "spotlight_recent") return;
    const poolSize = this.#pool.entries().length + this.#recallPool.entries().length;
    this.#deps.logDiag?.("admit", { source, admitted, reason, poolSize });
  }

  #logEval(bundleId: string, decision: "show" | "abstain", viaOrReason: string) {
    this.#lastEvalDiag = {
      decision,
      reason: viaOrReason.slice(0, 64),
      atMs: Math.max(0, Math.floor(this.#clock.now())),
    };
    const t0Size = this.#pool.entries().length;
    this.#deps.logDiag?.("evaluate", {
      bundleId,
      decision,
      viaOrReason,
      poolSize: t0Size + this.#recallPool.entries().length,
      t0Size,
      cloudRankEnabled: !!this.#settings?.fileCloudRankEnabled,
    });
  }

  #onClipboardScreenshot(msg: Extract<SensorToMain, { type: "clipboard_screenshot" }>) {
    const stamp = this.#admissionStamp();
    if (!stamp) return this.#logAdmit("screenshot", false, "policy_disallowed");
    if (this.#sensorPid === undefined || screenshotBlocked(msg, this.#settings))
      return this.#logAdmit(
        "screenshot",
        false,
        this.#sensorPid === undefined ? "no_sensor_pid" : "privacy_blocked"
      );
    if (basename(dirname(msg.path)) !== `comma-clip-shots-${this.#sensorPid}`)
      return this.#logAdmit("screenshot", false, "dir_mismatch");
    void this.#admit(msg.path, "screenshot", this.#lastFocus?.app?.bundleId, stamp, {
      clipShotDir: dirname(msg.path),
      screenshotLabel: formatScreenshotContext([msg.appName, msg.windowTitle]),
    });
  }

  #triggerOcr(path: string, authEpoch: number, label?: string) {
    const host = this.#host();
    if (
      !host.ocrImage ||
      this.#ocrPending.size >= 4 ||
      [...this.#ocrPending.values()].some((p) => p.path === path)
    )
      return;
    const id = `ocr-${++this.#ocrSeq}`;
    const cancel = this.#clock.setTimer(5_000, () => this.#ocrPending.delete(id));
    this.#ocrPending.set(id, { path, authEpoch, ...(label ? { label } : {}), cancel });
    host.ocrImage(id, path);
  }

  #admissionStamp(): AdmissionStamp {
    if (!this.#policyAllows()) return null;
    return {
      authEpoch: this.#governance.authEpoch,
      admissionEpoch: this.#admissionEpoch,
    };
  }

  // Link resolution yields. Check the policy and auth epochs again before either pool sees the file.
  async #admit(
    path: string,
    source: HotFileSource,
    edge: string | undefined,
    stamp: AdmissionStamp,
    {
      recallOnly = false,
      clipShotDir,
      screenshotLabel,
      ...dates
    }: {
      openedAtMs?: number | undefined;
      modifiedAtMs?: number | undefined;
      recallOnly?: boolean;
      clipShotDir?: string | undefined;
      screenshotLabel?: string | undefined;
    } = {}
  ): Promise<"offered" | "unresolved" | "dropped"> {
    if (!stamp) return (this.#logAdmit(source, false, "no_stamp"), "dropped");
    const canonical = await this.#realpath(path);
    const allowedTempDir = clipShotDir ? await this.#realpath(clipShotDir) : undefined;
    if (
      stamp.admissionEpoch !== this.#admissionEpoch ||
      stamp.authEpoch !== this.#governance.authEpoch ||
      !this.#policyAllows()
    )
      return (this.#logAdmit(source, false, "epoch_changed"), "dropped");
    if (!canonical) return (this.#logAdmit(source, false, "unresolved"), "unresolved");
    if (
      clipShotDir &&
      (!allowedTempDir ||
        basename(allowedTempDir) !== `comma-clip-shots-${this.#sensorPid}`)
    )
      return (this.#logAdmit(source, false, "dir_mismatch"), "dropped");
    const unvetoed =
      !!this.#lastFocus &&
      !anchorVetoed(this.#lastFocus, this.#environment, this.#vetoSettings());
    const canOcr = source === "screenshot" && (!!clipShotDir || unvetoed);
    const label =
      screenshotLabel ??
      (canOcr && unvetoed
        ? formatScreenshotContext([
            this.#lastFocus?.app?.name,
            this.#lastFocus?.window?.title,
          ])
        : undefined);
    const entry = (recallOnly ? this.#recallPool : this.#pool).admit({
      path: canonical,
      source,
      sourceEdge: edge,
      ...(allowedTempDir ? { allowedTempDir } : {}),
      ...(label ? { context: label } : {}),
      ...dates,
    });
    if (typeof entry !== "string") {
      entry.directPath = path === canonical;
      if (canOcr) this.#triggerOcr(canonical, stamp.authEpoch, label);
    }
    this.#logAdmit(
      source,
      typeof entry !== "string",
      typeof entry === "string" ? entry : "ok"
    );
    if (source === "ax_document")
      this.#workingSet.observeFront({ kind: "file", key: canonical }, edge ?? null);
    if (source === "clipboard_file_url") this.#workingSet.noteClipboard(canonical);
    if (!recallOnly && typeof entry !== "string" && tierOfSource(source) === "T0")
      this.#maybeReevaluateForFreshEvidence();
    return "offered";
  }

  // Bind each batch to an auth epoch. Stamp each file separately and retry if interrupted.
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
      // A settings or environment change moves the admission epoch while the policy still allows: one more try.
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

  #cutPrewarm() {
    this.#prewarmDue = true;
    if (!this.#prewarm) return;
    this.#prewarm.missed = true;
    this.#prewarm.stop();
  }

  #onFocusMoved(focusChangeEpoch: number) {
    if (!this.#sensor) return;
    this.#cancelInFlightDecision();
    const card = this.#card;
    if (
      card &&
      !card.preview &&
      card.binding.focusAtShow.focusChangeEpoch !== focusChangeEpoch
    )
      this.#hideCard("context_changed");
  }

  #onFocus(raw: SensorFocus) {
    if (!this.#sensor) return;
    // Lane F is for signed-in members only, and nothing is read while paused.
    if (!this.#identity.sessionId || this.#paused) {
      this.#cancelInFlightDecision();
      this.#hideCard("signed_out");
      this.#lastText = "";
      return;
    }
    // Vetoes first: of a vetoed frame only what identifies the place is kept (to tell a context change), never its
    // text, document or page.
    this.#pendingSlack = undefined;
    const veto = hardVeto(raw, this.#environment, this.#vetoSettings());
    const focus = veto ? withoutContent(raw) : raw;
    // Lanes T and R see the window and its anchor URL (never its text), or only that a privacy veto is in force.
    const privacyVetoed = anchorVetoed(raw, this.#environment, this.#vetoSettings());
    const url = raw.window?.anchorUrl;
    const ref = !privacyVetoed && url && slackThread(url);
    if (ref && url && raw.window) {
      const { team, channel } = ref;
      const key = team + "/" + channel;
      const cache = this.#slack;
      let result = cache.get(key);
      cache.delete(key);
      if (typeof result === "number" && this.#monotonicNow() >= result)
        result = undefined;
      if (result !== undefined) cache.set(key, result);
      const resolve = this.#deps.resolveSlack;
      const id = this.workspaceId;
      if (
        result === undefined &&
        resolve &&
        id &&
        this.#featureEnabled &&
        (this.#settings?.fileCloudRankEnabled || this.#anchorObserver?.acceptsAnchors)
      ) {
        const stop = new AbortController();
        const auth = this.#governance.authEpoch;
        const windowId = raw.window.windowId;
        result = "pending";
        if (cache.size >= 512) cache.delete(cache.keys().next().value!);
        cache.set(key, result);
        void withDeadline(
          this.#clock,
          3000,
          resolve(id, team, channel, stop.signal),
          null,
          () => stop.abort()
        ).then((info) => {
          if (auth !== this.#governance.authEpoch || cache.get(key) !== "pending")
            return;
          const pending = this.#pendingSlack;
          if (!info || info === "denied" || !slackArchive(url, info)) {
            const delay = info === "denied" ? 60_000 : 30_000;
            cache.set(key, this.#monotonicNow() + delay);
            return;
          }
          cache.set(key, info);
          if (pending?.key === key && windowId === pending.raw.window?.windowId)
            this.#onFocus(pending.raw);
        });
      }
      if (typeof result !== "object") {
        this.#cancelInFlightDecision();
        this.#latestFocusEligible = false;
        this.#hideCard("context_changed");
        this.#anchorObserver?.focus({
          windowId: raw.window.windowId,
          url: null,
          frame: raw.window.frame,
        });
        if (result === "pending") this.#pendingSlack = { key, raw };
        return;
      }
      raw = { ...raw, window: { ...raw.window, anchorUrl: slackArchive(url, result) } };
    }
    if (privacyVetoed) this.#anchorObserver?.privacyVeto();
    else {
      const lw =
        veto === null &&
        raw.app &&
        raw.element?.editable &&
        typeof raw.element.value === "string"
          ? {
              bundleId: raw.app.bundleId,
              appName: raw.app.name,
              title: raw.window?.title ?? null,
              text: raw.element.value,
              elementHash: raw.elementHash,
            }
          : null;
      this.#anchorObserver?.focus({
        windowId: raw.window?.windowId ?? null,
        url: raw.window?.anchorUrl ?? null,
        frame: raw.window?.frame ?? null,
        localWriting: lw,
      });
    }
    const threadAnchor =
      !privacyVetoed && this.#settings?.fileCloudRankEnabled
        ? readableThread(raw.window?.anchorUrl)
        : undefined;
    // The sensor vetoes browser composers before reading a field. Only a window can host this card.
    const browserThread =
      veto === "not_allowlisted" &&
      !!threadAnchor &&
      !!raw.app &&
      BROWSER_BUNDLE_IDS.includes(raw.app.bundleId) &&
      !!raw.window?.frame &&
      raw.window.frame.width > 0 &&
      raw.window.frame.height > 0 &&
      raw.window.windowId != null;
    const eligible = veto === null || browserThread;
    const bundleId = raw.app?.bundleId ?? null;
    const role = raw.element?.role ?? null;
    this.#lastFocusDiag = {
      bundleId: bundleId?.slice(0, 255) ?? null,
      role: role?.slice(0, 64) ?? null,
      veto: veto?.slice(0, 64) ?? null,
      eligible,
    };
    const diagKey = `${bundleId ?? ""}|${role ?? ""}|${veto ?? ""}|${eligible}`;
    if (diagKey !== this.#lastFocusDiagKey) {
      this.#lastFocusDiagKey = diagKey;
      const t0Size = this.#pool.entries().length;
      this.#deps.logDiag?.("focus", {
        bundleId,
        role,
        veto: veto ?? null,
        eligible,
        poolSize: t0Size + this.#recallPool.entries().length,
        t0Size,
      });
    }
    const wasEligible = this.#latestFocusEligible;
    this.#latestFocusEligible = eligible;
    // A focus that stops being eligible (another field, a tiny box, a veto) ends whatever was in flight for it,
    // without dropping unrelated file/screenshot admissions already in progress.
    if (wasEligible && !eligible) this.#invalidate({ admission: false });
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
    const contextChanged = this.#tracker.observe(focus, threadAnchor?.key);
    const text = focus.element?.value ?? "";
    if (text !== previousText || (threadAnchor && contextChanged))
      this.#lastChangeAtMs = this.#clock.now();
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

    // Only a new context, a new text or a box that just became eligible starts a new decision; a frame that only
    // moved or resized the same box keeps the decision in flight (it shows at the latest frame).
    const newMoment =
      contextChanged || text !== previousText || !wasEligible || !eligible;
    if (newMoment) this.#cancelInFlightDecision();

    // A card leaves with its moment: another window, tab or field, a cleared box, a veto, a box no longer eligible,
    // a text that now names another file or is too long, or a word that takes the wish back. This runs on the
    // focus message itself, well inside 50 ms; a card that no longer fits the text goes and the text is judged again.
    if (this.#card && !this.#card.preview) {
      const card = this.#card;
      if (
        contextChanged ||
        !eligible ||
        focus.window?.windowId !== card.binding.windowId
      )
        this.#hideCard(contextChanged ? "context_changed" : "vetoed");
      else if (hasHardRefusal(text)) this.#hideCard("intent_changed");
      // A ranked card stays only through spacing and punctuation: any other edit, an added clause included ("，等审批
      // 通过以后"), may change what the ranker judged, so the card goes and the settled text is judged again.
      else if (card.via === "T1") {
        if (
          substance(text) !== substance(card.binding.focusAtShow.element?.value ?? "")
        )
          this.#hideCard("text_changed");
        else this.#follow(card, focus);
      } else if (!cardFitsText(card.binding.fileName, text))
        this.#hideCard("target_changed");
      else this.#follow(card, focus);
    }
    if (!newMoment || !eligible || !this.#policyAllows()) return;
    if (this.#card && !this.#card.preview) return;
    const allowShort = browserThread && (contextChanged || !wasEligible);
    const entry = laneFEntry(text, allowShort);
    if (entry.kind === "length") return;
    const lastKeyAtMs = this.#lastChangeAtMs;
    this.#cancelDebounce = this.#clock.setTimer(stableTextDelayMs(focus), () => {
      this.#cancelDebounce = undefined;
      if (entry.kind === "evaluate")
        void this.#evaluate(focus, lastKeyAtMs, threadAnchor);
      else if (this.#policyAllows()) {
        this.#logEval(focus.app?.bundleId ?? "", "abstain", "hard_refusal");
        this.#telemetry.funnel("hard_refusal");
      }
    });
  }

  #maybeReevaluateForFreshEvidence() {
    const focus = this.#lastFocus;
    if (
      !this.#policyAllows() ||
      !this.#latestFocusEligible ||
      this.#card ||
      this.#cancelDebounce ||
      this.#activeEvalSeq !== undefined ||
      !focus ||
      !this.#lastText ||
      this.#clock.now() - this.#lastChangeAtMs > 15_000 ||
      laneFEntry(this.#lastText, false).kind !== "evaluate"
    )
      return;
    if (
      this.#shownMoment?.contextEpoch === this.#tracker.epoch &&
      this.#shownMoment.inputTextHash === inputTextHash(this.#lastText)
    )
      return;
    const threadAnchor =
      !anchorVetoed(focus, this.#environment, this.#vetoSettings()) &&
      this.#settings?.fileCloudRankEnabled
        ? readableThread(focus.window?.anchorUrl)
        : undefined;
    const lastKeyAtMs = this.#lastChangeAtMs;
    this.#cancelDebounce = this.#clock.setTimer(stableTextDelayMs(focus), () => {
      this.#cancelDebounce = undefined;
      void this.#evaluate(focus, lastKeyAtMs, threadAnchor);
    });
  }

  #follow(card: VisibleCard, focus: SensorFocus) {
    const box = cardFrame(focus);
    if (!box) return;
    const placement = cardPlacementFor(focus);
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

  #currentGuard() {
    return {
      authEpoch: this.#governance.authEpoch,
      contextEpoch: this.#tracker.epoch,
      windowId: this.#lastFocus?.window?.windowId ?? null,
      inputTextHash: inputTextHash(this.#lastText),
    };
  }

  async #evaluate(
    focus: SensorFocus,
    lastKeyAtMs: number,
    threadAnchor?: ThreadAnchor
  ) {
    const settings = this.#settings;
    const app = focus.app;
    const element = focus.element;
    const windowId = focus.window?.windowId;
    const frame = cardFrame(focus);
    if (!settings || !app) return;
    if (!frame || windowId == null) {
      this.#logEval(
        app.bundleId,
        "abstain",
        windowId == null ? "no_window_id" : "no_frame"
      );
      return;
    }
    const text = element?.value ?? "";
    const settledAtMs = this.#clock.now();
    const settledAtMonoMs = this.#clock.monotonicNowMs?.() ?? settledAtMs;
    const guard = this.#currentGuard();
    const policyEpoch = this.#policyEpoch;
    const seq = this.#decisionSeq;
    const signal = this.#decisionAbort.signal;
    this.#activeEvalSeq = seq;
    try {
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
      const abstain = (reason: string) => (
        this.#logEval(app.bundleId, "abstain", reason),
        this.#telemetry.outcome("abstained", { reason })
      );
      const blocked =
        this.#governance.showBlocked(app.bundleId) ??
        (this.#arbiter.explicitActive ? "explicit_surface" : null);
      if (blocked) return abstain(blocked);
      const key = scopeKey(
        focus,
        guard.authEpoch,
        guard.contextEpoch,
        focus.veto === "not_allowlisted" ? threadAnchor?.key : undefined
      );
      const peer = peerHash(focus);
      const dismissal = (canonicalPath: string) => ({
        authEpoch: guard.authEpoch,
        appBundleId: app.bundleId,
        peerHash: peer,
        canonicalPath,
        windowId,
      });
      const decision = await this.#engine.decide({
        ...(threadAnchor ? { anchor: threadAnchor } : {}),
        text,
        appBundleId: app.bundleId,
        placeLabels: [app.bundleId],
        scopeKey: key,
        settledAtMs,
        settledAtMonoMs,
        guard,
        isGuardCurrent: current,
        isDismissed: (path) => this.#governance.isDismissed(dismissal(path)),
        localOnly: this.#localOnlyEpoch === guard.contextEpoch,
        localMatchEnabled: settings.fileLocalMatchEnabled,
        cloudRankEnabled: settings.fileCloudRankEnabled,
        // The live switch, not the one the decision started with.
        mayCallCloud: () => current() && !!this.#settings?.fileCloudRankEnabled,
        signal,
      });
      if (decision.kind === "abstain") return abstain(decision.reason);
      if (!current() || this.#card) return abstain("context_moved");
      if (decision.via !== "T1" && !this.#settings?.fileLocalMatchEnabled) return;
      const remainingMs =
        decision.via === "T1"
          ? T1_BUDGET_MS - (this.#monotonicNow() - settledAtMonoMs)
          : THUMBNAIL_TIMEOUT_MS;
      const thumbBudgetMs = Math.max(0, Math.min(THUMBNAIL_TIMEOUT_MS, remainingMs));
      const { candidate } = decision;
      const { file } = candidate;
      const isImage = isThumbnailCandidate(file.ext);
      // A thumbnail reads the image. Reading a file in a folder macOS protects asks the person for that folder (even
      // after `access` said yes, measured on macOS 27), so only a file the person just made, copied or downloaded gets
      // one there; anywhere else, as before.
      const readable =
        file.tier === "T0" || !inAskingFolder(file.path, this.#deps.homeDirectory);
      const thumbnail =
        isImage && readable && thumbBudgetMs > 0
          ? await withDeadline(
              this.#clock,
              thumbBudgetMs,
              this.#deps.thumbnail(file.path, thumbBudgetMs),
              null
            )
          : null;
      const dismissKey = dismissal(file.path);
      if (!this.#canCommitShow(seq, policyEpoch, dismissKey) || !current()) return;
      if (this.#arbiter.requestFileCard() === "suppressed")
        return abstain("explicit_surface");
      const labels = this.#labels();
      const adapter =
        element &&
        verifiedPasteAdapter(this.#adapters, {
          bundleId: app.bundleId,
          role: element.role,
          version: app.appVersion ?? null,
        });
      const cardId = `pf-${guard.authEpoch}-${++this.#cardSeq}`;
      const ageMs = this.#clock.now() - file.lastSeenMs;
      const latest = this.#lastFocus ?? focus;
      const anchor = cardFrame(latest) ?? frame;
      const placement = cardPlacementFor(latest);
      const card: VisibleCard = {
        binding: {
          cardId,
          path: file.path,
          fileName: file.fileName,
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
        mode: adapter ? "attach" : "copy_or_drag",
        preview: false,
        shown: false,
        settledAtMs,
        lastKeyAtMs,
        anchorRect: placement ? withinWindow(anchor, latest.window?.frame) : anchor,
        placement,
      };
      this.#logEval(app.bundleId, "show", decision.via);
      this.#showCard(card, labels, {
        source: file.sources.at(-1),
        ageMs,
        ext: file.ext,
        fileKind: isImage ? "image" : "file",
        thumbnailPngBase64: thumbnail,
      });
    } finally {
      if (this.#activeEvalSeq === seq) {
        this.#activeEvalSeq = undefined;
        const pendingOcr = this.#pendingOcrReeval;
        this.#pendingOcrReeval = undefined;
        if (
          pendingOcr &&
          !this.#card &&
          !this.#cancelDebounce &&
          pendingOcr.authEpoch === this.#governance.authEpoch &&
          pendingOcr.contextEpoch === this.#tracker.epoch &&
          pendingOcr.inputTextHash === inputTextHash(this.#lastText)
        ) {
          this.#maybeReevaluateForFreshEvidence();
        }
      }
    }
  }

  #showCard(
    card: VisibleCard,
    labels: ProactivityLabels,
    details: {
      source: HotFileSource | undefined;
      ageMs: number;
      ext: string;
      fileKind: FileCardShow["fileKind"];
      thumbnailPngBase64: string | null;
    }
  ) {
    const { source, ageMs, ext, fileKind, thumbnailPngBase64 } = details;
    this.#pendingOcrReeval = undefined;
    this.#card = card;
    if (!card.preview)
      card.moment = {
        contextEpoch: this.#tracker.epoch,
        inputTextHash: inputTextHash(this.#lastText),
      };
    const { binding, mode, placement, anchorRect, preview } = card;
    this.#host().show({
      cardId: binding.cardId,
      fileName: binding.fileName,
      fileExtension: ext.toUpperCase(),
      fileKind,
      filePath: binding.path,
      reason: labels.reason(card.via, source, ageMs),
      sourceLabel: labels.source(source),
      ageLabel: labels.age(ageMs),
      thumbnailPngBase64,
      actionMode: mode,
      primaryActionLabel: mode === "attach" ? labels.attach : labels.copy,
      anchorRect,
      ...(placement ? { placement } : {}),
      targetWindowNumber: binding.windowId,
      appearance: this.#deps.appearance?.() ?? "system",
      ...(preview ? { preview: true } : {}),
      dismissLabel: labels.dismiss,
      autoDismissMs: preview ? PREVIEW_AUTO_DISMISS_MS : CARD_AUTO_DISMISS_MS,
    });
    this.#awaitShown(card);
  }

  #monotonicNow() {
    return this.#clock.monotonicNowMs?.() ?? this.#clock.now();
  }

  // A missing receipt releases the card without charging the budget.
  #awaitShown(card: VisibleCard) {
    card.cancelTimer = this.#clock.setTimer(SHOWN_RECEIPT_TIMEOUT_MS, () => {
      if (this.#card === card && !card.shown) this.#hideCard("no_receipt");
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
    if (event.type === "ocrResult") {
      const pending = this.#ocrPending.get(event.requestId);
      if (!pending) return;
      pending.cancel();
      this.#ocrPending.delete(event.requestId);
      if (
        pending.authEpoch !== this.#governance.authEpoch ||
        !this.#policyAllows() ||
        !event.text
      )
        return;
      const summary = formatScreenshotContext(
        pending.label ? [pending.label] : [],
        event.text
      );
      if (summary) {
        this.#pool.setContext(pending.path, summary);
        if (
          this.#activeEvalSeq !== undefined &&
          this.#lastText &&
          !this.#card &&
          laneFEntry(this.#lastText, false).kind === "evaluate"
        ) {
          this.#pendingOcrReeval = {
            authEpoch: this.#governance.authEpoch,
            contextEpoch: this.#tracker.epoch,
            inputTextHash: inputTextHash(this.#lastText),
          };
        } else {
          this.#maybeReevaluateForFreshEvidence();
        }
      }
      return;
    }
    if (event.type === "exited") {
      this.#clearPendingOcr();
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
        card.shown = true;
        card.cancelTimer?.();
        card.cancelTimer = undefined;
        if (card.preview) return;
        if (card.moment) this.#shownMoment = card.moment;
        // Charge only an unoccluded receipt. A receipt does not prove hardware frame presentation.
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
        this.#deps.logDiag?.("host_skipped", { reason: event.reason });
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

  #forgetCard(card: VisibleCard, reason: string) {
    if (this.#card !== card) return;
    this.#card = undefined;
    card.cancelTimer?.();
    this.#arbiter.fileCardHidden();
    if (!card.preview) this.#telemetry.outcome("withdrawn", { reason, via: card.via });
  }

  // Repeat the synchronous guards after any asynchronous thumbnail work.
  #canCommitShow(seq: number, policyEpoch: number, dismissKey: DismissKey) {
    return (
      seq === this.#decisionSeq &&
      this.#isEligibleForSideEffect(policyEpoch) &&
      this.#card === undefined &&
      !this.#governance.isDismissed(dismissKey) &&
      this.#governance.showBlocked(dismissKey.appBundleId) === null
    );
  }

  #hideCard(reason: string, { immediate = true } = {}) {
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
        let accepted = false;
        try {
          const outcome = await this.#paster().attach(card.binding, adapter, {
            onPosted: () => {
              if (this.#card !== card) return;
              accepted = true;
              this.#accept(card);
            },
          });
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
          if (!accepted) this.#accept(card);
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
        const nextCount = result?.changeCount ?? result?.writtenChangeCount;
        if (nextCount != null) this.#clipboardChangeCount = nextCount;
        return result;
      },
      // A restore is its own command: its own request id, the paste's snapshot id.
      restoreClipboard: async (snapshotId) => {
        const result = await this.#sensor?.session?.request<
          Extract<SensorToMain, { type: "restore_result" }>
        >((requestId) => ({ type: "restore_clipboard", requestId, snapshotId }));
        if (result?.changeCount != null)
          this.#clipboardChangeCount = result.changeCount;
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
      diagnostics: {
        lastFocusBundleId: this.#lastFocusDiag?.bundleId ?? null,
        lastFocusRole: this.#lastFocusDiag?.role ?? null,
        lastFocusVeto: this.#lastFocusDiag?.veto ?? null,
        lastFocusEligible: this.#lastFocusDiag?.eligible ?? false,
        poolT0Count: this.#pool.entries().length,
        poolTotalCount: this.#pool.entries().length + this.#recallPool.entries().length,
        lastEvalDecision: this.#lastEvalDiag?.decision ?? null,
        lastEvalReason: this.#lastEvalDiag?.reason ?? null,
        lastEvalAtMs: this.#lastEvalDiag?.atMs ?? null,
      },
    };
  }

  #publish() {
    // While the flag is off the app learns only that Proactivity is off, as `gatedProactivityProvider` answers.
    this.#deps.publish(this.#featureEnabled ? this.#snapshot() : offProactivityState);
  }

  get localPoolSnapshot(): readonly string[] {
    return this.#pool
      .entries()
      .map((file) => `${file.path} ${file.sources.join(",")} ${file.tier}`);
  }

  get recallPoolSnapshot(): readonly string[] {
    return this.#recallPool
      .entries()
      .map((file) => `${file.path} ${file.sources.join(",")}`);
  }

  get heldTextLength() {
    return this.#lastText.length;
  }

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

  async pickAuthorizedDocFolder() {
    const epoch = this.#policyEpoch;
    const path = await this.#deps.pickDocFolder?.().catch(() => null);
    if (!path || !this.#featureEnabled || epoch !== this.#policyEpoch) return null;
    this.#deps.onDocFolderPicked?.(path);
    return { path };
  }

  async pickExcludedApp() {
    return (await this.#deps.pickApp?.().catch(() => null)) ?? null;
  }

  async setPaused({ paused }: { paused: boolean }) {
    if (paused === this.#paused) return { ok: true, pausedByUser: paused };
    this.#paused = paused;
    this.#invalidate();
    await this.#syncSensorLifecycle();
    this.#publish();
    return { ok: true, pausedByUser: this.#paused };
  }

  async previewFileCard({
    variant,
    allowAutoPaste,
    anchorRect,
  }: {
    variant: "image" | "file";
    allowAutoPaste: boolean;
    anchorRect?: FileCardShow["anchorRect"] | undefined;
  }) {
    this.#hideCard("preview_replaced");
    const labels = this.#labels();
    const cardId = `pf-preview-${++this.#cardSeq}`;
    const mode = allowAutoPaste ? "attach" : "copy_or_drag";
    const fileName =
      variant === "image" ? labels.sampleImageName : labels.sampleFileName;
    const ext = variant === "image" ? "png" : "pdf";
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
        focusAtShow: { ...UNREADABLE_FOCUS, veto: "no_focus" },
      },
      via: "T0-A",
      dismissKey: { authEpoch: -1, appBundleId: "", peerHash: "", canonicalPath: "" },
      appName: "",
      mode,
      preview: true,
      shown: false,
      settledAtMs: now,
      lastKeyAtMs: now,
      anchorRect: anchor,
    };
    const image = variant === "image";
    this.#showCard(card, labels, {
      source: image ? "screenshot" : "download_complete",
      ageMs: 0,
      ext,
      fileKind: variant,
      thumbnailPngBase64: image ? (this.#deps.sampleThumbnail?.() ?? null) : null,
    });
    return { shown: true };
  }
}

function withoutContent(focus: SensorFocus): SensorFocus {
  return {
    ...focus,
    window: focus.window
      ? { ...focus.window, documentPath: null, pageOrigin: null, anchorUrl: null }
      : null,
    element:
      focus.element && !BROWSER_BUNDLE_IDS.includes(focus.app?.bundleId ?? "")
        ? { ...focus.element, value: null }
        : null,
  };
}

function substance(text: string) {
  return text.replace(/[\p{P}\p{Z}\s]/gu, "");
}

export function localCardStays(fileName: string, text: string) {
  return !hasHardRefusal(text) && cardFitsText(fileName, text);
}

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

function readableThread(url: string | null | undefined): ThreadAnchor | undefined {
  const parsed = url && parseStrongAnchor(url);
  if (!parsed || !parsed.ok || !fitsAnchorKey(parsed.anchor)) return undefined;
  const type = READABLE_THREAD_TYPES.find((kind) => kind === parsed.anchor.type);
  return type ? { type, key: parsed.anchor.key } : undefined;
}

function cardFrame(focus: SensorFocus) {
  return focus.veto === "not_allowlisted" ? focus.window?.frame : focus.element?.frame;
}

function cardPlacementFor(focus: SensorFocus): FileCardPlacement | undefined {
  if (focus.veto === "not_allowlisted") return { kind: "inside", avoidRect: null };
  const bundleId = focus.app?.bundleId;
  const element = focus.element;
  if (
    !ALLOWED_COMPOSER_BUNDLE_IDS.has(bundleId ?? "") &&
    element?.role === "AXTextArea" &&
    (element.frame?.height ?? 0) >= 240
  )
    return { kind: "inside", avoidRect: element.textBounds ?? null };
  if (
    !bundleId ||
    !WEB_AREA_COMPOSER_BUNDLE_IDS.has(bundleId) ||
    element?.role !== "AXWebArea"
  )
    return undefined;
  return { kind: "inside", avoidRect: element.textBounds ?? null };
}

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

export function configureMessage(
  settings: ProactivitySettings
): Extract<MainToSensor, { type: "configure" }> {
  return {
    type: "configure",
    blockedBundleIds: [...settings.blockedAppBundleIds],
    allowedBundleIds: [...ALLOWED_COMPOSER_BUNDLE_IDS],
    // Browsers allow multiline AXTextArea composers; single-line fields and web areas stay vetoed.
    browserBundleIds: [...BROWSER_BUNDLE_IDS],
    allowedBrowserOriginHosts: [],
    blockedWindowPatterns: settings.blockedWindowPatterns.map((pattern) =>
      pattern.toLowerCase()
    ),
    webAreaComposerBundleIds: [...WEB_AREA_COMPOSER_BUNDLE_IDS],
    allowAllApps: true,
  };
}

export function sensorConfigFits(settings: ProactivitySettings) {
  return (
    settings.blockedAppBundleIds.length <= PROACTIVITY_MAX_BLOCKED_APPS &&
    settings.blockedWindowPatterns.length <= PROACTIVITY_MAX_BLOCKED_WINDOW_PATTERNS &&
    Buffer.byteLength(`${JSON.stringify(configureMessage(settings))}\n`) <=
      SENSOR_MAX_LINE_BYTES
  );
}
