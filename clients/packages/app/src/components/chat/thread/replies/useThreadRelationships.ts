import { useCallback, useContext, useMemo } from "react";
import type { CommaConversationKind } from "@comma/core/api-schemas";
import type { ChatAssistantDraft, ChatMessage } from "@comma/core/chat";
import { visibleReplyIdentityKey } from "@comma/core/chat";
import type { ConversationLayout } from "../layout/conversationLayout";
import type { ThreadTurnWindow } from "../navigation/useThreadTurnWindow";
import type { RevealTurn } from "../navigation/useTurnReveal";
import type { useStickToBottom } from "../scroll/useStickToBottom";
import { ThreadWorkerNameContext } from "../threadContexts";
import {
  messageRelationships,
  messageThreadRoots,
  type ReplyChainState,
  type RowRelationshipProps,
} from "./messageRelationships";
import { useReplyActions } from "./useReplyActions";
import type { useReplyChainHighlight } from "./useReplyChainHighlight";
import type { useReplyHistory } from "./useReplyHistory";
import { useReplyPreviewAvatar } from "./useReplyPreviewAvatar";
import { useRouterThreadsEnabled } from "../../../router-threads/routerThreadHost";

function questionAnswerTargetId(
  message: ChatMessage | undefined,
  messageById: ReadonlyMap<string, ChatMessage>
): string | undefined {
  if (!message || message.role !== "user") return undefined;
  for (const part of message.parts ?? []) {
    if (part.kind === "question-answer") return part.questionMessageId;
  }
  if (
    message.replyToMessageId &&
    messageById
      .get(message.replyToMessageId)
      ?.parts?.some((part) => part.kind === "question")
  ) {
    return message.replyToMessageId;
  }
  return undefined;
}

