import type { WorkspacesValue } from "@comma/core/contract";
import {
  createContext,
  useContext,
  useLayoutEffect,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import { useWorkspaces } from "./activeWorkspace";

/**
 * Home Spaces (`home_spaces_enabled`): the shell whose icon rail and page sidebars stand on one ground, and the Home
 * built for it. Off for everyone who has not turned it on under Settings → Debug; off, the window is the one before it.
 */
const HomeSpacesContext = createContext(false);

export const useHomeSpacesEnabled = () => useContext(HomeSpacesContext);

/** Core reads the flag once with the workspace list. */
export const homeSpacesEnabledIn = (list: WorkspacesValue | undefined) =>
  list?.homeSpacesEnabled === true;

/** What this device showed last, so a window that has it on does not open in the other shell while the list loads. */
const LAST_SHOWN_KEY = "comma.homeSpaces";

function lastShown() {
  try {
    return globalThis.localStorage?.getItem(LAST_SHOWN_KEY) === "1";
  } catch {
    return false;
  }
}

function keepShown(enabled: boolean) {
  try {
    if (enabled) globalThis.localStorage?.setItem(LAST_SHOWN_KEY, "1");
    else globalThis.localStorage?.removeItem(LAST_SHOWN_KEY);
  } catch {
    // Storage off or full: the next window opens in the shell before it.
  }
}

/** Reads the signed-in person's flag for the product frame. */
export function HomeSpacesProvider({ children }: { children: ReactNode }) {
  const list = useWorkspaces();
  const known = list?.status === "ready" ? homeSpacesEnabledIn(list) : undefined;
  useLayoutEffect(() => {
    if (known !== undefined) keepShown(known);
  }, [known]);
  return <HomeSpacesScope enabled={known ?? lastShown()}>{children}</HomeSpacesScope>;
}

let shown = false;
const listeners = new Set<() => void>();

/**
 * The shell with the flag at `enabled`: for what is inside, for the page's styles (`data-home-spaces` on the root), and
 * for what stands outside the product frame.
 */
export function HomeSpacesScope({
  children,
  enabled,
}: {
  children: ReactNode;
  enabled: boolean;
}) {
  return (
    <HomeSpacesContext.Provider value={enabled}>
      {/* Before the children: what they measure as they mount stands in the shell's styles already. */}
      <ShowHomeSpaces enabled={enabled} />
      {children}
    </HomeSpacesContext.Provider>
  );
}

function ShowHomeSpaces({ enabled }: { enabled: boolean }) {
  useLayoutEffect(() => {
    if (!enabled) return undefined;
    show(true);
    return () => show(false);
  }, [enabled]);
  return null;
}

function show(next: boolean) {
  shown = next;
  document.documentElement.toggleAttribute("data-home-spaces", next);
  for (const listener of listeners) listener();
}

/** Whether the window shows it, read outside the product frame: the shortcuts' registry stands above it. */
export const useHomeSpacesShown = () =>
  useSyncExternalStore(
    (listener) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    () => shown,
    () => false
  );
