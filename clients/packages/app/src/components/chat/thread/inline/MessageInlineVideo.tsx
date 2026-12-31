import type { InlineVideoMediaType } from "@comma/core/chat";
import { ChatPanelVideo } from "@comma/ui/components/chat-panel";
import {
  useCallback,
  useContext,
  useRef,
  type ReactNode,
  type SyntheticEvent,
} from "react";
import { MediaMenuContext } from "../../../file-preview/useMediaContextMenu";
import { WHITEBOARD_MEDIA_DRAG_MIME } from "../../../whiteboard/mediaDrop";
import { ThreadWhiteboardOpenContext } from "../threadContexts";
import { useInlineMediaFile, type InlineMediaFileOptions } from "./useInlineMediaFile";

/**
 * Plays an agent's video attachment in the message (`useInlineMediaFile`).
 * Anything short of a playable video reports `onUnavailable`, and the message
 * paints the file card instead.
 */
export function MessageInlineVideo({
  active,
  beginAttempt,
  fromAgent = true,
  mediaType,
  onUnavailable,
  overlay,
  position,
  source,
  originalFileName = source.fileName,
  testId,
}: InlineMediaFileOptions & {
  /** The message is an agent's: its video may open in its Task's whiteboard. */
  fromAgent?: boolean | undefined;
  mediaType: InlineVideoMediaType;
  originalFileName?: string;
  /** Painted over the player and, before it, over the box it opens in. */
  overlay?: ReactNode;
  testId: string;
}) {
  const openMediaMenu = useContext(MediaMenuContext);
  const openInWhiteboard = useContext(ThreadWhiteboardOpenContext);
  const frameRef = useRef<HTMLDivElement | null>(null);
  const { download, key, link, parts, resolveBytes, save, streamUrl, url } =
    useInlineMediaFile({
      active,
      beginAttempt,
      mediaType,
      onUnavailable,
      position,
      source,
    });

  // The player swaps in a poster `<img>` while its full-window preview is open;
  // only the decoder's own failure turns the attachment back into a file card.
  const handleMediaError = useCallback(
    (event: SyntheticEvent<HTMLDivElement>) => {
      if (event.target instanceof HTMLVideoElement) onUnavailable(position);
    },
    [onUnavailable, position]
  );

  return (
    <div
      ref={frameRef}
      className="comma-chat-inline-video-frame"
      data-testid={testId}
      draggable
      onDragStart={(event) => {
        event.dataTransfer?.setData(
          WHITEBOARD_MEDIA_DRAG_MIME,
          JSON.stringify({
            kind: "video",
            groupId: source.groupId,
            conversationId: source.conversationId,
            messageId: source.messageId,
            attachmentIndex: source.attachmentIndex,
            fileName: originalFileName,
            mimeType: source.mimeType,
          })
        );
      }}
      onErrorCapture={handleMediaError}
    >
      {url ? (
        <ChatPanelVideo
          alt={source.fileName}
          className="comma-chat-inline-video"
          // The stream answers CORS, so a frame can be copied from it.
          {...(streamUrl ? { crossOrigin: "anonymous" as const } : {})}
          overlay={overlay}
          poster=""
          previewTitle={source.fileName}
          sourceKey={key}
          src={url}
          {...(openMediaMenu
            ? {
                onContextMenu: (event) => {
                  if (!(event.currentTarget instanceof HTMLVideoElement)) return;
                  openMediaMenu(event, {
                    originalFileName,
                    fileName: source.fileName,
                    kind: "video",
                    video: event.currentTarget,
                    // The opaque-origin desktop CSP forbids fetching blob:null URLs.
                    // Bytes come from the conversation file owner instead.
                    resolve: resolveBytes,
                    save,
                    link,
                    parts,
                    attachment: source,
                    ...(fromAgent ? { fromAgent: true } : {}),
                    ...(source.blobUuid ? { blobUuid: source.blobUuid } : {}),
                  });
                },
              }
            : {})}
          {...(fromAgent &&
          openInWhiteboard &&
          (!openInWhiteboard.canOpenMedia ||
            openInWhiteboard.canOpenMedia({
              kind: "video",
              groupId: source.groupId,
              conversationId: source.conversationId,
              messageId: source.messageId,
              attachmentIndex: source.attachmentIndex,
              fileName: originalFileName,
              mimeType: mediaType,
              ...(source.blobUuid ? { blobUuid: source.blobUuid } : {}),
            }))
            ? {
                onOpenWhiteboard: () => {
                  const videoEl = frameRef.current?.querySelector("video") ?? null;
                  openInWhiteboard({
                    kind: "video",
                    groupId: source.groupId,
                    conversationId: source.conversationId,
                    messageId: source.messageId,
                    attachmentIndex: source.attachmentIndex,
                    fileName: originalFileName,
                    mimeType: mediaType,
                    ...(source.size !== undefined ? { size: source.size } : {}),
                    ...(source.blobUuid ? { blobUuid: source.blobUuid } : {}),
                    ...(videoEl ? { video: videoEl } : {}),
                    resolve: resolveBytes,
                  });
                },
              }
            : {})}
          download={download}
        />
      ) : (
        // Same box as the player's initial 16:9 frame, so the swap moves nothing.
        <div
          aria-hidden
          className="chat-panel-video comma-chat-inline-video"
          data-comma-inline-video-placeholder=""
        >
          <div className="chat-panel-video-stage">{overlay}</div>
        </div>
      )}
    </div>
  );
}
