import { getWorkspaceCapabilities } from "@comma/core/contract";
import {
  browserCookieImportInputSchema,
  browserSitePermissionsInputSchema,
  type BrowserCookieImportInput,
  type BrowserCookieImportResult,
  type BrowserImportProfiles,
  type BrowserSitePermissionsInput,
  type BrowserSitePermissionsResult,
} from "@comma/native-bridge";
import {
  browserAgentControlConsolePrefix,
  browserSidebarCaptureInputSchema,
  browserSidebarCloseInputSchema,
  browserInspectionComposerConsolePrefix,
  browserSidebarInspectInputSchema,
  browserSidebarInspectResultSchema,
  browserSidebarNavigateInputSchema,
  browserSidebarOpenInputSchema,
  browserSidebarCloseTabRequestSchema,
  browserSidebarOpenTabRequestSchema,
  browserSidebarSetAgentControlInputSchema,
  browserSidebarUpdateInputSchema,
  maxBrowserSidebarFaviconBytes,
  maxBrowserSidebarFaviconDataUrlLength,
  maxBrowserSidebarSessionsPerOwner,
  type BrowserSidebarAgentControl,
  type BrowserSidebarCaptureInput,
  type BrowserSidebarCaptureResult,
  type BrowserSidebarCloseInput,
  type BrowserSidebarCloseTabRequest,
  type BrowserSidebarCornerRadii,
  type BrowserSidebarInspectInput,
  type BrowserSidebarInspectResult,
  type BrowserSidebarNavigateInput,
  type BrowserSidebarOpenInput,
  type BrowserSidebarOpenTabRequest,
  type BrowserSidebarSetAgentControlInput,
  type BrowserSidebarState,
  type BrowserSidebarUpdateInput,
  type CommaClientSettings,
  type SurfaceBounds,
} from "@comma/native-bridge";
import type { Session } from "electron";
import { clockTimeoutSignal, realMainClock, type MainClock } from "../../clock";
import type { BrowserSitePermissions } from "./site-permissions";
import {
  importBrowserCookies,
  listBrowserImportProfiles,
  type BrowserImportPlatform,
} from "./browser-import";
import type { HybridPasskeys } from "./hybrid";
import { BrowserMeetingProbe } from "./meeting-presence";
import { BrowserTabPasskeys } from "./passkeys";
import {
  BROWSER_AGENT_COMMAND_TIMEOUT_MS,
  BROWSER_AGENT_PRESENCE_IDLE_MS,
  BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
  BrowserAgentError,
  BrowserAgentSession,
  type BrowserAgentInput,
  type BrowserAgentOperation,
  type BrowserAgentPoint,
  type BrowserAgentRefs,
} from "./agent";
import { randomUUID } from "node:crypto";
import { getCurrentNativeCallerContext } from "../ipc";
import type { NativeSurfaceService } from "../surfaces";
import { isAllowedUrl } from "../../security";
import {
  browserSidebarElementInspectorCancelSource,
  browserSidebarElementInspectorHighlightSource,
  browserSidebarElementInspectorRectSource,
  browserSidebarElementInspectorSource,
} from "./element-inspector";

export const BROWSER_SIDEBAR_PARTITION = "persist:comma-browser-sidebar";
const BROWSER_SIDEBAR_TEAM_PARTITION_PREFIX = "persist:comma-browser-sidebar-ws-";
const BROWSER_SIDEBAR_ROLE = "browser-sidebar";

/**
 * Returns the Electron session partition for `workspace`. Personal/standard
 * workspaces keep `BROWSER_SIDEBAR_PARTITION` so existing sign-ins remain
 * intact; each team workspace gets its own persistent partition so cookies,
 * localStorage, and imported browser sessions never bleed between Personal and
 * Team (or across different Team organizations).
 */
export function browserSidebarPartition(
  workspace?:
    | { id?: string | null | undefined; kind?: string | null | undefined }
    | null
    | undefined
): string {
  if (workspace?.id && getWorkspaceCapabilities(workspace).has("isolatedBrowser")) {
    const safeId = workspace.id.replace(/[^A-Za-z0-9_-]/g, "_");
    if (safeId.length > 0) return `${BROWSER_SIDEBAR_TEAM_PARTITION_PREFIX}${safeId}`;
  }
  return BROWSER_SIDEBAR_PARTITION;
}

export function browserSidebarWebPreferences(
  partition: string = BROWSER_SIDEBAR_PARTITION
) {
  return {
    ...BROWSER_SIDEBAR_WEB_PREFERENCES,
    partition,
  } as const;
}
const BROWSER_SIDEBAR_CLOSE_CONFIRMATION_TIMEOUT_MS = 250;
const BROWSER_SIDEBAR_CAPTURE_ATTEMPTS = 3;

/**
 * A capture the renderer gets no stand-in for: it hides the live view
 * without one, and this reason is the only trace of why.
 */
function standInUnavailable(reason: string) {
  console.warn(`Browser sidebar stand-in unavailable: ${reason}.`);
  return { status: "unavailable" as const };
}
// The longest edge a model reads an image at; a larger capture is scaled down.
const BROWSER_INSPECTION_SCREENSHOT_MAX_EDGE = 1568;
export const CLIENT_CDP_TIMEOUT_MS = 10_000;
export const CLIENT_BROWSER_OPEN_TIMEOUT_MS = 10_000;
export const CLIENT_BROWSER_CLOSE_TIMEOUT_MS = 10_000;
export const CLIENT_AGENT_PRESENCE_IDLE_MS = BROWSER_AGENT_PRESENCE_IDLE_MS;
const CLIENT_SCREENSHOT_MAX_BYTES = 5 * 1024 * 1024;
const CLIENT_SCREENSHOT_MAX_BASE64_CHARS =
  Math.ceil(CLIENT_SCREENSHOT_MAX_BYTES / 3) * 4;
const CLIENT_BROWSER_OWNER_WINDOW_ID = "win_main";
// Blink's transient user activation lifetime. Chromium's own popup blocker
// spends that activation on the first window a gesture opens; Electron routes
// every request to `setWindowOpenHandler` without consulting it, so the sidebar
// reconstructs the rule itself in `installBrowserSidebarSecurity`.
const BROWSER_SIDEBAR_USER_ACTIVATION_TIMEOUT_MS = 5_000;
const BROWSER_SIDEBAR_FAVICON_FETCH_TIMEOUT_MS = 5_000;
export const BROWSER_SIDEBAR_WEB_PREFERENCES = {
  contextIsolation: true,
  nodeIntegration: false,
  // Runs the page preload in iframes too, so an embedded sign-in form gets the
  // same WebAuthn guard. The sandbox keeps Node.js out of every frame.
  nodeIntegrationInSubFrames: true,
  partition: BROWSER_SIDEBAR_PARTITION,
  sandbox: true,
  webSecurity: true,
  webviewTag: false,
} as const;
export const BROWSER_INSPECTION_COMPOSER_WEB_PREFERENCES = {
  contextIsolation: true,
  nodeIntegration: false,
  partition: "",
  sandbox: true,
  webSecurity: true,
  webviewTag: false,
} as const;
const BROWSER_INSPECTION_COMPOSER_NAVIGATION_ORIGINS = new Set(["assets://."]);
// The CDP domains an agent may drive a tab with: the tab's own page, DOM and
// input. Every other domain — Network, Storage, Fetch, IO, Browser, Target,
// Tethering, Tracing, WebAuthn, … — reads or writes outside that tab's web
// context: cookies of every origin in the shared partition, local files,
// downloads or new targets, so an allowlist (not a denylist) decides.
const CLIENT_CDP_ALLOWED_DOMAINS = new Set([
  "Input",
  "Runtime",
  "DOM",
  "Page",
  "Emulation",
  "CSS",
  "Log",
  "DOMSnapshot",
]);
// Methods inside allowed domains that still cross the tab's boundary: local
// file attachment, downloads into the user's filesystem, and the Page
// methods that reach past this tab or this navigation — every origin's
// cookies, script that survives into later cross-origin navigations, CSP
// turned off, intercepting file chooser dialogs.
const CLIENT_CDP_BLOCKED_METHODS = new Set([
  "DOM.setFileInputFiles",
  // Input.dispatchDragEvent attaches params.data.files entries to the page's
  // DataTransfer: an absolute local path there is the same local file
  // attachment DOM.setFileInputFiles does.
  "Input.dispatchDragEvent",
  "Page.setDownloadBehavior",
  "Page.getCookies",
  "Page.deleteCookie",
  "Page.addScriptToEvaluateOnNewDocument",
  "Page.addScriptToEvaluateOnLoad",
  "Page.removeScriptToEvaluateOnNewDocument",
  "Page.setInterceptFileChooserDialog",
  "Page.setBypassCSP",
]);

function assertClientCdpMethod(method: string) {
  if (!/^[A-Z][A-Za-z0-9]*\.[A-Za-z][A-Za-z0-9]*$/.test(method)) {
    throw new Error("Invalid CDP method.");
  }
  const domain = method.split(".", 1)[0]!;
  if (!CLIENT_CDP_ALLOWED_DOMAINS.has(domain)) {
    throw new Error("This CDP domain is unavailable for in-app browser control.");
  }
  if (CLIENT_CDP_BLOCKED_METHODS.has(method)) {
    throw new Error("This CDP method is unavailable for in-app browser control.");
  }
}

interface NavigationEvent {
  isMainFrame?: boolean | undefined;
  preventDefault(): void;
  url: string;
}

type BrowserSidebarSessionLike = Pick<
  Session,
  "fetch" | "setPermissionCheckHandler" | "setPermissionRequestHandler"
>;

interface BrowserSidebarKeyboardInputLike {
  alt?: boolean | undefined;
  control?: boolean | undefined;
  key?: string | undefined;
  meta?: boolean | undefined;
  type?: string | undefined;
}

interface BrowserSidebarMouseInputLike {
  type?: string | undefined;
}

interface BrowserSidebarImageLike {
  getSize(): { height: number; width: number };
  resize(options: {
    height: number;
    quality: "best";
    width: number;
  }): BrowserSidebarImageLike;
  toPNG(): Uint8Array;
}

interface BrowserSidebarWebContentsLike {
  readonly id: number;
  readonly session: BrowserSidebarSessionLike;
  readonly navigationHistory: {
    canGoBack(): boolean;
    canGoForward(): boolean;
    goBack(): void;
    goForward(): void;
  };
  readonly debugger?: {
    attach(protocolVersion?: string): void;
    detach(): void;
    isAttached(): boolean;
    on(
      event: "message",
      listener: (event: unknown, method: string, params: unknown) => void
    ): unknown;
    on(event: "detach", listener: (event: unknown, reason: string) => void): unknown;
    removeListener(
      event: "message",
      listener: (event: unknown, method: string, params: unknown) => void
    ): unknown;
    removeListener(
      event: "detach",
      listener: (event: unknown, reason: string) => void
    ): unknown;
    sendCommand(
      method: string,
      commandParams?: Record<string, unknown>
    ): Promise<unknown>;
  };
  capturePage(rect?: SurfaceBounds): Promise<BrowserSidebarImageLike>;
  close(options: { waitForBeforeUnload: boolean }): void;
  executeJavaScript(source: string): Promise<unknown>;
  /** The top frame. Absent in tests that do not answer passkey requests. */
  readonly mainFrame?: {
    readonly origin: string;
    executeJavaScript(source: string): Promise<unknown>;
  } | null;
  focus(): void;
  getOSProcessId(): number;
  getTitle(): string;
  getURL(): string;
  getZoomFactor(): number;
  isLoading(): boolean;
  isDestroyed(): boolean;
  loadURL(url: string): Promise<unknown>;
  on(
    event:
      | "did-fail-load"
      | "did-navigate"
      | "did-navigate-in-page"
      | "did-start-navigation"
      | "did-start-loading"
      | "did-stop-loading"
      | "dom-ready"
      | "page-favicon-updated"
      | "page-title-updated"
      | "render-process-gone",
    listener: (...args: unknown[]) => void
  ): unknown;
  on(event: "destroyed", listener: () => void): unknown;
  on(event: "console-message", listener: (...args: unknown[]) => void): unknown;
  on(
    event: "will-frame-navigate" | "will-navigate" | "will-redirect",
    listener: (event: NavigationEvent, url?: string) => void
  ): unknown;
  on(
    event: "before-input-event",
    listener: (event: unknown, input: BrowserSidebarKeyboardInputLike) => void
  ): unknown;
  on(
    event: "before-mouse-event",
    listener: (event: unknown, input: BrowserSidebarMouseInputLike) => void
  ): unknown;
  on(
    event: "did-create-window",
    listener: (window: { webContents: BrowserSidebarWebContentsLike }) => void
  ): unknown;
  reload(): void;
  setWindowOpenHandler(
    handler: (details: WindowOpenDetails) => WindowOpenResponse
  ): void;
  stop(): void;
}

interface WindowOpenDetails {
  url: string;
}

type WindowOpenResponse =
  | { action: "deny" }
  | {
      action: "allow";
      overrideBrowserWindowOptions: {
        webPreferences: ReturnType<typeof browserSidebarWebPreferences>;
      };
    };

export interface BrowserSidebarNativeViewLike {
  getBounds(): SurfaceBounds;
  getVisible(): boolean;
  setBounds(bounds: SurfaceBounds): void;
  setVisible(visible: boolean): void;
  setBackgroundColor?(color: string): void;
}

export interface BrowserSidebarViewLike extends BrowserSidebarNativeViewLike {
  readonly webContents: BrowserSidebarWebContentsLike;
  /** What the window holds when the page sits in a clip (`browser-sidebar-view.ts`). */
  readonly nativeView?: BrowserSidebarNativeViewLike;
  /** Rounds the page's corners from its next bounds on. A view without it stays square. */
  setCornerRadii?(radii: BrowserSidebarCornerRadii): void;
}

const squareCorners: BrowserSidebarCornerRadii = {
  bottomLeft: 0,
  bottomRight: 0,
  topLeft: 0,
  topRight: 0,
};

/** Places a page with the shape the renderer gave its bounds. */
function placeView(
  view: BrowserSidebarViewLike,
  bounds: SurfaceBounds,
  cornerRadii: BrowserSidebarCornerRadii = squareCorners
) {
  view.setCornerRadii?.(cornerRadii);
  view.setBounds(bounds);
}

interface BrowserInspectionComposer {
  finish(result: BrowserInspectionComposerResult): Promise<void>;
  position(): void;
  selection: Extract<BrowserSidebarInspectResult, { status: "selected" }>;
  view: BrowserSidebarViewLike;
}

type BrowserInspectionComposerResult =
  | BrowserSidebarInspectResult
  | { status: "reselect" };

type BrowserSidebarHistoryAction = Exclude<
  BrowserSidebarNavigateInput["action"],
  "stop"
>;

interface BrowserInspectionComposerSurface {
  height: number;
  ready: Promise<boolean>;
  rendererLoading: boolean;
  view: BrowserSidebarViewLike;
  webContents: BrowserSidebarWebContentsLike;
}

const AGENT_CONTROL_OVERLAY_STARTUP_TIMEOUT_MS = 3_000;

interface BrowserAgentControlOverlaySurface {
  activeSessionId?: string | undefined;
  cancelExitTimer?: (() => void) | undefined;
  cancelReadyTimer?: (() => void) | undefined;
  confirmedPresented: boolean;
  exitGeneration: number;
  exiting: boolean;
  height: number;
  lastAgentControl?: BrowserSidebarAgentControl | undefined;
  lastPayloadJson?: string | undefined;
  layoutReady: boolean;
  loadGeneration: number;
  owner: BrowserSidebarOwnerWindowLike;
  ownerWindowId: string;
  pendingEnterAnimation: boolean;
  ready: boolean;
  stateGeneration: number;
  view: BrowserSidebarViewLike;
  visible: boolean;
  webContents: BrowserSidebarWebContentsLike;
  width: number;
}

export interface BrowserSidebarOwnerWindowLike {
  readonly contentView: {
    addChildView(view: BrowserSidebarNativeViewLike): void;
    removeChildView(view: BrowserSidebarNativeViewLike): void;
  };
  isDestroyed?(): boolean;
  readonly webContents?: {
    on(
      event: "did-start-navigation" | "render-process-gone",
      listener: (...args: unknown[]) => void
    ): unknown;
    removeListener(
      event: "did-start-navigation" | "render-process-gone",
      listener: (...args: unknown[]) => void
    ): unknown;
  };
}

export interface BrowserSidebarProvider {
  listImportProfiles(
    input: void
  ): Promise<BrowserImportProfiles> | BrowserImportProfiles;
  importCookies(
    input: BrowserCookieImportInput
  ): Promise<BrowserCookieImportResult> | BrowserCookieImportResult;
  showPermissions(
    input: BrowserSitePermissionsInput
  ): Promise<BrowserSitePermissionsResult> | BrowserSitePermissionsResult;
  capture(
    input: BrowserSidebarCaptureInput
  ): Promise<BrowserSidebarCaptureResult> | BrowserSidebarCaptureResult;
  close(
    input: BrowserSidebarCloseInput
  ): Promise<BrowserSidebarState> | BrowserSidebarState;
  dismissPasskey(
    input: BrowserSidebarCloseInput
  ): Promise<BrowserSidebarState> | BrowserSidebarState;
  setAgentControl(
    input: BrowserSidebarSetAgentControlInput
  ): Promise<BrowserSidebarState> | BrowserSidebarState;
  inspect(
    input: BrowserSidebarInspectInput
  ): Promise<BrowserSidebarInspectResult> | BrowserSidebarInspectResult;
  navigate(
    input: BrowserSidebarNavigateInput
  ): Promise<BrowserSidebarState> | BrowserSidebarState;
  open(
    input: BrowserSidebarOpenInput
  ): Promise<BrowserSidebarState> | BrowserSidebarState;
  update(
    input: BrowserSidebarUpdateInput
  ): Promise<BrowserSidebarState> | BrowserSidebarState;
}

