import userEvent from "@testing-library/user-event";
import type {
  ProfileValue,
  RecommendationsValue,
  TelegramIntegration,
  TelegramValue,
} from "@comma/core/contract";
import { initializeCommaI18n } from "@comma/i18n";
import {
  appPreferencesSchema,
  defaultAppPreferences,
  defaultCommaClientSettings,
  offProactivityState,
  type AppPreferences,
  type AppPreferencesPatch,
  type NativeStateBridge,
  type SkydiveAuthState,
} from "@comma/native-bridge";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { stubProperty } from "@comma/test-utils/stub-property";
import { act, render, screen, waitFor, within } from "@comma/test-utils/render";
import { createScriptedCore, resolvedWorkspace } from "@comma/test-utils/scripted-core";
import {
  createNativeStateBridgeMock,
  installNativeBridgeMock,
} from "@comma/test-utils/native-bridge";
import { APP_KEYBINDING_SEQUENCE_TIMEOUT_MS } from "@comma/ui/components/settings-shortcut";
import { toast } from "@comma/ui/components/toast";
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from "vitest";
import * as analyticsClient from "../analytics/client";
import type { CommaApiSessionTransport } from "../session/controller";
import { AppSettingsRoute } from "../components/AppSettingsRoute";
import {
  CommaAuthContext,
  type CommaAuthContextValue,
} from "../components/auth-context";
import {
  CommaAppearanceProvider,
  useCommaWindowTransparencyTarget,
} from "../components/commaAppearance";
import {
  CommaClientSettingsI18nProvider,
  CommaElectronClientSettingsProvider,
  CommaWebClientSettingsProvider,
  commaClientSettingsStorageKey,
} from "../components/commaClientSettings";
import { RouterIdentityProvider } from "../components/router-identity/RouterIdentityProvider";
import { CommaSettingsOverlayContext } from "../components/settingsOverlay";
import { CommaAppShortcutsProvider } from "../components/shortcuts/commaAppShortcuts";
import type { AppShortcutPlatform } from "../components/shortcuts/appShortcutRegistry";

const telegramSettings = () => within(screen.getByRole("region", { name: "Telegram" }));
const instructionsDialog = () => screen.getByRole("dialog", { name: "System prompt" });
const unrestrictedDialog = () =>
  screen.queryByRole("dialog", { name: "Turn on unrestricted control?" });
// Closed once the dialog is gone and the page behind it answers again.
const instructionsClosed = () =>
  waitFor(() => {
    expect(screen.queryByRole("dialog", { name: "System prompt" })).toBeNull();
    setting("router.instructions").getByRole("button", { name: "Edit" });
  });

const testSessionTransport = (signal: AbortSignal): CommaApiSessionTransport => ({
  applyHeaders: () => undefined,
  credentials: "include",
  reportSessionRejection: () => undefined,
  signal,
});

const defaultAuth = (): CommaAuthContextValue => {
  const sessionController = new AbortController();
  const sessionTransport = testSessionTransport(sessionController.signal);

  return {
    apiBaseUrl: "https://api.example",
    authenticated: true,
    productLease: {
      audience: "https://api.example",
      authorityInstanceId: "test-authority",
      generation: 1,
      sessionId: "session-1",
    },
    sessionSignal: sessionController.signal,
    sessionTransport,
    signOut: vi.fn(),
    userDisplayName: "Ada",
    userEmail: "ada@example.com",
  };
};

type Scripted = ReturnType<typeof createScriptedCore>;

function installQuickControl({
  os,
  engine,
  enabled = false,
  auth,
}: {
  os: "macos" | "windows";
  engine: "live_control" | "skydive";
  enabled?: boolean;
  auth: SkydiveAuthState;
}) {
  vi.spyOn(window.navigator, "platform", "get").mockReturnValue(
    os === "windows" ? "Win32" : "MacIntel"
  );
  let preferences = appPreferencesSchema.parse({
    clientSettings: {
      ...defaultCommaClientSettings,
      quickControlComputerEngine: engine,
      quickControlComputerEnabled: enabled,
    },
    launchAtLogin: false,
    quickChatSupported: true,
    showInDock: true,
    showInMenuBar: true,
  });
  const update = vi.fn(async (patch: AppPreferencesPatch) => {
    preferences = appPreferencesSchema.parse({
      ...preferences,
      ...patch,
      clientSettings: {
        ...(preferences.clientSettings ?? defaultCommaClientSettings),
        ...patch.clientSettings,
      },
      revision: preferences.revision + 1,
    });
    return preferences;
  });
  let state = auth;
  const answer = (next: Partial<SkydiveAuthState>) =>
    vi.fn(async () => {
      state = { ...state, ...next, revision: state.revision + 1 };
      return state;
    });
  const skydive = {
    authState: createNativeStateBridgeMock(() => state),
    login: answer({ status: "pending" }),
    cancelLogin: answer({ status: "signed_out" }),
    importAuthFile: answer({ status: "signed_in", email: "lin@example.com" }),
    logout: vi.fn(async () => {
      state = { revision: state.revision + 1, status: "signed_out" };
      return state;
    }),
  };
  installNativeBridgeMock({
    appPreferences: { state: createNativeStateBridgeMock(() => preferences), update },
    os,
    platform: "electron",
    skydive,
  });
  return { update, skydive };
}

/** The app shell Settings opens over, which shows the window transparency. */
const WindowShell = () => {
  const { ref } = useCommaWindowTransparencyTarget();
  return <div data-testid="window-shell" ref={ref} />;
};

const renderSettings = (
  auth = defaultAuth(),
  appShortcutPlatform?: AppShortcutPlatform,
  core: Scripted = createScriptedCore(),
  overlayCategory?: string
) =>
  render(
    core.wrap(
      <CommaWebClientSettingsProvider>
        <CommaClientSettingsI18nProvider>
          <CommaAuthContext.Provider value={auth}>
            <RouterIdentityProvider>
              <CommaAppearanceProvider>
                <WindowShell />
                <CommaAppShortcutsProvider
                  {...(appShortcutPlatform ? { platform: appShortcutPlatform } : {})}
                >
                  {overlayCategory ? (
                    <CommaSettingsOverlayContext.Provider
                      value={{
                        open: false,
                        category: overlayCategory,
                        openSettings: () => {},
                        closeSettings: () => {},
                      }}
                    >
                      <AppSettingsRoute />
                    </CommaSettingsOverlayContext.Provider>
                  ) : (
                    <AppSettingsRoute />
                  )}
                </CommaAppShortcutsProvider>
              </CommaAppearanceProvider>
            </RouterIdentityProvider>
          </CommaAuthContext.Provider>
        </CommaClientSettingsI18nProvider>
      </CommaWebClientSettingsProvider>
    )
  );

const renderProfileSettings = (auth: CommaAuthContextValue, core: Scripted) =>
  renderSettings(auth, undefined, core);

// Only the Electron owner reports a client-settings write as pending; the web
// provider stores locally and is never in flight.
const renderElectronSettings = (auth = defaultAuth()) =>
  render(
    createScriptedCore().wrap(
      <CommaElectronClientSettingsProvider>
        <CommaClientSettingsI18nProvider>
          <CommaAuthContext.Provider value={auth}>
            <RouterIdentityProvider>
              <CommaAppearanceProvider>
                <CommaAppShortcutsProvider>
                  <AppSettingsRoute />
                </CommaAppShortcutsProvider>
              </CommaAppearanceProvider>
            </RouterIdentityProvider>
          </CommaAuthContext.Provider>
        </CommaClientSettingsI18nProvider>
      </CommaElectronClientSettingsProvider>
    )
  );

const readStoredClientSettings = () =>
  JSON.parse(localStorage.getItem(commaClientSettingsStorageKey)!);

/** Quick Chat's shortcut recorder in Keyboard shortcuts. */
const quickChatRecorder = () => screen.getByRole("button", { name: /^Quick Chat:/ });
/** A setting's row, by its id. */
const setting = (id: string) =>
  within(document.querySelector<HTMLElement>(`[data-setting-id="${id}"]`)!);
/** The options of the dropdown that is open. */
const dropdownOptions = () =>
  within(document.querySelector<HTMLElement>('[data-slot="dropdown-popover"]')!);

// The category the Settings modal was raised on (`openSettings(category)`) is passed to `renderSettings`.
/** Lane F's state as Main reports it, with today's count of suggestions shown. */
function suggestionState(shownCount: number) {
  return {
    ...offProactivityState,
    sensorStatus: "running" as const,
    accessibilityGranted: true,
    todayStats: { ...offProactivityState.todayStats, shownCount },
    authEpoch: 1,
  };
}

