import { getWorkspaceCapabilities } from "@comma/core/contract";
import { observeDesktopLaunch } from "../analytics-launch";
import { clockInterval, realMainClock, type MainClock } from "../clock";
import { PointToAskController, type PointToAskDeps } from "../point-to-ask";
import { pointToAskChangedEvent } from "@comma/native-bridge";
import type {
  ChatViewValue,
  RouterThreadMessagesValue,
  VoiceCallValue,
} from "@comma/core/contract";
import type { ChatTarget, ChatWorkspaceResolution } from "@comma/chat-contract";
import { homedir, hostname, tmpdir } from "node:os";
import { getCommaReleaseConfig } from "../../release-config";
import type { ConnectorService } from "../connector";
import { unavailableComputerUseBridge } from "@comma/native-bridge";
import { AirDropService } from "./airdrop";
import type { SpawnAirDropHelper } from "./airdrop/helper-process";
import { AirDropSender } from "./airdrop/sender";
import { NearbyService } from "./airdrop/nearby";
import { LanNearby, type LanNearbyPlatform } from "./airdrop/lan-nearby";
import { resolveAirDropVfsPath } from "./airdrop/vfs-source";
import { approveAirDropForChat } from "./airdrop/chat-intake";
import {
  AirDropReception,
  type AirDropNotch,
  type AirDropPresentationPlatform,
} from "./airdrop/reception";
import { defaultLocalRoots } from "./synchronicity/default-root";
import { FileMacAppsSwitches, MacAppsService } from "./mac-apps";
import { startOnboardingDiscovery } from "./onboarding-discovery";
import { MacAppsEngine } from "./mac-apps/engine";
import { BlenderService, type BlenderProvider, type JpegEncoder } from "./blender";
import {
  StatusTrayInProgressTasks,
  statusTrayPreferenceContent,
  type StatusTrayContent,
} from "../status-tray";
import { StatusTrayUsage } from "../status-tray-usage";
import {
  type MeetingRecorderWindowLayout,
  type MeetingRecorderWindowDrag,
  defaultCommaClientSettings,
  type CommaClientSettings,
  defaultAirDropName,
  airDropStateChangedEvent,
  nearbyStateChangedEvent,
  appPreferencesChangedEvent,
  voiceCallAudioEvent,
  browserSidebarChangedEvent,
  browserSidebarCloseTabRequestedEvent,
  browserSidebarOpenTabRequestedEvent,
  connectorRuntimeStateChangedEvent,
  macAppsStateChangedEvent,
  blenderStateCapability,
  blenderStateChangedEvent,
  skydiveAuthStateChangedEvent,
  generatedNativeCapabilityManifest,
  messageNotificationsEvent,
  sessionStateChangedEvent,
  surfacesChangedEvent,
  audioCaptureStateChangedEvent,
  audioCaptureTranscriptionFailedEvent,
  meetingPresenceStateChangedEvent,
  proactivityStateChangedEvent,
  proactivityActivePreviewChangedEvent,
  proactivityLocalRunChangedEvent,
  computeNodeStateChangedEvent,
  unavailableBrowserSidebarState,
  type GlobalShortcutBinding,
  type AppPreferences,
  type CommaOperatingSystem,
  type ProactiveDraftPreviewState,
} from "@comma/native-bridge";
import { existsSync } from "node:fs";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { dirname, isAbsolute, join } from "node:path";
import { baseLocale, messages, type CommaLocale } from "@comma/i18n";
import {
  sessionPresenceExpectationHeader,
  sessionProductLease,
  type SessionLifecycleSnapshot,
} from "@comma/session-contract";
import { randomBytes } from "node:crypto";
import { ATTACHMENT_TRANSCODED_IMAGE_EXTENSIONS } from "@comma/core/chat";
import { MainChat } from "./chat";
import { createCoreChatPick } from "./chat/pick";
import type { TaskRequestsValue } from "@comma/core/contract";
import {
  MessageNotificationsService,
  createTaskRequestNotificationTracker,
  type MessageNotificationsPlatform,
} from "./message-notifications";
import type {
  ProductInboxListResult,
  QuickChatDictationTicket,
  QuickChatMessage,
  WorkspacesValue,
} from "@comma/core/contract";
import {
  CoreChannelService,
  CoreHostService,
  type CoreAppUpdates,
  type LocalDriveSource,
} from "./core";
import {
  IpcGateway,
  NativeEventBus,
  NativePeerBrokerService,
  type NativeObservabilitySink,
  WebContentsRegistry,
  createRolePermissionPolicy,
  createSenderPolicy,
  type NativeIpcLogger,
} from "./ipc";
import {
  createSessionBoundChatProvider,
  ElectronClipboardService,
  NativeInfoService,
  ElectronShellService,
  SessionService,
  TransportDiagnosticsService,
  registerNativeBridgeHandlers,
  type AppPreferencesProvider,
  type ClipboardProvider,
  type NotchProvider,
  type PeersProvider,
  type CoreProvider,
  type ShellProvider,
  type WindowAppearanceProvider,
  type WindowsProvider,
  type ComputeNodeProvider,
  type ConnectorRuntimeProvider,
} from "./native";
import { AppPreferencesService, type AppPreferencesPlatform } from "../app-preferences";
import type { OnboardingWindowProvider } from "../onboarding-window";
import { type NotchPresentation } from "../notch";
import { PointToAskBridge } from "../point-to-ask-bridge";
import { QuickChatService, type QuickChatNotch } from "../quick-chat";
import { isLiveControlEnabled, LiveControlClient } from "../live-control-client";
import { QuickCua, type QuickCuaOptions } from "../quick-cua";
import { localApps } from "../quick-cua-local";
import {
  SkydiveHost,
  safeStorageTokenStore,
  unavailableSkydiveAuth,
  type SafeStorageLike,
} from "../skydive-host";
import { QuickCuaRouter, SkydiveClient } from "../skydive-client";
import {
  SkydiveOverlayWindow,
  type SkydiveOverlayOptions,
} from "../skydive-overlay-win";
import {
  openSystemNotificationSettings,
  systemNotificationsMayPost,
} from "../system-notification-settings";
import {
  authorizeSystemPermission,
  MACOS_LOCATION_SETTINGS_URL,
  MACOS_MICROPHONE_SETTINGS_URL,
  type SystemPermissionAuthorizer,
} from "../system-permission-authorization";
import { SecureSessionStore, type SecureSessionInput } from "../secure-store";
import type { DesktopGoogleAuthProvider } from "../google-desktop-auth";
import { DownloadsService, type FilesProvider } from "./files/downloads";
import type { FileApplicationsPlatform } from "./files/open-applications";
import { SynchronicityNodeService, type SynchronicityProvider } from "./synchronicity";
import type { Duplex } from "node:stream";
import { LocalStationAdmin } from "./local-station";
import {
  CHAT_UPLOAD_IMAGE_EXTENSIONS,
  LocalFilePickerService,
  LocalFileRouteRegistrationService,
  LocalFileSnapshotStore,
  type LocalFilePickerProvider,
} from "./local-files";
import {
  WorkspaceConnectorRuntimeService,
  type StationHost,
  type WorkspaceConnectorRuntimeLike,
  type WorkspaceConnectorScopeSnapshot,
} from "./connector-runtime";
import { canonicalizeSessionAudience } from "./session/credential";
import { MainNativeSessionAdmissionGuard } from "./session";
import { NativeSurfaceService } from "./surfaces";
import {
  browserSidebarPartition,
  NativeBrowserSidebarService,
  type BrowserSidebarOwnerWindowLike,
  type BrowserSidebarProvider,
  type BrowserSidebarViewLike,
} from "./browser-sidebar";
import { TeamBrowserPartitionStore } from "./browser-sidebar/partition-store";
import { LocalSandboxService } from "./compute-node";
import {
  AudioCaptureService,
  type AudioCaptureProvider,
  type SystemAudioAccess,
} from "./audio-capture";
import { HelperMicrophoneCapture } from "./audio-capture/microphone";
import {
  BrowserSitePermissions,
  type SitePermissionPlatform,
} from "./browser-sidebar/site-permissions";
import type { BrowserImportPlatform } from "./browser-sidebar/browser-import";
import type { HybridPasskeys } from "./browser-sidebar/hybrid";
import { HelperRecordingEncoder } from "./audio-capture/encoder";
import {
  createMicrophoneWatchLoader,
  startMicrophoneWatchWorker,
  type MicrophoneWatch,
} from "./meeting-presence/microphone-watch";
import { DriveRecordingStore } from "./audio-capture/drive-recordings";
import { RecordingTranscriptionService } from "./audio-capture/transcription";
import { createCurrentMainSessionApiBinding } from "./session/main-session-transport";
import { getCurrentNativeSessionAdmission } from "./session/native-session-admission";
import type { RecordingTranscript } from "@comma/core/contract";
import { profileName } from "./core/profile";
import { authorizationReturnCsp } from "../authorization-return";
import { loopbackAuthorizationPages } from "../subscription-authorization-page";
import { MeetingPresenceService } from "./meeting-presence";
import {
  CallDeliveryPresenter,
  createMacFileCardPresenter,
  createMacProactivityService,
  type FileCardPresenter,
  gatedProactivityProvider,
  proactivityFeatureEnabled,
  type MacProactivityOptions,
  type ProactivityService,
} from "../proactivity";
import {
  createE2eLocalRun,
  e2eLocalRunProvider,
  type E2eLocalRun,
} from "../proactivity/e2e-local-run";
import type { LocalRunDomain } from "../proactivity/local-run";
import {
  createFileDecideClient,
  createSlackResolver,
  createProactiveApi,
} from "../proactivity/proactive-api";
import { proactivityLabels, proposalLabels } from "../proactivity/labels";
import { ProactivityWorkspaceSync } from "../proactivity/workspace-sync";
import {
  gatedProactiveProposalsProvider,
  ProactiveProposalsService,
  unavailableProactiveProposalsProvider,
  type ProactiveProposalsProvider,
  type ProactiveProposalsPlatform,
} from "../proactivity/tr-orchestrator";
import { proxyCommaApiRequest } from "../protocol";
import {
  createNativeAudioCaptureLoader,
  type NativeAudioLogger,
} from "./audio-capture/native-audio";
import { MeetingRecorderMain } from "./meeting-recorder";
import { VoiceCallSocket } from "./voice-call";
import type { MeetingRecorderValue } from "@comma/core/contract";
import { createMeetingAppIconReader } from "./meeting-presence/app-icon";
import {
  ClientControlApiServer,
  createCommaClientControlRegistry,
  type ClientControlBrowser,
} from "./client-control";

const LOCAL_FILE_CLEANUP_INTERVAL_MS = 60 * 60 * 1_000;