interface AgentPresenceState {
  cancelTimer: () => void;
  entered: boolean;
  generation: number;
  inFlight: number;
  releaseDetachListener: () => void;
}

interface ActiveBrowserSidebar {
  /** The document the agent's element refs belong to, and the next ref. */
  agentRefs?: BrowserAgentRefs | undefined;
  /** Where the agent's cursor last was in the tab, kept across its documents. */
  agentCursor?: BrowserAgentPoint | undefined;
  /** Persistent per-tab agent presence lease: keeps CDP attached & glow steady. */
  agentPresence?: AgentPresenceState | undefined;
  /** True while the user explicitly clicked Take control to hold the tab from the agent. */
  agentControlTaken: boolean;
  /** True after this tab's floating agent-control overlay has already been presented in the current control span. */
  agentControlOverlayPresented: boolean;
  /** True after the floating overlay failed during this tab's current control span and degraded to inline fallback. */
  agentControlOverlayUnavailable: boolean;
  /** Monotonic counter incremented when the user explicitly returns control to the agent. */
  agentControlReturnRevision: number;
  /** Monotonic token incremented whenever presence starts, renews or ends. */
  agentPresenceGeneration: number;
  /** The agent's session, kept attached across active presence and waiting dialogs. */
  agentSession?: BrowserAgentSession | undefined;
  /** Nesting depth of synthetic CDP Input.* calls, excluded from human takeover. */
  agentSyntheticInputDepth: number;
  closing: boolean;
  closePromise?: Promise<void> | undefined;
  destructionObserved: Promise<void>;
  /** The committed document's icon as a bounded `data:image/*` URL. */
  favicon?: string | undefined;
  /** Aborts the reads of the previous icon list when a new list arrives. */
  faviconFetch?: AbortController | undefined;
  faviconSourceUrl?: string | undefined;
  id: string;
  inspectionGeneration: number;
  inspectionPageGeneration?: number | undefined;
  inspectionComposerSurface?: BrowserInspectionComposerSurface | undefined;
  markDestructionObserved(): void;
  navigationGeneration: number;
  navigationPendingGeneration?: number | undefined;
  navigationRevision: number;
  navigationResumeUrl?: string | undefined;
  /** A back, forward or reload asked for whose page has not stopped loading: hiding the view stops it. */
  navigationPendingAction?: BrowserSidebarHistoryAction | undefined;
  /** The stopped back, forward or reload to repeat when the view shows again. */
  navigationResumeAction?: BrowserSidebarHistoryAction | undefined;
  navigationUrl?: string | undefined;
  navigationUrlGeneration?: number | undefined;
  inspectionComposer?: BrowserInspectionComposer | undefined;
  owner: BrowserSidebarOwnerWindowLike;
  ownerWindowId: string;
  partition: string;
  /** Answers the page's passkey requests with a phone, where available. */
  passkeys?: BrowserTabPasskeys | undefined;
  reason?: string | undefined;
  sessionId: string;
  tabId: string;
  url: string;
  view: BrowserSidebarViewLike;
  visible: boolean;
  webContents: BrowserSidebarWebContentsLike;
}

export interface ClientBrowserTarget {
  tabId: string;
  title: string;
  url: string;
  visible: boolean;
}

interface PendingClientTabOpen {
  ownerWindowId: string;
  reject(error: Error): void;
  resolve(target: ClientBrowserTarget): void;
  cancelTimer: () => void;
}

interface PendingClientTabClose {
  ownerWindowId: string;
  promise: Promise<void>;
  reject(error: Error): void;
  resolve(): void;
  cancelTimer: () => void;
}

interface BrowserSidebarSurfaces {
  registerView(
    registration: Parameters<NativeSurfaceService["registerView"]>[0]
  ): Promise<void> | void;
  state(): ReturnType<NativeSurfaceService["state"]>;
  unregisterView(viewId: string, expectedView?: object): Promise<void> | void;
  updateView(
    viewId: string,
    expectedView: object,
    patch: Parameters<NativeSurfaceService["updateView"]>[2]
  ): Promise<boolean> | boolean;
}

