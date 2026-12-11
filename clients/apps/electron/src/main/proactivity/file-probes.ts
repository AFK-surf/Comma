// What the engine asks of the file system, each off Main's thread and under a hard deadline on Main's clock, so a
// slow volume (SMB, iCloud, a sleeping disk) never stalls typing or Main: a probe that misses its deadline answers
// "unknown" and the engine abstains. None of them reads a file's contents.
import { execFile } from "node:child_process";
import { constants } from "node:fs";
import { access, realpath, stat } from "node:fs/promises";

import type { MainClock } from "../clock";
import type { HotFileStat } from "./hot-file-pool";

/** REQ-SENS-03: liveness and identity of one candidate. */
export const STAT_PROBE_TIMEOUT_MS = 30;
/** REQ-SENS-03: the cold Spotlight lookup. */
export const SPOTLIGHT_TIMEOUT_MS = 80;
export const SPOTLIGHT_MAX_RESULTS = 4;
/** The card's thumbnail: one image, in memory, never written. */
export const THUMBNAIL_TIMEOUT_MS = 30;
export const THUMBNAIL_SIZE = 144;
export const THUMBNAIL_EXTENSIONS = new Set([
  "png",
  "jpg",
  "jpeg",
  "webp",
  "heic",
  "gif",
]);

/** Resolves `work`, or `fallback` once `ms` passed on `clock`, whichever comes first. */
export function withDeadline<T>(
  clock: MainClock,
  ms: number,
  work: Promise<T>,
  fallback: T,
  onLate?: () => void
): Promise<T> {
  return new Promise<T>((resolve) => {
    let settled = false;
    const cancel = clock.setTimer(ms, () => {
      if (settled) return;
      settled = true;
      onLate?.();
      resolve(fallback);
    });
    work.then(
      (value) => {
        if (settled) return;
        settled = true;
        cancel();
        resolve(value);
      },
      () => {
        if (settled) return;
        settled = true;
        cancel();
        resolve(fallback);
      }
    );
  });
}

export type StatProbe = (path: string) => Promise<HotFileStat | null>;
export interface SpotlightResult {
  paths: string[];
  truncated: boolean;
}
export type SpotlightProbe = (query: string) => Promise<SpotlightResult>;
export type ThumbnailProbe = (path: string) => Promise<string | null>;

/** `access(R_OK)` and `stat` on libuv's pool; null when the file is gone, unreadable or the volume is slow. */
export function createStatProbe(
  clock: MainClock,
  {
    readStat = async (path: string) => {
      await access(path, constants.R_OK);
      const stats = await stat(path, { bigint: true });
      if (!stats.isFile()) return null;
      return { inodeKey: `${stats.dev}:${stats.ino}`, mtimeMs: Number(stats.mtimeMs) };
    },
  }: { readStat?: (path: string) => Promise<HotFileStat | null> } = {}
): StatProbe {
  return (path) => withDeadline(clock, STAT_PROBE_TIMEOUT_MS, readStat(path), null);
}

/**
 * One bounded `mdfind -name` in the home directory, killed at the deadline; at most four paths. Spotlight answers
 * from its index, so this reads no file either.
 */
export function createSpotlightProbe(
  clock: MainClock,
  {
    homeDirectory,
    run = (query, signal) =>
      new Promise<string>((resolve, reject) => {
        execFile(
          "/usr/bin/mdfind",
          ["-onlyin", homeDirectory, "-name", query],
          { encoding: "utf8", maxBuffer: 64 * 1024, signal },
          (error, stdout) => (error ? reject(error) : resolve(stdout))
        );
      }),
  }: {
    homeDirectory: string;
    run?: (query: string, signal: AbortSignal) => Promise<string>;
  }
): SpotlightProbe {
  return (query) => {
    const controller = new AbortController();
    return withDeadline(
      clock,
      SPOTLIGHT_TIMEOUT_MS,
      run(query, controller.signal).then((stdout) => {
        const lines = stdout
          .split("\n")
          .map((line) => line.trim())
          .filter(Boolean);
        return {
          paths: lines.slice(0, SPOTLIGHT_MAX_RESULTS),
          truncated: lines.length > SPOTLIGHT_MAX_RESULTS,
        };
      }),
      { paths: [], truncated: false },
      () => controller.abort()
    );
  };
}

export function isThumbnailCandidate(ext: string) {
  return THUMBNAIL_EXTENSIONS.has(ext.toLowerCase());
}

/**
 * A 144-pixel PNG of one image about to be shown, made by Main (which holds Files & Folders) in memory with
 * `nativeImage.createThumbnailFromPath`; null when it is not an image, fails or misses 30 ms. The caller drops the
 * string when the card hides.
 */
/** At most this many thumbnails are made at once; another one answers null at once. */
export const THUMBNAIL_MAX_CONCURRENT = 2;
/** Images larger than this get the plain file icon: decoding them is not worth a frame. */
export const THUMBNAIL_MAX_SOURCE_BYTES = 20 * 1024 * 1024;

/**
 * What a thumbnail would read: the file's size, or infinity for a dataless file (an iCloud file whose content is not
 * on this Mac: no disk blocks behind a non-empty size). Decoding one would download it, so it gets the file icon.
 */
export function thumbnailSourceBytes(stats: {
  size: number | bigint;
  blocks: number | bigint;
}) {
  return Number(stats.blocks) === 0 && Number(stats.size) > 0
    ? Number.POSITIVE_INFINITY
    : Number(stats.size);
}

export function createThumbnailProbe(
  clock: MainClock,
  createThumbnail: (
    path: string,
    size: { width: number; height: number }
  ) => Promise<{
    isEmpty(): boolean;
    toPNG(): Buffer;
  }>,
  {
    sourceBytes = async (path: string) => thumbnailSourceBytes(await stat(path)),
  }: { sourceBytes?: (path: string) => Promise<number> } = {}
): ThumbnailProbe {
  let running = 0;
  return (path) => {
    if (running >= THUMBNAIL_MAX_CONCURRENT) return Promise.resolve(null);
    running++;
    // Once the deadline passed nothing more is done with the image: no PNG is encoded for a card that is gone.
    let late = false;
    const work = (async () => {
      try {
        const bytes = await sourceBytes(path);
        if (late || bytes > THUMBNAIL_MAX_SOURCE_BYTES) return null;
        const image = await createThumbnail(path, {
          width: THUMBNAIL_SIZE,
          height: THUMBNAIL_SIZE,
        });
        if (late || image.isEmpty()) return null;
        return image.toPNG().toString("base64");
      } finally {
        running--;
      }
    })();
    return withDeadline(clock, THUMBNAIL_TIMEOUT_MS, work, null, () => {
      late = true;
    });
  };
}

/** The path with every link resolved, or null when it is gone or the volume is slow (30 ms). */
export function createRealpathProbe(
  clock: MainClock,
  resolve: (path: string) => Promise<string> = (path) => realpath(path)
) {
  return (path: string): Promise<string | null> =>
    withDeadline(clock, STAT_PROBE_TIMEOUT_MS, resolve(path), null);
}
