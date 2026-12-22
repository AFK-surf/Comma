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
import {
  useCanGoBack,
  useNavigate,
  useRouter,
  useRouterState,
} from "@tanstack/react-router";
import { isSettingsPath } from "./productShellPaths";

export type CommaSettingsOverlayValue = {
  /** The settings modal is showing over the current surface. */
  open: boolean;
  /** The category the modal was asked to open on (`openSettings(category)`), while it shows. */
  category?: string | undefined;
  /** Raises the modal, on `category` when given (a team's Members from the account menu). */
  openSettings: (category?: string) => void;
  closeSettings: () => void;
};

export const CommaSettingsOverlayContext = createContext<CommaSettingsOverlayValue>({
  open: false,
  openSettings: () => {},
  closeSettings: () => {},
});

/** Back and forward through the pages one open Settings has shown. */
export type SettingsPageHistory = {
  canGoBack: boolean;
  canGoForward: boolean;
  goBack: () => void;
  goForward: () => void;
};

// Its own contexts, so a page change re-renders only the history's readers
// (the window bar and the app shortcuts), not every reader of the overlay.
const SettingsPageHistoryContext = createContext<SettingsPageHistory | undefined>(
  undefined
);
const PublishSettingsPageHistoryContext = createContext<
  (history: SettingsPageHistory | undefined) => void
>(() => {});

/** The pages open Settings can step through, while it shows. */
export function useSettingsPageHistory() {
  return useContext(SettingsPageHistoryContext);
}

/** Settings hands the window's back and forward its own pages while it shows. */
export function usePublishSettingsPageHistory(history: SettingsPageHistory) {
  const publish = useContext(PublishSettingsPageHistoryContext);
  useEffect(() => publish(history), [history, publish]);
  useEffect(() => () => publish(undefined), [publish]);
}

/**
 * Settings is a modal, not a place: opening it leaves the product route (and
 * everything it has in flight) exactly where it was. `/settings` stays a
 * location so a deep link still lands on it; closing that one navigates back
 * to where the user came from, or Home when there is nothing to go back to.
 */
export function CommaSettingsOverlayProvider({ children }: { children: ReactNode }) {
  const pathname = useRouterState({ select: (state) => state.location.pathname });
  const canGoBack = useCanGoBack();
  const navigate = useNavigate();
  const router = useRouter();
  const [requested, setRequested] = useState(false);
  const [category, setCategory] = useState<string | undefined>(undefined);
  const [pageHistory, setPageHistory] = useState<SettingsPageHistory | undefined>();
  const routed = isSettingsPath(pathname);
  const openSettings = useCallback((next?: string) => {
    setCategory(next);
    setRequested(true);
  }, []);
  // A modal raised over one route does not follow the user to the next: a
  // navigation from inside it (the command palette opening a Task) lands on
  // that Task with Settings gone, as leaving the routed form of Settings does.
  const openedAtPathname = useRef(pathname);
  if (!requested) openedAtPathname.current = pathname;
  useEffect(() => {
    if (requested && pathname !== openedAtPathname.current) setRequested(false);
  }, [pathname, requested]);
  const closeSettings = useCallback(() => {
    setRequested(false);
    if (!routed) return;
    if (canGoBack) {
      router.history.back();
      return;
    }
    void navigate({ to: "/" });
  }, [canGoBack, navigate, routed, router.history]);
  const value = useMemo<CommaSettingsOverlayValue>(
    () => ({
      ...(requested && category ? { category } : {}),
      closeSettings,
      open: requested || routed,
      openSettings,
    }),
    [category, closeSettings, openSettings, requested, routed]
  );

  return (
    <CommaSettingsOverlayContext.Provider value={value}>
      <PublishSettingsPageHistoryContext.Provider value={setPageHistory}>
        <SettingsPageHistoryContext.Provider value={pageHistory}>
          {children}
        </SettingsPageHistoryContext.Provider>
      </PublishSettingsPageHistoryContext.Provider>
    </CommaSettingsOverlayContext.Provider>
  );
}

export function useCommaSettingsOverlay() {
  return useContext(CommaSettingsOverlayContext);
}