export class NativeBrowserSidebarService implements BrowserSidebarProvider {
  readonly #activeByTabId = new Map<string, ActiveBrowserSidebar>();
  readonly #activeByOwnerWindowId = new Map<
    string,
    Map<string, ActiveBrowserSidebar>
  >();
  readonly #createView: (
    ownerWindowId: string,
    partition: string
  ) => BrowserSidebarViewLike;
  readonly #resolvePartition: () => string;
  readonly #ensurePartitionReady: ((partition: string) => void) | undefined;
  readonly #clearPartitionStorage: ((partition: string) => Promise<void>) | undefined;
  readonly #resolveBrowserImport:
    | ((partition: string) => BrowserImportPlatform | undefined)
    | undefined;
  readonly #createComposerView: (() => BrowserSidebarViewLike) | undefined;
  readonly #composerUrl: string | undefined;
  readonly #createAgentControlOverlayView: (() => BrowserSidebarViewLike) | undefined;
  readonly #agentControlOverlayUrl: string | undefined;
  readonly #getClientSettings: (() => CommaClientSettings | undefined) | undefined;
  readonly #releaseClientSettingsListener: (() => void) | undefined;
  #latestClientSettings: CommaClientSettings | undefined;
  readonly #agentControlOverlayByOwnerWindowId = new Map<
    string,
    BrowserAgentControlOverlaySurface
  >();
  #nextAgentControlReturnRevision = 0;
  readonly #getCallerWindowId: () => string;
  readonly #operationTailByOwnerWindowId = new Map<string, Promise<void>>();
  readonly #clientOperationTailByTabId = new Map<string, Promise<void>>();
  readonly #releaseOwnerLifecycleByWindowId = new Map<string, () => void>();
  readonly #onStateChanged:
    | ((ownerWindowId: string, state: BrowserSidebarState) => Promise<void> | void)
    | undefined;
  readonly #onClientOpenTabRequested:
    | ((ownerWindowId: string, request: BrowserSidebarOpenTabRequest) => boolean)
    | undefined;
  readonly #pendingClientTabOpens = new Map<string, PendingClientTabOpen>();
  readonly #onClientCloseTabRequested:
    | ((ownerWindowId: string, request: BrowserSidebarCloseTabRequest) => boolean)
    | undefined;
  readonly #pendingClientTabCloses = new Map<string, PendingClientTabClose>();
  readonly #releaseOwnerWindowListener: (() => void) | undefined;
  readonly #resolveOwnerWindow: (
    windowId: string
  ) => BrowserSidebarOwnerWindowLike | undefined;
  readonly #surfaces: BrowserSidebarSurfaces;
  readonly #sitePermissions: BrowserSitePermissions | undefined;
  readonly #handleAppLink: ((url: string) => boolean) | undefined;
  readonly #browserImport: BrowserImportPlatform | undefined;
  #cookieImport: Promise<BrowserCookieImportResult> | undefined;
  readonly #hybridPasskeys: HybridPasskeys | undefined;
  /** The session each owner window shows last, even while an overlay hides it. */
  readonly #foregroundSessionIds = new Map<string, string>();
  #disposed = false;
  readonly #meetingProbe: BrowserMeetingProbe;
  readonly #clock: MainClock;

  async showPermissions(
    input: BrowserSitePermissionsInput
  ): Promise<BrowserSitePermissionsResult> {
    const parsed = browserSitePermissionsInputSchema.parse(input);
    const active = this.#active(this.#getCallerWindowId(), parsed.sessionId);
    if (!active || active.closing || !this.#sitePermissions)
      return {
        status: "unavailable",
        code: "tab_unavailable",
        reason: "The page menu is unavailable for this tab.",
      };
    return this.#sitePermissions.showSettings(active.webContents, parsed.anchor);
  }

  async listImportProfiles(): Promise<BrowserImportProfiles> {
    const platform = this.#browserImportForCurrentPartition();
    if (!platform) return { profiles: [] };
    return { profiles: await listBrowserImportProfiles(platform) };
  }

  /**
   * One import at a time: the keychain prompt and the cookie writes of a
   * second request would interleave with the first.
   */
  async importCookies(
    input: BrowserCookieImportInput
  ): Promise<BrowserCookieImportResult> {
    const parsed = browserCookieImportInputSchema.parse(input);
    const platform = this.#browserImportForCurrentPartition();
    if (!platform) return { status: "unavailable" };
    if (this.#cookieImport) return { status: "busy" };
    const running = importBrowserCookies(platform, parsed).catch(
      (): BrowserCookieImportResult => ({ status: "failed" })
    );
    this.#cookieImport = running;
    try {
      return await running;
    } finally {
      this.#cookieImport = undefined;
    }
  }

  #browserImportForCurrentPartition(): BrowserImportPlatform | undefined {
    const partition = this.#resolvePartition();
    return this.#resolveBrowserImport
      ? this.#resolveBrowserImport(partition)
      : this.#browserImport;
  }

  constructor({
    browserImport,
    clearPartitionStorage,
    clock = realMainClock,
    createView,
    ensurePartitionReady,
    hybridPasskeys,
    resolveBrowserImport,
    resolvePartition,
    sitePermissions,
    handleAppLink,
    createComposerView,
    composerUrl,
    createAgentControlOverlayView,
    agentControlOverlayUrl,
    getClientSettings,
    subscribeClientSettings,
    getCallerWindowId = () => getCurrentNativeCallerContext().windowId,
    onClientCloseTabRequested,
    onClientOpenTabRequested,
    onStateChanged,
    onOwnerWindowUnregistered,
    resolveOwnerWindow,
    surfaces,
  }: {
    /** Absent where cookies cannot be imported, such as on other platforms. */
    browserImport?: BrowserImportPlatform | undefined;
    clearPartitionStorage?: ((partition: string) => Promise<void>) | undefined;
    clock?: MainClock | undefined;
    sitePermissions?: BrowserSitePermissions | undefined;
    handleAppLink?: ((url: string) => boolean) | undefined;
    createView: (ownerWindowId: string, partition: string) => BrowserSidebarViewLike;
    ensurePartitionReady?: ((partition: string) => void) | undefined;
    /** Absent where no phone can answer, such as without Bluetooth. */
    hybridPasskeys?: HybridPasskeys | undefined;
    resolveBrowserImport?:
      | ((partition: string) => BrowserImportPlatform | undefined)
      | undefined;
    resolvePartition?: (() => string) | undefined;
    createComposerView?: (() => BrowserSidebarViewLike) | undefined;
    composerUrl?: string | undefined;
    createAgentControlOverlayView?: (() => BrowserSidebarViewLike) | undefined;
    agentControlOverlayUrl?: string | undefined;
    getClientSettings?: (() => CommaClientSettings | undefined) | undefined;
    subscribeClientSettings?:
      | ((listener: (settings: CommaClientSettings) => void) => () => void)
      | undefined;
    getCallerWindowId?: (() => string) | undefined;
    onClientCloseTabRequested?:
      | ((ownerWindowId: string, request: BrowserSidebarCloseTabRequest) => boolean)
      | undefined;
    onClientOpenTabRequested?:
      | ((ownerWindowId: string, request: BrowserSidebarOpenTabRequest) => boolean)
      | undefined;
    onStateChanged?:
      | ((ownerWindowId: string, state: BrowserSidebarState) => Promise<void> | void)
      | undefined;
    onOwnerWindowUnregistered?:
      | ((listener: (windowId: string) => void) => () => void)
      | undefined;
    resolveOwnerWindow: (windowId: string) => BrowserSidebarOwnerWindowLike | undefined;
    surfaces: BrowserSidebarSurfaces;
  }) {
    this.#browserImport = browserImport;
    this.#clearPartitionStorage = clearPartitionStorage;
    this.#clock = clock;
    this.#meetingProbe = new BrowserMeetingProbe({ clock });
    this.#createView = createView;
    this.#ensurePartitionReady = ensurePartitionReady;
    this.#hybridPasskeys = hybridPasskeys;
    this.#resolveBrowserImport = resolveBrowserImport;
    this.#resolvePartition = resolvePartition ?? (() => BROWSER_SIDEBAR_PARTITION);
    this.#sitePermissions = sitePermissions;
    this.#handleAppLink = handleAppLink;
    this.#createComposerView = createComposerView;
    this.#composerUrl = composerUrl;
    this.#createAgentControlOverlayView = createAgentControlOverlayView;
    this.#agentControlOverlayUrl = agentControlOverlayUrl;
    this.#getClientSettings = getClientSettings;
    this.#latestClientSettings = getClientSettings?.();
    this.#getCallerWindowId = getCallerWindowId;
    this.#onClientCloseTabRequested = onClientCloseTabRequested;
    this.#onClientOpenTabRequested = onClientOpenTabRequested;
    this.#onStateChanged = onStateChanged;
    this.#resolveOwnerWindow = resolveOwnerWindow;
    this.#surfaces = surfaces;
    this.#releaseClientSettingsListener = subscribeClientSettings?.((settings) => {
      this.#latestClientSettings = settings;
      for (const ownerWindowId of this.#agentControlOverlayByOwnerWindowId.keys()) {
        this.#syncAgentControlOverlay(ownerWindowId);
      }
    });
    this.#releaseOwnerWindowListener = onOwnerWindowUnregistered?.((windowId) => {
      void this.disposeOwner(windowId).catch(() => undefined);
    });
  }

  /** Main composition only; this is not exposed as a renderer capability. */
  async readMeetings() {
    const tabs = this.#activeByOwnerWindowId.get(CLIENT_BROWSER_OWNER_WINDOW_ID);
    const pages = [...(tabs?.values() ?? [])]
      .filter((tab) => !tab.closing)
      .map((tab) => ({
        id: String(tab.webContents.id),
        tabId: tab.sessionId,
        visible: tab.view.getVisible(),
        contents: tab.webContents,
      }));
    return this.#meetingProbe.read(pages);
  }

  /**
   * Requests one real renderer tab and settles only when that same tab has
   * created its Main-owned WebContentsView and completed its first navigation.
   * The wait is event-driven and bounded; no target polling or "most recent
   * tab" inference is involved.
   */
  async openClientTab(input: { url: string }): Promise<ClientBrowserTarget> {
    this.#requireAvailable();
    const tabId = randomUUID();
    const request = browserSidebarOpenTabRequestSchema.parse({
      tabId,
      url: input.url,
    });
    const ownerWindowId = CLIENT_BROWSER_OWNER_WINDOW_ID;
    const owner = this.#resolveOwnerWindow(ownerWindowId);
    if (!owner || owner.isDestroyed?.()) {
      throw new Error("Comma's main window is unavailable for a browser tab.");
    }
    if (!this.#onClientOpenTabRequested) {
      throw new Error("Opening an in-app browser tab is unavailable.");
    }

    return new Promise<ClientBrowserTarget>((resolve, reject) => {
      const cancelTimer = this.#clock.setTimer(CLIENT_BROWSER_OPEN_TIMEOUT_MS, () => {
        this.#rejectPendingClientTabOpen(
          tabId,
          new Error(
            `Timed out waiting for in-app browser tab ${tabId} to become ready.`
          )
        );
      });
      this.#pendingClientTabOpens.set(tabId, {
        ownerWindowId,
        reject,
        resolve,
        cancelTimer,
      });

      try {
        if (this.#onClientOpenTabRequested?.(ownerWindowId, request) !== true) {
          this.#rejectPendingClientTabOpen(
            tabId,
            new Error("Comma's main renderer is not ready to open a browser tab.")
          );
        }
      } catch (error: unknown) {
        this.#rejectPendingClientTabOpen(tabId, asError(error));
      }
    });
  }

  /**
   * Asks the tab's owner renderer to close one tab the way the person closing
   * it does, and settles only when Main has removed that tab's session. The
   * renderer owns the tab list, so Main does not close the session behind its
   * back. The wait is event-driven and bounded, like `openClientTab`.
   */
  async closeClientTab(input: { tabId: string }): Promise<void> {
    const target = this.#requireClientTarget(input.tabId);
    if (target.agentControlTaken) {
      throw new BrowserAgentError("user_took_control", {
        message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
      });
    }
    const { ownerWindowId, tabId } = target;
    const waiting = this.#pendingClientTabCloses.get(tabId);
    if (waiting) return waiting.promise;
    if (!this.#onClientCloseTabRequested) {
      throw new Error("Closing an in-app browser tab is unavailable.");
    }
    const request = browserSidebarCloseTabRequestSchema.parse({ tabId });

    let settle!: Pick<PendingClientTabClose, "reject" | "resolve">;
    const promise = new Promise<void>((resolve, reject) => {
      settle = { reject, resolve };
    });
    const cancelTimer = this.#clock.setTimer(CLIENT_BROWSER_CLOSE_TIMEOUT_MS, () => {
      this.#rejectPendingClientTabClose(
        tabId,
        new Error(`Timed out waiting for in-app browser tab ${tabId} to close.`)
      );
    });
    this.#pendingClientTabCloses.set(tabId, {
      ...settle,
      cancelTimer,
      ownerWindowId,
      promise,
    });
    try {
      if (this.#onClientCloseTabRequested(ownerWindowId, request) !== true) {
        this.#rejectPendingClientTabClose(
          tabId,
          new Error("Comma's main renderer is not ready to close a browser tab.")
        );
      }
    } catch (error: unknown) {
      this.#rejectPendingClientTabClose(tabId, asError(error));
    }
    return promise;
  }

  async open(input: BrowserSidebarOpenInput): Promise<BrowserSidebarState> {
    this.#requireAvailable();
    const parsed = browserSidebarOpenInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    try {
      return await this.#enqueueOwnerOperation(ownerWindowId, async () => {
        this.#requireAvailable();
        return this.#openForOwner(ownerWindowId, parsed);
      });
    } catch (error: unknown) {
      if (parsed.tabId) {
        this.#rejectPendingClientTabOpen(parsed.tabId, asError(error));
      }
      throw error;
    }
  }

  async inspect(
    input: BrowserSidebarInspectInput
  ): Promise<BrowserSidebarInspectResult> {
    this.#requireAvailable();
    const parsed = browserSidebarInspectInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    const active = this.#active(ownerWindowId, parsed.sessionId);
    if (!active || active.closing || active.webContents.isDestroyed()) {
      return {
        code: "page_unavailable",
        reason: "This browser page is no longer available.",
        status: "unavailable",
      };
    }

    if (parsed.action === "cancel") {
      await this.#cancelInspection(active);
      return { status: "cancelled" };
    }

    const inspectionGeneration = ++active.inspectionGeneration;
    await active.inspectionComposer?.finish({ status: "cancelled" });
    try {
      while (inspectionGeneration === active.inspectionGeneration) {
        active.webContents.focus();
        active.inspectionPageGeneration = inspectionGeneration;
        let result: unknown;
        try {
          result = await active.webContents.executeJavaScript(
            browserSidebarElementInspectorSource
          );
        } finally {
          if (active.inspectionPageGeneration === inspectionGeneration) {
            active.inspectionPageGeneration = undefined;
          }
        }
        if (inspectionGeneration !== active.inspectionGeneration) {
          return { status: "cancelled" };
        }
        const raw = result as { status?: unknown; userMessage?: unknown };
        if (raw?.status !== "selected" || typeof raw.userMessage === "string") {
          return browserSidebarInspectResultSchema.parse(result);
        }
        const selection = browserSidebarInspectResultSchema.parse({
          ...(result as object),
          userMessage: "pending",
        });
        if (selection.status !== "selected") return selection;
        // Electron 42 can re-enter the V8 inspector callback if a second
        // WebContentsView is attached while executeJavaScript is settling. Move
        // the native view-tree mutation to the next Main turn, then revalidate
        // ownership before showing the isolated Composer surface.
        await nextMainTurn();
        if (
          inspectionGeneration !== active.inspectionGeneration ||
          active.closing ||
          active.webContents.isDestroyed()
        ) {
          return { status: "cancelled" };
        }
        const screenshot = await this.#captureInspectedElement(active);
        if (
          inspectionGeneration !== active.inspectionGeneration ||
          active.closing ||
          active.webContents.isDestroyed()
        ) {
          return { status: "cancelled" };
        }
        void active.webContents
          .executeJavaScript(browserSidebarElementInspectorHighlightSource)
          .catch(() => undefined);
        const composed = await this.#showInspectionComposer(
          active,
          screenshot ? { ...selection, screenshot } : selection
        );
        if (composed.status === "reselect") continue;
        if (inspectionGeneration === active.inspectionGeneration) {
          await this.#cancelInspection(active);
        }
        return composed;
      }
      return { status: "cancelled" };
    } catch {
      return {
        code: "page_changed",
        reason: "The page changed before element selection finished.",
        status: "unavailable",
      };
    }
  }

  async #openForOwner(
    ownerWindowId: string,
    parsed: BrowserSidebarOpenInput
  ): Promise<BrowserSidebarState> {
    const tabId = parsed.tabId ?? parsed.sessionId;
    const owner = this.#resolveOwnerWindow(ownerWindowId);
    if (!owner || owner.isDestroyed?.()) {
      throw new Error(
        `Browser sidebar owner window ${ownerWindowId} is not registered.`
      );
    }
    this.#installOwnerLifecycle(ownerWindowId, owner);

    const tabOwner = this.#activeByTabId.get(tabId);
    if (
      tabOwner &&
      (tabOwner.ownerWindowId !== ownerWindowId ||
        tabOwner.sessionId !== parsed.sessionId)
    ) {
      throw new Error(`Browser tab ${tabId} is already owned by another session.`);
    }

    const partition = this.#resolvePartition();
    const previous = this.#active(ownerWindowId, parsed.sessionId);
    if (previous && !previous.closing && previous.partition === partition) {
      if (previous.tabId !== tabId) {
        throw new Error(
          `Browser session ${parsed.sessionId} cannot change its tab identity.`
        );
      }
      this.#hideOtherSessions(ownerWindowId, parsed.sessionId);
      this.#touchActive(previous);
      placeView(previous.view, parsed.bounds, parsed.cornerRadii);
      previous.inspectionComposer?.position();
      previous.visible = parsed.visible !== false;
      previous.view.setVisible(previous.visible);
      this.#syncAgentControlOverlay(ownerWindowId, { bringToFront: true });
      const requestedNavigationRevision = parsed.navigationRevision ?? 0;
      if (requestedNavigationRevision > previous.navigationRevision) {
        previous.navigationRevision = requestedNavigationRevision;
        void this.#startNavigation(previous, normalizeBrowserSidebarUrl(parsed.url));
      } else {
        this.#resumeNavigation(previous);
      }
      await this.#surfaces.updateView(previous.id, previous.view, {
        bounds: parsed.bounds,
      });
      const state = await this.#state(ownerWindowId, parsed.sessionId);
      await this.#onStateChanged?.(ownerWindowId, state);
      this.#resolvePendingClientTabOpenIfReady(previous);
      return state;
    }
    if (previous) {
      await this.#closeActive(previous);
    }

    const hasRendererCapacityFence = parsed.closeBeforeOpenSessionIds !== undefined;
    const closeBeforeOpenSessionIds = parsed.closeBeforeOpenSessionIds ?? [];
    const exactVictimsDrained = await this.#closeBeforeOpening(
      ownerWindowId,
      closeBeforeOpenSessionIds
    );
    if (hasRendererCapacityFence) {
      // Product renderers include the field even when no victim was selected.
      // Never turn a stale or missing fence into an unrelated retained-page eviction.
      const sessionCount = this.#activeByOwnerWindowId.get(ownerWindowId)?.size ?? 0;
      if (!exactVictimsDrained || sessionCount >= maxBrowserSidebarSessionsPerOwner) {
        const state = capacityBlockedState(parsed.sessionId);
        try {
          await this.#onStateChanged?.(ownerWindowId, state);
        } catch {
          // The command result carries the same retryable state. Do not turn a
          // transient event-delivery failure into a permanent renderer error.
        }
        this.#rejectPendingClientTabOpen(
          tabId,
          new Error("Comma has reached its retained in-app browser tab capacity.")
        );
        return state;
      }
    } else {
      await this.#evictBeforeOpening(ownerWindowId);
    }
    this.#hideOtherSessions(ownerWindowId, parsed.sessionId);
    this.#ensurePartitionReady?.(partition);
    const view = this.#createView(ownerWindowId, partition);
    const webContents = view.webContents;
    const destructionSignal = createDestructionSignal();
    const active: ActiveBrowserSidebar = {
      agentControlOverlayPresented: false,
      agentControlOverlayUnavailable: false,
      agentControlReturnRevision: 0,
      agentControlTaken: false,
      agentPresenceGeneration: 0,
      agentSyntheticInputDepth: 0,
      closing: false,
      destructionObserved: destructionSignal.promise,
      id: browserSidebarViewId(ownerWindowId, parsed.sessionId),
      inspectionGeneration: 0,
      markDestructionObserved: destructionSignal.resolve,
      navigationGeneration: 0,
      navigationRevision: parsed.navigationRevision ?? 0,
      navigationUrl: normalizeBrowserSidebarUrl(parsed.url),
      owner,
      ownerWindowId,
      partition,
      sessionId: parsed.sessionId,
      tabId,
      url: normalizeBrowserSidebarUrl(parsed.url),
      view,
      visible: parsed.visible !== false,
      webContents,
    };
    try {
      webContents.on("destroyed", () => {
        active.markDestructionObserved();
        if (
          !active.closing ||
          (!active.closePromise &&
            this.#active(active.ownerWindowId, active.sessionId) === active)
        ) {
          const closePromise = this.#handleExternallyDestroyed(active);
          active.closePromise = closePromise;
          void closePromise.catch(() => undefined);
        }
      });
      installBrowserSidebarSecurity(webContents, {
        clock: this.#clock,
        partition,
        sitePermissions: this.#sitePermissions,
        handleAppLink: this.#handleAppLink,
      });
      this.#installAgentPresenceTakeover(active);
      this.#sitePermissions?.register(
        webContents,
        owner,
        () =>
          !active.closing && this.#active(ownerWindowId, active.sessionId) === active
      );
      this.#installNavigationStatePublishing(active);
      this.#installPasskeys(active);
      placeView(view, parsed.bounds, parsed.cornerRadii);
      view.setVisible(active.visible);
      owner.contentView.addChildView(view.nativeView ?? view);
    } catch (error: unknown) {
      try {
        owner.contentView.removeChildView(view.nativeView ?? view);
      } catch {
        // Continue to the explicit WebContents close below.
      }
      closeWebContents(webContents);
      throw error;
    }
    this.#ownerSessions(ownerWindowId).set(parsed.sessionId, active);
    this.#activeByTabId.set(tabId, active);

    try {
      await this.#surfaces.registerView({
        bounds: parsed.bounds,
        id: active.id,
        lifecycle: "creating",
        ownerWindowId,
        partition,
        role: BROWSER_SIDEBAR_ROLE,
        view,
      });
      if (this.#pendingClientTabOpens.has(active.tabId)) {
        await this.#armAgentPresenceForClientTabOpen(active);
      }
      void this.#startNavigation(active, active.url);
      void nextMainTurn()
        .then(() => {
          if (
            !active.closing &&
            this.#active(active.ownerWindowId, active.sessionId) === active
          ) {
            return this.#ensureInspectionComposerSurface(active);
          }
          return undefined;
        })
        .catch(() => undefined);
      await this.#surfaces.updateView(active.id, view, {
        bounds: view.getBounds(),
        lifecycle: "ready",
      });
      this.#syncAgentControlOverlay(ownerWindowId, { bringToFront: true });
    } catch (error: unknown) {
      if (this.#active(ownerWindowId, parsed.sessionId) === active) {
        await this.#closeActive(active);
      }
      throw error;
    }

    const state = await this.#state(ownerWindowId, parsed.sessionId);
    await this.#onStateChanged?.(ownerWindowId, state);
    // A native view is not yet a usable browser page. The loadURL settlement
    // below resolves the client request after the exact tab has finished its
    // first navigation. That prevents a following open from hiding/stopping
    // this tab while its document is still empty.
    this.#resolvePendingClientTabOpenIfReady(active);
    return state;
  }

  async update(input: BrowserSidebarUpdateInput): Promise<BrowserSidebarState> {
    this.#requireAvailable();
    const parsed = browserSidebarUpdateInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    return this.#enqueueOwnerOperation(ownerWindowId, async () => {
      this.#requireAvailable();
      return this.#updateForOwner(ownerWindowId, parsed);
    });
  }

  /**
   * One PNG frame of the live view, for a renderer that is about to hide it
   * behind a full-window DOM overlay and needs a stand-in that matches what
   * was on screen. Only a visible view can be captured: anything else has no
   * on-screen frame to stand in for.
   */
  async capture(
    input: BrowserSidebarCaptureInput
  ): Promise<BrowserSidebarCaptureResult> {
    this.#requireAvailable();
    const parsed = browserSidebarCaptureInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    return this.#enqueueOwnerOperation(ownerWindowId, async () => {
      this.#requireAvailable();
      const active = this.#active(ownerWindowId, parsed.sessionId);
      if (!active) return standInUnavailable("no session");
      if (active.closing || active.webContents.isDestroyed())
        return standInUnavailable("session closing");
      if (!active.view.getVisible()) return standInUnavailable("view hidden");
      // Chromium's compositor can refuse one copy of a frame it is still
      // producing (`UnknownVizError` on macOS CI, about one capture in a
      // hundred); the next request gets the frame. Each attempt rechecks that
      // the view is still the one on screen.
      for (let attempt = 1; ; attempt += 1) {
        try {
          return {
            pngImage: (await active.webContents.capturePage()).toPNG(),
            status: "ready",
          };
        } catch (error) {
          if (
            attempt === BROWSER_SIDEBAR_CAPTURE_ATTEMPTS ||
            active.closing ||
            active.webContents.isDestroyed() ||
            !active.view.getVisible() ||
            this.#active(ownerWindowId, parsed.sessionId) !== active
          ) {
            return standInUnavailable(
              `capture attempt ${attempt} failed (${error instanceof Error ? error.message : String(error)})`
            );
          }
        }
      }
    });
  }

  listClientTargets() {
    const targets: ClientBrowserTarget[] = [];
    for (const sessions of this.#activeByOwnerWindowId.values()) {
      for (const active of sessions.values()) {
        if (active.closing || active.webContents.isDestroyed()) continue;
        targets.push(this.#clientTarget(active));
      }
    }
    return targets;
  }

  async sendClientCdpCommand(input: {
    method: string;
    params: Record<string, unknown>;
    tabId: string;
  }) {
    assertClientCdpMethod(input.method);
    this.#requireClientTarget(input.tabId);
    return this.#enqueueClientOperation(input.tabId, async () => {
      const active = this.#requireClientTarget(input.tabId);
      if (active.agentControlTaken) {
        throw new BrowserAgentError("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      return this.#withClientDebugger(active, async (debuggerApi, presence) => {
        const result = await debuggerApi.sendCommand(input.method, input.params);
        if (active.agentControlTaken) {
          throw new BrowserAgentError("user_took_control", {
            message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
          });
        }
        const session =
          active.agentSession ?? this.#createAgentSession(active, debuggerApi);
        active.agentSession = session;
        await session.activatePresence(
          presence.entered ? "steady" : "enter",
          CLIENT_AGENT_PRESENCE_IDLE_MS
        );
        presence.entered = true;
        return result;
      });
    });
  }

  /**
   * Runs one agent command (`./agent`) on the exact tab: a snapshot, an
   * action or a batch of actions, answered with the page after it.
   */
  async runClientAgentCommand<Op extends BrowserAgentOperation>(
    op: Op,
    input: BrowserAgentInput[Op]
  ) {
    this.#requireClientTarget(input.tabId);
    return this.#enqueueClientOperation(input.tabId, async () => {
      const active = this.#requireClientTarget(input.tabId);
      if (active.agentControlTaken) {
        return {
          tabId: input.tabId,
          error: "user_took_control",
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        };
      }
      return this.#withClientDebugger(
        active,
        async (debuggerApi, presence) => {
          const session =
            active.agentSession ?? this.#createAgentSession(active, debuggerApi);
          active.agentSession = session;
          const result = await session.command(op, input);
          if (!active.agentControlTaken) {
            presence.entered = true;
          }
          return result;
        },
        undefined,
        BROWSER_AGENT_COMMAND_TIMEOUT_MS
      );
    });
  }

  #createAgentSession(
    active: ActiveBrowserSidebar,
    debuggerApi: NonNullable<BrowserSidebarWebContentsLike["debugger"]>
  ) {
    return new BrowserAgentSession({
      cdp: {
        send: (method, params) => debuggerApi.sendCommand(method, params),
        onEvent: (listener) => {
          const forward = (_event: unknown, method: string, params: unknown) =>
            listener(method, (params ?? {}) as Record<string, unknown>);
          debuggerApi.on("message", forward);
          return () => debuggerApi.removeListener("message", forward);
        },
      },
      clock: this.#clock,
      get refs() {
        return active.agentRefs;
      },
      set refs(refs) {
        active.agentRefs = refs;
      },
      get cursor() {
        return active.agentCursor;
      },
      set cursor(cursor) {
        active.agentCursor = cursor;
      },
      navigate: async (url) => {
        await this.#startNavigation(active, url);
        return active.reason;
      },
      onDialogClosed: () => {
        if (
          active.agentPresence &&
          active.agentPresence.inFlight === 0 &&
          !active.agentSession?.holding
        ) {
          this.#scheduleAgentPresenceTimeout(active);
        }
      },
      onInputDispatch: (dispatching) => {
        active.agentSyntheticInputDepth = dispatching
          ? active.agentSyntheticInputDepth + 1
          : Math.max(0, active.agentSyntheticInputDepth - 1);
      },
      platform: process.platform,
      tabId: active.tabId,
      title: () => active.webContents.getTitle(),
      url: () => currentSafeUrl(active.webContents, active.url),
      visible: () => active.view.getVisible(),
    });
  }

  async captureClientScreenshot(input: { tabId: string }) {
    this.#requireClientTarget(input.tabId);
    return this.#enqueueClientOperation(input.tabId, async () => {
      const active = this.#requireClientTarget(input.tabId);
      if (active.agentControlTaken) {
        throw new BrowserAgentError("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      let screenshot!: Buffer;
      // capturePage() has no painted frame for a hidden WebContentsView on
      // macOS. CDP remains bound to this exact tab's WebContents, and captures
      // its compositor surface without selecting or flashing the tab in UI.
      await this.#withClientDebugger(
        active,
        async (debuggerApi, presence) => {
          const result = await debuggerApi.sendCommand("Page.captureScreenshot", {
            captureBeyondViewport: false,
            format: "png",
            fromSurface: true,
          });
          if (active.agentControlTaken) {
            throw new BrowserAgentError("user_took_control", {
              message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
            });
          }
          const data = (result as { data?: unknown } | null)?.data;
          if (
            typeof data !== "string" ||
            data.length > CLIENT_SCREENSHOT_MAX_BASE64_CHARS
          ) {
            throw new Error("Browser screenshot exceeds its decoded limit.");
          }
          const decoded = Buffer.from(data, "base64");
          if (decoded.byteLength > CLIENT_SCREENSHOT_MAX_BYTES) {
            throw new Error("Browser screenshot exceeds its decoded limit.");
          }
          screenshot = decoded;
          const session =
            active.agentSession ?? this.#createAgentSession(active, debuggerApi);
          active.agentSession = session;
          await session.activatePresence(
            presence.entered ? "steady" : "enter",
            CLIENT_AGENT_PRESENCE_IDLE_MS
          );
          presence.entered = true;
          return result;
        },
        CLIENT_SCREENSHOT_MAX_BASE64_CHARS + 256
      );
      return {
        pngImage: screenshot,
        target: this.#clientTarget(active),
      };
    });
  }

  #requireClientTarget(tabId: string) {
    this.#requireAvailable();
    const active = this.#activeByTabId.get(tabId);
    if (!active || active.closing || active.webContents.isDestroyed()) {
      throw new Error(`The requested in-app browser tab ${tabId} is unavailable.`);
    }
    return active;
  }

  #clientTarget(active: ActiveBrowserSidebar): ClientBrowserTarget {
    return {
      tabId: active.tabId,
      title: active.webContents.getTitle(),
      url: currentSafeUrl(active.webContents, active.url),
      visible: active.view.getVisible(),
    };
  }

  #resolvePendingClientTabOpen(active: ActiveBrowserSidebar) {
    const pending = this.#pendingClientTabOpens.get(active.tabId);
    if (!pending || pending.ownerWindowId !== active.ownerWindowId) return;
    this.#pendingClientTabOpens.delete(active.tabId);
    pending.cancelTimer();
    void this.#finishClientTabOpenPresence(active).finally(() => {
      pending.resolve(this.#clientTarget(active));
    });
  }

  #resolvePendingClientTabOpenIfReady(active: ActiveBrowserSidebar) {
    if (
      active.navigationPendingGeneration !== undefined ||
      active.webContents.isLoading()
    ) {
      return;
    }
    this.#resolvePendingClientTabOpen(active);
  }

  #rejectPendingClientTabOpen(tabId: string, error: Error) {
    const pending = this.#pendingClientTabOpens.get(tabId);
    if (!pending) return;
    this.#pendingClientTabOpens.delete(tabId);
    pending.cancelTimer();
    const active = this.#activeByTabId.get(tabId);
    if (active?.agentPresence) {
      void this.#enqueueClientOperation(tabId, () =>
        this.#releaseAgentPresence(active)
      ).catch(() => undefined);
    }
    pending.reject(error);
  }

  #rejectPendingClientTabOpensForOwner(ownerWindowId: string, error: Error) {
    for (const [tabId, pending] of this.#pendingClientTabOpens) {
      if (pending.ownerWindowId === ownerWindowId) {
        this.#rejectPendingClientTabOpen(tabId, error);
      }
    }
  }

  /** The tab's session is gone from Main, however it ended: the close is done. */
  #resolvePendingClientTabClose(active: ActiveBrowserSidebar) {
    const pending = this.#pendingClientTabCloses.get(active.tabId);
    if (!pending || pending.ownerWindowId !== active.ownerWindowId) return;
    this.#pendingClientTabCloses.delete(active.tabId);
    pending.cancelTimer();
    pending.resolve();
  }

  #rejectPendingClientTabClose(tabId: string, error: Error) {
    const pending = this.#pendingClientTabCloses.get(tabId);
    if (!pending) return;
    this.#pendingClientTabCloses.delete(tabId);
    pending.cancelTimer();
    pending.reject(error);
  }

  #rejectPendingClientTabClosesForOwner(ownerWindowId: string, error: Error) {
    for (const [tabId, pending] of this.#pendingClientTabCloses) {
      if (pending.ownerWindowId === ownerWindowId) {
        this.#rejectPendingClientTabClose(tabId, error);
      }
    }
  }

  #installAgentPresenceTakeover(active: ActiveBrowserSidebar) {
    const onTakeover = () => {
      if (
        active.closing ||
        active.webContents.isDestroyed() ||
        active.agentSyntheticInputDepth > 0 ||
        active.agentSession?.holding ||
        active.agentControlTaken ||
        !active.agentPresence
      ) {
        return;
      }
      // Transition directly from "agent" to "human" without queueing behind
      // in-flight commands: keeps the control bar mounted (no 40px viewport
      // jump on mouseDown), interrupts the agent immediately, and preserves
      // the Return to agent button once the user finishes interacting.
      void this.#takeAgentControl(active, { focusWebContents: false })
        .then(() => this.#publishState(active))
        .catch(() => undefined);
    };
    active.webContents.on("before-mouse-event", (_event, input) => {
      if (input.type === "mouseDown") onTakeover();
    });
    active.webContents.on("before-input-event", (_event, input) => {
      if (isAgentPresenceKeyboardTakeover(input)) onTakeover();
    });
  }

  async #takeAgentControl(
    active: ActiveBrowserSidebar,
    options: { focusWebContents: boolean }
  ) {
    active.agentControlTaken = true;
    // The user may mutate or navigate the page during takeover; force a fresh
    // snapshot before any ref-based agent action runs after control returns.
    active.agentRefs = undefined;
    active.agentPresence?.cancelTimer();
    const session = active.agentSession;
    if (session && !this.#isWebContentsDestroyed(active)) {
      try {
        await session.abortForUserTakeover();
      } catch {
        // Takeover cleanup must always leave the user in control.
      }
    }
    this.#clearAgentPresenceSync(active, {
      detach: !this.#isWebContentsDestroyed(active),
    });
    this.#syncAgentControlOverlay(active.ownerWindowId);
    if (options.focusWebContents && !this.#isWebContentsDestroyed(active)) {
      try {
        active.webContents.focus();
      } catch {
        // Best-effort focus handoff.
      }
    }
  }

  #attachAgentPresence(
    active: ActiveBrowserSidebar,
    debuggerApi: NonNullable<BrowserSidebarWebContentsLike["debugger"]>
  ) {
    const generation = ++active.agentPresenceGeneration;
    const onDetach = () => {
      this.#clearAgentPresenceSync(active, { detach: false });
    };
    debuggerApi.on("detach", onDetach);
    const presence: AgentPresenceState = {
      cancelTimer: () => undefined,
      entered: false,
      generation,
      inFlight: 0,
      releaseDetachListener: () => debuggerApi.removeListener("detach", onDetach),
    };
    active.agentPresence = presence;
    this.#syncAgentControlOverlay(active.ownerWindowId);
    if (!active.closing && !this.#isWebContentsDestroyed(active)) {
      void this.#publishState(active).catch(() => undefined);
    }
    return presence;
  }

  #scheduleAgentPresenceTimeout(active: ActiveBrowserSidebar) {
    const presence = active.agentPresence;
    if (
      !presence ||
      active.closing ||
      active.webContents.isDestroyed() ||
      presence.inFlight > 0 ||
      active.agentSession?.holding ||
      this.#pendingClientTabOpens.has(active.tabId)
    ) {
      return;
    }
    presence.cancelTimer();
    const generation = presence.generation;
    presence.cancelTimer = this.#clock.setTimer(CLIENT_AGENT_PRESENCE_IDLE_MS, () => {
      if (
        active.closing ||
        active.webContents.isDestroyed() ||
        active.agentPresence?.generation !== generation ||
        active.agentPresence.inFlight > 0 ||
        active.agentSession?.holding ||
        this.#pendingClientTabOpens.has(active.tabId)
      ) {
        return;
      }
      void this.#enqueueClientOperation(active.tabId, async () => {
        if (
          active.closing ||
          active.webContents.isDestroyed() ||
          active.agentPresence?.generation !== generation ||
          active.agentPresence.inFlight > 0 ||
          active.agentSession?.holding ||
          this.#pendingClientTabOpens.has(active.tabId)
        ) {
          return;
        }
        await this.#releaseAgentPresence(active);
      }).catch(() => undefined);
    });
  }

  async #armAgentPresenceForClientTabOpen(active: ActiveBrowserSidebar) {
    const debuggerApi = active.webContents.debugger;
    if (!debuggerApi || debuggerApi.isAttached() || active.agentPresence) return;
    try {
      debuggerApi.attach("1.3");
      const presence = this.#attachAgentPresence(active, debuggerApi);
      presence.inFlight += 1;
      try {
        const session = this.#createAgentSession(active, debuggerApi);
        active.agentSession = session;
        await session.armPresenceOnNewDocument("enter", CLIENT_AGENT_PRESENCE_IDLE_MS);
      } finally {
        presence.inFlight = Math.max(0, presence.inFlight - 1);
      }
    } catch {
      this.#clearAgentPresenceSync(active, { detach: true });
    }
  }

  async #finishClientTabOpenPresence(active: ActiveBrowserSidebar) {
    if (active.closing || active.webContents.isDestroyed() || !active.agentPresence) {
      return;
    }
    const generation = active.agentPresence.generation;
    await this.#enqueueClientOperation(active.tabId, async () => {
      const presence = active.agentPresence;
      const session = active.agentSession;
      if (
        !presence ||
        !session ||
        presence.generation !== generation ||
        active.closing ||
        active.webContents.isDestroyed()
      ) {
        return;
      }
      presence.cancelTimer();
      presence.inFlight += 1;
      try {
        await session.activatePresence("steady", CLIENT_AGENT_PRESENCE_IDLE_MS);
        presence.entered = true;
      } catch {
        // Best-effort transition after tab open.
      } finally {
        presence.inFlight = Math.max(0, presence.inFlight - 1);
      }
      if (active.agentPresence === presence) {
        this.#scheduleAgentPresenceTimeout(active);
      }
    }).catch(() => undefined);
  }

  async #releaseAgentPresence(active: ActiveBrowserSidebar) {
    const session = active.agentSession;
    if (session && !active.closing && !active.webContents.isDestroyed()) {
      try {
        await session.deactivatePresence();
      } catch {
        // Cleanup must never leave the debugger or timers behind.
      }
    }
    this.#clearAgentPresenceSync(active, {
      detach: !this.#isWebContentsDestroyed(active),
    });
  }

  #clearAgentPresenceSync(
    active: ActiveBrowserSidebar,
    { detach }: { detach: boolean }
  ) {
    const presence = active.agentPresence;
    active.agentPresence = undefined;
    active.agentPresenceGeneration += 1;
    active.agentSyntheticInputDepth = 0;
    if (presence) {
      presence.cancelTimer();
      try {
        presence.releaseDetachListener();
      } catch {
        // WebContents may already be gone.
      }
    }
    const session = active.agentSession;
    active.agentSession = undefined;
    session?.stop();
    if (detach && !this.#isWebContentsDestroyed(active)) {
      const debuggerApi = active.webContents.debugger;
      try {
        if (debuggerApi?.isAttached()) debuggerApi.detach();
      } catch {
        // Detach is cleanup. Never hide a primary failure.
      }
    }
    if (!active.agentControlTaken) {
      active.agentControlOverlayPresented = false;
      active.agentControlOverlayUnavailable = false;
    }
    this.#syncAgentControlOverlay(active.ownerWindowId);
    if (presence && !active.closing && !this.#isWebContentsDestroyed(active)) {
      void this.#publishState(active).catch(() => undefined);
    }
  }

  async #withClientDebugger<T>(
    active: ActiveBrowserSidebar,
    operation: (
      debuggerApi: NonNullable<BrowserSidebarWebContentsLike["debugger"]>,
      presence: AgentPresenceState
    ) => Promise<T>,
    maxResultChars = 512 * 1024,
    timeoutMs = CLIENT_CDP_TIMEOUT_MS
  ) {
    const debuggerApi = active.webContents.debugger;
    if (!debuggerApi) throw new Error("CDP is unavailable for this browser target.");
    if (active.agentPresence && !debuggerApi.isAttached()) {
      this.#clearAgentPresenceSync(active, { detach: false });
    }
    let presence = active.agentPresence;
    if (!presence) {
      if (debuggerApi.isAttached()) {
        throw new Error("The browser target is already attached to a debugger.");
      }
      debuggerApi.attach("1.3");
      presence = this.#attachAgentPresence(active, debuggerApi);
    } else {
      presence.generation = ++active.agentPresenceGeneration;
      presence.cancelTimer();
    }
    presence.inFlight += 1;
    let succeeded = false;
    try {
      const result = await withWallTimeout(
        this.#clock,
        operation(debuggerApi, presence),
        timeoutMs,
        "CDP command timed out."
      );
      const encoded = JSON.stringify(result);
      if (encoded !== undefined && encoded.length > maxResultChars) {
        throw new Error("CDP result exceeds its response limit.");
      }
      succeeded = true;
      return result;
    } finally {
      presence.inFlight = Math.max(0, presence.inFlight - 1);
      if (!succeeded) {
        this.#clearAgentPresenceSync(active, { detach: true });
      } else if (active.agentPresence === presence) {
        this.#scheduleAgentPresenceTimeout(active);
      }
    }
  }

  async #updateForOwner(
    ownerWindowId: string,
    parsed: BrowserSidebarUpdateInput
  ): Promise<BrowserSidebarState> {
    const active = this.#active(ownerWindowId, parsed.sessionId);
    if (!active) {
      return availableInactiveState(parsed.sessionId);
    }
    if (active.closing) return this.#state(ownerWindowId, parsed.sessionId);
    this.#touchActive(active);

    if (parsed.bounds) {
      placeView(active.view, parsed.bounds, parsed.cornerRadii);
      active.inspectionComposer?.position();
      await this.#surfaces.updateView(active.id, active.view, {
        bounds: parsed.bounds,
      });
    }
    if (parsed.visible !== undefined) {
      if (parsed.visible) {
        this.#hideOtherSessions(ownerWindowId, parsed.sessionId);
      } else if (!active.webContents.isDestroyed()) {
        void this.#cancelInspection(active);
        this.#pauseNavigation(active);
      }
      active.visible = parsed.visible;
      active.view.setVisible(parsed.visible);
    }
    if (parsed.bounds || parsed.visible !== undefined) {
      this.#syncAgentControlOverlay(ownerWindowId, {
        bringToFront: parsed.visible === true,
      });
    }
    if (parsed.url) {
      const nextUrl = normalizeBrowserSidebarUrl(parsed.url);
      void this.#startNavigation(active, nextUrl);
    } else if (parsed.visible) {
      this.#resumeNavigation(active);
    }

    const state = await this.#state(ownerWindowId, parsed.sessionId);
    await this.#onStateChanged?.(ownerWindowId, state);
    return state;
  }

  async navigate(input: BrowserSidebarNavigateInput): Promise<BrowserSidebarState> {
    this.#requireAvailable();
    const parsed = browserSidebarNavigateInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    return this.#enqueueOwnerOperation(ownerWindowId, async () => {
      this.#requireAvailable();
      const active = this.#active(ownerWindowId, parsed.sessionId);
      if (!active || active.closing) {
        return availableInactiveState(parsed.sessionId);
      }
      this.#touchActive(active);

      if (parsed.action !== "stop") {
        this.#runHistoryAction(active, parsed.action);
      } else {
        this.#invalidateNavigation(active);
        active.webContents.stop();
      }

      const state = await this.#state(ownerWindowId, parsed.sessionId);
      await this.#onStateChanged?.(ownerWindowId, state);
      return state;
    });
  }

  async close(input: BrowserSidebarCloseInput): Promise<BrowserSidebarState> {
    this.#requireAvailable();
    const parsed = browserSidebarCloseInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    this.#preemptSession(ownerWindowId, parsed.sessionId);
    return this.#enqueueOwnerOperation(ownerWindowId, () =>
      this.#closeSession(ownerWindowId, parsed.sessionId)
    );
  }

  /** Ends the tab's phone passkey request, or closes its failure message. */
  async dismissPasskey(input: BrowserSidebarCloseInput): Promise<BrowserSidebarState> {
    this.#requireAvailable();
    const parsed = browserSidebarCloseInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    const active = this.#active(ownerWindowId, parsed.sessionId);
    if (!active || active.closing) return availableInactiveState(parsed.sessionId);
    active.passkeys?.dismiss();
    return this.#state(ownerWindowId, parsed.sessionId);
  }

  async setAgentControl(
    input: BrowserSidebarSetAgentControlInput
  ): Promise<BrowserSidebarState> {
    this.#requireAvailable();
    const parsed = browserSidebarSetAgentControlInputSchema.parse(input);
    const ownerWindowId = this.#getCallerWindowId();
    const active = this.#active(ownerWindowId, parsed.sessionId);
    if (!active || active.closing) return availableInactiveState(parsed.sessionId);

    if (parsed.action === "take") {
      await this.#takeAgentControl(active, { focusWebContents: true });
    } else {
      const wasTaken = active.agentControlTaken;
      active.agentControlTaken = false;
      if (!active.agentPresence) {
        active.agentControlOverlayPresented = false;
        active.agentControlOverlayUnavailable = false;
      }
      if (wasTaken) {
        active.agentControlReturnRevision = ++this.#nextAgentControlReturnRevision;
      }
    }
    this.#syncAgentControlOverlay(ownerWindowId);

    const next = await this.#state(ownerWindowId, parsed.sessionId);
    this.#onStateChanged?.(ownerWindowId, next);
    return next;
  }

  async disposeOwner(ownerWindowId: string) {
    this.#rejectPendingClientTabOpensForOwner(
      ownerWindowId,
      new Error("The browser tab owner window closed before the tab became ready.")
    );
    this.#rejectPendingClientTabClosesForOwner(
      ownerWindowId,
      new Error("The browser tab owner window closed before the tab closed.")
    );
    this.#releaseOwnerLifecycle(ownerWindowId);
    this.#preemptOwner(ownerWindowId);
    return this.#enqueueOwnerOperation(ownerWindowId, () =>
      this.#closeForOwner(ownerWindowId)
    );
  }

  async reset() {
    for (const tabId of this.#pendingClientTabOpens.keys()) {
      this.#rejectPendingClientTabOpen(
        tabId,
        new Error("Browser sidebar reset before the tab became ready.")
      );
    }
    const ownerWindowIds = Array.from(
      new Set([
        ...this.#activeByOwnerWindowId.keys(),
        ...this.#agentControlOverlayByOwnerWindowId.keys(),
      ])
    );
    for (const ownerWindowId of ownerWindowIds) {
      this.#preemptOwner(ownerWindowId);
      this.#disposeAgentControlOverlay(ownerWindowId);
    }
    await Promise.all(
      ownerWindowIds.map((ownerWindowId) =>
        this.#enqueueOwnerOperation(ownerWindowId, () =>
          this.#closeForOwner(ownerWindowId)
        )
      )
    );
  }

  /**
   * Closes any live browser sidebar views whose session partition does not
   * match `keepPartition`, so switching between Personal and Team workspaces
   * never leaves views from another workspace's partition alive.
   */
  async closeOtherPartitions(keepPartition: string) {
    const ownerWindowIds = Array.from(this.#activeByOwnerWindowId.keys());
    await Promise.all(
      ownerWindowIds.map((ownerWindowId) =>
        this.#enqueueOwnerOperation(ownerWindowId, async () => {
          const sessions = this.#activeByOwnerWindowId.get(ownerWindowId);
          if (!sessions) return;
          const staleSessionIds = Array.from(sessions.values())
            .filter((active) => active.partition !== keepPartition)
            .map((active) => active.sessionId);
          for (const sessionId of staleSessionIds) {
            this.#preemptSession(ownerWindowId, sessionId);
            await this.#closeSession(ownerWindowId, sessionId).catch(() => undefined);
          }
        })
      )
    );
  }

  /**
   * Closes any live browser views belonging to a Team workspace and clears
   * its persistent Electron session storage (cookies, localStorage, caches).
   * Never clears the shared Personal partition.
   */
  async purgeWorkspacePartition(workspaceId: string) {
    const partition = browserSidebarPartition({ id: workspaceId, kind: "team" });
    if (partition === BROWSER_SIDEBAR_PARTITION) return;
    const ownerWindowIds = Array.from(this.#activeByOwnerWindowId.keys());
    await Promise.all(
      ownerWindowIds.map((ownerWindowId) =>
        this.#enqueueOwnerOperation(ownerWindowId, async () => {
          const sessions = this.#activeByOwnerWindowId.get(ownerWindowId);
          if (!sessions) return;
          const targetSessionIds = Array.from(sessions.values())
            .filter((active) => active.partition === partition)
            .map((active) => active.sessionId);
          for (const sessionId of targetSessionIds) {
            this.#preemptSession(ownerWindowId, sessionId);
            await this.#closeSession(ownerWindowId, sessionId).catch(() => undefined);
          }
        })
      )
    );
    await this.#clearPartitionStorage?.(partition);
  }

  async #closeForOwner(ownerWindowId: string) {
    this.#disposeAgentControlOverlay(ownerWindowId);
    const sessions = this.#activeByOwnerWindowId.get(ownerWindowId);
    await Promise.all(
      Array.from(sessions?.values() ?? [], (active) => this.#closeActive(active))
    );
    return availableInactiveState();
  }

  async #closeSession(ownerWindowId: string, sessionId: string) {
    const active = this.#active(ownerWindowId, sessionId);
    let firstError: unknown;
    if (active) {
      try {
        await this.#closeActive(active);
      } catch (error: unknown) {
        firstError = error;
      }
      if (this.#active(ownerWindowId, sessionId) === active) {
        throw (
          firstError ??
          new Error(`Browser sidebar session ${sessionId} remained active after close.`)
        );
      }
    }
    const state = availableInactiveState(sessionId);
    try {
      await this.#onStateChanged?.(ownerWindowId, state);
    } catch (error: unknown) {
      firstError ??= error;
    }
    if (firstError) throw firstError;
    return state;
  }

  async dispose() {
    if (this.#disposed) {
      return;
    }
    this.#disposed = true;
    for (const tabId of this.#pendingClientTabOpens.keys()) {
      this.#rejectPendingClientTabOpen(
        tabId,
        new Error("Browser sidebar service was disposed before the tab became ready.")
      );
    }
    for (const tabId of this.#pendingClientTabCloses.keys()) {
      this.#rejectPendingClientTabClose(
        tabId,
        new Error("Browser sidebar service was disposed before the tab closed.")
      );
    }
    this.#releaseClientSettingsListener?.();
    this.#releaseOwnerWindowListener?.();
    for (const ownerWindowId of Array.from(
      this.#agentControlOverlayByOwnerWindowId.keys()
    )) {
      this.#disposeAgentControlOverlay(ownerWindowId);
    }
    for (const release of this.#releaseOwnerLifecycleByWindowId.values()) {
      release();
    }
    this.#releaseOwnerLifecycleByWindowId.clear();
    for (const ownerWindowId of this.#activeByOwnerWindowId.keys()) {
      this.#preemptOwner(ownerWindowId);
    }
    await Promise.all(
      Array.from(this.#activeByOwnerWindowId.values(), (sessions) =>
        Promise.all(
          Array.from(sessions.values(), (active) => this.#closeActive(active))
        )
      )
    );
    await Promise.all([
      ...Array.from(this.#operationTailByOwnerWindowId.values(), (operation) =>
        operation.catch(() => undefined)
      ),
      ...Array.from(this.#clientOperationTailByTabId.values(), (operation) =>
        operation.catch(() => undefined)
      ),
    ]);
  }

  #closeActive(active: ActiveBrowserSidebar) {
    if (active.closePromise) {
      return active.closePromise;
    }
    const closePromise = this.#performClose(active).catch((error: unknown) => {
      if (this.#active(active.ownerWindowId, active.sessionId) === active) {
        active.closePromise = undefined;
      }
      throw error;
    });
    active.closePromise = closePromise;
    return closePromise;
  }

  async #performClose(active: ActiveBrowserSidebar) {
    active.closing = true;
    this.#clearAgentPresenceSync(active, {
      detach: !this.#isWebContentsDestroyed(active),
    });
    this.#invalidateNavigation(active);
    await this.#cancelInspection(active);
    this.#disposeInspectionComposerSurface(active);

    let firstError: unknown;
    try {
      await this.#surfaces.updateView(active.id, active.view, {
        lifecycle: "destroying",
      });
    } catch (error: unknown) {
      firstError = error;
    }

    try {
      active.owner.contentView.removeChildView(active.view.nativeView ?? active.view);
    } catch (error: unknown) {
      firstError ??= error;
    }
    try {
      active.visible = false;
      active.view.setVisible(false);
    } catch (error: unknown) {
      firstError ??= error;
    }
    try {
      if (!active.webContents.isDestroyed()) {
        active.webContents.close({ waitForBeforeUnload: false });
      }
    } catch (error: unknown) {
      firstError ??= error;
    }

    let webContentsDestroyed = this.#isWebContentsDestroyed(active);
    if (!webContentsDestroyed) {
      await waitForDestructionConfirmation(this.#clock, active);
      webContentsDestroyed = this.#isWebContentsDestroyed(active);
    }
    if (!webContentsDestroyed) {
      throw (
        firstError ??
        new Error(
          `Browser sidebar session ${active.sessionId} did not destroy its WebContents.`
        )
      );
    }

    this.#deleteActive(active);

    try {
      await this.#surfaces.updateView(active.id, active.view, {
        lifecycle: "destroyed",
      });
    } catch (error: unknown) {
      firstError ??= error;
    }
    try {
      await this.#surfaces.unregisterView(active.id, active.view);
    } catch (error: unknown) {
      firstError ??= error;
    }

    if (firstError) {
      throw firstError;
    }
  }

  #isWebContentsDestroyed(active: ActiveBrowserSidebar) {
    try {
      return active.webContents.isDestroyed();
    } catch {
      return false;
    }
  }

  async #handleExternallyDestroyed(active: ActiveBrowserSidebar) {
    active.closing = true;
    this.#clearAgentPresenceSync(active, { detach: false });
    this.#deleteActive(active);
    try {
      active.owner.contentView.removeChildView(active.view.nativeView ?? active.view);
    } catch {
      // The owner may already be closing; the WebContents is still explicitly gone.
    }
    let firstError: unknown;
    try {
      await this.#surfaces.updateView(active.id, active.view, {
        lifecycle: "destroyed",
      });
    } catch (error: unknown) {
      firstError = error;
    }
    try {
      await this.#surfaces.unregisterView(active.id, active.view);
    } catch (error: unknown) {
      firstError ??= error;
    }
    try {
      await this.#onStateChanged?.(
        active.ownerWindowId,
        availableInactiveState(active.sessionId)
      );
    } catch (error: unknown) {
      firstError ??= error;
    }
    if (firstError) throw firstError;
  }

  async #state(ownerWindowId: string, sessionId: string): Promise<BrowserSidebarState> {
    const active = this.#active(ownerWindowId, sessionId);
    if (!active) {
      return availableInactiveState(sessionId);
    }
    const snapshot = await this.#surfaces.state();
    const surface = snapshot.views.find(
      (view) =>
        view.id === active.id &&
        view.windowId === active.ownerWindowId &&
        view.lifecycle !== "destroyed"
    );
    active.url = currentSafeUrl(active.webContents, active.url);
    const overlay = this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId);
    const agentControl = this.#agentControlFor(active);
    const agentControlOverlayActive = Boolean(
      overlay?.visible &&
      active.visible &&
      !active.closing &&
      !active.inspectionComposer &&
      this.#foregroundSessionIds.get(ownerWindowId) === active.sessionId &&
      agentControl
    );
    const agentControlOverlayUnavailable = Boolean(
      agentControl && active.agentControlOverlayUnavailable
    );
    return {
      active: true,
      available: true,
      sessionId,
      canGoBack: active.webContents.navigationHistory.canGoBack(),
      canGoForward: active.webContents.navigationHistory.canGoForward(),
      loading: active.webContents.isLoading(),
      ...(active.reason ? { reason: active.reason } : {}),
      ...(surface ? { surface } : {}),
      url: active.url,
      title: active.webContents.getTitle(),
      ...(active.favicon ? { favicon: active.favicon } : {}),
      ...(active.passkeys?.prompt ? { passkey: active.passkeys.prompt } : {}),
      ...(agentControl ? { agentControl } : {}),
      ...(active.agentControlReturnRevision > 0
        ? { agentControlReturnRevision: active.agentControlReturnRevision }
        : {}),
      ...(agentControlOverlayActive ? { agentControlOverlayActive: true } : {}),
      ...(agentControlOverlayUnavailable
        ? { agentControlOverlayUnavailable: true }
        : {}),
      visible: active.view.getVisible(),
    };
  }

  /**
   * The page preload exposes a passkey broker in the top frame of each
   * document. Main polls it from the first commit, and again when the
   * document is ready in case the broker did not exist yet.
   */
  #installPasskeys(active: ActiveBrowserSidebar) {
    if (!this.#hybridPasskeys) return;
    const { webContents } = active;
    active.passkeys = new BrowserTabPasskeys({
      clock: this.#clock,
      page: {
        origin: () => {
          try {
            return webContents.mainFrame?.origin;
          } catch {
            return undefined;
          }
        },
        execute: async (source) => {
          const frame = webContents.mainFrame;
          if (!frame) throw new Error("The tab has no top frame.");
          return frame.executeJavaScript(source);
        },
        isDestroyed: () => this.#isWebContentsDestroyed(active),
      },
      phone: this.#hybridPasskeys,
      // The passkey dialog hides the page, so "shown last" is the check, not
      // the view's visibility. A background tab gets no dialog.
      canPrompt: () =>
        !active.closing &&
        this.#foregroundSessionIds.get(active.ownerWindowId) === active.sessionId,
      onPromptChanged: () => {
        void this.#publishState(active).catch(() => undefined);
      },
    });
    webContents.on("did-navigate", () => active.passkeys?.documentChanged());
    webContents.on("dom-ready", () => active.passkeys?.documentReady());
  }

  #installNavigationStatePublishing(active: ActiveBrowserSidebar) {
    const publish = () => {
      void this.#publishState(active).catch(() => undefined);
    };
    const trackNavigationUrl = (
      value: unknown,
      { advanceGeneration = true }: { advanceGeneration?: boolean } = {}
    ) => {
      if (typeof value !== "string" || !isSafeBrowserSidebarUrl(value)) return;
      const url = normalizeBrowserSidebarUrl(value);
      if (advanceGeneration && url !== active.navigationUrl) {
        active.navigationGeneration += 1;
      }
      active.navigationUrl = url;
      active.navigationUrlGeneration = active.navigationGeneration;
      active.reason = undefined;
    };
    active.webContents.on("did-start-navigation", (...args) => {
      const isMainFrame = typeof args[3] !== "boolean" || args[3];
      if (isMainFrame) trackNavigationUrl(args[1]);
    });
    active.webContents.on("will-navigate", (event) => {
      trackNavigationUrl(event.url);
    });
    active.webContents.on("will-redirect", (event) => {
      if (event.isMainFrame !== false) {
        trackNavigationUrl(event.url, { advanceGeneration: false });
      }
    });
    active.webContents.on("did-fail-load", (...args) => {
      const errorCode = typeof args[1] === "number" ? args[1] : undefined;
      const errorDescription =
        typeof args[2] === "string" ? args[2] : "This page could not be loaded.";
      const validatedUrl = typeof args[3] === "string" ? args[3] : undefined;
      const isMainFrame = typeof args[4] !== "boolean" || args[4];
      if (
        isMainFrame &&
        errorCode !== -3 &&
        this.#isCurrentNavigationFailure(active, validatedUrl)
      ) {
        active.reason = errorDescription;
      }
      publish();
    });
    active.webContents.on("did-navigate", () => {
      // The history moved, but the committed document still loads until
      // loading stops: hiding the view now stops it and leaves the page blank,
      // so what remains to repeat is a reload of this entry.
      if (active.navigationPendingAction) active.navigationPendingAction = "reload";
      publish();
    });
    active.webContents.on("did-navigate-in-page", publish);
    active.webContents.on("page-favicon-updated", (...args) => {
      void this.#loadFavicon(active, args[1])
        .then((changed) => {
          if (changed) publish();
        })
        .catch(() => undefined);
    });
    active.webContents.on("did-start-loading", () => {
      active.reason = undefined;
      publish();
    });
    active.webContents.on("did-stop-loading", () => {
      active.navigationPendingAction = undefined;
      // A first page that moved itself on (a hash route, a locale redirect)
      // settles a load Main no longer counts as its own: the tab is ready
      // when its loading stops, or failed with the reason did-fail-load kept.
      if (active.reason) {
        this.#rejectPendingClientTabOpen(active.tabId, new Error(active.reason));
      } else {
        this.#resolvePendingClientTabOpen(active);
      }
      publish();
    });
    active.webContents.on("page-title-updated", publish);
  }

  /**
   * Chromium reports the document's icon candidates, including the implicit
   * `/favicon.ico`. The app renderer may load only `data:` images, so Main
   * reads the first candidate that is an image through the tab's own session:
   * the page's partition, cookies and HTTP cache, usually a cache hit. An
   * inline `data:image/*` icon is used as is; `data:,` means "no icon".
   *
   * Each list replaces the icon, including with none. A navigation alone does
   * not: Chromium skips the event when the next document declares the same
   * list, so clearing on `did-navigate` would lose a reloaded page's icon. A
   * list that still names the current icon's source keeps it without a read,
   * even if an earlier candidate would now load; at 16 px any of them will do.
   */
  async #loadFavicon(active: ActiveBrowserSidebar, candidates: unknown) {
    const urls = (Array.isArray(candidates) ? candidates : []).filter(
      (url): url is string =>
        typeof url === "string" && /^(?:https?:|data:image\/)/.test(url)
    );
    active.faviconFetch?.abort();
    const fetch = new AbortController();
    active.faviconFetch = fetch;
    if (active.faviconSourceUrl && urls.includes(active.faviconSourceUrl)) {
      return false;
    }
    for (const url of urls) {
      const favicon = url.startsWith("data:")
        ? url
        : await fetchFavicon(
            active.webContents.session,
            url,
            fetch.signal,
            this.#clock
          ).catch(() => undefined);
      if (fetch.signal.aborted || active.closing) return false;
      // A long `Content-Type` can push a fetched icon past the published limit.
      if (favicon && favicon.length <= maxBrowserSidebarFaviconDataUrlLength) {
        active.favicon = favicon;
        active.faviconSourceUrl = url;
        return true;
      }
    }
    const changed = active.favicon !== undefined;
    active.favicon = undefined;
    active.faviconSourceUrl = undefined;
    return changed;
  }

  async #publishState(active: ActiveBrowserSidebar) {
    if (
      active.closing ||
      this.#active(active.ownerWindowId, active.sessionId) !== active
    ) {
      return;
    }
    await this.#onStateChanged?.(
      active.ownerWindowId,
      await this.#state(active.ownerWindowId, active.sessionId)
    );
  }

  /** Starts loading `url` in the tab. The returned Promise settles with the load and never rejects. */
  #startNavigation(active: ActiveBrowserSidebar, url: string): Promise<void> {
    void this.#cancelInspection(active);
    const navigationGeneration = ++active.navigationGeneration;
    active.reason = undefined;
    active.navigationPendingGeneration = navigationGeneration;
    active.navigationResumeUrl = undefined;
    active.navigationPendingAction = undefined;
    active.navigationResumeAction = undefined;
    active.navigationUrl = url;
    active.navigationUrlGeneration = navigationGeneration;
    active.url = url;
    let navigation: Promise<unknown>;
    try {
      navigation = active.webContents.loadURL(url);
    } catch (error: unknown) {
      if (!this.#isCurrentNavigation(active, navigationGeneration)) {
        return Promise.resolve();
      }
      active.navigationPendingGeneration = undefined;
      if (isExpectedNavigationCancellation(error)) {
        void this.#publishState(active).catch(() => undefined);
        return Promise.resolve();
      }
      active.reason =
        error instanceof Error ? error.message : "This page could not be loaded.";
      this.#rejectPendingClientTabOpen(active.tabId, asError(error));
      void this.#publishState(active).catch(() => undefined);
      return Promise.resolve();
    }
    return navigation.then(
      () => {
        if (!this.#isCurrentNavigation(active, navigationGeneration)) return;
        active.navigationPendingGeneration = undefined;
        active.url = currentSafeUrl(active.webContents, url);
        // Electron's loadURL Promise is the navigation-complete signal. Its
        // callback can run before isLoading() flips for the next Main turn, so
        // do not add a second sampled-state gate here.
        this.#resolvePendingClientTabOpen(active);
        void this.#publishState(active).catch(() => undefined);
      },
      (error: unknown) => {
        if (!this.#isCurrentNavigation(active, navigationGeneration)) return;
        active.navigationPendingGeneration = undefined;
        if (isExpectedNavigationCancellation(error)) {
          void this.#publishState(active).catch(() => undefined);
          return;
        }
        active.reason =
          error instanceof Error ? error.message : "This page could not be loaded.";
        this.#rejectPendingClientTabOpen(active.tabId, asError(error));
        void this.#publishState(active).catch(() => undefined);
      }
    );
  }

  #active(ownerWindowId: string, sessionId: string) {
    return this.#activeByOwnerWindowId.get(ownerWindowId)?.get(sessionId);
  }

  #ownerSessions(ownerWindowId: string) {
    let sessions = this.#activeByOwnerWindowId.get(ownerWindowId);
    if (!sessions) {
      sessions = new Map();
      this.#activeByOwnerWindowId.set(ownerWindowId, sessions);
    }
    return sessions;
  }

  async #evictBeforeOpening(ownerWindowId: string) {
    const sessions = this.#activeByOwnerWindowId.get(ownerWindowId);
    const overflow = Math.max(
      0,
      (sessions?.size ?? 0) - maxBrowserSidebarSessionsPerOwner + 1
    );
    const evictions = Array.from(sessions?.values() ?? []).slice(0, overflow);
    for (const oldest of evictions) {
      this.#preemptSession(ownerWindowId, oldest.sessionId);
      await this.#closeActive(oldest);
    }
  }

  async #closeBeforeOpening(ownerWindowId: string, sessionIds: readonly string[]) {
    for (const sessionId of sessionIds) {
      const victim = this.#active(ownerWindowId, sessionId);
      if (!victim) continue;
      try {
        this.#preemptSession(ownerWindowId, sessionId);
      } catch {
        // Physical teardown below is still authoritative for the fence.
      }
      try {
        await this.#closeActive(victim);
      } catch {
        // The tracked-handle check below distinguishes a real teardown failure
        // from a reporting failure after physical release.
      }
      // performClose is best-effort and deletes the native session only after
      // trying every teardown step. A reporting failure after that point must
      // not strand later exact victims or their fenced replacement.
      if (this.#active(ownerWindowId, sessionId) === victim) {
        // The ordered head is still physically live. Leave the suffix untouched
        // so the caller can retry the same exact fence after capacity is released.
        return false;
      }
    }
    return true;
  }

  #touchActive(active: ActiveBrowserSidebar) {
    const sessions = this.#activeByOwnerWindowId.get(active.ownerWindowId);
    if (sessions?.get(active.sessionId) !== active) return;
    sessions.delete(active.sessionId);
    sessions.set(active.sessionId, active);
  }

  #invalidateNavigation(
    active: ActiveBrowserSidebar,
    { preserveResume = false }: { preserveResume?: boolean } = {}
  ) {
    active.navigationGeneration += 1;
    active.navigationPendingGeneration = undefined;
    active.navigationPendingAction = undefined;
    if (!preserveResume) {
      active.navigationResumeUrl = undefined;
      active.navigationResumeAction = undefined;
    }
    active.navigationUrl = undefined;
    active.navigationUrlGeneration = undefined;
  }

  #pauseNavigation(active: ActiveBrowserSidebar) {
    // A tab an agent opened (`openClientTab`) loads its first page wherever
    // the user is: the renderer hides it at once when no browser panel shows.
    // A tab with active agent presence also keeps navigating when the renderer
    // hides the live view behind a full-window DOM overlay or another tab.
    if (
      this.#pendingClientTabOpens.has(active.tabId) ||
      active.agentPresence !== undefined
    ) {
      return;
    }
    const resumableUrl =
      active.navigationPendingGeneration === active.navigationGeneration
        ? active.navigationUrl
        : undefined;
    if (resumableUrl) active.navigationResumeUrl = resumableUrl;
    if (active.navigationPendingAction)
      active.navigationResumeAction = active.navigationPendingAction;
    this.#invalidateNavigation(active, { preserveResume: true });
    active.webContents.stop();
  }

  /** Repeats what hiding the view stopped: a page it was loading, or a back, forward or reload. */
  #resumeNavigation(active: ActiveBrowserSidebar) {
    if (active.navigationResumeUrl) {
      void this.#startNavigation(active, active.navigationResumeUrl);
    } else if (active.navigationResumeAction) {
      this.#runHistoryAction(active, active.navigationResumeAction);
    }
  }

  #runHistoryAction(active: ActiveBrowserSidebar, action: BrowserSidebarHistoryAction) {
    const { navigationHistory } = active.webContents;
    if (action === "back" && !navigationHistory.canGoBack()) return;
    if (action === "forward" && !navigationHistory.canGoForward()) return;
    this.#invalidateNavigation(active);
    active.reason = undefined;
    // Pending until the page it loads commits or loading stops.
    active.navigationPendingAction = action;
    if (action === "back") navigationHistory.goBack();
    else if (action === "forward") navigationHistory.goForward();
    else active.webContents.reload();
  }

  async #cancelInspection(active: ActiveBrowserSidebar) {
    const hadActivePageInspection = active.inspectionPageGeneration !== undefined;
    active.inspectionGeneration += 1;
    active.inspectionPageGeneration = undefined;
    const composer = active.inspectionComposer;
    if (composer) {
      await composer.finish({ status: "cancelled" });
    }
    if (!hadActivePageInspection || active.webContents.isDestroyed()) return;
    try {
      await active.webContents.executeJavaScript(
        browserSidebarElementInspectorCancelSource
      );
    } catch {
      // Navigation or teardown may destroy the page before cancellation runs.
    }
  }

  /**
   * The selected element as the page shows it, cut to the part on screen: a PNG whose longest edge is at most
   * `BROWSER_INSPECTION_SCREENSHOT_MAX_EDGE`. Undefined when none of it is on screen, no frame could be copied, or the
   * element moved while it was captured (a scroll would cut the frame where it no longer is); the selection then goes
   * without one.
   */
  async #captureInspectedElement(
    active: ActiveBrowserSidebar
  ): Promise<Uint8Array | undefined> {
    // Where the element is now: the page may have scrolled since the click.
    const rect = await this.#selectedElementRect(active);
    if (!rect) return undefined;
    const screenshot = await this.#captureElementRect(active, rect);
    if (!screenshot) return undefined;
    const after = await this.#selectedElementRect(active);
    return after &&
      after.x === rect.x &&
      after.y === rect.y &&
      after.width === rect.width &&
      after.height === rect.height
      ? screenshot
      : undefined;
  }

  /** The selected element's place in the page's viewport, in CSS pixels, as the page reports it now. */
  async #selectedElementRect(
    active: ActiveBrowserSidebar
  ): Promise<SurfaceBounds | undefined> {
    if (active.closing || active.webContents.isDestroyed()) return undefined;
    const rect = (await active.webContents
      .executeJavaScript(browserSidebarElementInspectorRectSource)
      .catch(() => undefined)) as Partial<SurfaceBounds> | undefined;
    const { height, width, x, y } = rect ?? {};
    return [height, width, x, y].every(
      (value) => typeof value === "number" && Number.isFinite(value)
    )
      ? ({ height, width, x, y } as SurfaceBounds)
      : undefined;
  }

  async #captureElementRect(
    active: ActiveBrowserSidebar,
    rect: SurfaceBounds
  ): Promise<Uint8Array | undefined> {
    // The page measures in CSS pixels; the capture is in the view's.
    const zoom = active.webContents.getZoomFactor();
    const viewport = active.view.getBounds();
    const left = Math.max(0, Math.floor(rect.x * zoom));
    const top = Math.max(0, Math.floor(rect.y * zoom));
    const right = Math.min(viewport.width, Math.ceil((rect.x + rect.width) * zoom));
    const bottom = Math.min(viewport.height, Math.ceil((rect.y + rect.height) * zoom));
    if (right - left < 1 || bottom - top < 1) return undefined;
    for (let attempt = 1; ; attempt += 1) {
      try {
        const image = await active.webContents.capturePage({
          height: bottom - top,
          width: right - left,
          x: left,
          y: top,
        });
        const size = image.getSize();
        if (size.width === 0 || size.height === 0) return undefined;
        const scale = Math.min(
          1,
          BROWSER_INSPECTION_SCREENSHOT_MAX_EDGE / Math.max(size.width, size.height)
        );
        const png = (
          scale < 1
            ? image.resize({
                height: Math.max(1, Math.round(size.height * scale)),
                quality: "best",
                width: Math.max(1, Math.round(size.width * scale)),
              })
            : image
        ).toPNG();
        return png.byteLength > 0 && png.byteLength <= CLIENT_SCREENSHOT_MAX_BYTES
          ? png
          : undefined;
      } catch {
        // As in `capture`: the compositor can refuse one copy of a frame.
        if (
          attempt === BROWSER_SIDEBAR_CAPTURE_ATTEMPTS ||
          active.closing ||
          active.webContents.isDestroyed()
        ) {
          return undefined;
        }
      }
    }
  }

  async #showInspectionComposer(
    active: ActiveBrowserSidebar,
    selection: Extract<BrowserSidebarInspectResult, { status: "selected" }>
  ): Promise<BrowserInspectionComposerResult> {
    const surface = await this.#ensureInspectionComposerSurface(active);
    if (!surface) {
      return {
        code: "composer_unavailable",
        reason: "The element composer is unavailable.",
        status: "unavailable",
      };
    }

    return await new Promise<BrowserInspectionComposerResult>((resolve) => {
      let finished = false;
      const position = () => {
        const browserBounds = active.view.getBounds();
        const width = Math.min(440, Math.max(240, browserBounds.width - 24));
        const maxHeight = Math.max(56, browserBounds.height - 24);
        const resolvedHeight = Math.min(surface.height, maxHeight);
        const x = Math.max(
          browserBounds.x + 12,
          Math.min(
            browserBounds.x + selection.element.rect.x,
            browserBounds.x + browserBounds.width - width - 12
          )
        );
        const below =
          browserBounds.y +
          selection.element.rect.y +
          selection.element.rect.height +
          12;
        const above = browserBounds.y + selection.element.rect.y - resolvedHeight - 12;
        const y =
          below + resolvedHeight <= browserBounds.y + browserBounds.height - 12
            ? below
            : Math.max(browserBounds.y + 12, above);
        surface.view.setBounds({ height: resolvedHeight, width, x, y });
      };
      const finish = async (result: BrowserInspectionComposerResult) => {
        if (finished) return;
        finished = true;
        if (active.inspectionComposer?.view === surface.view) {
          active.inspectionComposer = undefined;
        }
        try {
          surface.view.setVisible(false);
        } catch {
          // Owner teardown may already have destroyed the reusable surface.
        }
        this.#syncAgentControlOverlay(active.ownerWindowId);
        resolve(result);
      };
      active.inspectionComposer = { finish, position, selection, view: surface.view };
      this.#syncAgentControlOverlay(active.ownerWindowId);
      position();
      surface.view.setVisible(true);
      surface.webContents.focus();
      void surface.webContents
        .executeJavaScript(browserInspectionComposerActivateSource)
        .catch(() =>
          finish({
            code: "composer_activation_failed",
            reason: "The element composer could not be activated.",
            status: "unavailable",
          })
        );
    });
  }

  async #ensureInspectionComposerSurface(
    active: ActiveBrowserSidebar
  ): Promise<BrowserInspectionComposerSurface | undefined> {
    const current = active.inspectionComposerSurface;
    if (current && !current.webContents.isDestroyed()) {
      return (await current.ready) ? current : undefined;
    }
    const createView = this.#createComposerView;
    const composerUrl = this.#composerUrl;
    if (!createView || !composerUrl || active.closing) return undefined;

    const view = createView();
    const webContents = view.webContents;
    let readySettled = false;
    let resolveReady!: (ready: boolean) => void;
    const ready = new Promise<boolean>((resolve) => {
      resolveReady = (value) => {
        if (readySettled) return;
        readySettled = true;
        resolve(value);
      };
    });
    const surface: BrowserInspectionComposerSurface = {
      height: 76,
      ready,
      rendererLoading: true,
      view,
      webContents,
    };
    active.inspectionComposerSurface = surface;

    webContents.setWindowOpenHandler(() => ({ action: "deny" }));
    webContents.on("will-navigate", (event, url) => {
      const targetUrl = typeof url === "string" ? url : event.url;
      if (!isAllowedUrl(targetUrl, BROWSER_INSPECTION_COMPOSER_NAVIGATION_ORIGINS)) {
        event.preventDefault();
      }
    });
    webContents.on("destroyed", () => {
      resolveReady(false);
      try {
        active.owner.contentView.removeChildView(view);
      } catch {
        // Owner teardown may remove the child first.
      }
      try {
        view.setVisible(false);
      } catch {
        // The native view may already be gone with its WebContents.
      }
      if (active.inspectionComposerSurface === surface) {
        active.inspectionComposerSurface = undefined;
      }
      if (active.inspectionComposer?.view === view) {
        void active.inspectionComposer.finish({
          code: "composer_closed",
          reason: "The element composer closed before the prompt was sent.",
          status: "unavailable",
        });
      }
    });
    webContents.on("did-start-loading", () => {
      surface.rendererLoading = true;
    });
    webContents.on("console-message", (...args) => {
      const message = consoleMessageFromArgs(args);
      if (!message?.startsWith(browserInspectionComposerConsolePrefix)) return;
      const payload = parseInspectionComposerMessage(
        message.slice(browserInspectionComposerConsolePrefix.length)
      );
      if (!payload) return;
      if (payload.type === "layout") {
        const restoreComposer =
          surface.rendererLoading && active.inspectionComposer?.view === view;
        surface.rendererLoading = false;
        surface.height = payload.height;
        resolveReady(true);
        const composer = active.inspectionComposer;
        composer?.position();
        if (restoreComposer && composer?.view === view) {
          view.setVisible(true);
          webContents.focus();
          void webContents
            .executeJavaScript(browserInspectionComposerRestoreSource)
            .catch(() => undefined);
        }
        return;
      }
      const composer = active.inspectionComposer;
      if (!composer || composer.view !== view) return;
      if (payload.type === "cancel") {
        void composer.finish({ status: "reselect" });
        return;
      }
      void composer.finish({
        ...composer.selection,
        userMessage: payload.message,
      });
    });
    view.setBackgroundColor?.("#00000000");
    view.setVisible(false);
    active.owner.contentView.addChildView(view);
    void webContents.loadURL(composerUrl).catch(() => {
      resolveReady(false);
      if (active.inspectionComposerSurface === surface) {
        active.inspectionComposerSurface = undefined;
      }
      try {
        active.owner.contentView.removeChildView(view);
      } catch {
        // Owner teardown may remove the child first.
      }
      if (!webContents.isDestroyed()) {
        webContents.close({ waitForBeforeUnload: false });
      }
    });
    return (await ready) ? surface : undefined;
  }

  #disposeInspectionComposerSurface(active: ActiveBrowserSidebar) {
    const surface = active.inspectionComposerSurface;
    active.inspectionComposerSurface = undefined;
    if (!surface) return;
    try {
      active.owner.contentView.removeChildView(surface.view);
    } catch {
      // Owner teardown may remove the child first.
    }
    try {
      surface.view.setVisible(false);
    } catch {
      // Continue to explicit WebContents teardown.
    }
    if (!surface.webContents.isDestroyed()) {
      surface.webContents.close({ waitForBeforeUnload: false });
    }
  }

  #isCurrentNavigation(active: ActiveBrowserSidebar, navigationGeneration: number) {
    return (
      !active.closing &&
      active.navigationGeneration === navigationGeneration &&
      this.#active(active.ownerWindowId, active.sessionId) === active
    );
  }

  #isCurrentNavigationFailure(
    active: ActiveBrowserSidebar,
    validatedUrl: string | undefined
  ) {
    if (
      !active.navigationUrl ||
      active.navigationUrlGeneration !== active.navigationGeneration ||
      !validatedUrl ||
      !isSafeBrowserSidebarUrl(validatedUrl)
    ) {
      return false;
    }
    const failedUrl = normalizeBrowserSidebarUrl(validatedUrl);
    return failedUrl === active.navigationUrl;
  }

  #deleteActive(active: ActiveBrowserSidebar) {
    active.agentControlTaken = false;
    this.#clearAgentPresenceSync(active, { detach: false });
    active.passkeys?.dispose();
    if (this.#foregroundSessionIds.get(active.ownerWindowId) === active.sessionId) {
      this.#foregroundSessionIds.delete(active.ownerWindowId);
    }
    if (this.#activeByTabId.get(active.tabId) === active) {
      this.#activeByTabId.delete(active.tabId);
      this.#resolvePendingClientTabClose(active);
    }
    const sessions = this.#activeByOwnerWindowId.get(active.ownerWindowId);
    if (sessions?.get(active.sessionId) === active) {
      sessions.delete(active.sessionId);
      if (sessions.size === 0) {
        this.#activeByOwnerWindowId.delete(active.ownerWindowId);
      }
    }
    this.#syncAgentControlOverlay(active.ownerWindowId);
  }

  #hideOtherSessions(ownerWindowId: string, sessionId: string) {
    this.#foregroundSessionIds.set(ownerWindowId, sessionId);
    const sessions = this.#activeByOwnerWindowId.get(ownerWindowId);
    for (const active of sessions?.values() ?? []) {
      if (active.sessionId === sessionId || active.closing) continue;
      if (!active.webContents.isDestroyed()) {
        this.#pauseNavigation(active);
      }
      active.visible = false;
      active.view.setVisible(false);
    }
    this.#syncAgentControlOverlay(ownerWindowId);
  }

  #preemptSession(ownerWindowId: string, sessionId: string) {
    const active = this.#active(ownerWindowId, sessionId);
    if (!active) return;
    active.closing = true;
    active.visible = false;
    void this.#cancelInspection(active);
    this.#invalidateNavigation(active);
    if (!active.webContents.isDestroyed()) {
      active.webContents.stop();
    }
    active.view.setVisible(false);
    this.#syncAgentControlOverlay(ownerWindowId);
  }

  #agentControlFor(
    active: ActiveBrowserSidebar
  ): BrowserSidebarAgentControl | undefined {
    if (active.agentControlTaken) return "human";
    if (active.agentPresence) return "agent";
    return undefined;
  }

  #syncAgentControlOverlay(
    ownerWindowId: string,
    options: { bringToFront?: boolean } = {}
  ) {
    const foregroundSessionId = this.#foregroundSessionIds.get(ownerWindowId);
    const active = foregroundSessionId
      ? this.#active(ownerWindowId, foregroundSessionId)
      : undefined;
    const agentControl = active ? this.#agentControlFor(active) : undefined;
    const existing = this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId);

    // Case B: control ended, tab closed, or switched to a tab without agent control.
    if (
      !active ||
      active.closing ||
      active.webContents.isDestroyed() ||
      !agentControl
    ) {
      if (!existing) return;
      const isOntologicalExit = Boolean(
        active &&
        active.visible &&
        !active.closing &&
        !active.webContents.isDestroyed() &&
        !active.inspectionComposer &&
        !agentControl
      );
      if (
        isOntologicalExit &&
        existing.visible &&
        existing.ready &&
        existing.lastAgentControl
      ) {
        if (existing.exiting) return;
        existing.exiting = true;
        existing.exitGeneration += 1;
        existing.stateGeneration += 1;
        existing.activeSessionId = undefined;
        const generation = existing.exitGeneration;
        const browserBounds = active!.view.getBounds();
        const maxWidth = Math.max(0, browserBounds.width - 8);
        const clientSettings =
          this.#latestClientSettings ?? this.#getClientSettings?.();
        this.#pushAgentControlOverlayState(existing, {
          agentControl: existing.lastAgentControl,
          animate: true,
          ...(clientSettings ? { clientSettings } : {}),
          disabled: true,
          exitGeneration: generation,
          maxWidth,
          presented: false,
          sessionId: null,
          stateGeneration: existing.stateGeneration,
        });
        this.#cancelAgentControlOverlayExitTimer(existing);
        existing.cancelExitTimer = this.#clock.setTimer(260, () => {
          this.#finishAgentControlOverlayExit(ownerWindowId, generation);
        });
        return;
      }

      this.#hideAndClearAgentControlOverlay(existing);
      return;
    }

    // Once this tab's control span has degraded to inline fallback, hide any overlay
    // left over from another tab and never create another overlay view for this tab.
    if (active.agentControlOverlayUnavailable) {
      if (existing) {
        this.#hideAndClearAgentControlOverlay(existing);
      }
      return;
    }

    // Case A: the foreground tab still has agent control, only temporarily hidden
    // (sidebar/overlay suppression, inspection composer, or tiny viewport).
    // Hide the native view without clearing DOM or layoutReady so restoration is instant.
    const browserBounds = active.view.getBounds();
    if (
      !active.visible ||
      Boolean(active.inspectionComposer) ||
      browserBounds.width < 160 ||
      browserBounds.height < 96
    ) {
      if (existing) {
        this.#cancelAgentControlOverlayReadyTimer(existing);
        if (existing.exiting) {
          this.#cancelAgentControlOverlayExitTimer(existing);
          existing.exiting = false;
          existing.layoutReady = false;
          existing.activeSessionId = undefined;
          existing.lastAgentControl = undefined;
          existing.stateGeneration += 1;
          existing.pendingEnterAnimation = true;
        }
        if (existing.visible) {
          try {
            existing.view.setVisible(false);
          } catch {
            // Owner teardown may already have removed the overlay view.
          }
          existing.visible = false;
        }
      }
      return;
    }

    const overlay = this.#ensureAgentControlOverlaySurface(ownerWindowId, active.owner);
    if (!overlay) return;

    if (overlay.exiting) {
      this.#cancelAgentControlOverlayExitTimer(overlay);
      overlay.exiting = false;
      overlay.exitGeneration += 1;
      overlay.pendingEnterAnimation = true;
    }

    if (
      overlay.activeSessionId !== active.sessionId ||
      overlay.lastAgentControl !== agentControl
    ) {
      overlay.stateGeneration += 1;
      overlay.activeSessionId = active.sessionId;
      overlay.lastAgentControl = agentControl;
    }

    const maxWidth = Math.max(0, browserBounds.width - 8);
    const width = Math.min(overlay.width, maxWidth);
    const height = Math.min(overlay.height, browserBounds.height);
    const x = Math.round(browserBounds.x + (browserBounds.width - width) / 2);
    const y = Math.round(browserBounds.y + browserBounds.height - height);
    overlay.view.setBounds({ height, width, x, y });

    if (options.bringToFront || !overlay.visible) {
      try {
        active.owner.contentView.addChildView(overlay.view);
      } catch {
        // Owner teardown may already have destroyed the content view.
      }
    }

    if (!overlay.confirmedPresented) {
      this.#armAgentControlOverlayReadyTimer(ownerWindowId, overlay);
    }

    const clientSettings = this.#latestClientSettings ?? this.#getClientSettings?.();
    if (overlay.ready && overlay.layoutReady) {
      if (!overlay.visible) {
        overlay.view.setVisible(true);
        overlay.visible = true;
      }
      const animateEnter =
        overlay.pendingEnterAnimation && !active.agentControlOverlayPresented;
      overlay.pendingEnterAnimation = false;
      active.agentControlOverlayPresented = true;
      if (!overlay.webContents.isDestroyed()) {
        this.#pushAgentControlOverlayState(overlay, {
          agentControl,
          animate: animateEnter,
          ...(clientSettings ? { clientSettings } : {}),
          disabled: false,
          maxWidth,
          presented: true,
          sessionId: active.sessionId,
          stateGeneration: overlay.stateGeneration,
        });
      }
    } else {
      if (overlay.visible) {
        overlay.view.setVisible(false);
        overlay.visible = false;
      }
      if (overlay.ready && !overlay.webContents.isDestroyed()) {
        this.#pushAgentControlOverlayState(overlay, {
          agentControl,
          animate: !active.agentControlOverlayPresented,
          ...(clientSettings ? { clientSettings } : {}),
          disabled: false,
          maxWidth,
          presented: false,
          sessionId: active.sessionId,
          stateGeneration: overlay.stateGeneration,
        });
      }
    }
  }

  #cancelAgentControlOverlayExitTimer(overlay: BrowserAgentControlOverlaySurface) {
    const cancel = overlay.cancelExitTimer;
    overlay.cancelExitTimer = undefined;
    cancel?.();
  }

  #cancelAgentControlOverlayReadyTimer(overlay: BrowserAgentControlOverlaySurface) {
    const cancel = overlay.cancelReadyTimer;
    overlay.cancelReadyTimer = undefined;
    cancel?.();
  }

  #armAgentControlOverlayReadyTimer(
    ownerWindowId: string,
    overlay: BrowserAgentControlOverlaySurface
  ) {
    if (overlay.confirmedPresented || overlay.cancelReadyTimer) return;
    overlay.cancelReadyTimer = this.#clock.setTimer(
      AGENT_CONTROL_OVERLAY_STARTUP_TIMEOUT_MS,
      () => {
        overlay.cancelReadyTimer = undefined;
        if (!overlay.confirmedPresented) {
          this.#failAgentControlOverlay(ownerWindowId, overlay);
        }
      }
    );
  }

  #finishAgentControlOverlayExit(ownerWindowId: string, generation: number) {
    const overlay = this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId);
    if (!overlay || !overlay.exiting || overlay.exitGeneration !== generation) {
      return;
    }
    this.#cancelAgentControlOverlayExitTimer(overlay);
    this.#cancelAgentControlOverlayReadyTimer(overlay);
    overlay.exiting = false;
    overlay.layoutReady = false;
    overlay.confirmedPresented = false;
    overlay.activeSessionId = undefined;
    overlay.lastAgentControl = undefined;
    overlay.stateGeneration += 1;
    overlay.pendingEnterAnimation = true;
    if (overlay.visible) {
      try {
        overlay.view.setVisible(false);
      } catch {
        // Owner teardown may already have removed the overlay view.
      }
      overlay.visible = false;
    }
    if (overlay.ready && !overlay.webContents.isDestroyed()) {
      this.#pushAgentControlOverlayState(overlay, {
        agentControl: null,
        animate: false,
        disabled: false,
        presented: false,
        sessionId: null,
        stateGeneration: overlay.stateGeneration,
      });
    }
  }

  #hideAndClearAgentControlOverlay(overlay: BrowserAgentControlOverlaySurface) {
    this.#cancelAgentControlOverlayExitTimer(overlay);
    this.#cancelAgentControlOverlayReadyTimer(overlay);
    overlay.exiting = false;
    overlay.layoutReady = false;
    overlay.confirmedPresented = false;
    if (
      overlay.activeSessionId !== undefined ||
      overlay.lastAgentControl !== undefined
    ) {
      overlay.stateGeneration += 1;
    }
    overlay.activeSessionId = undefined;
    overlay.lastAgentControl = undefined;
    overlay.pendingEnterAnimation = true;
    if (overlay.visible) {
      try {
        overlay.view.setVisible(false);
      } catch {
        // Owner teardown may already have removed the overlay view.
      }
      overlay.visible = false;
    }
    if (overlay.ready && !overlay.webContents.isDestroyed()) {
      this.#pushAgentControlOverlayState(overlay, {
        agentControl: null,
        animate: false,
        disabled: false,
        presented: false,
        sessionId: null,
        stateGeneration: overlay.stateGeneration,
      });
    }
  }

  #failAgentControlOverlay(
    ownerWindowId: string,
    surface: BrowserAgentControlOverlaySurface
  ) {
    if (this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId) !== surface) {
      return;
    }
    this.#disposeAgentControlOverlay(ownerWindowId);
    if (this.#disposed) return;

    const foregroundSessionId = this.#foregroundSessionIds.get(ownerWindowId);
    const active = foregroundSessionId
      ? this.#active(ownerWindowId, foregroundSessionId)
      : undefined;
    if (active && !active.closing && !this.#isWebContentsDestroyed(active)) {
      active.agentControlOverlayUnavailable = true;
      void this.#publishState(active).catch(() => undefined);
    }
  }

  #pushAgentControlOverlayState(
    overlay: BrowserAgentControlOverlaySurface,
    payload: {
      agentControl: BrowserSidebarAgentControl | null;
      animate: boolean;
      clientSettings?: CommaClientSettings | undefined;
      disabled: boolean;
      exitGeneration?: number | undefined;
      maxWidth?: number | undefined;
      presented: boolean;
      sessionId: string | null;
      stateGeneration: number;
    }
  ) {
    const payloadJson = JSON.stringify(payload);
    if (payloadJson === overlay.lastPayloadJson) return;
    overlay.lastPayloadJson = payloadJson;
    const loadGeneration = overlay.loadGeneration;
    const stateGeneration = overlay.stateGeneration;
    void overlay.webContents
      .executeJavaScript(
        `globalThis.dispatchEvent(new CustomEvent('comma-browser-agent-control-state', { detail: ${payloadJson} }));`
      )
      .then(() => {
        if (
          this.#agentControlOverlayByOwnerWindowId.get(overlay.ownerWindowId) ===
            overlay &&
          overlay.loadGeneration === loadGeneration &&
          overlay.stateGeneration === stateGeneration &&
          payload.presented &&
          overlay.ready &&
          overlay.layoutReady &&
          overlay.visible &&
          !overlay.exiting
        ) {
          overlay.confirmedPresented = true;
          this.#cancelAgentControlOverlayReadyTimer(overlay);
        }
      })
      .catch(() => {
        if (
          this.#agentControlOverlayByOwnerWindowId.get(overlay.ownerWindowId) !==
            overlay ||
          overlay.loadGeneration !== loadGeneration
        ) {
          return;
        }
        overlay.lastPayloadJson = undefined;
        this.#failAgentControlOverlay(overlay.ownerWindowId, overlay);
      });
  }

  #ensureAgentControlOverlaySurface(
    ownerWindowId: string,
    owner: BrowserSidebarOwnerWindowLike
  ): BrowserAgentControlOverlaySurface | undefined {
    const current = this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId);
    if (current && !current.webContents.isDestroyed()) {
      return current;
    }
    const createView = this.#createAgentControlOverlayView;
    const overlayUrl = this.#agentControlOverlayUrl;
    if (!createView || !overlayUrl || this.#disposed || owner.isDestroyed?.()) {
      return undefined;
    }

    const view = createView();
    const webContents = view.webContents;
    const surface: BrowserAgentControlOverlaySurface = {
      confirmedPresented: false,
      exitGeneration: 0,
      exiting: false,
      height: 64,
      layoutReady: false,
      loadGeneration: 0,
      owner,
      ownerWindowId,
      pendingEnterAnimation: true,
      ready: false,
      stateGeneration: 0,
      view,
      visible: false,
      webContents,
      width: 280,
    };
    this.#agentControlOverlayByOwnerWindowId.set(ownerWindowId, surface);
    this.#armAgentControlOverlayReadyTimer(ownerWindowId, surface);

    webContents.setWindowOpenHandler(() => ({ action: "deny" }));
    webContents.on("will-navigate", (event, url) => {
      const targetUrl = typeof url === "string" ? url : event.url;
      if (!isAllowedUrl(targetUrl, BROWSER_INSPECTION_COMPOSER_NAVIGATION_ORIGINS)) {
        event.preventDefault();
      }
    });
    webContents.on("destroyed", () => {
      try {
        owner.contentView.removeChildView(view);
      } catch {
        // Owner teardown may remove the child first.
      }
      try {
        view.setVisible(false);
      } catch {
        // The native view may already be gone with its WebContents.
      }
      if (this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId) === surface) {
        this.#agentControlOverlayByOwnerWindowId.delete(ownerWindowId);
      }
      const foregroundSessionId = this.#foregroundSessionIds.get(ownerWindowId);
      const active = foregroundSessionId
        ? this.#active(ownerWindowId, foregroundSessionId)
        : undefined;
      if (active && !active.closing && !this.#isWebContentsDestroyed(active)) {
        void this.#publishState(active).catch(() => undefined);
      }
    });
    webContents.on("render-process-gone", () => {
      this.#failAgentControlOverlay(ownerWindowId, surface);
    });
    webContents.on("did-start-loading", () => {
      this.#cancelAgentControlOverlayExitTimer(surface);
      surface.loadGeneration += 1;
      surface.exiting = false;
      surface.ready = false;
      surface.layoutReady = false;
      surface.confirmedPresented = false;
      surface.lastPayloadJson = undefined;
      surface.pendingEnterAnimation = true;
      if (surface.visible) {
        try {
          surface.view.setVisible(false);
        } catch {
          // Owner teardown may already have removed the overlay view.
        }
        surface.visible = false;
      }
      this.#armAgentControlOverlayReadyTimer(ownerWindowId, surface);
    });
    webContents.on("console-message", (...args) => {
      const message = consoleMessageFromArgs(args);
      if (!message?.startsWith(browserAgentControlConsolePrefix)) return;
      const payload = parseAgentControlOverlayMessage(
        message.slice(browserAgentControlConsolePrefix.length)
      );
      if (!payload) return;
      if (payload.type === "ready") {
        surface.ready = true;
        surface.lastPayloadJson = undefined;
        this.#syncAgentControlOverlay(ownerWindowId);
        return;
      }
      if (payload.type === "layout") {
        const wasVisible = surface.visible;
        surface.width = payload.width;
        surface.height = payload.height;
        surface.layoutReady = true;
        this.#syncAgentControlOverlay(ownerWindowId);
        if (!wasVisible && surface.visible) {
          const foregroundSessionId = this.#foregroundSessionIds.get(ownerWindowId);
          const active = foregroundSessionId
            ? this.#active(ownerWindowId, foregroundSessionId)
            : undefined;
          if (active && !active.closing && !this.#isWebContentsDestroyed(active)) {
            void this.#publishState(active).catch(() => undefined);
          }
        }
        return;
      }
      if (payload.type === "exited") {
        this.#finishAgentControlOverlayExit(ownerWindowId, payload.generation);
        return;
      }
      void this.#handleAgentControlOverlayAction(
        ownerWindowId,
        payload.action,
        payload.sessionId,
        payload.generation
      ).catch(() => undefined);
    });
    view.setBackgroundColor?.("#00000000");
    view.setVisible(false);
    owner.contentView.addChildView(view);
    void webContents.loadURL(overlayUrl).catch(() => {
      this.#failAgentControlOverlay(ownerWindowId, surface);
    });
    return surface;
  }

  #disposeAgentControlOverlay(ownerWindowId: string) {
    const surface = this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId);
    if (!surface) return;
    this.#agentControlOverlayByOwnerWindowId.delete(ownerWindowId);
    this.#cancelAgentControlOverlayExitTimer(surface);
    this.#cancelAgentControlOverlayReadyTimer(surface);
    surface.exiting = false;
    surface.visible = false;
    try {
      surface.owner.contentView.removeChildView(surface.view);
    } catch {
      // Owner teardown may remove the child first.
    }
    try {
      surface.view.setVisible(false);
    } catch {
      // Continue to explicit WebContents teardown.
    }
    if (!surface.webContents.isDestroyed()) {
      surface.webContents.close({ waitForBeforeUnload: false });
    }
  }

  async #handleAgentControlOverlayAction(
    ownerWindowId: string,
    action: "take" | "return",
    sessionId: string,
    generation: number
  ) {
    const surface = this.#agentControlOverlayByOwnerWindowId.get(ownerWindowId);
    if (
      !surface ||
      surface.exiting ||
      surface.activeSessionId !== sessionId ||
      surface.stateGeneration !== generation
    ) {
      return;
    }
    const foregroundSessionId = this.#foregroundSessionIds.get(ownerWindowId);
    if (foregroundSessionId !== sessionId) return;
    const active = this.#active(ownerWindowId, foregroundSessionId);
    if (
      !active ||
      active.sessionId !== sessionId ||
      !active.visible ||
      active.closing ||
      active.webContents.isDestroyed()
    ) {
      return;
    }
    if (action === "take") {
      if (active.agentControlTaken || !active.agentPresence) return;
      await this.#takeAgentControl(active, { focusWebContents: true });
    } else {
      if (!active.agentControlTaken) return;
      active.agentControlTaken = false;
      if (!active.agentPresence) {
        active.agentControlOverlayPresented = false;
        active.agentControlOverlayUnavailable = false;
      }
      active.agentControlReturnRevision = ++this.#nextAgentControlReturnRevision;
    }
    this.#syncAgentControlOverlay(ownerWindowId);
    await this.#publishState(active);
  }

  #preemptOwner(ownerWindowId: string) {
    for (const active of this.#activeByOwnerWindowId.get(ownerWindowId)?.values() ??
      []) {
      this.#preemptSession(ownerWindowId, active.sessionId);
    }
  }

  #installOwnerLifecycle(ownerWindowId: string, owner: BrowserSidebarOwnerWindowLike) {
    if (this.#releaseOwnerLifecycleByWindowId.has(ownerWindowId)) return;
    const webContents = owner.webContents;
    if (
      !webContents ||
      typeof webContents.on !== "function" ||
      typeof webContents.removeListener !== "function"
    ) {
      return;
    }

    const resetOwner = () => {
      void this.disposeOwner(ownerWindowId).catch(() => undefined);
    };
    const onDidStartNavigation = (...args: unknown[]) => {
      const isInPlace = args[2];
      const isMainFrame = args[3];
      if (isInPlace === true || isMainFrame === false) return;
      resetOwner();
    };
    const onRenderProcessGone = () => resetOwner();
    webContents.on("did-start-navigation", onDidStartNavigation);
    webContents.on("render-process-gone", onRenderProcessGone);
    this.#releaseOwnerLifecycleByWindowId.set(ownerWindowId, () => {
      webContents.removeListener("did-start-navigation", onDidStartNavigation);
      webContents.removeListener("render-process-gone", onRenderProcessGone);
    });
  }

  #releaseOwnerLifecycle(ownerWindowId: string) {
    const release = this.#releaseOwnerLifecycleByWindowId.get(ownerWindowId);
    if (!release) return;
    this.#releaseOwnerLifecycleByWindowId.delete(ownerWindowId);
    release();
  }

  #requireAvailable() {
    if (this.#disposed) {
      throw new Error("Browser sidebar service is disposed.");
    }
  }

  #enqueueOwnerOperation<T>(
    ownerWindowId: string,
    operation: () => Promise<T>
  ): Promise<T> {
    return enqueueKeyedOperation(
      this.#operationTailByOwnerWindowId,
      ownerWindowId,
      operation
    );
  }

  // Client agent, CDP and screenshot calls serialize per tab so their debugger
  // attachments never collide, without blocking window UI updates (resizing,
  // tab switching, overlay capture) on a long-running agent command.
  #enqueueClientOperation<T>(tabId: string, operation: () => Promise<T>): Promise<T> {
    return enqueueKeyedOperation(this.#clientOperationTailByTabId, tabId, operation);
  }
}

