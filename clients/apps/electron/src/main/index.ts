import { clockTimeoutSignal, realMainClock, type MainClock } from "./clock";
import { advanceTestClocks, ManualMainClock } from "./test-clock";
import { isAuthorizationReturnUrl } from "./authorization-return";
import { installApplicationMenu } from "./application-menu";
import { installMiniAppDeviceChoosers } from "./mini-app-devices";
import { applicationMenuProvider } from "./application-menu-provider";
import { applicationMenuCommandEvent } from "@comma/native-bridge";
import { shortcutAccelerator, OpenCommaShortcut } from "./open-comma-shortcut";
import { loadScreenPointerAddon } from "../../native/macos/ScreenPointer";
import {
  computeAnchoredBounds,
  createPickerFocusGuard,
  type PointToAskWindow,
} from "./point-to-ask";
import { sitePermissionMenuChangedEvent } from "@comma/native-bridge";
import { SitePermissionMenuWindow } from "./site-permission-menu-window";
import { createSitePermissionPlatform } from "./modules/browser-sidebar/site-permissions-platform";
import { existsSync, readFileSync } from "node:fs";
import { rm } from "node:fs/promises";
import { once } from "node:events";
import { join, resolve } from "node:path";
import {
  clampMainWindowSize,
  loadMainWindowSize,
  MAIN_WINDOW_SIZE_FILE_NAME,
  trackMainWindowSize,
  type MainWindowSizeTracker,
} from "./main-window-size";

import {
  app,
  BrowserWindow,
  Menu,
  MessageChannelMain,
  net,
  Notification,
  powerMonitor,
  Tray,
  WebContentsView,
  webContents,
  clipboard as electronClipboard,
  ClipboardItem,
  dialog,
  ipcMain,
  globalShortcut,
  nativeImage,
  nativeTheme,
  safeStorage,
  screen,
  session,
  shell,
  systemPreferences,
  type Rectangle,
} from "electron";
import log from "electron-log/main";
import type {
  GlobalShortcutBinding,
  ConnectorConfig,
  SystemNotificationsStatus,
} from "@comma/native-bridge";
import { baseLocale, messages, type CommaLocale } from "@comma/i18n";
import {
  notchHostEvent,
  onboardingHandoffEvent,
  onboardingWindowChangedEvent,
  surfacesWindowFullScreenChangedEvent,
  surfacesWindowMaximizedChangedEvent,
  surfacesWindowResizeSettledEvent,
} from "@comma/native-bridge";
import {
  ConnectorService,
  resolveComputerUseHelperApp,
  resolveStationDir,
} from "./connector";
import { LocalStation } from "./station";
import { skydiveHostPath } from "./skydive-host";
import { SkydiveOverlayWindow } from "./skydive-overlay-win";
import { prepareComputerUseHelperApp, proactivitySampleThumbnail } from "./proactivity";
import { resolveSynchBinaryPath } from "./synchronicity-paths";
import { resolveAirDropBinaryPath } from "./airdrop-paths";
import { createLanNearbyPlatform } from "./modules/airdrop/lan-platform";
import { renderAirDropPreview } from "./airdrop-preview";
import { defaultLocalRoots } from "./modules/synchronicity/default-root";
import { FakeSynchronicityProvider } from "./modules/synchronicity/fake";
import {
  createElectronMainContext as createElectronMainServices,
  registerNativeBridgeHandlersFromContext,
  type ElectronMainContext,
} from "./modules/electron-main.module";
import {
  activateElectronE2eStatusTrayOpenMainAfterRelease,
  activateElectronE2eStatusTraySettings,
  recordElectronE2eStatusTrayMenu,
  awaitElectronE2eDockUpdateRelease,
  awaitElectronE2eMainReadyRelease,
  clearElectronE2eLaunchAtLoginRegistered,
  createElectronE2eCableScanner,
  createElectronE2eSleepGuardAddon,
  createElectronE2eUpdateFeed,
  applyElectronE2eStartHooks,
  exposeElectronE2eCore,
  decorateElectronE2eAppPreferencesProvider,
  recordElectronE2eLaunchAtLoginDisabled,
  recordElectronE2eLaunchAtLoginRegistered,
  recordElectronE2eMenuBarHidden,
} from "./e2e-hooks";
import {
  exitOnUncaughtMainException,
  reportMainShutdownOnExit,
} from "./e2e-shutdown-report";
import { configureManagedWindow } from "./managed-window";
import type { ManagedWindowBinding } from "./managed-window";
import type { ElectronE2eStartHookEnv } from "./e2e-start-hooks";
import { bindRecorderClientVisibility } from "./recorder-client-visibility";
import { MeetingRecorderWindow } from "./meeting-recorder-window";
import type { MeetingRecorderValue } from "@comma/core/contract";
import { initializeElectronMainI18n } from "./main-locale";
import { readStoredLocalePreference } from "./app-preferences";
import { WebContentsRegistry, createSenderPolicy } from "./modules/ipc";
import { JsonlNativeObservabilitySink } from "./modules/observability";
import { NativeSurfaceService, NativeWindowCommandService } from "./modules/surfaces";
import { resolveElectronStartupSession } from "./startup-session";
import {
  BROWSER_INSPECTION_COMPOSER_WEB_PREFERENCES,
  BROWSER_SIDEBAR_PARTITION,
  browserFacingUserAgent,
  browserSidebarWebPreferences,
  registerBrowserSidebarPagePreload,
} from "./modules/browser-sidebar";
import { clipBrowserSidebarView } from "./browser-sidebar-view";
import { NotchService } from "./notch";
import { NativeStatusMenuService } from "./native-status-menu";
import { loadFileApplicationsAddon } from "../../native/macos/FileApplications";
import { windowsFileApplications } from "./modules/files/windows-file-applications";
import {
  loadFontFamiliesAddon,
  type FontFamiliesAddon,
} from "../../native/macos/FontFamilies";
import {
  loadNotificationAuthorizationAddon,
  type LocationAuthorizationStatus,
} from "../../native/macos/NotificationAuthorization";
import type { SystemPermissionAuthorizer } from "./system-permission-authorization";
import { loadKeychainPasswordAddon } from "../../native/macos/KeychainPassword";
import { electronBrowserImportPlatform } from "./modules/browser-sidebar/browser-import";
import { loadCableScannerAddon } from "../../native/macos/CableScanner";
import { HybridPasskeys } from "./modules/browser-sidebar/hybrid";
import {
  runningMacAppBundleId,
  systemNotificationsStatusFromAuthorization,
} from "./system-notification-settings";
import { getOperatingSystem } from "./os";
import { loadSleepGuardAddon } from "../../native/macos/SleepGuard";
import { LidSleepGuard } from "./lid-sleep-guard";
import { SystemBrowserGoogleAuth } from "./google-desktop-auth";
import {
  resolveLaunchAtLoginReadback,
  type LaunchAtLoginReadback,
  type LaunchAtLoginStatus,
} from "./launch-at-login";
import {
  appRendererUrl,
  registerAppProtocol,
  registerPreviewRendererProtocol,
  registerPrivilegedSchemes,
} from "./protocol";
import { ProactivePreviewWindow } from "./proactivity/preview-window";
import {
  allowedRendererOrigins,
  installSessionSecurity,
  installDynamicUiNetworkSecurity,
  installWindowSecurity,
} from "./security";
import {
  ScreenWindowPlaces,
  ScreenWindows,
  screenWindowNamePrefix,
} from "./screen-windows";
import { bootstrapCommaElectronRuntime } from "./runtime-bootstrap";
import {
  createCommaStatusTray,
  createCommaStatusTrayIcon,
  electronStatusTrayHost,
  fallbackStatusTrayHost,
  helperStatusTrayHost,
  statusTrayTaskRoute,
  type StatusTrayContent,
  type StatusTrayHost,
} from "./status-tray";
import { coreAppUpdates, velopackUpdateFeed } from "./updates";
import {
  createRendererWindowIdentityArguments,
  createMainWindowOptions,
  createOnboardingWindowOptions,
  createProactivePreviewWindowOptions,
  DEFAULT_MAIN_WINDOW_SIZE,
  mainWindowMaterial,
} from "./window-options";
import {
  MainWindowOnboardingHold,
  OnboardingWindowPresenter,
  onboardingHoldsMainWindow,
  onboardingWindowFor,
  onboardingWindowRoute,
  type WindowBounds,
} from "./onboarding-window";
import { readMacOutputVolume } from "./output-volume";
import { getCurrentNativeSessionAdmission } from "./modules/session/native-session-admission";
import { installWindowViewportSync } from "./window-viewport-sync";
import { keepFullScreenInStep } from "./full-screen-in-step";
import { OpaqueWindowBackgroundController } from "./window-background";
import { applyCommaDockVisibility } from "./dock-visibility";
import { openOrCreateMainWindow } from "./open-main-window";
import { createElectronMessageNotificationsPlatform } from "./message-notifications-platform";
import { configureElectronAboutPanel, getElectronDisplayVersion } from "../app-version";
import {
  billingSettingsRoute,
  billingSettingsRouteForReturn,
  billingSettingsRouteFromMenuBar,
  type BillingReturn,
  findBillingReturnUrl,
  parseBillingReturnUrl,
} from "./billing-return";
import { channelSettingsRoute, isChannelReturnUrl } from "./channel-return";
import { launcherLinkRoute } from "./launcher-link";
import { dispatchMiniAppRunLink, miniAppLinkRoute } from "./mini-app-link";
import { taskLinkRoute } from "./task-link";

const {
  e2eHooks,
  paths: runtimePaths,
  releaseConfig,
} = bootstrapCommaElectronRuntime();
registerPrivilegedSchemes();
const displayVersion = getElectronDisplayVersion({
  flavor: releaseConfig.flavor,
  packageVersion: app.getVersion(),
});

// Electron otherwise inherits the host OS language, while the shell E2E
// contract uses English accessible names. Keep the test runtime deterministic
// without overriding an explicit locale supplied by a locale-specific test.
if (process.env.NODE_ENV === "test" && !app.commandLine.hasSwitch("lang")) {
  app.commandLine.appendSwitch("lang", "en-US");
}
// Skia Graphite compiles a Metal pipeline the first time a window draws a new
// kind of content, and the frame waits for it. Without precompilation the
// first sends after a launch drop frames while the flying bubble's material
// and clip compile.
// The switch takes one list: features named at launch stay in it.
app.commandLine.appendSwitch(
  "enable-features",
  [app.commandLine.getSwitchValue("enable-features"), "SkiaGraphitePrecompilation"]
    .filter(Boolean)
    .join(",")
);
// Electron 45 (Chromium 156) exposes `<usermedia>` (`UserMediaElement`) and
// `<geolocation>` (`GeolocationElement`) by default, but Electron's
// permission manager does not complete their embedded-permission flow
// (`setPermissionRequestHandler` receives requests without `mediaTypes` and
// `<usermedia>` never delivers a stream). Disable both so sites such as
// Google Meet fall back to `getUserMedia` and `BrowserSitePermissions`.
app.commandLine.appendSwitch(
  "disable-features",
  [
    app.commandLine.getSwitchValue("disable-features"),
    "UserMediaElement",
    "GeolocationElement",
  ]
    .filter(Boolean)
    .join(",")
);

/** Main's clock: real, or an e2e's test clock (`testClock`), chosen again each time Main's services start. */
let activeMainClock: MainClock = e2eHooks.testClock
  ? new ManualMainClock()
  : realMainClock;
const mainClock: MainClock = {
  now: () => activeMainClock.now(),
  monotonicNowMs: () => activeMainClock.monotonicNowMs?.() ?? activeMainClock.now(),
  setTimer: (ms, run) => activeMainClock.setTimer(ms, run),
};
// Labels Main's own Tasks (Quick Chat's) in Main's language until a window does.
const notch = new NotchService({ clock: mainClock, locale: () => electronMainLocale });
const opaqueWindowBackgrounds = new OpaqueWindowBackgroundController(
  nativeTheme.shouldUseDarkColors
);
let electronMainLocale: CommaLocale = baseLocale;
const authApiBaseUrl = e2eHooks.apiBaseUrl ?? releaseConfig.apiBaseUrl;
const startupSession = resolveElectronStartupSession({
  apiBaseUrl: authApiBaseUrl,
  defaultFilePath:
    releaseConfig.flavor === "dev" && process.env.NODE_ENV !== "test"
      ? join(app.getAppPath(), "../../../.local/comma-dev-session.json")
      : undefined,
  isPackaged: app.isPackaged,
});
const showTestWindowsInactive = e2eHooks.backgroundWindows === true;
if (showTestWindowsInactive && process.platform === "darwin") {
  // `accessory` prevents an automated launch from becoming the foreground
  // application. Windows remain visible and paint normally for Playwright.
  app.setActivationPolicy("accessory");
}
let e2eLaunchAtLoginStatus: LaunchAtLoginStatus | undefined =
  e2eHooks.launchAtLoginStatus &&
  e2eHooks.launchAtLoginRegisteredMarkerFilePath &&
  existsSync(e2eHooks.launchAtLoginRegisteredMarkerFilePath)
    ? e2eHooks.launchAtLoginStatus
    : e2eHooks.launchAtLoginStatus
      ? "not-registered"
      : undefined;
