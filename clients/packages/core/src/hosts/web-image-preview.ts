import { chatImagePreviewMaxBytes } from "@comma/chat-contract";
import type { GroupImagePreviewRenderer } from "../chat/coordinator/hostContract.ts";

/** Decode bound: a phone camera photo (up to 48 MP, matching Electron Main). */
const INPUT_MAX_DIMENSION = 8_192;
const INPUT_MAX_PIXELS = 50_331_648;
/** Render bound: what preview cards and the full-size viewer can use. */
const RENDER_MAX_DIMENSION = 4_096;
const RENDER_MAX_PIXELS = 16_777_216;
const ENCODE_SCALES = [1, 0.75, 0.5, 0.35, 0.25, 0.2] as const;
const ANIMATED_PASSTHROUGH_MEDIA_TYPES = new Set(["image/gif", "image/webp"]);

function withinDimensions(
  width: number,
  height: number,
  maxDimension: number,
  maxPixels: number
) {
  return (
    Number.isSafeInteger(width) &&
    Number.isSafeInteger(height) &&
    width > 0 &&
    height > 0 &&
    width <= maxDimension &&
    height <= maxDimension &&
    width <= Math.floor(maxPixels / height)
  );
}

/**
 * The web core worker's counterpart of Electron Main's image preview
 * (`Host.renderImagePreview`). Preserve source resolution for the full-size
 * viewer; only re-encode, and downscale, a source over the render dimensions
 * or the bridge byte limit.
 */
export const renderWebChatImagePreview: GroupImagePreviewRenderer = async ({
  bytes,
  mediaType,
}) => {
  const bitmap = await createImageBitmap(
    new Blob([Uint8Array.from(bytes)], { type: mediaType })
  );
  try {
    if (
      !withinDimensions(
        bitmap.width,
        bitmap.height,
        INPUT_MAX_DIMENSION,
        INPUT_MAX_PIXELS
      )
    ) {
      throw new Error("Workspace image exceeds preview dimensions.");
    }
    const fitsRendered = withinDimensions(
      bitmap.width,
      bitmap.height,
      RENDER_MAX_DIMENSION,
      RENDER_MAX_PIXELS
    );
    // Like Main, a source that fits ships as-is (GIF and WebP keep their
    // animation up to the decode bound); larger sources are re-encoded down.
    if (
      bytes.byteLength <= chatImagePreviewMaxBytes &&
      (fitsRendered || ANIMATED_PASSTHROUGH_MEDIA_TYPES.has(mediaType))
    ) {
      return bytes;
    }
    for (const scale of ENCODE_SCALES) {
      const width = Math.max(1, Math.round(bitmap.width * scale));
      const height = Math.max(1, Math.round(bitmap.height * scale));
      if (!withinDimensions(width, height, RENDER_MAX_DIMENSION, RENDER_MAX_PIXELS)) {
        continue;
      }
      const canvas = new OffscreenCanvas(width, height);
      const context = canvas.getContext("2d");
      if (!context) throw new Error("Workspace image preview canvas is unavailable.");
      context.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
      const png = await canvas.convertToBlob({ type: "image/png" });
      if (png.size <= chatImagePreviewMaxBytes)
        return new Uint8Array(await png.arrayBuffer());
    }
    throw new Error("Workspace image exceeds preview byte limit.");
  } finally {
    bitmap.close();
  }
};