export function useThreadRelationships({
  assistantDraft,
  canonicalLayout,
  conversationId,
  draftTimestamped,
  conversationKind,
  defaultAssistantActorRole,
  follow,
  history,
  live,
  replyChain,
  revealTurn,
  turnWindow: { visibleCanonicalTurns },
}: {
  assistantDraft: ChatAssistantDraft | undefined;
  canonicalLayout: ConversationLayout;
  conversationId: string | undefined;
  conversationKind: CommaConversationKind;
  /** The streaming draft opens a timestamp, so it starts its own group. */
  draftTimestamped: boolean;
  defaultAssistantActorRole: ChatMessage["actorRole"];
  follow: Pick<ReturnType<typeof useStickToBottom>, "stopFollowing">;
  history: Pick<
    ReturnType<typeof useReplyHistory>,
    "historyBoundaryMessageId" | "loadReplyTarget" | "messages"
  >;
  live: boolean;
  replyChain: ReturnType<typeof useReplyChainHighlight>;
  revealTurn: RevealTurn;
  turnWindow: Pick<ThreadTurnWindow, "visibleCanonicalTurns">;
}) {
  const { historyBoundaryMessageId, messages } = history;
  const collaborative = Boolean(useContext(ThreadWorkerNameContext));
  const routerThreadsEnabled = useRouterThreadsEnabled();
  const highlightedMessageId = replyChain.messageId;
  const replyChains = useMemo(
    () =>
      messageThreadRoots(messages, { alwaysPreviewAssistantReplies: collaborative }),
    [collaborative, messages]
  );
  const highlightedChain = highlightedMessageId
    ? replyChains.get(highlightedMessageId)
    : undefined;
  const replyChainState = useCallback(
    (messageId?: string): ReplyChainState =>
      highlightedChain === undefined
        ? undefined
        : messageId && replyChains.get(messageId) === highlightedChain
          ? ("active" as const)
          : ("muted" as const),
    [highlightedChain, replyChains]
  );
  // Reply geometry depends on the draft's presence and parent, not its growing
  // body. Keep that projection stable while text arrives so completed rows and
  // their geometry observers do not restart for every chunk.
  const draftId = assistantDraft?.draftId;
  const draftParentId = assistantDraft?.sourceMessageIds.at(-1);
  const draftThreadRootId = assistantDraft?.threadRootMessageId;
  const draftHasText = Boolean(assistantDraft?.text);
  const draftBindingKey = assistantDraft
    ? visibleReplyIdentityKey(
        assistantDraft.responseKey,
        assistantDraft.sourceMessageIds
      )
    : undefined;
  const draftRelationship = useMemo<ChatMessage | undefined>(() => {
    if (!draftId || !draftHasText || !draftBindingKey) return undefined;
    const parent = draftParentId
      ? messages.find((item) => item.messageId === draftParentId)
      : undefined;
    let lastMatchingAssistant: ChatMessage | undefined;
    for (let index = messages.length - 1; index >= 0; index -= 1) {
      const candidate = messages[index]!;
      if (candidate.role !== "assistant" || candidate.memberChange) continue;
      if (
        defaultAssistantActorRole === undefined ||
        candidate.actorRole === undefined ||
        candidate.actorRole === defaultAssistantActorRole
      ) {
        lastMatchingAssistant = candidate;
        break;
      }
    }
    let lastVisibleMessage: ChatMessage | undefined;
    for (let index = messages.length - 1; index >= 0; index -= 1) {
      const candidate = messages[index]!;
      if (candidate.memberChange) continue;
      lastVisibleMessage = candidate;
      break;
    }
    const hasExplicitThread =
      draftThreadRootId !== undefined ||
      (parent?.threadRootMessageId !== undefined &&
        parent.threadRootMessageId !== parent.messageId) ||
      collaborative;
    const continuesUnthreadedAssistantRun =
      !hasExplicitThread &&
      lastVisibleMessage !== undefined &&
      lastVisibleMessage.role === "assistant" &&
      !lastVisibleMessage.replyToMessageId &&
      !lastVisibleMessage.threadRootMessageId &&
      !lastVisibleMessage.proactiveReceiptEligible &&
      !lastVisibleMessage.parts?.some((part) => part.kind === "verification-code") &&
      (defaultAssistantActorRole === undefined ||
        lastVisibleMessage.actorRole === undefined ||
        lastVisibleMessage.actorRole === defaultAssistantActorRole);
    const shouldLinkReply = Boolean(draftParentId) && !continuesUnthreadedAssistantRun;
    const resolvedThreadRootId = shouldLinkReply
      ? (draftThreadRootId ?? parent?.threadRootMessageId ?? draftParentId)
      : draftThreadRootId;
    return {
      messageId: draftId,
      role: "assistant",
      actorRole: defaultAssistantActorRole ?? lastMatchingAssistant?.actorRole,
      actorId: lastMatchingAssistant?.actorId,
      participantId: lastMatchingAssistant?.participantId,
      text: "",
      parts: [],
      attachments: [],
      refs: [],
      createdAt: 0,
      delivery: "sent",
      source: "server",
      status: "streaming",
      ...(shouldLinkReply && draftParentId ? { replyToMessageId: draftParentId } : {}),
      ...(resolvedThreadRootId ? { threadRootMessageId: resolvedThreadRootId } : {}),
    };
  }, [
    collaborative,
    defaultAssistantActorRole,
    draftBindingKey,
    draftHasText,
    draftId,
    draftParentId,
    draftThreadRootId,
    messages,
  ]);
  const relationships = useMemo(() => {
    const visibleMessages = visibleCanonicalTurns.flatMap((turn) =>
      turn.entries.flatMap((entry) => (entry.message ? [entry.message] : []))
    );
    if (draftRelationship) visibleMessages.push(draftRelationship);
    const timestamped = [
      ...visibleCanonicalTurns.flatMap((turn) =>
        turn.entries.flatMap((entry) =>
          entry.timestamp && entry.message ? [entry.message.messageId] : []
        )
      ),
      ...(draftRelationship && draftTimestamped ? [draftRelationship.messageId] : []),
    ];
    const questionAnswerBreaks = visibleMessages
      .filter(
        (message) =>
          message.role === "user" &&
          Boolean(message.parts?.some((part) => part.kind === "question-answer"))
      )
      .map((message) => message.messageId);
    const groupBreaks = new Set([
      ...timestamped,
      ...questionAnswerBreaks,
      ...(historyBoundaryMessageId ? [historyBoundaryMessageId] : []),
    ]);
    const layout = messageRelationships(
      visibleMessages,
      groupBreaks,
      defaultAssistantActorRole,
      {
        alwaysPreviewAssistantReplies: collaborative,
        quoteBlockedMemberReplies: routerThreadsEnabled,
      }
    );
    const tailMessageIds = new Set(
      visibleMessages
        .filter((message, index) => {
          const next = visibleMessages[index + 1];
          return (
            !next ||
            groupBreaks.has(next.messageId) ||
            message.role !== next.role ||
            message.platformSource !== next.platformSource ||
            (message.role === "user" && message.createdBy !== next.createdBy)
          );
        })
        .map((message) => message.messageId)
    );
    // In a Task together, a person's run of messages, which share one name and one face. Committed messages each
    // root their own thread, so the sender groups above never join them.
    const writerRunStarts = new Set(
      visibleMessages
        .filter((message, index) => {
          if (message.role !== "user" || !message.createdBy) return false;
          const previous = visibleMessages[index - 1];
          return (
            !previous ||
            groupBreaks.has(message.messageId) ||
            previous.role !== "user" ||
            previous.platformSource !== message.platformSource ||
            previous.createdBy !== message.createdBy
          );
        })
        .map((message) => message.messageId)
    );
    return { ...layout, tailMessageIds, writerRunStarts };
  }, [
    collaborative,
    defaultAssistantActorRole,
    draftRelationship,
    draftTimestamped,
    historyBoundaryMessageId,
    routerThreadsEnabled,
    visibleCanonicalTurns,
  ]);
  // Stays the same object while only the draft changes.
  const messageById = useMemo(
    () => new Map(messages.map((message) => [message.messageId, message])),
    [messages]
  );
  const rowRelationshipProps = useCallback(
    (relationshipId: string | undefined): RowRelationshipProps => {
      if (!relationshipId) return { bubbleTail: false };
      const position = relationships.positions.get(relationshipId);
      const writer = messageById.get(relationshipId);
      const reply = relationships.replies.get(relationshipId);
      const questionTargetId = questionAnswerTargetId(writer, messageById);
      const replyPreviewTargetId =
        questionTargetId ??
        (reply?.presentation === "preview" ? reply.targetId : undefined);
      const replyPreviewTarget = replyPreviewTargetId
        ? messageById.get(replyPreviewTargetId)
        : undefined;
      const replyPreview =
        replyPreviewTargetId &&
        !replyPreviewTarget &&
        writer?.replyPreview?.messageId === replyPreviewTargetId
          ? writer.replyPreview
          : undefined;
      return {
        bubbleTail: relationships.tailMessageIds.has(relationshipId),
        ...(writer?.role === "user" && writer.createdBy
          ? {
              groupFirst: relationships.writerRunStarts.has(relationshipId),
              groupLast: relationships.tailMessageIds.has(relationshipId),
            }
          : { groupFirst: position?.first, groupLast: position?.last }),
        messageGap: relationships.gaps.get(relationshipId),
        replyPreview,
        replyPreviewTarget,
        replyPreviewTargetId,
      };
    },
    [messageById, relationships]
  );
  const replyActions = useReplyActions({
    canonicalLayout,
    conversationId,
    follow,
    history,
    live,
    replyChain,
    revealTurn,
  });
  const userAvatar = useReplyPreviewAvatar({
    conversationKind,
    defaultAssistantActorRole,
    messageById,
    replies: relationships.replies,
  });
  return {
    highlightedChain,
    relationships,
    replyActions,
    replyChainState,
    rowRelationshipProps,
    userAvatar,
  };
}