// One station per machine: the Workspaces' connections and the static connector run in it.
const station = new LocalStation({
  clock: mainClock,
  dir: resolveStationDir(),
  data: join(app.getPath("userData"), "station"),
  log: { warn: (message) => log.warn(`station: ${message}`) },
});
const connector = new ConnectorService({
  appBundleId: releaseConfig.appBundleId,
  runtimeNamespace: runtimePaths.runtimeNamespace,
  station,
});
let appContext: ElectronMainContext | undefined;
// The menu-bar item's own helper instance, for the life of Main.
const statusMenu = new NativeStatusMenuService();

let closeThenQuitInProgress = false;
let closingMainServices = false;
let mainWindowInteractionsEnabled = false;
let pendingBillingReturn: BillingReturn | undefined;
let pendingChannelReturn: string | undefined;
let pendingMiniAppLink: string | undefined;
let pendingTaskLink: string | undefined;
let pendingLauncherLink: string | undefined;
let quitAuthorizedAfterClose = false;
// Under test, Main reports on stdout that its own quit sequence ran to its end.
// The E2E harness takes that as a finished close and does not wait for
// Chromium to flush its throwaway profile.
if (process.env.NODE_ENV === "test") {
  reportMainShutdownOnExit(() => quitAuthorizedAfterClose);
  exitOnUncaughtMainException();
} else {
  // The terminal that started Main may be gone. A line written to it then
  // fails, and with no listener each failure is an uncaught exception, which
  // the handler below would log to that same terminal, without end.
  process.stdout.on("error", () => undefined);
  process.stderr.on("error", () => undefined);
  // Electron answers an uncaught exception with a modal alert that holds Main's
  // thread until it is dismissed, and Main runs on after it either way. The
  // exception goes to the log in its place, and Main keeps answering.
  log.errorHandler.startCatching({ showDialog: false });
}
let primaryWindow: BrowserWindow | undefined;
let primaryWindowSizeTracker: MainWindowSizeTracker | undefined;

function mainWindowSizeFilePath() {
  return join(app.getPath("userData"), MAIN_WINDOW_SIZE_FILE_NAME);
}

function primaryWorkAreaSize() {
  return screen.getPrimaryDisplay().workAreaSize;
}

function attachPrimaryWindowSizeTracker(
  window: BrowserWindow,
  initialState?: ReturnType<typeof loadMainWindowSize>
) {
  primaryWindowSizeTracker?.dispose();
  const tracker = trackMainWindowSize(window, {
    clock: mainClock,
    filePath: mainWindowSizeFilePath(),
    initialState,
    log,
  });
  primaryWindowSizeTracker = tracker;
  window.once("closed", () => {
    if (primaryWindowSizeTracker === tracker) {
      primaryWindowSizeTracker = undefined;
    }
  });
}
// Screens in windows of their own, of every main window's page.
const screenWindows = new ScreenWindows({
  displays: {
    all: () => screen.getAllDisplays(),
    matching: (rect) => screen.getDisplayMatching(rect),
  },
  places: new ScreenWindowPlaces(() =>
    join(app.getPath("userData"), "screen-windows.json")
  ),
});
/**
 * The main window's tie to Main's services and its bounds when it opened, while it is the one a launch opens (at the
 * root route): a reset keeps it (`keptMainWindow`).
 */
let primaryWindowLaunch:
  | {
      window: BrowserWindow;
      binding: ManagedWindowBinding;
      bounds: Rectangle;
      /** A window larger than the display opens maximized. */
      maximized: boolean;
    }
  | undefined;
let meetingRecorderWindow: MeetingRecorderWindow | undefined;
/** The client core's meeting recorder as it last said it. */
let meetingRecorderState: MeetingRecorderValue | undefined;
let statusTray: ReturnType<typeof createCommaStatusTray> | undefined;
let statusTrayContent: StatusTrayContent = { inProgressTasks: [] };
let fontFamiliesAddon: FontFamiliesAddon | undefined;
let statusTrayInteractionsEnabled = false;
let statusTrayVisibleRequested = false;
const mainWindowIdentity = {
  id: "win_main",
  role: "main-window",
} as const;
const onboardingWindowIdentity = {
  id: "win_onboarding",
  role: "onboarding-window",
} as const;

/** Chromium's network stack for Main's own requests: unlike Node's `fetch`, it follows the system proxy. */
const netFetch: typeof fetch = (input, init) =>
  net.fetch(input instanceof URL ? input.href : input, init);

function resolveWindowIconPath() {
  const resourceIconPath = join(process.resourcesPath, "icon.png");
  if (app.isPackaged && existsSync(resourceIconPath)) {
    return resourceIconPath;
  }

  return resolve(__dirname, "../../build/icons", releaseConfig.flavor, "icon.png");
}

function resolveStatusTrayIconPath() {
  // The template glyph is macOS's menu bar mark, black for the system to tint:
  // a Windows or Linux tray shows it as it is, all but invisible on a dark
  // taskbar. There the app's own colour icon reads on either.
  if (process.platform !== "darwin") return resolveWindowIconPath();
  if (app.isPackaged) {
    return join(process.resourcesPath, "CommaTemplate.png");
  }
  return resolve(__dirname, "../../build/icons/tray/CommaTemplate.png");
}

const registeredBrowserPartitions = new Set<string>();

function ensureBrowserSidebarPartitionReady(partition: string) {
  if (registeredBrowserPartitions.has(partition)) return;
  registeredBrowserPartitions.add(partition);
  registerBrowserSidebarPagePreload(
    session.fromPartition(partition),
    join(__dirname, "browser-page-preload.js")
  );
}

async function clearBrowserSidebarPartitionStorage(partition: string) {
  const browserSession = session.fromPartition(partition);
  await Promise.all([
    browserSession.clearStorageData(),
    browserSession.clearCache(),
    browserSession.clearAuthCache(),
    browserSession.clearHostResolverCache(),
  ]);
}

/**
 * Settings › Browser imports another Chromium browser's cookies into the
 * browser sidebar. The E2E fixture replaces the browser data folder and the
 * keychain item, so the import also runs where no real browser exists.
 */
function createBrowserImportPlatform(partition: string = BROWSER_SIDEBAR_PARTITION) {
  const fixturePassword = e2eHooks.browserImportKeychainPassword;
  if (process.platform !== "darwin" && fixturePassword === undefined) return undefined;
  const keychain =
    fixturePassword === undefined
      ? loadKeychainPasswordAddon({ isPackaged: app.isPackaged, logger: console })
      : undefined;
  return electronBrowserImportPlatform({
    appIcon: browserAppIcon,
    applicationSupportDirectory:
      e2eHooks.browserImportDirectory ?? app.getPath("appData"),
    clock: mainClock,
    cookies: session.fromPartition(partition).cookies,
    readKeychainPassword: keychain
      ? (service, account) => keychain.readGenericPassword(service, account)
      : async () => ({ status: "found", password: fixturePassword ?? "" }),
    temporaryDirectory: app.getPath("temp"),
  });
}

/** The icon of an app in /Applications or ~/Applications, at 2x for 32 points. */
async function browserAppIcon(bundleName: string) {
  for (const folder of ["/Applications", join(app.getPath("home"), "Applications")]) {
    const path = join(folder, bundleName);
    if (!existsSync(path)) continue;
    const icon = await nativeImage
      .createThumbnailFromPath(path, { height: 64, width: 64 })
      .catch(() => app.getFileIcon(path, { size: "normal" }));
    if (!icon.isEmpty()) return icon.toDataURL();
  }
  return undefined;
}

// Appearance lists the installed families.
function fontFamilies() {
  fontFamiliesAddon ??= loadFontFamiliesAddon({
    isPackaged: app.isPackaged,
    logger: console,
  });
  return fontFamiliesAddon;
}

// The renderer publishes the Settings chord, default or customized, with the
// app menu; the menu-bar Settings row shows the same one.
applicationMenuProvider.subscribe(({ items }) => {
  const settingsAccelerator = items.find(({ id }) => id === "go-settings")?.accelerator;
  if (settingsAccelerator === statusTrayContent.settingsAccelerator) return;
  statusTrayContent = { ...statusTrayContent, settingsAccelerator };
  statusTray?.update(statusTrayContent);
});

// macOS draws the menu-bar item in its own helper process, whose main thread
// is otherwise idle, so hovering the menu never waits on Main. A checkout
// without the built helper, and every other platform, uses Electron's Tray, as
// does macOS once the helper is lost, until the menu-bar item is next turned on.
function createStatusTrayHost(toolTip: string, reinstall: () => void): StatusTrayHost {
  let drawnByHelper = operatingSystem() === "macos" && statusMenu.hostAvailable();
  const electronHost = () =>
    electronStatusTrayHost({
      buildMenu: (template) => Menu.buildFromTemplate(template),
      createTray: () =>
        new Tray(
          createCommaStatusTrayIcon({
            iconPath: resolveStatusTrayIconPath(),
            nativeImage,
            platform: process.platform,
            // Windows' small-icon size: 16 pixels at 100% scale.
            trayIconSize: Math.round(16 * screen.getPrimaryDisplay().scaleFactor),
          })
        ),
      toolTip,
    });
  const host = drawnByHelper
    ? fallbackStatusTrayHost({
        createFallback: () => {
          log.warn("The menu-bar helper was lost; Electron draws the menu-bar item.");
          drawnByHelper = false;
          return electronHost();
        },
        createPrimary: (onLost) =>
          helperStatusTrayHost({
            helper: statusMenu,
            iconPath: resolveStatusTrayIconPath(),
            onLost,
            onQuit: () => app.quit(),
            toolTip,
          }),
        reinstall,
      })
    : electronHost();
  return {
    ...host,
    // Every argument goes on: the menu-open action too.
    setMenu(...menu) {
      recordElectronE2eStatusTrayMenu(
        e2eHooks,
        drawnByHelper ? "menu-bar-helper" : "electron",
        menu[0]
      );
      host.setMenu(...menu);
    },
  };
}

function installStatusTray() {
  if (statusTray) return;
  const installedTray = createCommaStatusTray({
    clock: mainClock,
    content: statusTrayContent,
    createHost: createStatusTrayHost,
    locale: electronMainLocale,
    onOpenMainApp: requestOpenMainApp,
    onCheckForUpdates: () =>
      requestOpenMainAppRoute("/settings?category=about&check=updates"),
    onOpenSettings: openStatusTraySettings,
    onOpenTask: (task) => requestOpenMainAppRoute(statusTrayTaskRoute(task)),
    onOpenTasks: () => requestOpenMainAppRoute("/tasks"),
    onOpenUsageSettings: () => requestOpenMainAppRoute(billingSettingsRouteFromMenuBar),
    onMenuOpened: () => appContext?.statusTrayUsageOpened(),
    onPointToAsk: startPointToAsk,
    onQuickChat: () => appContext?.startQuickChat(),
    onQuickCua: () => appContext?.startQuickCua(),
    onRefreshUsage: () => appContext?.refreshStatusTrayUsage(),
    productName: releaseConfig.productName,
    version: displayVersion,
  });
  statusTray = installedTray;
  activateElectronE2eStatusTraySettings(e2eHooks, openStatusTraySettings);
  void activateElectronE2eStatusTrayOpenMainAfterRelease(e2eHooks, () => {
    if (closingMainServices || statusTray !== installedTray) return;
    requestOpenMainApp();
  }).catch((error: unknown) => {
    log.error(`status tray Open Comma e2e hook failed: ${errorMessage(error)}`);
  });
}

function openStatusTraySettings() {
  void openMainAppRoute("/settings").catch((error: unknown) => {
    log.error(`settings open failed: ${errorMessage(error)}`);
  });
}

// A signed-in account that has not finished the onboarding on this Mac meets
// it before the product. At launch the main window loads hidden (its renderer
// presents the onboarding window); signed in just now, the main window steps
// aside as the onboarding window opens. Either way it shows once that window
// has closed, however it closed.
const mainWindowOnboardingHold = new MainWindowOnboardingHold({
  clock: mainClock,
  bringOnboardingForward: () => onboardingWindow.mainWindowFocused(),
  hideMainWindow: () => {
    if (primaryWindow && !primaryWindow.isDestroyed() && primaryWindow.isVisible()) {
      primaryWindow.hide();
    }
  },
  logger: log,
  onboardingOpen: () => onboardingWindow.window().open,
  showMainWindow: () => requestOpenMainApp(),
  graceMs: 5_000,
  timeoutMs: 20_000,
});

async function onboardingPendingAtLaunch(context: ElectronMainContext) {
  const { clientSettings } = await context.appPreferences.state();
  return onboardingHoldsMainWindow({
    completedUserIds: clientSettings?.onboardingCompletedUserIds ?? [],
    operatingSystem: operatingSystem(),
    session: context.session.state(),
  });
}

function requestOpenMainApp() {
  if (!mainWindowInteractionsEnabled) return;
  // While the first-launch onboarding holds the main window, opening Comma
  // (the Dock, the shortcut, the status item) brings the onboarding forward,
  // or shows the main window when no onboarding window is open.
  if (mainWindowOnboardingHold.openRequested()) return;
  void openMainApp().catch((error: unknown) => {
    log.error(`main window open failed: ${errorMessage(error)}`);
  });
}

function requestOpenMainAppRoute(route: string) {
  if (!mainWindowInteractionsEnabled) return;
  void openMainAppRoute(route).catch((error: unknown) => {
    log.error(`main window route open failed: ${errorMessage(error)}`);
  });
}

