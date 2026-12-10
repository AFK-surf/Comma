import { useSyncExternalStore } from "react";

/**
 * Whether the reader folded the Home desk's leading greeting rail
 * (HomeFirstPrinciples) from its seam handle. Open unless they folded it here.
 */
export const HOME_GREET_COLLAPSED_KEY = "comma.home.greetCollapsed";
const DECK_OPEN_REQUESTED_EVENT = "comma:home-deck-open-requested";
const GREET_COLLAPSE_CHANGED_EVENT = "comma:home-greet-collapse-changed";

/** Set when a write is blocked, so the fold still holds for this visit. */
let unsavedGreetCollapsed: boolean | undefined;

/** A request made while Home is not mounted (a shortcut that navigates to
 * Home), kept until Home subscribes. */
let deckOpenPending = false;

/** Opens the Home decision deck window, now or as soon as Home mounts. */
export function requestHomeDeckOpen(): void {
  deckOpenPending = true;
  globalThis.window?.dispatchEvent(new CustomEvent(DECK_OPEN_REQUESTED_EVENT));
}

export function subscribeHomeDeckOpen(listener: () => void): () => void {
  if (!globalThis.window) return () => undefined;
  const open = () => {
    deckOpenPending = false;
    listener();
  };
  if (deckOpenPending) open();
  window.addEventListener(DECK_OPEN_REQUESTED_EVENT, open);
  return () => {
    window.removeEventListener(DECK_OPEN_REQUESTED_EVENT, open);
  };
}

export function readHomeGreetCollapsed(): boolean {
  if (unsavedGreetCollapsed !== undefined) return unsavedGreetCollapsed;
  try {
    return globalThis.localStorage?.getItem(HOME_GREET_COLLAPSED_KEY) === "1";
  } catch {
    return false;
  }
}

export function setHomeGreetCollapsed(collapsed: boolean): void {
  unsavedGreetCollapsed = collapsed;
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      if (collapsed) storage.setItem(HOME_GREET_COLLAPSED_KEY, "1");
      else storage.removeItem(HOME_GREET_COLLAPSED_KEY);
      unsavedGreetCollapsed = undefined;
    }
  } catch {
    // Storage off or full: the fold holds for this visit only.
  }
  globalThis.window?.dispatchEvent(new CustomEvent(GREET_COLLAPSE_CHANGED_EVENT));
}

export function toggleHomeGreetCollapsed(): void {
  setHomeGreetCollapsed(!readHomeGreetCollapsed());
}

function subscribeGreet(listener: () => void): () => void {
  if (!globalThis.window) return () => undefined;
  const handleStorage = (event: StorageEvent) => {
    if (event.key !== null && event.key !== HOME_GREET_COLLAPSED_KEY) return;
    unsavedGreetCollapsed = undefined;
    listener();
  };
  window.addEventListener(GREET_COLLAPSE_CHANGED_EVENT, listener);
  window.addEventListener("storage", handleStorage);
  return () => {
    window.removeEventListener(GREET_COLLAPSE_CHANGED_EVENT, listener);
    window.removeEventListener("storage", handleStorage);
  };
}

export function useHomeGreetCollapsed(): boolean {
  return useSyncExternalStore(subscribeGreet, readHomeGreetCollapsed, () => false);
}
