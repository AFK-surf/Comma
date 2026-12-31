import { useCall } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import type { ChatPanelImageGroupImage } from "@comma/ui/components/chat-panel";
import {
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type SyntheticEvent,
} from "react";
import { MediaMenuContext } from "../../../../file-preview/useMediaContextMenu";
import { WHITEBOARD_MEDIA_DRAG_MIME } from "../../../../whiteboard/mediaDrop";
import { copyImageBlob } from "../../../../../runtime-files/imageClipboard";
import {
  isGroupImagePreviewPath,
  type ChatAttachment,
  type ChatImagePreviewRef,
} from "@comma/core/chat";
import {
  useLocalFilePreviews,
  type LocalFilePreviewLoader,
} from "../useLocalFilePreviews";
import {
  ThreadWhiteboardOpenContext,
  type ThreadFileSource,
} from "../../threadContexts";
import { attachmentLabel } from "../attachmentLabels";
import { schedulePreviewSettleDeadline } from "./previewSettleDeadline";
import { readAttachmentImage } from "./readAttachmentImage";
import type { ImagePreviewTargets } from "./useImagePreviewTargets";

export type ImagePreviews = ReturnType<typeof useImagePreviews>;

type PreviewRequest = { key: string; previewRef: ChatImagePreviewRef };

