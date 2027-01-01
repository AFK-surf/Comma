import {
  isImageAttachment,
  MAX_ATTACHMENT_BYTES,
  type AttachmentUploadInput,
} from "@comma/core/chat";

/** What the server reads back as an image (`Comma.GroupFiles`). */
const MAX_IMAGE_EDGE = 4_096;
const MAX_IMAGE_PIXELS = 16_777_216;
export const PNG_COMPACT_MIN_BYTES = 1_000_000;
export const JPEG_COMPACT_MIN_BYTES = 1_500_000;
const LOSSY_QUALITY = 0.82;
const LOSSY_SCALES = [1, 0.75, 0.5, 0.35, 0.25] as const;
const EXTENSIONS: Record<string, string> = {
  "image/jpeg": ".jpg",
  "image/png": ".png",
  "image/webp": ".webp",
};

const PNG_SIGNATURE = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] as const;
const APNG_HEAD_BYTES = 65_536;
const FIT_CACHE_MAX_ENTRIES = 16;
const FIT_CACHE_MAX_BYTES = 16_000_000;

type FitCachedResult = { ext: string; blob: Blob } | "unchanged";

const fitCacheByBlob = new WeakMap<Blob, Promise<FitCachedResult>>();
const fitCacheByDigest = new Map<string, FitCachedResult>();
let fitCacheBytes = 0;

function fitCacheSizeOf(entry: FitCachedResult): number {
  return entry === "unchanged" ? 0 : entry.blob.size;
}

function putFitCacheByDigest(key: string, entry: FitCachedResult): void {
  const bytes = fitCacheSizeOf(entry);
  if (bytes > FIT_CACHE_MAX_BYTES) return;
  const prev = fitCacheByDigest.get(key);
  if (prev !== undefined) {
    fitCacheBytes -= fitCacheSizeOf(prev);
    fitCacheByDigest.delete(key);
  }
  while (
    fitCacheByDigest.size >= FIT_CACHE_MAX_ENTRIES ||
    fitCacheBytes + bytes > FIT_CACHE_MAX_BYTES
  ) {
    const oldest = fitCacheByDigest.entries().next().value;
    if (!oldest) break;
    fitCacheBytes -= fitCacheSizeOf(oldest[1]);
    fitCacheByDigest.delete(oldest[0]);
  }
  fitCacheByDigest.set(key, entry);
  fitCacheBytes += bytes;
}

// 8-byte-unrolled full-byte 128-bit digest for bounded fitImageAttachment memoization.
function digestImageBytes(bytes: Uint8Array): string {
  let h1 = 0x811c9dc5;
  let h2 = 0x9e3779b9;
  let h3 = 0x243f6a88;
  let h4 = 0xb7e15162;
  const len = bytes.length;
  let i = 0;
  for (; i + 7 < len; i += 8) {
    const w0 =
      (bytes[i]! |
        (bytes[i + 1]! << 8) |
        (bytes[i + 2]! << 16) |
        (bytes[i + 3]! << 24)) >>>
      0;
    const w1 =
      (bytes[i + 4]! |
        (bytes[i + 5]! << 8) |
        (bytes[i + 6]! << 16) |
        (bytes[i + 7]! << 24)) >>>
      0;
    h1 = Math.imul(h1 ^ w0, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ w1, 0x85ebca6b) >>> 0;
    h3 = Math.imul(h3 ^ (w0 + i), 0xc2b2ae35) >>> 0;
    h4 = Math.imul(h4 ^ (w1 + i), 0x27d4eb2f) >>> 0;
  }
  for (; i < len; i++) {
    const b = bytes[i]!;
    h1 = Math.imul(h1 ^ b, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ ((b + i * 31) & 0xff), 0x85ebca6b) >>> 0;
  }
  h1 = (h1 ^ len) >>> 0;
  h2 = (h2 ^ Math.imul(len, 0x9e3779b1)) >>> 0;
  return (
    h1.toString(16).padStart(8, "0") +
    h2.toString(16).padStart(8, "0") +
    h3.toString(16).padStart(8, "0") +
    h4.toString(16).padStart(8, "0")
  );
}

