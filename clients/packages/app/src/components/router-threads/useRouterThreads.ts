import type { ChatThreadSummary } from "@comma/chat-contract";
import { useCall, useTopic } from "@comma/core-client";
import type {
  RouterThreadMessagesValue,
  RouterThreadsValue,
} from "@comma/core/contract";
import { useCallback, useEffect, useMemo, useRef, useSyncExternalStore } from "react";
import type { RouterThreadTarget } from "./routerThreadHost";

export type RouterThreadListFilter = {
  /** Only threads with a reply the reader has not read. */
  unreadOnly?: boolean | undefined;
  /** Only threads a platform took part in (`slack`, `telegram`, …). */
  platform?: string | undefined;
};

const noThreads: readonly ChatThreadSummary[] = [];

/** A Router chat's active threads, newest reply first, as the core keeps them (`routerThreads`). */
export function useRouterThreadList(
  target: RouterThreadTarget | undefined,
  filter: RouterThreadListFilter = {}
) {
  const { value, error } = useTopic(
    target
      ? {
          topic: "routerThreads",
          workspace: target.workspaceId,
          group: target.groupId,
          conversation: target.conversationId,
          unreadOnly: filter.unreadOnly ? "true" : "",
          platform: filter.platform ?? "",
        }
      : null
  );
  return {
    value: value as RouterThreadsValue | undefined,
    items: value?.items ?? noThreads,
    error,
  };
}

/** One thread's root and replies (`routerThreadMessages`). */
export function useRouterThreadMessages(
  target: RouterThreadTarget | undefined,
  rootMessageId: string | undefined
) {
  const { value, error } = useTopic(
    target && rootMessageId
      ? {
          topic: "routerThreadMessages",
          workspace: target.workspaceId,
          group: target.groupId,
          conversation: target.conversationId,
          rootMessageId,
        }
      : null
  );
  return { value: value as RouterThreadMessagesValue | undefined, error };
}

/** The `routerThreads.*` calls on one Router chat. */
export function useRouterThreadActions(target: RouterThreadTarget | undefined) {
  const call = useCall();
  const workspace = target?.workspaceId ?? "";
  const group = target?.groupId ?? "";
  const conversation = target?.conversationId ?? "";
  return useMemo(() => {
    const named = { workspace, group, conversation };
    const ready = Boolean(workspace && group && conversation);
    const quiet = <T>(promise: Promise<T>) => promise.catch(() => undefined);
    return {
      loadMore: (filter: RouterThreadListFilter = {}) =>
        ready
          ? quiet(
              call("routerThreads.loadMore", {
                ...named,
                ...(filter.unreadOnly ? { unreadOnly: true } : {}),
                ...(filter.platform ? { platform: filter.platform } : {}),
              })
            )
          : Promise.resolve(undefined),
      loadOlder: (rootMessageId: string) =>
        ready
          ? quiet(call("routerThreads.loadOlder", { ...named, rootMessageId }))
          : Promise.resolve(undefined),
      markAllRead: () =>
        ready
          ? quiet(call("routerThreads.markAllRead", named))
          : Promise.resolve(undefined),
      markRead: (rootMessageId: string, readSeq?: number) =>
        ready
          ? call("routerThreads.markRead", {
              ...named,
              rootMessageId,
              ...(readSeq !== undefined ? { readSeq } : {}),
            })
          : Promise.reject(new Error("No Router chat")),
      markUnread: (rootMessageId: string) =>
        ready
          ? quiet(
              call("routerThreads.markRead", { ...named, rootMessageId, unread: true })
            )
          : Promise.resolve(undefined),
      prefetch: (rootMessageIds: string[]) =>
        ready && rootMessageIds.length > 0
          ? quiet(call("routerThreads.prefetch", { ...named, rootMessageIds }))
          : Promise.resolve(undefined),
      send: (rootMessageId: string, text: string) =>
        call("routerThreads.send", { ...named, rootMessageId, text }),
      setDraft: (rootMessageId: string, draft: string) =>
        ready
          ? quiet(call("routerThreads.setDraft", { ...named, rootMessageId, draft }))
          : Promise.resolve(undefined),
      setMuted: (rootMessageId: string, muted: boolean) =>
        ready
          ? quiet(call("routerThreads.setMuted", { ...named, rootMessageId, muted }))
          : Promise.resolve(undefined),
    };
  }, [call, conversation, group, workspace]);
}

export type RouterThreadActions = ReturnType<typeof useRouterThreadActions>;

/** Reads the threads either side of the open one, so M and K show them at once. */
export function usePrefetchNeighbourThreads(
  actions: RouterThreadActions,
  order: readonly ChatThreadSummary[],
  rootMessageId: string | undefined
) {
  const index = rootMessageId
    ? order.findIndex((item) => item.rootMessageId === rootMessageId)
    : -1;
  const previous = index > 0 ? order[index - 1]?.rootMessageId : undefined;
  const next = index >= 0 ? order[index + 1]?.rootMessageId : undefined;
  useEffect(() => {
    const ids = [next, previous].filter((id): id is string => Boolean(id));
    void actions.prefetch(ids);
  }, [actions, next, previous]);
}