export function useImagePreviews({
  attachments,
  fromAgent = false,
  messageId,
  nearViewport,
  onPreviewLocalFile,
  showImages,
  sourceContext,
  targets: { imagePositions, previewImages },
}: {
  attachments: ChatAttachment[];
  /** The message is an agent's. */
  fromAgent?: boolean | undefined;
  messageId: string;
  nearViewport: boolean;
  onPreviewLocalFile: LocalFilePreviewLoader | undefined;
  showImages: boolean;
  sourceContext: ThreadFileSource | undefined;
  targets: ImagePreviewTargets;
}) {
  const messagesApi = useCommaMessages();
  const call = useCall();
  // Previews that settled without an image for the life of this message:
  // decode errors and loaders that answered "unavailable". They are never
  // requested again, so the fallback card and the reserved geometry stay put
  // across every re-entry.
  const [failedPreviewKeys, setFailedPreviewKeys] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  // Previews that outlived the settle deadline: the group reveals without
  // them and each shows as its file card meanwhile, but their loads go on and
  // an image that arrives takes its card's place in the group.
  const [latePreviewKeys, setLatePreviewKeys] = useState<ReadonlySet<string>>(
    () => new Set()
  );
  const pendingPreviewSinceRef = useRef(new Map<string, number>());
  // The last image each position showed. When its source changes (an image
  // that finished uploading is read from the server from then on), the image
  // stays until the new source is ready, instead of going back to loading.
  const [held, setHeld] = useState<ReadonlyMap<number, PreviewRequest>>(
    () => new Map()
  );
  const previewRequests = useMemo(() => {
    const current = previewImages.flatMap(({ key, previewRef }) =>
      failedPreviewKeys.has(key) ? [] : [{ key, previewRef }]
    );
    const keys = new Set(current.map(({ key }) => key));
    const heldOver = previewImages.flatMap(({ key, position }) => {
      const request = held.get(position);
      return request &&
        request.key !== key &&
        !keys.has(request.key) &&
        !failedPreviewKeys.has(request.key)
        ? [request]
        : [];
    });
    return [...current, ...heldOver];
  }, [failedPreviewKeys, held, previewImages]);
  const previews = useLocalFilePreviews(
    previewRequests,
    onPreviewLocalFile,
    nearViewport
  );

  useEffect(() => {
    let next: Map<number, PreviewRequest> | undefined;
    for (const { key, position, previewRef } of previewImages) {
      if (previews.get(key)?.status !== "ready" || held.get(position)?.key === key)
        continue;
      next ??= new Map(held);
      next.set(position, { key, previewRef });
    }
    if (next) setHeld(next);
  }, [held, previewImages, previews]);
  /** The preview a position shows: its own once ready, else the one it showed before. */
  const shownPreview = useCallback(
    (key: string, position: number) => {
      const own = failedPreviewKeys.has(key) ? undefined : previews.get(key);
      if (own?.status === "ready") return own;
      const before = held.get(position);
      return before && !failedPreviewKeys.has(before.key)
        ? previews.get(before.key)
        : undefined;
    },
    [failedPreviewKeys, held, previews]
  );

  const openImageMenu = useContext(MediaMenuContext);
  const openInWhiteboard = useContext(ThreadWhiteboardOpenContext);
  const groupedPreviews = useMemo(
    () =>
      attachments.flatMap((attachment, position) => {
        if (!showImages || !imagePositions.has(position)) return [];
        const previewImage = previewImages.find((item) => item.position === position);
        if (!previewImage) return [];
        const preview = shownPreview(previewImage.key, position);
        if (preview?.status !== "ready") return [];
        const key = previewImage?.key ?? `${messageId}:${position}`;
        // The whole image, not its preview: what copying, the menu, and the full-screen viewer hand over.
        const read = (signal?: AbortSignal) =>
          readAttachmentImage(
            { attachment, call, messageId, previewUrl: preview.url, sourceContext },
            signal
          );
        const originalFileName = attachment.fileName || attachment.title || "";
        const hasRemoteSource = Boolean(
          sourceContext &&
          (attachment.attachmentIndex !== undefined ||
            (attachment.agentId && attachment.blobRef) ||
            (attachment.workspacePath &&
              isGroupImagePreviewPath(attachment.workspacePath)))
        );
        return [
          {
            image: {
              alt: attachmentLabel(attachment, messagesApi),
              id: `${messageId}:${position}`,
              ...(hasRemoteSource && preview.isThumbnail
                ? { loadFullImage: read }
                : {}),
              // The desktop renderer may not write the clipboard itself.
              onCopy: async () => copyImageBlob(await read()),
              src: preview.url,
              ...(attachment.uploadingId ? { uploading: true } : {}),
              ...(fromAgent &&
              !attachment.uploadingId &&
              openInWhiteboard &&
              sourceContext &&
              attachment.attachmentIndex !== undefined &&
              (!openInWhiteboard.canOpenMedia ||
                openInWhiteboard.canOpenMedia({
                  kind: "image",
                  groupId: sourceContext.groupId,
                  conversationId: sourceContext.conversationId,
                  messageId,
                  attachmentIndex: attachment.attachmentIndex,
                  fileName: originalFileName,
                  ...(attachment.mimeType ? { mimeType: attachment.mimeType } : {}),
                  ...(attachment.blobRef?.uuid
                    ? { blobUuid: attachment.blobRef.uuid }
                    : {}),
                }))
                ? {
                    onOpenWhiteboard: () =>
                      openInWhiteboard({
                        kind: "image",
                        groupId: sourceContext.groupId,
                        conversationId: sourceContext.conversationId,
                        messageId,
                        attachmentIndex: attachment.attachmentIndex!,
                        fileName: originalFileName,
                        ...(attachment.mimeType
                          ? { mimeType: attachment.mimeType }
                          : {}),
                        ...(attachment.size !== undefined
                          ? { size: attachment.size }
                          : {}),
                        ...(attachment.blobRef?.uuid
                          ? { blobUuid: attachment.blobRef.uuid }
                          : {}),
                        resolve: read,
                      }),
                  }
                : {}),
              ...(sourceContext && attachment.attachmentIndex !== undefined
                ? {
                    onDragStart: (event) => {
                      event.dataTransfer?.setData(
                        WHITEBOARD_MEDIA_DRAG_MIME,
                        JSON.stringify({
                          kind: "image",
                          groupId: sourceContext.groupId,
                          conversationId: sourceContext.conversationId,
                          messageId,
                          attachmentIndex: attachment.attachmentIndex,
                          fileName: originalFileName,
                        })
                      );
                    },
                  }
                : {}),
              ...(openImageMenu
                ? {
                    onContextMenu: (event) =>
                      openImageMenu(event, {
                        originalFileName,
                        fileName: attachmentLabel(attachment, messagesApi),
                        kind: "image",
                        ...(attachment.blobRef?.uuid
                          ? { blobUuid: attachment.blobRef.uuid }
                          : {}),
                        // An agent's attachment is added to context by reference to its message.
                        ...(sourceContext && attachment.attachmentIndex !== undefined
                          ? {
                              attachment: {
                                groupId: sourceContext.groupId,
                                conversationId: sourceContext.conversationId,
                                messageId,
                                attachmentIndex: attachment.attachmentIndex,
                                fileName: attachmentLabel(attachment, messagesApi),
                                ...(attachment.size !== undefined
                                  ? { size: attachment.size }
                                  : {}),
                                ...(attachment.blobRef?.uuid
                                  ? { blobUuid: attachment.blobRef.uuid }
                                  : {}),
                              },
                              ...(fromAgent ? { fromAgent: true } : {}),
                            }
                          : {}),
                        resolve: read,
                      }),
                  }
                : {}),
            } satisfies ChatPanelImageGroupImage,
            key,
            position,
            read,
          },
        ];
      }),
    [
      attachments,
      call,
      fromAgent,
      openImageMenu,
      openInWhiteboard,
      sourceContext,
      imagePositions,
      messageId,
      messagesApi,
      previewImages,
      shownPreview,
      showImages,
    ]
  );
  const groupedImages = groupedPreviews.map(({ image }) => image);
  // Reveal the initial group together so staggered loads do not resize it
  // card by card. Once ready, its leases remain with this mounted message.
  // A position still showing its image before is not waiting for anything.
  const currentRequests = previewImages.flatMap(({ key, position }) =>
    failedPreviewKeys.has(key) ? [] : [{ key, position }]
  );
  const pendingPreviewKeys = currentRequests.flatMap(({ key, position }) => {
    const status = previews.get(key)?.status;
    return status === "ready" ||
      status === "unavailable" ||
      latePreviewKeys.has(key) ||
      shownPreview(key, position)?.status === "ready"
      ? []
      : [key];
  });

  // A loader's "unavailable" is terminal for this message; recording it here
  // keeps the fallback card in place instead of re-requesting on re-entry.
  const unavailableKeys = currentRequests.flatMap(({ key }) =>
    previews.get(key)?.status === "unavailable" ? [key] : []
  );
  const unavailableKeysSignature = unavailableKeys.join("\n");
  useEffect(() => {
    if (!unavailableKeysSignature) return;
    const keys = unavailableKeysSignature.split("\n");
    setFailedPreviewKeys((current) => {
      if (keys.every((key) => current.has(key))) return current;
      const next = new Set(current);
      for (const key of keys) next.add(key);
      return next;
    });
  }, [unavailableKeysSignature]);

  // Bound every requested preview: a key that stays pending past the deadline
  // settles as unavailable so the images that did load are not held hostage.
  // Clocks start when the request starts and reset when the message leaves
  // the retention band, since nothing is in flight while it is released.
  const pendingPreviewKeysSignature = nearViewport ? pendingPreviewKeys.join("\n") : "";
  useEffect(
    () =>
      schedulePreviewSettleDeadline(
        pendingPreviewSinceRef.current,
        pendingPreviewKeysSignature ? pendingPreviewKeysSignature.split("\n") : [],
        (expired) =>
          setLatePreviewKeys((current) => {
            const next = new Set(current);
            for (const key of expired) next.add(key);
            return next;
          })
      ),
    [pendingPreviewKeysSignature]
  );

  const handlePreviewImageError = useCallback(
    (event: SyntheticEvent<HTMLDivElement>) => {
      const target = event.target;
      if (!(target instanceof HTMLImageElement)) return;
      const failedSource = target.getAttribute("src");
      if (!failedSource) return;
      const matchingKeys = groupedPreviews.flatMap(({ image, key }) =>
        image.src === failedSource ? [key] : []
      );
      if (matchingKeys.length === 0) return;
      setFailedPreviewKeys((current) => {
        if (matchingKeys.every((key) => current.has(key))) return current;
        const next = new Set(current);
        for (const key of matchingKeys) next.add(key);
        return next;
      });
    },
    [groupedPreviews]
  );
  return {
    failedPreviewKeys,
    groupedImages,
    groupedPreviews,
    handlePreviewImageError,
    latePreviewKeys,
    pendingPreviewKeys,
    previews,
  };
}