function applyCachedFit(
  file: AttachmentUploadInput,
  cached: FitCachedResult
): AttachmentUploadInput {
  if (cached === "unchanged") return file;
  const name = file.name.replace(/\.[^.]*$/, cached.ext);
  return {
    data: new File([cached.blob], name, { type: cached.blob.type }),
    name,
    size: cached.blob.size,
  };
}

function scanPngChunks(bytes: Uint8Array): "animated" | "static" | "incomplete" {
  if (bytes.length < 8) return "static";
  for (let i = 0; i < 8; i++) {
    if (bytes[i] !== PNG_SIGNATURE[i]) return "static";
  }
  let pos = 8;
  while (pos + 12 <= bytes.length) {
    const len =
      bytes[pos]! * 0x1000000 +
      ((bytes[pos + 1]! << 16) | (bytes[pos + 2]! << 8) | bytes[pos + 3]!);
    const t0 = bytes[pos + 4];
    const t1 = bytes[pos + 5];
    const t2 = bytes[pos + 6];
    const t3 = bytes[pos + 7];
    // "acTL"
    if (t0 === 0x61 && t1 === 0x63 && t2 === 0x54 && t3 === 0x4c) {
      return "animated";
    }
    // "IDAT" or "IEND"
    if (
      (t0 === 0x49 && t1 === 0x44 && t2 === 0x41 && t3 === 0x54) ||
      (t0 === 0x49 && t1 === 0x45 && t2 === 0x4e && t3 === 0x44)
    ) {
      return "static";
    }
    if (len < 0 || pos + 12 + len > bytes.length) return "incomplete";
    pos += 12 + len;
  }
  return "incomplete";
}

/**
 * Whether `bytes` is an animated PNG (APNG): valid PNG signature with an `acTL` chunk before
 * `IDAT`. Multi-frame APNGs stay untouched like GIFs so frames are never flattened to a static JPEG.
 */
export function isAnimatedPng(bytes: Uint8Array): boolean {
  return scanPngChunks(bytes) === "animated";
}

async function isAnimatedPngBlob(data: Blob): Promise<boolean> {
  const headSlice =
    typeof data.slice === "function" ? data.slice(0, APNG_HEAD_BYTES) : data;
  if (typeof headSlice.arrayBuffer !== "function") return false;
  const head = new Uint8Array(await headSlice.arrayBuffer());
  const verdict = scanPngChunks(head);
  if (verdict === "animated") return true;
  if (verdict === "static") return false;
  if (typeof data.arrayBuffer === "function" && data.size > head.length) {
    return isAnimatedPng(new Uint8Array(await data.arrayBuffer()));
  }
  return false;
}

function draw(bitmap: ImageBitmap, scale: number) {
  const width = Math.max(1, Math.floor(bitmap.width * scale));
  const height = Math.max(1, Math.floor(bitmap.height * scale));
  const canvas = new OffscreenCanvas(width, height);
  const context = canvas.getContext("2d");
  if (!context) throw new Error("No 2D canvas.");
  context.drawImage(bitmap, 0, 0, width, height);
  return { canvas, context, height, width };
}

function isOpaque(
  context: OffscreenCanvasRenderingContext2D,
  width: number,
  height: number
) {
  const pixels = context.getImageData(0, 0, width, height).data;
  for (let alpha = 3; alpha < pixels.length; alpha += 4) {
    if (pixels[alpha] !== 255) return false;
  }
  return true;
}

const fits = (blob: Blob) => blob.size <= MAX_ATTACHMENT_BYTES;

/**
 * The image as small as it needs to be: a PNG stays one when that fits (compacted to JPEG
 * when opaque, over `PNG_COMPACT_MIN_BYTES`, and JPEG cuts size at least 2x); otherwise
 * JPEG, or WebP to keep transparency, smaller at each step.
 */
