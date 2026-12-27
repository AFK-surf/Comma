import { useWindowHistory } from "../WindowBar";
import { requestHomeDeckOpen } from "../home/homeDeskCollapse";
import { useApplicationMenu } from "../application-menu/useApplicationMenu";
import { useIsGuestSession } from "../auth-context";
import { useHomeSpacesEnabled } from "../homeSpacesFlag";
import { formatAppKeybinding } from "@comma/ui/components/settings-shortcut";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  APP_KEYBINDING_SEQUENCE_TIMEOUT_MS,
  detectAppKeybindingPlatform,
  isEditableTarget,
  matchesAppKeyStroke,
  type AppKeyCode,
} from "@comma/ui/components/settings-shortcut";
import { useNavigate, useRouter } from "@tanstack/react-router";
import { useCallback, useEffect, useMemo, useRef } from "react";
import { useChatSidebar } from "../chat-sidebar/ChatSidebarContext";
import {
  useCommandPalette,
  useProvideCommandPaletteShortcutRunner,
} from "../search/CommandPaletteContext";
import { isOnboardingOpen } from "../onboarding/onboardingPresence";
import { useCommaSettingsOverlay } from "../settingsOverlay";
import { toggleShownSidebar, useShownSidebar } from "../shell/shownSidebar";
import { useOptionalRouterChatFloatingActions } from "../router-floating/RouterChatFloatingContext";
import { useNewTaskDialog } from "../tasks/station/NewTaskDialogContext";
import type { AppShortcutId } from "./appShortcutRegistry";
import { typeSelectPopoverSelector } from "./typeSelectPopover";
import { useCommaAppShortcuts } from "./commaAppShortcuts";

type SequenceCandidate = {
  id: AppShortcutId;
  codes: readonly AppKeyCode[];
};

type SequenceState = {
  candidates: readonly SequenceCandidate[];
  index: number;
};

type NavigationShortcutId =
  | "go-settings"
  | "go-comma-assistant"
  | "go-search"
  | "go-inbox"
  | "go-drive"
  | "go-tasks"
  | "go-plugins"
  | "history-back"
  | "history-forward";

type ShellShortcutId =
  | "new-task"
  | "toggle-page-sidebar"
  | "toggle-right-sidebar"
  | "toggle-comma-chat";

const navigationShortcutIds = [
  "go-settings",
  "go-comma-assistant",
  "go-search",
  "go-inbox",
  "go-drive",
  "go-tasks",
  "go-plugins",
  "history-back",
  "history-forward",
] as const satisfies readonly NavigationShortcutId[];

const shellShortcutIds = [
  "new-task",
  "toggle-page-sidebar",
  "toggle-right-sidebar",
  "toggle-comma-chat",
] as const satisfies readonly ShellShortcutId[];

const productShortcutIds = [
  ...navigationShortcutIds,
  ...shellShortcutIds,
] as const satisfies readonly AppShortcutId[];

// A guest Session has no Chat Sidebar, no Task search, makes no Tasks and
// has no floating Comma chat.
const guestUnavailableShortcutIds: ReadonlySet<AppShortcutId> = new Set([
  "go-search",
  "new-task",
  "toggle-right-sidebar",
  "toggle-comma-chat",
]);

// Chords on the primary modifier (⌘ on macOS, Ctrl elsewhere) edit no text,
// so these also run from a composer or another text field.
const primaryChordInTextShortcutIds = ["new-task", "toggle-comma-chat"] as const;
/** The product's commands in this shell: only Home Spaces has page sidebars to fold. */
const shellProductShortcutIds = (homeSpaces: boolean): readonly AppShortcutId[] =>
  homeSpaces
    ? productShortcutIds
    : productShortcutIds.filter((id) => id !== "toggle-page-sidebar");

const navigationShortcutIdSet: ReadonlySet<AppShortcutId> = new Set(
  navigationShortcutIds
);

const navigationTargets: Partial<
  Record<
    NavigationShortcutId,
    "/" | "/settings" | "/inbox" | "/drive" | "/tasks" | "/plugins"
  >
> = {
  "go-comma-assistant": "/",
  "go-inbox": "/inbox",
  "go-drive": "/drive",
  "go-tasks": "/tasks",
  "go-plugins": "/plugins",
};