describe("AppSettingsRoute", () => {
  // Every test runs on the fake clock: a step that waits on time (a recorded key
  // sequence, the Notch width) moves it with `advance`.
  let user: ReturnType<typeof userEvent.setup>;
  beforeEach(() => {
    user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    installNativeBridgeMock({ platform: "electron" });
  });

  afterEach(() => {
    vi.unstubAllGlobals();
    initializeCommaI18n(["en"]);
    localStorage.clear();
  });

  it("saves the default home view and restores it when Settings reopens", async () => {
    const view = renderSettings();
    const trigger = () => setting("app.default-home-view").getByRole("button");
    expect(trigger()).toHaveTextContent("Home (default)");
    await user.click(trigger());
    expect(
      dropdownOptions().getByRole("option", { name: "Inbox" })
    ).toBeInTheDocument();
    await user.click(dropdownOptions().getByRole("option", { name: "Tasks" }));
    expect(readStoredClientSettings().defaultHomeView).toBe("tasks");
    view.unmount();
    renderSettings();
    expect(trigger()).toHaveTextContent("Tasks");
  });

  it("keeps Router threads off until Debug turns them on, and only then offers to show their replies in the chat", async () => {
    renderSettings();
    expect(
      screen.getByRole("button", { name: "General", current: "page" })
    ).toBeVisible();
    expect(
      document.querySelector('[data-setting-id="app.thread-replies-in-chat"]')
    ).toBeNull();

    await user.click(screen.getByRole("button", { name: "Debug" }));
    const threads = setting("debug.router-threads.enabled").getByRole("switch", {
      name: /Enable Router threads/,
    });
    expect(threads).not.toBeChecked();
    await user.click(threads);
    expect(threads).toBeChecked();
    expect(readStoredClientSettings().routerThreadsEnabled).toBe(true);

    await user.click(screen.getByRole("button", { name: "General" }));
    expect(
      setting("app.thread-replies-in-chat").getByRole("switch", {
        name: /Show thread replies in Router chat/,
      })
    ).not.toBeChecked();
  });

  it("keeps Whiteboard off by default and persists Debug toggles", async () => {
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Debug" }));
    const whiteboard = setting("debug.whiteboard.enabled").getByRole("switch", {
      name: /Whiteboard/,
    });
    expect(whiteboard).not.toBeChecked();
    await user.click(whiteboard);
    expect(whiteboard).toBeChecked();
    expect(readStoredClientSettings().whiteboardEnabled).toBe(true);
    await user.click(whiteboard);
    expect(whiteboard).not.toBeChecked();
    expect(readStoredClientSettings().whiteboardEnabled).toBe(false);
  });

  it("turns /new-task's remembered choices on in General, and changes what it makes there", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return resolvedWorkspace("ws-2");
        if (topic.topic === "taskRequests")
          return {
            workspace: "ws-2",
            loading: false,
            targets: [
              {
                grant_id: "trg_alex",
                workspace: {
                  id: "w_alex",
                  name: "Alex",
                  owner: { id: "u_alex", name: "Alex", email: "alex@example.com" },
                },
                remaining: 5,
              },
            ],
            people: [],
          };
        return undefined;
      },
    });
    renderSettings(defaultAuth(), undefined, core);
    const remember = setting("new-task.remember").getByRole("switch", {
      name: /Remember choice/,
    });
    expect(remember).not.toBeChecked();
    expect(screen.queryByTestId("new-task-choices")).toBeNull();

    await user.click(remember);
    await flush();
    expect(readStoredClientSettings().slashNewTaskRemember).toBe(true);

    const choices = within(await screen.findByTestId("new-task-choices"));
    await user.click(choices.getByRole("button", { name: "What to make" }));
    await user.click(screen.getByRole("menuitemradio", { name: "New request" }));
    expect(choices.getByRole("button", { name: "Send to" })).toHaveTextContent("Alex");
    expect(JSON.parse(localStorage.getItem("comma.newTaskChoice")!)).toMatchObject({
      "ws-2": { slashKind: "request", slashTargetGrantId: "trg_alex" },
    });

    await user.click(remember);
    await flush();
    expect(readStoredClientSettings().slashNewTaskRemember).toBe(false);
    expect(screen.queryByTestId("new-task-choices")).toBeNull();
  });

  it("persists Meeting controls with Reminder, visible recorder and Smart summary defaults", async () => {
    // The recorder's notch, and so its row, is the macOS app's.
    installNativeBridgeMock({ platform: "electron", os: "macos" });
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Meeting" }));
    expect(screen.getByRole("button", { name: /^Reminder/ })).toBeInTheDocument();
    const show = screen.getByRole("switch", {
      name: /Show floating recorder during meetings/,
    });
    const summary = screen.getByRole("switch", { name: /Smart summary/ });
    expect(show).toBeChecked();
    expect(summary).toBeChecked();
    await user.click(show);
    await user.click(summary);
    await flush();
    expect(readStoredClientSettings()).toMatchObject({
      meetingStartRecording: "reminder",
      meetingHideRecorder: true,
      meetingSmartSummary: false,
    });
    await user.click(show);
    await flush();
    expect(readStoredClientSettings()).toMatchObject({
      meetingHideRecorder: false,
    });
  });
  it("gates every Meeting control while a client-settings write is in flight", async () => {
    let preferences = appPreferencesSchema.parse({
      clientSettings: defaultCommaClientSettings,
      launchAtLogin: false,
      notificationSound: true,
      notifyRouterMessages: true,
      showInDock: true,
      showInMenuBar: true,
      systemNotifications: true,
    });
    let release: (() => void) | undefined;
    const inFlight = new Promise<void>((resolve) => {
      release = resolve;
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      await inFlight;
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        clientSettings: {
          ...(preferences.clientSettings ?? defaultCommaClientSettings),
          ...patch.clientSettings,
        },
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderElectronSettings();
    await user.click(screen.getByRole("button", { name: "Meeting" }));

    const start = screen.getByRole("button", { name: /^Reminder/ });
    const hide = screen.getByRole("switch", {
      name: /Show floating recorder during meetings/,
    });
    const summary = screen.getByRole("switch", { name: /Smart summary/ });
    await user.click(hide);

    // One write in flight gates the whole section, not just the control that
    // started it: the owner serialises client-settings writes.
    await flush();
    expect(hide).toBeDisabled();
    expect(summary).toBeDisabled();
    expect(start).toBeDisabled();

    release?.();
    await flush();
    expect(hide).toBeEnabled();
    expect(summary).toBeEnabled();
    expect(start).toBeEnabled();
  });

  it("shows only the account's effective desktop flags and keeps them on a failed save", async () => {
    const refused = vi.spyOn(toast, "error");
    const saving = Promise.withResolvers<null>();
    const core = createScriptedCore({
      calls: (name) =>
        name === "workspace.updateDesktopFlags" ? saving.promise : null,
    });
    const list = { status: "ready", workspaces: [] };
    core.emit("workspaces", list);
    renderSettings(undefined, undefined, core);
    await user.click(screen.getByRole("button", { name: "Debug" }));
    const suggest = () => setting("debug.proactivity.enabled").getByRole("switch");
    expect(suggest()).not.toBeChecked();
    await user.click(suggest());
    expect(suggest()).toBeDisabled();
    expect(suggest()).not.toBeChecked();
    expect(core.sentTo("workspace.updateDesktopFlags")).toEqual([
      { proactivity_enabled: true },
    ]);
    saving.reject(new Error("forbidden"));
    await flush();
    expect(refused).toHaveBeenCalledOnce();
    expect(suggest()).toBeEnabled();
    expect(suggest()).not.toBeChecked();
    act(() => core.emit("workspaces", { ...list, proactivityEnabled: true }));
    await flush();
    expect(suggest()).toBeChecked();
    act(() => core.emit("workspaces", list));
    await flush();
    expect(suggest()).not.toBeChecked();
  });

  it("does not show the retired Home Spaces & Widgets Debug toggle", async () => {
    const core = createScriptedCore({ calls: () => null });
    const list = { status: "ready", workspaces: [] };
    core.emit("workspaces", list);
    renderSettings(undefined, undefined, core);
    await user.click(screen.getByRole("button", { name: "Debug" }));
    expect(
      screen.queryByRole("switch", { name: "Enable Home Spaces & Widgets" })
    ).toBeNull();
  });

  it("hides desktop flags from guests even on a Debug link", async () => {
    window.location.hash = "#/settings?category=debug";
    try {
      renderSettings({ ...defaultAuth(), isGuest: true });
      await flush();
      expect(screen.queryByRole("button", { name: "Debug" })).toBeNull();
      expect(screen.queryByRole("switch", { name: "Enable Point to Ask" })).toBeNull();
      expect(
        screen.queryByRole("switch", { name: "Enable proactive suggestions" })
      ).toBeNull();
    } finally {
      window.location.hash = "";
    }
  });

  it("asks for a restart while Reach my computers differs from what the app started with", async () => {
    let preferences = appPreferencesSchema.parse({
      clientSettings: defaultCommaClientSettings,
      computerMeshAtLaunch: "on",
      launchAtLogin: false,
      notificationSound: true,
      notifyRouterMessages: true,
      showInDock: true,
      showInMenuBar: true,
      systemNotifications: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        clientSettings: {
          ...(preferences.clientSettings ?? defaultCommaClientSettings),
          ...patch.clientSettings,
        },
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    const relaunch = vi.fn(async () => ({ relaunching: true }));
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
        relaunch,
      },
      platform: "electron",
    });
    renderElectronSettings();
    await user.click(screen.getByRole("button", { name: "Debug" }));
    const row = () => setting("debug.computer-mesh.mode");
    const choose = async (name: string) => {
      await user.click(row().getByRole("button", { name: /Reach my computers/ }));
      await user.click(dropdownOptions().getByRole("option", { name }));
      await flush();
    };
    const pending = /Restart Comma to apply/;
    expect(row().queryByText(pending)).toBeNull();
    expect(row().queryByRole("button", { name: "Restart" })).toBeNull();

    await choose("Off");
    expect(row().getByText(pending)).toBeInTheDocument();
    await user.click(row().getByRole("button", { name: "Restart" }));
    expect(relaunch).toHaveBeenCalledTimes(1);

    // Back to what is running: nothing waits for a restart.
    await choose("On");
    await waitFor(() => expect(row().queryByText(pending)).toBeNull());
    expect(row().queryByRole("button", { name: "Restart" })).toBeNull();
  });

  describe("Quick Control Computer", () => {
    it.each(["macos", "windows"] as const)(
      "opens Debug with sign-in guidance on %s",
      async (os) => {
        installQuickControl({
          os,
          engine: "skydive",
          enabled: true,
          auth: { revision: 1, status: "signed_out" },
        });
        window.location.hash = "#/settings?category=debug";
        try {
          renderElectronSettings();
          await flush();
          expect(
            setting("debug.quick-control-computer.chatgpt").getByText(
              os === "macos"
                ? /back to Comma Live Control/
                : "Connect ChatGPT to use Quick Control Computer."
            )
          ).toBeVisible();
        } finally {
          window.location.hash = "";
        }
      }
    );

    it("keeps the sign-in error alongside recovery guidance", async () => {
      installQuickControl({
        os: "macos",
        engine: "skydive",
        enabled: true,
        auth: { revision: 1, status: "error", error: "Connection lost" },
      });
      renderElectronSettings();
      await user.click(screen.getByRole("button", { name: "Debug" }));
      await flush();
      const account = setting("debug.quick-control-computer.chatgpt");
      expect(account.getByText(/back to Comma Live Control/)).toBeVisible();
      expect(account.getByText(/Connection lost/)).toBeVisible();
    });

    it("offers Skydive on Windows, with its ChatGPT sign-in and Dry Run", async () => {
      const { update, skydive } = installQuickControl({
        os: "windows",
        engine: "skydive",
        auth: { revision: 1, status: "signed_out" },
      });
      renderElectronSettings();
      await user.click(screen.getByRole("button", { name: "Debug" }));
      await flush();

      expect(
        setting("debug.quick-control-computer.engine").getByRole("button", {
          name: /Skydive \(Direct ChatGPT\)/,
        })
      ).toBeVisible();
      const account = () => setting("debug.quick-control-computer.chatgpt");
      expect(account().getByText("Not connected")).toBeVisible();

      await user.click(account().getByRole("button", { name: "Connect ChatGPT" }));
      await flush();
      expect(skydive.login).toHaveBeenCalledOnce();
      expect(account().getByText("Finish signing in in your browser.")).toBeVisible();

      await user.click(account().getByRole("button", { name: "Cancel" }));
      await waitFor(() => {
        expect(skydive.cancelLogin).toHaveBeenCalledOnce();
        expect(
          account().getByRole("button", { name: "Import auth.json" })
        ).toBeVisible();
      });

      await user.click(account().getByRole("button", { name: "Import auth.json" }));
      await waitFor(() => {
        expect(skydive.importAuthFile).toHaveBeenCalledOnce();
        expect(account().getByText("Signed in as lin@example.com")).toBeVisible();
      });

      await user.click(account().getByRole("button", { name: "Disconnect" }));
      await waitFor(() => {
        expect(skydive.logout).toHaveBeenCalledOnce();
        expect(
          account().getByRole("button", { name: "Connect ChatGPT" })
        ).toBeVisible();
      });

      await user.click(
        setting("debug.quick-control-computer.dry-run").getByRole("switch")
      );
      await flush();
      expect(update).toHaveBeenLastCalledWith({
        clientSettings: expect.objectContaining({ quickControlComputerDryRun: true }),
      });
    });

    it("turns unrestricted control on only from the red button and off at once", async () => {
      const { update } = installQuickControl({
        os: "macos",
        engine: "skydive",
        auth: { revision: 1, status: "signed_out" },
      });
      renderElectronSettings();
      await user.click(screen.getByRole("button", { name: "Debug" }));
      await flush();
      const row = () => setting("debug.quick-control-computer.unrestricted");
      const closed = () => waitFor(() => expect(unrestrictedDialog()).toBeNull());
      expect(row().getByRole("switch")).not.toBeChecked();
      expect(row().queryByRole("alert")).toBeNull();

      await user.click(row().getByRole("switch"));
      const dialog = within(unrestrictedDialog()!);
      expect(dialog.getAllByRole("listitem")).toHaveLength(2);
      await user.keyboard("{Enter}");
      expect(unrestrictedDialog()).toBeVisible();
      await user.click(dialog.getByRole("button", { name: /^Cancel/ }));
      await closed();
      await user.click(row().getByRole("switch"));
      await user.keyboard("{Escape}");
      await closed();
      expect(update).not.toHaveBeenCalled();
      expect(row().getByRole("switch")).not.toBeChecked();

      await user.click(row().getByRole("switch"));
      await user.click(
        within(unrestrictedDialog()!).getByRole("button", { name: /I accept the risk/ })
      );
      await closed();
      expect(update).toHaveBeenLastCalledWith({
        clientSettings: expect.objectContaining({
          quickControlComputerUnrestricted: true,
        }),
      });
      await waitFor(() => expect(row().getByRole("switch")).toBeChecked());
      expect(row().getByRole("alert")).toBeVisible();

      await user.click(row().getByRole("switch"));
      await flush();
      expect(unrestrictedDialog()).toBeNull();
      expect(update).toHaveBeenLastCalledWith({
        clientSettings: expect.objectContaining({
          quickControlComputerUnrestricted: false,
        }),
      });
      await waitFor(() => expect(row().getByRole("switch")).not.toBeChecked());
    });

    it("starts at medium and saves the reasoning level only for Skydive", async () => {
      const { update } = installQuickControl({
        os: "windows",
        engine: "skydive",
        auth: { revision: 1, status: "signed_out" },
      });
      renderElectronSettings();
      await user.click(screen.getByRole("button", { name: "Debug" }));
      await flush();
      await user.click(
        setting("debug.quick-control-computer.reasoning").getByRole("button", {
          name: /Medium/,
        })
      );
      await user.click(dropdownOptions().getByRole("option", { name: "High" }));
      await flush();
      expect(update).toHaveBeenLastCalledWith({
        clientSettings: expect.objectContaining({
          quickControlComputerReasoning: "high",
        }),
      });
    });

    it("keeps Comma Live Control on macOS until Skydive is chosen", async () => {
      const { update, skydive } = installQuickControl({
        os: "macos",
        engine: "live_control",
        auth: { revision: 1, status: "signed_in", email: "lin@example.com" },
      });
      renderElectronSettings();
      await user.click(screen.getByRole("button", { name: "Debug" }));
      await flush();

      expect(
        document.querySelector(
          '[data-setting-id="debug.quick-control-computer.chatgpt"]'
        )
      ).toBeNull();
      expect(
        document.querySelector(
          '[data-setting-id="debug.quick-control-computer.reasoning"]'
        )
      ).toBeNull();
      expect(
        document.querySelector(
          '[data-setting-id="debug.quick-control-computer.unrestricted"]'
        )
      ).toBeNull();
      expect(skydive.authState.subscribe).not.toHaveBeenCalled();

      await user.click(
        setting("debug.quick-control-computer.engine").getByRole("button", {
          name: /Comma Live Control/,
        })
      );
      await user.click(
        dropdownOptions().getByRole("option", { name: "Skydive (Direct ChatGPT)" })
      );
      await flush();
      expect(update).toHaveBeenLastCalledWith({
        clientSettings: expect.objectContaining({
          quickControlComputerEngine: "skydive",
        }),
      });
      await waitFor(() =>
        expect(
          setting("debug.quick-control-computer.chatgpt").getByText(
            "Signed in as lin@example.com"
          )
        ).toBeVisible()
      );
    });
  });

  it("finds Devices by its sidebar label and opens the page", async () => {
    renderSettings();
    await flush();

    await user.click(screen.getByRole("searchbox", { name: "Search settings" }));
    await user.paste("Devices");
    const results = document.querySelector<HTMLElement>(
      '[data-slot="settings-search-results"]'
    );
    expect(results).not.toBeNull();
    await user.click(within(results!).getByRole("button", { name: /Devices/ }));
    await flush();

    expect(screen.getByRole("searchbox", { name: "Search settings" })).toHaveValue("");
    expect(screen.getByRole("button", { name: "Devices" })).toHaveAttribute(
      "data-selected",
      "true"
    );
  });

  it("opens the category named by the settings deep link", async () => {
    const previousHash = window.location.hash;
    window.location.hash = "#/settings?category=recommendations";
    try {
      renderSettings();

      // The Routines menu links here; Settings must land on Routines
      // rather than its default General category.
      await flush();
      expect(
        screen.getByRole("heading", { level: 2, name: "Daily briefing" })
      ).toBeInTheDocument();
    } finally {
      window.location.hash = previousHash;
    }
  });

  it("opens the category the modal was raised on", async () => {
    renderSettings(undefined, undefined, undefined, "recommendations");
    await flush();
    // The account menu raises Settings on a team's Members without leaving the page.
    expect(
      screen.getByRole("heading", { level: 2, name: "Daily briefing" })
    ).toBeInTheDocument();
  });

  it("loads and saves recommendations against the workspace the app works in", async () => {
    const asked: Record<string, unknown>[] = [];
    const envelope: RecommendationsValue["envelope"] = {
      settings: {
        autoEnableNewSources: true,
        schedule: { enabled: true, hour: 8, minute: 0, timezone: "Etc/UTC" },
        sourcesCheckedAt: "2026-08-18T00:00:00Z",
        sourceRevision: 1,
        sources: [
          {
            appId: "github",
            appName: "GitHub",
            connectionId: "mpb-1",
            enabled: true,
            kind: "composio",
            label: "github",
          },
        ],
      },
      snapshot: null,
      state: "empty",
    };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return resolvedWorkspace("ws-2");
        if (topic.topic !== "recommendations") return undefined;
        asked.push(topic);
        return {
          workspace: "ws-2",
          envelope,
          failure: null,
          discovering: false,
          refreshing: false,
        } satisfies RecommendationsValue;
      },
    });

    renderSettings(undefined, undefined, core);
    await user.click(screen.getByRole("button", { name: "Briefing" }));
    await flush();
    // Settings asks the core for the briefing of the workspace the app works in.
    expect(asked.map(({ workspace }) => workspace)).toEqual(["ws-2"]);
    const source = screen.getByRole("switch", { name: "GitHub" });
    await user.click(source);

    await flush();
    // A source toggle writes that one flag beside the unchanged schedule; it
    // never echoes the whole source list or the read-only projection fields.
    expect(core.sentTo("recommendations.updateSettings")).toEqual([
      {
        workspace: "ws-2",
        patch: {
          autoEnableNewSources: true,
          schedule: { enabled: true, hour: 8, minute: 0, timezone: "Etc/UTC" },
          sources: [{ connectionId: "mpb-1", enabled: false }],
        },
      },
    ]);
  });

  it.each([0, 2])(
    "does not choose a Telegram target when the account has %i workspaces",
    async () => {
      // The core refuses to choose among none or several workspaces: it names none, and says it failed.
      const core = createScriptedCore({
        values: (topic): TelegramValue | undefined =>
          topic.topic === "telegram"
            ? {
                workspace: null,
                state: null,
                attempt: null,
                checks: 0,
                error: true,
                busy: false,
              }
            : undefined,
      });
      renderSettings(undefined, undefined, core);
      await user.click(screen.getByRole("button", { name: "Channels" }));
      await flush();
      expect(
        telegramSettings().getByRole("button", { name: "Connect" })
      ).toBeDisabled();
      expect(core.sentTo("telegram.connect")).toEqual([]);
      expect(screen.queryByText("Comma workspace")).not.toBeInTheDocument();
    }
  );

  it.each([false])(
    "shows a completed Telegram OIDC reconnect from active=%s without reloading Settings",
    async (active) => {
      const openExternal = vi.fn(async () => ({ ok: true as const }));
      installNativeBridgeMock({
        platform: "electron",
        shell: { openExternal },
      });
      const integration = (reconnected: boolean): TelegramIntegration => ({
        bot_url: "https://t.me/CommaTestBot",
        bot_username: "CommaTestBot",
        configured: true,
        connection_active: reconnected || active,
        link: {
          connected_at: reconnected ? 1_788_400_100 : 1_788_400_000,
          telegram_user_id: reconnected ? "525252" : "424242",
          telegram_username: reconnected ? "grace" : "ada",
          updated_at: reconnected ? 1_788_400_100 : 1_788_400_000,
        },
        official_login_available: true,
        workspace_id: "ws-1",
        workspace_name: "Main",
      });
      let telegram: TelegramValue = {
        workspace: "ws-1",
        state: integration(false),
        attempt: null,
        checks: 0,
        error: false,
        busy: false,
      };
      const core = createScriptedCore({
        values: (topic) => (topic.topic === "telegram" ? telegram : undefined),
        calls: (name) => {
          if (name !== "telegram.connect") return null;
          telegram = { ...telegram, attempt: "reconnect", busy: true };
          core.changed("telegram");
          return {
            authorizationUrl: "https://oauth.telegram.org/auth?state=reconnect",
          };
        },
      });
      renderSettings(undefined, undefined, core);
      await user.click(screen.getByRole("button", { name: "Channels" }));
      await flush();
      expect(screen.getByText("@ada")).toBeInTheDocument();
      expect(
        telegramSettings().getByText(active ? "Connected" : "Needs attention")
      ).toBeInTheDocument();
      const settingsSearch = screen.getByRole("searchbox", { name: "Search settings" });
      await user.click(settingsSearch);
      await user.paste("Disconnect");
      expect(
        document.querySelector('[data-slot="settings-search-results"]')
      ).toHaveTextContent("Telegram");
      await user.clear(settingsSearch);

      await user.click(telegramSettings().getByRole("button", { name: "Manage" }));
      await user.click(screen.getByRole("menuitem", { name: "Reconnect" }));
      expect(openExternal).not.toHaveBeenCalled();
      await user.click(screen.getByRole("button", { name: "Cancel" }));
      expect(openExternal).not.toHaveBeenCalled();
      await user.click(telegramSettings().getByRole("button", { name: "Manage" }));
      await user.click(screen.getByRole("menuitem", { name: "Reconnect" }));
      await user.click(screen.getByRole("button", { name: "Reconnect" }));
      await flush();
      expect(core.sentTo("telegram.connect")).toHaveLength(1);
      expect(openExternal).toHaveBeenCalledWith({
        url: "https://oauth.telegram.org/auth?state=reconnect",
      });
      // The core follows the login until the new link shows.
      telegram = { ...telegram, state: integration(true), attempt: null, busy: false };
      act(() => core.changed("telegram"));
      await flush();

      expect(screen.getByText("@grace")).toBeInTheDocument();
      expect(telegramSettings().getByRole("button", { name: "Manage" })).toBeEnabled();
      expect(telegramSettings().getByText("Connected")).toBeInTheDocument();
    }
  );

  it("closes the name dialog once a name is asked for, and says so when the server refuses it", async () => {
    const refused = vi.spyOn(toast, "error");
    const core = createScriptedCore({
      values: (topic): ProfileValue | undefined =>
        topic.topic === "profile"
          ? {
              status: "ready",
              profile: { email: "ada@example.com", id: "usr_ada", name: "Ada" },
            }
          : undefined,
      calls: (name) => {
        // The core shows the name at once and the saved one again; the view only hears the refusal.
        if (name === "profile.update") throw new Error("refused");
        return null;
      },
    });
    renderProfileSettings(defaultAuth(), core);
    await user.click(screen.getByRole("button", { name: "Profile" }));
    await flush();
    await user.click(screen.getByRole("button", { name: "Edit name: Ada" }));
    const input = screen.getByRole("textbox", { name: "Name" });
    await user.clear(input);
    await user.type(input, "Grace");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.queryByRole("textbox", { name: "Name" })).not.toBeInTheDocument();
    await flush();
    expect(core.sentTo("profile.update")).toEqual([{ name: "Grace" }]);
    expect(refused).toHaveBeenCalledWith(
      "Could not save your profile. Please try again."
    );
  });

  it("deletes the account with the mailed code, after renewal is turned off", async () => {
    const profile: ProfileValue = {
      status: "ready",
      profile: { email: "ada@example.com", id: "usr_ada", name: "Ada" },
    };
    let renewing = true;
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "profile" ? profile : undefined),
      calls: (name, params) => {
        if (name === "accountDeletion.requestCode") {
          if (renewing)
            throw Object.assign(new Error("subscription_active"), {
              code: "subscription_active",
            });
          return { challengeId: "chl-1" };
        }
        if (name === "accountDeletion.delete") {
          if ((params as { code: string }).code !== "123456")
            throw Object.assign(new Error("invalid_verification_code"), {
              code: "invalid_verification_code",
            });
          return null;
        }
        return null;
      },
    });
    renderProfileSettings(defaultAuth(), core);
    await user.click(screen.getByRole("button", { name: "Profile" }));
    await flush();

    // Delete account sits in its own section, apart from the account's other rows.
    const danger = within(screen.getByRole("region", { name: "Danger zone" }));
    expect(danger.getByRole("button", { name: "Delete account" })).toBeInTheDocument();
    expect(danger.queryByRole("button", { name: "Sign out" })).toBeNull();
    await user.click(
      setting("account.delete").getByRole("button", { name: "Delete account" })
    );
    // An account with no team workspace is told nothing about organizations.
    expect(screen.queryByText(/company workspaces/)).toBeNull();
    await user.click(screen.getByRole("button", { name: "Continue" }));
    // The code goes only once the account email is typed.
    const typed = await screen.findByRole("textbox", { name: "Account email" });
    expect(screen.getByRole("button", { name: "Send code" })).toBeDisabled();
    await user.type(typed, "someone@example.com");
    expect(screen.getByRole("button", { name: "Send code" })).toBeDisabled();
    await user.clear(typed);
    await user.type(typed, "Ada@Example.com");
    await user.click(screen.getByRole("button", { name: "Send code" }));
    await flush();
    // A subscription that still renews: the person is sent to billing first.
    expect(
      screen.getByRole("dialog", { name: "Cancel your subscription first" })
    ).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Cancel" }));

    renewing = false;
    await user.click(
      setting("account.delete").getByRole("button", { name: "Delete account" })
    );
    await user.click(screen.getByRole("button", { name: "Continue" }));
    await user.type(
      await screen.findByRole("textbox", { name: "Account email" }),
      "ada@example.com"
    );
    await user.click(screen.getByRole("button", { name: "Send code" }));
    await flush();
    const code = await screen.findByRole("textbox", { name: "Verification code" });
    await user.type(code, "000000");
    await user.click(screen.getByRole("button", { name: "Confirm deletion" }));
    await flush();
    expect(screen.getByText("That code is wrong or has expired.")).toBeInTheDocument();

    await user.clear(code);
    await user.type(code, "123456");
    await user.click(screen.getByRole("button", { name: "Confirm deletion" }));
    await flush();
    expect(core.sentTo("accountDeletion.delete")).toEqual([
      { challengeId: "chl-1", code: "000000" },
      { challengeId: "chl-1", code: "123456" },
    ]);
    await waitFor(() =>
      expect(screen.queryByRole("dialog", { name: "Delete account" })).toBeNull()
    );
  });

  it("says team workspaces stay with their organizations, and stops a sole owner from deleting the account", async () => {
    const profile: ProfileValue = {
      status: "ready",
      profile: { email: "ada@example.com", id: "usr_ada", name: "Ada" },
    };
    let joinedGlobex = false;
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "profile") return profile;
        if (topic.topic === "workspaces")
          return {
            status: "ready",
            workspaces: [
              {
                id: "ws_personal",
                groupId: "grp_personal",
                name: "Personal",
                kind: "standard",
              },
              { id: "ws_acme", groupId: "grp_acme", name: "Acme", kind: "team" },
              ...(joinedGlobex
                ? [
                    {
                      id: "ws_globex",
                      groupId: "grp_globex",
                      name: "Globex",
                      kind: "team",
                    },
                  ]
                : []),
            ],
          };
        return undefined;
      },
      calls: (name) => {
        if (name === "accountDeletion.requestCode")
          throw Object.assign(new Error("sole_owner_must_transfer"), {
            code: "sole_owner_must_transfer",
            detail: { orgs: ["Acme"] },
          });
        return null;
      },
    });
    renderProfileSettings(defaultAuth(), core);
    await user.click(screen.getByRole("button", { name: "Profile" }));
    await flush();

    await user.click(
      setting("account.delete").getByRole("button", { name: "Delete account" })
    );
    const confirm = within(screen.getByRole("dialog", { name: "Delete account" }));
    expect(
      confirm.getByText(
        "Deleting your account deletes only your personal workspaces. The company workspace Acme belongs to its organization: its history and files stay there, and your access to it ends."
      )
    ).toBeInTheDocument();

    joinedGlobex = true;
    act(() => core.changed("workspaces"));
    await flush();
    expect(
      confirm.getByText(
        "Deleting your account deletes only your personal workspaces. The company workspaces Acme and Globex belong to their organizations: their history and files stay there, and your access to them ends."
      )
    ).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Continue" }));
    await user.type(
      await screen.findByRole("textbox", { name: "Account email" }),
      "ada@example.com"
    );
    await user.click(screen.getByRole("button", { name: "Send code" }));
    await flush();
    // The only owner of an organization is told to transfer it first, and cannot go on to the code.
    const blocked = within(
      screen.getByRole("dialog", { name: "Transfer ownership first" })
    );
    expect(
      blocked.getByText(
        "You are the only owner of Acme. Transfer ownership of the organization to another member, then delete your account."
      )
    ).toBeInTheDocument();
    expect(blocked.queryByRole("textbox")).toBeNull();
    expect(blocked.queryByRole("button", { name: "Send code" })).toBeNull();
    await user.click(blocked.getByRole("button", { name: "Close" }));
    await waitFor(() =>
      expect(
        screen.queryByRole("dialog", { name: "Transfer ownership first" })
      ).toBeNull()
    );
    expect(core.sentTo("accountDeletion.requestCode")).toHaveLength(1);
    expect(core.sentTo("accountDeletion.delete")).toEqual([]);
  });

  it("changes the email with a code from the current and the new mailbox", async () => {
    const profile: ProfileValue = {
      status: "ready",
      profile: { email: "ada@work.example", id: "usr_ada", name: "Ada" },
    };
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "profile" ? profile : undefined),
      calls: (name, params) => {
        if (name === "emailChange.requestCode") return { challengeId: "current-1" };
        if (name === "emailChange.requestNewCode") {
          if ((params as { email: string }).email === "taken@example.com")
            throw Object.assign(new Error("email_pending_deletion"), {
              code: "email_pending_deletion",
              detail: {
                error: "email_pending_deletion",
                deletion_scheduled_at: "2026-11-08T12:00:00Z",
              },
            });
          return { challengeId: "new-1" };
        }
        if (name === "emailChange.confirm") return { email: "ada@home.example" };
        return null;
      },
    });
    renderProfileSettings(defaultAuth(), core);
    await user.click(screen.getByRole("button", { name: "Profile" }));
    await flush();

    await user.click(
      setting("account.email").getByRole("button", { name: "Change email" })
    );
    await user.click(screen.getByRole("button", { name: "Send code" }));
    await flush();
    await user.type(
      await screen.findByRole("textbox", { name: "Verification code" }),
      "111111"
    );
    await user.click(screen.getByRole("button", { name: "Continue" }));

    await user.type(
      await screen.findByRole("textbox", { name: "New email" }),
      "taken@example.com"
    );
    await user.click(screen.getByRole("button", { name: "Send code" }));
    await advance(50);
    // The first code was used up: the change starts again from the current mailbox.
    expect(
      screen.getByText(
        "The account with this email is waiting to be deleted. You can use this email after Nov 8, 2026. Sign in with this email to cancel the deletion."
      )
    ).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Send code" }));
    await flush();
    await user.type(
      await screen.findByRole("textbox", { name: "Verification code" }),
      "111111"
    );
    await user.click(screen.getByRole("button", { name: "Continue" }));
    await user.type(
      await screen.findByRole("textbox", { name: "New email" }),
      "ada@home.example"
    );
    await user.click(screen.getByRole("button", { name: "Send code" }));
    await flush();
    await user.type(
      await screen.findByRole("textbox", { name: "Verification code" }),
      "222222"
    );
    await user.click(screen.getByRole("button", { name: "Change email" }));
    await flush();

    expect(core.sentTo("emailChange.requestNewCode")).toEqual([
      { email: "taken@example.com", challengeId: "current-1", code: "111111" },
      { email: "ada@home.example", challengeId: "current-1", code: "111111" },
    ]);
    expect(core.sentTo("emailChange.confirm")).toEqual([
      { challengeId: "new-1", code: "222222" },
    ]);
    await waitFor(() =>
      expect(screen.queryByRole("dialog", { name: "Change email" })).toBeNull()
    );
  });

  it.each(["en", "zh-CN"] as const)(
    "opens the crop dialog before uploading a chosen avatar in %s",
    async (locale) => {
      onTestFinished(() => {
        initializeCommaI18n(["en"]);
      });
      localStorage.setItem(
        commaClientSettingsStorageKey,
        JSON.stringify({ ...defaultCommaClientSettings, localePreference: locale })
      );
      const zh = locale === "zh-CN";
      const choose = zh ? "选择图片" : "Choose image";
      const crop = zh ? "裁切头像" : "Crop avatar";
      const inputClick = vi.spyOn(HTMLInputElement.prototype, "click");
      // The avatar image is read through the session's API, not the core.
      vi.stubGlobal(
        "fetch",
        vi.fn(async (input: RequestInfo | URL) => {
          const url = new URL(input.toString(), "https://api.example");
          if (!url.pathname.startsWith("/v1/comma/me/avatar/"))
            throw new Error(`Unexpected request: ${url.pathname}`);
          return new Response("existing-avatar", {
            headers: { "content-type": "image/png" },
            status: 200,
          });
        })
      );
      const core = createScriptedCore({
        values: (topic): ProfileValue | undefined =>
          topic.topic === "profile"
            ? {
                status: "ready",
                profile: {
                  avatar_id: "avt_existing",
                  email: "ada@example.com",
                  id: "usr_ada",
                  name: "Ada",
                },
              }
            : undefined,
      });

      renderProfileSettings(defaultAuth(), core);

      await user.click(
        screen.getByRole("button", { name: zh ? "个人资料" : "Profile" })
      );
      await flush();
      const avatarButton = screen.getByRole("button", {
        name: choose,
      });
      expect(avatarButton.querySelector(".comma-user-avatar")).toBeInTheDocument();
      expect(
        screen.queryByRole("button", { name: zh ? "移除" : "Remove" })
      ).not.toBeInTheDocument();
      await user.click(avatarButton);
      expect(inputClick).toHaveBeenCalledOnce();

      await flush();
      const fileInput = screen.getByLabelText(choose, {
        selector: 'input[type="file"]',
      });
      // Files between the old 100 KB bound and 2 MB are now accepted.
      const avatar = new File([new Uint8Array(1024 * 1024)], "avatar.png", {
        type: "image/png",
      });
      await user.upload(fileInput, avatar);

      await flush();
      const cropDialog = screen.getByRole("dialog", { name: crop });
      expect(
        within(cropDialog).getByRole("slider", { name: zh ? "缩放" : "Zoom" })
      ).toBeInTheDocument();
      expect(core.sentTo("profile.uploadAvatar")).toEqual([]);

      await user.click(screen.getByRole("button", { name: zh ? /取消/ : /Cancel/ }));
      await flush();
      expect(screen.queryByRole("dialog", { name: crop })).not.toBeInTheDocument();
      expect(core.sentTo("profile.uploadAvatar")).toEqual([]);
    }
  );

  it.each([
    { platform: "MacIntel", os: "macos", key: "Cmd" },
    { platform: "Win32", os: "windows", key: "Ctrl" },
  ] as const)(
    "shows Quick Chat's $key shortcut when Main supports it",
    async ({ platform, os, key }) => {
      vi.spyOn(window.navigator, "platform", "get").mockReturnValue(platform);
      const { unmount } = renderSettings();
      await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
      await flush();
      expect(screen.queryByText("Quick Chat")).not.toBeInTheDocument();
      unmount();

      installNativeBridgeMock({
        appPreferences: {
          state: createNativeStateBridgeMock(() =>
            appPreferencesSchema.parse({
              ...defaultAppPreferences,
              quickChatSupported: true,
            })
          ),
        },
        os,
        platform: "electron",
      });
      renderSettings();
      await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
      await flush();
      expect(screen.getByText("Quick Chat")).toBeVisible();
      expect(screen.getByRole("button", { name: `Quick Chat: ${key}` })).toBeVisible();
    }
  );

  it("records the modifier or chord that opens Quick Chat", async () => {
    // macOS's keys: where the suite runs decides the platform's own otherwise.
    vi.spyOn(window.navigator, "platform", "get").mockReturnValue("MacIntel");
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() =>
          appPreferencesSchema.parse({
            ...defaultAppPreferences,
            quickChatSupported: true,
          })
        ),
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
    await flush();

    // Option alone: a double tap of it.
    await user.click(quickChatRecorder());
    await user.keyboard("{Alt}");
    await flush();
    expect(readStoredClientSettings().quickChatShortcut).toEqual({ tap: "alt" });
    expect(
      setting("keyboard.quick-chat").getByText(/Double-tap ⌥ and speak/)
    ).toBeVisible();

    // A chord.
    await user.click(quickChatRecorder());
    await user.keyboard("{Alt>}{Shift>}[Space]{/Shift}{/Alt}");
    await advance(16);
    expect(readStoredClientSettings().quickChatShortcut).toEqual({
      key: "space",
      modifiers: { alt: true, control: false, meta: false, shift: true },
    });
    expect(
      setting("keyboard.quick-chat").getByText(/Press ⌥⇧Space and speak/)
    ).toBeVisible();

    // Clearing returns to the platform's own double tap of ⌘, stored as none.
    await user.click(quickChatRecorder());
    await user.click(screen.getByRole("button", { name: "Clear shortcut" }));
    await flush();
    expect(readStoredClientSettings().quickChatShortcut).toBeNull();
    expect(quickChatRecorder()).toHaveAccessibleName("Quick Chat: Cmd");
  });

  it("turns Quick Chat off where this Mac can run it, and drops its shortcut", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      quickChatSupported: true,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await flush();

    const quickChat = screen.getByRole("switch", { name: "Quick Chat" });
    // Existing preference files predate the switch; Quick Chat stays on.
    expect(quickChat).toBeChecked();

    await user.click(quickChat);
    await flush();
    expect(quickChat).not.toBeChecked();
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { quickChatEnabled: false },
    ]);

    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
    await flush();
    expect(
      screen.queryByRole("button", { name: /^Quick Chat:/ })
    ).not.toBeInTheDocument();
  });

  it("shows the Router's reply style in General and asks the core to save a new one", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return resolvedWorkspace("ws-2");
        if (topic.topic === "router" && topic.workspace === "ws-2")
          return { agent: "router", name: "Comma", reply_style: "default" };
        return undefined;
      },
    });
    renderSettings(undefined, undefined, core);
    await flush();

    const trigger = setting("replies.style").getByRole("button", {
      name: /Reply style/,
    });
    expect(trigger).toHaveTextContent("Standard");
    await user.click(trigger);
    await user.click(dropdownOptions().getByRole("option", { name: "Chat" }));
    await flush();
    expect(core.sentTo("models.setReplyStyle")).toEqual([
      { workspace: "ws-2", style: "chat" },
    ]);
  });

  it("defaults the Router reply style to Chat when the Router record omits it", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return resolvedWorkspace("ws-2");
        if (topic.topic === "router" && topic.workspace === "ws-2")
          return { agent: "router", name: "Comma" };
        return undefined;
      },
    });
    renderSettings(undefined, undefined, core);
    await flush();
    expect(
      setting("replies.style").getByRole("button", { name: /Reply style/ })
    ).toHaveTextContent("Chat");
  });

  it("turns Share location on only once the system lets Comma read the location", async () => {
    let answer: "allow" | "deny" = "deny";
    stubProperty(navigator, "geolocation", {
      value: {
        getCurrentPosition: (
          ok: (position: GeolocationPosition) => void,
          fail: (error: GeolocationPositionError) => void
        ) =>
          answer === "allow"
            ? ok({
                coords: { latitude: 35.6812, longitude: 139.7671, accuracy: 30 },
                timestamp: 1_794_000_000_000,
              } as GeolocationPosition)
            : fail({ code: 1, PERMISSION_DENIED: 1 } as GeolocationPositionError),
        watchPosition: () => 1,
        clearWatch: () => undefined,
      },
    });
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "locationSharing" ? { enabled: false } : undefined,
    });
    renderSettings(undefined, undefined, core);
    await flush();
    await user.click(screen.getByRole("button", { name: "Privacy" }));
    await flush();

    const toggle = setting("location.share").getByRole("switch", {
      name: /Share location/,
    });
    await user.click(toggle);
    await flush();
    expect(core.sentTo("locationSharing.set")).toEqual([]);
    setting("location.share").getByText(/Location is off for Comma/);

    answer = "allow";
    await user.click(toggle);
    await flush();
    expect(core.sentTo("locationSharing.set")).toEqual([{ enabled: true }]);
    expect(core.sentTo("locationSharing.report")).toEqual([
      {
        position: {
          latitude: 35.6812,
          longitude: 139.7671,
          accuracy: 30,
          readAt: 1_794_000_000_000,
        },
      },
    ]);
  });

  it("offers the Permissions page's System Settings button for Share location while macOS refuses Comma", async () => {
    const requestLocationAuthorization = vi.fn(async () => "denied" as const);
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      appPreferences: {
        requestLocationAuthorization,
        state: createNativeStateBridgeMock(() =>
          appPreferencesSchema.parse({
            launchAtLogin: false,
            showInDock: true,
            showInMenuBar: true,
            systemLocationStatus: "denied",
          })
        ),
      },
    });
    stubProperty(navigator, "geolocation", {
      value: {
        getCurrentPosition: vi.fn(),
        watchPosition: () => 1,
        clearWatch: () => undefined,
      },
    });
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "locationSharing" ? { enabled: false } : undefined,
    });
    renderSettings(undefined, undefined, core);
    await flush();
    await user.click(screen.getByRole("button", { name: "Privacy" }));
    await flush();

    // No switch that reads as on while nothing can be sent: the one action
    // that can change it, as on the Permissions page.
    const row = setting("location.share");
    expect(row.queryByRole("switch")).toBeNull();
    await user.click(row.getByRole("button", { name: "Open System Settings" }));
    await flush();
    expect(requestLocationAuthorization).toHaveBeenCalledOnce();
    // The person asked for it: on, waiting for macOS.
    expect(core.sentTo("locationSharing.set")).toEqual([{ enabled: true }]);
  });

  it("says so on the row when a permission's window did not open", async () => {
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      appPreferences: {
        requestMicrophoneAuthorization: vi.fn(async () => "unknown" as const),
        state: createNativeStateBridgeMock(() =>
          appPreferencesSchema.parse({
            launchAtLogin: false,
            showInDock: true,
            showInMenuBar: true,
            systemMicrophoneStatus: "notDetermined",
          })
        ),
      },
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: /^Permissions$/ }));
    await flush();
    await user.click(
      setting("permissions.microphone").getByRole("button", { name: "Allow" })
    );
    await flush();
    await waitFor(() =>
      setting("permissions.microphone").getByText(
        "Couldn’t open the permission window. Try again."
      )
    );
  });

  it("edits the Router's system prompt beside the reply style, and resets it", async () => {
    let held = { content: "", hash: "h0" };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return resolvedWorkspace("ws-2");
        if (topic.topic === "router" && topic.workspace === "ws-2")
          return { agent: "router", name: "Comma", reply_style: "chat" };
        return undefined;
      },
      calls: (name, params) => {
        if (name === "systemFiles.instructions") return held;
        if (name !== "systemFiles.writeInstructions") return null;
        const { content, expectedHash } = params as {
          content: string;
          expectedHash?: string;
        };
        if (expectedHash !== held.hash)
          throw Object.assign(new Error("changed"), { code: "conflict", status: 409 });
        held = { content, hash: `h-${content}` };
        return held;
      },
    });
    renderSettings(undefined, undefined, core);
    await flush();
    const edit = () =>
      setting("router.instructions").getByRole("button", { name: "Edit" });
    const field = () =>
      within(instructionsDialog()).getByRole("textbox", { name: "System prompt" });

    await user.click(edit());
    await user.type(field(), "Be brief.");
    await user.click(
      within(instructionsDialog()).getByRole("button", { name: /Save/ })
    );
    await instructionsClosed();
    expect(core.sentTo("systemFiles.writeInstructions")).toEqual([
      { group: "grp_ws-2", content: "Be brief.", expectedHash: "h0" },
    ]);
    // The prompt adds to the reply style; it does not replace it.
    expect(
      document.querySelector('[data-setting-id="replies.style"]')
    ).toHaveTextContent("Chat");

    // Drive saved it meanwhile: the save is refused and the typed text stays for a save over it.
    held = { content: "From Drive.", hash: "h2" };
    await user.click(edit());
    expect(field()).toHaveValue("Be brief.");
    await user.type(field(), " Always.");
    await user.click(
      within(instructionsDialog()).getByRole("button", { name: /Save/ })
    );
    await waitFor(() =>
      expect(
        within(instructionsDialog()).getByText(
          "The system prompt changed elsewhere. Your text is kept; save again to replace it."
        )
      ).toBeInTheDocument()
    );
    expect(field()).toHaveValue("Be brief. Always.");

    // Reset clears it.
    await user.click(
      within(instructionsDialog()).getByRole("button", { name: /Reset/ })
    );
    await instructionsClosed();
    expect(held.content).toBe("");
  });

  it("offers a guest no reply style, which belongs to an account's Router", () => {
    renderSettings({ ...defaultAuth(), isGuest: true, userId: "usr_guest" });
    expect(screen.queryByText("Reply style")).toBeNull();
  });

  it("replays the onboarding from General for an account that finished it", async () => {
    localStorage.setItem(
      commaClientSettingsStorageKey,
      JSON.stringify({
        ...structuredClone(defaultCommaClientSettings),
        onboardingCompletedUserIds: ["usr_other", "usr_ada"],
      })
    );
    renderSettings({ ...defaultAuth(), userId: "usr_ada" });

    await flush();
    const row = screen.getByText("Replay onboarding");
    await user.click(
      within(row.closest("[data-setting-id]") as HTMLElement).getByRole("button", {
        name: "Replay",
      })
    );
    // Forgetting the completion is what brings the onboarding back.
    await flush();
    expect(readStoredClientSettings().onboardingCompletedUserIds).toEqual([
      "usr_other",
    ]);
  });

  it("keeps the privacy switches on a Privacy page of their own, which search and a link find", async () => {
    renderSettings();
    expect(
      screen.queryByRole("switch", { name: "Send usage analytics and error reports" })
    ).toBeNull();
    const settingsSearch = screen.getByRole("searchbox", { name: "Search settings" });
    await user.click(settingsSearch);
    await user.paste("遥测");
    expect(
      document.querySelector('[data-slot="settings-search-results"]')
    ).toHaveTextContent("Send usage analytics and error reports");
    await user.clear(settingsSearch);
    window.location.hash = "#/settings?category=privacy";
    window.dispatchEvent(new HashChangeEvent("hashchange"));
    await flush();
    expect(
      screen.getByRole("heading", { level: 1, name: "Privacy" })
    ).toBeInTheDocument();
  });

  it("sends usage analytics by default and stores the switch on this device, for guests too", async () => {
    renderSettings({ ...defaultAuth(), isGuest: true, userId: "usr_guest" });
    await user.click(screen.getByRole("button", { name: "Privacy" }));
    const analytics = screen.getByRole("switch", {
      name: "Send usage analytics and error reports",
    });
    expect(analytics).toBeChecked();
    await user.click(analytics);
    await flush();
    expect(readStoredClientSettings().usageAnalyticsEnabled).toBe(false);
  });

  it("offers a guest no onboarding to replay", () => {
    renderSettings({ ...defaultAuth(), isGuest: true, userId: "usr_guest" });
    expect(screen.queryByText("Replay onboarding")).toBeNull();
  });

  it.each([
    ["en", "Keyboard shortcuts", "Clear shortcut"],
    ["zh-CN", "键盘快捷键", "清除快捷键"],
  ] as const)(
    "names both shortcut clear buttons in %s",
    async (locale, category, clear) => {
      onTestFinished(() => {
        initializeCommaI18n(["en"]);
      });
      localStorage.setItem(
        commaClientSettingsStorageKey,
        JSON.stringify({ ...defaultCommaClientSettings, localePreference: locale })
      );
      renderSettings();
      await user.click(screen.getByRole("button", { name: category }));
      await flush();
      for (const id of ["keyboard.open-comma", "keyboard.go-inbox"]) {
        const row = setting(id);
        await user.click(row.getByRole("button"));
        const button = row.getByRole("button", { name: clear });
        expect(button).toHaveAttribute("title", clear);
        expect(button).toHaveAttribute("aria-label", clear);
        await user.keyboard("{Escape}");
      }
    }
  );

  it("customizes general shortcuts and can reset them to defaults", async () => {
    renderSettings();

    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
    expect(
      screen.getByRole("heading", { level: 2, name: "Navigation" })
    ).toBeInTheDocument();
    const inbox = setting("keyboard.go-inbox");
    const inboxShortcut = inbox.getByRole("button", {
      name: "Go to Inbox: G then I",
    });
    await flush();
    expect(inboxShortcut).toBeEnabled();
    await user.click(inboxShortcut);
    // A two-key sequence is kept once the keys pause.
    await user.keyboard("gx");
    await advance(APP_KEYBINDING_SEQUENCE_TIMEOUT_MS);

    expect(
      inbox.getByRole("button", { name: "Go to Inbox: G then X" })
    ).toBeInTheDocument();
    expect(readStoredClientSettings().appShortcutOverrides).toEqual({
      "go-inbox": { kind: "sequence", codes: ["KeyG", "KeyX"] },
    });

    const reset = screen.getByRole("button", { name: "Reset all to defaults" });
    expect(reset).toBeEnabled();
    await user.click(reset);
    // Stored as no overrides, which the shortcuts provider reads back
    // (commaAppShortcuts.test.tsx).
    expect(readStoredClientSettings().appShortcutOverrides).toEqual({});
    expect(
      inbox.getByRole("button", { name: "Go to Inbox: G then I" })
    ).toBeInTheDocument();
    expect(reset).toBeDisabled();
  });

  it("rejects app and Open Comma collisions in both editing directions", async () => {
    renderSettings();

    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
    await flush();
    const appShortcut = screen.getByRole("button", {
      name: /Search: (?:Command|Control) \+ K/,
    });
    const appUsesCommand = appShortcut.getAttribute("aria-label")?.includes("Command");
    await user.click(appShortcut);
    await user.keyboard("{Alt>}[Comma]{/Alt}");

    expect(
      screen.getByRole("button", {
        name: /Search: (?:Command|Control) \+ K/,
      })
    ).toBeInTheDocument();
    await flush();
    expect(
      screen.getByText("This shortcut is already used by another command.")
    ).toHaveAttribute("role", "alert");

    await user.click(screen.getByRole("button", { name: "Open Comma: Alt + ," }));
    await user.keyboard(appUsesCommand ? "{Meta>}k{/Meta}" : "{Control>}k{/Control}");
    await flush();

    expect(
      screen.getByRole("button", { name: "Open Comma: Alt + ," })
    ).toBeInTheDocument();
    expect(readStoredClientSettings().openCommaShortcut).toEqual(
      defaultCommaClientSettings.openCommaShortcut
    );
    expect(
      screen.getAllByText("This shortcut is already used by another command.")
    ).toHaveLength(2);
  });

  it("clears a stale app conflict after the conflicting binding is removed", async () => {
    renderSettings();

    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
    const inbox = setting("keyboard.go-inbox");
    const inboxShortcut = inbox.getByRole("button", {
      name: "Go to Inbox: G then I",
    });
    await flush();
    expect(inboxShortcut).toBeEnabled();
    await user.click(inboxShortcut);
    await user.keyboard("gx");
    await advance(APP_KEYBINDING_SEQUENCE_TIMEOUT_MS);
    const customizedInbox = inbox.getByRole("button", {
      name: "Go to Inbox: G then X",
    });
    expect(readStoredClientSettings().appShortcutOverrides).toEqual({
      "go-inbox": { kind: "sequence", codes: ["KeyG", "KeyX"] },
    });

    // Three keys end a sequence at once: G X X starts with Inbox's G X.
    const plugins = setting("keyboard.go-plugins");
    await user.click(plugins.getByRole("button", { name: "Go to Plugin: G then P" }));
    await user.keyboard("gxx");
    expect(
      plugins.getByText("This shortcut is already used by another command.")
    ).toHaveAttribute("role", "alert");

    await user.click(customizedInbox);
    await user.click(inbox.getByRole("button", { name: "Clear shortcut" }));

    expect(
      screen.queryByText("This shortcut is already used by another command.")
    ).not.toBeInTheDocument();
  });

  it("disables the app default that collides with a stored Open Comma shortcut", async () => {
    const openCommaShortcut = {
      key: "k",
      modifiers: { alt: false, control: false, meta: true, shift: false },
    };
    localStorage.setItem(
      commaClientSettingsStorageKey,
      JSON.stringify({
        ...structuredClone(defaultCommaClientSettings),
        openCommaShortcut,
      })
    );

    renderSettings(defaultAuth(), "macos");
    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));

    await flush();
    expect(
      screen.getByRole("button", {
        name: "Search: Not set",
      })
    ).toBeInTheDocument();
    expect(readStoredClientSettings().appShortcutOverrides).toEqual({
      "go-search": null,
    });
    expect(readStoredClientSettings().openCommaShortcut).toEqual(openCommaShortcut);
  });

  it("keeps Briefing separate and opens Proactive suggestions only when offered", async () => {
    vi.spyOn(window.navigator, "platform", "get").mockReturnValue("MacIntel");
    const state = createNativeStateBridgeMock(() => suggestionState(0));
    const listDrafts = vi.fn(async () => ({ ok: true, drafts: [] }));
    const pickAuthorizedDocFolder = vi.fn(async () => ({ path: "/Users/lin/Notes" }));
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      proactivity: { pickAuthorizedDocFolder, state, listDrafts },
    });
    let offered = false;
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") return resolvedWorkspace("ws_own");
        if (topic.topic === "workspaces") {
          return {
            status: "ready",
            workspaces: [
              { id: "ws_own", groupId: "grp_own", name: "Own", kind: "standard" },
            ],
            proactivityEnabled: offered,
          };
        }
        return undefined;
      },
    });
    const name = "Proactive suggestions";
    renderSettings(defaultAuth(), undefined, core, "proactivity");
    await flush();
    expect(
      screen.getByRole("button", { name: "General", current: "page" })
    ).toBeVisible();
    expect(screen.queryByRole("button", { name })).toBeNull();
    const briefing = screen.getByRole("button", { name: "Briefing" });
    await user.click(briefing);
    await flush();
    expect(document.querySelector('[data-setting-id^="proactivity."]')).toBeNull();
    offered = true;
    act(() => core.changed("workspaces"));
    await flush();
    const sidebar = screen.getByRole("navigation", { name: "Settings sections" });
    const buttons = within(sidebar).getAllByRole("button");
    const suggestions = within(sidebar).getByRole("button", { name });
    expect(buttons[buttons.indexOf(briefing) + 1]).toBe(suggestions);
    expect(screen.getByRole("heading", { name: "Daily briefing" })).toBeVisible();
    expect(document.querySelector('[data-setting-id^="proactivity."]')).toBeNull();
    expect(state.subscribe).not.toHaveBeenCalled();
    expect(listDrafts).not.toHaveBeenCalled();

    await user.click(suggestions);
    await flush();
    expect(state.subscribe).toHaveBeenCalledOnce();
    expect(listDrafts).toHaveBeenCalledWith({ workspaceId: "ws_own" });
    expect(setting("proactivity.files.sensor").getByRole("switch")).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Add folder" }));
    await flush();
    expect(pickAuthorizedDocFolder).toHaveBeenCalledExactlyOnceWith({});
    expect(screen.getByText("~/Notes")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Remove ~/Notes" }));
    await flush();
    expect(screen.queryByText("~/Notes")).not.toBeInTheDocument();

    offered = false;
    act(() => core.changed("workspaces"));
    await flush();
    expect(
      screen.getByRole("button", { name: "General", current: "page" })
    ).toBeVisible();
    expect(screen.queryByRole("button", { name })).toBeNull();
    expect(document.querySelector('[data-setting-id^="proactivity."]')).toBeNull();
  });

  it("shows no Permissions where the app has nothing to grant (outside macOS)", async () => {
    renderSettings();

    expect(
      screen.queryByRole("button", { name: /^Permissions$/ })
    ).not.toBeInTheDocument();
  });

  it("lists every macOS permission with macOS's answer and the one action that changes it", async () => {
    const getPermissions = vi.fn().mockResolvedValue({
      ok: true,
      permissions: { accessibility: false, screenRecording: true },
    });
    const openPermissionFlow = vi.fn().mockResolvedValue({ ok: true });
    const requestNotificationAuthorization = vi.fn(async () => "available" as const);
    const requestLocationAuthorization = vi.fn(async () => "denied" as const);
    const requestMicrophoneAuthorization = vi.fn(async () => "authorized" as const);
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      appPreferences: {
        requestLocationAuthorization,
        requestMicrophoneAuthorization,
        requestNotificationAuthorization,
        state: createNativeStateBridgeMock(() =>
          appPreferencesSchema.parse({
            launchAtLogin: false,
            showInDock: true,
            showInMenuBar: true,
            systemLocationStatus: "denied",
            systemMicrophoneStatus: "authorized",
            systemNotificationsStatus: "undetermined",
          })
        ),
      },
      computerUse: { getPermissions, openPermissionFlow },
    });
    renderSettings();
    expect(getPermissions).not.toHaveBeenCalled();
    await user.click(screen.getByRole("button", { name: /^Permissions$/ }));
    await flush();

    // Granted: the status alone, nothing to press.
    setting("permissions.microphone").getByText("Allowed");
    expect(setting("permissions.microphone").queryByRole("button")).toBeNull();
    // Not asked yet: macOS's own prompt, and the button alone says so.
    expect(setting("permissions.notifications").queryByText("Not allowed")).toBeNull();
    await user.click(
      setting("permissions.notifications").getByRole("button", { name: "Allow" })
    );
    expect(requestNotificationAuthorization).toHaveBeenCalledOnce();
    // Refused before: only System Settings can turn it on again.
    await user.click(
      setting("permissions.location").getByRole("button", {
        name: "Open System Settings",
      })
    );
    expect(requestLocationAuthorization).toHaveBeenCalledOnce();
    // The helper's two grants are one row, not granted until both are, and
    // its one action opens the helper's window.
    expect(
      document.querySelector('[data-setting-id="permissions.accessibility"]')
    ).toBeNull();
    expect(setting("permissions.computerUse").queryByText("Allowed")).toBeNull();
    await user.click(
      setting("permissions.computerUse").getByRole("button", { name: "Allow" })
    );
    expect(openPermissionFlow).toHaveBeenCalledOnce();
    expect(requestMicrophoneAuthorization).not.toHaveBeenCalled();
  });

  it("offers nothing to press for a permission macOS could not be asked about", async () => {
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      appPreferences: {
        state: createNativeStateBridgeMock(() =>
          appPreferencesSchema.parse({
            launchAtLogin: false,
            showInDock: true,
            showInMenuBar: true,
            systemNotificationsStatus: "unknown",
          })
        ),
      },
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: /^Permissions$/ }));
    await flush();
    // The Notifications page's switch treats `unknown` as usable, so this
    // row does not send the user to System Settings either.
    const row = setting("permissions.notifications");
    row.getByText(/read this permission/);
    expect(row.queryByRole("button")).toBeNull();
    expect(row.queryByText("Allowed")).toBeNull();
  });

  it("says where to go when the Computer Use grants cannot be read", async () => {
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      computerUse: {
        getPermissions: vi
          .fn()
          .mockResolvedValue({ ok: false, error: "Helper unavailable" }),
      },
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: /^Permissions$/ }));
    await flush();
    const row = setting("permissions.computerUse");
    row.getByText(/Couldn’t read these permissions/);
    expect(row.queryByRole("button")).toBeNull();
    expect(row.queryByText("Not allowed")).toBeNull();
  });

  it("coalesces permission checks and refreshes on return only while the category is open", async () => {
    let finish!: (value: {
      ok: boolean;
      permissions: { accessibility: boolean; screenRecording: boolean };
    }) => void;
    const getPermissions = vi.fn().mockImplementation(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        })
    );
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      computerUse: { getPermissions },
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: /^Permissions$/ }));
    expect(
      setting("permissions.computerUse").getByRole("button", { name: "Allow" })
    ).toBeDisabled();
    act(() => {
      window.dispatchEvent(new Event("focus"));
      window.dispatchEvent(new Event("focus"));
    });
    expect(getPermissions).toHaveBeenCalledTimes(1);
    await act(async () => {
      finish({
        ok: true,
        permissions: { accessibility: false, screenRecording: true },
      });
    });
    getPermissions.mockResolvedValue({
      ok: true,
      permissions: { accessibility: true, screenRecording: true },
    });
    await act(async () => {
      window.dispatchEvent(new Event("focus"));
    });
    setting("permissions.computerUse").getByText("Allowed");
    expect(getPermissions).toHaveBeenCalledTimes(2);
    await user.click(screen.getByRole("button", { name: "General" }));
    act(() => {
      window.dispatchEvent(new Event("focus"));
    });
    expect(getPermissions).toHaveBeenCalledTimes(2);
  });

  it("draws this Mac's coding tools and remembered choice from Main's snapshot, reads the drafts, and acts on them", async () => {
    const drafts = [
      {
        draftId: "draft_q4",
        draftRev: 2,
        rootKey: "root_q4",
        mailKey: "mail:q4",
        title: "Q4 Review PRD",
        expiresAtMs: Date.UTC(2026, 11, 11, 9, 0),
      },
    ];
    const proactivity = {
      listDrafts: vi.fn(async () => ({ ok: true, drafts })),
      previewDraft: vi.fn(async () => ({ ok: true })),
      // Main's local run snapshot for the scope it is in, and the commands that name it.
      localRun: createNativeStateBridgeMock(() => ({
        scope: {
          workspaceId: "ws-2",
          deviceId: "dev-mac",
          userId: "ada@example.com",
          scopeEpoch: 1,
          userDisplay: "Ada",
          workspaceName: "Ada",
          deviceName: "Ada’s MacBook Air",
        },
        status: "ready" as const,
        preferences: [
          {
            runtime: "codex" as const,
            enabled: false,
            available: true,
            accountSource: "local_cli" as const,
            updatedAtMs: 0,
          },
          {
            runtime: "dsh" as const,
            enabled: true,
            available: true,
            accountSource: "workspace" as const,
            updatedAtMs: 0,
          },
        ],
        choice: { runtime: "dsh" as const, targetDir: "/Users/ada/code/acme" },
        revision: 3,
      })),
      refreshLocalRun: vi.fn(async () => ({ ok: true })),
      setLocalCliPreference: vi.fn(async () => ({ ok: true })),
      saveLocalCliChoice: vi.fn(async () => ({ ok: true })),
      clearLocalCliChoice: vi.fn(async () => ({ ok: true })),
    };
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      self: { role: "main-window", windowId: "win_main" },
      connectorRuntime: {
        state: createNativeStateBridgeMock(() => ({
          revision: 1,
          scopes: [
            {
              workspaceId: "ws-2",
              available: true,
              scope: "" as const,
              deviceId: "dev-mac",
            },
          ],
        })),
      },
      proactivity,
    });
    // The server's flag offers Proactivity to the account: without it the page and its reads are not there.
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace"
          ? resolvedWorkspace("ws-2")
          : topic.topic === "workspaces"
            ? {
                status: "ready",
                workspaces: [
                  { id: "ws-2", groupId: "grp-2", name: "Ada", kind: "standard" },
                ],
                proactivityEnabled: true,
              }
            : topic.topic === "devices"
              ? {
                  loading: false,
                  failed: false,
                  hasMore: false,
                  workspace: "ws-2",
                  cloud: null,
                  checks: {},
                  devices: [
                    {
                      device_id: "dev-mac",
                      name: "Ada’s MacBook Air",
                      online: true,
                      platform: "macos",
                      agents: [],
                      access: "full",
                    },
                  ],
                }
              : undefined,
    });
    // On a Mac, where the page works (jsdom's own user agent names the host's system).
    vi.spyOn(window.navigator, "platform", "get").mockReturnValue("MacIntel");
    renderSettings(undefined, undefined, core, "proactivity");
    await flush();

    expect(
      screen.getByRole("button", { name: "Proactive suggestions", current: "page" })
    ).toBeVisible();
    expect(proactivity.listDrafts).toHaveBeenCalledWith({ workspaceId: "ws-2" });
    // Opening the page has Main read this Mac's again, for the scope it is in.
    const scope = {
      workspaceId: "ws-2",
      deviceId: "dev-mac",
      userId: "ada@example.com",
      scopeEpoch: 1,
    };
    expect(proactivity.refreshLocalRun).toHaveBeenCalledWith(scope);
    // Tool switches moved to Devices → This Mac; Proactive suggestions keeps the default tool and folder.
    expect(
      document.querySelector('[data-setting-id="proactivity.local-cli.codex"]')
    ).toBeNull();
    const choice = setting("proactivity.local-cli.choice");
    expect(choice.getByRole("button", { name: /Default tool/i })).toHaveTextContent(
      "DeepSeek"
    );
    const folder = setting("proactivity.local-cli.folder");
    expect(folder.getByText("~/code/acme")).toBeInTheDocument();
    await user.click(folder.getByRole("button", { name: "Change folder" }));
    const dialog = screen.getByRole("dialog", { name: "Run on Ada’s MacBook Air" });
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    await vi.waitFor(() => {
      expect(
        screen.queryByRole("dialog", { name: "Run on Ada’s MacBook Air" })
      ).toBeNull();
    });
    expect(proactivity.saveLocalCliChoice).toHaveBeenCalledWith({
      ...scope,
      runtime: "dsh",
      targetDir: "/Users/ada/code/acme",
      revision: 3,
    });

    // The draft whose row left opens in its preview from here.
    await user.click(
      setting("proactivity.ready-drafts.draft_q4").getByRole("button", {
        name: "View Q4 Review PRD",
      })
    );
    expect(proactivity.previewDraft).toHaveBeenCalledWith({
      workspaceId: "ws-2",
      draftId: "draft_q4",
      draftRev: 2,
    });

    // Jump to Devices → This Mac to toggle local coding tools.
    await user.click(screen.getByRole("button", { name: "Open Devices" }));
    await flush();
    await user.click(screen.getByRole("button", { name: /Ada’s MacBook Air/ }));
    await flush();
    expect(setting("proactivity.local-cli.dsh").getByRole("switch")).toBeChecked();
    await user.click(setting("proactivity.local-cli.codex").getByRole("switch"));
    expect(proactivity.setLocalCliPreference).toHaveBeenCalledWith({
      ...scope,
      runtime: "codex",
      enabled: true,
      revision: 3,
    });
  });

  it("keeps the newest suggestion state when an older answer about it lands later", async () => {
    // A read of the state is answered only after a newer one came.
    let answer: ((snapshot: ReturnType<typeof suggestionState>) => void) | undefined;
    let live: ((snapshot: ReturnType<typeof suggestionState>) => void) | undefined;
    const state = {
      get: vi.fn(
        () =>
          new Promise<ReturnType<typeof suggestionState>>((resolve) => {
            answer = resolve;
          })
      ),
      subscribe: vi.fn(
        (listener: (snapshot: ReturnType<typeof suggestionState>) => void) => {
          live = listener;
          return () => {
            live = undefined;
          };
        }
      ),
    };
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      proactivity: { state } as never,
    });
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace"
          ? resolvedWorkspace("ws-2")
          : topic.topic === "workspaces"
            ? {
                status: "ready",
                workspaces: [
                  { id: "ws-2", groupId: "grp-2", name: "Ada", kind: "standard" },
                ],
                proactivityEnabled: true,
              }
            : undefined,
    });
    vi.spyOn(window.navigator, "platform", "get").mockReturnValue("MacIntel");
    renderSettings(undefined, undefined, core, "proactivity");
    await flush();
    act(() => live?.({ ...suggestionState(3), accessibilityGranted: true }));
    await act(async () =>
      answer?.({ ...suggestionState(1), accessibilityGranted: false })
    );
    await flush();
    expect(
      document.querySelector(
        '[data-setting-id="proactivity.permissions.accessibility"]'
      )
    ).toBeNull();
  });

  it("loads and updates the native application preferences on macOS", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    const launchAtLogin = screen.getByRole("switch", {
      name: "Launch Comma at login",
    });
    const showInMenuBar = screen.getByRole("switch", {
      name: "Show in menu bar",
    });
    const showInDock = screen.getByRole("switch", { name: "Show in dock" });
    const showInAirDrop = screen.getByRole("switch", { name: "Show Comma in AirDrop" });
    const keepAwake = screen.getByRole("switch", {
      name: "Keep awake with lid closed",
    });
    await flush();
    expect(launchAtLogin).toBeEnabled();
    expect(launchAtLogin).not.toBeChecked();
    expect(showInMenuBar).toBeChecked();
    expect(showInDock).toBeChecked();
    // Existing preference files predate AirDrop; Comma stays visible by default.
    expect(showInAirDrop).toBeChecked();
    expect(keepAwake).not.toBeChecked();

    await user.click(launchAtLogin);
    await flush();
    expect(launchAtLogin).toBeChecked();
    await user.click(showInMenuBar);
    await flush();
    expect(showInMenuBar).not.toBeChecked();
    await user.click(showInDock);
    await flush();
    expect(showInDock).not.toBeChecked();
    await user.click(showInAirDrop);
    await flush();
    expect(showInAirDrop).not.toBeChecked();
    await user.click(keepAwake);
    await flush();
    expect(keepAwake).toBeChecked();

    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { launchAtLogin: true },
      { showInMenuBar: false },
      { showInDock: false },
      { showInAirDrop: false },
      { keepAwakeWhenLidClosed: true },
    ]);
  });

  it("guides the user to Login Items until macOS allows keeping the Mac awake", async () => {
    let preferences = appPreferencesSchema.parse({
      keepAwakeWhenLidClosedStatus: "not-registered",
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    // Main registers the daemon on the first turn-on; macOS then waits for the user.
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        ...(patch.keepAwakeWhenLidClosed
          ? { keepAwakeWhenLidClosedStatus: "requires-approval" }
          : {}),
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    const openLoginItemsSettings = vi.fn(async () => ({ opened: true }));
    installNativeBridgeMock({
      appPreferences: {
        openLoginItemsSettings,
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    const keepAwake = screen.getByRole("switch", {
      name: "Keep awake with lid closed",
    });
    await flush();
    expect(keepAwake).toBeEnabled();
    await user.click(keepAwake);
    await flush();
    const dialog = screen.getByRole("dialog", {
      name: "Allow Comma in Login Items",
    });
    expect(keepAwake).toBeChecked();

    await user.click(
      within(dialog).getByRole("button", { name: "Open System Settings" })
    );
    expect(openLoginItemsSettings).toHaveBeenCalledOnce();
    expect(dialog).not.toBeInTheDocument();
    // The choice waits for approval: the switch reads off and says why.
    expect(keepAwake).not.toBeChecked();
    expect(
      screen.getByText(
        "Waiting for your approval. Allow Comma in System Settings › General › Login Items, and this turns on."
      )
    ).toBeInTheDocument();

    // Back from System Settings: Main's readback after approval turns it on.
    preferences = appPreferencesSchema.parse({
      ...preferences,
      keepAwakeWhenLidClosedStatus: "available",
      revision: preferences.revision + 1,
    });
    act(() => window.dispatchEvent(new Event("focus")));
    await flush();
    expect(keepAwake).toBeChecked();
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { keepAwakeWhenLidClosed: true },
    ]);
  });

  it("withdraws the keep-awake choice when the approval dialog is cancelled", async () => {
    let preferences = appPreferencesSchema.parse({
      keepAwakeWhenLidClosedStatus: "requires-approval",
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        openLoginItemsSettings: vi.fn(async () => ({ opened: true })),
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    const keepAwake = screen.getByRole("switch", {
      name: "Keep awake with lid closed",
    });
    await flush();
    expect(keepAwake).toBeEnabled();
    await user.click(keepAwake);
    await flush();
    const dialog = screen.getByRole("dialog", {
      name: "Allow Comma in Login Items",
    });
    await user.click(within(dialog).getByRole("button", { name: "Cancel" }));

    await flush();
    expect(dialog).not.toBeInTheDocument();
    expect(keepAwake).not.toBeChecked();
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { keepAwakeWhenLidClosed: true },
      { keepAwakeWhenLidClosed: false },
    ]);
  });

  it("renames Comma in AirDrop while it shows there and clears back to the account's name", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    // Until renamed, Comma carries the account's name, in English.
    await flush();
    const edit = screen.getByRole("button", {
      name: "Edit AirDrop name: Ada’s Comma",
    });
    await flush();
    expect(edit).toBeEnabled();
    await user.click(edit);
    const field = screen.getByRole("textbox", { name: "AirDrop name" });
    expect(field).toHaveValue("Ada’s Comma");
    await user.clear(field);
    await user.paste("Studio Mac");
    await user.keyboard("{Enter}");
    await flush();
    const renamed = screen.getByRole("button", {
      name: "Edit AirDrop name: Studio Mac",
    });

    await flush();
    expect(renamed).toBeEnabled();
    await user.click(renamed);
    await user.clear(screen.getByRole("textbox", { name: "AirDrop name" }));
    await user.click(screen.getByRole("button", { name: "Save" }));
    await screen.findByRole("button", { name: "Edit AirDrop name: Ada’s Comma" });
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { airDropName: "Studio Mac" },
      { airDropName: null },
    ]);
  });

  it("offers no AirDrop name to edit while Comma is hidden from AirDrop", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await flush();
    expect(
      screen.getByRole("button", { name: "Edit AirDrop name: Ada’s Comma" })
    ).toBeInTheDocument();
    // Hidden from AirDrop, Comma has no name to edit.
    const showInAirDrop = screen.getByRole("switch", { name: "Show Comma in AirDrop" });
    await flush();
    expect(showInAirDrop).toBeEnabled();
    await user.click(showInAirDrop);
    await flush();
    expect(screen.queryByRole("button", { name: /^Edit AirDrop name/ })).toBeNull();
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { showInAirDrop: false },
    ]);
  });

  it("previews the Notch width while the Notch is on and saves a resize once keys stop", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    const bridge = installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    const showInNotch = screen.getByRole("switch", { name: "Show in notch" });
    // Existing preference files predate the Notch settings; it stays on.
    await flush();
    expect(showInNotch).toBeChecked();
    const width = screen.getByRole("slider", { name: "Notch width" });
    expect(width).toHaveAttribute("aria-valuenow", "156");

    // The preview follows each key at once; Main hears only where it stops.
    width.focus();
    await user.keyboard("{ArrowRight}{ArrowRight}");
    expect(width).toHaveAttribute("aria-valuenow", "164");
    expect(update).not.toHaveBeenCalled();
    await advance(1_000);
    expect(update).toHaveBeenCalledWith({ notchSideWidth: 164 });
    expect(screen.getByRole("button", { name: "Reset" })).toBeEnabled();

    // The real Notch shows that width once, with the preview's sample Task.
    await user.click(screen.getByRole("button", { name: "Preview on notch" }));
    expect(bridge.notch.preview).toHaveBeenCalledWith({
      sideWidth: 164,
      title: "Summarize this week’s meetings",
    });

    await flush();
    expect(showInNotch).toBeEnabled();
    await user.click(showInNotch);
    await flush();
    expect(showInNotch).not.toBeChecked();
    await flush();
    expect(screen.queryByRole("slider", { name: "Notch width" })).toBeNull();

    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { notchSideWidth: 164 },
      { showInNotch: false },
    ]);
  });

  it("updates the notification preferences and gates the sound on Router notifications", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Notifications" }));

    const routerMessages = screen.getByRole("switch", {
      name: "Router message notifications",
    });
    const sound = screen.getByRole("switch", { name: "Notification sound" });
    await flush();
    expect(routerMessages).toBeEnabled();
    expect(routerMessages).toBeChecked();
    expect(sound).toBeChecked();

    await user.click(sound);
    await flush();
    expect(sound).not.toBeChecked();

    // Turning Router notifications off leaves no notification to sound.
    await user.click(routerMessages);
    await flush();
    expect(sound).toBeDisabled();

    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { notificationSound: false },
      { notifyRouterMessages: false },
    ]);
  });

  it("gates every notification on the system notifications switch", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Notifications" }));

    const system = screen.getByRole("switch", { name: "System notifications" });
    const routerMessages = screen.getByRole("switch", {
      name: "Router message notifications",
    });
    const sound = screen.getByRole("switch", { name: "Notification sound" });
    await flush();
    expect(system).toBeEnabled();
    expect(system).toBeChecked();
    expect(
      screen.getByText("Comma sends system notifications to remind you.")
    ).toBeInTheDocument();

    // The master switch is the only one that stays interactive once it is
    // off; the Router choices keep their stored values for when it returns.
    await user.click(system);
    await flush();
    expect(system).not.toBeChecked();
    expect(routerMessages).toBeDisabled();
    expect(routerMessages).toBeChecked();
    expect(sound).toBeDisabled();
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { systemNotifications: false },
    ]);
  });

  it("offers the Permissions page's System Settings button when the OS denies Comma, keeping the on choice", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
      systemNotifications: false,
      systemNotificationsStatus: "denied",
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    const openNotificationSettings = vi.fn(async () => ({ opened: true }));
    installNativeBridgeMock({
      appPreferences: {
        openNotificationSettings,
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Notifications" }));
    await flush();

    // Only macOS can allow Comma again, so the row has no switch, only the
    // same action as Settings › Permissions; the Router rows wait for it.
    const row = setting("notifications.system");
    expect(row.queryByRole("switch")).toBeNull();
    expect(
      screen.getByRole("switch", { name: "Router message notifications" })
    ).toBeDisabled();
    expect(screen.getByRole("switch", { name: "Notification sound" })).toBeDisabled();

    await user.click(row.getByRole("button", { name: "Open System Settings" }));
    await flush();
    expect(openNotificationSettings).toHaveBeenCalledOnce();
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { systemNotifications: true },
    ]);
  });

  it("keeps system notifications usable while macOS has not asked about Comma yet", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
      systemNotificationsStatus: "undetermined",
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Notifications" }));

    // macOS asks on the first banner, so nothing is blocked yet: the stored
    // choice shows as is and the Router rows follow it.
    const system = screen.getByRole("switch", { name: "System notifications" });
    await flush();
    expect(system).toBeEnabled();
    expect(system).toBeChecked();
    expect(
      screen.getByText("Comma sends system notifications to remind you.")
    ).toBeInTheDocument();
    expect(
      screen.getByRole("switch", { name: "Router message notifications" })
    ).toBeEnabled();

    await user.click(system);
    await flush();
    expect(system).not.toBeChecked();
    expect(update.mock.calls.map(([patch]) => patch)).toEqual([
      { systemNotifications: false },
    ]);
  });

  it("auditions the notification sound while its toggle is off", async () => {
    const play = vi
      .spyOn(window.HTMLMediaElement.prototype, "play")
      .mockResolvedValue(undefined);
    const preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      notificationSound: false,
      notifyRouterMessages: false,
      showInDock: true,
      showInMenuBar: true,
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update: vi.fn(),
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Notifications" }));

    const preview = screen.getByRole("button", { name: "Play sample" });
    await flush();
    expect(screen.getByRole("switch", { name: "Notification sound" })).toBeDisabled();

    // The sample is how you decide whether to turn the sound on, so it stays
    // reachable while the toggle it belongs to is disabled.
    expect(preview).toBeEnabled();
    await user.click(preview);
    expect(play).toHaveBeenCalledOnce();

    play.mockRestore();
  });

  it("plays the request sound by default, and keeps its sample while it is off", async () => {
    const play = vi
      .spyOn(window.HTMLMediaElement.prototype, "play")
      .mockResolvedValue(undefined);
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Notifications" }));

    const sound = screen.getByRole("switch", { name: "Request sound" });
    expect(sound).toBeChecked();
    await user.click(sound);
    await flush();
    expect(readStoredClientSettings().requestSound).toBe(false);

    await user.click(screen.getByRole("button", { name: "Play request sound" }));
    expect(play).toHaveBeenCalledOnce();

    play.mockRestore();
  });

  it("gates every native preference toggle while a write is in flight", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    let release: (() => void) | undefined;
    const inFlight = new Promise<void>((resolve) => {
      release = resolve;
    });
    const update = vi.fn(async (patch: AppPreferencesPatch) => {
      await inFlight;
      preferences = appPreferencesSchema.parse({
        ...preferences,
        ...patch,
        revision: preferences.revision + 1,
      });
      return preferences;
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    const launchAtLogin = screen.getByRole("switch", {
      name: "Launch Comma at login",
    });
    const showInMenuBar = screen.getByRole("switch", { name: "Show in menu bar" });
    const showInDock = screen.getByRole("switch", { name: "Show in dock" });
    await flush();
    expect(launchAtLogin).toBeEnabled();

    await user.click(showInMenuBar);

    // A native write in flight gates all three, not just the one clicked. The
    // pending flag covers writes from any Main window, which is how concurrent
    // preference updates are serialised across windows.
    await flush();
    expect(showInMenuBar).toBeDisabled();
    expect(launchAtLogin).toBeDisabled();
    expect(showInDock).toBeDisabled();

    release?.();
    await flush();
    expect(showInMenuBar).toBeEnabled();
    expect(launchAtLogin).toBeEnabled();
    expect(showInDock).toBeEnabled();
  });

  // Main keeps the login item's readback for 30 s, because the read stalls its
  // thread. Settings shows the login item, so opening it and coming back to it
  // from System Settings ask for a fresh read; Main publishes a change through
  // the preferences state.
  it("asks Main for a fresh login-item read when Settings opens and when its window regains focus", async () => {
    const preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: true,
    });
    const refreshLaunchAtLogin = vi.fn(async () => preferences);
    installNativeBridgeMock({
      appPreferences: {
        refreshLaunchAtLogin,
        state: createNativeStateBridgeMock(() => preferences),
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();
    await flush();
    expect(refreshLaunchAtLogin).toHaveBeenCalledOnce();

    window.dispatchEvent(new Event("focus"));
    await flush();
    expect(refreshLaunchAtLogin).toHaveBeenCalledTimes(2);
  });

  it("guides macOS users to approve a pending login item", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      launchAtLoginStatus: "requires-approval",
      showInDock: true,
      showInMenuBar: true,
    });
    const update = vi.fn(async () => preferences);
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
        update,
      },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    const launchAtLogin = screen.getByRole("switch", {
      name: "Launch Comma at login",
    });
    await flush();
    expect(launchAtLogin).toBeDisabled();
    expect(launchAtLogin).not.toBeChecked();
    expect(
      screen.getByText(
        "Approval is required in System Settings > General > Login Items."
      )
    ).toBeInTheDocument();

    await user.click(launchAtLogin);
    expect(update).not.toHaveBeenCalled();
    expect(
      screen.getByText(
        "Approval is required in System Settings > General > Login Items."
      )
    ).toBeInTheDocument();

    preferences = appPreferencesSchema.parse({
      launchAtLogin: true,
      launchAtLoginStatus: "enabled",
      revision: 1,
      showInDock: true,
      showInMenuBar: true,
    });
    window.dispatchEvent(new Event("focus"));

    await flush();
    expect(launchAtLogin).toBeChecked();
    expect(
      screen.queryByText(
        "Approval is required in System Settings > General > Login Items."
      )
    ).not.toBeInTheDocument();
  });

  it("disables unsupported native preferences on Linux", async () => {
    installNativeBridgeMock({
      os: "linux",
      platform: "electron",
    });
    renderSettings();

    await flush();
    expect(
      screen.getByRole("switch", { name: "Launch Comma at login" })
    ).toBeDisabled();
    expect(screen.getByRole("switch", { name: "Show in system tray" })).toBeEnabled();
    // The Dock, like AirDrop reception, exists only on macOS: no row to disable.
    expect(
      screen.queryByRole("switch", { name: "Show in dock" })
    ).not.toBeInTheDocument();
    expect(
      screen.queryByRole("switch", { name: "Show Comma in AirDrop" })
    ).not.toBeInTheDocument();
  });

  it("enables Windows preferences and refreshes external login-item changes", async () => {
    let preferences = appPreferencesSchema.parse({
      launchAtLogin: true,
      showInDock: true,
      showInMenuBar: true,
    });
    installNativeBridgeMock({
      appPreferences: {
        state: createNativeStateBridgeMock(() => preferences),
      },
      os: "windows",
      platform: "electron",
    });
    renderSettings();

    const launchAtLogin = screen.getByRole("switch", {
      name: "Launch Comma at login",
    });
    await flush();
    expect(launchAtLogin).toBeEnabled();
    expect(launchAtLogin).toBeChecked();
    expect(screen.getByRole("switch", { name: "Show in system tray" })).toBeEnabled();
    expect(
      screen.queryByRole("switch", { name: "Show in dock" })
    ).not.toBeInTheDocument();
    expect(
      screen.queryByRole("switch", { name: "Keep awake with lid closed" })
    ).not.toBeInTheDocument();

    preferences = appPreferencesSchema.parse({
      launchAtLogin: false,
      revision: 1,
      showInDock: true,
      showInMenuBar: true,
    });
    window.dispatchEvent(new Event("focus"));
    await flush();
    expect(launchAtLogin).not.toBeChecked();

    // Windows has no recorder notch to hide.
    await user.click(screen.getByRole("button", { name: "Meeting" }));
    expect(
      screen.queryByRole("switch", { name: /Hide recorder notch/ })
    ).not.toBeInTheDocument();
  });

  it("does not let a delayed update acknowledgement roll back a newer event", async () => {
    const initial = appPreferencesSchema.parse({
      launchAtLogin: false,
      revision: 0,
      showInDock: true,
      showInMenuBar: true,
    });
    // Every subscriber gets each event.
    const listeners = new Set<(snapshot: AppPreferences) => void>();
    const publish = (snapshot: AppPreferences) => {
      for (const listener of listeners) listener(snapshot);
    };
    const get = vi.fn(async () => initial);
    const state = Object.assign(get, {
      get,
      subscribe: vi.fn((listener: (snapshot: AppPreferences) => void) => {
        listeners.add(listener);
        void get().then(listener);
        return () => listeners.delete(listener);
      }),
    }) as unknown as NativeStateBridge<AppPreferences>;
    let resolveUpdate!: (snapshot: AppPreferences) => void;
    const update = vi.fn(
      () =>
        new Promise<AppPreferences>((resolve) => {
          resolveUpdate = resolve;
        })
    );
    installNativeBridgeMock({
      appPreferences: { state, update },
      os: "macos",
      platform: "electron",
    });
    renderSettings();

    await flush();
    const showInDock = screen.getByRole("switch", { name: "Show in dock" });
    const showInMenuBar = screen.getByRole("switch", { name: "Show in menu bar" });
    await flush();
    expect(showInDock).toBeEnabled();
    await user.click(showInDock);

    publish(
      appPreferencesSchema.parse({
        launchAtLogin: false,
        revision: 2,
        showInDock: false,
        showInMenuBar: false,
      })
    );
    await flush();
    expect(showInMenuBar).not.toBeChecked();

    resolveUpdate(
      appPreferencesSchema.parse({
        launchAtLogin: false,
        revision: 1,
        showInDock: false,
        showInMenuBar: true,
      })
    );

    await flush();
    expect(showInDock).toBeEnabled();
    expect(showInDock).not.toBeChecked();
    expect(showInMenuBar).not.toBeChecked();
  });

  it("shows Open Comma's default and clears it from its editor", async () => {
    renderSettings();
    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
    await flush();
    const shortcut = screen.getByRole("button", { name: "Open Comma: Alt + ," });
    expect(shortcut).toBeEnabled();
    await user.click(shortcut);
    const clear = screen.getByRole("button", { name: "Clear shortcut" });
    expect(clear).toBeVisible();
    await user.click(clear);
    await flush();
    expect(readStoredClientSettings().openCommaShortcut).toBeNull();
    expect(screen.getByRole("button", { name: "Open Comma: Not set" })).toBeEnabled();
  });

  it("shows Point to Ask shortcut when enabled on macOS, detects conflicts, and shows unavailable status", async () => {
    const platformSpy = vi
      .spyOn(navigator, "platform", "get")
      .mockReturnValue("MacIntel");
    try {
      let currentPrefs = appPreferencesSchema.parse({
        launchAtLogin: false,
        pointToAskShortcutStatus: "unavailable",
        revision: 1,
        showInDock: true,
        showInMenuBar: true,
      });
      const listeners = new Set<(snapshot: AppPreferences) => void>();
      const get = vi.fn(async () => currentPrefs);
      const state = Object.assign(get, {
        get,
        subscribe: vi.fn((listener: (snapshot: AppPreferences) => void) => {
          listeners.add(listener);
          void get().then(listener);
          return () => listeners.delete(listener);
        }),
      }) as unknown as NativeStateBridge<AppPreferences>;
      installNativeBridgeMock({
        os: "macos",
        platform: "electron",
        appPreferences: {
          state,
          update: async (patch) => {
            currentPrefs = appPreferencesSchema.parse({
              ...currentPrefs,
              ...patch,
              clientSettings: {
                ...defaultCommaClientSettings,
                ...currentPrefs.clientSettings,
                ...patch.clientSettings,
              },
              pointToAskShortcutStatus:
                patch.clientSettings?.pointToAskShortcut === null
                  ? "unset"
                  : "registered",
              revision: currentPrefs.revision + 1,
            });
            for (const listener of listeners) listener(currentPrefs);
            return currentPrefs;
          },
        },
      });
      const core = createScriptedCore({
        values: (topic) =>
          topic.topic === "workspaces"
            ? {
                status: "ready",
                workspaces: [
                  { id: "ws_demo", name: "Demo", role: "owner", kind: "standard" },
                ],
                pointToAskEnabled: true,
              }
            : undefined,
      });
      renderSettings(defaultAuth(), undefined, core);
      await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
      await flush();

      expect(
        screen.getByText("Couldn’t register this shortcut. Choose another shortcut.")
      ).toBeVisible();
      const shortcut = screen.getByRole("button", { name: /^Point to Ask:/ });
      expect(shortcut).toHaveAccessibleName(/Space$/);
      await user.click(shortcut);
      await user.keyboard("{Alt>}[Comma]{/Alt}");
      expect(
        screen.getByText("This shortcut is already used by another command.")
      ).toBeVisible();

      await user.click(shortcut);
      await user.click(screen.getByRole("button", { name: "Clear shortcut" }));
      await flush();
      expect(readStoredClientSettings().pointToAskShortcut).toBeNull();
      expect(
        screen.getByRole("button", { name: "Point to Ask: Not set" })
      ).toBeEnabled();
    } finally {
      platformSpy.mockRestore();
    }
  });

  it("shows Quick Control Computer shortcut when enabled on macOS, detects conflicts, and shows unavailable status", async () => {
    const platformSpy = vi
      .spyOn(navigator, "platform", "get")
      .mockReturnValue("MacIntel");
    try {
      let currentPrefs = appPreferencesSchema.parse({
        quickChatSupported: true,
        launchAtLogin: false,
        clientSettings: {
          ...defaultCommaClientSettings,
          quickControlComputerEnabled: true,
        },
        quickControlComputerShortcutStatus: "unavailable",
        revision: 1,
        showInDock: true,
        showInMenuBar: true,
      });
      const listeners = new Set<(snapshot: AppPreferences) => void>();
      const get = vi.fn(async () => currentPrefs);
      const state = Object.assign(get, {
        get,
        subscribe: vi.fn((listener: (snapshot: AppPreferences) => void) => {
          listeners.add(listener);
          void get().then(listener);
          return () => listeners.delete(listener);
        }),
      }) as unknown as NativeStateBridge<AppPreferences>;
      installNativeBridgeMock({
        os: "macos",
        platform: "electron",
        appPreferences: {
          state,
          update: async (patch) => {
            currentPrefs = appPreferencesSchema.parse({
              ...currentPrefs,
              ...patch,
              clientSettings: {
                ...defaultCommaClientSettings,
                ...currentPrefs.clientSettings,
                ...patch.clientSettings,
              },
              quickControlComputerShortcutStatus:
                patch.clientSettings?.quickControlComputerShortcut === null
                  ? "unset"
                  : "registered",
              revision: currentPrefs.revision + 1,
            });
            for (const listener of listeners) listener(currentPrefs);
            return currentPrefs;
          },
        },
      });
      renderElectronSettings();
      await user.click(screen.getByRole("button", { name: "Debug" }));
      await flush();
      expect(
        setting("debug.quick-control-computer.shortcut").getByRole("button")
      ).toHaveAccessibleName(/Space$/);
      await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
      await flush();

      expect(
        screen.getByText("Couldn’t register this shortcut. Choose another shortcut.")
      ).toBeVisible();
      const shortcut = screen.getByRole("button", { name: /^Quick Control Computer:/ });
      expect(shortcut).toHaveAccessibleName(/Space$/);
      await user.click(shortcut);
      await user.keyboard("{Alt>}[Comma]{/Alt}");
      expect(
        screen.getByText("This shortcut is already used by another command.")
      ).toBeVisible();

      await waitFor(() => expect(shortcut).toHaveAccessibleName(/Space$/));
      await user.click(shortcut);
      await user.click(screen.getByRole("button", { name: "Clear shortcut" }));
      await flush();
      expect(currentPrefs.clientSettings?.quickControlComputerShortcut).toBeNull();
      expect(
        screen.getByRole("button", { name: "Quick Control Computer: Not set" })
      ).toBeEnabled();
    } finally {
      platformSpy.mockRestore();
    }
  });

  it("does not reserve the native Open Comma shortcut on the web", async () => {
    installNativeBridgeMock({ platform: "web" });
    renderSettings();

    await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
    await flush();
    const appShortcut = screen.getByRole("button", {
      name: /Search: (?:Command|Control) \+ K/,
    });
    await user.click(appShortcut);
    await user.keyboard("{Alt>}[Comma]{/Alt}");

    expect(
      screen.getByRole("button", { name: /^Search: (?:Alt|Option) \+ ,$/ })
    ).toBeInTheDocument();
    expect(
      screen.queryByText("This shortcut is already used by another command.")
    ).not.toBeInTheDocument();
  });

  it.each(["team", "standard"] as const)(
    "Channels in a %s workspace: Linear is the active workspace's, personal IM only outside Team",
    async (kind) => {
      const workspaceId = kind === "team" ? "ws_team" : "ws_personal";
      const subscribed: Record<string, unknown>[] = [];
      const core = createScriptedCore({
        onSubscribe: (topic) => subscribed.push(topic),
        values: (topic) => {
          if (topic.topic === "workspace")
            return {
              ...resolvedWorkspace(workspaceId),
              workspace: { ...resolvedWorkspace(workspaceId).workspace, kind },
            };
          // The account's one standard workspace, as the core reads it for Telegram.
          if (topic.topic === "telegram")
            return {
              workspace: "ws_personal",
              state: null,
              attempt: null,
              checks: 0,
              error: false,
              busy: false,
            } satisfies TelegramValue;
          return undefined;
        },
      });
      renderSettings(undefined, undefined, core);
      await user.click(screen.getByRole("button", { name: "Channels" }));
      await flush();
      const topics = (name: string) => subscribed.filter((t) => t.topic === name);
      expect(screen.getByRole("region", { name: "Linear" })).toBeInTheDocument();
      expect(topics("linear")).toEqual([{ topic: "linear", workspace: workspaceId }]);
      if (kind === "team") {
        expect(screen.queryByRole("region", { name: "Telegram" })).toBeNull();
        expect(screen.queryByText("WeChat")).toBeNull();
        expect(screen.queryByText("Signal")).toBeNull();
        expect(core.sentTo("telegram.refresh")).toEqual([]);
        for (const name of ["telegram", "wechat", "signal", "imessage", "line"])
          expect(topics(name)).toEqual([]);
      } else {
        expect(screen.getByRole("region", { name: "Telegram" })).toBeInTheDocument();
        expect(core.sentTo("telegram.refresh")).toHaveLength(1);
        expect(topics("wechat")).toEqual([
          { topic: "wechat", workspace: "ws_personal" },
        ]);
      }
    }
  );

  it("reports comma_channels_opened once per Channels category entry", async () => {
    const spy = vi.spyOn(analyticsClient, "captureCommaChannelsOpened");
    try {
      renderSettings();
      await user.click(screen.getByRole("button", { name: "Channels" }));
      await flush();
      expect(spy).toHaveBeenCalledTimes(1);

      await user.click(screen.getByRole("button", { name: "Keyboard shortcuts" }));
      await flush();
      await user.click(screen.getByRole("button", { name: "Channels" }));
      await flush();
      expect(spy).toHaveBeenCalledTimes(2);
    } finally {
      spy.mockRestore();
    }
  });

  it("adapts Settings for a Team workspace: groups sidebar by scope, keeps Linear in Channels, hides Routines, Shared tasks and Voice, and marks workspace-scoped items", async () => {
    stubProperty(navigator, "geolocation", {
      value: {
        getCurrentPosition: vi.fn(),
        watchPosition: vi.fn(),
        clearWatch: vi.fn(),
      },
    });
    const subscribedTopics: string[] = [];
    const core = createScriptedCore({
      values: (topic) => {
        if (typeof topic.topic === "string") subscribedTopics.push(topic.topic);
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            selected: true,
            workspace: {
              id: "ws_team",
              groupId: "grp_team",
              name: "Acme Corp",
              kind: "team",
              orgId: "org_acme",
              orgName: "Acme Corp",
            },
          };
        }
        if (topic.topic === "workspaces") {
          return {
            status: "ready",
            proactivityEnabled: true,
            workspaces: [
              {
                id: "ws_personal",
                groupId: "grp_personal",
                name: "Personal",
                kind: "standard",
              },
              {
                id: "ws_team",
                groupId: "grp_team",
                name: "Acme Corp",
                kind: "team",
                orgId: "org_acme",
                orgName: "Acme Corp",
              },
            ],
          };
        }
        if (topic.topic === "locationSharing") return { enabled: false };
        if (topic.topic === "linear") {
          return {
            workspace: "ws_team",
            integration: null,
            busy: false,
            error: false,
          };
        }
        return undefined;
      },
      calls: (name) =>
        name === "systemFiles.instructions" ? { content: "", hash: "h0" } : null,
    });

    renderSettings(defaultAuth(), undefined, core);
    await flush();

    // Sidebar distinguishes the organization's pages, Account & General, and the member's own workspace.
    const sidebar = screen.getByRole("complementary", { name: "Settings sections" });
    expect(within(sidebar).getByText("Account & General")).toBeVisible();
    expect(within(sidebar).getByText("Organization (Acme Corp)")).toBeVisible();
    const workspaceHeading = within(sidebar).getByText("Your workspace");
    expect(workspaceHeading).toBeVisible();
    const workspace = within(workspaceHeading.parentElement!);
    const buttons = workspace.getAllByRole("button");
    const briefing = workspace.getByRole("button", { name: "Briefing" });
    expect(buttons[buttons.indexOf(briefing) + 1]).toBe(
      workspace.getByRole("button", { name: "Proactive suggestions" })
    );

    // Routines and public Shared tasks are hidden in Team; Task requests, Apps, and Channels stay.
    expect(within(sidebar).queryByRole("button", { name: "Routines" })).toBeNull();
    expect(within(sidebar).queryByRole("button", { name: "Shared tasks" })).toBeNull();
    // A team workspace has no calls: no Voice settings (phone line, voice keys, call preferences).
    expect(within(sidebar).queryByRole("button", { name: "Voice" })).toBeNull();
    expect(within(sidebar).getByRole("button", { name: "Requests" })).toBeVisible();
    expect(within(sidebar).getByRole("button", { name: "Apps" })).toBeVisible();
    expect(within(sidebar).getByRole("button", { name: "Channels" })).toBeVisible();

    // Router style & custom instructions in General explain they apply only to Acme Corp.
    expect(
      setting("replies.style").getByText(
        /Applies only to your own workspace in Acme Corp\./
      )
    ).toBeVisible();
    expect(
      setting("router.instructions").getByText(
        /Applies only to your own workspace in Acme Corp\./
      )
    ).toBeVisible();

    // Location sharing in Privacy explains it applies only to Acme Corp.
    await user.click(within(sidebar).getByRole("button", { name: "Privacy" }));
    await flush();
    expect(
      setting("location.share").getByText(
        /Applies only to your own workspace in Acme Corp\./
      )
    ).toBeVisible();

    // Channels in Team keeps Linear and hides personal IM channels without subscribing to Telegram.
    await user.click(within(sidebar).getByRole("button", { name: "Channels" }));
    await flush();
    expect(screen.getByText("Linear")).toBeVisible();
    expect(screen.queryByText("Telegram")).toBeNull();
    expect(screen.queryByText("WeChat")).toBeNull();
    expect(screen.queryByText("Signal")).toBeNull();
    expect(subscribedTopics).not.toContain("telegram");
  });
});
