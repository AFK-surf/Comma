import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";

/**
 * `hover`: shown while the pointer is on the rail's bell or on the popover, and
 * gone when it leaves both. `pinned`: stays when the pointer leaves and while
 * opening rows inside it, and closes on clicking outside, switching routes,
 * pressing the bell again, or pressing Escape.
 */
export type NotificationsPopoverMode = "closed" | "hover" | "pinned";

/** Stable actions: the value changes only with `enabled`. */
export interface NotificationsPopoverActions {
  enabled: boolean;
  /** The pointer came onto the bell or the popover. */
  hoverStart: () => void;
  /** The pointer left the bell or the popover. */
  hoverEnd: () => void;
  /** The bell's press: pins an unpinned popover, closes a pinned one. */
  togglePinned: () => void;
  close: () => void;
  /** The bell's element, which the popover sits beside. */
  registerAnchor: (element: HTMLElement | null) => void;
  anchor: () => HTMLElement | null;
}

/** How long the pointer can be off both the bell and the popover before a hover popover closes. */
export const NOTIFICATIONS_HOVER_CLOSE_MS = 160;
/** How long the pointer rests on the bell before a hover popover opens, so passing over it does not. */
export const NOTIFICATIONS_HOVER_OPEN_MS = 120;

const ActionsContext = createContext<NotificationsPopoverActions | null>(null);
const ModeContext = createContext<NotificationsPopoverMode>("closed");

export function NotificationsPopoverProvider({
  children,
  enabled,
}: {
  children: ReactNode;
  enabled: boolean;
}) {
  const [mode, setMode] = useState<NotificationsPopoverMode>("closed");
  const modeRef = useRef(mode);
  modeRef.current = mode;
  const anchorRef = useRef<HTMLElement | null>(null);
  const openTimer = useRef<CancelUiTimer | undefined>(undefined);
  const closeTimer = useRef<CancelUiTimer | undefined>(undefined);

  const clearTimers = useCallback(() => {
    openTimer.current?.();
    openTimer.current = undefined;
    closeTimer.current?.();
    closeTimer.current = undefined;
  }, []);

  const hoverStart = useCallback(() => {
    if (!enabled) return;
    closeTimer.current?.();
    closeTimer.current = undefined;
    if (modeRef.current !== "closed" || openTimer.current) return;
    openTimer.current = uiClock.after(NOTIFICATIONS_HOVER_OPEN_MS, () => {
      openTimer.current = undefined;
      setMode((current) => (current === "closed" ? "hover" : current));
    });
  }, [enabled]);

  const hoverEnd = useCallback(() => {
    openTimer.current?.();
    openTimer.current = undefined;
    if (modeRef.current !== "hover") return;
    closeTimer.current?.();
    closeTimer.current = uiClock.after(NOTIFICATIONS_HOVER_CLOSE_MS, () => {
      closeTimer.current = undefined;
      setMode((current) => (current === "hover" ? "closed" : current));
    });
  }, []);

  const togglePinned = useCallback(() => {
    if (!enabled) return;
    clearTimers();
    setMode((current) => (current === "pinned" ? "closed" : "pinned"));
  }, [clearTimers, enabled]);

  const close = useCallback(() => {
    clearTimers();
    setMode("closed");
  }, [clearTimers]);

  const registerAnchor = useCallback((element: HTMLElement | null) => {
    anchorRef.current = element;
  }, []);
  const anchor = useCallback(() => anchorRef.current, []);

  useEffect(() => clearTimers, [clearTimers]);

  const actions = useMemo<NotificationsPopoverActions>(
    () => ({
      anchor,
      close,
      enabled,
      hoverEnd,
      hoverStart,
      registerAnchor,
      togglePinned,
    }),
    [anchor, close, enabled, hoverEnd, hoverStart, registerAnchor, togglePinned]
  );

  return (
    <ActionsContext.Provider value={actions}>
      <ModeContext.Provider value={enabled ? mode : "closed"}>
        {children}
      </ModeContext.Provider>
    </ActionsContext.Provider>
  );
}

export function useOptionalNotificationsPopoverActions(): NotificationsPopoverActions | null {
  return useContext(ActionsContext);
}

export function useNotificationsPopoverMode(): NotificationsPopoverMode {
  return useContext(ModeContext);
}