function requestOpenBillingSettings(value: string) {
  const billingReturn = parseBillingReturnUrl(value, releaseConfig.urlScheme);
  if (!billingReturn) return false;
  pendingBillingReturn = billingReturn;
  if (mainWindowInteractionsEnabled) {
    void openBillingSettings().catch((error: unknown) => {
      log.error(`billing return open failed: ${errorMessage(error)}`);
    });
  }
  return true;
}

function requestOpenMiniAppLink(value: string) {
  const route = miniAppLinkRoute(value, releaseConfig.urlScheme);
  if (!route) return false;
  if (mainWindowInteractionsEnabled) requestOpenMainAppRoute(route);
  else pendingMiniAppLink = route;
  return true;
}

function requestOpenTaskLink(value: string) {
  const route = taskLinkRoute(value, releaseConfig.urlScheme);
  if (!route) return false;
  if (mainWindowInteractionsEnabled) requestOpenMainAppRoute(route);
  else pendingTaskLink = route;
  return true;
}

function requestOpenLauncherLink(value: string) {
  const route = launcherLinkRoute(value, releaseConfig.urlScheme);
  if (!route) return false;
  if (mainWindowInteractionsEnabled) requestOpenMainAppRoute(route);
  else pendingLauncherLink = route;
  return true;
}

function requestOpenChannelSettings(value: string) {
  if (!isChannelReturnUrl(value, releaseConfig.urlScheme)) return false;
  pendingChannelReturn = channelSettingsRoute;
  if (mainWindowInteractionsEnabled) {
    void openBillingSettings(pendingChannelReturn)
      .then(() => {
        pendingChannelReturn = undefined;
      })
      .catch((error: unknown) => {
        log.error(`Channel return open failed: ${errorMessage(error)}`);
      });
  }
  return true;
}

async function openBillingSettings(routeOverride?: string) {
  await openMainApp();
  const window = primaryWindow;
  if (!window || window.isDestroyed()) {
    throw new Error("The main window is unavailable for the settings return.");
  }
  const rendererURL = e2eHooks.rendererUrl ?? appRendererUrl();
  const route =
    routeOverride ??
    (pendingBillingReturn
      ? billingSettingsRouteForReturn(pendingBillingReturn.status)
      : billingSettingsRoute);
  await window.loadURL(withHashRoute(rendererURL, route));
  pendingBillingReturn = undefined;
  window.show();
  window.focus();
}

function handleMiniAppRunUrl(url: string): boolean {
  return dispatchMiniAppRunLink(
    url,
    allowedRendererOrigins(forgeRendererURL()),
    requestOpenMainAppRoute,
    () =>
      dialog.showErrorBox(
        messages.mini_app_unavailable_title(),
        messages.mini_apps_load_failed()
      )
  );
}

async function openExternalOrMiniApp(url: string): Promise<void> {
  if (!handleMiniAppRunUrl(url)) await shell.openExternal(url);
}

/** Opens the main window, then moves its router in place (a hash change). */
async function openMainAppRoute(route: string) {
  await openMainApp();
  const window = primaryWindow;
  if (!window || window.isDestroyed()) {
    throw new Error("The main window is unavailable for navigation.");
  }
  if (window.webContents.isLoadingMainFrame()) {
    await once(window.webContents, "did-finish-load", {
      signal: clockTimeoutSignal(realMainClock, 15_000),
    });
  }
  const rendererURL = e2eHooks.rendererUrl ?? appRendererUrl();
  await window.loadURL(withHashRoute(rendererURL, route));
}

async function openMainApp(route?: string) {
  if (closingMainServices) {
    throw new Error("The main window is unavailable while Main is closing.");
  }
  if (!showTestWindowsInactive) app.focus({ steal: true });
  await openOrCreateMainWindow({
    activate: !showTestWindowsInactive,
    createWindow: async () => {
      if (!appContext) {
        throw new Error("The main window is unavailable before Main is ready.");
      }
      await createWindow({
        ...(route ? { route } : {}),
        surfaces: appContext.surfaces,
        webContentsRegistry: appContext.webContentsRegistry,
      });
    },
    window: primaryWindow,
  });
}

async function setStatusTrayVisible(visible: boolean) {
  statusTrayVisibleRequested = visible;
  reconcileStatusTrayVisibility();
  if (!visible) await recordElectronE2eMenuBarHidden(e2eHooks);
}

function reconcileStatusTrayVisibility() {
  if (statusTrayInteractionsEnabled && statusTrayVisibleRequested) {
    installStatusTray();
    return;
  }
  statusTray?.destroy();
  statusTray = undefined;
}

function enableStatusTrayInteractions() {
  statusTrayInteractionsEnabled = true;
  reconcileStatusTrayVisibility();
}

function suspendStatusTrayInteractions() {
  statusTrayInteractionsEnabled = false;
  reconcileStatusTrayVisibility();
}

function resetStatusTrayInteractions() {
  suspendStatusTrayInteractions();
  statusTrayVisibleRequested = false;
}

async function setDockVisible(visible: boolean) {
  if (!visible) await awaitElectronE2eDockUpdateRelease(e2eHooks);
  if (process.platform !== "darwin" || !app.dock) return;
  await applyCommaDockVisibility({
    dock: app.dock,
    visible,
  });
}

function operatingSystem() {
  return e2eHooks.operatingSystem ?? getOperatingSystem();
}

function readLaunchAtLogin(): LaunchAtLoginReadback {
  const os = operatingSystem();
  if (e2eLaunchAtLoginStatus) {
    const status =
      e2eLaunchAtLoginStatus === "requires-approval" &&
      e2eHooks.launchAtLoginApprovedMarkerFilePath &&
      existsSync(e2eHooks.launchAtLoginApprovedMarkerFilePath)
        ? "enabled"
        : e2eLaunchAtLoginStatus;
    return resolveLaunchAtLoginReadback(os, {
      openAtLogin: status === "enabled",
      status,
    });
  }
  if (os !== "macos" && os !== "windows") return { enabled: false };
  return resolveLaunchAtLoginReadback(os, app.getLoginItemSettings());
}

// Whether the OS will show Comma's notifications. macOS answers through its
// authorization status (an in-process query, so it is Comma's own status, not a
// helper's); elsewhere support itself is the only thing the platform reports.
const notificationAuthorization = loadNotificationAuthorizationAddon({
  isPackaged: app.isPackaged,
  logger: log,
});

/**
 * Browser tabs sign in with a passkey from a phone over Bluetooth on macOS.
 * E2E runs use a test phone instead of Bluetooth, and no phone otherwise, so a
 * test never shows the macOS Bluetooth prompt.
 */
function createHybridPasskeys() {
  if (e2eHooks.cablePhoneOrigin) {
    return new HybridPasskeys({
      clock: mainClock,
      scanner: createElectronE2eCableScanner(e2eHooks.cablePhoneOrigin),
      tunnelOrigin: e2eHooks.cablePhoneOrigin,
    });
  }
  if (process.env.NODE_ENV === "test" || process.platform !== "darwin")
    return undefined;
  const scanner = loadCableScannerAddon({ isPackaged: app.isPackaged, logger: log });
  return scanner.loaded
    ? new HybridPasskeys({
        clock: mainClock,
        logger: log,
        scanner,
        resolveProxy: (url) => session.defaultSession.resolveProxy(url),
      })
    : undefined;
}

// The Quick Chat and meeting capture helpers are bare executables inside the
// bundle, so macOS asks for and keeps their microphone grant under Comma's.
function macMicrophoneStatus(): LocationAuthorizationStatus {
  switch (systemPreferences.getMediaAccessStatus("microphone")) {
    case "granted":
      return "authorized";
    case "not-determined":
      return "notDetermined";
    case "denied":
      return "denied";
    case "restricted":
      return "restricted";
    default:
      return "unavailable";
  }
}

const macMicrophoneAuthorizer: SystemPermissionAuthorizer = {
  status: async () => macMicrophoneStatus(),
  request: async () => {
    await systemPreferences.askForMediaAccess("microphone").catch(() => false);
    return macMicrophoneStatus();
  },
};

async function readSystemNotificationsStatus(): Promise<SystemNotificationsStatus> {
  if (e2eHooks.systemNotificationsStatus) return e2eHooks.systemNotificationsStatus;
  if (!Notification.isSupported()) return "unsupported";
  if (operatingSystem() !== "macos") return "available";
  return systemNotificationsStatusFromAuthorization(
    await notificationAuthorization.authorizationStatus()
  );
}

// Whether the OS will take a banner right now. macOS decides per bundle and
// asks the user once: the prompt appears while the status is undecided, so the
// question is put before the first banner instead of left to Electron, whose
// presenter fires the same request but posts without awaiting the answer —
// that banner races the prompt, is refused (UNErrorDomain 1) and is lost.
// The preferences' request capability asks through here too, then reads back.
async function authorizeSystemNotifications(): Promise<boolean> {
  if (e2eHooks.systemNotificationsStatus) {
    return e2eHooks.systemNotificationsStatus === "available";
  }
  if (!Notification.isSupported()) return false;
  if (operatingSystem() !== "macos") return true;
  const status = await notificationAuthorization.requestAuthorization();
  switch (status) {
    case "authorized":
    case "provisional":
      return true;
    case "denied":
      return false;
    case "notDetermined":
      // The OS declined to even ask. It does that for a bundle it cannot pin
      // down — a from-source Electron.app shares `com.github.Electron` with
      // every other checkout, an unsigned package shares its id with the
      // installed app — and would refuse the banner the same way.
      log.warn(
        "[notification-authorization] the OS left the authorization request undecided without prompting; this build cannot post notifications — run the packaged, signed Comma"
      );
      return false;
    case "unavailable":
      // Nothing to ask through (unbuilt addon, no bundle): let Electron try
      // and report through its own failed event as before.
      return true;
  }
}

async function setLaunchAtLogin(enabled: boolean): Promise<LaunchAtLoginReadback> {
  const os = operatingSystem();
  if (e2eHooks.launchAtLoginStatus) {
    e2eLaunchAtLoginStatus = enabled ? e2eHooks.launchAtLoginStatus : "not-registered";
    if (enabled) {
      await recordElectronE2eLaunchAtLoginRegistered(e2eHooks);
    } else {
      await clearElectronE2eLaunchAtLoginRegistered(e2eHooks);
      await recordElectronE2eLaunchAtLoginDisabled(e2eHooks);
    }
  } else if (os === "macos" || os === "windows") {
    app.setLoginItemSettings({ openAtLogin: enabled });
  }
  return readLaunchAtLogin();
}

async function createWindow({
  bounds,
  id = mainWindowIdentity.id,
  route = "/",
  surfaces,
  webContentsRegistry,
}: {
  bounds?: { x: number; y: number; width: number; height: number } | undefined;
  id?: string | undefined;
  route?: string | undefined;
  surfaces: NativeSurfaceService;
  webContentsRegistry: WebContentsRegistry;
}) {
  const rendererURL = e2eHooks.rendererUrl ?? appRendererUrl();
  const isPrimaryMainWindow = id === mainWindowIdentity.id && !bounds;
  const savedMainWindowSize = isPrimaryMainWindow
    ? loadMainWindowSize(mainWindowSizeFilePath(), primaryWorkAreaSize())
    : undefined;
  const mainWindow = new BrowserWindow(
    createMainWindowOptions({
      bounds,
      darkMode: opaqueWindowBackgrounds.darkMode,
      iconPath: resolveWindowIconPath(),
      preloadPath: join(__dirname, "preload.js"),
      productName: releaseConfig.productName,
      // The default size fits the display, as a restored one does: the system
      // has no smaller window to make of it as the window shows.
      size: isPrimaryMainWindow
        ? (savedMainWindowSize ??
          clampMainWindowSize(DEFAULT_MAIN_WINDOW_SIZE, primaryWorkAreaSize()))
        : undefined,
      windowId: id,
      windowRole: mainWindowIdentity.role,
    })
  );
  // A main window over a system material stays clear (window-options.ts).
  if (mainWindowMaterial() === null) opaqueWindowBackgrounds.track(mainWindow);
  // A maximize or system zoom that lands before the first paint leaves the
  // renderer at the creation size. Re-check after sizing settles, without
  // changing the native size while the user is still dragging an edge.
  installWindowViewportSync(mainWindow, { clock: mainClock, log });
  // The side panel's remote screen fills the screen from the page (HTML full screen).
  keepFullScreenInStep(mainWindow);
  // macOS and Windows report the end of a user resize; the renderer only ever
  // sees a `resize` stream that stops, which cannot tell a released window edge
  // from a pause with the button still down. The shell settles layouts the drag
  // left mid-transition on this, and falls back to its own quiet-period timer
  // where the platform never sends it.
  mainWindow.on("resized", () => {
    if (mainWindow.isDestroyed()) return;
    const [width, height] = mainWindow.getContentSize();
    appContext?.nativeEventBus.emit(
      surfacesWindowResizeSettledEvent,
      { height, width },
      { target: { type: "window", windowId: id } }
    );
  });
  // macOS hides the traffic lights in full screen; the window bar gives their
  // slot back while it lasts.
  const publishFullScreen = () => {
    if (mainWindow.isDestroyed()) return;
    appContext?.nativeEventBus.emit(
      surfacesWindowFullScreenChangedEvent,
      { fullScreen: mainWindow.isFullScreen() },
      { target: { type: "window", windowId: id } }
    );
  };
  mainWindow.on("enter-full-screen", publishFullScreen);
  mainWindow.on("leave-full-screen", publishFullScreen);
  // Windows' window bar shows restore on its own maximize button while the
  // window fills the screen.
  const publishMaximized = () => {
    if (mainWindow.isDestroyed()) return;
    appContext?.nativeEventBus.emit(
      surfacesWindowMaximizedChangedEvent,
      { maximized: mainWindow.isMaximized() },
      { target: { type: "window", windowId: id } }
    );
  };
  mainWindow.on("maximize", publishMaximized);
  mainWindow.on("unmaximize", publishMaximized);
  if (id === mainWindowIdentity.id) {
    primaryWindow = mainWindow;
    if (isPrimaryMainWindow) {
      // Tracking starts from the size the window shows at, after the system laid it out.
      mainWindow.once("show", () => {
        if (!mainWindow.isDestroyed() && primaryWindow === mainWindow)
          attachPrimaryWindowSizeTracker(mainWindow, savedMainWindowSize);
      });
      if (savedMainWindowSize?.maximized) {
        mainWindow.once("show", () => {
          if (!mainWindow.isDestroyed()) mainWindow.maximize();
        });
      }
    }
    bindRecorderClientVisibility(
      mainWindow,
      (visible) => appContext?.meetingRecorder.setClientVisible(visible),
      () => primaryWindow === mainWindow
    );
    mainWindow.on("closed", () => {
      if (primaryWindow === mainWindow) primaryWindow = undefined;
    });
    // Activating Comma lands on this window; an open onboarding moves back above it.
    mainWindow.on("focus", () => onboardingWindow.mainWindowFocused());
  }

  let binding: ManagedWindowBinding | undefined;
  await configureManagedWindow({
    browserWindow: mainWindow,
    failureLabel: "main window",
    id,
    installWindowSecurity: () => {
      installWindowSecurity({
        handleAppLink: handleMiniAppRunUrl,
        allowedNavigationOrigins: allowedRendererOrigins(forgeRendererURL()),
        childWindowOptions: (details) =>
          screenWindows.options(details, mainWindow.getBounds()),
        logger: log,
        webContents: mainWindow.webContents,
      });
      mainWindow.webContents.on("did-create-window", (child, { frameName }) => {
        if (frameName.startsWith(screenWindowNamePrefix))
          screenWindows.adopt(mainWindow.webContents, child, frameName);
      });
    },
    loadUrl: route === "/" ? rendererURL : withHashRoute(rendererURL, route),
    logger: log,
    route,
    role: mainWindowIdentity.role,
    // Held for the first-launch onboarding: it shows once that has closed.
    showOnReady: !mainWindowOnboardingHold.held,
    showInactiveOnReady: showTestWindowsInactive,
    surfaces,
    webContentsRegistry,
    onBound: (bound) => {
      binding = bound;
    },
  });
  if (binding && id === mainWindowIdentity.id && route === "/" && !e2eHooks.rendererUrl)
    primaryWindowLaunch = {
      window: mainWindow,
      binding,
      bounds: mainWindow.getBounds(),
      maximized: mainWindow.isMaximized(),
    };
  // What it is once it shows: a window larger than the display is maximized then.
  mainWindow.once("show", () => {
    const launch = primaryWindowLaunch;
    if (launch?.window !== mainWindow || mainWindow.isDestroyed()) return;
    launch.bounds = mainWindow.getBounds();
    launch.maximized = mainWindow.isMaximized();
  });

  return mainWindow;
}

