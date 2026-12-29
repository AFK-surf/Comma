import { useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge, type WindowControlAction } from "@comma/native-bridge";
import {
  appKeybindingKeycaps,
  formatAppKeybinding,
} from "@comma/ui/components/settings-shortcut";
import { cx } from "@comma/ui/components/utils";
import { useCanGoBack, useRouter } from "@tanstack/react-router";
import { useEffect, useMemo, useState } from "react";
import { Button as AriaButton } from "react-aria-components";
import { useIsGuestSession } from "./auth-context";
import { GuestSignUpBanner } from "./GuestSignUpBanner";
import { ShellIconButton } from "./ShellIconButton";
import { ChatSidebarToggle } from "./chat-sidebar/ChatSidebar";
import { useCommandPalette } from "./search/CommandPaletteContext";
import { useHomeSpacesEnabled } from "./homeSpacesFlag";
import { useShownSidebar } from "./shell/shownSidebar";
import { SpaceChrome } from "./shell/SpaceChrome";
import { useAppShortcutBinding } from "./shortcuts/commaAppShortcuts";
import { useSettingsPageHistory } from "./settingsOverlay";

/**
 * The row across the top of the window frame: the native traffic lights'
 * slot and history on the left, the page sidebar's button before it in the
 * Home Spaces shell; the Chat Sidebar toggle on the right; the search hint
 * between them. None moves when a sidebar folds. The two flanks are equal
 * grid columns (styles.css) so the hint sits on the window's centre line. The
 * row itself is the window's drag surface; every control in it opts out.
 */
export function WindowBar() {
  const hasTrafficLights = useHasTrafficLights();
  const bridge = getNativeBridge();
  const showHistory = bridge.platform === "electron";
  const hasWindowButtons = bridge.platform === "electron" && bridge.os === "windows";
  const guest = useIsGuestSession();
  const homeSpaces = useHomeSpacesEnabled();
  const Row = homeSpaces ? SpaceChrome : "div";

  return (
    <Row
      className={cx(
        "comma-window-bar comma-window-titlebar-region grid shrink-0 items-center gap-lg pb-xs pt-sm",
        homeSpaces
          ? // As far in at its start as the shell's gutter keeps its end: its middle is the window's.
            "pl-(--comma-window-gutter)"
          : cx("pr-lg", hasTrafficLights ? "pl-sm" : "pl-lg")
      )}
      data-guest={guest ? "true" : undefined}
      data-testid="comma-window-bar"
    >
      {/* The flank keeps the lights' 32px row height on every platform, so the
          bar stays 42px tall with or without them. On the chrome, without
          them its first button stands over the icon rail's middle. */}
      <div
        className={cx(
          "comma-window-bar-leading flex h-8 shrink-0 items-center",
          homeSpaces ? cx("gap-md", hasTrafficLights ? "pl-xxs" : "pl-sm") : "gap-lg"
        )}
      >
        {hasTrafficLights ? (
          // macOS paints the traffic lights into this slot (window-options.ts
          // centres them on the row); w-18 leaves comfortable breathing room
          // before the first toolbar button.
          <div
            aria-hidden="true"
            className="comma-native-window-controls h-8 w-18 shrink-0"
            data-testid="comma-native-window-controls"
          />
        ) : null}
        {homeSpaces ? <PageSidebarToggle /> : null}
        {showHistory ? <WindowHistoryButtons /> : null}
      </div>
      {guest ? <GuestSignUpBanner /> : <WindowBarSearch />}
      <div
        className={cx(
          "comma-window-bar-trailing flex shrink-0 items-center justify-end gap-xs",
          homeSpaces && "pr-lg"
        )}
      >
        {guest ? null : <ChatSidebarToggle />}
        {/* Windows draws no window buttons of its own (window-options.ts): the
            bar draws them after a divider. */}
        {hasWindowButtons ? <WindowButtons /> : null}
      </div>
    </Row>
  );
}

