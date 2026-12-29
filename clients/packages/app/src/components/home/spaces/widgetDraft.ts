import { useSyncExternalStore } from "react";

/**
 * What the reader is asking a widget for. Home's New widget and the composer's
 * `/ New widget` write the same one, so it goes on where it was left.
 */
export interface WidgetDraft {
  readonly text: string;
  /** Where the widget goes; the Space the reader is in without it. */
  readonly spaceId?: string | undefined;
}

const none: WidgetDraft = { text: "" };
const drafts = new Map<string, WidgetDraft>();
const listeners = new Set<() => void>();

export const readWidgetDraft = (key: string) => drafts.get(key) ?? none;

export function writeWidgetDraft(key: string, change: Partial<WidgetDraft>) {
  const next = { ...readWidgetDraft(key), ...change };
  if (next.text || next.spaceId) drafts.set(key, next);
  else drafts.delete(key);
  for (const listener of listeners) listener();
}

export const subscribeWidgetDraft = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};

export const useWidgetDraft = (key: string) => {
  const read = () => readWidgetDraft(key);
  return useSyncExternalStore(subscribeWidgetDraft, read, read);
};
