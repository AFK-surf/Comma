import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  ChatPanelFile,
  ChatPanelImageComparisons,
  ChatPanelImageGroup,
  ChatPanelMediaSurfaceProvider,
  type ChatPanelImageCompareImage,
  type ChatPanelImageGroupImage,
} from "@comma/ui/components/chat-panel";
import { useCallback, useContext, useMemo, useState } from "react";
import type {
  ChatAttachment,
  ChatImagePreviewRef,
  LocalFilePreview,
} from "@comma/core/chat";
import { ChatMediaGeneratingCard } from "../activity/ChatMediaGeneratingCard";
import { useMediaLanding } from "../activity/useMediaLanding";
import { MessageInlineAudio } from "../inline/MessageInlineAudio";
import { MessageInlineVideo } from "../inline/MessageInlineVideo";
import type { BeforeAfterImagePair } from "../rows/assistant/messageMarkdownImages";
import {
  ThreadFileSourceContext,
  ThreadKeepMessageMountedContext,
} from "../threadContexts";
import { AttachmentPill } from "./AttachmentPill";
import { AttachmentPreviewCard, opensAsPreviewCard } from "./AttachmentPreviewCard";
import { attachmentLabel, formatAttachmentSize } from "./attachmentLabels";
import { ChatImageGroupPlaceholder } from "./images/ChatImageGroupPlaceholder";
import { useImageGroupReveal } from "./images/useImageGroupReveal";
import { useImagePreviews, type ImagePreviews } from "./images/useImagePreviews";
import { useImagePreviewTargets } from "./images/useImagePreviewTargets";
import { useAttachmentFileActions } from "./useAttachmentFileActions";
import { useInlineMedia } from "./useInlineMedia";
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
  const keepMessageMounted = useContext(ThreadKeepMessageMountedContext);
  const keepMounted = useMemo(
    () => keepMessageMounted && (() => keepMessageMounted(messageId)),
    [keepMessageMounted, messageId]
  );
  const landsLive = fromAgent && inlineMediaSection;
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
  const { handleMediaUnavailable, inlineMedia } = useInlineMedia(
    attachments,
    inlineMediaSection,
    sourceContext
  );
  const { imageGroupActivated, nearViewport, previewElementRef } =
    useNearViewportActivation(targets.previewImages, inlineMedia);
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
  const imageLanding = useMediaLanding({
    enabled: landsLive,
    ids: rawDisplayEntries.flatMap((entry, visibleIndex) =>
      entry.kind === "ready" && visibleIndex < collapsedStackVisibleLimit
        ? [entry.imageId]
        : []
    ),
    kind: "image",
    messageId,
    settled: imageGroupSettled,
  });
  const displayImages: ChatPanelImageGroupImage[] = rawDisplayEntries.map(
    (entry, visibleIndex) => {
      const isVisibleSlot = visibleIndex < collapsedStackVisibleLimit;
      if (entry.kind === "ready") {
        const overlay = imageLanding.overlay(entry.imageId);
        return overlay ? { ...entry.ready.image, overlay } : entry.ready.image;
      }
      return {
        alt: attachmentLabel(entry.attachment, messagesApi),
        id: entry.imageId,
        loading: true,
        src: "",
        ...(imageLanding.landing && isVisibleSlot
          ? {
              overlay: (
                <ChatMediaGeneratingCard fill kind="image" nodeId={entry.imageId} />
              ),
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
          inlineMedia.some((media) => media.position === position)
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

  const inlineIds = (kind: "audio" | "video") =>
    inlineMedia.flatMap((media) =>
      media.kind === kind ? [String(media.position)] : []
    );
  const videoLanding = useMediaLanding({
    enabled: landsLive,
    ids: inlineIds("video"),
    kind: "video",
    messageId,
  });
  const audioLanding = useMediaLanding({
    enabled: landsLive,
    ids: inlineIds("audio"),
    kind: "audio",
    messageId,
  });
  const { landed: audioLanded } = audioLanding;
  const handleAudioLanded = useCallback(
    (position: number) => audioLanded(String(position)),
    [audioLanded]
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
            imageLanding.landing
              ? (index) => (
                  <ChatMediaGeneratingCard
                    fill
                    kind="image"
                    nodeId={`${messageId}:${index}`}
                  />
                )
              : undefined
          }
        />
      ) : null}
      {inlineMedia.length > 0 ? (
        <ChatPanelMediaSurfaceProvider keepMounted={keepMounted}>
          {inlineMedia.map((media) => {
            const { kind, position } = media;
            const source = fileSources.get(position);
            if (!source) return null;
            const shared = {
              active: imageGroupActivated,
              beginAttempt,
              onUnavailable: handleMediaUnavailable,
              position,
              source,
              testId: `chat-attachment-${kind}-${messageId}-${position}`,
            };
            return media.kind === "video" ? (
              <MessageInlineVideo
                {...shared}
                fromAgent={fromAgent}
                key={`video:${position}`}
                originalFileName={
                  attachments[position]?.fileName || attachments[position]?.title || ""
                }
                mediaType={media.mediaType}
                overlay={videoLanding.overlay(String(position))}
              />
            ) : (
              <MessageInlineAudio
                {...shared}
                key={`audio:${position}`}
                landing={audioLanding.landing}
                mediaType={media.mediaType}
                onLanded={handleAudioLanded}
              />
            );
          })}
        </ChatPanelMediaSurfaceProvider>
      ) : null}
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
