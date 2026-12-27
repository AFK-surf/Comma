import { shellLayout } from "@comma/ui/tokens";
import { useSyncExternalStore } from "react";

/**
 * The reader's page sidebars, kept on this device: one width for all of them, so the canvas beside them does not move
 * between pages, and for each page whether it is folded away.
 */
export type SidebarPage = "home" | "inbox" | "people" | "drive";

const WIDTH_KEY = "comma.sidebarWidth";
const foldKeys: Record<SidebarPage, string> = {
  home: "comma.home.greetCollapsed",
  inbox: "comma.inbox.sidebarFolded",
  people: "comma.people.sidebarFolded",
  drive: "comma.drive.sidebarFolded",
};

/** What a blocked write could not keep, for this visit. */
const unsaved = new Map<string, string | null>();
const listeners = new Set<() => void>();
const notify = () => {
  for (const listener of listeners) listener();
};

function read(key: string): string | null {
  const held = unsaved.get(key);
  if (held !== undefined) return held;
  try {
    return globalThis.localStorage?.getItem(key) ?? null;
  } catch {
    return null;
  }
}

function write(key: string, value: string | null) {
  try {
    if (value === null) globalThis.localStorage?.removeItem(key);
    else globalThis.localStorage?.setItem(key, value);
    unsaved.delete(key);
  } catch {
    unsaved.set(key, value);
  }
  notify();
}

function follow(event: StorageEvent) {
  if (event.key === null) unsaved.clear();
  else unsaved.delete(event.key);
  notify();
}

function subscribe(listener: () => void) {
  if (listeners.size === 0) globalThis.window?.addEventListener("storage", follow);
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) globalThis.window?.removeEventListener("storage", follow);
  };
}

export const clampSidebarWidth = (
  width: number,
  max: number = shellLayout.sidebarMaxWidth
) =>
  Math.max(
    shellLayout.sidebarMinWidth,
    Math.min(shellLayout.sidebarMaxWidth, max, Math.round(width))
  );

function readSidebarWidth(): number {
  const width = Number(read(WIDTH_KEY) ?? Number.NaN);
  return Number.isFinite(width) ? clampSidebarWidth(width) : shellLayout.sidebarWidth;
}

export function setSidebarWidth(width: number) {
  const next = clampSidebarWidth(width);
  write(WIDTH_KEY, next === shellLayout.sidebarWidth ? null : String(next));
}

export const useSidebarWidth = () =>
  useSyncExternalStore(subscribe, readSidebarWidth, () => shellLayout.sidebarWidth);

export function setSidebarFolded(page: SidebarPage, folded: boolean) {
  write(foldKeys[page], folded ? "1" : null);
}

export const useSidebarFolded = (page: SidebarPage) =>
  useSyncExternalStore(
    subscribe,
    () => read(foldKeys[page]) === "1",
    () => false
  );
