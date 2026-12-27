import {
  announcesTasks,
  type ResolvedConversationRef,
  type ChatImagePreviewRef,
  type ChatMessage,
  type LocalFilePreview,
} from "@comma/core/chat";
import type { MarkdownTree } from "@comma/core/markdown";
import { useContext, useMemo } from "react";
import { ChatTaskCardsContext } from "../../tasks/chatTaskCards";
import { MessageAttachments } from "../attachments/MessageAttachments";
import { beforeAfterImagePairs } from "./assistant/messageMarkdownImages";
import { ConversationRefCard } from "./ConversationRefCard";

export function MessageBlockExtras({
  compactQuote,
  groupId,
  message,
  onOpenConversationRef,
  onPreviewLocalFile,
  placement = "trailing",
  referenceMode,
  section = "all",
  workspaceId,
}: {
  compactQuote?: boolean | undefined;
  groupId: string;
  message: ChatMessage;
  onOpenConversationRef?:
    | ((conversationRef: ResolvedConversationRef) => void)
    | undefined;
  onPreviewLocalFile?:
    | ((previewRef: ChatImagePreviewRef) => Promise<LocalFilePreview | undefined>)
    | undefined;
  /** Leading extras precede the bubble and carry their gap below instead of above. */
  placement?: "leading" | "trailing" | undefined;
  referenceMode: "link" | "static";
  /**
   * User turns split the extras around the quote blocks: the image group
   * leads the turn while file pills and conversation refs sit just above
   * the bubble. Attachments keep their wire positions in both sections.
   */
  section?: "all" | "files" | "images" | undefined;
  workspaceId: string;
}) {
  const hasTaskCards = Boolean(useContext(ChatTaskCardsContext));
  // When MessageTaskCards owns this surface, block-level `agent_task` refs on
  // announcing messages render as Task cards (1–2) or a Task list view (3+).
  const visibleRefs =
    hasTaskCards && announcesTasks(message)
      ? message.refs.filter((ref) => ref.kind !== "agent_task")
      : message.refs;
  const showRefs = section !== "images" && visibleRefs.length > 0;
  // An agent's reply names the two pictures of a change in its text.
  const imagePairs = useMemo(
    () =>
      section === "all"
        ? beforeAfterImagePairs(
            message.markdown as MarkdownTree | undefined,
            message.attachments
          )
        : [],
    [message.attachments, message.markdown, section]
  );
  const showAttachments =
    section === "images"
      ? message.attachments.some((attachment) => attachment.blockType === "image")
      : section === "files"
        ? message.attachments.some((attachment) => attachment.blockType !== "image")
        : message.attachments.length > 0;
  if (!showRefs && !showAttachments) {
    return null;
  }

  return (
    <div
      className="comma-chat-block-extras"
      data-placement={placement === "leading" ? "leading" : undefined}
    >
      {showRefs
        ? visibleRefs.map((conversationRef, index) => (
            <ConversationRefCard
              conversationRef={conversationRef}
              groupId={groupId}
              key={`${message.messageId}:ref:${conversationRef.conversationId}:${index}`}
              mode={referenceMode}
              onOpen={onOpenConversationRef}
              workspaceId={workspaceId}
            />
          ))
        : null}
      {showAttachments ? (
        <MessageAttachments
          attachments={message.attachments}
          compactQuote={compactQuote}
          fromAgent={message.role === "assistant"}
          imagePairs={imagePairs}
          messageId={message.messageId}
          onPreviewLocalFile={onPreviewLocalFile}
          section={section}
        />
      ) : null}
    </div>
  );
}
