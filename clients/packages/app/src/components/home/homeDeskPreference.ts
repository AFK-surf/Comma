import { useSyncExternalStore } from "react";

export const HOME_DESK_STORAGE_KEY = "comma.home.desk.v1";

const listeners = new Set<() => void>();

function notifyListeners() {
  for (const listener of listeners) listener();
}

export function readHomeDeskEnabled(): boolean {
  if (typeof window === "undefined") return true;
  try {
    return window.localStorage.getItem(HOME_DESK_STORAGE_KEY) !== "0";
  } catch {
    return true;
  }
}

export function setHomeDeskEnabled(enabled: boolean): void {
  if (typeof window !== "undefined") {
    try {
      if (enabled) window.localStorage.removeItem(HOME_DESK_STORAGE_KEY);
      else window.localStorage.setItem(HOME_DESK_STORAGE_KEY, "0");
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
    if (event.key === null || event.key === HOME_DESK_STORAGE_KEY) listener();
  };
  window.addEventListener("storage", onStorage);
  return () => {
    listeners.delete(listener);
    window.removeEventListener("storage", onStorage);
  };
}

export function useHomeDeskEnabled(): boolean {
  return useSyncExternalStore(subscribe, readHomeDeskEnabled, () => true);
}