async function encodeToFit(bitmap: ImageBitmap, fit: number, isPng: boolean) {
  const { canvas, context, height, width } = draw(bitmap, fit);
  let opaque: boolean | undefined;
  const checkOpaque = () => {
    if (opaque === undefined) opaque = isOpaque(context, width, height);
    return opaque;
  };
  if (isPng) {
    const png = await canvas.convertToBlob({ type: "image/png" });
    if (fits(png)) {
      if (png.size > PNG_COMPACT_MIN_BYTES && checkOpaque()) {
        const jpeg = await canvas.convertToBlob({
          quality: LOSSY_QUALITY,
          type: "image/jpeg",
        });
        if (fits(jpeg) && jpeg.size > 0 && jpeg.size * 2 <= png.size) return jpeg;
      }
      return png;
    }
  }
  const type = checkOpaque() ? "image/jpeg" : "image/webp";
  for (const scale of LOSSY_SCALES) {
    const blob = await draw(bitmap, fit * scale).canvas.convertToBlob({
      quality: LOSSY_QUALITY,
      type,
    });
    if (fits(blob)) return blob;
  }
  return undefined;
}

/**
 * An image the server would refuse or could not read back, made to fit; oversized opaque
 * PNGs (>1.0 MB) and JPEGs (>1.5 MB) are also compacted to JPEG when that cuts size at
 * least 2x. Any other file, and an image this window cannot decode or shrink, stays as it
 * is. A GIF stays as it is because a canvas keeps only its first frame.
 */
export async function fitImageAttachment(
  file: AttachmentUploadInput
): Promise<AttachmentUploadInput> {
  if (!isImageAttachment(file.name) || /\.gif$/i.test(file.name)) return file;
  const extMatch = /\.[^.]*$/.exec(file.name);
  const extKey = (extMatch?.[0] ?? "").toLowerCase();
  const byBlob = fitCacheByBlob.get(file.data);
  if (byBlob) {
    try {
      return applyCachedFit(file, await byBlob);
    } catch {
      fitCacheByBlob.delete(file.data);
    }
  }
  let digestKey: string | undefined;
  if (
    file.size > PNG_COMPACT_MIN_BYTES &&
    typeof file.data.arrayBuffer === "function" &&
    file.data.size === file.size &&
    file.data.size > 0
  ) {
    try {
      const rawBytes = new Uint8Array(await file.data.arrayBuffer());
      if (rawBytes.length === file.size) {
        digestKey = `${extKey}\0${file.size}\0${digestImageBytes(rawBytes)}`;
        const hit = fitCacheByDigest.get(digestKey);
        if (hit !== undefined) return applyCachedFit(file, hit);
      }
    } catch {
      // Proceed without digest cache if Blob read fails.
    }
  }
  const work = (async (): Promise<FitCachedResult> => {
    const isPng = /\.png$/i.test(file.name);
    if (isPng && (await isAnimatedPngBlob(file.data))) return "unchanged";
    const bitmap = await createImageBitmap(file.data);
    try {
      const fit = Math.min(
        1,
        MAX_IMAGE_EDGE / Math.max(bitmap.width, bitmap.height),
        Math.sqrt(MAX_IMAGE_PIXELS / (bitmap.width * bitmap.height))
      );
      const isJpeg = /\.jpe?g$/i.test(file.name);
      if (fit === 1 && file.size <= MAX_ATTACHMENT_BYTES) {
        const compactMin = isPng
          ? PNG_COMPACT_MIN_BYTES
          : isJpeg
            ? JPEG_COMPACT_MIN_BYTES
            : MAX_ATTACHMENT_BYTES;
        if (file.size <= compactMin) return "unchanged";
        const { canvas, context, height, width } = draw(bitmap, 1);
        if (!isOpaque(context, width, height)) return "unchanged";
        const blob = await canvas.convertToBlob({
          quality: LOSSY_QUALITY,
          type: "image/jpeg",
        });
        if (!fits(blob) || blob.size <= 0 || blob.size * 2 > file.size)
          return "unchanged";
        return { ext: EXTENSIONS[blob.type] ?? "", blob };
      }
      const blob = await encodeToFit(bitmap, fit, isPng);
      if (!blob) return "unchanged";
      return { ext: EXTENSIONS[blob.type] ?? "", blob };
    } finally {
      bitmap.close();
    }
  })();
  fitCacheByBlob.set(file.data, work);
  try {
    const result = await work;
    if (digestKey !== undefined) putFitCacheByDigest(digestKey, result);
    return applyCachedFit(file, result);
  } catch {
    fitCacheByBlob.delete(file.data);
    return file;
  }
}
