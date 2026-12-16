import { useMemo } from "react";
import type { ChatAttachment, ChatImagePreviewRef } from "@comma/core/chat";
import { draftUploadPreviewRef } from "@comma/core/chat";
import {
  isLocalFilePreviewRef,
  type LocalFilePreviewLoader,
} from "../useLocalFilePreviews";
import { imagePreviewRefKey, resolveRemoteImagePreviewRef } from "./imagePreviewRefs";

export type ImagePreviewTargets = ReturnType<typeof useImagePreviewTargets>;

export function useImagePreviewTargets({
  attachments,
  inlineMediaSection,
  messageId,
  onPreviewLocalFile,
  showImages,
}: {
  attachments: ChatAttachment[];
  inlineMediaSection: boolean;
  messageId: string;
  onPreviewLocalFile: LocalFilePreviewLoader | undefined;
  showImages: boolean;
}) {
  // Resolve every eligible image once so `imagePositions` and `previewImages`
  // can never disagree (a position in the group with no previewRef would hold
  // the group placeholder open forever).
  const resolved = useMemo(
    () =>
      attachments.flatMap((attachment, position) => {
        const previewRef = resolveImagePreviewRef(
          attachment,
          messageId,
          inlineMediaSection,
          onPreviewLocalFile !== undefined
        );
        return previewRef ? [{ attachment, position, previewRef }] : [];
      }),
    [attachments, inlineMediaSection, messageId, onPreviewLocalFile]
  );

  const imagePositions = useMemo(
    () => new Set(resolved.map(({ position }) => position)),
    [resolved]
  );

  const previewImages = useMemo(
    () =>
      showImages && onPreviewLocalFile
        ? resolved.map(({ attachment, position, previewRef }) => ({
            attachment,
            key: `${messageId}:${position}:${imagePreviewRefKey(previewRef)}`,
            previewRef,
            position,
          }))
        : [],
    [messageId, onPreviewLocalFile, resolved, showImages]
  );

  return { imagePositions, previewImages };
}

/**
 * Where an attachment's inline image bytes can be read from, if anywhere:
 * - An image block reads from its in-flight upload, its message attachment
 *   slot (authorized for every reader of the conversation), an agent blob, or
 *   a local/group file path.
 * - In an undivided agent section with a preview loader, a file block admitted
 *   by the inline-media allowlist reads from its message attachment slot first,
 *   else its agent blob.
 */
function resolveImagePreviewRef(
  attachment: ChatAttachment,
  messageId: string,
  inlineMediaSection: boolean,
  hasLoader: boolean
): ChatImagePreviewRef | undefined {
  if (attachment.blockType !== "image") {
    if (!inlineMediaSection || !hasLoader) return undefined;
    return resolveRemoteImagePreviewRef(attachment, messageId, true);
  }
  if (attachment.uploadingId) return draftUploadPreviewRef(attachment.uploadingId);
  const remoteRef = resolveRemoteImagePreviewRef(attachment, messageId);
  if (remoteRef) return remoteRef;
  if (attachment.localFileRef && isLocalFilePreviewRef(attachment.localFileRef)) {
    return attachment.localFileRef;
  }
  return undefined;
}
