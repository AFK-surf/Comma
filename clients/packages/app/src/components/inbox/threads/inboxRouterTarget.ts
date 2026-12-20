import { useCallback, useMemo, useSyncExternalStore } from "react";
import { useWorkspacePreference } from "../../activeWorkspace";
import {
  useHomeConversationTarget,
  useOptionalChatActionRegistry,
} from "../../chat/ChatProvider";
import {
  useRouterThreadsEnabled,
  type RouterThreadTarget,
} from "../../router-threads/routerThreadHost";
import { useRouterThreadList } from "../../router-threads/useRouterThreads";

type HomeTarget = ReturnType<typeof useHomeConversationTarget>;

/**
 * The Router chat of `home` while it is the active workspace's, and has threads: without them there is none, so nothing
 * lists, counts or asks for its threads.
 */
function useActiveRouterTarget(home: HomeTarget): RouterThreadTarget | undefined {
  const enabled = useRouterThreadsEnabled();
  const workspaceId = useWorkspacePreference();
  const conversationId = home?.conversationId;
  const groupId = home?.groupId;
  const homeWorkspaceId = home?.workspaceId;
  return useMemo(
    () =>
      enabled &&
      conversationId &&
      groupId &&
      homeWorkspaceId &&
      (!workspaceId || workspaceId === homeWorkspaceId)
        ? { conversationId, groupId, workspaceId: homeWorkspaceId }
        : undefined,
    [conversationId, enabled, groupId, homeWorkspaceId, workspaceId]
  );
}

/** The active workspace's Router chat, whose threads the Inbox lists. */
export function useInboxRouterTarget(): RouterThreadTarget | undefined {
  return useActiveRouterTarget(useHomeConversationTarget());
}

const unsubscribeNothing = () => {};

/**
 * Whether a thread of the active workspace's Router chat has an unread reply (a muted one does not count). A folded
 * thread's replies show only in the Inbox, so the Inbox's own dot carries them. Read from outside the chat's consumer
 * boundary too (the icon rail): without a chat session there is no Router chat, and nothing unread.
 */
export function useInboxThreadsUnread(): boolean {
  const registry = useOptionalChatActionRegistry();
  const subscribe = useCallback(
    (listener: () => void) =>
      registry
        ? registry.subscribeHomeConversationTarget(listener)
        : unsubscribeNothing,
    [registry]
  );
  const getSnapshot = useCallback(
    () => registry?.getHomeConversationTarget(),
    [registry]
  );
  const home = useSyncExternalStore(subscribe, getSnapshot, getSnapshot);
  const { value } = useRouterThreadList(useActiveRouterTarget(home));
  return (value?.unreadThreadCount ?? 0) > 0;
}
