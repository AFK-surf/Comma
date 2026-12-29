import { useState, type CSSProperties, type RefObject } from "react";
import {
  ChatPanelMediaPlayer,
  useMediaPlaybackController,
} from "../../chat-panel/ChatPanelMediaPlayer";
import { ChatPanelMediaPreview } from "../../chat-panel/ChatPanelMediaPreview";

export interface AiInputVideoPreviewVideo {
  id: string;
  name: string;
  src: string;
}

export interface AiInputVideoPreviewProps {
  /** Keyboard-opened previews skip the enter motion, as in the chat panel. */
  instantMotion?: boolean;
  onOpenChange: (isOpen: boolean) => void;
  returnFocusRef?: RefObject<HTMLElement | null>;
  /** The staged video it plays; none while it is closed. */
  video: AiInputVideoPreviewVideo | undefined;
}

const StagedVideo = ({ name, src }: Omit<AiInputVideoPreviewVideo, "id">) => {
  // Opened by pressing its tile: it plays at once, as the reader asked to see it.
  const controller = useMediaPlaybackController({ defaultPlaying: true, src });
  const [aspectRatio, setAspectRatio] = useState(16 / 9);

  return (
    <div
      className="chat-panel-media-preview-stage"
      data-media-kind="video"
      style={{ "--chat-panel-video-aspect-ratio": aspectRatio } as CSSProperties}
    >
      {/* oxlint-disable-next-line jsx-a11y/media-has-caption -- The person's own video, staged to send; it has no captions to offer. */}
      <video
        aria-label={name}
        className="chat-panel-video-content"
        onCanPlay={controller.handleCanPlay}
        onDurationChange={controller.handleDurationChange}
        onEmptied={controller.handleEmptied}
        onEnded={controller.handleEnded}
        onLoadedMetadata={(event) => {
          controller.handleLoadedMetadata(event);
          const { videoHeight, videoWidth } = event.currentTarget;
          if (videoWidth > 0 && videoHeight > 0)
            setAspectRatio(videoWidth / videoHeight);
        }}
        onPause={controller.handlePause}
        onPlay={controller.handlePlay}
        onPlaying={controller.handlePlaying}
        onRateChange={controller.handleRateChange}
        onTimeUpdate={controller.handleTimeUpdate}
        onWaiting={controller.handleWaiting}
        playsInline
        preload="metadata"
        ref={controller.bindMediaElement}
        src={src}
      />
      <ChatPanelMediaPlayer controller={controller} kind="video" tone="dark" />
    </div>
  );
};

/**
 * Plays a video staged in the composer, in the same overlay and with the same
 * controls a sent message's video opens, so it reads identically before and
 * after it is sent.
 */
export const AiInputVideoPreview = ({
  instantMotion = false,
  onOpenChange,
  returnFocusRef,
  video,
}: AiInputVideoPreviewProps) => {
  // The overlay keeps the video it closed on through its exit motion.
  const [shown, setShown] = useState(video);
  if (video && video !== shown) setShown(video);

  return (
    <ChatPanelMediaPreview
      instantMotion={instantMotion}
      isOpen={video !== undefined}
      onOpenChange={onOpenChange}
      {...(returnFocusRef ? { returnFocusRef } : {})}
      title={shown?.name ?? ""}
    >
      {shown ? <StagedVideo key={shown.src} name={shown.name} src={shown.src} /> : null}
    </ChatPanelMediaPreview>
  );
};