// The first-launch onboarding, presented by the main window's renderer as one
// full-screen window over the display that holds the main window.
// One per start of Main's services: a reset ends it with its window and starts another.
let onboardingWindow = createOnboardingWindowPresenter();

function createOnboardingWindowPresenter() {
  return new OnboardingWindowPresenter({
    activate: !showTestWindowsInactive,
    // AppKit takes key status from every window of an app that resigns active.
    appActive: () => BrowserWindow.getFocusedWindow() !== null,
    admittedUserId: () => getCurrentNativeSessionAdmission().principalUserId,
    createWindow: createOnboardingWindow,
    displayMatching: (bounds) => screen.getDisplayMatching(bounds),
    focusMainWindow: requestOpenMainApp,
    logger: log,
    mainWindow: () =>
      primaryWindow && !primaryWindow.isDestroyed() ? primaryWindow : undefined,
    onAppActiveChanged: (listener) => {
      if (process.platform !== "darwin") return followWindowFocus(listener);
      const becameActive = () => listener(true);
      const resignedActive = () => listener(false);
      app.on("did-become-active", becameActive);
      app.on("did-resign-active", resignedActive);
      return () => {
        app.removeListener("did-become-active", becameActive);
        app.removeListener("did-resign-active", resignedActive);
      };
    },
    onDisplaysChanged: (listener) => {
      screen.on("display-added", listener);
      screen.on("display-removed", listener);
      screen.on("display-metrics-changed", listener);
      return () => {
        screen.removeListener("display-added", listener);
        screen.removeListener("display-removed", listener);
        screen.removeListener("display-metrics-changed", listener);
      };
    },
    onHandoff: (handoff) => {
      appContext?.nativeEventBus.emit(onboardingHandoffEvent, handoff);
    },
    onWindowChanged: (state) => {
      appContext?.nativeEventBus.emit(onboardingWindowChangedEvent, state);
      // The onboarding's last step teaches the Open Comma shortcut: while it is
      // open the keys reach its page.
      if (!openCommaShortcut.setSuspended(state.open)) {
        log.warn("the Open Comma shortcut was taken during the onboarding");
      }
      // The onboarding comes before the product; once it is over, finished or
      // closed, the product comes up.
      if (state.open) mainWindowOnboardingHold.onboardingOpened();
      else mainWindowOnboardingHold.release();
    },
    outputVolume: () => readMacOutputVolume(),
    preferences: {
      state: () => readyAppContext().appPreferences.state(),
      update: (patch) => readyAppContext().appPreferences.update(patch),
    },
  });
}

/**
 * Comma is the active app while one of its windows has focus (Electron reports
 * app activation only on macOS). Focus moving between Comma's own windows blurs
 * one before it focuses the other, so the answer is read once both happened.
 */
function followWindowFocus(listener: (active: boolean) => void) {
  let active = BrowserWindow.getFocusedWindow() !== null;
  let pending: NodeJS.Immediate | undefined;
  const changed = () => {
    pending ??= setImmediate(() => {
      pending = undefined;
      const now = BrowserWindow.getFocusedWindow() !== null;
      if (now === active) return;
      active = now;
      listener(now);
    });
  };
  app.on("browser-window-focus", changed);
  app.on("browser-window-blur", changed);
  return () => {
    app.removeListener("browser-window-focus", changed);
    app.removeListener("browser-window-blur", changed);
    if (pending) clearImmediate(pending);
  };
}

function createOnboardingWindow(bounds: WindowBounds) {
  const { surfaces, webContentsRegistry } = readyAppContext();
  const window = new BrowserWindow(
    createOnboardingWindowOptions({
      bounds,
      locale: electronMainLocale,
      preloadPath: join(__dirname, "preload.js"),
      productName: releaseConfig.productName,
      windowId: onboardingWindowIdentity.id,
      windowRole: onboardingWindowIdentity.role,
    })
  );
  // The shared document title names the app; this window keeps its own name
  // for the Window menu and VoiceOver.
  window.on("page-title-updated", (event) => event.preventDefault());
  return {
    load: () =>
      configureManagedWindow({
        browserWindow: window,
        failureLabel: "onboarding window",
        id: onboardingWindowIdentity.id,
        installWindowSecurity: () =>
          installWindowSecurity({
            handleAppLink: handleMiniAppRunUrl,
            allowedNavigationOrigins: allowedRendererOrigins(forgeRendererURL()),
            logger: log,
            webContents: window.webContents,
          }),
        loadUrl: withHashRoute(
          e2eHooks.rendererUrl ?? appRendererUrl(),
          onboardingWindowRoute
        ),
        logger: log,
        role: onboardingWindowIdentity.role,
        route: onboardingWindowRoute,
        showInactiveOnReady: showTestWindowsInactive,
        surfaces,
        webContentsRegistry,
      }),
    window,
  };
}

function readyAppContext() {
  if (closingMainServices || !appContext) {
    throw new Error("The onboarding window is unavailable while Main is not running.");
  }
  return appContext;
}

type LegacyIpcDeps = {
  senderPolicy: ReturnType<typeof createSenderPolicy>;
  /** The running services' registry: a reset starts new ones. */
  webContentsRegistry: () => WebContentsRegistry | undefined;
};

function registerLegacyIpc(deps: LegacyIpcDeps) {
  ipcMain.handle("comma:connector:status", (event) => {
    requireLegacyMainWindowSender(event, "comma:connector:status", deps);
    return connector.status();
  });
  ipcMain.handle("comma:connector:configure", (event, config) => {
    requireLegacyMainWindowSender(event, "comma:connector:configure", deps);
    return connector.configure(config as ConnectorConfig);
  });
  ipcMain.handle("comma:connector:start", (event, config) => {
    requireLegacyMainWindowSender(event, "comma:connector:start", deps);
    return connector.start(config as ConnectorConfig | undefined);
  });
  ipcMain.handle("comma:connector:stop", (event) => {
    requireLegacyMainWindowSender(event, "comma:connector:stop", deps);
    return connector.stop();
  });
  ipcMain.handle("comma:connector:restart", (event, config) => {
    requireLegacyMainWindowSender(event, "comma:connector:restart", deps);
    return connector.restart(config as ConnectorConfig | undefined);
  });
  ipcMain.handle("comma:connector:uninstall", (event) => {
    requireLegacyMainWindowSender(event, "comma:connector:uninstall", deps);
    return connector.uninstall();
  });
}

function requireLegacyMainWindowSender(
  event: unknown,
  channel: string,
  { senderPolicy, webContentsRegistry }: LegacyIpcDeps
) {
  const caller = webContentsRegistry()?.resolveCallerContext(event);
  const allowed =
    caller?.role === "main-window" && senderPolicy.allow({ caller, channel, event });

  if (!allowed) {
    log.warn("Legacy IPC sender rejected.", { caller, channel });
    throw new Error("Legacy IPC sender is not allowed.");
  }
}

const proactivePreviewIdentity = {
  id: "win_proactive_preview",
  role: "proactive-preview-window",
} as const;
const proactivePreviewRoute = "/proactive-preview";

/**
 * The memory-only preview of a silent PRD (proactivity/preview-window.ts): its own in-memory partition, serving the
 * renderer's assets only, a network that reaches nothing but the renderer, and the native bridge for its draft.
 */
function createProactivePreviewWindow(onClosed: () => void) {
  const devServerUrl = forgeRendererURL();
  const loadUrl = withHashRoute(
    e2eHooks.rendererUrl ?? appRendererUrl(),
    proactivePreviewRoute
  );
  const previewWindow = new ProactivePreviewWindow({
    preloadPath: join(__dirname, "preload.js"),
    loadUrl,
    allowedOrigins: allowedRendererOrigins(devServerUrl),
    createWindow: (webPreferences) => {
      // On the app's ground from the first frame, and with it when the theme changes.
      const window = new BrowserWindow(
        createProactivePreviewWindowOptions({
          darkMode: opaqueWindowBackgrounds.darkMode,
          webPreferences,
        })
      );
      opaqueWindowBackgrounds.track(window);
      return window;
    },
    sessionOf: (partition) => {
      const previewSession = session.fromPartition(partition);
      registerPreviewRendererProtocol(previewSession.protocol, devServerUrl);
      return previewSession;
    },
    load: async (window) => {
      const { surfaces, webContentsRegistry } = readyAppContext();
      await configureManagedWindow({
        browserWindow: window,
        id: proactivePreviewIdentity.id,
        role: proactivePreviewIdentity.role,
        route: proactivePreviewRoute,
        loadUrl,
        failureLabel: "proactive preview",
        logger: log,
        installWindowSecurity: () =>
          installWindowSecurity({
            handleAppLink: () => false,
            allowedNavigationOrigins: allowedRendererOrigins(devServerUrl),
            logger: log,
            webContents: window.webContents,
          }),
        surfaces,
        webContentsRegistry,
      });
    },
    onClosed,
    onRefused: () => log.info("The draft preview refused a request off the app."),
  });
  return {
    open: () => {
      void previewWindow.open().catch((error: unknown) => {
        log.warn(`The draft preview could not open: ${String(error)}`);
      });
    },
    close: () => previewWindow.close(),
  };
}

function registerNativeEventSources() {
  notch.onEvent((event) => {
    appContext?.nativeEventBus.emit(notchHostEvent, event);
  });
}

function ensureMeetingRecorderWindow() {
  if (closingMainServices || !appContext)
    throw new Error("Recorder window is unavailable.");
  meetingRecorderWindow ??= new MeetingRecorderWindow({
    clock: mainClock,
    preloadPath: join(__dirname, "preload.js"),
    url: withHashRoute(e2eHooks.rendererUrl ?? appRendererUrl(), "/meeting-recorder"),
    surfaces: appContext.surfaces,
    registry: appContext.webContentsRegistry,
    secure: (window) =>
      installWindowSecurity({
        handleAppLink: handleMiniAppRunUrl,
        allowedNavigationOrigins: allowedRendererOrigins(forgeRendererURL()),
        logger: log,
        webContents: window.webContents,
      }),
    logger: log,
  });
  return meetingRecorderWindow;
}

