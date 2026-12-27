import { copyWithFeedback } from "../toast";
import {
  type CSSProperties,
  type MouseEvent as ReactMouseEvent,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { createPortal } from "react-dom";
import { readBrowserMediaBlob } from "@comma/core/browser-media";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "../../clock";
import { isReducedMotionEnabled, spacing } from "../../tokens";
import {
  CheckIcon,
  CopyIcon,
  DownloadIcon,
  PictureInPictureIcon,
  SquareGridCircleIcon,
} from "../icons";
import { FileTypeIcon, resolveFileType } from "../file-type-icon";
import { cx } from "../utils";
import {
  ChatPanelMediaPlayer,
  resolveMediaFullWindowShortcut,
  useMediaPlaybackController,
} from "./ChatPanelMediaPlayer";
import {
  type ChatPanelMediaDownloadAction,
  formatMediaFileSize,
} from "./ChatPanelMediaDownload";
import {
  ChatPanelFileOpenInMenu,
  type ChatPanelFileOpenInAction,
} from "./ChatPanelFileOpenInMenu";
import {
  ChatPanelMediaDownloadControl,
  useChatPanelMediaDownloadController,
} from "./ChatPanelMediaDownloadControl";
import { ChatPanelMediaPreview } from "./ChatPanelMediaPreview";
import { useChatPanelVideoSurface } from "./ChatPanelVideoPictureInPicture";
import { useKeyboardFocusMotion } from "./useKeyboardFocusMotion";
import { usePointerPressFeedback } from "./usePointerPressFeedback";

export type {
  ChatPanelFileApplication,
  ChatPanelFileOpenInAction,
} from "./ChatPanelFileOpenInMenu";

export { downloadMediaSource } from "./ChatPanelMediaDownload";
export type {
  ChatPanelMediaDownloadAction,
  ChatPanelMediaDownloadCapability,
  ChatPanelMediaDownloadErrorCode,
  ChatPanelMediaDownloadKind,
  ChatPanelMediaDownloadRequest,
  ChatPanelMediaDownloadResult,
  DownloadMediaSourceOptions,
} from "./ChatPanelMediaDownload";

export interface ChatPanelAudioProps {
  className?: string;
  defaultCurrentTime?: number;
  defaultPlaying?: boolean;
  download?: ChatPanelMediaDownloadAction;
  duration?: number;
  /** The file `src` plays, when its URL can change (a renewed stream): a new URL of it keeps the position. */
  sourceKey?: string;
  src: string;
}

export interface ChatPanelImageProps {
  alt: string;
  className?: string;
  download?: ChatPanelMediaDownloadAction;
  onCopy?: () => Promise<void> | void;
  onContextMenu?: (event: ReactMouseEvent<HTMLElement>) => void;
  onOpenWhiteboard?: () => void;
  previewTitle?: string;
  showCopyButton?: boolean;
  src: string;
}

export interface ChatPanelFileProps {
  className?: string;
  fileName: string;
  fileSize?: number | string;
  mimeType?: string;
  /** Opens this file in the application's preview surface. */
  onPreview?: () => void;
  openIn?: ChatPanelFileOpenInAction;
  /** Stable hook for tests; rendered as `data-testid` on the card. */
  testId?: string;
  typeLabel?: string;
}

export interface ChatPanelVideoProps {
  alt: string;
  aspectRatio?: number;
  className?: string;
  defaultCurrentTime?: number;
  defaultPlaying?: boolean;
  download?: ChatPanelMediaDownloadAction;
  duration?: number;
  poster: string;
  previewTitle?: string;
  /** The file `src` plays, when its URL can change (a renewed stream): a new URL of it keeps the position. */
  sourceKey?: string;
  src: string;
  /** `anonymous` for a CORS-enabled source whose frames must stay readable. */
  crossOrigin?: "anonymous" | undefined;
  onContextMenu?: (event: ReactMouseEvent<HTMLElement>) => void;
  /** Opens/focuses this generated video in the Task's Whiteboard (Slice 1 natural entry). */
  onOpenWhiteboard?: () => void;
}

const defaultVideoAspectRatio = 16 / 9;

/**
 * A floating video goes back to its frame this far before the frame scrolls
 * into view, so the reader never sees the frame empty.
 */
const pictureInPictureReturnMargin = spacing["6xl"];

const scrollPlayerIntoView = (player: HTMLElement) =>
  player.scrollIntoView({
    behavior: isReducedMotionEnabled() ? "instant" : "smooth",
    block: "center",
  });

const normalizeVideoAspectRatio = (value: number | undefined) =>
  value !== undefined && Number.isFinite(value) && value > 0 ? value : undefined;

const convertImageBlobToPng = async (blob: Blob) => {
  const objectUrl = URL.createObjectURL(blob);

  try {
    const image = await new Promise<HTMLImageElement>((resolve, reject) => {
      const element = new Image();
      element.addEventListener("load", () => resolve(element), { once: true });
      element.addEventListener(
        "error",
        () => reject(new Error("The generated image could not load.")),
        { once: true }
      );
      element.src = objectUrl;
    });
    if (!image.naturalWidth || !image.naturalHeight) {
      throw new Error("The generated image has no drawable dimensions.");
    }

    const canvas = document.createElement("canvas");
    canvas.width = image.naturalWidth;
    canvas.height = image.naturalHeight;
    const context = canvas.getContext("2d");
    if (!context) throw new Error("Image conversion is unavailable.");
    context.drawImage(image, 0, 0);

    return await new Promise<Blob>((resolve, reject) => {
      canvas.toBlob((pngBlob) => {
        if (pngBlob) resolve(pngBlob);
        else reject(new Error("The generated image could not be converted."));
      }, "image/png");
    });
  } finally {
    URL.revokeObjectURL(objectUrl);
  }
};

const copyImageSource = async (src: string) => {
  if (!navigator.clipboard?.write || typeof ClipboardItem === "undefined") {
    throw new Error("Image clipboard writes are unavailable.");
  }

  const blob = await readBrowserMediaBlob(src, {
    errorMessage: "The generated image could not be read.",
  });
  if (!blob.type.startsWith("image/")) {
    throw new Error("The generated asset is not an image.");
  }

  const clipboardSupportsSourceType =
    typeof ClipboardItem.supports === "function" && ClipboardItem.supports(blob.type);
  const clipboardBlob =
    blob.type === "image/png" || clipboardSupportsSourceType
      ? blob
      : await convertImageBlobToPng(blob);
  await navigator.clipboard.write([
    new ClipboardItem({ [clipboardBlob.type]: clipboardBlob }),
  ]);
};

const CopyStateIcon = ({ copied }: { copied: boolean }) => (
  <span
    aria-hidden="true"
    className="t-icon-swap size-3.5"
    data-state={copied ? "b" : "a"}
    data-swap-blur="none"
  >
    <span className="t-icon inline-flex size-3.5" data-icon="a">
      <CopyIcon className="size-3.5" />
    </span>
    <span className="t-icon inline-flex size-3.5" data-icon="b">
      <CheckIcon className="size-3.5 text-fg-success-primary" />
    </span>
  </span>
);

export const ChatPanelAudio = ({
  className,
  defaultCurrentTime,
  defaultPlaying,
  download,
  duration,
  sourceKey,
  src,
}: ChatPanelAudioProps) => {
  const controller = useMediaPlaybackController({
    defaultCurrentTime,
    defaultPlaying,
    duration,
    sourceKey: sourceKey ?? src,
    src,
  });
  const downloadController = useChatPanelMediaDownloadController({
    action: download,
    kind: "audio",
    source: src,
  });

  return (
    <div className={cx("chat-panel-audio", className)}>
      {/* oxlint-disable-next-line jsx-a11y/media-has-caption -- Captions are intentionally outside the generated-media component contract. */}
      <audio
        hidden
        onCanPlay={controller.handleCanPlay}
        onDurationChange={controller.handleDurationChange}
        onEmptied={controller.handleEmptied}
        onEnded={controller.handleEnded}
        onLoadedMetadata={controller.handleLoadedMetadata}
        onPause={controller.handlePause}
        onPlay={controller.handlePlay}
        onRateChange={controller.handleRateChange}
        onTimeUpdate={controller.handleTimeUpdate}
        preload="metadata"
        ref={controller.bindMediaElement}
        src={src}
      />
      <ChatPanelMediaPlayer
        controller={controller}
        {...(download ? { downloadController } : {})}
        kind="audio"
      />
    </div>
  );
};

export const ChatPanelImage = ({
  alt,
  className,
  download,
  onCopy,
  onContextMenu,
  onOpenWhiteboard,
  previewTitle = "Generated image preview",
  showCopyButton = true,
  src,
}: ChatPanelImageProps) => {
  const messages = useCommaMessages();
  const [copyState, setCopyState] = useState<"idle" | "copied" | "error">("idle");
  const [previewOpen, setPreviewOpen] = useState(false);
  const [previewInstantMotion, setPreviewInstantMotion] = useState(false);
  const previewTriggerRef = useRef<HTMLButtonElement | null>(null);
  const resetTimerRef = useRef<CancelUiTimer | null>(null);
  const keyboardFocusMotion = useKeyboardFocusMotion();
  const buttonPressFeedback = usePointerPressFeedback<HTMLButtonElement>();
  const downloadController = useChatPanelMediaDownloadController({
    action: download,
    kind: "image",
    source: src,
  });

  useEffect(
    () => () => {
      if (resetTimerRef.current) resetTimerRef.current();
    },
    []
  );

  const copyImage = async () => {
    const success = await copyWithFeedback(
      () => (onCopy ? onCopy() : copyImageSource(src)),
      messages
    );
    setCopyState(success ? "copied" : "error");
    if (resetTimerRef.current) resetTimerRef.current();
    resetTimerRef.current = uiClock.after(success ? 1400 : 2000, () =>
      setCopyState("idle")
    );
  };

  const openPreview = (event: ReactMouseEvent<HTMLButtonElement>) => {
    setPreviewInstantMotion(event.detail === 0);
    setPreviewOpen(true);
  };

  return (
    <>
      <figure className={cx("chat-panel-image", className)} {...keyboardFocusMotion}>
        <button
          aria-label="Preview generated image"
          className="chat-panel-image-preview-trigger"
          {...buttonPressFeedback}
          onClick={openPreview}
          ref={previewTriggerRef}
          type="button"
        >
          {/* oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- The displayed image owns its context menu. */}
          <img
            alt={alt}
            className="chat-panel-image-content"
            src={src}
            data-media-context-menu={onContextMenu ? "true" : undefined}
            onContextMenu={onContextMenu}
          />
        </button>
        {showCopyButton || download ? (
          <div className="chat-panel-image-toolbar">
            {showCopyButton ? (
              <button
                aria-label={
                  copyState === "copied"
                    ? "Image copied"
                    : copyState === "error"
                      ? "Copy image failed. Try again"
                      : "Copy image"
                }
                className="chat-panel-image-action"
                {...buttonPressFeedback}
                onClick={() => void copyImage()}
                title={
                  copyState === "copied"
                    ? "Copied"
                    : copyState === "error"
                      ? "Copy failed"
                      : "Copy image"
                }
                type="button"
              >
                <CopyStateIcon copied={copyState === "copied"} />
              </button>
            ) : null}
            {download ? (
              <ChatPanelMediaDownloadControl
                buttonClassName="chat-panel-image-action"
                controller={downloadController}
                icon={<DownloadIcon className="size-3.5" />}
                kind="image"
              />
            ) : null}
            {showCopyButton ? (
              <span aria-live="polite" className="sr-only">
                {copyState === "copied"
                  ? "Image copied."
                  : copyState === "error"
                    ? "Could not copy the image."
                    : ""}
              </span>
            ) : null}
          </div>
        ) : null}
      </figure>
      <ChatPanelMediaPreview
        actions={
          onOpenWhiteboard ? (
            <button
              aria-label={messages.image_context_add_to_whiteboard()}
              className="chat-panel-media-preview-whiteboard"
              data-testid="chat-media-preview-whiteboard"
              onClick={() => {
                setPreviewOpen(false);
                onOpenWhiteboard();
              }}
              title={messages.image_context_add_to_whiteboard()}
              type="button"
            >
              <SquareGridCircleIcon className="size-4 shrink-0" />
              <span>{messages.whiteboard_edit_entry()}</span>
            </button>
          ) : undefined
        }
        instantMotion={previewInstantMotion}
        isOpen={previewOpen}
        onOpenChange={setPreviewOpen}
        returnFocusRef={previewTriggerRef}
        title={previewTitle}
      >
        <div className="chat-panel-media-preview-stage" data-media-kind="image">
          {/* oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- The displayed image owns its context menu. */}
          <img
            alt={alt}
            src={src}
            data-media-context-menu={onContextMenu ? "true" : undefined}
            onContextMenu={onContextMenu}
          />
        </div>
      </ChatPanelMediaPreview>
    </>
  );
};

export const ChatPanelFile = ({
  className,
  fileName,
  fileSize,
  mimeType,
  onPreview,
  openIn,
  testId,
  typeLabel,
}: ChatPanelFileProps) => {
  const messages = useCommaMessages();
  const resolvedType = resolveFileType({ fileName, mimeType, typeLabel });

  return (
    <article className={cx("chat-panel-file", className)} data-testid={testId}>
      {onPreview ? (
        <button
          aria-label={messages.ui_file_preview({ fileName })}
          className="chat-panel-file-preview-trigger"
          // The trigger is the card's own surface, laid over it: the global
          // press scale would shrink its pressed background inside the card.
          data-no-press-feedback
          onClick={onPreview}
          type="button"
        />
      ) : null}
      <div className="chat-panel-file-main">
        <span aria-hidden className="chat-panel-file-icon">
          <FileTypeIcon className="size-3xl" fileName={fileName} mimeType={mimeType} />
        </span>
        <div className="chat-panel-file-details">
          <p className="chat-panel-file-name" title={fileName}>
            {fileName}
          </p>
          <p className="chat-panel-file-meta">
            {fileSize === undefined
              ? resolvedType
              : `${resolvedType} · ${formatMediaFileSize(fileSize)}`}
          </p>
        </div>
      </div>
      {openIn ? (
        <div className="chat-panel-file-actions">
          <ChatPanelFileOpenInMenu action={openIn} />
        </div>
      ) : null}
    </article>
  );
};

export const ChatPanelVideo = ({
  alt,
  aspectRatio,
  className,
  defaultCurrentTime,
  defaultPlaying,
  download,
  duration,
  poster,
  previewTitle = "Generated video preview",
  sourceKey,
  src,
  crossOrigin,
  onContextMenu,
  onOpenWhiteboard,
}: ChatPanelVideoProps) => {
  const messages = useCommaMessages();
  const [previewOpen, setPreviewOpen] = useState(false);
  const [previewInstantMotion, setPreviewInstantMotion] = useState(false);
  const suppliedAspectRatio = normalizeVideoAspectRatio(aspectRatio);
  const [resolvedAspectRatio, setResolvedAspectRatio] = useState(
    suppliedAspectRatio ?? defaultVideoAspectRatio
  );
  const previewTriggerRef = useRef<HTMLButtonElement | null>(null);
  const ratioSourceRef = useRef<"fallback" | "metadata" | "poster" | "supplied">(
    suppliedAspectRatio ? "supplied" : "fallback"
  );
  const controller = useMediaPlaybackController({
    defaultCurrentTime,
    defaultPlaying,
    duration,
    sourceKey: sourceKey ?? src,
    src,
  });
  const downloadController = useChatPanelMediaDownloadController({
    action: download,
    kind: "video",
    source: src,
  });
  const videoLayoutStyle = {
    "--chat-panel-video-aspect-ratio": resolvedAspectRatio,
  } as CSSProperties;
  const {
    pictureInPicture: pictureInPictureStore,
    reveal: revealSurface,
    revealPlayer,
    returnLabel,
    visible: surfaceVisible,
  } = useChatPanelVideoSurface();
  const pictureInPictureOwner = useId();
  const figureRef = useRef<HTMLElement | null>(null);
  const frameSlotRef = useRef<HTMLDivElement | null>(null);
  // The live `<video>` renders into this node, so a floating window can borrow
  // the playing element itself instead of restarting the source elsewhere.
  const [videoHost] = useState(() => {
    const host = document.createElement("div");
    host.className = "chat-panel-video-host";
    return host;
  });
  const [inView, setInView] = useState(true);
  const [pictureInPicture, setPictureInPicture] = useState(false);
  // A video the reader brought back stays in its frame until they have seen it
  // there; only leaving the view after that floats it again.
  const [returning, setReturning] = useState(false);
  const [returnRequested, setReturnRequested] = useState(false);
  const seen = inView && surfaceVisible !== false;
  if (returning && seen) setReturning(false);
  // Playing out of view opens the window. Only the reader ends it (Close, Jump
  // to message, Play here, Full window), even once the frame is back in view.
  const floating = pictureInPicture
    ? !previewOpen
    : pictureInPictureStore !== undefined &&
      controller.isPlaying &&
      !seen &&
      !previewOpen &&
      !returning;
  if (floating !== pictureInPicture) setPictureInPicture(floating);

  useLayoutEffect(() => {
    frameSlotRef.current!.append(videoHost);
  }, [videoHost]);

  useEffect(() => {
    if (!pictureInPictureStore) return undefined;
    const figure = figureRef.current!;
    const observer = new IntersectionObserver(
      (entries) => {
        const entry = entries.at(-1);
        if (entry) setInView(entry.isIntersecting);
      },
      {
        // A nested scrollport clips before a document-root margin applies.
        root: figure.closest('[data-slot="scroll-area-viewport"]'),
        rootMargin: `${pictureInPictureReturnMargin}px 0px`,
      }
    );
    observer.observe(figure);
    return () => observer.disconnect();
  }, [pictureInPictureStore]);

  // Brings the player back into view, first putting a hidden surface on screen.
  // Passive: the surface's own scroller finishes attaching in that same commit.
  useEffect(() => {
    if (!returnRequested || surfaceVisible === false) return;
    setReturnRequested(false);
    (revealPlayer ?? scrollPlayerIntoView)(figureRef.current!);
  }, [returnRequested, revealPlayer, surfaceVisible]);

  const playHere = () => {
    setPictureInPicture(false);
    setReturning(true);
  };

  const returnToPlayer = () => {
    playHere();
    if (surfaceVisible === false) revealSurface?.();
    setReturnRequested(true);
  };

  // Every commit while floating, so the window's controls follow playback.
  useLayoutEffect(() => {
    if (!pictureInPicture || !pictureInPictureStore) return;
    pictureInPictureStore.show(pictureInPictureOwner, {
      aspectRatio: resolvedAspectRatio,
      controller,
      onClose: () => {
        controller.pause();
        setPictureInPicture(false);
      },
      onExpand: () => {
        previewTriggerRef.current =
          figureRef.current?.querySelector<HTMLButtonElement>(
            '[data-slot="chat-panel-video-expand"]'
          ) ?? null;
        setPreviewInstantMotion(false);
        setPreviewOpen(true);
        returnToPlayer();
      },
      onReturn: returnToPlayer,
      returnLabel,
      title: previewTitle,
      video: videoHost,
    });
  });

  useLayoutEffect(() => {
    if (!pictureInPicture || !pictureInPictureStore) return undefined;
    return () => pictureInPictureStore.hide(pictureInPictureOwner);
  }, [pictureInPicture, pictureInPictureOwner, pictureInPictureStore]);

  useEffect(() => {
    const nextSuppliedAspectRatio = normalizeVideoAspectRatio(aspectRatio);
    // The decoded video size is the truth once known; a supplied ratio only
    // stands in for it until metadata arrives.
    if (!nextSuppliedAspectRatio || ratioSourceRef.current === "metadata") return;
    ratioSourceRef.current = "supplied";
    setResolvedAspectRatio(nextSuppliedAspectRatio);
  }, [aspectRatio]);

  useEffect(() => {
    if (suppliedAspectRatio || typeof Image === "undefined") return;

    const posterImage = new Image();
    posterImage.addEventListener(
      "load",
      () => {
        if (
          ratioSourceRef.current !== "fallback" ||
          !posterImage.naturalWidth ||
          !posterImage.naturalHeight
        ) {
          return;
        }
        ratioSourceRef.current = "poster";
        setResolvedAspectRatio(posterImage.naturalWidth / posterImage.naturalHeight);
      },
      { once: true }
    );
    posterImage.src = poster;

    return () => {
      posterImage.src = "";
    };
  }, [poster, suppliedAspectRatio]);

  const resolveMetadataAspectRatio = (
    event: React.SyntheticEvent<HTMLVideoElement>
  ) => {
    controller.handleLoadedMetadata(event);
    const video = event.currentTarget;
    const metadataAspectRatio = normalizeVideoAspectRatio(
      video.videoHeight > 0 ? video.videoWidth / video.videoHeight : undefined
    );
    if (!metadataAspectRatio) return;
    ratioSourceRef.current = "metadata";
    setResolvedAspectRatio(metadataAspectRatio);
  };

  const mediaElement = (
    // oxlint-disable-next-line jsx-a11y/media-has-caption -- Captions are intentionally outside the generated-media component contract.
    <video
      aria-label={alt}
      className="chat-panel-video-content"
      crossOrigin={crossOrigin}
      data-media-context-menu={onContextMenu ? "true" : undefined}
      onContextMenu={onContextMenu}
      onCanPlay={controller.handleCanPlay}
      onDurationChange={controller.handleDurationChange}
      onEmptied={controller.handleEmptied}
      onEnded={controller.handleEnded}
      onLoadedMetadata={resolveMetadataAspectRatio}
      onPause={controller.handlePause}
      onPlay={controller.handlePlay}
      onRateChange={controller.handleRateChange}
      onTimeUpdate={controller.handleTimeUpdate}
      playsInline
      poster={poster}
      preload="metadata"
      ref={controller.bindMediaElement}
      src={src}
    />
  );

  const openPreview = (event: ReactMouseEvent<HTMLButtonElement>) => {
    previewTriggerRef.current = event.currentTarget;
    setPreviewInstantMotion(event.detail === 0);
    setPreviewOpen(true);
  };

  const handleVideoSurfaceClick = (event: ReactMouseEvent<HTMLDivElement>) => {
    const { eventModifier } = resolveMediaFullWindowShortcut();
    if (!event[eventModifier]) return;

    event.preventDefault();
    previewTriggerRef.current =
      event.currentTarget
        .closest(".chat-panel-video-stage")
        ?.querySelector<HTMLButtonElement>('[data-slot="chat-panel-video-expand"]') ??
      null;
    setPreviewInstantMotion(false);
    setPreviewOpen(true);
  };

  return (
    <>
      <figure
        className={cx("chat-panel-video", className)}
        ref={figureRef}
        style={videoLayoutStyle}
      >
        <div
          className="chat-panel-video-stage"
          data-picture-in-picture={pictureInPicture ? "true" : undefined}
          data-playing={controller.isPlaying ? "true" : "false"}
        >
          {/* oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions -- Primary-modifier click is a pointer gesture; keyboard users open Full window from the expand control. */}
          <div className="chat-panel-video-surface" onClick={handleVideoSurfaceClick}>
            {previewOpen ? (
              <img alt={alt} className="chat-panel-video-content" src={poster} />
            ) : null}
            <div className="chat-panel-video-frame-slot" ref={frameSlotRef} />
            {createPortal(previewOpen ? null : mediaElement, videoHost)}
          </div>
          {onOpenWhiteboard && !pictureInPicture ? (
            <button
              aria-label={messages.image_context_add_to_whiteboard()}
              className="chat-panel-whiteboard-entry"
              data-surface="video"
              data-testid="chat-media-whiteboard-entry"
              onClick={(event) => {
                event.stopPropagation();
                onOpenWhiteboard();
              }}
              onPointerDown={(event) => event.stopPropagation()}
              title={messages.image_context_add_to_whiteboard()}
              type="button"
            >
              <SquareGridCircleIcon className="chat-panel-whiteboard-entry-icon" />
              <span className="chat-panel-whiteboard-entry-label">
                {messages.whiteboard_edit_entry()}
              </span>
            </button>
          ) : null}
          {pictureInPicture ? (
            <div className="chat-panel-video-pip-placeholder">
              <PictureInPictureIcon className="size-3xl" />
              <p className="chat-panel-video-pip-placeholder-label">
                {messages.ui_video_picture_in_picture_playing()}
              </p>
              <button
                className="chat-panel-video-pip-placeholder-action"
                onClick={playHere}
                type="button"
              >
                {messages.ui_video_picture_in_picture_play_here()}
              </button>
            </div>
          ) : null}
          <ChatPanelMediaPlayer
            controller={controller}
            {...(download ? { downloadController } : {})}
            kind="video"
            onExpand={openPreview}
            tone="dark"
          />
        </div>
      </figure>
      <ChatPanelMediaPreview
        actions={
          onOpenWhiteboard ? (
            <button
              aria-label={messages.image_context_add_to_whiteboard()}
              className="chat-panel-media-preview-whiteboard"
              data-testid="chat-media-preview-whiteboard"
              onClick={() => {
                setPreviewOpen(false);
                onOpenWhiteboard();
              }}
              title={messages.image_context_add_to_whiteboard()}
              type="button"
            >
              <SquareGridCircleIcon className="size-4 shrink-0" />
              <span>{messages.whiteboard_edit_entry()}</span>
            </button>
          ) : undefined
        }
        instantMotion={previewInstantMotion}
        isOpen={previewOpen}
        onOpenChange={setPreviewOpen}
        returnFocusRef={previewTriggerRef}
        title={previewTitle}
      >
        <div
          className="chat-panel-media-preview-stage"
          data-media-kind="video"
          style={videoLayoutStyle}
        >
          {mediaElement}
          <ChatPanelMediaPlayer
            controller={controller}
            {...(download ? { downloadController } : {})}
            kind="video"
            tone="dark"
          />
        </div>
      </ChatPanelMediaPreview>
    </>
  );
};
