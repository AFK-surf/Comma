/**
 * Pure helpers for:
 * 1. Resolving which Task owns an AI-generated image/video message in Router Chat (Home).
 * 2. Extracting chronological Agent-generated media attachments from a Task's messages
 *    for Properties batch-apply to Whiteboard.
 */

import type { ChatAttachment, ChatMessage } from "@comma/core/chat";

export interface RouterMediaTargetTask {
  conversationId: string;
  groupId?: string | undefined;
  title?: string | undefined;
}

function lastTaskDeclaredInMessage(
  message: ChatMessage | undefined
): RouterMediaTargetTask | undefined {
  if (!message) return undefined;
  let last: RouterMediaTargetTask | undefined;

  if (Array.isArray(message.refs)) {
    for (const ref of message.refs) {
      if (ref.kind === "agent_task" && ref.conversationId) {
        last = {
          conversationId: ref.conversationId,
          ...(ref.groupId ? { groupId: ref.groupId } : {}),
          ...(ref.title ? { title: ref.title } : {}),
        };
      }
    }
  }

  if (Array.isArray(message.parts)) {
    for (const part of message.parts) {
      if (
        part.kind === "inline-task" &&
        !part.task.unavailable &&
        part.task.conversationId
      ) {
        last = {
          conversationId: part.task.conversationId,
          ...(part.task.groupId ? { groupId: part.task.groupId } : {}),
          ...(part.task.title ? { title: part.task.title } : {}),
        };
      }
    }
  }

  return last;
}

/**
 * Deterministic 5-tier lookup for the Task that produced a Router Chat media
 * message. Never guesses an unrelated older Task across a user turn.
 *
 * Priority:
 * 1. Last valid `agent_task` ref or non-unavailable `inline-task` part on the message itself;
 * 2. Last valid Task declared on the message directly referenced by `replyToMessageId`;
 * 3. Last valid Task declared on an earlier assistant message sharing the same `replyToMessageId`;
 * 4. If `replyToMessageId` is absent, last valid Task in the contiguous preceding
 *    assistant-message run (stopping immediately at any `user` message);
 * 5. Otherwise `undefined`.
 */
export function resolveRouterMediaTargetTask(
  messages: readonly ChatMessage[],
  messageId: string
): RouterMediaTargetTask | undefined {
  const index = messages.findIndex((m) => m.messageId === messageId);
  if (index < 0) return undefined;
  const target = messages[index]!;

  // 1. Current message's own refs / parts.
  const own = lastTaskDeclaredInMessage(target);
  if (own) return own;

  const replyToId = target.replyToMessageId;
  if (replyToId) {
    // 2. Directly referenced reply target message.
    const replyTarget = messages.find((m) => m.messageId === replyToId);
    const fromReplyTarget = lastTaskDeclaredInMessage(replyTarget);
    if (fromReplyTarget) return fromReplyTarget;

    // 3. Earlier assistant messages sharing the same reply thread.
    for (let i = index - 1; i >= 0; i -= 1) {
      const candidate = messages[i]!;
      if (candidate.role !== "assistant") continue;
      if (candidate.replyToMessageId !== replyToId) continue;
      const fromSibling = lastTaskDeclaredInMessage(candidate);
      if (fromSibling) return fromSibling;
    }
    return undefined;
  }

  // 4. No replyToMessageId: walk backwards through contiguous assistant messages,
  // stopping immediately upon hitting any user message.
  for (let i = index - 1; i >= 0; i -= 1) {
    const candidate = messages[i]!;
    if (candidate.role === "user") break;
    if (candidate.role !== "assistant") continue;
    const fromPrev = lastTaskDeclaredInMessage(candidate);
    if (fromPrev) return fromPrev;
  }

  return undefined;
}

export interface TaskWhiteboardMediaItem {
  kind: "image" | "video";
  messageId: string;
  attachmentIndex: number;
  fileName: string;
  mimeType: string;
  size?: number | undefined;
  blobUuid?: string | null | undefined;
}

function classifyAttachmentMediaKind(
  attachment: ChatAttachment
): "image" | "video" | null {
  const mime = (attachment.mimeType ?? "").toLowerCase();
  if (attachment.blockType === "image" || mime.startsWith("image/")) {
    return "image";
  }
  if (mime.startsWith("video/")) {
    return "video";
  }
  const name = (attachment.fileName ?? attachment.title ?? "").toLowerCase();
  if (/\.(png|jpe?g|gif|webp|avif|bmp|tiff?|heic|heif)$/i.test(name)) {
    return "image";
  }
  if (/\.(mp4|webm|mov|m4v)$/i.test(name)) {
    return "video";
  }
  return null;
}

/**
 * Extracts all completed, downloadable Agent-generated image/video attachments
 * from `messages` in chronological order, deduplicated by `(messageId, attachmentIndex)`
 * and `blobRef?.uuid`.
 */
export function extractTaskWhiteboardMediaItems(
  messages: readonly ChatMessage[]
): TaskWhiteboardMediaItem[] {
  const result: TaskWhiteboardMediaItem[] = [];
  const seenKeys = new Set<string>();
  const seenBlobs = new Set<string>();

  for (const msg of messages) {
    if (msg.role !== "assistant") continue;
    if (!msg.messageId || msg.source === "pending") continue;
    const attachments = msg.attachments;
    if (!Array.isArray(attachments) || attachments.length === 0) continue;

    for (const attachment of attachments) {
      if (attachment.uploadingId) continue;
      if (attachment.attachmentIndex === undefined) continue;
      const kind = classifyAttachmentMediaKind(attachment);
      if (!kind) continue;

      const sourceKey = `${msg.messageId}:${attachment.attachmentIndex}`;
      if (seenKeys.has(sourceKey)) continue;

      const blobUuid = attachment.blobRef?.uuid ?? null;
      if (blobUuid && seenBlobs.has(blobUuid)) continue;

      seenKeys.add(sourceKey);
      if (blobUuid) seenBlobs.add(blobUuid);

      const defaultName = kind === "video" ? "video.mp4" : "image.png";
      const fileName = attachment.fileName || attachment.title || defaultName;
      const mimeType =
        attachment.mimeType || (kind === "video" ? "video/mp4" : "image/png");

      result.push({
        kind,
        messageId: msg.messageId,
        attachmentIndex: attachment.attachmentIndex,
        fileName,
        mimeType,
        ...(attachment.size !== undefined ? { size: attachment.size } : {}),
        blobUuid,
      });
    }
  }

  return result;
}