const openCommaShortcut = new OpenCommaShortcut(globalShortcut, requestOpenMainApp);
// Quick Chat set to a chord: it listens as after the menu-bar row.
const quickChatShortcut = new OpenCommaShortcut(globalShortcut, () => {
  appContext?.startQuickChat();
});
// Quick CUA's chord (⌥Space), held while it can run (macOS). Held already, by another app or by Quick Chat's own
// chord, Quick CUA keeps only its menu-bar row.
const quickCuaShortcut = new OpenCommaShortcut(globalShortcut, () => {
  appContext?.startQuickCua();
});
let quickCuaAvailable = false;
function followQuickCuaShortcut(
  available: boolean,
  shortcut: GlobalShortcutBinding,
  allowUnavailable = true
) {
  quickCuaAvailable = available;
  const wanted = available ? shortcut : null;
  try {
    quickCuaShortcut.set(wanted);
    return {
      status: wanted ? ("registered" as const) : ("unset" as const),
      accelerator: shortcutAccelerator(wanted),
    };
  } catch (error) {
    if (!allowUnavailable) throw error;
    quickCuaShortcut.set(null);
    return { status: "unavailable" as const, accelerator: undefined };
  }
}
function startPointToAsk() {
  if (closingMainServices || !appContext?.pointToAsk?.enabled) return;
  appContext.pointToAsk.startPicking();
}
let pickerWindow: BrowserWindow | undefined;
let cancelPicker: (() => void) | undefined;
let pickerFocusGuard: ReturnType<typeof createPickerFocusGuard> | undefined;
function ensurePickerWindow() {
  if (pickerWindow) return pickerWindow;
  const { surfaces, webContentsRegistry } = appContext!;
  const display = screen.getDisplayNearestPoint(screen.getCursorScreenPoint());
  const id = "point-to-ask";
  const win = new BrowserWindow({
    ...display.bounds,
    type: "panel",
    show: false,
    frame: false,
    transparent: true,
    skipTaskbar: true,
    resizable: false,
    hasShadow: false,
    enableLargerThanScreen: true,
    webPreferences: {
      preload: join(__dirname, "preload.js"),
      sandbox: true,
      contextIsolation: true,
      nodeIntegration: false,
      additionalArguments: createRendererWindowIdentityArguments({
        windowId: id,
        windowRole: id,
      }),
    },
  });
  win.setAlwaysOnTop(true, "floating");
  win.setVisibleOnAllWorkspaces(true, {
    skipTransformProcessType: true,
    visibleOnFullScreen: true,
  });
  pickerWindow = win;
  const focusGuard = (pickerFocusGuard = createPickerFocusGuard(win));
  const lock = () => cancelPicker?.();
  powerMonitor.on("lock-screen", lock);
  const dispose = () => {
    if (pickerWindow !== win) return;
    powerMonitor.removeListener("lock-screen", lock);
    pickerWindow = pickerFocusGuard = undefined;
    focusGuard.end();
    cancelPicker?.();
    if (!win.isDestroyed()) win.destroy();
  };
  win.once("closed", dispose);
  win.webContents.once("render-process-gone", dispose);
  win.once("unresponsive", dispose);
  win.on("focus", focusGuard.onFocus);
  win.webContents.on("focus", focusGuard.onFocus);
  win.on("blur", focusGuard.onBlur);
  win.webContents.on("blur", focusGuard.onBlur);
  void configureManagedWindow({
    browserWindow: win,
    id,
    role: id,
    route: "/" + id,
    showOnReady: false,
    surfaces,
    webContentsRegistry,
    failureLabel: id,
    logger: log,
    loadUrl: withHashRoute(e2eHooks.rendererUrl ?? appRendererUrl(), "/" + id),
    installWindowSecurity: () =>
      installWindowSecurity({
        handleAppLink: handleMiniAppRunUrl,
        allowedNavigationOrigins: allowedRendererOrigins(forgeRendererURL()),
        logger: log,
        webContents: win.webContents,
      }),
  }).catch(dispose);
  return win;
}

function openPointToAskWindow(
  cancel: () => void,
  onBlur?: () => void
): PointToAskWindow {
  const win = ensurePickerWindow();
  const cursor = screen.getCursorScreenPoint();
  let display = screen.getDisplayNearestPoint(cursor);
  cancelPicker = cancel;
  pickerFocusGuard?.begin(onBlur);
  win.setBounds(display.bounds);
  win.setIgnoreMouseEvents(false);
  let origin = win.getBounds();
  const stop = mainClock.setTimer(15000, cancel);
  let escape = false;
  let anchored = false;
  const focus = () => {
    win.focus();
    pickerFocusGuard?.markFocused();
  };
  const releaseEscape = () => {
    if (escape) globalShortcut.unregister("Escape");
    escape = false;
  };
  return {
    originX: origin.x,
    originY: origin.y,
    cursor: { x: cursor.x, y: cursor.y },
    moveToPoint(x, y) {
      const nextDisplay = screen.getDisplayNearestPoint({ x, y });
      if (nextDisplay.id !== display.id) {
        display = nextDisplay;
        win.setBounds(display.bounds);
        origin = win.getBounds();
      }
      return { originX: origin.x, originY: origin.y };
    },
    anchor(target) {
      // Reserve space for four lines plus the same shadow as the expanded panel.
      const yOffset = target.y - origin.y < 40 ? 0 : 38;
      const region = { ...target, y: target.y - yOffset, h: target.h + 38 };
      const { x, y } = computeAnchoredBounds(region, display.workArea, 64 + 98 + 128);
      return { x: x - origin.x, y: y - origin.y };
    },
    show() {
      win.showInactive();
      // An inactive selection panel receives no key events until the first click.
      escape = globalShortcut.register("Escape", cancel);
      if (!escape) focus();
    },
    setInteractive(value) {
      stop();
      if ((!anchored && !value) || escape) {
        if (!value) anchored = true;
        focus();
      }
      releaseEscape();
      win.setIgnoreMouseEvents(!value, { forward: true });
    },
    paint(height, target) {
      stop();
      if (target)
        win.setBounds(computeAnchoredBounds(target, display.workArea, height));
      if (!win.isVisible()) win.show();
    },
    close() {
      cancelPicker = undefined;
      pickerFocusGuard?.end();
      releaseEscape();
      stop();
      if (!win.isDestroyed()) win.hide();
    },
  };
}
const pointToAskShortcut = new OpenCommaShortcut(globalShortcut, startPointToAsk);
app.on("will-quit", () => {
  openCommaShortcut.dispose();
  quickChatShortcut.dispose();
  quickCuaShortcut.dispose();
  pointToAskShortcut.dispose();
  statusMenu.dispose();
});
// Quitting needs no cleanup: the daemon restores sleep when this process's
// connection to it closes.
const lidSleepGuard = new LidSleepGuard({
  addon: e2eHooks.sleepGuardDirectory
    ? createElectronE2eSleepGuardAddon(e2eHooks.sleepGuardDirectory)
    : loadSleepGuardAddon({ isPackaged: app.isPackaged, logger: log }),
  appBundleId: releaseConfig.appBundleId,
});