function enqueueKeyedOperation<T>(
  tails: Map<string, Promise<void>>,
  key: string,
  operation: () => Promise<T>
): Promise<T> {
  const previous = tails.get(key) ?? Promise.resolve();
  const result = previous.catch(() => undefined).then(operation);
  const tail = result.then(
    () => undefined,
    () => undefined
  );
  tails.set(key, tail);
  void tail.finally(() => {
    if (tails.get(key) === tail) {
      tails.delete(key);
    }
  });
  return result;
}

async function withWallTimeout<T>(
  clock: MainClock,
  operation: Promise<T>,
  timeoutMs: number,
  message: string
): Promise<T> {
  let cancelTimer: (() => void) | undefined;
  try {
    return await Promise.race([
      operation,
      new Promise<never>((_resolve, reject) => {
        cancelTimer = clock.setTimer(timeoutMs, () => reject(new Error(message)));
      }),
    ]);
  } finally {
    cancelTimer?.();
  }
}

function asError(error: unknown) {
  return error instanceof Error ? error : new Error(String(error));
}

type InspectionComposerMessage =
  | { height: number; type: "layout" }
  | { type: "cancel" }
  | { message: string; type: "submit" };

type AgentControlOverlayMessage =
  | { type: "ready" }
  | { height: number; type: "layout"; width: number }
  | {
      action: "take" | "return";
      generation: number;
      sessionId: string;
      type: "action";
    }
  | { generation: number; type: "exited" };

