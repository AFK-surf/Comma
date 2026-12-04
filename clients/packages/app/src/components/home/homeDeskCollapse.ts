import { useSyncExternalStore } from "react";

/**
 * Whether the reader folded the Home desk's deck (HomeFirstPrinciples) from
 * its seam handle. Open unless they folded it here.
 *
 * Its own key, apart from the three-column Home's rails (homeRailCollapse.ts):
 * a Tasks rail folded on that Home is no choice about the desk, and reading
 * it would open the desk with its deck already gone. Per device, like that
 * choice, and safe to lose: the deck merely comes back.
 */
export const HOME_DESK_COLLAPSED_KEY = "comma.home.deskCollapsed";
const DESK_COLLAPSE_CHANGED_EVENT = "comma:home-desk-collapse-changed";

/** Set when a write is blocked, so the fold still holds for this visit. */
let unsavedCollapsed: boolean | undefined;

export function readHomeDeskCollapsed(): boolean {
  if (unsavedCollapsed !== undefined) return unsavedCollapsed;
  try {
    return globalThis.localStorage?.getItem(HOME_DESK_COLLAPSED_KEY) === "1";
  } catch {
    return false;
  }
}

export function setHomeDeskCollapsed(collapsed: boolean): void {
  unsavedCollapsed = collapsed;
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      if (collapsed) storage.setItem(HOME_DESK_COLLAPSED_KEY, "1");
      else storage.removeItem(HOME_DESK_COLLAPSED_KEY);
      unsavedCollapsed = undefined;
    }
  } catch {
    // Storage off or full: the fold holds for this visit only.
  }
  globalThis.window?.dispatchEvent(new CustomEvent(DESK_COLLAPSE_CHANGED_EVENT));
}

export function toggleHomeDeskCollapsed(): void {
  setHomeDeskCollapsed(!readHomeDeskCollapsed());
}

function subscribe(listener: () => void): () => void {
  if (!globalThis.window) return () => undefined;
  // Another window's fold (key null: its storage was cleared) wins over a
  // blocked write here.
  const handleStorage = (event: StorageEvent) => {
    if (event.key !== null && event.key !== HOME_DESK_COLLAPSED_KEY) return;
    unsavedCollapsed = undefined;
    listener();
  };
  window.addEventListener(DESK_COLLAPSE_CHANGED_EVENT, listener);
  window.addEventListener("storage", handleStorage);
  return () => {
    window.removeEventListener(DESK_COLLAPSE_CHANGED_EVENT, listener);
    window.removeEventListener("storage", handleStorage);
  };
}

export function useHomeDeskCollapsed(): boolean {
  return useSyncExternalStore(subscribe, readHomeDeskCollapsed, () => false);
}
