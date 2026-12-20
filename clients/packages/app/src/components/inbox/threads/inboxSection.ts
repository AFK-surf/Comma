import type { ChatThreadSummary } from "@comma/chat-contract";
import { useCallback, useSyncExternalStore } from "react";
import type { RouterThreadListFilter } from "../../router-threads/useRouterThreads";

/**
 * The Inbox's lists: everything by when it came (the default), Tasks with the requests and invitations among them,
 * or the Router chat's threads.
 */
export type InboxSection = "all" | "tasks" | "threads";

const SECTION_KEY = "comma.inboxSection";

function readSection(): InboxSection {
  try {
    const stored = globalThis.sessionStorage?.getItem(SECTION_KEY);
    return stored === "tasks" || stored === "threads" ? stored : "all";
  } catch {
    return "all";
  }
}

// Remembered for the window's session, as the rail's width is for the device.
let section: InboxSection | undefined;
let filter: RouterThreadListFilter = {};
let openedThread: OpenedThread | undefined;
let heldThread: HeldThread | undefined;
const listeners = new Set<() => void>();

function emit() {
  for (const listener of listeners) listener();
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function setInboxSection(next: InboxSection) {
  if (section === next) return;
  section = next;
  try {
    globalThis.sessionStorage?.setItem(SECTION_KEY, next);
  } catch {
    // Storage refused (a private window): the choice lasts while the page does.
  }
  emit();
}

export function useInboxSection(): [InboxSection, (next: InboxSection) => void] {
  const current = useSyncExternalStore(
    subscribe,
    () => (section ??= readSection()),
    () => "all" as const
  );
  return [current, setInboxSection];
}

/** The Threads list's filters, shared by the list and the thread it opens (M and K step through what it shows). */
export function useInboxThreadFilter(): [
  RouterThreadListFilter,
  (next: RouterThreadListFilter) => void,
] {
  const current = useSyncExternalStore(
    subscribe,
    () => filter,
    () => filter
  );
  const set = useCallback((next: RouterThreadListFilter) => {
    filter = next;
    emit();
  }, []);
  return [current, set];
}

/** The thread the Inbox shows and the Router chat (workspace) it was opened in. */
export type OpenedThread = { rootMessageId: string; targetKey: string };

/**
 * Where the Inbox's open thread was opened. It outlives the chat session's subtree, which a workspace switch
 * remounts, so the Inbox can tell that the thread it shows belongs to the workspace it left.
 */
export function useInboxOpenedThread(): [
  OpenedThread | undefined,
  (next: OpenedThread) => void,
] {
  const current = useSyncExternalStore(
    subscribe,
    () => openedThread,
    () => openedThread
  );
  const set = useCallback((next: OpenedThread) => {
    if (
      openedThread?.rootMessageId === next.rootMessageId &&
      openedThread.targetKey === next.targetKey
    )
      return;
    openedThread = next;
    emit();
  }, []);
  return [current, set];
}

/**
 * The thread open beside the Unread only list, in the Router chat and platform it was opened under: the list keeps
 * it while it is open, though reading it took it out of the core's list. One for the list and the thread beside it.
 */
export type HeldThread = {
  targetKey: string;
  platform: string;
  summary: ChatThreadSummary;
};

export function useInboxHeldThread(): [
  HeldThread | undefined,
  (next: HeldThread | undefined) => void,
] {
  const current = useSyncExternalStore(
    subscribe,
    () => heldThread,
    () => heldThread
  );
  const set = useCallback((next: HeldThread | undefined) => {
    if (
      heldThread === next ||
      (heldThread &&
        next &&
        heldThread.targetKey === next.targetKey &&
        heldThread.platform === next.platform &&
        heldThread.summary === next.summary)
    )
      return;
    heldThread = next;
    emit();
  }, []);
  return [current, set];
}

/** For tests: back to the first visit's state. */
export function resetInboxSectionForTests() {
  section = undefined;
  filter = {};
  openedThread = undefined;
  heldThread = undefined;
  try {
    globalThis.sessionStorage?.removeItem(SECTION_KEY);
  } catch {
    // Nothing kept.
  }
  emit();
}