function useScopedAppShortcutListener(
  ids: readonly AppShortcutId[],
  runShortcut: (id: AppShortcutId) => void
) {
  const { bindings } = useCommaAppShortcuts();
  const sequenceRef = useRef<SequenceState | undefined>(undefined);
  const sequenceTimerRef = useRef<CancelUiTimer | undefined>(undefined);

  useEffect(() => {
    const clearSequence = () => {
      sequenceRef.current = undefined;
      if (sequenceTimerRef.current !== undefined) {
        sequenceTimerRef.current();
        sequenceTimerRef.current = undefined;
      }
    };

    const armSequenceTimeout = () => {
      if (sequenceTimerRef.current !== undefined) {
        sequenceTimerRef.current();
      }
      sequenceTimerRef.current = uiClock.after(
        APP_KEYBINDING_SEQUENCE_TIMEOUT_MS,
        () => {
          sequenceRef.current = undefined;
          sequenceTimerRef.current = undefined;
        }
      );
    };

    const run = (id: AppShortcutId) => {
      clearSequence();
      runShortcut(id);
    };

    const onKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.repeat) return;
      // The first-launch onboarding covers the shell these shortcuts drive.
      if (isOnboardingOpen()) return;
      const shortcutControl =
        event.target instanceof HTMLElement
          ? event.target.closest(
              '[data-slot="settings-shortcut"], [data-slot="settings-keybinding"]'
            )
          : null;

      // Search is a global command surface. Its chord must also toggle while
      // focus is inside a composer, the palette input, or an idle shortcut
      // control. A shortcut control that is actively recording stops the event
      // before it reaches this window listener.
      if (ids.includes("go-search")) {
        const searchBinding = bindings["go-search"];
        if (
          searchBinding?.kind === "chord" &&
          matchesAppKeyStroke(searchBinding.stroke, event)
        ) {
          event.preventDefault();
          run("go-search");
          return;
        }
      }
      if (shortcutControl) return;
      // A chord on the primary modifier (⌘ on macOS, Ctrl elsewhere) edits no
      // text, so New Task opens from a composer too. macOS text fields do use
      // Control chords (Ctrl+N moves down a line), so those stay theirs.
      for (const id of primaryChordInTextShortcutIds) {
        if (!ids.includes(id)) continue;
        const binding = bindings[id];
        if (
          binding?.kind === "chord" &&
          binding.stroke.modifiers[
            detectAppKeybindingPlatform() === "macos" ? "meta" : "control"
          ] &&
          matchesAppKeyStroke(binding.stroke, event)
        ) {
          event.preventDefault();
          run(id);
          return;
        }
      }
      if (isEditableTarget(event.target)) return;

      const unmodified =
        !event.altKey && !event.ctrlKey && !event.metaKey && !event.shiftKey;
      // Letters there pick an option by name, such as a font by its family,
      // so they must not also run a letter sequence.
      if (
        unmodified &&
        event.target instanceof Element &&
        event.target.closest(typeSelectPopoverSelector)
      ) {
        return;
      }
      const activeSequence = sequenceRef.current;
      if (activeSequence) {
        const candidates = unmodified
          ? activeSequence.candidates.filter(
              ({ codes }) => codes[activeSequence.index] === event.code
            )
          : [];
        if (candidates.length > 0) {
          event.preventDefault();
          const nextIndex = activeSequence.index + 1;
          const completed = candidates.find(({ codes }) => nextIndex >= codes.length);
          if (completed) {
            run(completed.id);
            return;
          }
          sequenceRef.current = { candidates, index: nextIndex };
          armSequenceTimeout();
          return;
        }
        clearSequence();
      }

      for (const id of ids) {
        if (id === "go-search") continue;
        const binding = bindings[id];
        if (!binding || binding.kind !== "chord") continue;
        if (!matchesAppKeyStroke(binding.stroke, event)) continue;
        event.preventDefault();
        run(id);
        return;
      }

      if (!unmodified) return;
      const candidates = ids.flatMap<SequenceCandidate>((id) => {
        const binding = bindings[id];
        if (!binding || binding.kind !== "sequence") return [];
        if (binding.codes[0] !== event.code) return [];
        return [{ id, codes: binding.codes }];
      });
      if (candidates.length === 0) return;

      event.preventDefault();
      sequenceRef.current = { candidates, index: 1 };
      armSequenceTimeout();
    };

    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      clearSequence();
    };
  }, [bindings, ids, runShortcut]);
}

function useAppNavigationShortcutRunner() {
  const navigate = useNavigate();
  const router = useRouter();
  const { openSettings } = useCommaSettingsOverlay();
  const { toggle: toggleCommandPalette } = useCommandPalette();
  const history = useWindowHistory();
  return useCallback(
    (id: AppShortcutId) => {
      if (id === "go-settings") {
        openSettings();
        return;
      }
      if (id === "go-search") {
        toggleCommandPalette();
        return;
      }
      const target = navigationTargets[id as NavigationShortcutId];
      if (target) {
        if (router.state.location.pathname === target) return;
        void navigate({ to: target });
        return;
      }
      if (id === "history-back") {
        history.goBack();
        return;
      }
      if (id === "history-forward") {
        history.goForward();
      }
    },
    [
      history,
      navigate,
      openSettings,
      router.state.location.pathname,
      toggleCommandPalette,
    ]
  );
}

