import {
  inlineImageMediaTypeOf,
  inlineMediaKindOf,
  isGroupImagePreviewPath,
  MAX_ATTACHMENT_BYTES,
  type ChatAttachment,
  type ChatImagePreviewRef,
  type InlineImageMediaType,
} from "@comma/core/chat";

function previewSizeAllowed(attachment: ChatAttachment): boolean {
  const size = attachment.size ?? attachment.blobRef?.size;
  return size === undefined || (size > 0 && size <= MAX_ATTACHMENT_BYTES);
}

/**
 * Single eligibility gate for remote inline image previews: allowlisted image
 * type, extension/MIME agreement, and size within `MAX_ATTACHMENT_BYTES`.
 */
function eligibleRemoteImage(
  attachment: ChatAttachment,
  allowInlineFile: boolean,
  fallbackFileName?: string
): { fileName: string; mediaType: InlineImageMediaType } | undefined {
  if (
    (attachment.blockType !== "image" &&
      !(allowInlineFile && inlineMediaKindOf(attachment) === "image")) ||
    !previewSizeAllowed(attachment)
  ) {
    return undefined;
  }
  const fileName =
    attachment.fileName ??
    attachment.title ??
    attachment.workspacePath?.split("/").at(-1) ??
    fallbackFileName;
  if (!fileName) return undefined;
  const mediaType = inlineImageMediaTypeOf({
    fileName,
    mimeType: attachment.mimeType,
  });
  return mediaType ? { fileName, mediaType } : undefined;
}

export function agentBlobImagePreviewRef(
  attachment: ChatAttachment
): ChatImagePreviewRef | undefined {
  if (
    !attachment.agentId ||
    !attachment.blobRef ||
    attachment.blobRef.size <= 0 ||
    attachment.blobRef.size > MAX_ATTACHMENT_BYTES
  ) {
    return undefined;
  }
  const eligible = eligibleRemoteImage(attachment, true, "attachment");
  if (!eligible) return undefined;
  return {
    agentId: attachment.agentId,
    blobRef: attachment.blobRef,
    fileName: eligible.fileName,
    kind: "agent-blob",
    mediaType: eligible.mediaType,
  };
}

/**
 * Resolves a remote inline-image preview target after one canonical eligibility
 * check. An ineligible attachment returns `undefined` (staying a file card)
 * rather than falling through to another remote source such as `workspacePath`.
 */
export function resolveRemoteImagePreviewRef(
  attachment: ChatAttachment,
  messageId: string,
  allowInlineFile = false
): ChatImagePreviewRef | undefined {
  const eligible = eligibleRemoteImage(
    attachment,
    allowInlineFile,
    attachment.agentId && attachment.blobRef ? "attachment" : undefined
  );
  if (!eligible) return undefined;

  if (attachment.attachmentIndex !== undefined) {
    return {
      fileName: eligible.fileName,
      index: attachment.attachmentIndex,
      kind: "attachment",
      messageId,
    };
  }
  if (
    attachment.agentId &&
    attachment.blobRef &&
    attachment.blobRef.size > 0 &&
    attachment.blobRef.size <= MAX_ATTACHMENT_BYTES
  ) {
    return {
      agentId: attachment.agentId,
      blobRef: attachment.blobRef,
      fileName: eligible.fileName,
      kind: "agent-blob",
      mediaType: eligible.mediaType,
    };
  }
  if (
    attachment.blockType === "image" &&
    attachment.workspacePath &&
    isGroupImagePreviewPath(attachment.workspacePath)
  ) {
    return attachment.workspacePath;
  }
  return undefined;
}

export function imagePreviewRefKey(ref: ChatImagePreviewRef) {
  if (typeof ref === "string") return ref;
  if (ref.kind === "attachment") return `${ref.messageId}#${ref.index}`;
  return `${ref.agentId}:${ref.blobRef.uuid}:${ref.blobRef.hash}:${ref.blobRef.size}`;
}
