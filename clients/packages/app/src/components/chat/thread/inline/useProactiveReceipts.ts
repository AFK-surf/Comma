import { useCall } from "@comma/core-client";
import type { ChatMessage } from "@comma/core/chat";
import { useCallback, useEffect, useRef, type MouseEvent } from "react";
import { resolveChatMessageArticleFromEventTarget } from "../../conversation/chatMessageContextMenu";
import { isExternalUrl, resolveHttpLinkFromEventTarget } from "./linkActions";
import type { ProactiveInteraction } from "./proactiveReceipts";

/**
 * The receipts that the person used one of `messages`, a proactive message of the live Home conversation. Nothing waits
 * for one, and it says neither the code nor the link.
 */
export function useProactiveReceipts({
  conversationId,
  groupId,
  live,
  messages,
}: {
  conversationId: string | null | undefined;
  groupId: string | null | undefined;
  live: boolean;
  messages: readonly ChatMessage[];
}) {
  const call = useCall();
  const messagesRef = useRef(messages);
  useEffect(() => {
    messagesRef.current = messages;
  }, [messages]);
  const record = useCallback(
    (messageId: string, action: ProactiveInteraction) => {
      if (!live || !groupId || !conversationId) return;
      const eligible = messagesRef.current.find(
        (message) => message.messageId === messageId
      )?.proactiveReceiptEligible;
      if (!eligible || (action === "copied" && eligible !== "code")) return;
      void call("chat.recordProactiveInteraction", {
        groupId,
        conversationId,
        messageId,
        action,
      }).catch(() => undefined);
    },
    [call, conversationId, groupId, live]
  );
  /** For the click capture of the element that holds the messages: a link out of the app was opened. */
  const recordLinkClick = useCallback(
    (event: MouseEvent<HTMLElement>) => {
      const messageId = resolveChatMessageArticleFromEventTarget(
        event.target,
        event.currentTarget
      )?.dataset.messageId;
      if (
        messageId &&
        isExternalUrl(resolveHttpLinkFromEventTarget(event.target, event.currentTarget))
      )
        record(messageId, "link_opened");
    },
    [record]
  );
  return { record, recordLinkClick };
}