function useAppShellShortcutRunner() {
  const { toggleActive } = useChatSidebar();
  const newTask = useNewTaskDialog();
  const navigate = useNavigate();
  // Actions only: opening or closing the Router must not rebuild the runner or
  // re-attach the key listener.
  const routerFloating = useOptionalRouterChatFloatingActions();
  return useCallback(
    (id: AppShortcutId) => {
      if (id === "new-task") {
        newTask.open();
        return;
      }
      if (id === "toggle-comma-chat") {
        if (routerFloating?.enabled) routerFloating.toggle();
        else void navigate({ to: "/" });
        return;
      }
      if (id === "toggle-page-sidebar") {
        toggleShownSidebar();
        return;
      }
      if (id === "toggle-right-sidebar") {
        toggleActive();
      }
    },
    [navigate, newTask, routerFloating, toggleActive]
  );
}

export function useAppProductShortcutListener() {
  const runNavigationShortcut = useAppNavigationShortcutRunner();
  const runShellShortcut = useAppShellShortcutRunner();
  const runShortcut = useCallback(
    (id: AppShortcutId) => {
      if (navigationShortcutIdSet.has(id)) {
        runNavigationShortcut(id);
        return;
      }
      runShellShortcut(id);
    },
    [runNavigationShortcut, runShellShortcut]
  );
  useProvideCommandPaletteShortcutRunner(runShortcut);

  const { bindings } = useCommaAppShortcuts();
  const guest = useIsGuestSession();
  const navigate = useNavigate();
  const rightSidebar = useChatSidebar();
  const homeSpaces = useHomeSpacesEnabled();
  const shellShortcuts = useMemo(
    () => shellProductShortcutIds(homeSpaces),
    [homeSpaces]
  );
  const pageSidebar = useShownSidebar();
  const history = useWindowHistory();
  const newTask = useNewTaskDialog();
  useApplicationMenu([
    ...shellShortcuts.map((id) => {
      const binding = bindings[id];
      const key = binding?.kind === "chord" ? binding.stroke : undefined;
      const keyNames: Record<string, string> = {
        Comma: ",",
        BracketLeft: "[",
        BracketRight: "]",
      };
      const accelerator = key
        ? [
            key.modifiers.meta && "Super",
            key.modifiers.control && "Control",
            key.modifiers.alt && "Alt",
            key.modifiers.shift && "Shift",
            keyNames[key.code] ?? key.code.replace(/^Key|^Digit/, ""),
          ]
            .filter(Boolean)
            .join("+")
        : undefined;
      return {
        id,
        enabled:
          !(guest && guestUnavailableShortcutIds.has(id)) &&
          (id !== "new-task" || newTask.available) &&
          (id !== "toggle-page-sidebar" ||
            (pageSidebar !== null && !pageSidebar.crowded)) &&
          (id !== "history-back" || history.canGoBack) &&
          (id !== "history-forward" || history.canGoForward),
        run: () => runShortcut(id),
        ...(accelerator ? { accelerator } : {}),
        ...(binding?.kind === "sequence"
          ? { shortcutLabel: formatAppKeybinding(binding).replaceAll(" ", " → ") }
          : {}),
        ...(id === "toggle-right-sidebar" ? { checked: rightSidebar.isOpen } : {}),
        ...(id === "toggle-page-sidebar"
          ? { checked: pageSidebar?.shown ?? false }
          : {}),
      };
    }),
    {
      id: "go-routines",
      enabled: true,
      run: () => {
        requestHomeDeckOpen();
        return navigate({ to: "/" });
      },
    },
    {
      id: "go-shortcuts",
      enabled: true,
      run: () => {
        window.location.hash = "/settings?category=keyboard-shortcuts";
      },
    },
    {
      id: "go-recording-settings",
      enabled: true,
      run: () => {
        window.location.hash = "/settings?category=meeting";
      },
    },
  ]);
  const shortcutIds = useMemo(
    () =>
      guest
        ? shellShortcuts.filter((id) => !guestUnavailableShortcutIds.has(id))
        : shellShortcuts,
    [guest, shellShortcuts]
  );
  useScopedAppShortcutListener(shortcutIds, runShortcut);
}

export function AppProductShortcutListener() {
  useAppProductShortcutListener();
  return null;
}