/**
 * Marks the open thread read up to its latest reply once the reader is looking: the window is shown and focused,
 * and they arrived there or acted inside it, as `useMarkHomeRouterRead` does for the main chat. Each read position
 * is sent once.
 */
export function useMarkRouterThreadRead({
  actions,
  enabled,
  rootMessageId,
  summary,
  surfaceRef,
}: {
  actions: RouterThreadActions;
  enabled: boolean;
  rootMessageId: string | undefined;
  summary: ChatThreadSummary | null | undefined;
  surfaceRef: React.RefObject<HTMLElement | null>;
}) {
  const sent = useRef<string | null>(null);
  const lastReplySeq = summary?.lastReplySeq;
  const needsRead =
    summary !== null &&
    summary !== undefined &&
    (summary.unread || summary.readSeq < summary.lastReplySeq);
  const acknowledge = useCallback(() => {
    if (!enabled || !rootMessageId || !needsRead || lastReplySeq === undefined) return;
    if (typeof document !== "undefined") {
      if (document.visibilityState === "hidden") return;
      if (typeof document.hasFocus === "function" && !document.hasFocus()) return;
    }
    const key = `${rootMessageId}:${lastReplySeq}`;
    if (sent.current === key) return;
    sent.current = key;
    void actions.markRead(rootMessageId, lastReplySeq).catch(() => {
      if (sent.current === key) sent.current = null;
    });
  }, [actions, enabled, lastReplySeq, needsRead, rootMessageId]);
  useEffect(() => {
    acknowledge();
    if (!enabled || typeof window === "undefined") return undefined;
    const surface = surfaceRef.current;
    const onFocus = () => acknowledge();
    window.addEventListener("focus", onFocus);
    surface?.addEventListener("pointerdown", onFocus, { passive: true });
    surface?.addEventListener("keydown", onFocus);
    surface?.addEventListener("wheel", onFocus, { passive: true });
    return () => {
      window.removeEventListener("focus", onFocus);
      surface?.removeEventListener("pointerdown", onFocus);
      surface?.removeEventListener("keydown", onFocus);
      surface?.removeEventListener("wheel", onFocus);
    };
  }, [acknowledge, enabled, surfaceRef]);
}

/*
 * A thread marked unread by hand while it shows stays unread while it shows: its own pane reads it only once a newer
 * reply comes, or once it opens again. The mark comes from the thread's menu or from its row in a list beside it, so it
 * lives here, keyed by the thread, and holds only while a pane shows that thread.
 */
const openThreadPanes = new Map<string, number>();
const keptUnreadSeq = new Map<string, number>();
const keptUnreadListeners = new Set<() => void>();

function routerThreadKey(target: RouterThreadTarget, rootMessageId: string) {
  return `${target.workspaceId}\0${target.groupId}\0${target.conversationId}\0${rootMessageId}`;
}

function emitKeptUnread() {
  for (const listener of keptUnreadListeners) listener();
}

function subscribeKeptUnread(listener: () => void) {
  keptUnreadListeners.add(listener);
  return () => {
    keptUnreadListeners.delete(listener);
  };
}

/** Counts a pane showing the thread while it is mounted; the last one to go lets its kept mark go too. */
export function useRouterThreadPaneOpen(
  target: RouterThreadTarget,
  rootMessageId: string | undefined
) {
  const key = rootMessageId ? routerThreadKey(target, rootMessageId) : undefined;
  useEffect(() => {
    if (!key) return undefined;
    openThreadPanes.set(key, (openThreadPanes.get(key) ?? 0) + 1);
    return () => {
      const left = (openThreadPanes.get(key) ?? 1) - 1;
      if (left > 0) {
        openThreadPanes.set(key, left);
        return;
      }
      openThreadPanes.delete(key);
      if (keptUnreadSeq.delete(key)) emitKeptUnread();
    };
  }, [key]);
}

/** Keeps a thread unread up to `lastReplySeq` while a pane shows it; a thread no pane shows is read when opened. */
export function keepRouterThreadUnreadWhileOpen(
  target: RouterThreadTarget,
  rootMessageId: string,
  lastReplySeq: number
) {
  const key = routerThreadKey(target, rootMessageId);
  if ((openThreadPanes.get(key) ?? 0) === 0 || keptUnreadSeq.get(key) === lastReplySeq)
    return;
  keptUnreadSeq.set(key, lastReplySeq);
  emitKeptUnread();
}

/** Lets a kept unread mark go: the reader marked the thread read. */
export function clearRouterThreadKeptUnread(
  target: RouterThreadTarget,
  rootMessageId: string
) {
  if (keptUnreadSeq.delete(routerThreadKey(target, rootMessageId))) emitKeptUnread();
}

/** The reply up to which the thread is kept unread, if it is. */
export function useKeptRouterThreadUnreadSeq(
  target: RouterThreadTarget,
  rootMessageId: string | undefined
): number | undefined {
  const key = rootMessageId ? routerThreadKey(target, rootMessageId) : undefined;
  const read = useCallback(() => (key ? keptUnreadSeq.get(key) : undefined), [key]);
  return useSyncExternalStore(subscribeKeptUnread, read, read);
}

/** For tests: no pane open, nothing kept. */
export function resetRouterThreadKeptUnreadForTests() {
  openThreadPanes.clear();
  keptUnreadSeq.clear();
  emitKeptUnread();
}
