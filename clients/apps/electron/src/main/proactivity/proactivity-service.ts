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
  PROACTIVITY_MAX_BLOCKED_APPS,
  PROACTIVITY_MAX_BLOCKED_WINDOW_PATTERNS,
  type ProactivitySettings,
  type ProactivityState,
} from "@comma/native-bridge";

import { extname } from "node:path";

import type { MainClock } from "../clock";
import {
  ActiveProposalArbiter,
  isPersistedGovernance,
  ProactivityGovernance,
  ProactivityTelemetry,
  type DismissKey,
  type PersistedGovernance,
} from "./arbiter-and-governance";
import type { FileCardHostEvent, FileCardShow } from "./file-card-host-bridge";
import {
  isThumbnailCandidate,
  type SpotlightProbe,
  type StatProbe,
  type ThumbnailProbe,
} from "./file-probes";
import { fileMatchesTargets, parseFileMention } from "./file-target";
import { HotFilePool, type HotFileSource } from "./hot-file-pool";
import {
  kindContradicts,
  LaneFEngine,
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
  BULK_PASTE_CHARS,
  ContextTracker,
  hardVeto,
  hasNegativeIntent,
  isTextEligibleForFileSuggestion,
  inputTextHash,
  looksLikeBulkPaste,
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

/** A running sensor as the service sees it (`SensorProcess` in production). */
export interface SensorHandle {
  start(): Promise<void>;
  stop(): Promise<void>;
  readonly session: Pick<SensorSession, "send" | "request"> | undefined;
}

/** The card host as the service sees it (`FileCardHostBridge` in production). */
export interface FileCardHostLike {
  show(card: Omit<FileCardShow, "type">): void;
  reposition(cardId: string, anchorRect: FileCardShow["anchorRect"]): void;
  updateMode(cardId: string, primaryActionLabel: string, notice: string): void;
  hide(cardId: string, options?: { immediate?: boolean }): void;
  quit(): void;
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
  /** Asks macOS for the Computer Use helper's Accessibility grant only (never Screen Recording). */
  openAccessibilityPermission: () => Promise<boolean>;
  /** The macOS app chooser for Settings' excluded apps. */
  pickApp?: () => Promise<{ bundleId: string; appName: string } | null>;
  /** Folds the Notch's R/T proposal when lane F takes the screen. */
  collapseNotch: () => void;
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

/** How many times Main starts a sensor that went away before it stays in `error`. */
const MAX_SENSOR_RESTARTS = 3;
const SENSOR_RESTART_DELAY_MS = 5_000;
/** A sensor that stayed connected this long has its restart count cleared. */
export const SENSOR_STABLE_MS = 30_000;
/** A suggestion leaves by itself after this long without the pointer on it (the host times it). */
export const CARD_AUTO_DISMISS_MS = 10_000;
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
  lastKeyAtMs: number;
  anchorRect: FileCardShow["anchorRect"];
  cancelTimer?: (() => void) | undefined;
}

export class ProactivityService implements ProactivityProvider {
  readonly #deps: ProactivityServiceDeps;
  readonly #clock: MainClock;
  readonly #pool: HotFilePool;
  readonly #governance: ProactivityGovernance;
  readonly #telemetry: ProactivityTelemetry;
  readonly #engine: LaneFEngine;
  readonly #arbiter: ActiveProposalArbiter;
  readonly #tracker = new ContextTracker();
  readonly #adapters: readonly PasteAdapter[];
  readonly #realpath: (path: string) => Promise<string | null>;
  #settings: ProactivitySettings | undefined;
  #paused = false;
  #sensor: SensorHandle | undefined;
  #cardHost: FileCardHostLike | undefined;
  #stopWatchers: ((() => void) & { reset?(): void }) | undefined;
  #status: ProactivityState["sensorStatus"] = "off";
  #accessibilityGranted = false;
  #environment: DeviceEnvironment = {
    locked: false,
    sessionActive: true,
    screenSharing: false,
  };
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
    this.#engine = new LaneFEngine({
      clock: deps.clock,
      pool: this.#pool,
      statProbe: deps.statProbe,
      spotlight: deps.spotlight,
      fileDecide: deps.fileDecide,
      governance: this.#governance,
      telemetry: this.#telemetry,
      homeDirectory: deps.homeDirectory,
      realpath: this.#realpath,
    });
    this.#arbiter = new ActiveProposalArbiter({
      collapseNotch: deps.collapseNotch,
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
    if (!settings?.sensorEnabled || this.#paused) {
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

  /** REQ-ARCH-03: another account or workspace. Drops the pool, in-flight decisions, the card and every dismissal. */
  authorizationChanged() {
    this.#invalidate();
    // Partial downloads seen under the old account never finish into the new one's T0.
    this.#stopWatchers?.reset?.();
    this.#hideCard("auth_changed", { immediate: true });
    this.#governance.bumpAuthEpoch();
    this.#pool.clear();
    this.#engine.reset();
    this.#tracker.reset();
    this.#lastFocus = undefined;
    this.#lastText = "";
    this.#publish();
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

  /** The Notch shows (or stopped showing) an R or T proposal. */
  setNotchProposalVisible(visible: boolean) {
    this.#arbiter.setNotchProposalVisible(visible);
  }

  async close() {
    await this.#stop({ keepPause: false });
  }

  async #start() {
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
    this.#stopWatchers?.();
    this.#stopWatchers = undefined;
    const sensor = this.#sensor;
    this.#sensor = undefined;
    this.#governance.bumpAuthEpoch();
    this.#pool.clear();
    this.#engine.reset();
    this.#tracker.reset();
    this.#lastFocus = undefined;
    this.#lastText = "";
    this.#clipboardChangeCount = null;
    this.#status = "off";
    this.#restarts = 0;
    if (!keepPause) this.#paused = false;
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
        // Only a sensor that stays up clears the restart count, so a sensor that dies at once cannot restart forever.
        const sensor = this.#sensor;
        this.#cancelStable?.();
        this.#cancelStable = this.#clock.setTimer(SENSOR_STABLE_MS, () => {
          if (this.#sensor === sensor && sensor?.session) this.#restarts = 0;
        });
        this.#publish();
      },
      focus: (focus) => this.#onFocus(focus),
      clipboard: (message) => this.#onClipboard(message),
      environment: (message) => this.#onEnvironment(message),
      closed: () => this.#onSensorClosed(),
    };
  }

  #onSensorClosed() {
    const sensor = this.#sensor;
    if (!sensor || !this.#settings?.sensorEnabled) return;
    this.#invalidate();
    this.#cancelStable?.();
    this.#cancelStable = undefined;
    this.#hideCard("sensor_closed", { immediate: true });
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
    if (changed) this.#invalidate();
    if (!this.#policyAllows()) this.#hideCard("environment", { immediate: true });
    if (this.#status !== "off" && this.#status !== "starting")
      this.#status = this.#runningStatus();
    this.#publish();
  }

  #onClipboard(message: Extract<SensorToMain, { type: "clipboard" }>) {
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
    stamp: AdmissionStamp
  ) {
    if (!stamp) return;
    const canonical = await this.#realpath(path);
    if (
      !canonical ||
      stamp.policyEpoch !== this.#policyEpoch ||
      stamp.authEpoch !== this.#governance.authEpoch ||
      !this.#policyAllows()
    )
      return;
    this.#pool.admit({ path: canonical, source, sourceEdge: edge });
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
    const wasEligible = this.#latestFocusEligible;
    this.#latestFocusEligible = veto === null;
    // A focus that stops being eligible (another field, a tiny box, a veto) ends whatever was in flight for it.
    if (wasEligible && veto) this.#invalidate();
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
    if (!veto && focus.window?.documentPath && focus.app)
      void this.#admit(
        focus.window.documentPath,
        "ax_document",
        focus.app.bundleId,
        this.#admissionStamp()
      );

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
      else if (hasNegativeIntent(text))
        this.#hideCard("intent_changed", { immediate: true });
      else if (!cardFitsText(card.binding.fileName, text))
        this.#hideCard("target_changed", { immediate: true });
      else this.#follow(card, focus);
    }
    if (!newMoment || veto || !this.#policyAllows()) return;
    if (!isTextEligibleForFileSuggestion(text)) return;
    if (this.#card && !this.#card.preview) return;
    const lastKeyAtMs = this.#lastChangeAtMs;
    this.#cancelDebounce = this.#clock.setTimer(stableTextDelayMs(focus), () => {
      this.#cancelDebounce = undefined;
      void this.#evaluate(focus, lastKeyAtMs);
    });
  }

  /** The same box grew or its window moved: the card moves along, with no new entrance and no new budget. */
  #follow(card: VisibleCard, focus: SensorFocus) {
    const frame = focus.element?.frame;
    if (!frame) return;
    const was = card.anchorRect;
    if (
      was.x === frame.x &&
      was.y === frame.y &&
      was.width === frame.width &&
      was.height === frame.height
    )
      return;
    card.anchorRect = frame;
    this.#cardHost?.reposition(card.binding.cardId, frame);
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
    const decision = await this.#engine.decide({
      text,
      appBundleId: app.bundleId,
      placeLabels: [app.bundleId],
      scopeKey: key,
      settledAtMs,
      guard,
      isGuardCurrent: current,
      isDismissed: (path) =>
        this.#governance.isDismissed({
          authEpoch: guard.authEpoch,
          appBundleId: app.bundleId,
          peerHash: peer,
          canonicalPath: path,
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
    const thumbnail = isImage ? await this.#deps.thumbnail(candidate.file.path) : null;
    const dismissKey = {
      authEpoch: guard.authEpoch,
      appBundleId: app.bundleId,
      peerHash: peer,
      canonicalPath: candidate.file.path,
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
      lastKeyAtMs,
      anchorRect: this.#latestAnchor ?? element.frame,
    };
    this.#card = card;
    this.#host().show({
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
      targetWindowNumber: windowId,
      appearance: this.#deps.appearance?.() ?? "system",
      dismissLabel: labels.dismiss,
      autoDismissMs: CARD_AUTO_DISMISS_MS,
    });
    this.#awaitShown(card);
  }

  /** A card that the host never confirms on screen is let go without costing budget. */
  #awaitShown(card: VisibleCard) {
    card.cancelTimer = this.#clock.setTimer(SHOWN_RECEIPT_TIMEOUT_MS, () => {
      if (this.#card === card && !card.shown)
        this.#hideCard("no_receipt", { immediate: true });
    });
  }

  #onHostEvent(event: FileCardHostEvent) {
    const card = this.#card;
    if (event.type === "exited") {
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
        // Only a card the host confirmed ordered in and unoccluded on its first display refresh costs daily budget
        // and records receipt latency; an occluded panel reports `skipped("occluded")` and never reaches here.
        // Because AppKit/display-link cannot prove hardware pixel presentation, `f_t0_stable_to_frame` stays empty
        // in production Main and this receipt is recorded honestly as `f_t0_stable_to_unoccluded_receipt`.
        const now = this.#clock.now();
        this.#governance.recordShown();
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
    this.#governance.recordAccepted(card.binding.appBundleId);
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
    this.#deps.publish(this.#snapshot());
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
      ? { ...focus.window, documentPath: null, pageOrigin: null }
      : null,
    element: focus.element ? { ...focus.element, value: null } : null,
  };
}

/** A card on screen still fits the text: it names no other file, asks for no other kind, and still wants a file. */
export function cardFitsText(fileName: string, text: string) {
  if (!isTextEligibleForFileSuggestion(text)) return false;
  const mention = parseFileMention(text);
  if (
    mention.hasExplicitMention &&
    !fileMatchesTargets(fileName, text, mention.targets)
  )
    return false;
  return !kindContradicts(text, extname(fileName).slice(1).toLowerCase());
}

/** The sensor's configure for `settings`: the person's lists as they are (never trimmed or cut). */
function configureMessage(
  settings: ProactivitySettings
): Extract<MainToSensor, { type: "configure" }> {
  return {
    type: "configure",
    blockedBundleIds: [...settings.blockedAppBundleIds],
    allowedBundleIds: [...ALLOWED_COMPOSER_BUNDLE_IDS],
    // PR 1 reads no browser at all.
    browserBundleIds: [],
    allowedBrowserOriginHosts: [],
    blockedWindowPatterns: settings.blockedWindowPatterns.map((pattern) =>
      pattern.toLowerCase()
    ),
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
