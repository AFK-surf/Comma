/**
 * Whiteboard media drop classification, Apple format transcoding helpers,
 * video poster/metadata decode, current-frame PNG extraction, and drop-batch
 * world placement (`whiteboard-contract.md` v6 §7.2–7.4).
 */

import { uiClock } from "@comma/ui/clock";
import {
  COLLISION_MARGIN,
  NODE_GAP,
  rectsOverlap,
  type WorldRect,
} from "./engine/schema";

/** Custom MIME type for dragging chat media directly onto the whiteboard. */
export const WHITEBOARD_MEDIA_DRAG_MIME = "application/x-comma-whiteboard-media";

export interface WhiteboardDraggedChatMedia {
  kind: "image" | "video";
  groupId: string;
  conversationId: string;
  messageId: string;
  attachmentIndex: number;
  fileName: string;
  mimeType?: string | undefined;
}

export type WhiteboardDropFileKind =
  | "image"
  | "transcode-image"
  | "video"
  | "unsupported";

const STANDARD_IMAGE_EXT = /\.(png|jpe?g|webp|gif|avif|bmp)$/i;
const APPLE_TRANSCODE_IMAGE_EXT = /\.(heic|heif|tiff?)$/i;
const VIDEO_EXT = /\.(mp4|webm|mov|m4v)$/i;

const STANDARD_IMAGE_MIME = /^image\/(png|jpe?g|webp|gif|avif|bmp)$/i;
const APPLE_TRANSCODE_IMAGE_MIME =
  /^image\/(heic|heif|heic-sequence|heif-sequence|tiff)$/i;
const VIDEO_MIME = /^video\/(mp4|webm|quicktime|x-m4v|m4v)$/i;

/**
 * Classifies a dropped file into standard image, Apple transcode image
 * (`.heic`/`.heif`/`.tif`/`.tiff`), supported video (`.mp4`/`.webm`/`.mov`/`.m4v`),
 * or unsupported.
 */
export function classifyWhiteboardFile(file: {
  name: string;
  type?: string | undefined;
}): WhiteboardDropFileKind {
  const mime = (file.type ?? "").trim();
  const name = (file.name ?? "").trim();

  if (APPLE_TRANSCODE_IMAGE_MIME.test(mime) || APPLE_TRANSCODE_IMAGE_EXT.test(name)) {
    return "transcode-image";
  }
  if (VIDEO_MIME.test(mime) || VIDEO_EXT.test(name)) {
    return "video";
  }
  if (STANDARD_IMAGE_MIME.test(mime) || STANDARD_IMAGE_EXT.test(name)) {
    return "image";
  }
  return "unsupported";
}

export type DetectedImageMime = "image/png" | "image/jpeg" | "image/webp" | "image/gif";

/**
 * Single source of truth for identifying an image's real MIME type from its
 * binary magic bytes (PNG, JPEG, WebP, GIF) so upload names and Content-Types
 * never disagree with the payload header.
 */
export function detectImageMimeFromBytes(bytes: Uint8Array): DetectedImageMime | null {
  if (bytes.byteLength >= 4) {
    // PNG: 89 50 4E 47
    if (
      bytes[0] === 0x89 &&
      bytes[1] === 0x50 &&
      bytes[2] === 0x4e &&
      bytes[3] === 0x47
    ) {
      return "image/png";
    }
    // JPEG: FF D8 FF
    if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
      return "image/jpeg";
    }
    // GIF: GIF8
    if (
      bytes[0] === 0x47 &&
      bytes[1] === 0x49 &&
      bytes[2] === 0x46 &&
      bytes[3] === 0x38
    ) {
      return "image/gif";
    }
  }
  // WebP: RIFF....WEBP
  if (
    bytes.byteLength >= 12 &&
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return "image/webp";
  }
  return null;
}

const IMAGE_MIME_EXT: Record<DetectedImageMime, string> = {
  "image/png": "png",
  "image/jpeg": "jpg",
  "image/webp": "webp",
  "image/gif": "gif",
};

/**
 * Normalizes an upload filename so its extension matches `mime` and empty or
 * extensionless clipboard filenames (e.g. `""`, `"image"`) receive a valid name.
 */
