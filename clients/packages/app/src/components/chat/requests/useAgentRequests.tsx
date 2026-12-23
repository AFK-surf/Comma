import type { AgentRequest } from "@comma/core-client";
import { useTopic } from "@comma/core-client";
import { createContext, memo, useContext, useMemo } from "react";
import type { AnchoredTail } from "../thread/turns/useAnchoredTails";
import { AgentRequestCard } from "./AgentRequestCard";
import { groupAgentRequestsByAnchor } from "./agentRequestAnchor";

/** The conversation's request cards by the reply that owns them, for that reply's row. */
type AgentRequestCards = {
  groupId: string;
  conversationId: string;
  workspaceId?: string | undefined;
  byReply: ReadonlyMap<string, readonly AgentRequest[]>;
};

export const AgentRequestCardsContext = createContext<AgentRequestCards | undefined>(
  undefined
);

const NO_REQUESTS: readonly AgentRequest[] = [];

/**
 * The conversation's request cards. A card whose reply has come sits in that reply's row, after its text
 * (`AgentRequestCardsContext`), so the Agent's later messages in the same turn do not move it; one whose reply has not
 * come (the Agent waits on the request) is the newest turn's (`tails`). Read only while the conversation is live: a
 * preview or a share shows no requests.
 */
export function useAgentRequests({
  live,
  groupId,
  conversationId,
  workspaceId,
  messages,
  ownTurnsOnly = false,
  threadsFolded = false,
}: {
  live: boolean;
  groupId: string;
  conversationId: string | undefined;
  workspaceId?: string | undefined;
  messages: readonly {
    messageId: string;
    role: string;
    threadSummary?: { replyCount: number } | undefined;
  }[];
  /**
   * Only the requests of turns among `messages` (a Router thread's): a pending one of another turn is the chat's
   * newest turn's, not this view's.
   */
  ownTurnsOnly?: boolean;
  /**
   * The Router chat folds thread replies behind their roots: a request raised in a thread (by its root or one of its
   * replies, which the chat does not hold) is the thread's, shown there, not under a later reply of the chat's.
   */
  threadsFolded?: boolean;
}): {
  /** Unfiltered conversation requests (including folded threads), for the bottom attention dock. */
  allRequests: readonly AgentRequest[];
  cards: AgentRequestCards | undefined;
  requests: readonly AgentRequest[];
  tails: AnchoredTail[];
} {
  // A live stream of the server's: let go as soon as no view shows the conversation, so none is kept open for one the
  // window left (or for another account's conversation once the account changes).
  const { value } = useTopic(
    live && groupId && conversationId
      ? { topic: "agentRequests", group: groupId, conversation: conversationId }
      : null,
    { lingerMs: 0 }
  );
  const rawRequests = value?.requests;
  return useMemo(() => {
    const allRequests =
      conversationId && rawRequests?.length ? rawRequests : NO_REQUESTS;
    let requests = rawRequests;
    if (ownTurnsOnly && requests?.length) {
      const own = new Set(messages.map((message) => message.messageId));
      requests = requests.filter(
        (request) =>
          request.sourceMessageId !== null && own.has(request.sourceMessageId)
      );
    } else if (threadsFolded && requests?.length) {
      const shown = new Map(messages.map((message) => [message.messageId, message]));
      requests = requests.filter((request) => {
        if (request.sourceMessageId === null) return true;
        const source = shown.get(request.sourceMessageId);
        return source !== undefined && !((source.threadSummary?.replyCount ?? 0) > 0);
      });
    }
    if (!requests?.length || !conversationId)
      return { allRequests, cards: undefined, requests: NO_REQUESTS, tails: [] };
    const byReply = new Map<string, readonly AgentRequest[]>();
    const tails: AnchoredTail[] = [];
    for (const group of groupAgentRequestsByAnchor(requests, messages)) {
      if (group.messageId !== undefined) {
        byReply.set(group.messageId, group.requests);
        // Keep a turn hosting a live pending inline browser mounted while the
        // reader scrolls upward in a long conversation so the stream never drops.
        if (
          group.requests.some(
            (req) => req.type === "browser_control" && req.status === "pending"
          )
        ) {
          tails.push({
            awaitsDecision: true,
            key: `request:hold:${group.messageId}`,
            messageId: group.messageId,
            node: null,
          });
        }
        continue;
      }
      const hasPendingBrowser = group.requests.some(
        (req) => req.type === "browser_control" && req.status === "pending"
      );
      tails.push({
        ...(hasPendingBrowser ? { awaitsDecision: true } : {}),
        key: "request:tail",
        messageId: undefined,
        node: (
          <AgentRequestList
            conversationId={conversationId}
            groupId={groupId}
            requests={group.requests}
            workspaceId={workspaceId}
          />
        ),
      });
    }
    return {
      allRequests,
      cards: {
        groupId,
        conversationId,
        workspaceId,
        byReply,
      },
      requests,
      tails,
    };
  }, [
    rawRequests,
    messages,
    conversationId,
    groupId,
    ownTurnsOnly,
    threadsFolded,
    workspaceId,
  ]);
}

/** The request cards a reply owns, after its text. */
export const MessageAgentRequestCards = memo(function MessageAgentRequestCards({
  messageId,
}: {
  messageId: string | undefined;
}) {
  const cards = useContext(AgentRequestCardsContext);
  const requests = messageId === undefined ? undefined : cards?.byReply.get(messageId);
  if (!cards || !requests) return null;
  return (
    <AgentRequestList
      conversationId={cards.conversationId}
      groupId={cards.groupId}
      requests={requests}
      workspaceId={cards.workspaceId}
    />
  );
});

function AgentRequestList({
  requests,
  groupId,
  conversationId,
  workspaceId,
}: {
  requests: readonly AgentRequest[];
  groupId: string;
  conversationId: string;
  workspaceId?: string | undefined;
}) {
  return (
    <>
      {requests.map((request) => (
        <AgentRequestCard
          conversationId={conversationId}
          groupId={groupId}
          key={request.id}
          request={request}
          workspaceId={workspaceId}
        />
      ))}
    </>
  );
}