async function createElectronMainContext() {
  // A reset may turn an e2e's test clock on or off (`testClock` is a start hook). A test clock in use stays, with the
  // timers set on it, so the modules that outlive a reset keep theirs; they read it through `mainClock` too.
  if (!e2eHooks.testClock) activeMainClock = realMainClock;
  else if (!(activeMainClock instanceof ManualMainClock))
    activeMainClock = new ManualMainClock();
  const rendererURL = e2eHooks.rendererUrl ?? appRendererUrl();
  const observabilityFileLocation = "userData/agent-observability/native-events.jsonl";
  const observabilityFilePath = join(
    app.getPath("userData"),
    "agent-observability",
    "native-events.jsonl"
  );

  const context = await createElectronMainServices({
    computerUse: connector,
    appPreferencesFilePath: join(app.getPath("userData"), "app-preferences.json"),
    appBundleId:
      operatingSystem() === "macos"
        ? runningMacAppBundleId(
            process.execPath,
            (path) => readFileSync(path, "utf8"),
            releaseConfig.appBundleId
          )
        : releaseConfig.appBundleId,
    // Main applies native effects and publishes from one preferences queue.
    followQuickCuaShortcut,
    appPreferencesPlatform: {
      setQuickControlComputerShortcut: (shortcut, options) =>
        followQuickCuaShortcut(
          quickCuaAvailable,
          shortcut,
          options?.allowUnavailable ?? false
        ).status,
      restoreQuickControlComputerShortcut: (shortcut, status) =>
        followQuickCuaShortcut(
          quickCuaAvailable,
          status === "registered" ? shortcut : null
        ),
      setOpenCommaShortcut: (shortcut) => openCommaShortcut.set(shortcut),
      setQuickChatShortcut: (shortcut) => quickChatShortcut.set(shortcut),
      authorizeSystemNotifications,
      ...(operatingSystem() === "macos"
        ? {
            locationAuthorization: {
              status: () => notificationAuthorization.locationAuthorizationStatus(),
              request: () => notificationAuthorization.requestLocationAuthorization(),
            },
            microphoneAuthorization: macMicrophoneAuthorizer,
          }
        : {}),
      getLaunchAtLogin: readLaunchAtLogin,
      getSystemNotificationsStatus: readSystemNotificationsStatus,
      setLaunchAtLogin,
      setShowInDock: setDockVisible,
      setShowInMenuBar: setStatusTrayVisible,
      getKeepAwakeWhenLidClosedStatus: () => lidSleepGuard.status(),
      setKeepAwakeWhenLidClosed: (enabled, options) =>
        lidSleepGuard.set(enabled, options),
      openLoginItemsSettings: () => lidSleepGuard.openLoginItemsSettings(),
      relaunch: () => {
        app.relaunch();
        app.quit();
      },
    },
    userActivity: {
      systemIdleSeconds: () => powerMonitor.getSystemIdleTime(),
      // Home banners come from the main window's open Home chat.
      mainWindowOpen: () => primaryWindow !== undefined && !primaryWindow.isDestroyed(),
    },
    decorateAppPreferencesProvider: (provider) =>
      decorateElectronE2eAppPreferencesProvider(e2eHooks, provider),
    pointToAsk:
      process.platform === "darwin" && process.env.NODE_ENV !== "test"
        ? {
            shortcut: pointToAskShortcut,
            prewarm: () => {
              if (appContext?.pointToAsk?.enabled && !closingMainServices)
                ensurePickerWindow();
            },
            destroyWindow: () => pickerWindow?.destroy(),
            pointer: () =>
              loadScreenPointerAddon(
                join(
                  app.isPackaged
                    ? process.resourcesPath
                    : join(app.getAppPath(), "dist"),
                  "native/macos/comma-screen-pointer.node"
                )
              ),
            openWindow: openPointToAskWindow,
            ensurePermissions: (pointer) => {
              if (!systemPreferences.isTrustedAccessibilityClient(true)) return false;
              if (systemPreferences.getMediaAccessStatus("screen") !== "granted") {
                const granted = pointer.requestScreenCaptureAccess?.() === true;
                if (!granted) {
                  void shell
                    .openExternal(
                      "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
                    )
                    .catch(() => undefined);
                }
                return granted;
              }
              return true;
            },
            openMain: (workspace) =>
              workspace
                ? requestOpenMainAppRoute(
                    "/?workspace=" + encodeURIComponent(workspace)
                  )
                : requestOpenMainApp(),
          }
        : undefined,
    onMeetingRecorderStateChanged: (state) => {
      meetingRecorderState = state;
      if (appContext && !closingMainServices)
        ensureMeetingRecorderWindow().update(state);
    },
    // A wake from sleep is the network event Main sees; otherwise continuation's 30 s backoff cap bounds recovery.
    onNetworkRecovered: (listener) => {
      powerMonitor.on("resume", listener);
      return () => powerMonitor.removeListener("resume", listener);
    },
    confirmHostMaintenance: async (input) => {
      const reset = input.dataPolicy === "reset";
      if (!input.force && !reset && input.action !== "uninstall") return true;
      const locale = { locale: electronMainLocale };
      const confirmation = input.force
        ? {
            message: messages.compute_maintenance_confirm_force_title,
            detail: messages.compute_maintenance_confirm_force_detail,
            action: messages.compute_maintenance_force_action,
          }
        : input.action === "uninstall"
          ? reset
            ? {
                message: messages.compute_maintenance_confirm_uninstall_reset_title,
                detail: messages.compute_maintenance_confirm_uninstall_reset_detail,
                action: messages.compute_maintenance_confirm_uninstall_reset_action,
              }
            : {
                message: messages.compute_sandbox_uninstall_title,
                detail: messages.compute_maintenance_confirm_uninstall_detail,
                action: messages.compute_sandbox_uninstall_confirm_action,
              }
          : {
              message: messages.compute_maintenance_confirm_reset_title,
              detail: messages.compute_maintenance_confirm_reset_detail,
              action: messages.compute_maintenance_confirm_reset_action,
            };
      const result = await dialog.showMessageBox({
        type: "warning",
        message: confirmation.message({}, locale),
        detail: confirmation.detail({}, locale),
        buttons: [
          messages.settings_profile_cancel({}, locale),
          confirmation.action({}, locale),
        ],
        defaultId: 0,
        cancelId: 0,
        noLink: true,
      });
      return result.response === 1;
    },
    confirmLocalDisposal: async (preview) => {
      const result = await dialog.showMessageBox({
        type: "warning",
        title: messages.compute_force_title({}, { locale: electronMainLocale }),
        message:
          preview.kind === "registration"
            ? messages.compute_force_registration(
                { id: preview.label },
                { locale: electronMainLocale }
              )
            : messages.compute_force_environment(
                { id: preview.label },
                { locale: electronMainLocale }
              ),
        detail: messages.compute_force_detail(
          { count: preview.environmentCount },
          { locale: electronMainLocale }
        ),
        buttons: [
          messages.settings_profile_cancel({}, { locale: electronMainLocale }),
          messages.compute_force_delete({}, { locale: electronMainLocale }),
        ],
        defaultId: 0,
        cancelId: 0,
        noLink: true,
      });
      return result.response === 1;
    },
    resolveMeetingRecovery: async (name) => {
      const result = await dialog.showMessageBox({
        type: "question",
        title: "Resume meeting",
        message: `Continue the previous ${name} meeting?`,
        detail:
          "Comma restarted. Resume its existing Task, or create a Task for a new meeting.",
        buttons: ["Resume this meeting", "New meeting"],
        defaultId: 0,
        cancelId: 1,
      });
      return result.response === 0 ? "resume" : "new";
    },
    prepareMeetingRecorderWindow: () => ensureMeetingRecorderWindow().prepare(),
    layoutMeetingRecorderWindow: (input) => meetingRecorderWindow?.layout(input),
    dragMeetingRecorderWindow: (input) => meetingRecorderWindow?.drag(input),
    setMeetingRecorderInteractive: (interactive) =>
      meetingRecorderWindow?.setInteractive(interactive),
    appVersion: displayVersion,
    authApiBaseUrl,
    devServerUrl: forgeRendererURL(),
    getOperatingSystem: operatingSystem,
    // The per-workspace connector runtime owns the Workspaces' connections on
    // the station. Static Connector state is an explicit E2E fixture.
    // NODE_ENV=test alone does not change it, so an E2E may exercise the same
    // real Connector path as local development by selecting mode "real".
    station,
    stationData: station.data,
    computerUseHelperApp: resolveComputerUseHelperApp(),
    airDropBinaryPath: resolveAirDropBinaryPath(),
    airDropSenderBinaryPath: resolveAirDropBinaryPath(),
    // mDNS brings up the macOS Local Network prompt, which takes focus from
    // the test's windows: E2E runs have AirDrop only, as with Bluetooth.
    lanNearbyPlatform:
      process.env.NODE_ENV === "test"
        ? undefined
        : createLanNearbyPlatform({
            clock: mainClock,
            log: { warn: (message) => log.warn(message) },
          }),
    presentNearbyOffer: () => {
      // The card is the main window's: open it, or bring it forward. A window
      // made for it reads the held offer when it subscribes (replay-last).
      requestOpenMainApp();
      return mainWindowIdentity.id;
    },
    getAirDropSurfaceId: () => {
      const window = BrowserWindow.getFocusedWindow() ?? primaryWindow;
      return window && !window.isDestroyed()
        ? appContext?.webContentsRegistry.getWindowRegistrationByWebContentsId(
            window.webContents.id
          )?.id
        : undefined;
    },
    airDropPresentation: {
      focusedToastSurfaceId: () => {
        const window = BrowserWindow.getFocusedWindow();
        const registration = window
          ? appContext?.webContentsRegistry.getWindowRegistrationByWebContentsId(
              window.webContents.id
            )
          : undefined;
        // Only Comma app windows mount a toast stack.
        return registration?.role === "main-window" ? registration.id : undefined;
      },
      onFocusChanged: (listener) => {
        // Moving between windows blurs one before focusing the next.
        const changed = () => setImmediate(listener);
        app.on("browser-window-focus", changed);
        app.on("browser-window-blur", changed);
        return () => {
          app.off("browser-window-focus", changed);
          app.off("browser-window-blur", changed);
        };
      },
      onNotchEvent: (listener) => notch.onEvent(listener),
      renderPreview: renderAirDropPreview,
      reveal: (path) => shell.showItemInFolder(path),
    },
    connectorFileRoot: app.getPath("home"),
    connectorsRootDir: join(app.getPath("userData"), "connectors"),
    connectorRuntimeNamespace: runtimePaths.runtimeNamespace,
    connectorRuntimeRoot: app.getPath("userData"),
    connectorSystemProxy: (url) => session.defaultSession.resolveProxy(url),
    // The bundled synchronicity node keeps its own data directory under
    // userData, so it never shares a node with a `synch` the user runs.
    ...(e2eHooks.synchronicityMode === "fake"
      ? {
          synchronicityProvider: new FakeSynchronicityProvider({
            localRoot: defaultLocalRoots(app.getPath("userData")).localRoot,
          }),
        }
      : {}),
    synchronicity: {
      binaryPath: resolveSynchBinaryPath(),
      dataDir: join(app.getPath("userData"), "synchronicity"),
      enabled: e2eHooks.synchronicityMode === undefined,
      ...defaultLocalRoots(app.getPath("home")),
      pickFolder: async () => {
        const picked = await dialog.showOpenDialog({
          properties: ["openDirectory", "createDirectory"],
        });
        return picked.canceled ? undefined : picked.filePaths[0];
      },
    },
    ...(e2eHooks.connectorMode === "static"
      ? {
          connectorStaticStatusFilePath: join(
            app.getPath("userData"),
            "connector.json.status.json"
          ),
        }
      : {}),
    // Sign-in requests take Chromium's network stack, as the API proxy does: it follows the system proxy.
    fetch: netFetch,
    googleAuth: e2eHooks.googleIdToken
      ? {
          // Unpackaged NODE_ENV=test only. This keeps the Electron E2E on the
          // production renderer -> generated bridge -> Main -> backend path
          // without opening a real user-owned Google account in CI.
          authenticate: async () => ({
            authorizationCode: e2eHooks.googleIdToken!,
            codeVerifier: "runtime-google-code-verifier-01234567890123456789",
            complete: () => {},
            redirectUri: "http://127.0.0.1:43123/oauth2/callback",
          }),
        }
      : new SystemBrowserGoogleAuth({
          clock: mainClock,
          fetch: netFetch,
          locale: () => electronMainLocale,
          onFailure: (reason) =>
            log.warn("Google sign-in could not be completed.", reason),
          openExternal: openExternalOrMiniApp,
        }),
    ipcMain,
    isDevelopment: !app.isPackaged,
    coreDataDir: join(app.getPath("userData"), "core"),
    coreTestClock: e2eHooks.testClock,
    clock: mainClock,
    coreStationPeers: e2eHooks.stationPeers,
    e2eProactivePreview: e2eHooks.proactivePreview,
    e2eLocalRun: e2eHooks.localRun,
    coreMeshAddon: station.meshAddon,
    resetApp: () => void resetMain(),
    appUpdates: coreAppUpdates(
      e2eHooks.updateFeed === "scripted"
        ? createElectronE2eUpdateFeed()
        : velopackUpdateFeed
    ),
    legacyTasksDatabasePath: join(app.getPath("userData"), "comma.sqlite"),
    localFileIndexRoot: join(app.getPath("userData"), "local-file-index"),
    logger: log,
    nativeAudioLogger: log,
    locale: electronMainLocale,
    // A banner is an OS-level side effect on the machine running the suite, and
    // the E2E chat stub serves exactly the Router reply this notifies on, so
    // launched test apps get no platform and raise nothing.
    ...(process.env.NODE_ENV === "test"
      ? {}
      : {
          messageNotificationsPlatform: createElectronMessageNotificationsPlatform({
            activateApp: () => app.focus({ steal: true }),
            authorize: authorizeSystemNotifications,
            clock: mainClock,
            isAuthorized: async () =>
              (await readSystemNotificationsStatus()) === "available",
            log,
            openMainWindow: (route, options) =>
              route &&
              (options?.navigateExisting ||
                (route !== "/" &&
                  primaryWindow !== undefined &&
                  !primaryWindow.isDestroyed() &&
                  primaryWindow.webContents.isLoadingMainFrame()))
                ? openMainAppRoute(route)
                : openMainApp(route),
            os: operatingSystem(),
            // macOS badges through UserNotifications so the "Badge application
            // icon" switch applies; Electron's dock badge would ignore it.
            setBadgeCount: (count) => {
              if (operatingSystem() === "macos") {
                void notificationAuthorization.setBadgeCount(count);
                return;
              }
              app.setBadgeCount(count);
            },
          }),
        }),
    notch,
    onLocaleChanged: (locale) => {
      electronMainLocale = initializeElectronMainI18n({
        appLocale: app.getLocale(),
        localePreference: locale,
        preferredSystemLanguages: app.getPreferredSystemLanguages(),
      });
      statusTrayContent = { ...statusTrayContent, locale: electronMainLocale };
      statusTray?.update(statusTrayContent);
    },
    onStatusTrayChanged: (content) => {
      statusTrayContent = {
        ...content,
        locale: statusTrayContent.locale,
        settingsAccelerator: statusTrayContent.settingsAccelerator,
      };
      statusTray?.update(statusTrayContent);
    },
    onboardingWindow: onboardingWindowFor(operatingSystem(), onboardingWindow),
    onSessionStateChanged: (state) => {
      // Signed out (or another account) before the onboarding: sign-in needs
      // the main window.
      if (state.phase !== "signed_in") mainWindowOnboardingHold.release();
      return onboardingWindow.sessionChanged(state);
    },
    windowAppearance: opaqueWindowBackgrounds,
    browserAppBundleIdentifier: releaseConfig.appBundleId,
    browserImportPlatform: createBrowserImportPlatform(),
    resolveBrowserImportPlatform: (partition) => createBrowserImportPlatform(partition),
    ensureBrowserSidebarPartitionReady,
    clearBrowserSidebarPartitionStorage,
    browserHybridPasskeys: createHybridPasskeys(),
    browserSitePermissionPlatform: createSitePermissionPlatform(
      app.getLocale(),
      new SitePermissionMenuWindow({
        onStateChanged: (state) =>
          appContext?.nativeEventBus.emit(sitePermissionMenuChangedEvent, state),
        preloadPath: join(__dirname, "preload.js"),
        url: withHashRoute(rendererURL, "/site-permission-menu"),
        surfaces: () => appContext!.surfaces,
        registry: () => appContext!.webContentsRegistry,
        secure: (window) =>
          installWindowSecurity({
            handleAppLink: handleMiniAppRunUrl,
            allowedNavigationOrigins: allowedRendererOrigins(forgeRendererURL()),
            logger: log,
            webContents: window.webContents,
          }),
        logger: log,
      })
    ),
    createBrowserSidebarView: (_ownerWindowId, partition) => {
      ensureBrowserSidebarPartitionReady(partition);
      return clipBrowserSidebarView(
        new WebContentsView({
          webPreferences: browserSidebarWebPreferences(partition),
        })
      );
    },
    createBrowserInspectionComposerView: () =>
      new WebContentsView({
        webPreferences: BROWSER_INSPECTION_COMPOSER_WEB_PREFERENCES,
      }),
    browserInspectionComposerUrl: withHashRoute(
      rendererURL,
      "/browser-inspection-composer"
    ),
    createBrowserAgentControlOverlayView: () =>
      new WebContentsView({
        webPreferences: BROWSER_INSPECTION_COMPOSER_WEB_PREFERENCES,
      }),
    browserAgentControlOverlayUrl: withHashRoute(rendererURL, "/browser-agent-control"),
    createPeerMessageChannel: () => new MessageChannelMain(),
    createWindowCommands: ({ surfaces, webContentsRegistry }) =>
      new NativeWindowCommandService({
        // windows.focus is an explicit user action from accessory surfaces such
        // as the Notch, which must reactivate the regular app.
        activateApplication: () => app.focus({ steal: true }),
        focusScreenWindow: (name) => screenWindows.focus(name),
        // Resolves once the window shows, and fails if it closes first: a renderer that hands its content to the
        // window lets go of it only then, never while the window is still loading or once it is gone.
        openWindow: async ({ bounds, route, windowId }) => {
          const window = await createWindow({
            bounds,
            id: windowId,
            route,
            surfaces,
            webContentsRegistry,
          });
          if (window.isDestroyed())
            throw new Error("The window closed before it showed.");
          if (window.isVisible()) return;
          await new Promise<void>((done, fail) => {
            const shown = () => {
              window.off("closed", closed);
              done();
            };
            const closed = () => {
              window.off("show", shown);
              fail(new Error("The window closed before it showed."));
            };
            window.once("show", shown);
            window.once("closed", closed);
          });
        },
        surfaces,
      }),
    // Chromium's clipboard hands every image over as `image/png`.
    readClipboardImage: async () => {
      for (const item of await electronClipboard.read()) {
        if (!item.types.includes("image/png")) continue;
        const png = await item.getType("image/png");
        return new Uint8Array(await png.arrayBuffer());
      }
      return null;
    },
    readClipboardText: () => electronClipboard.readText(),
    writeClipboardText: (text, html) =>
      html === undefined
        ? electronClipboard.writeText(text)
        : electronClipboard.write([
            new ClipboardItem({
              "text/plain": new Blob([text], { type: "text/plain" }),
              "text/html": new Blob([html], { type: "text/html" }),
            }),
          ]),
    // nativeImage decodes PNG and JPEG only, and answers an empty image for
    // anything it cannot read: the renderer hands over PNG, and a decode that
    // fails is reported instead of leaving the clipboard silently unchanged.
    writeClipboardImage: async (pngImage) => {
      const image = nativeImage.createFromBuffer(Buffer.from(pngImage));
      if (image.isEmpty()) return false;
      const png = new Blob([new Uint8Array(image.toPNG())], { type: "image/png" });
      await electronClipboard.write([new ClipboardItem({ "image/png": png })]);
      return true;
    },
    openExternalUrl: openExternalOrMiniApp,
    handleAppLink: handleMiniAppRunUrl,
    authorizationReturn: {
      url: `${releaseConfig.urlScheme}://authorization/return`,
      open: requestOpenMainApp,
    },
    resolveDownloadsDirectory: () => app.getPath("downloads"),
    openDownloadedFilePath: (path) => shell.openPath(path),
    fileApplications:
      process.platform === "win32"
        ? windowsFileApplications()
        : loadFileApplicationsAddon({
            isPackaged: app.isPackaged,
            logger: console,
          }),
    fontFamilies: fontFamilies(),
    revealDownloadedFilePath: (path) => shell.showItemInFolder(path),
    ...(!app.isPackaged
      ? {
          observability: new JsonlNativeObservabilitySink({
            filePath: observabilityFilePath,
          }),
          observabilityFileLocation,
        }
      : {}),
    // Meeting detection watches which apps on the machine use a microphone.
    // Its first CoreAudio listener asks tccd for microphone access,
    // synchronously on Main's thread: under load that held a launched test
    // app's startup for up to 27 s before its main window. The machine's
    // own meetings are not what any test asserts, so test apps run without
    // it, as with the passkey scanner and notifications.
    ...(process.env.NODE_ENV === "test"
      ? { loadMeetingPresenceNative: async () => undefined }
      : {}),
    // The helper is a macOS binary; other platforms have no encoder or helper microphone.
    microphoneHostPath:
      process.platform !== "darwin"
        ? undefined
        : app.isPackaged
          ? join(process.resourcesPath, "native", "macos", "MicCaptureHost")
          : join(app.getAppPath(), "dist", "native", "macos", "MicCaptureHost"),
    // Lane F of cross-space proactivity (macOS): its sensor reads the focused field through Accessibility, so
    // launched test apps run without it. It stays off until Settings turns it on.
    ...(process.platform === "darwin" && process.env.NODE_ENV !== "test"
      ? {
          proactivity: {
            prepareHelperApp: () =>
              prepareComputerUseHelperApp(resolveComputerUseHelperApp()),
            cardHostPath: app.isPackaged
              ? join(process.resourcesPath, "native", "macos", "ProactiveFileCardHost")
              : join(
                  app.getAppPath(),
                  "dist",
                  "native",
                  "macos",
                  "ProactiveFileCardHost"
                ),
            createThumbnail: (path: string, size: { width: number; height: number }) =>
              nativeImage.createThumbnailFromPath(path, size),
            onScreenLock: (cb: (locked: boolean) => void) => {
              const on = () => cb(true);
              const off = () => cb(false);
              powerMonitor.on("lock-screen", on).on("unlock-screen", off);
              return () =>
                void powerMonitor.off("lock-screen", on).off("unlock-screen", off);
            },
            pickDocFolder: async () => {
              const result = await dialog.showOpenDialog({
                properties: ["openDirectory"],
              });
              return result.canceled ? null : (result.filePaths[0] ?? null);
            },
            chooseApp: async () => {
              const result = await dialog.showOpenDialog({
                defaultPath: "/Applications",
                filters: [{ name: "Applications", extensions: ["app"] }],
                properties: ["openFile"],
              });
              return result.canceled ? null : (result.filePaths[0] ?? null);
            },
            previewAnchor: () => {
              const window =
                BrowserWindow.getFocusedWindow() ?? BrowserWindow.getAllWindows()[0];
              if (!window) return undefined;
              const bounds = window.getBounds();
              const width = Math.min(480, Math.max(240, bounds.width - 96));
              return {
                x: bounds.x + (bounds.width - width) / 2,
                y: bounds.y + bounds.height - 120,
                width,
                height: 36,
              };
            },
            sampleThumbnail: () => proactivitySampleThumbnail(nativeImage),
            proposals: {
              // Rows whose focused window is unknown go to the main display's visible area.
              fallbackRect: () => screen.getPrimaryDisplay().workArea,
              chooseSavePath: async (suggestedFileName) => {
                const ext = suggestedFileName.split(".").pop()?.toLowerCase() ?? "md";
                const filters: Record<string, { name: string; extensions: string[] }> =
                  {
                    png: { name: "PNG Image", extensions: ["png"] },
                    jpg: { name: "JPEG Image", extensions: ["jpg", "jpeg"] },
                    webp: { name: "WebP Image", extensions: ["webp"] },
                    html: { name: "HTML Document", extensions: ["html"] },
                  };
                const result = await dialog.showSaveDialog({
                  defaultPath: join(app.getPath("documents"), suggestedFileName),
                  filters: [filters[ext] ?? { name: "Markdown", extensions: ["md"] }],
                  properties: ["createDirectory", "showOverwriteConfirmation"],
                });
                return result.canceled || !result.filePath ? null : result.filePath;
              },
              openExternal: (url) => shell.openExternal(url),
              chooseDirectory: async () => {
                const result = await dialog.showOpenDialog({
                  properties: ["openDirectory", "createDirectory"],
                });
                return result.canceled ? null : (result.filePaths[0] ?? null);
              },
              createPreviewWindow: (onClosed) => createProactivePreviewWindow(onClosed),
              // A Task an Apply made: its own page when the server named its group, else the Tasks list.
              openTask: ({ workspaceId, groupId, conversationId }) =>
                requestOpenMainAppRoute(
                  groupId
                    ? `/tasks/${[workspaceId, groupId, conversationId].map(encodeURIComponent).join("/")}`
                    : "/tasks"
                ),
            },
          },
        }
      : {}),
    // Quick Chat watches ⌘ and takes the microphone on the machine running the
    // suite, so launched test apps run without it.
    ...(process.env.NODE_ENV === "test"
      ? {}
      : {
          quickChat: {
            ...(process.platform === "win32"
              ? {
                  hostPath: join(
                    app.isPackaged
                      ? process.resourcesPath
                      : join(app.getAppPath(), "dist"),
                    "native",
                    "win32",
                    process.arch,
                    "QuickChatHost.exe"
                  ),
                  appUserModelId: releaseConfig.appUserModelId,
                }
              : {
                  hostPath: app.isPackaged
                    ? join(process.resourcesPath, "native", "macos", "QuickChatHost")
                    : join(
                        app.getAppPath(),
                        "dist",
                        "native",
                        "macos",
                        "QuickChatHost"
                      ),
                }),
            notch,
            openRoute: requestOpenMainAppRoute,
          },
          skydive: {
            hostPath: () =>
              skydiveHostPath({
                packaged: app.isPackaged,
                resourcesPath: process.resourcesPath,
                appPath: app.getAppPath(),
              }),
            safeStorage,
            pickAuthFile: async () => {
              const picked = await dialog.showOpenDialog({
                title: "Import auth.json",
                properties: ["openFile"],
                filters: [{ name: "JSON", extensions: ["json"] }],
              });
              return picked.canceled ? undefined : picked.filePaths[0];
            },
            ...(process.platform === "win32"
              ? {
                  createOverlay: (options) => new SkydiveOverlayWindow(options),
                }
              : {}),
          },
        }),
    encodeBlenderJpeg: async (path, maxSize) => {
      const source = nativeImage.createFromPath(path);
      if (source.isEmpty()) throw new Error("Blender wrote no picture.");
      const { width, height } = source.getSize();
      const scale = Math.min(1, maxSize / Math.max(width, height));
      const image =
        scale < 1
          ? source.resize({
              width: Math.round(width * scale),
              height: Math.round(height * scale),
              quality: "good",
            })
          : source;
      return { data: image.toJPEG(82), ...image.getSize() };
    },
    pickBlenderApp: async () => {
      const picked = await dialog.showOpenDialog({
        title: "Choose Blender",
        properties: ["openFile"],
        ...(process.platform === "win32"
          ? { filters: [{ name: "Blender", extensions: ["exe"] }] }
          : {}),
      });
      return picked.canceled ? undefined : picked.filePaths[0];
    },
    macAppsHostPath: app.isPackaged
      ? join(process.resourcesPath, "native", "macos", "MacAppsHost")
      : join(app.getAppPath(), "dist", "native", "macos", "MacAppsHost"),
    ...(process.platform === "darwin"
      ? {
          systemAudioAccess: async () => {
            const status =
              await notificationAuthorization.systemAudioAuthorizationStatus();
            if (status === "authorized") return "granted" as const;
            if (status === "denied") return "denied" as const;
            return status === "notDetermined"
              ? ("undecided" as const)
              : ("unknown" as const);
          },
        }
      : {}),
    secureSessionFilePath:
      e2eHooks.secureSessionFilePath ??
      join(app.getPath("userData"), "secure-session.bin"),
    // An E2E fixture's session is seeded as the development one is: in SecureStore before the core starts, so the
    // core's startup probe confirms it before any window opens.
    startupSession: e2eHooks.session ?? startupSession,
    computeNodeLifecyclePath: e2eHooks.computeNodeLifecyclePath,
    computeNodeHome: e2eHooks.computeNodeHome,
  });
  if (process.env.NODE_ENV === "test" && !app.isPackaged)
    exposeElectronE2eCore(
      context.coreHost,
      () => mainStarted,
      (env) => {
        nextStartHooks = env;
      },
      () => primaryWindow,
      (ms) => {
        const coreHost = context.coreHost;
        const core = (by: number) =>
          coreHost?.running ? coreHost.advanceClock(by) : Promise.resolve(undefined);
        return activeMainClock instanceof ManualMainClock
          ? advanceTestClocks(activeMainClock, core, ms)
          : coreHost
            ? coreHost.advanceClock(ms).then(() => undefined)
            : Promise.reject(new Error("Launch the app with electronTestClockEnv."));
      }
    );
  await awaitElectronE2eMainReadyRelease(e2eHooks);
  return context;
}

