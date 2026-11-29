import { execFile } from "node:child_process";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chatAttachmentUploadMaxBytes } from "@comma/chat-contract";
import type { AttachmentUploadInput } from "../chat/runtime.ts";

/**
 * macOS ships ImageIO's HEIC decoder behind `sips`; neither Chromium nor
 * nativeImage decodes the format, and the agent runtime only reads
 * PNG/JPEG/GIF/WebP. Re-encoding at intake means the server, the model, the
 * web client, and every preview path see a plain JPEG.
 */
const SIPS_PATH = "/usr/bin/sips";
const SIPS_TIMEOUT_MS = 30_000;
const JPEG_QUALITY = "90";
/**
 * A 48-megapixel still re-encodes past the upload bound at source
 * resolution. That one is sent at this longest edge instead: a model reads
 * nothing more from the extra pixels, and the preview renders at most 4096px.
 */
const OVERSIZED_LONGEST_EDGE = "4096";
/** Matches the server's `Comma.GroupFiles` image readback bounds (48 MP). */
const SERVER_MAX_IMAGE_EDGE = 8_192;
const SERVER_MAX_IMAGE_PIXELS = 50_331_648;
const JPEG_HEADER_SCAN_MAX_BYTES = 1_048_576;

export type RunImageTool = (
  command: string,
  args: readonly string[],
  options: { signal: AbortSignal; timeout: number }
) => Promise<void>;

const runImageTool: RunImageTool = (command, args, options) =>
  new Promise((resolve, reject) => {
    execFile(command, [...args], options, (error) => {
      if (error) reject(error);
      else resolve();
    });
  });

/** Re-encodes an image file the runtime cannot read (HEIC/HEIF) into a JPEG. */
export type ImageFileTranscoder = (
  file: AttachmentUploadInput,
  signal: AbortSignal
) => Promise<AttachmentUploadInput>;

export function createDarwinImageTranscoder({
  platform = process.platform,
  run = runImageTool,
  tempRoot = tmpdir(),
}: {
  platform?: NodeJS.Platform;
  run?: RunImageTool;
  tempRoot?: string;
} = {}): ImageFileTranscoder | undefined {
  if (platform !== "darwin") return undefined;

  return async (file: AttachmentUploadInput, signal: AbortSignal) => {
    const workDir = await mkdtemp(join(tempRoot, "comma-image-transcode-"));
    try {
      const source = join(workDir, "source");
      const encoded = join(workDir, "encoded.jpg");
      await writeFile(source, new Uint8Array(await file.data.arrayBuffer()), {
        mode: 0o600,
      });
      const encode = (resample: readonly string[]) =>
        run(
          SIPS_PATH,
          [
            "-s",
            "format",
            "jpeg",
            "-s",
            "formatOptions",
            JPEG_QUALITY,
            ...resample,
            source,
            "--out",
            encoded,
          ],
          { signal, timeout: SIPS_TIMEOUT_MS }
        );
      await encode([]);
      let bytes = await readFile(encoded);
      if (
        bytes.byteLength > chatAttachmentUploadMaxBytes ||
        exceedsServerImageDimensions(bytes)
      ) {
        await encode(["-Z", OVERSIZED_LONGEST_EDGE]);
        bytes = await readFile(encoded);
      }
      if (bytes.byteLength === 0 || bytes.byteLength > chatAttachmentUploadMaxBytes) {
        throw new Error("Transcoded image is outside the upload bound.");
      }
      return {
        data: new Blob([new Uint8Array(bytes)], { type: "image/jpeg" }),
        name: jpegName(file.name),
        size: bytes.byteLength,
      };
    } finally {
      await rm(workDir, { force: true, recursive: true });
    }
  };
}

function jpegName(name: string) {
  const dot = name.lastIndexOf(".");
  return `${dot > 0 ? name.slice(0, dot) : name}.jpg`;
}

function exceedsServerImageDimensions(bytes: Uint8Array): boolean {
  const size = jpegDimensions(bytes);
  if (!size) return false;
  return (
    size.width > SERVER_MAX_IMAGE_EDGE ||
    size.height > SERVER_MAX_IMAGE_EDGE ||
    size.width * size.height > SERVER_MAX_IMAGE_PIXELS
  );
}

function jpegDimensions(
  bytes: Uint8Array
): { width: number; height: number } | undefined {
  if (bytes.byteLength < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8) return undefined;
  const limit = Math.min(bytes.byteLength, JPEG_HEADER_SCAN_MAX_BYTES);
  let offset = 2;
  while (offset < limit) {
    if (bytes[offset] !== 0xff) return undefined;
    while (offset < limit && bytes[offset] === 0xff) offset += 1;
    if (offset >= limit) return undefined;
    const marker = bytes[offset++]!;
    if (marker === 0x00 || marker === 0xd9 || marker === 0xda) return undefined;
    if (marker === 0xd8 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) {
      continue;
    }
    if (offset + 2 > limit) return undefined;
    const length = (bytes[offset]! << 8) | bytes[offset + 1]!;
    if (length < 2 || offset + length > limit) return undefined;
    const isSof =
      marker >= 0xc0 &&
      marker <= 0xcf &&
      marker !== 0xc4 &&
      marker !== 0xc8 &&
      marker !== 0xcc;
    if (isSof) {
      if (length < 7) return undefined;
      const height = (bytes[offset + 3]! << 8) | bytes[offset + 4]!;
      const width = (bytes[offset + 5]! << 8) | bytes[offset + 6]!;
      return width > 0 && height > 0 ? { width, height } : undefined;
    }
    offset += length;
  }
  return undefined;
}