// Only the macOS Electron window paints traffic lights into the row
// (window-options.ts), and macOS hides them while the window is full screen;
// without them history leads at the trailing flank's inset.
export function useHasTrafficLights() {
  const bridge = getNativeBridge();
  const macWindow = bridge.platform === "electron" && bridge.os === "macos";
  const [fullScreen, setFullScreen] = useState(false);

  useEffect(() => {
    if (!macWindow) return;
    return bridge.surfaces.windowFullScreen.subscribe((snapshot) =>
      setFullScreen(snapshot.fullScreen)
    );
  }, [bridge, macWindow]);

  return macWindow && !fullScreen;
}

/**
 * Minimise, maximise (restore while maximised) and close for the Windows
 * window, drawn as the bar's other icon buttons after a divider. Hidden in full
 * screen, which has no window buttons.
 */
export function WindowButtons() {
  const messages = useCommaMessages();
  const bridge = getNativeBridge();
  const [maximized, setMaximized] = useState(false);
  const [fullScreen, setFullScreen] = useState(false);

  useEffect(
    () =>
      bridge.surfaces.windowMaximized.subscribe((snapshot) =>
        setMaximized(snapshot.maximized)
      ),
    [bridge]
  );
  useEffect(
    () =>
      bridge.surfaces.windowFullScreen.subscribe((snapshot) =>
        setFullScreen(snapshot.fullScreen)
      ),
    [bridge]
  );

  if (fullScreen) return null;
  const act = (action: WindowControlAction) =>
    void bridge.surfaces.windowControl({ action });

  return (
    <div
      className="comma-window-buttons flex shrink-0 items-center gap-xs"
      data-testid="comma-window-buttons"
    >
      <span
        aria-hidden="true"
        className="mx-xs h-4 w-px shrink-0 bg-border-primary"
        data-testid="comma-window-buttons-divider"
      />
      <ShellIconButton
        icon="window-minimize"
        label={messages.shell_window_minimize()}
        onClick={() => act("minimize")}
        testId="comma-window-minimize"
      />
      <ShellIconButton
        icon={maximized ? "window-restore" : "window-maximize"}
        label={
          maximized ? messages.shell_window_restore() : messages.shell_window_maximize()
        }
        onClick={() => act("toggleMaximize")}
        testId="comma-window-maximize"
      />
      <ShellIconButton
        icon="window-close"
        label={messages.shell_window_close()}
        onClick={() => act("close")}
        testId="comma-window-close"
        tone="danger"
      />
    </div>
  );
}

/** Desktop history arrows; web browsers provide their own navigation buttons. */
function WindowHistoryButtons() {
  const messages = useCommaMessages();
  const { canGoBack, canGoForward, goBack, goForward } = useWindowHistory();
  const backShortcut = useAppShortcutBinding("history-back");
  const forwardShortcut = useAppShortcutBinding("history-forward");

  return (
    <div className="comma-window-history flex shrink-0 items-center gap-xs">
      <ShellIconButton
        className="comma-icon-press"
        disabled={!canGoBack}
        icon="arrow-left"
        iconClassName="comma-icon-press-back"
        label={messages.shell_back()}
        onClick={goBack}
        {...(backShortcut ? { shortcut: appKeybindingKeycaps(backShortcut) } : {})}
      />
      <ShellIconButton
        className="comma-icon-press"
        disabled={!canGoForward}
        icon="arrow-right"
        iconClassName="comma-icon-press-forward"
        label={messages.shell_forward()}
        onClick={goForward}
        {...(forwardShortcut
          ? { shortcut: appKeybindingKeycaps(forwardShortcut) }
          : {})}
      />
    </div>
  );
}

