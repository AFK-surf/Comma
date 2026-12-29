import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import type {
  ChatConversationFile,
  ChatTaskRunChoice,
  ManualTaskStatus,
} from "@comma/chat-contract";
import type {
  ChatChannel,
  ChatSendOptions,
  QuestionCardAnswer,
} from "../channel/ChatChannel";
import {
  isStaleChatSessionError,
  useChatRegistry,
  type ChatRetainOptions,
} from "../ChatProvider";
import {
  idleConversationChannelState,
  type ChatImagePreviewRef,
} from "@comma/core/chat";
import {
  createViewStateProjection,
  type ComposerDraftSource,
} from "../composer/conversationDraft";

type PendingDraft = {
  registry: ReturnType<typeof useChatRegistry>;
  workspaceId: string;
  groupId: string;
  conversationId: string;
  draft: string;
};

export function useConversation(
  workspaceId: string | undefined,
  groupId: string | undefined,
  conversationId: string | undefined,
  retainOptions?: ChatRetainOptions
) {
  const routerChat = retainOptions?.routerChat === true;
  const registry = useChatRegistry();
  const [retained, setRetained] = useState<{
    registry: typeof registry;
    workspaceId: string;
    groupId: string;
    conversationId: string;
    channel: ChatChannel | null;
  } | null>(null);
  const activeLeaseRef = useRef<{
    registry: typeof registry;
    workspaceId: string;
    groupId: string;
    conversationId: string;
    channel: ChatChannel;
  } | null>(null);
  const pendingDraftRef = useRef<PendingDraft | null>(null);
  const pendingDraftListenersRef = useRef(new Set<() => void>());
  const current =
    retained?.registry === registry &&
    retained.workspaceId === workspaceId &&
    retained.groupId === groupId &&
    retained.conversationId === conversationId
      ? retained
      : null;
  const channel = current?.channel ?? null;
  const sessionStale = current !== null && channel === null;

  useEffect(() => {
    if (!workspaceId || !groupId || !conversationId) {
      pendingDraftRef.current = null;
      activeLeaseRef.current = null;
      setRetained(null);
      return undefined;
    }

    let lease;
    try {
      lease = registry.retain(
        workspaceId,
        groupId,
        conversationId,
        routerChat ? { routerChat } : undefined
      );
    } catch (error) {
      if (isStaleChatSessionError(error)) {
        pendingDraftRef.current = null;
        activeLeaseRef.current = null;
        setRetained({ registry, workspaceId, groupId, conversationId, channel: null });
        return undefined;
      }
      throw error;
    }
    activeLeaseRef.current = {
      registry,
      workspaceId,
      groupId,
      conversationId,
      channel: lease.channel,
    };
    const pending = pendingDraftRef.current;
    pendingDraftRef.current = null;
    if (
      pending &&
      pending.registry === registry &&
      pending.workspaceId === workspaceId &&
      pending.groupId === groupId &&
      pending.conversationId === conversationId
    ) {
      ignoreStaleSession(() => lease.channel.setDraft(pending.draft));
    }
    setRetained({
      registry,
      workspaceId,
      groupId,
      conversationId,
      channel: lease.channel,
    });

    return () => {
      if (activeLeaseRef.current?.channel === lease.channel) {
        activeLeaseRef.current = null;
      }
      if (
        pendingDraftRef.current &&
        pendingDraftRef.current.registry === registry &&
        pendingDraftRef.current.workspaceId === workspaceId &&
        pendingDraftRef.current.groupId === groupId &&
        pendingDraftRef.current.conversationId === conversationId
      ) {
        pendingDraftRef.current = null;
      }
      setRetained(null);
      lease.release();
    };
  }, [conversationId, groupId, registry, routerChat, workspaceId]);

  const subscribe = useCallback(
    (listener: () => void) => channel?.subscribe(listener) ?? (() => {}),
    [channel]
  );
  const getSnapshot = useCallback(
    () =>
      channel?.getSnapshot() ??
      (groupId && conversationId
        ? registry.getRetainedSnapshot(groupId, conversationId)
        : undefined) ??
      (!current && workspaceId && groupId && conversationId
        ? loadingConversationState
        : idleConversationChannelState),
    [channel, conversationId, current, groupId, registry, workspaceId]
  );

  // The view state skips draft-only emits; the draft has its own source, so
  // a keystroke re-renders the composer and none of this hook's consumers.
  const [projectViewState] = useState(createViewStateProjection);
  const getViewState = useCallback(
    () => projectViewState(getSnapshot()),
    [getSnapshot, projectViewState]
  );
  const state = useSyncExternalStore(subscribe, getViewState, getViewState);
  const draftSource = useMemo<ComposerDraftSource>(
    () => ({
      getSnapshot: () => {
        if (!channel) {
          const pending = pendingDraftRef.current;
          if (
            pending &&
            pending.registry === registry &&
            pending.workspaceId === workspaceId &&
            pending.groupId === groupId &&
            pending.conversationId === conversationId
          ) {
            return pending.draft;
          }
        }
        return getSnapshot().draft;
      },
      subscribe: (listener) => {
        if (channel) return channel.subscribe(listener);
        pendingDraftListenersRef.current.add(listener);
        return () => {
          pendingDraftListenersRef.current.delete(listener);
        };
      },
    }),
    [channel, conversationId, getSnapshot, groupId, registry, workspaceId]
  );

  // Keep every action identity stable per channel. These callbacks feed
  // React.memo boundaries downstream (Composer, ConversationThread rows), so
  // fresh arrow functions per render would silently defeat all of them.
  const actions = useMemo(
    () => ({
      acceptTaskReview: (reviewVersion: number) =>
        channel?.acceptTaskReview(reviewVersion),
      setTaskStatus: (status: ManualTaskStatus, expectedUpdatedAt: number) =>
        channel?.setTaskStatus(status, expectedUpdatedAt),
      setTaskRun: (run: ChatTaskRunChoice) =>
        channel?.setTaskRun?.(run) ??
        Promise.reject(new Error("This chat cannot switch its Task's model.")),
      attachFiles: (
        files: Parameters<ChatChannel["attachFiles"]>[0],
        questionMessageId?: string
      ) => channel?.attachFiles(files, questionMessageId),
      ...(channel?.attachConversationFiles
        ? {
            attachConversationFiles: (files: ChatConversationFile[]) =>
              channel.attachConversationFiles?.(files),
          }
        : {}),
      transcodesImages: channel?.transcodesImages === true,
      ...(channel?.pickAttachments
        ? { pickAttachments: () => channel.pickAttachments?.() }
        : {}),
      ...(channel?.previewLocalFile
        ? {
            previewLocalFile: (previewRef: ChatImagePreviewRef, signal?: AbortSignal) =>
              channel.previewLocalFile!(previewRef, signal),
          }
        : {}),
      // Background upkeep (sync, paging, draft mirroring, read marks) has
      // nothing to report once this lease's session is gone: a stale session
      // makes it a no-op. Actions the person waits on keep the error, so the
      // caller can undo what it showed and say it did not happen.
      clearPresentation: () => ignoreStaleSession(() => channel?.clearPresentation?.()),
      discard: (clientRequestId: string) => channel?.discard(clientRequestId),
      refresh: () => ignoreStaleSession(() => channel?.refresh()),
      older: () => ignoreStaleSession(() => channel?.older?.()),
      readTaskActivity: () => ignoreStaleSession(() => channel?.readTaskActivity?.()),
      removeAttachment: (id: string, questionMessageId?: string) =>
        channel?.removeAttachment(id, questionMessageId),
      retry: (clientRequestId: string) => channel?.retry(clientRequestId),
      retryAttachment: (id: string, questionMessageId?: string) =>
        channel?.retryAttachment(id, questionMessageId),
      answerQuestion: (answer: QuestionCardAnswer) =>
        channel?.answerQuestion?.(answer) ?? Promise.resolve(undefined),
      send: (text: string, options?: ChatSendOptions) => {
        // Who follows what becomes of a message hears that it went nowhere.
        if (!channel && options?.clientRequestId)
          throw new Error("no conversation to send to");
        return channel?.send(text, options);
      },
      setDraft: (draft: string) => {
        const targetChannel =
          channel ??
          (activeLeaseRef.current &&
          activeLeaseRef.current.registry === registry &&
          activeLeaseRef.current.workspaceId === workspaceId &&
          activeLeaseRef.current.groupId === groupId &&
          activeLeaseRef.current.conversationId === conversationId
            ? activeLeaseRef.current.channel
            : null);
        if (targetChannel) {
          return ignoreStaleSession(() => targetChannel.setDraft(draft));
        }
        if (sessionStale || !workspaceId || !groupId || !conversationId) {
          return undefined;
        }
        pendingDraftRef.current = {
          registry,
          workspaceId,
          groupId,
          conversationId,
          draft,
        };
        pendingDraftListenersRef.current.forEach((listener) => listener());
        return undefined;
      },
    }),
    [channel, conversationId, groupId, registry, sessionStale, workspaceId]
  );

  return useMemo(
    () => ({
      ...actions,
      channel,
      draftSource,
      state,
    }),
    [actions, channel, draftSource, state]
  );
}

const loadingConversationState = {
  ...idleConversationChannelState,
  status: "loading" as const,
  connection: "connecting" as const,
};

function ignoreStaleSession<T>(action: () => T): T | undefined {
  try {
    return action();
  } catch (error) {
    if (isStaleChatSessionError(error)) return undefined;
    throw error;
  }
}
