import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  ChatPanelFile,
  ChatPanelImageComparisons,
  ChatPanelImageGroup,
  type ChatPanelImageCompareImage,
  type ChatPanelImageGroupImage,
} from "@comma/ui/components/chat-panel";
import { useCallback, useContext, useEffect, useMemo, useRef, useState } from "react";
import type {
  ChatAttachment,
  ChatImagePreviewRef,
  LocalFilePreview,
} from "@comma/core/chat";
import {
  ChatImageGeneratingCard,
  ChatImageRevealOverlay,
} from "../activity/ChatImageGeneratingCard";
import { ChatImageRevealContext } from "../activity/chatImageGenerationLifecycle";
import { MessageInlineVideo } from "../inline/MessageInlineVideo";
import type { BeforeAfterImagePair } from "../rows/assistant/messageMarkdownImages";
import { ThreadFileSourceContext } from "../threadContexts";
import { AttachmentPill } from "./AttachmentPill";
import { AttachmentPreviewCard, opensAsPreviewCard } from "./AttachmentPreviewCard";
import { attachmentLabel, formatAttachmentSize } from "./attachmentLabels";
import { ChatImageGroupPlaceholder } from "./images/ChatImageGroupPlaceholder";
import { useImageGroupReveal } from "./images/useImageGroupReveal";
import { useImagePreviews, type ImagePreviews } from "./images/useImagePreviews";
import { useImagePreviewTargets } from "./images/useImagePreviewTargets";
import { useAttachmentFileActions } from "./useAttachmentFileActions";
import { useInlineVideos } from "./useInlineVideos";
import { useNearViewportActivation } from "./useNearViewportActivation";