function consoleMessageFromArgs(args: unknown[]) {
  for (const argument of args) {
    if (typeof argument === "string") return argument;
    if (
      argument &&
      typeof argument === "object" &&
      "message" in argument &&
      typeof argument.message === "string"
    ) {
      return argument.message;
    }
  }
  return undefined;
}

function nextMainTurn() {
  return new Promise<void>((resolve) => setImmediate(resolve));
}

const browserInspectionComposerActivateSource =
  "globalThis.dispatchEvent(new CustomEvent('comma-browser-inspection-composer-activate', { detail: { resetDraft: true } }));";

const browserInspectionComposerRestoreSource =
  "globalThis.dispatchEvent(new CustomEvent('comma-browser-inspection-composer-activate', { detail: { resetDraft: false } }));";

function parseInspectionComposerMessage(
  value: string
): InspectionComposerMessage | undefined {
  let payload: unknown;
  try {
    payload = JSON.parse(value);
  } catch {
    return undefined;
  }
  if (!payload || typeof payload !== "object" || !("type" in payload)) {
    return undefined;
  }
  if (payload.type === "cancel") return { type: "cancel" };
  if (
    payload.type === "layout" &&
    "height" in payload &&
    typeof payload.height === "number" &&
    Number.isFinite(payload.height)
  ) {
    return {
      height: Math.min(240, Math.max(56, Math.ceil(payload.height))),
      type: "layout",
    };
  }
  if (
    payload.type === "submit" &&
    "message" in payload &&
    typeof payload.message === "string"
  ) {
    const message = payload.message.trim();
    if (message.length > 0 && message.length <= 4_000) {
      return { message, type: "submit" };
    }
  }
  return undefined;
}

