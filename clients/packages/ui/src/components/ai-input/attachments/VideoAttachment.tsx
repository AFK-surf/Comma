import { useState, type ReactNode } from "react";
import { formatMediaTime } from "../../chat-panel/ChatPanelMediaPlayer";
import { PlayIcon, VideoIcon } from "../../icons";
import { aiInputVideoAttachmentBadge } from "../styles";
import {
  MediaAttachmentTile,
  mediaAttachmentPicture,
  type ImageAttachmentProps,
} from "./ImageAttachment";

/**
 * A video attachment: its first frame in the picture tile, marked with its
 * length, and pressable to play it in the full-size preview. A video the
 * renderer cannot decode has no frame to show nor anything to play, so it is
 * the file chip (`fallback`) instead.
 */
export const VideoAttachment = ({
  attachment,
  fallback,
  onPreview,
  onRemove,
}: ImageAttachmentProps & { fallback: ReactNode }) => {
  const src = attachment.mediaSrc;
  const [failed, setFailed] = useState<string>();
  const [length, setLength] = useState<{ seconds: number; src: string }>();
  if (src !== undefined && failed === src) return fallback;
  const seconds = length && length.src === src ? length.seconds : undefined;

  return (
    <MediaAttachmentTile
      attachment={attachment}
      glyph={<VideoIcon className="size-5" />}
      onPreview={onPreview}
      onRemove={onRemove}
      overlay={
        <span
          className={aiInputVideoAttachmentBadge}
          data-slot="video-attachment-badge"
        >
          <PlayIcon className="size-2.5" />
          {seconds === undefined ? null : formatMediaTime(seconds)}
        </span>
      }
      picture={
        src ? (
          // oxlint-disable-next-line jsx-a11y/media-has-caption -- A silent, unplayed first frame; the preview plays it.
          <video
            aria-hidden
            className={mediaAttachmentPicture}
            disablePictureInPicture
            disableRemotePlayback
            muted
            onError={() => setFailed(src)}
            onLoadedMetadata={(event) => {
              const { duration, videoHeight, videoWidth } = event.currentTarget;
              // A picture the renderer cannot decode loads as sound alone: no frame to show.
              if (videoWidth === 0 || videoHeight === 0) {
                setFailed(src);
                return;
              }
              if (Number.isFinite(duration)) setLength({ seconds: duration, src });
            }}
            playsInline
            preload="metadata"
            // Safari paints no frame for metadata alone; a start time makes it seek to one.
            src={src.includes("#") ? src : `${src}#t=0.001`}
            tabIndex={-1}
          />
        ) : attachment.thumbnailSrc ? (
          <img
            alt=""
            className={mediaAttachmentPicture}
            src={attachment.thumbnailSrc}
          />
        ) : undefined
      }
      slot="video-attachment"
    />
  );
};