export interface ElectronMainRuntimeDeps {
  pointToAsk?:
    | Pick<
        PointToAskDeps,
        | "pointer"
        | "openWindow"
        | "openMain"
        | "shortcut"
        | "prewarm"
        | "destroyWindow"
        | "ensurePermissions"
      >
    | undefined;
  /** Main's clock, for every module it constructs; the real one by default. */
  clock?: MainClock | undefined;
  computerUse?: Pick<
    ConnectorService,
    "getPermissions" | "openComputerUsePermissionFlow"
  >;
  /** Receives the menu-bar menu's shortcuts and recent Tasks as they change. */
  followQuickCuaShortcut?: (
    available: boolean,
    shortcut: GlobalShortcutBinding
  ) => {
    status: "registered" | "unset" | "unavailable";
    accelerator: string | undefined;
  };
  onStatusTrayChanged?: (content: StatusTrayContent) => void;
  /** The client core's meeting recorder as it changes (the recorder window follows it). */
  onMeetingRecorderStateChanged?: (state: MeetingRecorderValue) => void;
  resolveMeetingRecovery?: (name: string) => Promise<"resume" | "new">;
  prepareMeetingRecorderWindow?: () => Promise<void>;
  layoutMeetingRecorderWindow?: (input: MeetingRecorderWindowLayout) => void;
  dragMeetingRecorderWindow?: (input: MeetingRecorderWindowDrag) => void;
  setMeetingRecorderInteractive?: (interactive: boolean) => void;
  /**
   * Starts the CoreAudio worker that meeting detection watches the machine's
   * apps through. Defaults to the real SDK in a worker thread.
   */
  loadMeetingPresenceNative?: (() => Promise<MicrophoneWatch | undefined>) | undefined;
  appPreferencesFilePath: string;
  appPreferencesPlatform: AppPreferencesPlatform;
  /**
   * macOS: what lane F (cross-space proactivity) needs from Electron: the helper app the sensor runs as, the card
   * host, thumbnails and the clipboard. Absent: proactivity stays off and Settings shows it unavailable.
   */
  proactivity?:
    | (Pick<
        MacProactivityOptions,
        | "prepareHelperApp"
        | "cardHostPath"
        | "createThumbnail"
        | "copyFileFallback"
        | "onScreenLock"
        | "appearance"
        | "chooseApp"
        | "pickDocFolder"
        | "previewAnchor"
        | "sampleThumbnail"
        | "machine"
      > & {
        /** Lanes T and R (REQ-TR-06, REQ-R-02..04): absent, no anchor triggers and no proposals. */
        proposals?: ProactiveProposalsPlatform | undefined;
      })
    | undefined;
  /**
   * An e2e's draft preview (`COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW`, e2e-hooks.ts: never in a release): where lanes T
   * and R do not run, `proactivity.activePreview` answers it and nothing else of them does.
   */
  e2eProactivePreview?: ProactiveDraftPreviewState | undefined;
  /**
   * An e2e's local run (`COMMA_ELECTRON_E2E_LOCAL_RUN`, e2e-hooks.ts: never in a release): where lanes T and R do
   * not run, the real local run domain answers over a scripted scope and an in-memory station.
   */
  e2eLocalRun?: E2eLocalRun | undefined;
  /** Bundle id used to open this app's row in the macOS Notifications pane. */
  appBundleId?: string | undefined;
  decorateAppPreferencesProvider?:
    | ((provider: AppPreferencesRuntime) => AppPreferencesRuntime)
    | undefined;
  appVersion: string;
  authApiBaseUrl: string;
  devServerUrl: string | undefined;
  getOperatingSystem: () => CommaOperatingSystem;
  ipcMain: ConstructorParameters<typeof IpcGateway>[0]["ipcMain"];
  isDevelopment: boolean;
  fetch?: typeof fetch;
  googleAuth?: DesktopGoogleAuthProvider;
  /**
   * Where the client core keeps its databases. Absent (tests that do not run
   * the core), `core.open` fails and no core process starts.
   */
  coreDataDir?: string | undefined;
  /** Test-only injection of the client core host. */
  createCoreHost?:
    | ((options: { session: ElectronMainContext["session"] }) => CoreHostService)
    | undefined;
  /** The core's utility bundle; next to Main's by default. */
  coreModulePath?: string | undefined;
  /** An Electron e2e's: the core's clock moves only when the test says (`CoreHostService.advanceClock`). */
  coreTestClock?: boolean | undefined;
  /** An Electron e2e's: where its stations listen, by endpoint id. */
  coreStationPeers?: Record<string, string[]> | undefined;
  /** The mesh addon of the station the app carries: the core reaches stations on it. */
  coreMeshAddon?: string | undefined;
  /** The app's own updates, which the core schedules (absent: the app does not update itself). */
  appUpdates?: CoreAppUpdates | undefined;
  /**
   * Brings the whole app back to a new install's state (Main's windows and services), as the client core asks once it
   * cleared what it keeps. Absent: the core cannot reset the app.
   */
  resetApp?: (() => void) | undefined;
  /**
   * The cache of Tasks Main kept before the client core (`comma.sqlite`): the
   * core brings an account's rows over once, when its own database is new.
   */
  legacyTasksDatabasePath?: string | undefined;
  localFileIndexRoot: string;
  /**
   * This machine's station, where the Main-owned per-workspace connections
   * run. Absent (tests, unbuilt dev) the runtime fails closed and local-file
   * registration reports the connector as unavailable.
   */
  station?: StationHost | undefined;
  /**
   * The station's data directory, where its local admin interface listens (RFC43 §3.3): the Agent accounts of this
   * Mac are read and set there. Absent (tests, unbuilt dev) those calls fail with a retryable error.
   */
  stationData?: string | undefined;
  /** Opens the station's local admin address: a socket by default; an assembly test gives an in-memory stream. */
  connectLocalStation?: ((address: string) => Duplex) | undefined;
  /** The Computer Use helper the app carries, for the connections' Computer Use. */
  computerUseHelperApp?: string | undefined;
  airDropBinaryPath?: string | undefined;
  airDropSenderBinaryPath?: string | undefined;
  /** Starts both AirDrop helpers. Absent, the binaries above run as processes. */
  spawnAirDropHelper?: SpawnAirDropHelper | undefined;
  getAirDropSurfaceId?: () => string | undefined;
  /**
   * Opens or brings forward the main window, which shows a nearby invite's
   * connect card, and returns its registration id.
   */
  presentNearbyOffer?: () => string | undefined;
  /** Node's HTTP and mDNS for nearby connect on the local network. Absent: AirDrop only. */
  lanNearbyPlatform?: (LanNearbyPlatform & { close(): void }) | undefined;
  /**
   * Toast focus, Notch actions, QuickLook previews and Finder. Absent (tests)
   * every AirDrop offer is declined.
   */
  airDropPresentation?: AirDropPresentationPlatform | undefined;
  /** Filesystem root served by workspace connectors; the user's home in production. */
  connectorFileRoot?: string | undefined;
  /** Per-workspace connector state root; defaults next to localFileIndexRoot. */
  connectorsRootDir?: string | undefined;
  /** Stable release namespace given to the station's connections. */
  connectorRuntimeNamespace?: string | undefined;
  /** Electron-owned runtime root given to the station's connections. */
  connectorRuntimeRoot?: string | undefined;
  /** Chromium's proxy answer for a URL: the station's connections follow the system's proxy. */
  connectorSystemProxy?: ((url: string) => Promise<string>) | undefined;
  /**
   * E2E-only override: resolve registration targets from this legacy status
   * file instead of supervising real connector processes.
   */
  connectorStaticStatusFilePath?: string | undefined;
  connectorRuntime?: WorkspaceConnectorRuntimeLike | undefined;
  /** macOS's "System Audio Recording Only" grant for this process; absent elsewhere. */
  systemAudioAccess?: (() => Promise<SystemAudioAccess>) | undefined;
  /** Path to the MicCaptureHost helper; absent means system audio only. */
  microphoneHostPath?: string | undefined;
  /** Path to MacAppsHost, the Mac apps MCP server; absent or missing means no Mac apps. */
  macAppsHostPath?: string | undefined;
  /** Encodes a Blender picture as JPEG (Electron's nativeImage); absent, Blender is unavailable. */
  encodeBlenderJpeg?: JpegEncoder | undefined;
  /** The system's file picker for a Blender app or executable. */
  pickBlenderApp?: (() => Promise<string | undefined>) | undefined;
  /**
   * Quick Chat on macOS 26 and later and on Windows: the QuickChatHost helper,
   * the Notch that shows message delivery on macOS, and how its Home opens.
   * Absent (tests) no helper runs.
   */
  quickChat?:
    | {
        hostPath: string;
        /** Windows: Comma's AppUserModelID, which the helper notifies a failed send as. */
        appUserModelId?: string;
        notch: QuickChatNotch;
        /** Shows the main window at an app route (Home, a Task's chat). */
        openRoute(route: string): void;
      }
    | undefined;
  /** SkydiveHost (macOS and Windows): direct ChatGPT Quick Control Computer engine. */
  skydive?:
    | {
        hostPath(): string | undefined;
        safeStorage?: SafeStorageLike | undefined;
        pickAuthFile?: (() => Promise<string | undefined>) | undefined;
        createOverlay?:
          | ((options: SkydiveOverlayOptions) => SkydiveOverlayWindow)
          | undefined;
      }
    | undefined;
  /**
   * The bundled synchronicity node. Absent binary (tests, unbuilt dev): the
   * node reports itself unavailable and nothing is spawned. `enabled: false`
   * (an E2E that has no use for it) skips the start entirely.
   */
  synchronicity?:
    | {
        binaryPath?: string | undefined;
        dataDir: string;
        enabled?: boolean | undefined;
        localRoot: string;
        /** Earlier names of `localRoot`; a folder found under one is moved into place. */
        legacyLocalRoots?: string[] | undefined;
        /** The native folder dialog for a folder to publish; absent where there is no window to own it. */
        pickFolder?: (() => Promise<string | undefined>) | undefined;
      }
    | undefined;
  /** Stands in for the node behind the `synchronicity` bridge (the E2E's node in memory). */
  synchronicityProvider?: SynchronicityProvider | undefined;
  logger?: NativeIpcLogger;
  /** Where the native audio loader reports how its first CoreAudio call went. */
  nativeAudioLogger?: NativeAudioLogger | undefined;
  /** Main's language at startup; it then follows the stored app language. */
  locale?: CommaLocale;
  /** The stored app language changed; Main surfaces outside this module follow it. */
  onLocaleChanged?: (locale: CommaLocale) => void;
  /**
   * Absent (tests, unbuilt dev) no Router message notification is raised.
   */
  messageNotificationsPlatform?: MessageNotificationsPlatform | undefined;
  /** Enables reports that the person is at the computer and sees Home banners. */
  userActivity?:
    | { mainWindowOpen: () => boolean; systemIdleSeconds: () => number }
    | undefined;
  /**
   * Main also writes its own AirDrop scene to the same host, and applies the
   * reader's Notch preferences to it.
   */
  notch: NotchProvider &
    AirDropNotch & {
      setPresentation(presentation: NotchPresentation): void;
    };
  windowAppearance: WindowAppearanceProvider;
  observability?: NativeObservabilitySink;
  observabilityFileLocation?: string;
  onSessionStateChanged?:
    | ((state: SessionLifecycleSnapshot) => Promise<void> | void)
    | undefined;
  /** The full-screen onboarding window; without it nothing is presented. */
  onboardingWindow?: OnboardingWindowProvider | undefined;
  secureSessionFilePath: string;
  /**
   * Explicit unpackaged startup credential. The composition root persists it
   * before constructing SessionService, so startup has exactly one reconcile.
   */
  startupSession?: SecureSessionInput | undefined;
  computeNodeHome?: string | undefined;
  createPeerMessageChannel?:
    | (() => {
        port1: { close(): void };
        port2: { close(): void };
      })
    | undefined;
  createWindowCommands?:
    | ((deps: {
        surfaces: NativeSurfaceService;
        webContentsRegistry: WebContentsRegistry;
      }) => WindowsProvider)
    | undefined;
  browserAppBundleIdentifier?: string | undefined;
  browserSitePermissionPlatform?: SitePermissionPlatform | undefined;
  handleAppLink?: ((url: string) => boolean) | undefined;
  browserImportPlatform?: BrowserImportPlatform | undefined;
  resolveBrowserImportPlatform?:
    | ((partition: string) => BrowserImportPlatform | undefined)
    | undefined;
  /** Answers passkey requests of browser tabs with a phone. */
  browserHybridPasskeys?: HybridPasskeys | undefined;
  createBrowserSidebarView?:
    | ((ownerWindowId: string, partition: string) => BrowserSidebarViewLike)
    | undefined;
  ensureBrowserSidebarPartitionReady?: ((partition: string) => void) | undefined;
  clearBrowserSidebarPartitionStorage?:
    | ((partition: string) => Promise<void>)
    | undefined;
  createBrowserInspectionComposerView?: (() => BrowserSidebarViewLike) | undefined;
  browserInspectionComposerUrl?: string | undefined;
  createBrowserAgentControlOverlayView?: (() => BrowserSidebarViewLike) | undefined;
  browserAgentControlOverlayUrl?: string | undefined;
  readClipboardImage: () => Promise<Uint8Array | null>;
  readClipboardText: () => Promise<string>;
  /** Writes text to the clipboard, with `html` beside it as the same content for rich editors. */
  writeClipboardText: (text: string, html?: string) => Promise<void>;
  /** False when the PNG bytes did not decode, so nothing was put on the clipboard. */
  writeClipboardImage: (pngImage: Uint8Array) => Promise<boolean>;
  openExternalUrl: (url: string) => Promise<void>;
  authorizationReturn?: import("../authorization-return").AuthorizationReturn;
  resolveDownloadsDirectory: () => string;
  openDownloadedFilePath: (path: string) => Promise<string>;
  fileApplications?: FileApplicationsPlatform | undefined;
  /** Installed font family names from the OS; null where Main cannot list them. */
  fontFamilies?: { familyNames(): Promise<string[] | null> } | undefined;
  revealDownloadedFilePath: (path: string) => void;
}

export type AppPreferencesRuntime = AppPreferencesProvider &
  Pick<AppPreferencesService, "close">;

export type AudioCaptureRuntime = AudioCaptureProvider &
  Pick<AudioCaptureService, "close">;

export interface ElectronMainContext {
  airdrop: AirDropService;
  core: CoreProvider;
  coreHost: CoreHostService | undefined;
  airDropReception: AirDropReception;
  airdropSender: AirDropSender;
  nearby: NearbyService;
  appPreferences: AppPreferencesRuntime;
  audioCapture: AudioCaptureRuntime;
  meetingPresence: MeetingPresenceService;
  fileCardPresenter: FileCardPresenter | undefined;
  proactivity: ProactivityService | undefined;
  proactiveProposals: ProactiveProposalsService | undefined;
  /** An e2e's draft preview (`COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW`), answered where lanes T and R do not run. */
  e2eProactivePreview: ProactiveDraftPreviewState | undefined;
  /** An e2e's local run domain (`COMMA_ELECTRON_E2E_LOCAL_RUN`), answered where lanes T and R do not run. */
  e2eLocalRun: LocalRunDomain | undefined;
  meetingRecorder: MeetingRecorderMain;
  voiceCall: VoiceCallSocket | undefined;
  browserSidebar: BrowserSidebarProvider;
  chat: MainChat;
  clipboard: ClipboardProvider;
  connectorRuntime: WorkspaceConnectorRuntimeLike;
  files: FilesProvider;
  synchronicity: SynchronicityProvider;
  macApps: MacAppsService;
  blender: BlenderService | undefined;
  skydiveHost: SkydiveHost | undefined;
  gateway: IpcGateway;
  localFiles: LocalFileSnapshotStore;
  localFilePicker: LocalFilePickerProvider;
  nativeEventBus: NativeEventBus;
  nativeInfo: NativeInfoService;
  peers: PeersProvider;
  runtimeDeps: ElectronMainRuntimeDeps;
  secureSessionStore: SecureSessionStore;
  session: SessionService;
  sessionAdmissionGuard: MainNativeSessionAdmissionGuard;
  shell: ShellProvider;
  /**
   * Quick Chat listens, as when ⌘ is held: the menu-bar item's click. False
   * while it is not running (another platform, signed out, or its helper is down).
   */
  startQuickChat(): boolean;
  /** Quick CUA listens for work on this Mac: its menu-bar row and shortcut. False while it cannot run. */
  startQuickCua(): boolean;
  pointToAsk: PointToAskController | undefined;
  readAppIcon: (bundleId: string) => Promise<string | undefined>;
  /** The menu-bar menu opened: its usage is read again when a minute old. */
  statusTrayUsageOpened(): void;
  /** The menu-bar menu's Refresh: its usage is read again now. */
  refreshStatusTrayUsage(): void;
  surfaces: NativeSurfaceService;
  transport: TransportDiagnosticsService;
  computeNode: ComputeNodeProvider;
  webContentsRegistry: WebContentsRegistry;
  windowAppearance: WindowAppearanceProvider;
  windows: WindowsProvider;
  close(): Promise<void>;
  /**
   * After `close`: deletes what the services kept on this device (preferences, the credential store, local file
   * snapshots, connector, Drive node, recording, AirDrop and compute state, the Tasks and meeting files Main kept
   * before the client core), so services started again find a new install's. The core clears its own.
   */
  erase(): Promise<void>;
}

const generatedNativePermissions = generatedNativeCapabilityManifest.map(
  (capability) => capability.permission
);
const mainWindowNativePermissions = generatedNativePermissions.filter(
  (p) => p !== "point-to-ask.control"
);
// The onboarding window reads the session and client settings, opens the
// browser for plugin authorization, asks for the macOS grants, reads the
// output volume for its sound, and closes itself; Main records its
// completion. Only the main window presents it.
const onboardingWindowCapabilityIds = new Set([
  "appPreferences.state",
  "appPreferences.openNotificationSettings",
  "appPreferences.requestNotificationAuthorization",
  "computerUse.getPermissions",
  "computerUse.openPermissionFlow",
  "core.open",
  "onboarding.closeWindow",
  "onboarding.outputVolume",
  "onboarding.window",
  "session.state",
  "shell.openExternal",
]);
const onboardingWindowNativePermissions = [
  ...new Set(
    generatedNativeCapabilityManifest
      .filter(({ id }) => onboardingWindowCapabilityIds.has(id))
      .map(({ permission }) => permission)
  ),
];
const callDeliveryNoop = () => {};