function parseAgentControlOverlayMessage(
  value: string
): AgentControlOverlayMessage | undefined {
  let payload: unknown;
  try {
    payload = JSON.parse(value);
  } catch {
    return undefined;
  }
  if (!payload || typeof payload !== "object" || !("type" in payload)) {
    return undefined;
  }
  if (payload.type === "ready") return { type: "ready" };
  if (
    payload.type === "layout" &&
    "width" in payload &&
    "height" in payload &&
    typeof payload.width === "number" &&
    typeof payload.height === "number" &&
    Number.isFinite(payload.width) &&
    Number.isFinite(payload.height)
  ) {
    return {
      height: Math.min(160, Math.max(40, Math.ceil(payload.height))),
      type: "layout",
      width: Math.min(1_200, Math.max(120, Math.ceil(payload.width))),
    };
  }
  if (
    payload.type === "action" &&
    "action" in payload &&
    (payload.action === "take" || payload.action === "return") &&
    "sessionId" in payload &&
    typeof payload.sessionId === "string" &&
    payload.sessionId.length > 0 &&
    "generation" in payload &&
    typeof payload.generation === "number" &&
    Number.isInteger(payload.generation) &&
    payload.generation > 0
  ) {
    return {
      action: payload.action,
      generation: payload.generation,
      sessionId: payload.sessionId,
      type: "action",
    };
  }
  if (
    payload.type === "exited" &&
    "generation" in payload &&
    typeof payload.generation === "number" &&
    Number.isInteger(payload.generation) &&
    payload.generation > 0
  ) {
    return { generation: payload.generation, type: "exited" };
  }
  return undefined;
}