const gotSingleInstanceLock = app.requestSingleInstanceLock();

if (!gotSingleInstanceLock) {
  app.quit();
} else {
  app.on("second-instance", (_event, argv) => {
    const channelReturn = argv.find((value) =>
      isChannelReturnUrl(value, releaseConfig.urlScheme)
    );
    if (channelReturn && requestOpenChannelSettings(channelReturn)) return;
    const miniAppLink = argv.find((value) =>
      miniAppLinkRoute(value, releaseConfig.urlScheme)
    );
    if (miniAppLink && requestOpenMiniAppLink(miniAppLink)) return;
    const taskLink = argv.find((value) =>
      taskLinkRoute(value, releaseConfig.urlScheme)
    );
    if (taskLink && requestOpenTaskLink(taskLink)) return;
    if (argv.some((value) => requestOpenLauncherLink(value))) return;
    const billingReturn = findBillingReturnUrl(argv, releaseConfig.urlScheme);
    if (!billingReturn || !requestOpenBillingSettings(billingReturn.url)) {
      requestOpenMainApp();
    }
  });
  startElectronApp();
}

function startElectronApp() {
  void app
    .whenReady()
    .then(async () => {
      configureElectronAboutPanel(app, {
        displayVersion,
        productName: releaseConfig.productName,
      });
      app.setAppUserModelId(releaseConfig.appUserModelId);
      app.userAgentFallback = browserFacingUserAgent(app.userAgentFallback);
      ensureBrowserSidebarPartitionReady(BROWSER_SIDEBAR_PARTITION);
      const devServerUrl = forgeRendererURL();
      registerAppProtocol(devServerUrl, {
        clock: mainClock,
        getCredentialAuthority: () => appContext?.session,
        getAuthOrigin: () => appContext?.session.apiOrigin,
        getDriveStreams: () => appContext?.synchronicity,
        getFileStreams: () => appContext?.coreHost,
      });
      installSessionSecurity(session.defaultSession, {
        appOrigins: allowedRendererOrigins(devServerUrl),
        appChildWindow: (contents) => screenWindows.has(contents),
      });
      void screenWindows.load();
      installMiniAppDeviceChoosers({
        app,
        session: session.defaultSession,
        appOrigins: allowedRendererOrigins(devServerUrl),
        ownerOfFrame: (frame) => webContents.fromFrame(frame),
        clock: mainClock,
        choose: async (kind, devices, contents) => {
          const window = BrowserWindow.fromWebContents(contents);
          if (!window || window.isDestroyed()) return undefined;
          const { response } = await dialog.showMessageBox(window, {
            type: "question",
            message:
              kind === "usb"
                ? messages.mini_app_choose_usb()
                : messages.mini_app_choose_bluetooth(),
            detail: devices.length
              ? messages.mini_app_device_grant_scope()
              : messages.mini_app_no_devices(),
            buttons: [
              messages.mini_app_cancel(),
              ...devices.map((device) => device.name),
            ],
            defaultId: 0,
            cancelId: 0,
            noLink: true,
          });
          return devices[response - 1]?.id;
        },
      });
      installDynamicUiNetworkSecurity(session.defaultSession, { clock: mainClock });
      installApplicationMenu({
        isMainFocused: () => primaryWindow?.isFocused() ?? false,
        dispatch: (id) =>
          appContext?.nativeEventBus.emit(applicationMenuCommandEvent, id),
        openMain: openMainApp,
      });
      registerNativeEventSources();
      registerLegacyIpc({
        senderPolicy: createSenderPolicy({
          devOrigins: allowedRendererOrigins(forgeRendererURL()),
          isDevelopment: !app.isPackaged,
        }),
        webContentsRegistry: () => appContext?.webContentsRegistry,
      });
      void connector
        .retireManagedLaunchAgent()
        .then((retired) =>
          retired ? undefined : connector.reconcileBundledConnector()
        )
        .catch((error) => {
          log.warn(`connector reconcile failed: ${errorMessage(error)}`);
        });
      mainStarted = startMainServices();
      await mainStarted;
      if (operatingSystem() === "macos") {
        app.on("activate", requestOpenMainApp);
      }
    })
    .catch(handleElectronReadyError);
}