export async function createElectronMainContext(
  deps: ElectronMainRuntimeDeps
): Promise<ElectronMainContext> {
  const clock = deps.clock ?? realMainClock;
  const webContentsRegistry = new WebContentsRegistry();
  const desktopLaunch = await observeDesktopLaunch({
    appVersion: deps.appVersion,
    filePath: join(dirname(deps.appPreferencesFilePath), "analytics-launch.json"),
    priorProfilePaths: [
      deps.appPreferencesFilePath,
      deps.secureSessionFilePath,
      deps.coreDataDir,
      deps.legacyTasksDatabasePath,
      deps.localFileIndexRoot,
      deps.synchronicity?.dataDir ??
        join(dirname(deps.localFileIndexRoot), "synchronicity"),
    ].filter((path): path is string => path !== undefined),
  });
  const nativeInfo = new NativeInfoService(
    () => ({
      appVersion: deps.appVersion,
      ...(desktopLaunch ? { desktopLaunch } : {}),
      os: deps.getOperatingSystem(),
      platform: "electron",
    }),
    () => deps.fontFamilies?.familyNames() ?? Promise.resolve(null)
  );
  const clipboard = new ElectronClipboardService({
    readImage: deps.readClipboardImage,
    readText: deps.readClipboardText,
    writeImage: deps.writeClipboardImage,
    writeText: deps.writeClipboardText,
  });
  const shell = new ElectronShellService(deps.openExternalUrl);
  const fileDownloads = new DownloadsService({
    applications: deps.fileApplications,
    openPath: deps.openDownloadedFilePath,
    resolveDownloadsDirectory: deps.resolveDownloadsDirectory,
    revealPath: deps.revealDownloadedFilePath,
  });
  const secureSessionStore = await SecureSessionStore.open(deps.secureSessionFilePath);
  if (deps.startupSession) {
    const vault = secureSessionStore.getVaultSnapshot();
    const active = vault.status === "readable" ? vault.active : undefined;
    const alreadyAdopted =
      active?.token === deps.startupSession.token &&
      active.audience === canonicalizeSessionAudience(deps.startupSession.audience);
    // Reconciliation replaces the launcher's placeholder identity with the
    // server's canonical Session identity. Electron Forge may restart Main
    // with the same launch bearer. Only a different bearer is a replacement;
    // otherwise the canonical record would be revoked as "superseded".
    if (!alreadyAdopted) {
      const supersededCredentials = active
        ? [
            {
              audience: active.audience,
              email: active.email,
              expiresAtEpochSeconds: active.expiresAtEpochSeconds,
              sessionId: active.sessionId,
              token: active.token,
              userId: active.userId,
            },
          ]
        : [];
      await secureSessionStore.setSession(deps.startupSession, {
        supersededCredentials,
      });
    }
  }
  const nativeEventBus = new NativeEventBus({
    clock,
    ...(deps.logger ? { logger: deps.logger } : {}),
    ...(deps.observability ? { observability: deps.observability } : {}),
    permissionPolicy: createNativePermissionPolicy(),
    registry: webContentsRegistry,
  });
  let meetingRecorder: MeetingRecorderMain | undefined;
  let airdrop: AirDropService | undefined;
  let airDropShown: boolean | undefined;
  let airDropSavedName: string | null | undefined;
  const applyNotchPreferences = (preferences: AppPreferences) => {
    deps.notch.setPresentation({
      sideWidth: preferences.notchSideWidth,
      visible: preferences.showInNotch,
    });
  };
  let statusTrayTasks: StatusTrayInProgressTasks | undefined;
  let statusTrayUsage: StatusTrayUsage | undefined;
  let statusTrayPreferences: AppPreferences | undefined;
  // Preference and session callbacks can run before the ProductInbox runtime
  // exists; the menu-bar projection starts once it does.
  function followStatusTrayTasks() {
    if (!statusTrayTasks || !statusTrayPreferences) return;
    try {
      const lease = statusTrayPreferences.showInMenuBar
        ? sessionProductLease(session.state())
        : undefined;
      statusTrayTasks.follow(lease);
      statusTrayUsage?.follow(lease);
    } catch (error) {
      // The menu keeps its last Tasks; sign-in and preference changes continue.
      deps.logger?.warn("Menu-bar Tasks could not follow the session.", {
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }
  function publishStatusTray() {
    if (!statusTrayTasks || !statusTrayPreferences) return;
    const quickCua =
      (quickChatAvailable && quickChat?.cuaAvailable === true) ||
      windowsSkydiveCuaAvailable();
    const registration = deps.followQuickCuaShortcut?.(
      quickCua,
      (statusTrayPreferences.clientSettings ?? defaultCommaClientSettings)
        .quickControlComputerShortcut
    );
    const nextShortcutStatus = quickCua ? registration?.status : undefined;
    if (
      registration &&
      nextShortcutStatus !== statusTrayPreferences.quickControlComputerShortcutStatus
    ) {
      void appPreferencesService
        .setQuickControlComputerShortcutStatus(nextShortcutStatus)
        .catch((error: unknown) => {
          deps.logger?.warn("Quick Control Computer shortcut status update failed.", {
            error: String(error),
          });
        });
    }
    deps.onStatusTrayChanged?.({
      ...statusTrayPreferenceContent(statusTrayPreferences),
      inProgressTasks: statusTrayTasks.tasks,
      quickChat: quickChatAvailable,
      quickCua,
      quickCuaAccelerator: registration?.accelerator,
      pointToAskEnabled: pointToAsk?.enabled,
      usage: statusTrayUsage?.snapshot,
    });
  }
  // The app language is an account setting the renderer stores in client
  // settings; long-lived Main services read it at each use.
  let coreHost: CoreHostService | undefined;
  let mainLocale: CommaLocale = deps.locale ?? baseLocale;
  let chatLocaleChanged: ((locale: CommaLocale) => void) | undefined;
  const currentMainLocale = () => mainLocale;
  let pointToAsk: PointToAskController | undefined;
  let pointToAskBridge: PointToAskBridge | undefined;
  let activeWorkspaceId: string | undefined;
  let quickChat: QuickChatService | undefined;
  let quickCua: QuickCua | undefined;
  let liveControlClient: LiveControlClient | undefined;
  let skydiveHost: SkydiveHost | undefined;
  let skydiveClient: SkydiveClient | undefined;
  let skydiveOverlay: SkydiveOverlayWindow | undefined;
  let windowsCuaEpoch = 0;
  const windowsSkydiveCuaAvailable = () =>
    process.platform === "win32" &&
    skydiveOverlay !== undefined &&
    skydiveHost?.available === true &&
    appPreferencesService.state().clientSettings?.quickControlComputerEnabled ===
      true &&
    appPreferencesService.state().clientSettings?.quickControlComputerEngine ===
      "skydive";
  let fileCardPresenter: FileCardPresenter | undefined;
  let callDelivery: CallDeliveryPresenter | undefined;
  let stopCallDelivery: (() => void) | undefined;
  let proactivity: ProactivityService | undefined;
  let proactiveProposals: ProactiveProposalsService | undefined;
  let proposalWorkspaceName = "";
  /** Lanes F, T and R in the client core's active workspace, and T and R's automatic messages switch. */
  const proactivityWorkspace = new ProactivityWorkspaceSync({
    sessionId: () => {
      const snapshot = session.state();
      return snapshot.phase === "signed_in" ? snapshot.session.sessionId : undefined;
    },
    watchAutomatic: (workspaceId, onValue) =>
      coreHost
        ?.client()
        .subscribe(
          { topic: "proactive", prefer: workspaceId },
          onValue,
          () => undefined
        ),
  });

  /** The menu-bar menu has a Quick Chat row while it runs. */
  let quickChatAvailable = false;
  const clientSettingsListeners = new Set<(settings: CommaClientSettings) => void>();
  const appPreferencesService = await AppPreferencesService.open({
    clock,
    filePath: deps.appPreferencesFilePath,
    onStateChanged: (preferences) => {
      if (preferences.clientSettings) {
        for (const listener of clientSettingsListeners) {
          listener(preferences.clientSettings);
        }
      }
      const preference = preferences.clientSettings?.localePreference;
      if (preference && preference !== "system" && preference !== mainLocale) {
        mainLocale = preference;
        coreHost?.setLoopbackPages(
          loopbackAuthorizationPages(deps.authorizationReturn?.url, preference)
        );
        deps.onLocaleChanged?.(preference);
        quickChat?.localeChanged();
        // The core words chat's notices in it.
        chatLocaleChanged?.(preference);
      }
      nativeEventBus.emit(appPreferencesChangedEvent, preferences);
      applyNotchPreferences(preferences);
      void proactivity
        ?.applySettings(
          (preferences.clientSettings ?? defaultCommaClientSettings).proactivity
        )
        .catch(() => undefined);
      quickChat?.setEnabled(preferences.quickChatEnabled);
      quickChat?.setShortcut(preferences.clientSettings?.quickChatShortcut ?? null);
      quickChat?.setCuaEnabled(
        preferences.clientSettings?.quickControlComputerEnabled === true
      );
      skydiveHost?.setReasoning(
        preferences.clientSettings?.quickControlComputerReasoning ?? "medium"
      );
      skydiveHost?.setDryRun(
        preferences.clientSettings?.quickControlComputerDryRun === true
      );
      skydiveHost?.setAllowSensitive(
        preferences.clientSettings?.quickControlComputerUnrestricted === true
      );
      if (
        process.platform === "darwin" &&
        skydiveClient?.active &&
        preferences.clientSettings?.quickControlComputerEngine !== "skydive"
      ) {
        skydiveClient.shutDown();
        quickChat?.closeCua();
      }
      if (!windowsSkydiveCuaAvailable() && skydiveOverlay?.visible) {
        skydiveOverlay.hide();
        skydiveClient?.shutDown();
      }
      statusTrayPreferences = preferences;
      followStatusTrayTasks();
      publishStatusTray();
      meetingRecorder?.preferencesChanged();
      // Hiding Comma from AirDrop stops the receiver, so nearby devices stop
      // seeing it, and a new name restarts it; a transfer already in flight
      // ends as failed.
      if (
        airdrop &&
        (preferences.showInAirDrop !== airDropShown ||
          preferences.airDropName !== airDropSavedName)
      ) {
        const rename = preferences.airDropName !== airDropSavedName;
        airDropShown = preferences.showInAirDrop;
        airDropSavedName = preferences.airDropName;
        void (
          airDropShown && session.state().phase === "signed_in"
            ? airdrop.start({ rename })
            : airdrop.stop()
        )
          .catch(() => deps.logger?.warn("AirDrop visibility change failed.", {}))
          .finally(() => syncLanNearby?.());
      }
    },
    platform: {
      ...deps.appPreferencesPlatform,
      ...(deps.appPreferencesPlatform.setPointToAskShortcut || deps.pointToAsk
        ? {
            setPointToAskShortcut:
              deps.appPreferencesPlatform.setPointToAskShortcut ??
              ((shortcut, options) => pointToAsk?.setShortcut(shortcut, options)),
            restorePointToAskShortcut:
              deps.appPreferencesPlatform.restorePointToAskShortcut ??
              ((shortcut, status) => pointToAsk?.restoreShortcut(shortcut, status)),
          }
        : {}),
    },
  });
  // Before any window can write a scene, so a Notch turned off never starts.
  applyNotchPreferences(appPreferencesService.state());
  // Whether the OS lets Comma notify is read once at open and again around the
  // renderer's own state reads (it already re-reads on window focus for the
  // login item), so a change made in System Settings shows up without new
  // bridge traffic. The re-read is asynchronous and publishes through the
  // state event; a rejection is either the shutdown drain or a platform
  // fault, and only the log needs to hear about it.
  const refreshSystemNotificationsStatus = () => {
    void appPreferencesService
      .refreshSystemNotificationsStatus()
      .catch((error: unknown) => {
        deps.logger?.warn(
          `System notifications readback failed: ${
            error instanceof Error ? error.message : String(error)
          }`,
          { source: "app-preferences" }
        );
      });
  };
  // The sleep guard's approval is read back the same way: one local status
  // read per renderer state read. Returning from Login Items is a window
  // focus, so an approval given there takes effect without a poll.
  const refreshKeepAwakeWhenLidClosedStatus = () => {
    void appPreferencesService
      .refreshKeepAwakeWhenLidClosedStatus()
      .catch((error: unknown) => {
        deps.logger?.warn(
          `Keep-awake readback failed: ${
            error instanceof Error ? error.message : String(error)
          }`,
          { source: "app-preferences" }
        );
      });
  };
  // Location and the microphone are read back the same way, so Settings ›
  // Permissions follows a grant made in System Settings on the next focus.
  const refreshSystemPermissions = () =>
    appPreferencesService.refreshSystemPermissions().catch((error: unknown) => {
      deps.logger?.warn(
        `System permissions readback failed: ${
          error instanceof Error ? error.message : String(error)
        }`,
        { source: "app-preferences" }
      );
    });
  // Asks (or opens System Settings), then publishes what macOS now says.
  const authorize = async (
    authorizer: SystemPermissionAuthorizer | undefined,
    settingsUrl: string
  ) => {
    try {
      return await authorizeSystemPermission({
        authorizer,
        openExternalUrl: deps.openExternalUrl,
        settingsUrl,
      });
    } finally {
      // Published before the answer, as notifications are: the row never
      // shows its old state after the prompt closes.
      await refreshSystemPermissions();
    }
  };
  const appPreferencesRuntime: AppPreferencesRuntime = {
    close: () => appPreferencesService.close(),
    initializeClientSettings: (settings) =>
      appPreferencesService.initializeClientSettings(settings),
    openNotificationSettings: () =>
      openSystemNotificationSettings({
        ...(deps.appBundleId ? { bundleId: deps.appBundleId } : {}),
        openExternalUrl: deps.openExternalUrl,
        os: deps.getOperatingSystem(),
      }),
    openLoginItemsSettings: async () =>
      deps.appPreferencesPlatform.openLoginItemsSettings?.() ?? { opened: false },
    relaunch: async () => {
      const relaunch = deps.appPreferencesPlatform.relaunch;
      if (!relaunch) return { relaunching: false };
      // After this answer reaches the renderer: the quit closes the windows.
      setImmediate(relaunch);
      return { relaunching: true };
    },
    requestNotificationAuthorization: () =>
      appPreferencesService.requestSystemNotificationsAuthorization(),
    requestLocationAuthorization: () =>
      authorize(
        deps.appPreferencesPlatform.locationAuthorization,
        MACOS_LOCATION_SETTINGS_URL
      ),
    requestMicrophoneAuthorization: () =>
      authorize(
        deps.appPreferencesPlatform.microphoneAuthorization,
        MACOS_MICROPHONE_SETTINGS_URL
      ),
    refreshLaunchAtLogin: () => appPreferencesService.refreshLaunchAtLogin(),
    state: () => {
      refreshSystemNotificationsStatus();
      refreshKeepAwakeWhenLidClosedStatus();
      void refreshSystemPermissions();
      return appPreferencesService.state();
    },
    update: (patch) => appPreferencesService.update(patch),
  };
  const appPreferences = deps.decorateAppPreferencesProvider
    ? deps.decorateAppPreferencesProvider(appPreferencesRuntime)
    : appPreferencesRuntime;
  // Main's part of chat: the conversations are the client core's (`coreHost`, made below).
  const chat = new MainChat(() => coreHost?.client());
  // A window's file pick the core asks for: the dialog on that window, its files registered under the core's intake.
  const pickForCore = createCoreChatPick({
    chat,
    picker: () => localFilePicker,
    guard: {
      runLease: (lease, handler) => sessionAdmissionGuard.runLease(lease, handler),
    },
    windowContents: (surfaceId) =>
      webContentsRegistry.getWindowRegistration(surfaceId)?.window.webContents.id,
  });
  const messageNotifications = deps.messageNotificationsPlatform
    ? new MessageNotificationsService({
        emitEvent: (payload) => nativeEventBus.emit(messageNotificationsEvent, payload),
        log: {
          warn: (message) =>
            deps.logger?.warn(message, { source: "message-notifications" }),
        },
        onDeliveryRefused: refreshSystemNotificationsStatus,
        platform: deps.messageNotificationsPlatform,
        // The E2E decoration only gates response timing, so the owning service
        // is the synchronous read a notification decision needs.
        preferences: () => {
          const state = appPreferencesService.state();
          return {
            notificationSound: state.notificationSound,
            notifyRouterMessages: state.notifyRouterMessages,
            requestSound: state.clientSettings?.requestSound ?? true,
            systemNotifications: state.systemNotifications,
          };
        },
        routerThreadsEnabled: () =>
          appPreferencesService.state().clientSettings?.routerThreadsEnabled === true,
        // A banner click may recreate a closed main window before the renderer
        // subscribes to IPC events, so Main selects the target workspace directly.
        selectWorkspace: async (workspaceId) => {
          await sessionAdmissionGuard.runOwned(async () => {
            await coreHost
              ?.client()
              .call("workspace.select", { workspace: workspaceId });
          });
        },
        // A banner reply is a Main-owned command: no renderer call admits it,
        // so it takes the current-session fence itself.
        sendReply: async (target, text, replyToMessageId) => {
          await sessionAdmissionGuard.runOwned(() =>
            chat.sendDetached(target, text, replyToMessageId)
          );
        },
      })
    : undefined;
  let browserSidebarService: NativeBrowserSidebarService | undefined;
  let connectorRuntimeRef: WorkspaceConnectorRuntimeLike | undefined;
  const workspaceKinds = new Map<string, string | undefined>();
  let confirmedWorkspacesSnapshot:
    | { userId: string; activeWorkspaceIds: Set<string> }
    | undefined;
  let clientControlCredentials: { endpoint: string; token: string } | undefined;
  let airdropSender: AirDropSender | undefined;
  let nearby: NearbyService | undefined;
  let lanNearby: LanNearby | undefined;
  /** The local network receiver follows the AirDrop one: on while signed in and shown nearby. */
  let syncLanNearby: (() => void) | undefined;
  const airDropReception = new AirDropReception({
    clock,
    locale: currentMainLocale,
    log: { warn: (message) => deps.logger?.warn(message, { source: "airdrop" }) },
    notch: deps.notch,
    platform: deps.airDropPresentation ?? unavailableAirDropPresentation,
    publish: (state) => nativeEventBus.emit(airDropStateChangedEvent, state),
  });
  let publishedSessionGeneration = 0;
  let publishedUserId: string | null = null;

  let localDrive: LocalDriveSource | undefined;
  let activeWorkspaceGrants = getWorkspaceCapabilities(undefined);
  let activeBrowserPartition = browserSidebarPartition();
  let stopActiveWorkspaceWatch: (() => void) | undefined;
  let stopWorkspacesPartitionWatch: (() => void) | undefined;
  let stopDriveLocalScopeWatch: (() => void) | undefined;
  let verifiedLocalDriveWorkspaces: Set<string> | null = null;
  let localDriveGrantEpoch = 0;
  const isWorkspaceLocalDriveAllowed = (workspaceId: string | undefined): boolean => {
    if (!activeWorkspaceGrants.has("localDrive")) return false;
    if (!coreHost) return true;
    if (session.state().phase !== "signed_in") return false;
    return (
      verifiedLocalDriveWorkspaces !== null &&
      workspaceId !== undefined &&
      verifiedLocalDriveWorkspaces.has(workspaceId)
    );
  };
  /** The account's workspaces as the core last said them: AirDrop names and checks the one it receives for. */
  let latestWorkspaces: WorkspacesValue | undefined;
  function syncPointToAsk(value?: WorkspacesValue) {
    const enabled =
      value?.status === "ready" &&
      value.pointToAskEnabled === true &&
      session.state().phase === "signed_in";
    if (!pointToAsk || enabled === pointToAsk.enabled) return;
    pointToAsk.setEnabled(enabled);
    void pointToAskBridge?.sync(enabled);
    publishStatusTray();
  }
  const teamBrowserPartitionsPath = join(
    dirname(deps.secureSessionFilePath),
    "team-browser-partitions.json"
  );
  const teamBrowserPartitions = new TeamBrowserPartitionStore(
    teamBrowserPartitionsPath
  );
  let localFileStore: LocalFileSnapshotStore | undefined;

  // The client core runs the session lifecycle; Main keeps the credential, its gate, and the Google window.
  const session = new SessionService({
    clock,
    ...(deps.fetch ? { fetch: deps.fetch } : {}),
    ...(deps.googleAuth ? { googleAuth: deps.googleAuth } : {}),
    onSnapshotChanged: (state) => {
      proactivityWorkspace.sync(
        state.phase === "signed_in" ? state.session.sessionId : undefined
      );
      quickChat?.sessionChanged(state);
      if (state.phase !== "signed_in") {
        const prevVerified = verifiedLocalDriveWorkspaces;
        latestWorkspaces = undefined;
        syncPointToAsk();
        publishedUserId = null;
        activeWorkspaceId = undefined;
        verifiedLocalDriveWorkspaces = new Set();
        localDriveGrantEpoch += 1;
        (localDrive as SynchronicityProvider | undefined)?.abortStreams?.();
        if (connectorRuntimeRef && prevVerified) {
          for (const id of prevVerified) connectorRuntimeRef.recycle(id);
        }
      } else {
        const nextUserId = state.principal.userId;
        if (publishedUserId !== null && nextUserId === publishedUserId) {
          // Same-account token/session rotation: keep activeWorkspaceId, verifiedLocalDriveWorkspaces, and grant epoch intact.
        } else {
          const prevVerified = verifiedLocalDriveWorkspaces;
          if (publishedUserId !== null) {
            latestWorkspaces = undefined;
            syncPointToAsk();
            activeWorkspaceId = undefined;
          }
          publishedUserId = nextUserId;
          verifiedLocalDriveWorkspaces = new Set();
          localDriveGrantEpoch += 1;
          (localDrive as SynchronicityProvider | undefined)?.abortStreams?.();
          if (connectorRuntimeRef && prevVerified) {
            for (const id of prevVerified) connectorRuntimeRef.recycle(id);
          }
        }
      }
      if (state.generation !== publishedSessionGeneration) {
        publishedSessionGeneration = state.generation;
        airDropReception.reset();
        nearby?.reset();
        void airdropSender?.reset();
        void airdrop
          ?.stop()
          .then(() => {
            if (
              session.state().phase === "signed_in" &&
              appPreferencesService.state().showInAirDrop
            )
              return airdrop?.start();
            return undefined;
          })
          .catch(() => deps.logger?.warn("AirDrop session transition failed.", {}))
          // A new account is a new name and a new AirDrop receiver.
          .finally(() => syncLanNearby?.());
      }
      if (state.phase !== "signed_in") {
        airDropReception.reset();
        nearby?.reset();
        void airdropSender?.reset();
        void browserSidebarService?.reset().catch(() => undefined);
      }
      if (state.phase === "signed_in") {
        // Sign-in is the moment server-side containment becomes possible:
        // a construction-time sweep that ran signed-out could not revoke
        // orphaned credentials, so the transition itself retries it.
        connectorRuntimeRef?.resumeContainment?.();
        if (appPreferencesService.state().showInAirDrop)
          void airdrop
            ?.start()
            .catch(() => deps.logger?.warn("AirDrop could not start.", {}))
            .finally(() => syncLanNearby?.());
        else syncLanNearby?.();
      } else {
        void airdrop?.stop().catch(() => undefined);
        syncLanNearby?.();
      }
      followStatusTrayTasks();
      callDelivery?.onAccountChanged(
        state.phase === "signed_in"
          ? `${state.session.audience}:${state.principal.userId}`
          : null
      );
      nativeEventBus.emit(sessionStateChangedEvent, state);
      return deps.onSessionStateChanged?.(state);
    },
    store: secureSessionStore,
    trustedAudience: deps.authApiBaseUrl,
  });
  const legacyMeetingTasksPath = join(
    dirname(deps.secureSessionFilePath),
    "meeting-tasks.json"
  );
  // Settings › Debug, read once: the core and the station go by the same answer until the app next starts.
  const computerMeshSetting =
    appPreferencesService.state().computerMeshAtLaunch ??
    defaultCommaClientSettings.computerMesh;
  const computerMesh = computerMeshSetting === "off" ? undefined : computerMeshSetting;
  coreHost =
    deps.createCoreHost?.({ session }) ??
    (deps.coreDataDir
      ? new CoreHostService({
          clock,
          dataDir: deps.coreDataDir,
          logger: deps.logger,
          modulePath: deps.coreModulePath,
          legacyTasksPath: deps.legacyTasksDatabasePath,
          legacyMeetingTasksPath,
          session,
          appVersion: deps.appVersion,
          testClock: deps.coreTestClock,
          stationPeers: deps.coreStationPeers,
          meshAddon: deps.coreMeshAddon,
          computerMesh,
          desktop: {
            start: {
              app: {
                urlScheme: getCommaReleaseConfig().urlScheme,
                productName: getCommaReleaseConfig().productName,
              },
              pages: loopbackAuthorizationPages(
                deps.authorizationReturn?.url,
                currentMainLocale()
              ),
              csp: authorizationReturnCsp,
            },
            // Present means a Router reply in Home reaches the person as a banner
            // or in the open window; otherwise reminders also go to their
            // Telegram/WeChat chats.
            presence: () => {
              const userActivity = deps.userActivity;
              const preferences = appPreferencesService.state();
              return {
                idleSeconds: userActivity?.systemIdleSeconds() ?? 0,
                homeRepliesShown:
                  !!userActivity &&
                  !!deps.messageNotificationsPlatform &&
                  userActivity.mainWindowOpen() &&
                  preferences.systemNotifications &&
                  preferences.notifyRouterMessages &&
                  systemNotificationsMayPost(preferences.systemNotificationsStatus),
              };
            },
            openExternal: deps.openExternalUrl,
            returnToApp: () => deps.authorizationReturn?.open(),
            pickAttachments: (request, signal) => pickForCore(request, signal),
            saveDownload: (input) => fileDownloads.saveDownload(input),
            allocateDownloadDirectory: (folderName) =>
              fileDownloads.allocateDownloadDirectory(folderName),
            saveDownloadStream: (input) => fileDownloads.saveDownloadStream(input),
            updates: deps.appUpdates,
            reset: deps.resetApp,
          },
          // Asked by the client core, outside any native call: never cut short by one.
          renderImagePreview: (input) =>
            localFilePicker.renderImagePreview(input, new AbortController().signal),
          // Allow read-only `state` probes on any workspace and data-free daemon `restart` on signed-in standard
          // workspaces (so cold-start error states can recover without data exposure), while gating `list` and all
          // other operations to verified workspaces both before and after await using monotonic `localDriveGrantEpoch`.
          localDrive: (op, name) => {
            if (op === "state") return localDrive;
            if (
              op === "run" &&
              name === "restart" &&
              session.state().phase === "signed_in" &&
              activeWorkspaceGrants.has("localDrive")
            ) {
              return localDrive;
            }
            const reqWsId = activeWorkspaceId;
            const reqEpoch = localDriveGrantEpoch;
            if (!localDrive || !isWorkspaceLocalDriveAllowed(reqWsId)) {
              return undefined;
            }
            const targetDrive = localDrive;
            return new Proxy(targetDrive, {
              get(target, prop, receiver) {
                const value = Reflect.get(target, prop, receiver);
                if (typeof value !== "function") return value;
                return (...args: unknown[]) => {
                  if (
                    localDriveGrantEpoch !== reqEpoch ||
                    activeWorkspaceId !== reqWsId ||
                    !isWorkspaceLocalDriveAllowed(reqWsId)
                  ) {
                    return Promise.reject(
                      new Error("Local Drive is unavailable in this workspace.")
                    );
                  }
                  const out = value.apply(target, args);
                  if (out && typeof (out as PromiseLike<unknown>).then === "function") {
                    return (out as Promise<unknown>).then((resolved) => {
                      if (
                        localDriveGrantEpoch !== reqEpoch ||
                        activeWorkspaceId !== reqWsId ||
                        !isWorkspaceLocalDriveAllowed(reqWsId)
                      ) {
                        throw new Error(
                          "Local Drive is unavailable in this workspace."
                        );
                      }
                      return resolved;
                    });
                  }
                  return out;
                };
              },
            });
          },
          // Set once the snapshot store below is open; a pick needs it first anyway.
          localFileUpload: (localFileRef) => {
            if (!localFileStore)
              return Promise.reject(new Error("Local files are unavailable."));
            return localFileStore.openUploadSource(localFileRef);
          },
          localFileRead: (localFileRef, offset, length) => {
            if (!localFileStore)
              return Promise.reject(new Error("Local files are unavailable."));
            return localFileStore.readPart(localFileRef, offset, length);
          },
        })
      : undefined);
  coreHost?.start();
  if (coreHost) {
    stopActiveWorkspaceWatch = coreHost.client().subscribe(
      { topic: "workspace" },
      (value) => {
        const parsed = value as {
          status?: unknown;
          workspace?: { id?: unknown; kind?: unknown; name?: unknown } | null;
        } | null;
        const workspace = parsed?.status === "ready" ? parsed.workspace : null;
        proposalWorkspaceName =
          typeof workspace?.name === "string" ? workspace.name.slice(0, 256) : "";
        // The local run's sheet names the workspace it acts in.
        proactiveProposals?.localRunScopeChanged();
        const kind = typeof workspace?.kind === "string" ? workspace.kind : undefined;
        const grants = getWorkspaceCapabilities(workspace ? { kind } : undefined);
        const nextWorkspaceId =
          parsed?.status === "ready" && typeof parsed.workspace?.id === "string"
            ? parsed.workspace.id
            : undefined;
        if (nextWorkspaceId !== activeWorkspaceId) {
          pointToAsk?.cancel();
          localDriveGrantEpoch += 1;
        }
        activeWorkspaceId = nextWorkspaceId;
        // Quick Control Computer listens only in the workspace it began in.
        quickChat?.workspaceChanged();
        if (nextWorkspaceId) {
          workspaceKinds.set(nextWorkspaceId, kind);
        }
        // Proactivity is made later (after the session settles): it takes the latest workspace then.
        proactivityWorkspace.workspaceChanged({ id: nextWorkspaceId, kind });
        const nextPartition = browserSidebarPartition({
          id: nextWorkspaceId,
          kind,
        });
        if (grants.has("isolatedBrowser") && nextWorkspaceId) {
          const snapshot = session.state();
          if (snapshot.phase === "signed_in") {
            void teamBrowserPartitions.record(
              snapshot.principal.userId,
              nextWorkspaceId
            );
          }
        }
        if (nextPartition !== activeBrowserPartition) {
          activeBrowserPartition = nextPartition;
          void browserSidebarService
            ?.closeOtherPartitions(nextPartition)
            .catch(() => undefined);
        }
        if (grants !== activeWorkspaceGrants) {
          activeWorkspaceGrants = grants;
          if (!grants.has("localDrive")) {
            (localDrive as SynchronicityProvider | undefined)?.abortStreams?.();
          }
          coreHost.driveChanged();
        } else if (
          verifiedLocalDriveWorkspaces !== null &&
          (!nextWorkspaceId || !verifiedLocalDriveWorkspaces.has(nextWorkspaceId))
        ) {
          (localDrive as SynchronicityProvider | undefined)?.abortStreams?.();
        }
      },
      () => undefined
    );
    stopDriveLocalScopeWatch = coreHost.client().subscribe(
      { topic: "driveLocalScope" },
      (value) => {
        const parsed = value as { workspaceIds?: unknown } | null;
        if (!Array.isArray(parsed?.workspaceIds)) return;
        const next = new Set(
          parsed.workspaceIds.filter(
            (id): id is string => typeof id === "string" && id.length > 0
          )
        );
        const prev = verifiedLocalDriveWorkspaces;
        verifiedLocalDriveWorkspaces = next;
        if (prev && [...prev].some((id) => !next.has(id))) {
          localDriveGrantEpoch += 1;
        }
        if (activeWorkspaceId && !next.has(activeWorkspaceId)) {
          (localDrive as SynchronicityProvider | undefined)?.abortStreams?.();
        }
        if (connectorRuntimeRef) {
          const affected = new Set<string>();
          if (prev) {
            for (const id of prev) if (!next.has(id)) affected.add(id);
            for (const id of next) if (!prev.has(id)) affected.add(id);
          } else {
            for (const id of workspaceKinds.keys()) {
              if (!next.has(id)) affected.add(id);
            }
          }
          for (const id of affected) {
            connectorRuntimeRef.recycle(id);
          }
        }
      },
      () => undefined
    );
    stopWorkspacesPartitionWatch = coreHost.client().subscribe(
      { topic: "workspaces" },
      (value) => {
        latestWorkspaces = (value as WorkspacesValue | null) ?? undefined;
        syncPointToAsk(latestWorkspaces);
        // The server's flag: lanes F, T and R take it with their workspace (also when they are made later).
        proactivityWorkspace.featureChanged(
          proactivityFeatureEnabled(latestWorkspaces)
        );
        const parsed = value as {
          status?: unknown;
          workspaces?: readonly { id?: unknown; kind?: unknown }[];
        } | null;
        if (parsed?.status !== "ready" || !Array.isArray(parsed.workspaces)) {
          return;
        }
        const snapshot = session.state();
        if (snapshot.phase !== "signed_in") {
          workspaceKinds.clear();
          confirmedWorkspacesSnapshot = undefined;
          return;
        }
        workspaceKinds.clear();
        for (const workspace of parsed.workspaces) {
          if (typeof workspace?.id === "string" && workspace.id.length > 0) {
            workspaceKinds.set(
              workspace.id,
              typeof workspace.kind === "string" ? workspace.kind : undefined
            );
          }
        }
        const activeTeamIds = parsed.workspaces
          .filter(
            (workspace): workspace is { id: string; kind?: unknown } =>
              typeof workspace?.kind === "string" &&
              getWorkspaceCapabilities({ kind: workspace.kind }).has(
                "isolatedBrowser"
              ) &&
              typeof workspace.id === "string" &&
              workspace.id.length > 0
          )
          .map((workspace) => workspace.id);
        const activeWorkspaceIds = new Set(
          parsed.workspaces
            .map((workspace) => workspace?.id)
            .filter((id): id is string => typeof id === "string" && id.length > 0)
        );
        confirmedWorkspacesSnapshot = {
          userId: snapshot.principal.userId,
          activeWorkspaceIds,
        };
        void connectorRuntimeRef
          ?.pruneWorkspaces?.(activeWorkspaceIds)
          .catch(() => undefined);
        void teamBrowserPartitions
          .reconcile(snapshot.principal.userId, activeTeamIds)
          .then((removedIds) =>
            Promise.all(
              removedIds.map((removedId) =>
                browserSidebarService
                  ?.purgeWorkspacePartition(removedId)
                  .catch(() => undefined)
              )
            )
          )
          .catch(() => undefined);
      },
      () => {
        latestWorkspaces = undefined;
        syncPointToAsk();
      }
    );
  }
  // The first windows depend on the session (the onboarding hold): wait for the core's startup probe, bounded so a
  // core that cannot start leaves Main usable (its gate stays shut). The onboarding is kept per user, so a startup
  // seed's placeholder user is not yet an answer.
  if (coreHost) await session.settled(15_000, deps.startupSession?.userId);
  const localFiles = await LocalFileSnapshotStore.open({
    clock,
    rootDir: deps.localFileIndexRoot,
  });
  localFileStore = localFiles;
  await localFiles.cleanupExpiredSnapshots();
  const localFileStartupCleanup = localFiles.startStartupArtifactCleanup();
  const synchronicityDataDir =
    deps.synchronicity?.dataDir ??
    join(dirname(deps.localFileIndexRoot), "synchronicity");
  const connectorsRootDir =
    deps.connectorsRootDir ?? join(dirname(deps.localFileIndexRoot), "connectors");
  const connectorScopeChanged = (snapshot: WorkspaceConnectorScopeSnapshot) => {
    nativeEventBus.emit(connectorRuntimeStateChangedEvent, snapshot);
    chat.setClientDevices(clientDevices(snapshot));
    // This computer's device in a workspace is the local run's scope: another device is another scope.
    proactiveProposals?.localRunScopeChanged();
    callDelivery?.onLocalDeviceChanged();
  };
  const connectorRuntime =
    deps.connectorRuntime ??
    new WorkspaceConnectorRuntimeService({
      clock,
      station: deps.station,
      computerMesh: computerMesh !== undefined,
      computerUseHelperApp: deps.computerUseHelperApp,
      clientControl: () => clientControlCredentials,
      connectorFileRoot: deps.connectorFileRoot ?? dirname(deps.localFileIndexRoot),
      connectorsRootDir,
      runtimeNamespace: deps.connectorRuntimeNamespace,
      runtimeRoot: deps.connectorRuntimeRoot,
      systemProxy: deps.connectorSystemProxy,
      synchBinaryPath: deps.synchronicity?.binaryPath,
      synchDataDir: synchronicityDataDir,
      // Fail-closed: when `coreHost` is present, never fall back to `workspaceKinds`
      // (which cannot distinguish multiple personal workspaces or cross-account domains).
      localDrive: (workspaceId) => {
        if (coreHost) {
          return (
            session.state().phase === "signed_in" &&
            verifiedLocalDriveWorkspaces !== null &&
            verifiedLocalDriveWorkspaces.has(workspaceId)
          );
        }
        if (!workspaceKinds.has(workspaceId)) {
          return false;
        }
        return getWorkspaceCapabilities({
          kind: workspaceKinds.get(workspaceId),
        }).has("localDrive");
      },
      core: () => coreHost?.client(),
      localFileIndexRoot: deps.localFileIndexRoot,
      onScopeStateChanged: (snapshot) => connectorScopeChanged(snapshot),
      ...(deps.logger
        ? {
            log: {
              info: () => {},
              warn: (message: string) => deps.logger?.warn(message, {}),
            },
          }
        : {}),
      session,
      staticStatusFilePath: deps.connectorStaticStatusFilePath,
    });
  connectorRuntimeRef = connectorRuntime;
  // A runtime given from outside says itself when its scopes change.
  deps.connectorRuntime?.onScopeStateChanged?.(connectorScopeChanged);
  const currentSessionSnapshot = session.state();
  if (
    confirmedWorkspacesSnapshot &&
    currentSessionSnapshot.phase === "signed_in" &&
    currentSessionSnapshot.principal.userId === confirmedWorkspacesSnapshot.userId
  ) {
    void connectorRuntime
      .pruneWorkspaces?.(confirmedWorkspacesSnapshot.activeWorkspaceIds)
      .catch(() => undefined);
  }
  // One node per install, in userData rather than the platform data directory
  // a `synch` the user runs themselves would hold. It comes up in the
  // background: Main does not wait on a daemon to open a window.
  const synchronicity = new SynchronicityNodeService({
    clock,
    binaryPath: deps.synchronicity?.binaryPath,
    dataDir: synchronicityDataDir,
    defaultSpace: {
      id: "comma-drive",
      legacyRoots: deps.synchronicity?.legacyLocalRoots,
      root:
        deps.synchronicity?.localRoot ??
        defaultLocalRoots(dirname(deps.localFileIndexRoot)).localRoot,
    },
    openLocalRoot: deps.openDownloadedFilePath,
    pickFolder: deps.synchronicity?.pickFolder,
    saveDownload: (input) => fileDownloads.saveDownloadStream(input),
    ...(deps.logger
      ? {
          log: {
            info: () => {},
            warn: (message: string) => deps.logger?.warn(message, {}),
          },
        }
      : {}),
  });
  const driveNode = deps.synchronicityProvider ?? synchronicity;
  localDrive = driveNode;
  const stopDriveChanges = driveNode.subscribeChanges?.(() => coreHost?.driveChanged());
  const guardedSynchronicity = new Proxy(driveNode, {
    get(target, prop, receiver) {
      const value = Reflect.get(target, prop, receiver);
      if (typeof value !== "function") return value;
      // Allow lifecycle/subscription hooks, gate all renderer-facing Drive operations to verified standard workspaces.
      if (
        prop === "start" ||
        prop === "stop" ||
        prop === "subscribeChanges" ||
        prop === "abortStreams"
      ) {
        return value.bind(target);
      }
      return (...args: unknown[]) => {
        const callWsId = activeWorkspaceId;
        const callEpoch = localDriveGrantEpoch;
        if (!isWorkspaceLocalDriveAllowed(callWsId)) {
          return Promise.reject(
            new Error("Local Drive is unavailable in this workspace.")
          );
        }
        const out = value.apply(target, args);
        if (out && typeof (out as PromiseLike<unknown>).then === "function") {
          return (out as Promise<unknown>).then((resolved) => {
            if (
              coreHost &&
              (localDriveGrantEpoch !== callEpoch ||
                activeWorkspaceId !== callWsId ||
                !isWorkspaceLocalDriveAllowed(callWsId))
            ) {
              if (prop === "openStream") {
                (target as SynchronicityProvider).abortStreams?.();
              }
              throw new Error("Local Drive is unavailable in this workspace.");
            }
            return resolved;
          });
        }
        return out;
      };
    },
  });
  if (deps.synchronicity?.enabled !== false) {
    void synchronicity.start();
  }
  coreHost?.driveChanged();
  const localFileRegistrar = new LocalFileRouteRegistrationService({
    call: (name, params) =>
      coreHost
        ? coreHost.client().call(name, params)
        : Promise.reject(new Error("The Comma core is not running.")),
    onConnectorReconfigurationRequired: (workspaceId) =>
      connectorRuntime.recycle(workspaceId),
    prewarmTarget: (workspaceId) => connectorRuntime.prewarm(workspaceId),
    resolveTarget: (workspaceId, options) =>
      connectorRuntime.registrationTarget(workspaceId, options),
    store: localFiles,
  });
  const localFilePicker = new LocalFilePickerService({
    registrar: localFileRegistrar,
    store: localFiles,
    uploadImageExtensions: [
      ...CHAT_UPLOAD_IMAGE_EXTENSIONS,
      // The core transcodes HEIC on macOS (its utility process runs `sips`).
      ...(process.platform === "darwin" ? ATTACHMENT_TRANSCODED_IMAGE_EXTENSIONS : []),
    ],
  });
  const stopFollowingChat = chat.follow({
    ...(messageNotifications || deps.proactivity
      ? {
          onAppended: (appended) => {
            if (messageNotifications) void messageNotifications.show(appended);
            callDelivery?.onAppended(appended);
          },
        }
      : {}),
    onCommitted: (committed) =>
      void Promise.all(
        committed.files.map((file) =>
          localFiles.markBound(file.localFileRef, committed.committedAtMs ?? undefined)
        )
      ),
  });
  const trackTaskRequestNotices =
    createTaskRequestNotificationTracker(currentMainLocale);
  const stopFollowingTaskRequests =
    messageNotifications && coreHost
      ? coreHost.client().subscribe(
          { topic: "taskRequests", prefer: "" },
          (value) => {
            const notices = trackTaskRequestNotices(value as TaskRequestsValue | null);
            if (notices.length > 0) {
              void messageNotifications.showTaskRequests(notices);
            }
          },
          () => undefined
        )
      : () => undefined;
  chat.setClientDevices(clientDevices(connectorRuntime.scopeSnapshot()));
  chat.setLocale(currentMainLocale());
  chatLocaleChanged = (locale) => chat.setLocale(locale);
  statusTrayPreferences = appPreferencesService.state();
  statusTrayTasks = new StatusTrayInProgressTasks({
    onChanged: publishStatusTray,
    subscribe: (listener) =>
      coreHost
        ? coreHost.client().subscribe(
            { topic: "tasks", workspace: "" },
            // Null while the core has not read a list yet: nothing to show.
            (value) => {
              if (value) listener(value as ProductInboxListResult);
            },
            () => undefined
          )
        : () => undefined,
  });
  const stopOnboardingDiscovery = coreHost
    ? startOnboardingDiscovery({
        client: {
          subscribe: (topic, listener) =>
            coreHost
              .client()
              .subscribe(
                topic as Parameters<
                  ReturnType<CoreHostService["client"]>["subscribe"]
                >[0],
                listener,
                () => undefined
              ),
          call: (name, params) =>
            coreHost
              .client()
              .call(
                name as Parameters<ReturnType<CoreHostService["client"]>["call"]>[0],
                params as never
              ),
        },
        clock,
        now: () => clock.now(),
        onError: (error) => {
          deps.logger?.info?.("Onboarding computer discovery skipped.", {
            error: error instanceof Error ? error.message : String(error),
          });
        },
      })
    : () => undefined;
  if (coreHost) {
    const host = coreHost;
    statusTrayUsage = new StatusTrayUsage({
      client: {
        subscribe: (topic, onValue, onError) =>
          host.client().subscribe(topic as never, onValue, onError),
        call: (name, params) => host.client().call(name as never, params as never),
      },
      onChanged: publishStatusTray,
    });
  }
  followStatusTrayTasks();
  publishStatusTray();
  const transport = new TransportDiagnosticsService({
    messagePortRegistered: Boolean(deps.createPeerMessageChannel),
    observabilityLocation: deps.observabilityFileLocation,
  });
  const readAppIcon = createMeetingAppIconReader(deps.microphoneHostPath);
  const sessionAdmissionGuard = new MainNativeSessionAdmissionGuard(session.authority);
  function startPointToAskService() {
    if (!deps.pointToAsk || !coreHost) return;
    const core = coreHost.client();
    pointToAsk = new PointToAskController({
      ...deps.pointToAsk,
      clock,
      logger: deps.logger,
      initialShortcut: (
        appPreferencesService.state().clientSettings ?? defaultCommaClientSettings
      ).pointToAskShortcut,
      onShortcutStatusChanged: (status) => {
        void appPreferencesService
          .setPointToAskShortcutStatus(status)
          .catch(() => undefined);
      },
      readAppIcon,
      onOpen: () => quickChat?.closeCua(),
      currentScope: () =>
        session.state().phase === "signed_in" ? activeWorkspaceId : undefined,
      publish: (view) => nativeEventBus.emit(pointToAskChangedEvent, view),
      subscribeHome: async (workspace, update, failed) => {
        const home = (await sessionAdmissionGuard.runOwned(() =>
          core.call("chat.resolveWorkspaceChat", { workspaceId: workspace })
        )) as ChatWorkspaceResolution;
        if (home.status !== "ready" || home.workspaceId !== workspace) {
          failed();
          return () => {};
        }
        return core.subscribe(
          {
            topic: "chatView",
            surface: "point-to-ask",
            workspace,
            group: home.groupId,
            conversation: home.conversationId,
          },
          (value) => {
            const state = (value as ChatViewValue | null)?.state;
            if (state) update(state);
          },
          failed
        );
      },
      routerThreadsEnabled: () =>
        appPreferencesService.state().clientSettings?.routerThreadsEnabled === true,
      subscribeThread: async (workspace, rootMessageId, update, failed) => {
        const home = (await sessionAdmissionGuard.runOwned(() =>
          core.call("chat.resolveWorkspaceChat", { workspaceId: workspace })
        )) as ChatWorkspaceResolution;
        if (home.status !== "ready" || home.workspaceId !== workspace) {
          failed();
          return () => {};
        }
        return core.subscribe(
          {
            topic: "routerThreadMessages",
            workspace,
            group: home.groupId,
            conversation: home.conversationId,
            rootMessageId,
          },
          (value) => {
            const thread = value as RouterThreadMessagesValue | null;
            if (thread) update(thread);
          },
          failed
        );
      },
      sendMessage: async (req) =>
        (await sessionAdmissionGuard.runOwned(() =>
          core.call("quickChat.sendMessage", req)
        )) as QuickChatMessage,
      dictationTicket: async () =>
        (await sessionAdmissionGuard.runOwned(() =>
          core.call("quickChat.dictationTicket", {})
        )) as QuickChatDictationTicket,
      transcribeDictation: async (audio) =>
        (
          (await sessionAdmissionGuard.runOwned(() =>
            core.call("recordings.transcribe", { audio, purpose: "dictation" })
          )) as RecordingTranscript
        ).transcript,
      prepareScreenshotRef: async (workspace, png, check) =>
        sessionAdmissionGuard.runOwned(async () => {
          const binding = createCurrentMainSessionApiBinding({ session });
          const dir = await mkdtemp(join(tmpdir(), "comma-selection-"));
          try {
            const path = join(dir, "Selection.png");
            await writeFile(path, png, { encoding: "base64", mode: 0o600 });
            check();
            const file = await localFiles.snapshot(
              path,
              getCurrentNativeSessionAdmission().principalUserId
            );
            await localFileRegistrar.register(workspace, file, () => {
              check();
              binding.assertCurrent();
            });
            const { name: displayName, ...ref } = file;
            return { ...ref, displayName };
          } finally {
            await rm(dir, { recursive: true, force: true });
          }
        }),
    });
    if (deps.connectorRuntimeRoot) {
      pointToAskBridge = new PointToAskBridge({
        runtimeRoot: deps.connectorRuntimeRoot,
        controller: pointToAsk,
        clock,
        logger: deps.logger,
      });
    }
    syncPointToAsk(latestWorkspaces);
  }
  if (deps.quickChat && coreHost) {
    const host = coreHost;
    if (process.platform === "darwin") {
      const options: QuickCuaOptions = {
        clock,
        locale: currentMainLocale,
        call: async (name, params) =>
          await sessionAdmissionGuard.runOwned(() =>
            host.client().call(name as never, params as never)
          ),
        subscribeCall: (listener) =>
          host.client().subscribe(
            { topic: "voiceCall" },
            (value) => {
              if (value) listener(value as VoiceCallValue);
            },
            () => undefined
          ),
        workspace: () => activeWorkspaceId,
        canVoice: (workspace) =>
          workspaceKinds.has(workspace) &&
          getWorkspaceCapabilities({ kind: workspaceKinds.get(workspace) }).has(
            "voice"
          ),
        // This computer's device where its station connected to the workspace.
        deviceId: (workspace) =>
          connectorRuntimeRef
            ?.scopeSnapshot()
            .scopes.find((scope) => scope.workspaceId === workspace && scope.available)
            ?.deviceId,
        openTask: (workspace, group, task) =>
          deps.quickChat?.openRoute(
            `/tasks/${[workspace, group, task].map(encodeURIComponent).join("/")}`
          ),
        tell: (command) => quickChat?.tellCua(command),
        taskSummary: (group, task, opts) =>
          new Promise((resolve) => {
            let settled = false;
            let unsubscribe: (() => void) | undefined;
            const finish = (
              summary: import("@comma/core/contract").TaskSummary | null
            ) => {
              if (settled) return;
              settled = true;
              cancelTimer();
              unsubscribe?.();
              resolve(summary);
            };
            const cancelTimer = clock.setTimer(5_000, () => finish(null));
            const sub = host.client().subscribe(
              { topic: "taskSummaries", group, ids: task },
              (value) => {
                if (!value || settled) return;
                const val = value as import("@comma/core/contract").TaskSummariesValue;
                const found = val.summaries.find((s) => s.id === task) ?? null;
                // Wait for any unsettled optimistic status write to commit or roll back.
                if (found?.status_pending === true) return;
                if (opts?.afterVersion !== undefined) {
                  if (!found) {
                    if (val.pending) return;
                    finish(null);
                    return;
                  }
                  const newerVersion =
                    typeof found.updated_at === "number" &&
                    found.updated_at > opts.afterVersion;
                  if (!newerVersion) return;
                  finish(found);
                  return;
                }
                if (val.pending && !found) return;
                if (!val.pending || found) finish(found);
              },
              () => finish(null)
            );
            unsubscribe = sub;
            if (settled) sub();
          }),
        local: localApps(),
      };
      quickCua = new QuickCua(options);
      if (isLiveControlEnabled(getCommaReleaseConfig().flavor))
        liveControlClient = new LiveControlClient({ ...options, fallback: quickCua });
    }
    if (deps.skydive) {
      const noEncryption: SafeStorageLike = {
        isEncryptionAvailable: () => false,
        encryptString: (plain) => Buffer.from(plain, "utf8"),
        decryptString: (buf) => buf.toString("utf8"),
      };
      skydiveHost = new SkydiveHost({
        path: deps.skydive.hostPath,
        store: safeStorageTokenStore({
          file: join(dirname(deps.secureSessionFilePath), "skydive-oauth.enc"),
          safeStorage: deps.skydive.safeStorage ?? noEncryption,
        }),
        openUrl: (url) => deps.openExternalUrl(url),
        ...(deps.skydive.pickAuthFile
          ? { pickAuthFile: deps.skydive.pickAuthFile }
          : {}),
        onAuthChanged: (state) =>
          nativeEventBus.emit(skydiveAuthStateChangedEvent, state),
      });
      skydiveHost.setReasoning(
        appPreferencesService.state().clientSettings?.quickControlComputerReasoning ??
          "medium"
      );
      skydiveHost.setDryRun(
        appPreferencesService.state().clientSettings?.quickControlComputerDryRun ===
          true
      );
      skydiveHost.setAllowSensitive(
        appPreferencesService.state().clientSettings
          ?.quickControlComputerUnrestricted === true
      );
      if (process.platform === "win32" && deps.skydive.createOverlay) {
        skydiveOverlay = deps.skydive.createOverlay({
          onCancel: () => skydiveClient?.cancel(),
          onDismiss: () => skydiveClient?.dismiss(),
          onAction: (id) => skydiveClient?.action(id),
          onControl: (action, value) => skydiveClient?.control(action, value),
          onConfirmReply: (commandId, proceed) =>
            skydiveClient?.confirmReply(commandId, proceed),
        });
      }
      skydiveClient = new SkydiveClient({
        platform:
          process.platform === "darwin"
            ? "macos"
            : process.platform === "win32"
              ? "windows"
              : "other",
        onAction: (id) => {
          skydiveOverlay?.hide();
          quickChat?.closeCua();
          const openDebug = () => deps.quickChat?.openRoute("/settings?category=debug");
          if (id === "open_debug_settings") openDebug();
          else if (process.platform === "darwin") {
            void appPreferencesService
              .update({
                clientSettings: { quickControlComputerEngine: "live_control" },
              })
              .catch(openDebug);
          }
        },
        host: skydiveHost,
        tell: (command) => {
          if (process.platform === "win32" && skydiveOverlay) {
            skydiveOverlay.apply(command);
            return;
          }
          quickChat?.tellCua(command);
        },
        dryRun: () =>
          appPreferencesService.state().clientSettings?.quickControlComputerDryRun ===
          true,
        workspace: () => activeWorkspaceId,
        locale: currentMainLocale,
      });
    }
    const routedCua =
      liveControlClient || quickCua || skydiveClient
        ? new QuickCuaRouter({
            liveControl: liveControlClient ?? quickCua,
            skydive: skydiveClient,
            engine: () =>
              appPreferencesService.state().clientSettings
                ?.quickControlComputerEngine ??
              defaultCommaClientSettings.quickControlComputerEngine,
          })
        : undefined;
    quickChat = new QuickChatService({
      clock,
      cua: routedCua,
      onCuaOpen: () => {
        if (pointToAsk?.isUserOwned()) pointToAsk.cancel();
      },
      // Settings › Debug, off by default.
      cuaEnabled:
        appPreferencesService.state().clientSettings?.quickControlComputerEnabled ===
        true,
      sendMessage: async (params) =>
        (await sessionAdmissionGuard.runOwned(() =>
          host.client().call("quickChat.sendMessage", params)
        )) as QuickChatMessage,
      prepareMessage: async (params) =>
        await sessionAdmissionGuard.runOwned(() =>
          host.client().call("quickChat.prepareMessage", params)
        ),
      failPreparation: async (params) =>
        await sessionAdmissionGuard.runOwned(() =>
          host.client().call("quickChat.failPreparation", params)
        ),
      transcribe: async (audio, purpose) =>
        (
          (await sessionAdmissionGuard.runOwned(() =>
            host.client().call("recordings.transcribe", { audio, purpose })
          )) as RecordingTranscript
        ).transcript,
      dictationTicket: async () =>
        (await sessionAdmissionGuard.runOwned(() =>
          host.client().call("quickChat.dictationTicket", {})
        )) as QuickChatDictationTicket,
      hostPath: deps.quickChat.hostPath,
      appUserModelId: deps.quickChat.appUserModelId,
      locale: currentMainLocale,
      notch: deps.quickChat.notch,
      onAvailableChanged: (available) => {
        quickChatAvailable = available;
        publishStatusTray();
      },
      // Turned off in Settings, no helper starts: it takes neither ⌘ nor the microphone.
      enabled: appPreferencesService.state().quickChatEnabled,
      shortcut: appPreferencesService.state().clientSettings?.quickChatShortcut ?? null,
      openRoute: deps.quickChat.openRoute,
      selectWorkspace: async (workspace) => {
        await sessionAdmissionGuard.runOwned(() =>
          host.client().call("workspace.select", { workspace })
        );
      },
      productName: getCommaReleaseConfig().productName,
      subscribeTasks: (listener) =>
        host.client().subscribe(
          { topic: "tasks", workspace: "" },
          // Null while the core has not read a list yet.
          (value) => {
            if (value) listener(value as ProductInboxListResult);
          },
          () => undefined
        ),
      subscribeWorkspaces: (listener) =>
        host.client().subscribe(
          { topic: "workspaces" },
          (value) => {
            if (value) listener(value as WorkspacesValue);
          },
          () => undefined
        ),
    });
    quickChat.sessionChanged(session.state());
    // Settings offers the switch, and the shortcut, where this Mac can run it.
    if (quickChat.supported)
      appPreferencesService.setQuickChatSupported(true).catch(() => undefined);
  }
  const recordingsDir = join(dirname(deps.localFileIndexRoot), "recordings");
  const recordingDrive = new DriveRecordingStore(
    deps.synchronicityProvider ?? synchronicity,
    deps.openDownloadedFilePath,
    recordingsDir
  );
  const recordingTranscription = new RecordingTranscriptionService(
    recordingDrive,
    () => {
      const { credential } = getCurrentNativeSessionAdmission();
      return {
        assertCurrent: () => {
          if (!session.authority.isCurrentProductCredential(credential)) {
            throw new Error("The recording's session ended.");
          }
        },
      };
    },
    (audio) =>
      coreHost
        ? (coreHost
            .client()
            .call("recordings.transcribe", { audio }) as Promise<RecordingTranscript>)
        : Promise.reject(
            new Error("Transcription is unavailable. The audio remains in Drive.")
          ),
    (reason) => nativeEventBus.emit(audioCaptureTranscriptionFailedEvent, { reason })
  );
  // Audio capture and meeting detection share one SDK load, so the first
  // CoreAudio call is made once, off Main's thread.
  const loadNativeAudio = createNativeAudioCaptureLoader({
    clock,
    logger: deps.nativeAudioLogger,
  });
  const audioCapture = new AudioCaptureService({
    clock,
    loadNative: loadNativeAudio,
    encoder: new HelperRecordingEncoder(deps.microphoneHostPath),
    logger: deps.logger,
    onSaved: (recording, target, sourcePath) =>
      recordingTranscription.process(recording, target, sourcePath),
    onStateChanged: (state) => {
      nativeEventBus.emit(audioCaptureStateChangedEvent, state);
      meetingRecorder?.captureChanged(state);
    },
    openExternalUrl: deps.openExternalUrl,
    openPath: deps.openDownloadedFilePath,
    recordingsDir,
    microphone: deps.microphoneHostPath
      ? new HelperMicrophoneCapture({ clock, executablePath: deps.microphoneHostPath })
      : undefined,
    systemAudioAccess: deps.systemAudioAccess,
    drive: recordingDrive,
  });
  // The client core runs the meeting recorder; Main captures, shows its window and keeps its files.
  meetingRecorder = new MeetingRecorderMain({
    capture: audioCapture,
    guard: sessionAdmissionGuard,
    files: localFiles,
    registrar: localFileRegistrar,
    write: (input) => recordingDrive.writeOutput(input),
    preferences: () => {
      const settings =
        appPreferencesService.state().clientSettings ?? defaultCommaClientSettings;
      return {
        meetingStartRecording: settings.meetingStartRecording,
        meetingHideRecorder: settings.meetingHideRecorder,
        meetingSmartSummary: settings.meetingSmartSummary,
      };
    },
    ...(deps.prepareMeetingRecorderWindow
      ? { prepareWindow: deps.prepareMeetingRecorderWindow }
      : {}),
    ...(deps.resolveMeetingRecovery
      ? { resolveRecovery: deps.resolveMeetingRecovery }
      : {}),
    window: {
      layout: (input) => deps.layoutMeetingRecorderWindow?.(input),
      drag: (input) => deps.dragMeetingRecorderWindow?.(input),
      setInteractive: (interactive) =>
        deps.setMeetingRecorderInteractive?.(interactive),
    },
  });
  const meetingRecorderMain = meetingRecorder;
  let voiceCall: VoiceCallSocket | undefined;
  if (coreHost) {
    const host = coreHost;
    const socket = new VoiceCallSocket({
      tell: (event) => host.voiceCallEvent(event),
      audio: (event) => nativeEventBus.emit(voiceCallAudioEvent, event),
      clock,
      ...(deps.logger ? { logger: deps.logger } : {}),
    });
    voiceCall = socket;
    host.setVoiceCall(socket);
    meetingRecorderMain.connect((event) => host.meetingEvent(event));
    host.setMeeting({
      command: (call) => meetingRecorderMain.command(call),
      events: () => meetingRecorderMain.events(),
    });
    host.client().subscribe(
      { topic: "meetingRecorder" },
      (value) => deps.onMeetingRecorderStateChanged?.(value as MeetingRecorderValue),
      () => undefined
    );
  }
  const meetingPresence = new MeetingPresenceService({
    clock,
    browserBundleIdentifier: deps.browserAppBundleIdentifier,
    // Test apps skip the native SDK. Otherwise detection waits for the shared
    // worker-first load, then makes its CoreAudio calls in its own worker.
    loadNative:
      deps.loadMeetingPresenceNative ??
      createMicrophoneWatchLoader({
        loadNative: loadNativeAudio,
        startWatch: () =>
          startMicrophoneWatchWorker({ logger: deps.nativeAudioLogger }),
      }),
    readBrowserMeetings: async () => browserSidebarService?.readMeetings() ?? [],
    readAppIcon,
    onStateChanged: (state) => {
      nativeEventBus.emit(meetingPresenceStateChangedEvent, state);
      meetingRecorder?.presenceChanged(state);
    },
  });
  if (deps.proactivity) {
    const proactivityDeps = deps.proactivity;
    fileCardPresenter = createMacFileCardPresenter({ ...proactivityDeps, clock });
    const proactivityTransport: Parameters<typeof createSlackResolver>[0] = {
      lease: () => sessionProductLease(session.state()),
      send: (request, url) =>
        proxyCommaApiRequest(request, url, session, undefined, undefined, clock),
    };
    const cdClient = coreHost?.client();
    const keepHome = (workspace: string) => {
      if (!cdClient) return callDeliveryNoop;
      let stopView: (() => void) | undefined;
      let bound = "";
      const stopWs = cdClient.subscribe(
        { topic: "workspaceChat", workspace },
        (v) => {
          const wc = v as { status?: string; chat?: ChatTarget | null } | null;
          if (wc?.status !== "ready" || !wc.chat) return;
          const k = `${wc.chat.groupId}:${wc.chat.conversationId}`;
          if (k === bound) return;
          stopView?.();
          bound = k;
          const c = wc.chat;
          const viewTopic = {
            topic: "chatView",
            surface: "call-delivery",
            workspace: c.workspaceId,
            group: c.groupId,
            conversation: c.conversationId,
          };
          stopView = cdClient.subscribe(viewTopic, callDeliveryNoop, callDeliveryNoop);
        },
        callDeliveryNoop
      );
      return () => {
        stopWs();
        stopView?.();
      };
    };
    callDelivery = new CallDeliveryPresenter({
      clock,
      cacheDir: dirname(deps.appPreferencesFilePath),
      fileCardPresenter,
      keepHomeAlive: keepHome,
      deviceId: (ws) => clientDevices(connectorRuntime.scopeSnapshot())[ws],
      createThumbnail: proactivityDeps.createThumbnail,
      locale: currentMainLocale,
      copyFile: proactivityDeps.copyFileFallback,
      appearance: proactivityDeps.appearance,
      fetchAttachment: async (path, signal) => {
        const l = proactivityTransport.lease();
        if (!l) return new Response(null, { status: 401 });
        const url = new URL(path, "https://comma.invalid");
        const exp = JSON.stringify({
          authorityInstanceId: l.authorityInstanceId,
          expectedAudience: l.audience,
          expectedSessionId: l.sessionId,
          generation: l.generation,
        });
        const req = new Request(url, {
          method: "GET",
          signal,
          headers: { [sessionPresenceExpectationHeader]: exp },
        });
        return proxyCommaApiRequest(req, url, session, undefined, undefined, clock, {
          preserveContentLength: true,
        });
      },
    });
    const s0 = session.state();
    callDelivery.onAccountChanged(
      s0.phase === "signed_in" ? `${s0.session.audience}:${s0.principal.userId}` : null
    );
    const stopVoice = cdClient?.subscribe(
      { topic: "voiceCall" },
      (v) => v && callDelivery?.onVoiceCall(v as VoiceCallValue),
      callDeliveryNoop
    );
    const stopLock = proactivityDeps.onScreenLock?.((l) =>
      callDelivery?.onLockScreen(l)
    );
    stopCallDelivery = () => {
      stopVoice?.();
      stopLock?.();
      callDelivery?.dispose();
    };
    void callDelivery.cleanupExpired();
    proactivity = createMacProactivityService({
      ...proactivityDeps,
      fileCardPresenter,
      onDocFolderPicked: (path) => appPreferencesService.confirmDocFolder(path),
      clock,
      governanceStatePath: join(
        dirname(deps.appPreferencesFilePath),
        "proactivity-governance.json"
      ),
      resolveSlack: createSlackResolver(proactivityTransport),
      fileDecide: createFileDecideClient({
        ...proactivityTransport,
        workspaceId: () => proactivity?.workspaceId,
      }),
      publish: (state) => nativeEventBus.emit(proactivityStateChangedEvent, state),
      labels: () => proactivityLabels(currentMainLocale()),
      logDiag: (event, fields) =>
        deps.logger?.info?.(`proactivity.${event}`, {
          source: "proactivity",
          ...fields,
        }),
    });
    const proposalsPlatform = proactivityDeps.proposals;
    if (proposalsPlatform) {
      const service = proactivity;
      let previewWindow: { open(): void; close(): void } | undefined;
      const proposals = new ProactiveProposalsService({
        clock,
        api: createProactiveApi(proactivityTransport),
        // Lanes R and T's rows go to lane F's card host, beside the focused window.
        overlay: {
          setProposalOverlay: (overlay, options) =>
            overlay
              ? service.showProposals({ ...overlay, appearance: "system" })
              : service.hideProposals(options),
          showProposalPreview: (preview) => service.showProposalPreview(preview),
          updateProposalPreview: (preview) => service.updateProposalPreview(preview),
          collapseProposalPreview: () => service.collapseProposalPreview(),
          proposalCopied: (itemId) => service.proposalCopied(itemId),
        },
        arbiter: proactivity.arbiter,
        deviceId: (workspaceId) =>
          clientDevices(connectorRuntime.scopeSnapshot())[workspaceId],
        userId: () => {
          const snapshot = session.state();
          return snapshot.phase === "signed_in" ? snapshot.principal.userId : undefined;
        },
        fallbackRect: proposalsPlatform.fallbackRect,
        publishPreview: (state) =>
          nativeEventBus.emit(proactivityActivePreviewChangedEvent, state),
        chooseSavePath: proposalsPlatform.chooseSavePath,
        openExternal: proposalsPlatform.openExternal,
        ...(proposalsPlatform.chooseDirectory
          ? { chooseDirectory: proposalsPlatform.chooseDirectory }
          : {}),
        localRunNames: () => {
          const snapshot = session.state();
          if (snapshot.phase !== "signed_in") return undefined;
          return {
            userDisplay: snapshot.principal.displayName ?? snapshot.principal.email,
            workspaceName: proposalWorkspaceName,
            deviceName: hostname().slice(0, 256),
          };
        },
        publishLocalRun: (state) =>
          nativeEventBus.emit(proactivityLocalRunChangedEvent, state),
        ...(proposalsPlatform.openTask ? { openTask: proposalsPlatform.openTask } : {}),
        openPreviewWindow: () => previewWindow?.open(),
        closePreviewWindow: () => previewWindow?.close(),
        station: new LocalStationAdmin({
          data: deps.stationData,
          clock,
          ...(deps.connectLocalStation ? { connect: deps.connectLocalStation } : {}),
        }).proactiveLocalCli(),
        labels: () => proposalLabels(currentMainLocale()),
        locale: currentMainLocale,
        writeClipboardText: async (text) => {
          try {
            await deps.writeClipboardText(text);
            return true;
          } catch {
            return false;
          }
        },
        pauseAll: (durationMs) => service.pauseForMs(durationMs),
        isPaused: (now) => service.isTimedPaused(now),
        isSiteMuted: (host) => service.isSiteMuted(host),
        onSiteMutePending: (host) => service.onPendingSiteMute(host),
        confirmSiteMute: (host) => service.addMutedSiteHost(host),
        logDiag: (event, fields) =>
          deps.logger?.info?.(`proactivity.${event}`, {
            source: "proactivity",
            ...fields,
          }),
      });
      service.setSiteMutedPredicate((host) => proposals.isSiteMutedPending(host));
      previewWindow = proposalsPlatform.createPreviewWindow?.(() =>
        proposals.previewWindowClosed()
      );
      proactivity.setProposalListener({
        action: (event) => void proposals.onProposalAction(event),
        closed: (event) => proposals.proposalClosed(event),
        held: (event) => proposals.proposalsHeld(event),
        lost: () => proposals.proposalOverlayLost(),
      });
      proactivity.setAnchorObserver(proposals);
      proactiveProposals = proposals;
    }
    // The workspace the client core said is active while the session settled (or none yet).
    proactivityWorkspace.attach({ lane: proactivity, proposals: proactiveProposals });
    void proactivity
      .applySettings(
        (appPreferencesService.state().clientSettings ?? defaultCommaClientSettings)
          .proactivity
      )
      .catch(() => undefined);
  }
  void audioCapture
    .state()
    .then((state) => meetingRecorder?.captureChanged(state))
    .catch(() => undefined);
  const computeNodeDataDir = dirname(deps.secureSessionFilePath);
  const isolatedTestSandbox = process.env.NODE_ENV === "test" && !deps.computeNodeHome;
  const computeNodeHome =
    deps.computeNodeHome ??
    (isolatedTestSandbox ? join(computeNodeDataDir, "e2e-home") : homedir());
  const computeNode = new LocalSandboxService({
    dataDir: computeNodeDataDir,
    homeDir: computeNodeHome,
    revealPath: deps.revealDownloadedFilePath,
    openPath: deps.openDownloadedFilePath,
    clock,
    ...(isolatedTestSandbox
      ? {
          runCommand: async () => ({ stdout: "", stderr: "" }),
          isPidAlive: () => false,
        }
      : {}),
    onStateChanged: (state) => nativeEventBus.emit(computeNodeStateChangedEvent, state),
    log: (line) => deps.logger?.warn(line, { source: "compute-node" }),
  });
  void computeNode.start();
  const surfaces = new NativeSurfaceService({
    getNativeInfo: () => nativeInfo.info(),
    getNotchStatus: () => deps.notch.status(),
    onStateChanged: (state) => {
      nativeEventBus.emit(surfacesChangedEvent, state);
    },
  });
  const browserSitePermissionsPath = join(
    dirname(deps.appPreferencesFilePath),
    "browser-site-permissions.json"
  );
  browserSidebarService = deps.createBrowserSidebarView
    ? new NativeBrowserSidebarService({
        handleAppLink: deps.handleAppLink,
        clock,
        hybridPasskeys: deps.browserHybridPasskeys,
        createView: deps.createBrowserSidebarView,
        resolvePartition: () => activeBrowserPartition,
        ensurePartitionReady: deps.ensureBrowserSidebarPartitionReady,
        clearPartitionStorage: deps.clearBrowserSidebarPartitionStorage,
        browserImport: deps.browserImportPlatform,
        resolveBrowserImport: deps.resolveBrowserImportPlatform,
        sitePermissions: deps.browserSitePermissionPlatform
          ? new BrowserSitePermissions(
              deps.browserSitePermissionPlatform,
              browserSitePermissionsPath
            )
          : undefined,
        createComposerView: deps.createBrowserInspectionComposerView,
        composerUrl: deps.browserInspectionComposerUrl,
        createAgentControlOverlayView: deps.createBrowserAgentControlOverlayView,
        agentControlOverlayUrl: deps.browserAgentControlOverlayUrl,
        getClientSettings: () => appPreferencesService.state().clientSettings,
        subscribeClientSettings: (listener) => {
          clientSettingsListeners.add(listener);
          return () => {
            clientSettingsListeners.delete(listener);
          };
        },
        onClientCloseTabRequested: (windowId, request) =>
          nativeEventBus.emit(browserSidebarCloseTabRequestedEvent, request, {
            target: { type: "window", windowId },
          }) > 0,
        onClientOpenTabRequested: (windowId, request) =>
          nativeEventBus.emit(browserSidebarOpenTabRequestedEvent, request, {
            target: { type: "window", windowId },
          }) > 0,
        onStateChanged: (windowId, state) => {
          nativeEventBus.emit(browserSidebarChangedEvent, state, {
            target: { type: "window", windowId },
          });
        },
        onOwnerWindowUnregistered: (listener) =>
          webContentsRegistry.onWindowUnregistered((registration) => {
            listener(registration.id);
          }),
        resolveOwnerWindow: (windowId) =>
          asBrowserSidebarOwnerWindow(
            webContentsRegistry.getWindowRegistration(windowId)?.window
          ),
        surfaces,
      })
    : undefined;
  const browserSidebar = browserSidebarService ?? unavailableBrowserSidebarProvider;
  const clientControlBrowser: ClientControlBrowser =
    browserSidebarService ?? unavailableClientControlBrowser;
  const clientControlToken = randomBytes(32).toString("base64url");
  airdropSender = new AirDropSender({
    clock,
    binaryPath: deps.airDropSenderBinaryPath,
    onChange: (operation) => nearby?.onOperation(operation),
    ...(deps.spawnAirDropHelper ? { spawn: deps.spawnAirDropHelper } : {}),
    resolveVfs: (path) => resolveAirDropVfsPath(path, guardedSynchronicity),
    bindVfsAccess: () => {
      const callWsId = activeWorkspaceId;
      const callEpoch = localDriveGrantEpoch;
      return {
        assertAllowed: () => {
          if (
            coreHost &&
            (localDriveGrantEpoch !== callEpoch ||
              activeWorkspaceId !== callWsId ||
              !isWorkspaceLocalDriveAllowed(callWsId))
          ) {
            throw new Error("Local Drive is unavailable in this workspace.");
          }
        },
      };
    },
    bindSession: () => {
      const { credential } = getCurrentNativeSessionAdmission();
      return {
        assertCurrent: createCurrentMainSessionApiBinding({ session }).assertCurrent,
        signal: credential.signal,
      };
    },
  });
  const airDropDataDir = join(dirname(deps.secureSessionFilePath), "airdrop");
  const resolveAirDropName = async () => {
    const saved = appPreferencesService.state().airDropName;
    if (saved !== null) return saved;
    const snapshot = session.state();
    if (snapshot.phase !== "signed_in")
      throw new Error("AirDrop starts only for a signed-in account.");
    let name: string | null | undefined;
    try {
      name = await sessionAdmissionGuard.runOwned(() =>
        coreHost ? profileName(coreHost.client(), 5_000, clock) : Promise.resolve(null)
      );
    } catch {
      // Offline, AirDrop still works nearby and the email names the account.
    }
    return defaultAirDropName({ email: snapshot.principal.email, name });
  };
  const lanNearbyPlatform = deps.lanNearbyPlatform;
  lanNearby = lanNearbyPlatform
    ? new LanNearby({
        clock,
        platform: lanNearbyPlatform,
        log: { warn: (message) => deps.logger?.warn(message, { source: "airdrop" }) },
        onInvite: async (invite, signal) => nearby?.lanInvite(invite, signal) ?? false,
      })
    : undefined;
  // On while signed in and shown nearby, asked again once the name is read; it
  // names this Mac's AirDrop receiver so a scan that finds both lists it once.
  syncLanNearby = () => {
    // Bound to the session it was asked in: a name read for an account that
    // has since been replaced is dropped, and the start queued for the new
    // account brings the receiver up under its name.
    const generation = session.state().generation;
    const wanted = () =>
      session.state().generation === generation &&
      session.state().phase === "signed_in" &&
      appPreferencesService.state().showInAirDrop;
    void lanNearby
      ?.start(
        () => (wanted() ? resolveAirDropName() : Promise.resolve("")),
        wanted,
        () => airdrop?.status().service
      )
      .catch(() => deps.logger?.warn("Nearby local network receiver failed.", {}));
  };
  nearby = new NearbyService({
    lan: lanNearby,
    log: {
      info: (message) => deps.logger?.info?.(message, { source: "airdrop" }),
      warn: (message) => deps.logger?.warn(message, { source: "airdrop" }),
    },
    publish: (state) => nativeEventBus.emit(nearbyStateChangedEvent, state),
    sender: airdropSender,
    senderName: resolveAirDropName,
    present: () => deps.presentNearbyOffer?.(),
  });
  airdrop = new AirDropService({
    clock,
    binaryPath: deps.airDropBinaryPath,
    ...(deps.spawnAirDropHelper ? { spawn: deps.spawnAirDropHelper } : {}),
    dataDir: airDropDataDir,
    resolveName: resolveAirDropName,
    onOffer: async (offer, signal) =>
      sessionAdmissionGuard.runOwned(async () => {
        // An invite from someone nearby is the connect card's, not a chat's.
        const invite = nearby?.offer(offer, signal);
        if (invite) return invite;
        if (!deps.airDropPresentation) return undefined;
        const boundary = createCurrentMainSessionApiBinding({ session });
        proactivity?.setExplicitSurface("airdrop", true);
        let handedOff = false;
        try {
          const intake = await approveAirDropForChat({
            offer,
            signal,
            surfaceId: deps.getAirDropSurfaceId?.(),
            workspaces: () => latestWorkspaces,
            locale: currentMainLocale,
            chat,
            picker: localFilePicker,
            reception: airDropReception,
          });
          if (!intake) return undefined;
          handedOff = true;
          return {
            cancel: (reason) => {
              proactivity?.setExplicitSurface("airdrop", false);
              intake.cancel(reason);
            },
            progress: (progress) => intake.progress(progress),
            complete: async (paths) => {
              try {
                await sessionAdmissionGuard.runOwned(async () => {
                  boundary.assertCurrent();
                  await intake.complete(paths);
                });
              } finally {
                proactivity?.setExplicitSurface("airdrop", false);
              }
            },
          };
        } finally {
          if (!handedOff) proactivity?.setExplicitSurface("airdrop", false);
        }
      }),
    ...(deps.logger
      ? {
          log: {
            warn: (message: string) =>
              deps.logger?.warn(message, { source: "airdrop" }),
          },
        }
      : {}),
  });
  airDropShown = appPreferencesService.state().showInAirDrop;
  airDropSavedName = appPreferencesService.state().airDropName;
  if (session.state().phase === "signed_in" && airDropShown) {
    void airdrop
      .start()
      .catch(() => deps.logger?.warn("AirDrop could not start.", {}))
      .finally(() => syncLanNearby?.());
  } else syncLanNearby?.();
  const macAppsHostPath = deps.macAppsHostPath;
  const macApps: MacAppsService = new MacAppsService({
    clock,
    engine:
      process.platform === "darwin" && macAppsHostPath && existsSync(macAppsHostPath)
        ? new MacAppsEngine({
            clock,
            binaryPath: macAppsHostPath,
            log: (message) => deps.logger?.warn(message, {}),
          })
        : undefined,
    // The switches belong to this Mac, not to an account or workspace.
    switches: new FileMacAppsSwitches(
      join(dirname(deps.secureSessionFilePath), "mac-apps", "switches.json")
    ),
    driveRoot: async () => {
      const current = await (deps.synchronicityProvider ?? synchronicity).state();
      const root =
        current.status === "ready"
          ? current.spaces.find((space) => space.id === current.defaultSpace)
              ?.sourcePath
          : undefined;
      if (!root || !isAbsolute(root)) {
        throw new Error("Drive is unavailable. Open Drive and try again.");
      }
      return root;
    },
    openExternal: deps.openExternalUrl,
    onChange: () => {
      void macApps
        .state()
        .then((snapshot) => nativeEventBus.emit(macAppsStateChangedEvent, snapshot));
    },
  });
  // Blender on this computer; Agents reach it through the station's client_mcp.
  const encodeBlenderJpeg = deps.encodeBlenderJpeg;
  const blender: BlenderService | undefined = encodeBlenderJpeg
    ? new BlenderService({
        clock,
        root: join(dirname(deps.secureSessionFilePath), "blender"),
        encodeJpeg: encodeBlenderJpeg,
        ...(deps.pickBlenderApp ? { pickApp: deps.pickBlenderApp } : {}),
        onChange: () => {
          void blender
            ?.state()
            .then((snapshot) =>
              nativeEventBus.emit(blenderStateChangedEvent, snapshot)
            );
        },
      })
    : undefined;
  void blender
    ?.resume()
    .catch(() => deps.logger?.warn("The Blender bridge could not start.", {}));
  const clientControlArtifactRoot = join(
    dirname(deps.secureSessionFilePath),
    "client-control-artifacts"
  );
  const clientControlApi = await ClientControlApiServer.open({
    registry: createCommaClientControlRegistry({
      airdrop,
      airdropSender: {
        status: () => airdropSender!.status(),
        find: () => sessionAdmissionGuard.runOwned(() => airdropSender!.find()),
        send: (input) =>
          sessionAdmissionGuard.runOwned(() => airdropSender!.send(input)),
        operation: (id) =>
          sessionAdmissionGuard.runOwned(() => airdropSender!.operation(id)),
        cancel: (id) => sessionAdmissionGuard.runOwned(() => airdropSender!.cancel(id)),
      },
      appPreferences,
      artifactRoot: clientControlArtifactRoot,
      browser: clientControlBrowser,
      deviceAccess: async (workspaceId, allow) => {
        const state = await connectorRuntime.setScope(
          workspaceId,
          allow ? "" : "local_file_read"
        );
        if (!state.available)
          throw new Error("Device permission change was not acknowledged.");
        return { allows_operations: state.scope === "" };
      },
      // The relaunch the Settings page uses (appPreferences.relaunch).
      relaunch: () => appPreferences.relaunch(),
    }),
    token: clientControlToken,
    // Salix reaches the Mac apps through the station's client_mcp.
    mcpServers: {
      ...(macApps.available
        ? { "mac-apps": (message: unknown) => macApps.handleMcp(message) }
        : {}),
      ...(blender ? { blender: (message: unknown) => blender.handleMcp(message) } : {}),
    },
  });
  clientControlCredentials = {
    endpoint: clientControlApi.endpoint,
    token: clientControlToken,
  };
  const windows =
    deps.createWindowCommands?.({ surfaces, webContentsRegistry }) ??
    unavailableWindowsProvider;
  const core = coreHost
    ? new CoreChannelService({ host: coreHost, registry: webContentsRegistry })
    : unavailableCoreProvider;
  const peers = deps.createPeerMessageChannel
    ? new NativePeerBrokerService({
        createMessageChannel: deps.createPeerMessageChannel,
        permissionPolicy: createNativePermissionPolicy(),
        registry: webContentsRegistry,
      })
    : unavailablePeersProvider;
  const gateway = new IpcGateway({
    clock,
    ipcMain: deps.ipcMain,
    ...(deps.logger ? { logger: deps.logger } : {}),
    ...(deps.observability ? { observability: deps.observability } : {}),
    permissionPolicy: createNativePermissionPolicy(),
    resolveCallerContext: (event) => webContentsRegistry.resolveCallerContext(event),
    senderPolicy: createSenderPolicy({
      devOrigins: toOriginList(deps.devServerUrl),
      isDevelopment: deps.isDevelopment,
    }),
  });
  const stopLocalFileCleanup = clockInterval(
    clock,
    LOCAL_FILE_CLEANUP_INTERVAL_MS,
    () => {
      void localFiles.cleanupExpiredSnapshots().catch(() => undefined);
    }
  );

  // Register the shortcut and start the prewarm timer only once startup has finished awaiting services.
  startPointToAskService();
  return {
    appPreferences,
    airdrop,
    core,
    coreHost,
    airDropReception,
    airdropSender,
    nearby,
    audioCapture,
    browserSidebar,
    meetingPresence,
    fileCardPresenter,
    proactivity,
    proactiveProposals,
    e2eProactivePreview: deps.e2eProactivePreview,
    e2eLocalRun:
      !proactiveProposals && deps.e2eLocalRun
        ? createE2eLocalRun({
            script: deps.e2eLocalRun,
            clock,
            preview: deps.e2eProactivePreview,
            publish: (state) =>
              nativeEventBus.emit(proactivityLocalRunChangedEvent, state),
          }).domain
        : undefined,
    meetingRecorder,
    voiceCall,
    chat,
    clipboard,
    connectorRuntime,
    files: fileDownloads,
    synchronicity: guardedSynchronicity,
    macApps,
    blender,
    skydiveHost,
    gateway,
    localFiles,
    localFilePicker,
    nativeEventBus,
    nativeInfo,
    peers,
    runtimeDeps: deps,
    secureSessionStore,
    session,
    sessionAdmissionGuard,
    shell,
    pointToAsk,
    readAppIcon,
    startQuickChat: () => quickChat?.listen() ?? false,
    startQuickCua: () => {
      if (process.platform === "win32") {
        if (!windowsSkydiveCuaAvailable() || !skydiveOverlay || !skydiveClient)
          return false;
        const epoch = ++windowsCuaEpoch;
        const locale = { locale: currentMainLocale() };
        skydiveOverlay.show(epoch, {
          label: messages.quick_control_computer_label({}, locale),
          listening: messages.quick_control_computer_listening_computer({}, locale),
          working: messages.quick_control_computer_working({}, locale),
          stop: messages.quick_control_computer_stop({}, locale),
          stopped: messages.quick_control_computer_stopped({}, locale),
          controls: {
            resume: messages.skydive_resume({}, locale),
            paused: messages.skydive_paused({}, locale),
            mute: messages.skydive_mute({}, locale),
            unmute: messages.skydive_unmute({}, locale),
            clear: messages.skydive_clear({}, locale),
            type: messages.skydive_type({}, locale),
            send: messages.quick_chat_send({}, locale),
            copied: messages.skydive_copied({}, locale),
          },
          confirmTitle: messages.quick_control_computer_confirm_title({}, locale),
          confirmContinue: messages.quick_control_computer_confirm_continue({}, locale),
          confirmCancel: messages.quick_control_computer_confirm_cancel({}, locale),
        });
        skydiveClient.listen(epoch);
        return true;
      }
      return quickChat?.listenCua() ?? false;
    },
    statusTrayUsageOpened: () => statusTrayUsage?.opened(),
    refreshStatusTrayUsage: () => statusTrayUsage?.refresh(),
    surfaces,
    transport,
    computeNode,
    webContentsRegistry,
    windowAppearance: deps.windowAppearance,
    windows,
    async close() {
      stopDriveLocalScopeWatch?.();
      stopWorkspacesPartitionWatch?.();
      pointToAsk?.setEnabled(false);
      await pointToAskBridge?.dispose();
      // Seal admission and drain every accepted preference mutation before
      // teardown can complete.
      await appPreferences.close();
      await airdrop?.close();
      airDropReception.close();
      await airdropSender?.close();
      await lanNearby?.stop();
      deps.lanNearbyPlatform?.close();
      // A live tap must not outlive Main; drop it before the snapshot store goes.
      await meetingPresence.close();
      proactivityWorkspace.close();
      proactiveProposals?.close();
      await proactivity?.close();
      stopCallDelivery?.();
      fileCardPresenter?.quit();
      await audioCapture.close();
      stopLocalFileCleanup();
      await localFileStartupCleanup.close();
      // Workspace connector children must not outlive Main; stop them before
      // the snapshot store and Session credential gate go away.
      await connectorRuntime.close();
      await computeNode.dispose();
      stopDriveChanges?.();
      stopActiveWorkspaceWatch?.();
      await teamBrowserPartitions.flush();
      await synchronicity.close();
      await clientControlApi.close();
      await macApps.stop();
      await blender?.stop();
      await localFiles.close();
      await browserSidebarService?.dispose();
      statusTrayTasks?.follow(undefined);
      // The helper takes ⌘ and the microphone; it must not outlive Main.
      quickChat?.close();
      skydiveOverlay?.close();
      skydiveClient?.shutDown();
      skydiveHost?.close();
      liveControlClient?.close();
      quickCua?.close();
      stopFollowingTaskRequests();
      stopOnboardingDiscovery();
      stopFollowingChat();
      coreHost?.close();
      await session.close();
      gateway.close();
    },
    async erase() {
      const trackedTeamIds = await teamBrowserPartitions.listAllWorkspaceIds();
      await Promise.all(
        trackedTeamIds.map((workspaceId) =>
          deps.clearBrowserSidebarPartitionStorage?.(
            browserSidebarPartition({ id: workspaceId, kind: "team" })
          )
        )
      ).catch(() => undefined);
      await Promise.all(
        [
          deps.appPreferencesFilePath,
          deps.secureSessionFilePath,
          legacyMeetingTasksPath,
          deps.legacyTasksDatabasePath,
          deps.localFileIndexRoot,
          connectorsRootDir,
          synchronicityDataDir,
          recordingsDir,
          join(computeNodeDataDir, "local-sandbox.json"),
          join(computeNodeDataDir, "vmm"),
          join(computeNodeDataDir, "e2e-home"),
          airDropDataDir,
          clientControlArtifactRoot,
          browserSitePermissionsPath,
          teamBrowserPartitionsPath,
        ].map(
          (path) => path && rm(path, { force: true, maxRetries: 2, recursive: true })
        )
      );
    },
  };
}

export function registerNativeBridgeHandlersFromContext(context: ElectronMainContext) {
  const connectorRuntime: ConnectorRuntimeProvider = {
    copyConnectCommand: async ({ workspaceId }) => {
      if (!context.connectorRuntime.copyConnectCommand)
        throw new Error("Device connection commands are unavailable.");
      await context.connectorRuntime.copyConnectCommand(workspaceId, async (text) => {
        await context.clipboard.writeText({ text });
      });
      return { copied: true };
    },
    state: () => context.connectorRuntime.scopeSnapshot(),
    scope: ({ workspaceId }) => context.connectorRuntime.scope(workspaceId),
    setScope: ({ scope, workspaceId }) =>
      context.connectorRuntime.setScope(workspaceId, scope),
  };
  registerNativeBridgeHandlers({
    airDrop: context.airDropReception,
    nearby: context.nearby,
    appPreferences: context.appPreferences,
    computerUse: context.runtimeDeps.computerUse ?? {
      getPermissions: unavailableComputerUseBridge.getPermissions,
      openComputerUsePermissionFlow: unavailableComputerUseBridge.openPermissionFlow,
    },
    audioCapture: context.audioCapture,
    browserSidebar: context.browserSidebar,
    meetingPresence: context.meetingPresence,
    // The server's Proactivity flag gates every app call of lane F and of lanes T and R, each in one place.
    proactivity: gatedProactivityProvider(context.proactivity),
    proactiveProposals: context.proactiveProposals
      ? gatedProactiveProposalsProvider(context.proactiveProposals)
      : context.e2eLocalRun
        ? e2eLocalRunProvider(context.e2eLocalRun, context.e2eProactivePreview)
        : context.e2eProactivePreview
          ? e2ePreviewProvider(context.e2eProactivePreview)
          : unavailableProactiveProposalsProvider,
    meetingRecorder: context.meetingRecorder,
    ...(context.voiceCall
      ? {
          voiceCall: {
            microphone: (pcm: Uint8Array) => context.voiceCall?.microphone(pcm),
            played: ({ name }: { name: string }) => context.voiceCall?.played(name),
          },
        }
      : {}),
    ...(context.runtimeDeps.browserSitePermissionPlatform?.menu
      ? { sitePermissionMenu: context.runtimeDeps.browserSitePermissionPlatform.menu }
      : {}),
    ...(context.runtimeDeps.onboardingWindow
      ? { onboardingWindow: context.runtimeDeps.onboardingWindow }
      : {}),
    pointToAsk: context.pointToAsk ?? {
      act() {
        throw new Error("Point & Ask unavailable");
      },
      async appIcon({ bundleId }) {
        return (await context.readAppIcon(bundleId)) ?? null;
      },
      dictationTicket: async () => null,
      transcribeDictation: async () => ({ transcript: "" }),
    },
    chat: createSessionBoundChatProvider(context.chat, context.localFilePicker),
    clipboard: context.clipboard,
    core: context.core,
    files: context.files,
    gateway: context.gateway,
    localFiles: context.localFilePicker,
    localStation: new LocalStationAdmin({
      data: context.runtimeDeps.stationData,
      clock: context.runtimeDeps.clock,
      ...(context.runtimeDeps.connectLocalStation
        ? { connect: context.runtimeDeps.connectLocalStation }
        : {}),
    }),
    nativeInfo: context.nativeInfo,
    notch: context.runtimeDeps.notch,
    peers: context.peers,
    session: context.session,
    sessionAdmissionGuard: context.sessionAdmissionGuard,
    shell: context.shell,
    surfaces: context.surfaces,
    transport: context.transport,
    computeNode: context.computeNode,
    connectorRuntime,
    macApps: context.macApps,
    blender: context.blender ?? unavailableBlenderProvider,
    skydive: context.skydiveHost ?? unavailableSkydiveAuth,
    synchronicity: context.synchronicity,
    windowAppearance: context.windowAppearance,
    windows: context.windows,
  });
}

const unavailableBlenderProvider: BlenderProvider = {
  state: async () => blenderStateCapability.webFallback,
  setEnabled: async () => blenderStateCapability.webFallback,
  open: async () => ({ opened: false, reason: "no_blender" as const }),
  chooseApp: async () => blenderStateCapability.webFallback,
};

const unavailableWindowsProvider: WindowsProvider = {
  close() {
    throw new Error("Window commands are unavailable in this runtime.");
  },
  create() {
    throw new Error("Window commands are unavailable in this runtime.");
  },
  focus() {
    throw new Error("Window commands are unavailable in this runtime.");
  },
  focusScreen() {
    return { focused: false };
  },
};

const unavailableCoreProvider: CoreProvider = {
  open(_input?: void) {
    throw new Error("The Comma core is unavailable in this runtime.");
  },
};

const unavailablePeersProvider: PeersProvider = {
  connect() {
    throw new Error("Peer channels are unavailable in this runtime.");
  },
};

const unavailableBrowserSidebarProvider: BrowserSidebarProvider = {
  listImportProfiles() {
    return { profiles: [] };
  },
  importCookies() {
    return { status: "unavailable" };
  },
  showPermissions() {
    return { status: "unavailable", code: "runtime_unavailable" };
  },
  capture() {
    return { status: "unavailable" };
  },
  close() {
    return unavailableBrowserSidebarState;
  },
  dismissPasskey() {
    return unavailableBrowserSidebarState;
  },
  setAgentControl() {
    return unavailableBrowserSidebarState;
  },
  inspect() {
    return {
      code: "runtime_unavailable",
      reason: "Browser element inspection is unavailable in this runtime.",
      status: "unavailable",
    };
  },
  navigate() {
    return unavailableBrowserSidebarState;
  },
  open() {
    return unavailableBrowserSidebarState;
  },
  update() {
    return unavailableBrowserSidebarState;
  },
};

const unavailableAirDropPresentation: AirDropPresentationPlatform = {
  focusedToastSurfaceId: () => undefined,
  onFocusChanged: () => () => undefined,
  onNotchEvent: () => () => undefined,
  renderPreview: async () => undefined,
  reveal() {
    throw new Error("Revealing AirDrop files is unavailable in this runtime.");
  },
};

const unavailableClientControlBrowser: ClientControlBrowser = {
  captureClientScreenshot() {
    throw new Error("In-app browser capture is unavailable in this runtime.");
  },
  closeClientTab() {
    throw new Error("Closing an in-app browser tab is unavailable in this runtime.");
  },
  listClientTargets() {
    return [];
  },
  openClientTab() {
    throw new Error("Opening an in-app browser tab is unavailable in this runtime.");
  },
  sendClientCdpCommand() {
    throw new Error("In-app browser CDP is unavailable in this runtime.");
  },
  runClientAgentCommand() {
    throw new Error("In-app browser control is unavailable in this runtime.");
  },
};

/** Proactivity where this runtime has none (not macOS, or a test app): off, and every command a no-op. */
function asBrowserSidebarOwnerWindow(
  window: unknown
): BrowserSidebarOwnerWindowLike | undefined {
  if (
    !window ||
    typeof window !== "object" ||
    !("contentView" in window) ||
    !window.contentView ||
    typeof window.contentView !== "object" ||
    !("addChildView" in window.contentView) ||
    typeof window.contentView.addChildView !== "function" ||
    !("removeChildView" in window.contentView) ||
    typeof window.contentView.removeChildView !== "function"
  ) {
    return undefined;
  }

  return window as BrowserSidebarOwnerWindowLike;
}

function toOriginList(url: string | undefined) {
  if (!url) {
    return [];
  }

  try {
    return [new URL(url).origin];
  } catch {
    return [];
  }
}

function grantsByRole() {
  return {
    "main-window": mainWindowNativePermissions,
    "point-to-ask": [
      "point-to-ask.control",
      "app-preferences.read",
      "shell.open-external",
      "clipboard.read",
      "clipboard.write",
    ],
    "site-permission-menu": ["site-permission-menu.control", "app-preferences.read"],
    "meeting-recorder-window": [
      "core.open",
      "meeting-recorder.window",
      "audio-capture.read",
      "audio-capture.settings",
      "meeting-presence.read",
      "app-preferences.read",
    ],
    "onboarding-window": onboardingWindowNativePermissions,
    // The memory-only draft preview reads its draft and acts on it; nothing else of the app.
    "proactive-preview-window": ["proactivity.proposals", "app-preferences.read"],
  };
}

function createNativePermissionPolicy() {
  return createRolePermissionPolicy({
    grantsByRole: grantsByRole(),
  });
}

/** The connector's device id in each workspace it serves. */
function clientDevices(snapshot: {
  scopes: readonly { workspaceId: string; deviceId?: string | undefined }[];
}): Record<string, string> {
  const devices: Record<string, string> = {};
  for (const scope of snapshot.scopes)
    if (scope.deviceId) devices[scope.workspaceId] = scope.deviceId;
  return devices;
}

/** Lanes T and R as an e2e shows its draft preview: the active preview is the e2e's, and nothing else runs. */
function e2ePreviewProvider(
  state: ProactiveDraftPreviewState
): ProactiveProposalsProvider {
  return { ...unavailableProactiveProposalsProvider, activePreview: async () => state };
}
