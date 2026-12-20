import {
  commaHomeThreadSidebarMaxWidth,
  commaHomeThreadSidebarMinWidth,
  commaHomeThreadSidebarWidth,
} from "../shellGeometry";

/** The width a reader dragged Home's thread to, kept on this device. */
export const HOME_THREAD_WIDTH_KEY = "comma.home.threadWidth";

/** A stored width within the reader's bounds; anything unreadable is the default. */
export function normalizeHomeThreadWidth(value: unknown): number {
  const width =
    typeof value === "string" && value.trim() !== "" ? Number(value) : value;
  if (typeof width !== "number" || !Number.isFinite(width))
    return commaHomeThreadSidebarWidth;
  return Math.min(
    commaHomeThreadSidebarMaxWidth,
    Math.max(commaHomeThreadSidebarMinWidth, Math.round(width))
  );
}

export function readHomeThreadWidth(): number {
  try {
    return normalizeHomeThreadWidth(
      globalThis.localStorage?.getItem(HOME_THREAD_WIDTH_KEY) ?? undefined
    );
  } catch {
    return commaHomeThreadSidebarWidth;
  }
}

export function saveHomeThreadWidth(width: number): void {
  try {
    globalThis.localStorage?.setItem(
      HOME_THREAD_WIDTH_KEY,
      String(normalizeHomeThreadWidth(width))
    );
  } catch {
    // Storage off or full: the width holds for this visit only.
  }
}