/**
 * The main window a reset keeps, back as it opened: the one a launch opened, at its first bounds and no zoom. One a
 * test took further from that (hidden or minimized, full screen, maximized, with DevTools open) is closed and a new
 * one opens, as at launch.
 */
function keptMainWindow() {
  const launch = primaryWindowLaunch;
  if (!launch || launch.window !== primaryWindow || launch.window.isDestroyed())
    return undefined;
  const { window } = launch;
  if (
    !window.isVisible() ||
    window.isFullScreen() ||
    window.isSimpleFullScreen() ||
    window.isMaximized() !== launch.maximized ||
    window.webContents.isDevToolsOpened()
  )
    return undefined;
  window.setBounds(launch.bounds);
  window.webContents.setZoomLevel(0);
  return launch;
}

/**
 * Starts Main's services and opens the app's windows, as at launch: from what is stored on this device (a reset left
 * nothing). `stopMainServices` ends them. After a reset, `kept` is the main window it kept: it is tied to the new
 * services and loads the app again, as a new main window would.
 */
async function startMainServices(kept?: NonNullable<typeof primaryWindowLaunch>) {
  // The stored app language is the account's, synced by the renderer. A
  // device without one yet follows the operating system.
  electronMainLocale = initializeElectronMainI18n({
    appLocale: app.getLocale(),
    localePreference: await readStoredLocalePreference(
      join(app.getPath("userData"), "app-preferences.json")
    ),
    preferredSystemLanguages: app.getPreferredSystemLanguages(),
  });
  closingMainServices = false;
  appContext = await createElectronMainContext();
  registerNativeBridgeHandlersFromContext(appContext);
  // An e2e of the draft preview: the real window, on the e2e's preview (e2e-hooks.ts; never in a release).
  if (e2eHooks.proactivePreview) createProactivePreviewWindow(() => undefined).open();
  const recorderWindow = ensureMeetingRecorderWindow();
  if (meetingRecorderState) recorderWindow.update(meetingRecorderState);
  // Establish consent baseline only after the generated gateway and window
  // factory are available; no automatic tap can race shell initialization.
  void appContext.meetingPresence
    .start()
    .then((state) => appContext?.meetingRecorder.presenceChanged(state, true))
    .catch((error) => log.error("Meeting detection could not start", error));
  mainWindowInteractionsEnabled = true;
  if (pendingChannelReturn) {
    await openBillingSettings(pendingChannelReturn);
    pendingChannelReturn = undefined;
  } else if (pendingBillingReturn) {
    await openBillingSettings();
  } else if (pendingMiniAppLink) {
    await openMainAppRoute(pendingMiniAppLink);
    pendingMiniAppLink = undefined;
  } else if (pendingTaskLink) {
    await openMainAppRoute(pendingTaskLink);
    pendingTaskLink = undefined;
  } else if (pendingLauncherLink) {
    await openMainAppRoute(pendingLauncherLink);
    pendingLauncherLink = undefined;
  } else {
    if (await onboardingPendingAtLaunch(appContext)) {
      log.info("first launch: the main window waits for the onboarding");
      mainWindowOnboardingHold.begin();
    }
    if (kept && appContext) {
      attachPrimaryWindowSizeTracker(kept.window);
      await kept.binding.rebind(appContext);
      // The page a reset loads has no history before it, as a new window's.
      kept.window.webContents.once("did-finish-load", () => {
        if (!kept.window.isDestroyed())
          kept.window.webContents.navigationHistory.clear();
      });
    }
    await openMainApp();
  }
  enableStatusTrayInteractions();
}

function registerBillingReturnProtocol() {
  // Packaged apps own their URL scheme through CFBundleURLTypes. In development,
  // registering the bare Electron.app makes macOS open Electron's welcome page
  // without Comma's project path. `pnpm dev:protocol` installs a tiny environment-
  // specific bridge app that forwards the URL to this single-instance process.
  if (!process.defaultApp) {
    app.setAsDefaultProtocolClient(releaseConfig.urlScheme);
  }

  const initialReturn = findBillingReturnUrl(process.argv, releaseConfig.urlScheme);
  if (initialReturn) pendingBillingReturn = initialReturn;
  if (process.argv.some((value) => isChannelReturnUrl(value, releaseConfig.urlScheme)))
    pendingChannelReturn = channelSettingsRoute;
  for (const value of process.argv) {
    pendingMiniAppLink ??= miniAppLinkRoute(value, releaseConfig.urlScheme);
    pendingTaskLink ??= taskLinkRoute(value, releaseConfig.urlScheme);
    pendingLauncherLink ??= launcherLinkRoute(value, releaseConfig.urlScheme);
  }

  app.on("open-url", (event, value) => {
    if (isAuthorizationReturnUrl(value, releaseConfig.urlScheme)) {
      event.preventDefault();
      requestOpenMainApp();
      return;
    }
    if (isChannelReturnUrl(value, releaseConfig.urlScheme)) {
      event.preventDefault();
      requestOpenChannelSettings(value);
      return;
    }
    if (miniAppLinkRoute(value, releaseConfig.urlScheme)) {
      event.preventDefault();
      requestOpenMiniAppLink(value);
      return;
    }
    if (taskLinkRoute(value, releaseConfig.urlScheme)) {
      event.preventDefault();
      requestOpenTaskLink(value);
      return;
    }
    if (requestOpenLauncherLink(value)) {
      event.preventDefault();
      return;
    }
    if (!parseBillingReturnUrl(value, releaseConfig.urlScheme)) return;
    event.preventDefault();
    requestOpenBillingSettings(value);
  });
}

registerBillingReturnProtocol();

function handleElectronReadyError(error: unknown) {
  const message = errorMessage(error);
  log.error(
    `electron startup failed: ${message}`,
    error instanceof Error ? error.stack : ""
  );
  dialog.showErrorBox(
    messages.electron_startup_failed_title(
      { productName: releaseConfig.productName },
      { locale: electronMainLocale }
    ),
    message
  );
  app.quit();
}

function forgeRendererURL() {
  // E2E launches must remain pinned to their built renderer unless a test
  // explicitly opts into the dev-renderer protocol. Otherwise an unrelated
  // `electron-forge start` on the conventional port can silently replace the
  // fixture or production-shaped renderer under test.
  if (process.env.NODE_ENV === "test") return e2eHooks.devRendererUrl;
  return (
    e2eHooks.devRendererUrl ??
    (typeof MAIN_WINDOW_VITE_DEV_SERVER_URL === "string"
      ? MAIN_WINDOW_VITE_DEV_SERVER_URL
      : undefined)
  );
}

function withHashRoute(rendererURL: string, route: string) {
  const url = new URL(rendererURL);
  url.hash = route;
  return url.toString();
}

// Electron's own listeners of a window's show, hide, minimize, maximize and
// restore read the window. macOS can send one of these for a window that is
// already gone as the app quits; the read then throws in Main ("Object has
// been destroyed"). A closed window has nothing more to tell.
app.on("browser-window-created", (_event, window) => {
  window.once("closed", () => {
    for (const event of ["show", "hide", "minimize", "maximize", "restore"])
      window.removeAllListeners(event);
  });
});

app.on("window-all-closed", () => {
  if (operatingSystem() !== "macos" && !statusTray) {
    app.quit();
  }
});

app.on("before-quit", (event) => {
  if (quitAuthorizedAfterClose) return;

  event.preventDefault();
  if (closeThenQuitInProgress) return;

  closeThenQuitInProgress = true;
  primaryWindowSizeTracker?.flush();
  void closeMainServices().then(
    () => {
      quitAuthorizedAfterClose = true;
      app.quit();
    },
    (error: unknown) => {
      closeThenQuitInProgress = false;
      log.error(`electron shutdown blocked: ${errorMessage(error)}`);
      dialog.showErrorBox(
        messages.electron_shutdown_blocked_title(
          { productName: releaseConfig.productName },
          { locale: electronMainLocale }
        ),
        messages.electron_shutdown_blocked_detail(
          { productName: releaseConfig.productName },
          { locale: electronMainLocale }
        )
      );
    }
  );
});

async function closeMainServices() {
  // A reset under way finishes first: its new services are the ones to close.
  await mainReset?.catch(() => undefined);
  // Quitting closes the windows after the services.
  await stopMainServices({ closeWindows: false });
  opaqueWindowBackgrounds.dispose();
  await station.stop();
  notch.dispose();
}

/**
 * Ends what `startMainServices` started: Main stops taking window requests, closes its session's credential gate,
 * closes its own windows (`closeWindows`: every window), and closes its services, each with what it runs (the client
 * core's process with them). A rejected session close leaves everything running.
 */
async function stopMainServices({
  closeWindows,
  keep,
}: {
  closeWindows: boolean;
  /** A window the close leaves open (a reset's kept main window). */
  keep?: BrowserWindow | undefined;
}) {
  closingMainServices = true;
  mainWindowInteractionsEnabled = false;
  suspendStatusTrayInteractions();
  try {
    await appContext?.session.close();
  } catch (error) {
    closingMainServices = false;
    mainWindowInteractionsEnabled = true;
    enableStatusTrayInteractions();
    throw error;
  }
  resetStatusTrayInteractions();
  pickerWindow?.destroy();
  mainWindowOnboardingHold.cancel();
  meetingRecorderWindow?.close();
  meetingRecorderWindow = undefined;
  meetingRecorderState = undefined;
  onboardingWindow.dispose();
  // The services take back what they put into windows (browser views, channels) while the windows are there.
  await appContext?.close();
  if (closeWindows) {
    // Then what else is open (the main window, windows a renderer opened, menus) goes.
    for (const window of BrowserWindow.getAllWindows())
      if (window !== keep) window.destroy();
    if (!keep) {
      primaryWindow = undefined;
      primaryWindowLaunch = undefined;
    }
    pendingBillingReturn = undefined;
    pendingChannelReturn = undefined;
  }
}

/**
 * Main's own process-wide services back to how a launch finds them, and what the preferences did to this Mac taken
 * back, as a new install has none of it: the Notch's host and scene, the station and its data, the login item, the lid sleep guard, the menu-bar item's content and a suspended
 * Open Comma shortcut. The services
 * started next apply the new install's preferences (the dock, the menu-bar item, the shortcut).
 */
async function resetProcessServices(keptAwake: boolean) {
  notch.reset();
  await station.reset();
  openCommaShortcut.setSuspended(false);
  statusTrayContent = {
    inProgressTasks: [],
    settingsAccelerator: statusTrayContent.settingsAccelerator,
  };
  if (readLaunchAtLogin().enabled) await setLaunchAtLogin(false);
  if (keptAwake) await lidSleepGuard.set(false);
}

/** The start hooks a shared e2e app's next reset takes (`commaE2eCore.reset`); none outside e2e. */
let nextStartHooks: ElectronE2eStartHookEnv | undefined;

/** The reset under way, if one is (`resetMain`). */
let mainReset: Promise<void> | undefined;
/** Main's newest start of its services, the launch's or a reset's: done once its windows are open. */
let mainStarted: Promise<void> | undefined;

/**
 * Brings the app back to a new install's state, as the client core asks once it cleared what it keeps (`app.reset`):
 * Main stops its services and closes its windows, deletes what its services keep on this device and the windows'
 * browser data, and starts again as at launch, with a new core. Requests that come during a reset join it.
 */
function resetMain(): Promise<void> {
  if (mainReset) return mainReset;
  // The app is quitting: nothing starts again.
  if (closeThenQuitInProgress) return Promise.resolve();
  mainReset = (async () => {
    const preferences = await appContext?.appPreferences.state();
    const kept = keptMainWindow();
    await stopMainServices({ closeWindows: true, keep: kept?.window });
    primaryWindowSizeTracker?.dispose();
    primaryWindowSizeTracker = undefined;
    await appContext?.erase();
    await rm(mainWindowSizeFilePath(), { force: true, maxRetries: 2 }).catch(
      () => undefined
    );
    appContext = undefined;
    onboardingWindow = createOnboardingWindowPresenter();
    await resetProcessServices(preferences?.keepAwakeWhenLidClosed === true);
    // The windows' browser data, the HTTP cache with it: a cached answer is what an earlier run was told.
    const browserPartitionsToClear = new Set<string>([
      BROWSER_SIDEBAR_PARTITION,
      ...registeredBrowserPartitions,
    ]);
    await Promise.all(
      [
        session.defaultSession,
        ...Array.from(browserPartitionsToClear, (partition) =>
          session.fromPartition(partition)
        ),
      ].flatMap((browserSession) => [
        browserSession.clearStorageData(),
        browserSession.clearCache(),
        browserSession.clearAuthCache(),
        browserSession.clearHostResolverCache(),
      ])
    );
    if (nextStartHooks) applyElectronE2eStartHooks(e2eHooks, nextStartHooks);
    nextStartHooks = undefined;
    await startMainServices(kept);
  })().finally(() => {
    mainReset = undefined;
  });
  // A reset that cannot start the app again ends it, as a launch that cannot start does.
  mainStarted = mainReset.catch(handleElectronReadyError);
  return mainReset;
}

function errorMessage(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}