export function normalizeImageUploadName(rawName: string, mime: string): string {
  const normalizedMime = mime.trim().toLowerCase();
  const ext =
    normalizedMime in IMAGE_MIME_EXT
      ? IMAGE_MIME_EXT[normalizedMime as DetectedImageMime]
      : "png";
  const cleaned = rawName
    .trim()
    .replace(/[\\/:*?"<>|]+/g, "_")
    .replace(/\.[a-z0-9]{1,8}$/i, "")
    .trim();
  const base = cleaned || "image";
  return `${base}.${ext}`;
}

/**
 * Detects an image Blob's real MIME type from its leading magic bytes, falling
 * back to `fallback` (or `blob.type` / `"image/png"`) only when unrecognized.
 */
export async function detectBlobImageMime(
  blob: Blob,
  fallback?: string
): Promise<string> {
  try {
    const header = new Uint8Array(await blob.slice(0, 16).arrayBuffer());
    const detected = detectImageMimeFromBytes(header);
    if (detected) return detected;
  } catch {
    /* Fall back to declared MIME on synthetic/unreadable test blobs. */
  }
  const declared = (fallback || blob.type || "").trim().toLowerCase();
  if (declared.startsWith("image/")) return declared;
  return "image/png";
}

/** PNGs larger than 1.5 MB (e.g. macOS Retina screenshots) are candidates for lossless-grade WebP compression. */
export const RETINA_PNG_COMPRESS_THRESHOLD_BYTES = 1_500_000;
const RETINA_PNG_COMPRESS_MAX_RATIO = 0.65;

/**
 * Compresses large (>1.5 MB) PNG images to WebP (quality 0.92, preserving alpha
 * and sharp text). Adopts the WebP output ONLY when the browser truly emits
 * `image/webp` and shrinks payload size by at least 35% (`< size * 0.65`).
 * Otherwise returns the original bytes untouched.
 */
export async function maybeCompressRetinaPng(
  blob: Blob,
  mime: string,
  encodeWebpOverride?: (blob: Blob) => Promise<Blob | null>
): Promise<{ blob: Blob; mime: string }> {
  if (mime !== "image/png" || blob.size <= RETINA_PNG_COMPRESS_THRESHOLD_BYTES) {
    return { blob, mime };
  }
  try {
    let encoded: Blob | null = null;
    if (encodeWebpOverride) {
      encoded = await encodeWebpOverride(blob);
    } else if (typeof createImageBitmap === "function") {
      const bitmap = await createImageBitmap(blob);
      try {
        if (typeof OffscreenCanvas !== "undefined") {
          const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
          const ctx = canvas.getContext("2d");
          if (ctx) {
            ctx.drawImage(bitmap, 0, 0);
            encoded = await canvas.convertToBlob({ type: "image/webp", quality: 0.92 });
          }
        } else if (typeof document !== "undefined") {
          const canvas = document.createElement("canvas");
          canvas.width = bitmap.width;
          canvas.height = bitmap.height;
          const ctx = canvas.getContext("2d");
          if (
            ctx &&
            typeof canvas.toBlob === "function" &&
            canvas.width > 0 &&
            canvas.height > 0
          ) {
            ctx.drawImage(bitmap, 0, 0);
            encoded = await new Promise<Blob | null>((resolve) =>
              canvas.toBlob((out) => resolve(out), "image/webp", 0.92)
            );
          }
        }
      } finally {
        bitmap.close();
      }
    }
    if (
      encoded &&
      encoded.type === "image/webp" &&
      encoded.size > 0 &&
      encoded.size < blob.size * RETINA_PNG_COMPRESS_MAX_RATIO
    ) {
      return { blob: encoded, mime: "image/webp" };
    }
  } catch {
    /* Fall back cleanly to original PNG bytes. */
  }
  return { blob, mime };
}

/** Computes lowercase hex SHA-256 of `bytes`, or `null` when SubtleCrypto is unavailable. */
export async function sha256Hex(bytes: Uint8Array): Promise<string | null> {
  const subtle = globalThis.crypto?.subtle;
  if (!subtle) return null;
  try {
    const copy = new Uint8Array(bytes.byteLength);
    copy.set(bytes);
    const digest = await subtle.digest("SHA-256", copy.buffer);
    const view = new Uint8Array(digest);
    let hex = "";
    for (let i = 0; i < view.length; i += 1) {
      hex += view[i]!.toString(16).padStart(2, "0");
    }
    return hex;
  } catch {
    return null;
  }
}

const SESSION_UPLOAD_CACHE_MAX = 256;

/** Bounded 256-entry LRU cache mapping scoped content hashes to uploaded `/uploads/...` paths. */
export class SessionUploadHashCache {
  private readonly entries = new Map<string, string>();
  private readonly maxEntries: number;

  constructor(maxEntries = SESSION_UPLOAD_CACHE_MAX) {
    this.maxEntries = maxEntries;
  }

  get(key: string): string | undefined {
    const hit = this.entries.get(key);
    if (hit === undefined) return undefined;
    // Refresh LRU recency
    this.entries.delete(key);
    this.entries.set(key, hit);
    return hit;
  }

  set(key: string, path: string): void {
    if (!key || !path) return;
    if (this.entries.has(key)) this.entries.delete(key);
    this.entries.set(key, path);
    if (this.entries.size > this.maxEntries) {
      const oldest = this.entries.keys().next().value;
      if (oldest !== undefined) this.entries.delete(oldest);
    }
  }

  clear(): void {
    this.entries.clear();
  }
}

export const whiteboardSessionUploadCache = new SessionUploadHashCache();

export function inferVideoMimeType(fileName: string, mimeType?: string): string {
  const trimmed = (mimeType ?? "").trim();
  if (VIDEO_MIME.test(trimmed)) return trimmed;
  const lower = fileName.toLowerCase();
  if (lower.endsWith(".mov")) return "video/quicktime";
  if (lower.endsWith(".m4v")) return "video/x-m4v";
  if (lower.endsWith(".webm")) return "video/webm";
  return "video/mp4";
}

export function parseDraggedChatMedia(
  dataTransfer: DataTransfer | null | undefined
): WhiteboardDraggedChatMedia | null {
  if (!dataTransfer) return null;
  try {
    const raw = dataTransfer.getData(WHITEBOARD_MEDIA_DRAG_MIME);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<WhiteboardDraggedChatMedia>;
    if (
      (parsed.kind !== "image" && parsed.kind !== "video") ||
      typeof parsed.groupId !== "string" ||
      !parsed.groupId ||
      typeof parsed.conversationId !== "string" ||
      !parsed.conversationId ||
      typeof parsed.messageId !== "string" ||
      !parsed.messageId ||
      typeof parsed.attachmentIndex !== "number" ||
      !Number.isInteger(parsed.attachmentIndex) ||
      parsed.attachmentIndex < 0
    ) {
      return null;
    }
    return {
      kind: parsed.kind,
      groupId: parsed.groupId,
      conversationId: parsed.conversationId,
      messageId: parsed.messageId,
      attachmentIndex: parsed.attachmentIndex,
      fileName: typeof parsed.fileName === "string" ? parsed.fileName : "media",
      mimeType: typeof parsed.mimeType === "string" ? parsed.mimeType : undefined,
    };
  } catch {
    return null;
  }
}

export function hasWhiteboardDropPayload(
  dataTransfer: DataTransfer | null | undefined
): boolean {
  if (!dataTransfer) return false;
  const types = [...(dataTransfer.types ?? [])];
  return types.includes("Files") || types.includes(WHITEBOARD_MEDIA_DRAG_MIME);
}

export interface DecodedVideoInfo {
  width: number;
  height: number;
  durationMs: number;
  posterBlob: Blob | null;
}

/**
 * Reads dimensions, duration, and a best-effort first-frame PNG poster from an
 * already-loaded `<video>` element with zero network I/O. Returns metadata as
 * soon as `readyState >= 1` (`HAVE_METADATA`), and captures a canvas poster
 * frame when `readyState >= 2` (`HAVE_CURRENT_DATA`).
 */
export async function captureLoadedVideoSnapshot(
  videoEl: HTMLVideoElement
): Promise<DecodedVideoInfo | null> {
  if (
    videoEl.readyState < 1 ||
    !(videoEl.videoWidth > 0) ||
    !(videoEl.videoHeight > 0)
  ) {
    return null;
  }

  const width = Math.max(1, Math.round(videoEl.videoWidth));
  const height = Math.max(1, Math.round(videoEl.videoHeight));
  const durationMs =
    Number.isFinite(videoEl.duration) && videoEl.duration > 0
      ? Math.round(videoEl.duration * 1000)
      : 0;

  let posterBlob: Blob | null = null;
  if (videoEl.readyState >= 2 && typeof document !== "undefined") {
    try {
      const canvas = document.createElement("canvas");
      canvas.width = width;
      canvas.height = height;
      const ctx = canvas.getContext("2d");
      if (ctx && typeof canvas.toBlob === "function") {
        ctx.drawImage(videoEl, 0, 0, width, height);
        posterBlob = await new Promise<Blob | null>((resolve) => {
          try {
            canvas.toBlob(
              (out) => resolve(out && out.size > 0 ? out : null),
              "image/png"
            );
          } catch {
            resolve(null);
          }
        });
      }
    } catch {
      posterBlob = null;
    }
  }

  return { width, height, durationMs, posterBlob };
}

/**
 * Decodes a video Blob's natural dimensions, duration, and first-frame PNG
 * poster using an offscreen `<video>` element.
 */
export async function decodeVideoMetadataAndPoster(
  blob: Blob
): Promise<DecodedVideoInfo> {
  if (
    typeof document === "undefined" ||
    typeof URL === "undefined" ||
    typeof URL.createObjectURL !== "function"
  ) {
    return { width: 1280, height: 720, durationMs: 0, posterBlob: null };
  }

  const url = URL.createObjectURL(blob);
  const video = document.createElement("video");
  if (
    typeof video.canPlayType === "function" &&
    !video.canPlayType("video/mp4") &&
    !video.canPlayType("video/webm")
  ) {
    URL.revokeObjectURL(url);
    return { width: 1280, height: 720, durationMs: 0, posterBlob: null };
  }
  video.muted = true;
  video.playsInline = true;
  video.preload = "auto";
  video.src = url;

  try {
    await new Promise<void>((resolve, reject) => {
      const cancelTimeout = uiClock.after(15_000, () => {
        cleanup();
        reject(new Error("Video metadata timeout"));
      });
      const onLoaded = () => {
        cleanup();
        resolve();
      };
      const onError = () => {
        cleanup();
        reject(new Error("Video decode error"));
      };
      const cleanup = () => {
        cancelTimeout();
        video.removeEventListener("loadeddata", onLoaded);
        video.removeEventListener("loadedmetadata", onMeta);
        video.removeEventListener("error", onError);
      };
      const onMeta = () => {
        if (video.readyState >= 2) {
          onLoaded();
        }
      };
      video.addEventListener("loadeddata", onLoaded, { once: true });
      video.addEventListener("loadedmetadata", onMeta, { once: true });
      video.addEventListener("error", onError, { once: true });
      video.load();
    });

    const width = Math.max(1, video.videoWidth || 1280);
    const height = Math.max(1, video.videoHeight || 720);
    const durationMs =
      Number.isFinite(video.duration) && video.duration > 0
        ? Math.round(video.duration * 1000)
        : 0;

    let posterBlob: Blob | null = null;
    try {
      const extracted = await extractVideoFramePng(video);
      posterBlob = extracted.blob;
    } catch {
      posterBlob = null;
    }
    return { width, height, durationMs, posterBlob };
  } finally {
    video.pause();
    video.removeAttribute("src");
    video.load();
    URL.revokeObjectURL(url);
  }
}

export interface ExtractedVideoFrame {
  blob: Blob;
  bytes: Uint8Array;
  width: number;
  height: number;
}

/**
 * Captures the exact current frame of an `<video>` element to a PNG Blob.
 */
export async function extractVideoFramePng(
  video: HTMLVideoElement
): Promise<ExtractedVideoFrame> {
  const width = Math.max(1, Math.round(video.videoWidth || video.clientWidth || 1280));
  const height = Math.max(
    1,
    Math.round(video.videoHeight || video.clientHeight || 720)
  );
  const canvas = document.createElement("canvas");
  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext("2d");
  if (!ctx) {
    throw new Error("2D canvas unavailable for frame extraction");
  }
  ctx.drawImage(video, 0, 0, width, height);
  const blob = await new Promise<Blob>((resolve, reject) => {
    canvas.toBlob((out) => {
      if (out) resolve(out);
      else reject(new Error("Failed to encode video frame PNG"));
    }, "image/png");
  });
  const bytes = new Uint8Array(await blob.arrayBuffer());
  return { blob, bytes, width, height };
}

/** Latest seek target per element, kept while its decoder is still seeking. */
const PENDING_SEEK_S = new WeakMap<HTMLVideoElement, number>();

function flushPendingSeek(this: HTMLVideoElement): void {
  const target = PENDING_SEEK_S.get(this);
  PENDING_SEEK_S.delete(this);
  if (target !== undefined && Math.abs(this.currentTime - target) > 0.0005) {
    seekVideoCoalesced(this, target * 1000);
  }
}

/**
 * Seeks to `ms`, at most one seek in flight: while the decoder seeks, only the
 * latest target is kept and applied on `seeked`, so a 240Hz scrub never floods
 * the decoder and the last position always lands.
 */
export function seekVideoCoalesced(video: HTMLVideoElement, ms: number): void {
  const target = Number.isFinite(ms) ? Math.max(0, ms) / 1000 : 0;
  if (video.seeking) {
    if (!PENDING_SEEK_S.has(video)) {
      video.addEventListener("seeked", flushPendingSeek, { once: true });
    }
    PENDING_SEEK_S.set(video, target);
    return;
  }
  video.currentTime = target;
}

function waitVideoEvent(
  video: HTMLVideoElement,
  event: "loadeddata" | "seeked",
  timeoutMs: number
): Promise<boolean> {
  return new Promise((resolve) => {
    const done = (ok: boolean) => {
      cancel();
      video.removeEventListener(event, onEvent);
      video.removeEventListener("error", onError);
      resolve(ok);
    };
    const onEvent = () => done(true);
    const onError = () => done(false);
    const cancel = uiClock.after(timeoutMs, () => done(false));
    video.addEventListener(event, onEvent, { once: true });
    video.addEventListener("error", onError, { once: true });
  });
}

/**
 * Brings `video` to the decoded frame at `ms`. False when the element cannot
 * decode here or does not get there in time.
 */
export async function settleVideoFrameAt(
  video: HTMLVideoElement,
  ms: number,
  timeoutMs = 3000
): Promise<boolean> {
  if (video.error) return false;
  if (video.readyState < 2) {
    const decodable =
      typeof video.canPlayType !== "function" ||
      video.canPlayType("video/mp4") !== "" ||
      video.canPlayType("video/webm") !== "";
    if (!decodable || !(await waitVideoEvent(video, "loadeddata", timeoutMs))) {
      return false;
    }
  }
  const target = Math.max(0, ms) / 1000;
  if (video.seeking || Math.abs(video.currentTime - target) > 0.0005) {
    const seeked = waitVideoEvent(video, "seeked", timeoutMs);
    PENDING_SEEK_S.delete(video);
    video.currentTime = target;
    if (!(await seeked)) return false;
  }
  return video.readyState >= 2;
}

const FILMSTRIP_CACHE = new Map<string, string[]>();
const MAX_FILMSTRIP_CACHE = 24;

/**
 * Samples `frameCount` (default 8) evenly spaced JPEG thumbnail data URLs from
 * a video Blob or `<video>` element, caching by `cacheKey` so dragging Trim
 * handles never re-decodes frames.
 */
export async function sampleVideoFilmstrip(
  source: Blob | HTMLVideoElement,
  frameCount = 8,
  cacheKey?: string
): Promise<string[]> {
  if (cacheKey && FILMSTRIP_CACHE.has(cacheKey)) {
    return FILMSTRIP_CACHE.get(cacheKey)!;
  }
  if (
    typeof document === "undefined" ||
    typeof URL === "undefined" ||
    typeof URL.createObjectURL !== "function"
  ) {
    return [];
  }

  const ownsElement = source instanceof Blob;
  const objectUrl = ownsElement ? URL.createObjectURL(source) : null;
  const video = ownsElement ? document.createElement("video") : source;
  if (ownsElement && objectUrl) {
    if (
      typeof video.canPlayType === "function" &&
      !video.canPlayType("video/mp4") &&
      !video.canPlayType("video/webm")
    ) {
      URL.revokeObjectURL(objectUrl);
      return [];
    }
    video.muted = true;
    video.playsInline = true;
    video.preload = "auto";
    video.src = objectUrl;
  }

  try {
    if (ownsElement) {
      await new Promise<void>((resolve, reject) => {
        const cancel = uiClock.after(10_000, () => {
          cleanup();
          reject(new Error("Filmstrip metadata timeout"));
        });
        const onReady = () => {
          cleanup();
          resolve();
        };
        const onErr = () => {
          cleanup();
          reject(new Error("Filmstrip video load error"));
        };
        const cleanup = () => {
          cancel();
          video.removeEventListener("loadeddata", onReady);
          video.removeEventListener("error", onErr);
        };
        if (video.readyState >= 2) {
          onReady();
          return;
        }
        video.addEventListener("loadeddata", onReady, { once: true });
        video.addEventListener("error", onErr, { once: true });
        video.load();
      });
    }

    const duration =
      Number.isFinite(video.duration) && video.duration > 0 ? video.duration : 0;
    if (duration <= 0 || video.readyState < 2) return [];

    const canvas = document.createElement("canvas");
    canvas.width = 160;
    canvas.height = 90;
    const ctx = canvas.getContext("2d");
    if (!ctx) return [];

    const savedTime = video.currentTime;
    const count = Math.max(1, Math.min(16, Math.round(frameCount)));
    const frames: string[] = [];

    for (let i = 0; i < count; i += 1) {
      const targetSec = Math.min(
        Math.max(0, ((i + 0.5) / count) * duration),
        Math.max(0, duration - 0.02)
      );
      await new Promise<void>((resolve) => {
        const cancel = uiClock.after(1500, () => {
          video.removeEventListener("seeked", onSeeked);
          resolve();
        });
        const onSeeked = () => {
          cancel();
          resolve();
        };
        video.addEventListener("seeked", onSeeked, { once: true });
        video.currentTime = targetSec;
      });
      ctx.drawImage(video, 0, 0, canvas.width, canvas.height);
      try {
        frames.push(canvas.toDataURL("image/jpeg", 0.72));
      } catch {
        break;
      }
    }

    if (!ownsElement) {
      video.currentTime = savedTime;
    }

    if (cacheKey && frames.length > 0) {
      if (FILMSTRIP_CACHE.size >= MAX_FILMSTRIP_CACHE) {
        const oldest = FILMSTRIP_CACHE.keys().next().value;
        if (oldest !== undefined) FILMSTRIP_CACHE.delete(oldest);
      }
      FILMSTRIP_CACHE.set(cacheKey, frames);
    }
    return frames;
  } catch {
    return [];
  } finally {
    if (ownsElement && objectUrl) {
      video.pause();
      video.removeAttribute("src");
      video.load();
      URL.revokeObjectURL(objectUrl);
    }
  }
}

/**
 * Computes collision-free world positions for a batch of dropped files centered
 * at `cursorWorld`, stepping horizontally with `NODE_GAP = 32` and wrapping
 * rows past `max(avgW, 240) * 3.5`.
 */
export function placeDroppedBatch(
  cursorWorld: { x: number; y: number },
  sizes: readonly { w: number; h: number }[],
  existing: readonly WorldRect[]
): { x: number; y: number }[] {
  if (sizes.length === 0) return [];
  const occupied: WorldRect[] = [...existing];
  const avgW = sizes.reduce((sum, s) => sum + s.w, 0) / Math.max(1, sizes.length);
  const maxRowWidth = Math.max(avgW, 240) * 3.5;

  const first = sizes[0]!;
  const rowOriginX = Math.round(cursorWorld.x - first.w * 0.5);
  let curX = rowOriginX;
  let curY = Math.round(cursorWorld.y - first.h * 0.5);
  let rowBottom = curY;

  const results: { x: number; y: number }[] = [];

  for (const size of sizes) {
    if (curX > rowOriginX && curX + size.w - rowOriginX > maxRowWidth) {
      curX = rowOriginX;
      curY = rowBottom + NODE_GAP;
    }

    let x = curX;
    let y = curY;
    for (let guard = 0; guard < 128; guard += 1) {
      const cand: WorldRect = { x, y, w: size.w, h: size.h };
      let maxBlockerRight = -Infinity;
      let maxBlockerBottom = -Infinity;
      let collided = false;
      for (const occ of occupied) {
        if (rectsOverlap(cand, occ, COLLISION_MARGIN)) {
          collided = true;
          if (occ.x + occ.w > maxBlockerRight) maxBlockerRight = occ.x + occ.w;
          if (occ.y + occ.h > maxBlockerBottom) maxBlockerBottom = occ.y + occ.h;
        }
      }
      if (!collided) break;
      const nextX = maxBlockerRight + NODE_GAP;
      if (nextX + size.w - rowOriginX <= maxRowWidth) {
        x = nextX;
      } else {
        x = rowOriginX;
        y = Math.max(y + size.h, maxBlockerBottom) + NODE_GAP;
      }
    }

    occupied.push({ x, y, w: size.w, h: size.h });
    results.push({ x, y });
    curX = x + size.w + NODE_GAP;
    rowBottom = Math.max(rowBottom, y + size.h);
  }

  return results;
}