export function installBrowserSidebarSecurity(
  webContents: BrowserSidebarWebContentsLike,
  {
    clock = realMainClock,
    partition = BROWSER_SIDEBAR_PARTITION,
    sitePermissions,
    handleAppLink,
  }: {
    clock?: MainClock | undefined;
    partition?: string | undefined;
    sitePermissions?: BrowserSitePermissions | undefined;
    handleAppLink?: ((url: string) => boolean) | undefined;
  } = {}
) {
  const preventUnsafeNavigation = (event: NavigationEvent) => {
    if (handleAppLink?.(event.url) || !isSafeBrowserSidebarUrl(event.url)) {
      event.preventDefault();
    }
  };

  // A sign-in flow hands the account provider a popup and waits on the
  // `WindowProxy` it gets back: only a real child window carries `opener`,
  // `postMessage`, and `close` between the two pages. Denying the request
  // hands the page `null` instead, which every provider reports as a blocked
  // popup, and `target="_blank"` becomes a click that does nothing at all.
  //
  // What denial was really buying was the popup blocker Electron does not
  // ship: without one, a page opens windows on load, unprompted. Spend a
  // user gesture per window instead, the way Chromium does.
  let userActivatedAt: number | undefined;
  webContents.on("before-input-event", (_event, input) => {
    if (isBrowserSidebarKeyboardActivation(input)) {
      userActivatedAt = clock.now();
    }
  });
  webContents.on("before-mouse-event", (_event, input) => {
    if (input.type === "mouseDown") {
      userActivatedAt = clock.now();
    }
  });
  webContents.setWindowOpenHandler(({ url }) => {
    if (handleAppLink?.(url)) return { action: "deny" };
    if (
      !isSafeBrowserSidebarUrl(url) ||
      userActivatedAt === undefined ||
      clock.now() - userActivatedAt > BROWSER_SIDEBAR_USER_ACTIVATION_TIMEOUT_MS
    ) {
      return { action: "deny" };
    }
    userActivatedAt = undefined;
    return {
      action: "allow",
      overrideBrowserWindowOptions: {
        webPreferences: browserSidebarWebPreferences(partition),
      },
    };
  });
  // The popup carries the sign-in through to a redirect the opener reads, so
  // it holds the same page privileges and needs the same guards. Electron ties
  // its lifetime to this WebContents, so closing the tab closes the popup.
  webContents.on("did-create-window", (window) => {
    installBrowserSidebarSecurity(window.webContents, {
      clock,
      partition,
      sitePermissions,
      handleAppLink,
    });
  });
  webContents.on("will-frame-navigate", preventUnsafeNavigation);
  webContents.on("will-navigate", preventUnsafeNavigation);
  webContents.on("will-redirect", preventUnsafeNavigation);
  if (sitePermissions) {
    sitePermissions.install(webContents.session);
    return;
  }
  webContents.session.setPermissionCheckHandler(() => false);
  webContents.session.setPermissionRequestHandler(
    (_webContents, _permission, callback) => {
      callback(false);
    }
  );
}