/** Folds and brings back the page's sidebar; only a page that has one shows it. */
function PageSidebarToggle() {
  const messages = useCommaMessages();
  const sidebar = useShownSidebar();
  const shortcut = useAppShortcutBinding("toggle-page-sidebar");
  if (!sidebar) return null;
  return (
    <ShellIconButton
      controls={sidebar.controls}
      disabled={sidebar.crowded}
      expanded={sidebar.shown}
      expandedIcon="sidebar-left-filled"
      icon="layout-left"
      label={
        sidebar.shown
          ? messages.home_collapse_panel({ panel: sidebar.label })
          : messages.home_expand_panel({ panel: sidebar.label })
      }
      onClick={sidebar.toggle}
      {...(shortcut ? { shortcut: appKeybindingKeycaps(shortcut) } : {})}
      testId="comma-page-sidebar-toggle"
    />
  );
}

// The hint is the pointer path to the command palette; the palette's own
// chord (the go-search binding it names) is the keyboard one.
function WindowBarSearch() {
  const messages = useCommaMessages();
  const homeSpaces = useHomeSpacesEnabled();
  const { open: openCommandPalette } = useCommandPalette();
  const searchShortcut = useAppShortcutBinding("go-search");
  const hint = searchShortcut
    ? messages.shell_search_hint({ shortcut: formatAppKeybinding(searchShortcut) })
    : messages.nav_search();

  return (
    <div className="comma-window-bar-search-slot flex min-w-0 items-center justify-center px-md">
      <AriaButton
        className={cx(
          "comma-window-bar-search flex w-full min-w-0 max-w-[var(--comma-window-bar-search-max-width)] items-center justify-center rounded-full border-[0.5px] border-primary bg-main-panel-bg px-xs py-xs text-xs font-normal shadow-xs outline-none transition-colors duration-[50ms] focus-visible:shadow-focus-gray",
          homeSpaces
            ? "text-tertiary hover:text-secondary"
            : "text-placeholder hover:text-quaternary"
        )}
        data-testid="comma-window-bar-search"
        onPress={openCommandPalette}
      >
        <span className="truncate">{hint}</span>
      </AriaButton>
    </div>
  );
}

export function useWindowHistory() {
  const router = useRouter();
  const canGoBack = useCanGoBack();
  const [canGoForward, setCanGoForward] = useState(
    () => browserNavigation()?.canGoForward ?? false
  );

  useEffect(() => {
    const navigation = browserNavigation();
    if (navigation) {
      const updateCanGoForward = () => setCanGoForward(navigation.canGoForward);

      navigation.addEventListener("currententrychange", updateCanGoForward);
      updateCanGoForward();

      return () =>
        navigation.removeEventListener("currententrychange", updateCanGoForward);
    }

    let currentIndex = historyIndex(router.history.location.state);
    let maximumIndex = currentIndex;

    return router.history.subscribe(({ action, location }) => {
      currentIndex = historyIndex(location.state);
      maximumIndex =
        // A new navigation discards the browser's forward branch.
        action.type === "PUSH" ? currentIndex : Math.max(maximumIndex, currentIndex);

      setCanGoForward(currentIndex < maximumIndex);
    });
  }, [router.history]);

  // Open Settings steps through its own pages first; past either end, the
  // window's history goes on from the location Settings shows over.
  const settings = useSettingsPageHistory();
  return useMemo(
    () => ({
      canGoBack: Boolean(settings?.canGoBack) || canGoBack,
      canGoForward: Boolean(settings?.canGoForward) || canGoForward,
      goBack: () => {
        if (settings?.canGoBack) settings.goBack();
        else router.history.back();
      },
      goForward: () => {
        if (settings?.canGoForward) settings.goForward();
        else router.history.forward();
      },
    }),
    [canGoBack, canGoForward, router.history, settings]
  );
}

function browserNavigation() {
  return typeof window === "undefined" ? undefined : window.navigation;
}

function historyIndex(state: { __TSR_index: number }) {
  // oxlint-disable-next-line no-underscore-dangle -- TanStack Router owns this history index.
  return state.__TSR_index;
}
