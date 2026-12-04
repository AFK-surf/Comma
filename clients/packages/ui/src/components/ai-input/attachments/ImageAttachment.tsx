import type { MouseEvent, ReactNode } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { Button as AriaButton } from "react-aria-components";
import { ImageIcon, LoadingCircleIcon, ReloadIcon } from "../../icons";
import { cx } from "../../utils";
import {
  aiInputAttachment,
  aiInputImageAttachmentError,
  aiInputImageAttachmentErrorLabel,
  aiInputImageAttachmentLoading,
  aiInputImageAttachmentPreviewTrigger,
  aiInputImageAttachmentReady,
} from "../styles";
import {
  AttachmentRemoveButton,
  type AttachmentTileProps,
} from "./AttachmentRemoveButton";

/** How an attachment's own picture fills its tile. */
export const mediaAttachmentPicture = "size-full rounded-2xl object-cover";

export interface ImageAttachmentProps extends AttachmentTileProps {
  onPreview?: ((event: MouseEvent<HTMLButtonElement>) => void) | undefined;
}

/**
 * A picture tile through its upload: an image's or a video's. The three states
 * share one 80px tile so the row never reflows as an upload settles, and a
 * failure keeps the remove control alongside the retry so a bad file is never
 * a dead end.
 *
 * A settled tile showing the attachment's own picture is pressable and opens
 * its full-size preview. One without a picture shows `glyph` instead of a
 * stand-in, and has nothing to enlarge, so it stays inert.
 */
export const MediaAttachmentTile = ({
  attachment,
  glyph,
  onPreview,
  onRemove,
  overlay,
  picture,
  slot,
}: ImageAttachmentProps & {
  glyph: ReactNode;
  /** Drawn over a settled picture, such as a video's play mark. */
  overlay?: ReactNode;
  /** The attachment's own picture, filling the tile (`mediaAttachmentPicture`), if it has one. */
  picture: ReactNode;
  slot: string;
}) => {
  const messages = useCommaMessages();
  const state = attachment.state ?? "ready";
  const content = picture ? (
    <>
      {picture}
      {overlay}
    </>
  ) : (
    glyph
  );

  return (
    <div
      className={cx(aiInputAttachment, "size-20")}
      data-slot={slot}
      data-testid={slot}
    >
      {state === "loading" ? (
        <div
          className={cx(aiInputImageAttachmentLoading, "relative")}
          data-state="loading"
        >
          {/* One still uploading shows its own picture, dimmed under the spinner. */}
          {picture ? (
            <>
              <span aria-hidden className="absolute inset-0">
                {picture}
              </span>
              <span className="absolute inset-0 rounded-2xl bg-overlay-scrim" />
            </>
          ) : null}
          <LoadingCircleIcon
            className={cx(
              "relative size-5 animate-spin",
              picture ? "text-white" : null
            )}
          />
          <span className="sr-only">
            {messages.ui_ai_uploading_named({ name: attachment.name })}
          </span>
        </div>
      ) : state === "error" ? (
        <AriaButton
          aria-label={messages.ui_ai_upload_retry_named({ name: attachment.name })}
          className={aiInputImageAttachmentError}
          data-state="error"
          onPress={() => attachment.onRetry?.()}
        >
          <ReloadIcon className="size-5" />
          <span className={aiInputImageAttachmentErrorLabel}>
            {messages.ui_ai_upload_retry()}
          </span>
        </AriaButton>
      ) : onPreview && picture ? (
        <button
          aria-label={messages.ui_ai_preview_attachment({ name: attachment.name })}
          className={cx(aiInputImageAttachmentPreviewTrigger, "relative")}
          data-state="ready"
          onClick={onPreview}
          type="button"
        >
          {content}
        </button>
      ) : (
        <div className={cx(aiInputImageAttachmentReady, "relative")} data-state="ready">
          {content}
        </div>
      )}
      <AttachmentRemoveButton attachment={attachment} onRemove={onRemove} />
    </div>
  );
};

/** An image attachment: its own thumbnail, or the image glyph where the host cannot show one. */
export const ImageAttachment = ({
  attachment,
  onPreview,
  onRemove,
}: ImageAttachmentProps) => {
  const src = attachment.thumbnailSrc;
  return (
    <MediaAttachmentTile
      attachment={attachment}
      glyph={
        <span className="flex" data-slot="image-attachment-glyph">
          <ImageIcon className="size-5" />
        </span>
      }
      onPreview={onPreview}
      onRemove={onRemove}
      picture={
        src ? (
          <img
            alt={attachment.alt ?? attachment.name}
            className={mediaAttachmentPicture}
            src={src}
          />
        ) : undefined
      }
      slot="image-attachment"
    />
  );
};