const BARE_MODIFIER_KEYS = new Set([
  "",
  "Alt",
  "AltGraph",
  "CapsLock",
  "Control",
  "Fn",
  "Meta",
  "OS",
  "Shift",
  "Super",
]);

function isAgentPresenceKeyboardTakeover(input: BrowserSidebarKeyboardInputLike) {
  if (input.type !== "keyDown" || typeof input.key !== "string") return false;
  if (input.alt || input.control || input.meta) return false;
  return !BARE_MODIFIER_KEYS.has(input.key);
}

function isBrowserSidebarKeyboardActivation(input: BrowserSidebarKeyboardInputLike) {
  if (
    input.type !== "keyDown" ||
    typeof input.key !== "string" ||
    input.key === "Escape"
  ) {
    return false;
  }

  // Modifier combinations can be consumed by browser and app shortcuts. Treat
  // them conservatively instead of granting third-party page code a popup
  // budget from an input it may never receive.
  return !input.alt && !input.control && !input.meta;
}

/**
 * Gives every page in the browser sidebar partition the page preload,
 * including sign-in popups, which share the partition. The preload installs
 * the WebAuthn guard (`preload/browser-page-webauthn.ts`) and media
 * permissions query guard (`preload/browser-page-permissions.ts`) and nothing
 * else. Register it before the first tab opens.
 */
export function registerBrowserSidebarPagePreload(
  session: Pick<Session, "registerPreloadScript">,
  filePath: string
) {
  session.registerPreloadScript({
    filePath,
    id: "comma-browser-page",
    type: "frame",
  });
}

/**
 * The user agent every page in this app presents to a remote origin.
 *
 * Identity providers read `Electron/<version>` as an app-embedded webview and
 * answer with their restricted sign-in flow — Google downgrades OAuth to
 * `flowName=GeneralOAuthLite`. The engine rendering the browser sidebar is the
 * Chrome the rest of the string already names, so drop the token that is not.
 *
 * Applied through `app.userAgentFallback`, before any WebContents exists,
 * because Chromium builds the sign-in popup itself: it stamps the agent at
 * creation, ahead of any hook that could correct it, and the popup's first
 * request is the one the provider judges.
 */
export function browserFacingUserAgent(userAgent: string) {
  return userAgent.replace(/ Electron\/\S+/u, "");
}

function normalizeBrowserSidebarUrl(value: string) {
  const url = new URL(value);
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    throw new Error("Browser sidebar URLs must use http or https.");
  }
  return url.toString();
}

function isSafeBrowserSidebarUrl(value: string) {
  try {
    const protocol = new URL(value).protocol;
    return protocol === "http:" || protocol === "https:";
  } catch {
    return false;
  }
}

function currentSafeUrl(webContents: BrowserSidebarWebContentsLike, fallback: string) {
  const current = webContents.getURL();
  return isSafeBrowserSidebarUrl(current) ? current : fallback;
}

async function fetchFavicon(
  session: BrowserSidebarSessionLike,
  url: string,
  signal: AbortSignal,
  clock: MainClock
) {
  const response = await session.fetch(url, {
    signal: AbortSignal.any([
      signal,
      clockTimeoutSignal(clock, BROWSER_SIDEBAR_FAVICON_FETCH_TIMEOUT_MS),
    ]),
  });
  const type = response.headers
    .get("content-type")
    ?.split(";")[0]
    ?.trim()
    .toLowerCase();
  if (
    !response.ok ||
    !response.body ||
    !type?.startsWith("image/") ||
    Number(response.headers.get("content-length")) > maxBrowserSidebarFaviconBytes
  ) {
    await response.body?.cancel();
    return undefined;
  }
  const chunks: Uint8Array[] = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.byteLength;
    if (size > maxBrowserSidebarFaviconBytes) return undefined;
    chunks.push(chunk);
  }
  if (size === 0) return undefined;
  return `data:${type};base64,${Buffer.concat(chunks).toString("base64")}`;
}

function closeWebContents(webContents: BrowserSidebarWebContentsLike) {
  if (!webContents.isDestroyed()) {
    webContents.close({ waitForBeforeUnload: false });
  }
}

function createDestructionSignal() {
  let resolve!: () => void;
  const promise = new Promise<void>((promiseResolve) => {
    resolve = promiseResolve;
  });
  return { promise, resolve };
}

async function waitForDestructionConfirmation(
  clock: MainClock,
  active: ActiveBrowserSidebar
) {
  let cancelConfirmationTimer: (() => void) | undefined;
  try {
    await Promise.race([
      active.destructionObserved,
      new Promise<void>((resolve) => {
        // A fallback for Chromium not confirming: it runs while a test clock stands still.
        cancelConfirmationTimer = realMainClock.setTimer(
          BROWSER_SIDEBAR_CLOSE_CONFIRMATION_TIMEOUT_MS,
          resolve
        );
      }),
    ]);
  } finally {
    cancelConfirmationTimer?.();
  }
}

function browserSidebarViewId(ownerWindowId: string, sessionId: string) {
  return `view_browser_sidebar_${ownerWindowId}_${encodeURIComponent(sessionId)}`;
}

function isExpectedNavigationCancellation(error: unknown) {
  if (typeof error === "object" && error !== null) {
    const cancellation = error as { code?: unknown; errno?: unknown };
    if (cancellation.code === "ERR_ABORTED" || cancellation.errno === -3) {
      return true;
    }
  }
  return error instanceof Error && /ERR_ABORTED|\(-3\)/u.test(error.message);
}

function availableInactiveState(sessionId?: string): BrowserSidebarState {
  return {
    active: false,
    available: true,
    ...(sessionId ? { sessionId } : {}),
  };
}

function capacityBlockedState(sessionId: string): BrowserSidebarState {
  return {
    active: false,
    available: true,
    reason: "Waiting for an older browser sidebar session to finish closing.",
    reasonCode: "capacity",
    sessionId,
  };
}