export function MessageAttachments({
  attachments,
  compactQuote = false,
  fromAgent = false,
  imagePairs,
  messageId,
  onPreviewLocalFile,
  section = "all",
}: {
  attachments: ChatAttachment[];
  /** Compact quote-style thumbnail presentation for images sent from a whiteboard selection. */
  compactQuote?: boolean | undefined;
  /** The message is an agent's: its images may open in its Task's board. */
  fromAgent?: boolean | undefined;
  /** Images the message shows as the before and after of one change, compared in place of two separate pictures. */
  imagePairs?: readonly BeforeAfterImagePair[] | undefined;
  messageId: string;
  onPreviewLocalFile?:
    | ((previewRef: ChatImagePreviewRef) => Promise<LocalFilePreview | undefined>)
    | undefined;
  /**
   * Which attachment kinds this instance renders. The full list always comes
   * in so `position`-derived keys and testids stay stable across sections.
   */
  section?: "all" | "files" | "images" | undefined;
}) {
  const locale = useCommaLocale();
  const messagesApi = useCommaMessages();
  const showImages = section !== "files";
  // Only an agent's message paints in the undivided section. There, a file
  // block the inline-media allowlist admits joins the image group or plays in
  // place; a user's own files keep their pills.
  const inlineMediaSection = section === "all";
  const sourceContext = useContext(ThreadFileSourceContext);
  const revealContext = useContext(ChatImageRevealContext);
  const shouldRevealMessage =
    fromAgent &&
    inlineMediaSection &&
    revealContext?.revealMessageIds.has(messageId) === true;
  const completedRevealImageIdsRef = useRef<Set<string>>(new Set());
  // The mounted message owns the deck and its loaded images. Scrolling only
  // gates unfinished acquisitions; it must not reset the presentation.
  const [imageGroupExpanded, setImageGroupExpanded] = useState(false);
  const targets = useImagePreviewTargets({
    attachments,
    inlineMediaSection,
    messageId,
    onPreviewLocalFile,
    showImages,
  });
  const { handleVideoUnavailable, inlineVideos } = useInlineVideos(
    attachments,
    inlineMediaSection,
    sourceContext
  );
  const { imageGroupActivated, nearViewport, previewElementRef } =
    useNearViewportActivation(targets.previewImages, inlineVideos);
  const images = useImagePreviews({
    attachments,
    fromAgent,
    messageId,
    nearViewport,
    onPreviewLocalFile,
    showImages,
    sourceContext,
    targets,
  });
  const { groupedPreviews, handlePreviewImageError, pendingPreviewKeys } = images;
  const { imageGroupSettled, placeholderImageCount, unavailableImageAttachments } =
    useImageGroupReveal({ attachments, images, showImages, targets });
  // A pair is compared once both its images show. Until then, and when one
  // cannot be shown, each is an image or a file card like any other.
  const comparisons = (imagePairs ?? []).flatMap((pair) => {
    const before = groupedPreviews.find(({ position }) => position === pair.before);
    const after = groupedPreviews.find(({ position }) => position === pair.after);
    return before && after ? [{ after, before }] : [];
  });
  const comparedPositions = new Set(
    comparisons.flatMap(({ after, before }) => [before.position, after.position])
  );
  const pendingPairPositions = imageGroupSettled
    ? new Set<number>()
    : new Set((imagePairs ?? []).flatMap((pair) => [pair.before, pair.after]));
  const groupedPreviewByPosition = new Map(
    groupedPreviews.map((item) => [item.position, item] as const)
  );
  const previewImageByPosition = new Map(
    targets.previewImages.map((item) => [item.position, item] as const)
  );
  const pendingPreviewKeySet = new Set(pendingPreviewKeys);
  const readyGroupEntries = groupedPreviews.flatMap((entry) =>
    comparedPositions.has(entry.position) || pendingPairPositions.has(entry.position)
      ? []
      : [entry]
  );
  const showProgressiveGroup = imageGroupSettled || readyGroupEntries.length > 0;
  const rawDisplayEntries = showProgressiveGroup
    ? attachments.flatMap<
        | {
            kind: "ready";
            position: number;
            imageId: string;
            ready: ImagePreviews["groupedPreviews"][number];
          }
        | {
            kind: "loading";
            position: number;
            imageId: string;
            attachment: ChatAttachment;
          }
      >((attachment, position) => {
        if (!showImages || !targets.imagePositions.has(position)) return [];
        if (comparedPositions.has(position) || pendingPairPositions.has(position))
          return [];
        const ready = groupedPreviewByPosition.get(position);
        if (ready) {
          return [
            {
              kind: "ready",
              position,
              imageId: imageCardId(messageId, ready.image, position),
              ready,
            },
          ];
        }
        if (imageGroupSettled) return [];
        const previewImage = previewImageByPosition.get(position);
        if (!previewImage || !pendingPreviewKeySet.has(previewImage.key)) return [];
        return [
          {
            kind: "loading",
            position,
            imageId: `${messageId}:${position}`,
            attachment,
          },
        ];
      })
    : [];
  // Matches ChatPanelImageGroup's collapsed stack visibility: >3 images in a
  // collapsed stack only paint the front card and the first two fanned cards
  // (indices 0..2); deeper cards stay hidden (`paintsImage = false`) and must
  // neither hold overlays nor block `markRevealed`.
  const collapsedStackVisibleLimit =
    rawDisplayEntries.length > 3 && !imageGroupExpanded ? 3 : rawDisplayEntries.length;
  const visibleRevealIdsKey = rawDisplayEntries
    .flatMap((entry, visibleIndex) =>
      entry.kind === "ready" && visibleIndex < collapsedStackVisibleLimit
        ? [entry.imageId]
        : []
    )
    .join("\n");
  const visibleRevealIds = useMemo(
    () => (visibleRevealIdsKey ? visibleRevealIdsKey.split("\n") : []),
    [visibleRevealIdsKey]
  );
  const markRevealedIfComplete = useCallback(() => {
    if (!shouldRevealMessage || !imageGroupSettled) return;
    if (visibleRevealIds.every((id) => completedRevealImageIdsRef.current.has(id))) {
      revealContext?.markRevealed(messageId);
    }
  }, [
    imageGroupSettled,
    messageId,
    revealContext,
    shouldRevealMessage,
    visibleRevealIds,
  ]);
  const handleImageRevealComplete = useCallback(
    (imageId: string) => {
      completedRevealImageIdsRef.current.add(imageId);
      markRevealedIfComplete();
    },
    [markRevealedIfComplete]
  );
  useEffect(() => {
    markRevealedIfComplete();
  }, [markRevealedIfComplete]);
  const displayImages: ChatPanelImageGroupImage[] = rawDisplayEntries.map(
    (entry, visibleIndex) => {
      const isVisibleSlot = visibleIndex < collapsedStackVisibleLimit;
      if (entry.kind === "ready") {
        if (
          shouldRevealMessage &&
          isVisibleSlot &&
          !completedRevealImageIdsRef.current.has(entry.imageId)
        ) {
          return {
            ...entry.ready.image,
            overlay: (
              <ChatImageRevealOverlay
                nodeId={entry.imageId}
                onComplete={() => handleImageRevealComplete(entry.imageId)}
              />
            ),
          };
        }
        return entry.ready.image;
      }
      return {
        alt: attachmentLabel(entry.attachment, messagesApi),
        id: entry.imageId,
        loading: true,
        src: "",
        ...(shouldRevealMessage && isVisibleSlot
          ? {
              overlay: <ChatImageGeneratingCard fill nodeId={entry.imageId} />,
            }
          : {}),
      };
    }
  );
  const nonImageAttachments =
    section === "images"
      ? []
      : attachments.flatMap((attachment, position) =>
          targets.imagePositions.has(position) ||
          inlineVideos.some((video) => video.position === position)
            ? []
            : [{ attachment, position }]
        );
  const showFileCards = section === "all";
  const fileAttachments = showFileCards
    ? [...nonImageAttachments, ...unavailableImageAttachments]
    : section === "images"
      ? unavailableImageAttachments
      : [];
  const pillAttachments = showFileCards ? [] : nonImageAttachments;
  const { beginAttempt, fileActions, fileSources } = useAttachmentFileActions(
    attachments,
    messageId,
    sourceContext
  );

  return (
    <div
      aria-label={messagesApi.chat_attachments_label()}
      className="comma-chat-attachments"
      data-quote-compact={compactQuote ? "true" : undefined}
      onErrorCapture={handlePreviewImageError}
      ref={previewElementRef}
    >
      {imageGroupActivated && comparisons.length > 0 ? (
        <div className="comma-chat-image-comparisons">
          <ChatPanelImageComparisons
            comparisons={comparisons.map(({ after, before }) => ({
              after: comparedImage(after, attachments),
              before: comparedImage(before, attachments),
              id: `${before.key}:${after.key}`,
              ...(before.image.alt === after.image.alt
                ? { title: after.image.alt }
                : {}),
            }))}
          />
        </div>
      ) : null}
      {imageGroupActivated && showProgressiveGroup ? (
        displayImages.length > 0 ? (
          inlineMediaSection ? (
            <div className="comma-chat-inline-images">
              <ChatPanelImageGroup
                align="start"
                defaultExpanded={imageGroupExpanded}
                images={displayImages}
                onExpandedChange={setImageGroupExpanded}
              />
            </div>
          ) : (
            <ChatPanelImageGroup
              align="end"
              defaultExpanded={imageGroupExpanded}
              images={displayImages}
              onExpandedChange={setImageGroupExpanded}
            />
          )
        ) : null
      ) : placeholderImageCount > 0 ? (
        <ChatImageGroupPlaceholder
          align={inlineMediaSection ? "start" : "end"}
          count={placeholderImageCount}
          expanded={imageGroupExpanded}
          renderCardOverlay={
            shouldRevealMessage
              ? (index) => (
                  <ChatImageGeneratingCard fill nodeId={`${messageId}:${index}`} />
                )
              : undefined
          }
        />
      ) : null}
      {sourceContext
        ? inlineVideos.flatMap(({ mediaType, position }) => {
            const source = fileSources.get(position);
            return source
              ? [
                  <MessageInlineVideo
                    active={imageGroupActivated}
                    beginAttempt={beginAttempt}
                    fromAgent={fromAgent}
                    key={`video:${position}`}
                    mediaType={mediaType}
                    onUnavailable={handleVideoUnavailable}
                    position={position}
                    source={source}
                    testId={`chat-attachment-video-${messageId}-${position}`}
                  />,
                ]
              : [];
          })
        : null}
      {fileAttachments.length > 0 ? (
        <div className="comma-chat-file-card-column">
          {fileAttachments.map(({ attachment, position }) => {
            const label = attachmentLabel(attachment, messagesApi);
            const actions = fileActions.get(position);
            const testId = `chat-attachment-file-${messageId}-${position}`;
            // A file the sidebar opens as a page shows its picture and Open; any other is a row.
            if (actions?.onPreview && opensAsPreviewCard(label, attachment.mimeType))
              return (
                <AttachmentPreviewCard
                  fileName={label}
                  key={`${attachment.blockType}:${label}:${position}`}
                  mimeType={attachment.mimeType}
                  onOpen={actions.onPreview}
                  openIn={actions.openIn}
                  size={attachment.size}
                  source={fileSources.get(position)}
                  testId={testId}
                />
              );
            return (
              <ChatPanelFile
                fileName={label}
                {...(actions?.onPreview ? { onPreview: actions.onPreview } : {})}
                {...(actions?.openIn ? { openIn: actions.openIn } : {})}
                key={`${attachment.blockType}:${label}:${position}`}
                testId={testId}
                {...(attachment.mimeType ? { mimeType: attachment.mimeType } : {})}
                {...(attachment.size === undefined
                  ? {}
                  : { fileSize: attachment.size })}
              />
            );
          })}
        </div>
      ) : null}
      {pillAttachments.length > 0 ? (
        <div className="comma-chat-attachment-row">
          {pillAttachments.map(({ attachment, position }) => {
            const label = attachmentLabel(attachment, messagesApi);
            return (
              <AttachmentPill
                key={`${attachment.blockType}:${label}:${position}`}
                label={label}
                localPath={attachment.localPath}
                messageId={messageId}
                onPreview={fileActions.get(position)?.onPreview}
                position={position}
                size={formatAttachmentSize(attachment.size, locale)}
              />
            );
          })}
        </div>
      ) : null}
    </div>
  );
}

function imageCardId(
  messageId: string,
  image: { id?: string | undefined },
  position: number
): string {
  return image.id ?? `${messageId}:${position}`;
}

function comparedImage(
  { image, position, read }: ImagePreviews["groupedPreviews"][number],
  attachments: ChatAttachment[]
): ChatPanelImageCompareImage {
  // A Worker's file gives its size with its blob.
  const size = attachments[position]?.size ?? attachments[position]?.blobRef?.size;
  return {
    alt: image.alt,
    ...(image.loadFullImage ? { loadFullImage: read, read } : {}),
    src: image.src,
    ...(size === undefined ? {} : { fileSize: size }),
    ...(image.onContextMenu ? { onContextMenu: image.onContextMenu } : {}),
  };
}
