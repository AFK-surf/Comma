import { useSyncExternalStore } from "react";

export const FLOATING_LAYOUT_STORAGE_KEY = "comma.layout.floating-router.v1";

const listeners = new Set<() => void>();

function notifyListeners() {
  for (const listener of listeners) listener();
}

export function readFloatingLayoutEnabled(): boolean {
  if (typeof window === "undefined") return true;
  try {
    return window.localStorage.getItem(FLOATING_LAYOUT_STORAGE_KEY) !== "0";
  } catch {
    return true;
  }
}

export function setFloatingLayoutEnabled(enabled: boolean): void {
  if (typeof window !== "undefined") {
    try {
      if (enabled) window.localStorage.removeItem(FLOATING_LAYOUT_STORAGE_KEY);
      else window.localStorage.setItem(FLOATING_LAYOUT_STORAGE_KEY, "0");
    } catch {
      // Ignore storage quota / private mode failures.
    }
  }
  notifyListeners();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  if (typeof window === "undefined") {
    return () => {
      listeners.delete(listener);
    };
  }
  const onStorage = (event: StorageEvent) => {
    if (event.key === null || event.key === FLOATING_LAYOUT_STORAGE_KEY) listener();
  };
  window.addEventListener("storage", onStorage);
  return () => {
    listeners.delete(listener);
    window.removeEventListener("storage", onStorage);
  };
}

export function useFloatingLayoutEnabled(): boolean {
  return useSyncExternalStore(subscribe, readFloatingLayoutEnabled, () => true);
}
