// Bound filesystem work on Main's clock so a slow volume cannot block a decision.
import { execFile } from "node:child_process";
import { constants } from "node:fs";
import { access, realpath, stat } from "node:fs/promises";

import type { MainClock } from "../clock";
import type { HotFileStat } from "./hot-file-pool";

export const STAT_PROBE_TIMEOUT_MS = 100;
export const SPOTLIGHT_TIMEOUT_MS = 80;
export const SPOTLIGHT_MAX_RESULTS = 4;
export const THUMBNAIL_TIMEOUT_MS = 200;
export const THUMBNAIL_SIZE = 144;
export const THUMBNAIL_EXTENSIONS = new Set([
  "png",
  "jpg",
  "jpeg",
  "webp",
  "heic",
  "gif",
]);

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
    const finish = (value: T) => {
      if (settled) return;
      settled = true;
      cancel();
      resolve(value);
    };
    work.then(finish, () => finish(fallback));
  });
}

export type StatProbe = (path: string) => Promise<HotFileStat | null>;
export interface SpotlightResult {
  paths: string[];
  truncated: boolean;
}
export type SpotlightProbe = (query: string) => Promise<SpotlightResult>;
export type ThumbnailProbe = (
  path: string,
  timeoutMs?: number
) => Promise<string | null>;

export function createStatProbe(
  clock: MainClock,
  {
    readStat = async (path: string) => {
      await access(path, constants.R_OK);
      const stats = await stat(path, { bigint: true });
      if (!stats.isFile()) return null;
      return {
        inodeKey: `${stats.dev}:${stats.ino}`,
        mtimeMs: Number(stats.mtimeMs),
        size: Number(stats.size),
      };
    },
  }: { readStat?: (path: string) => Promise<HotFileStat | null> } = {}
): StatProbe {
  return (path) => withDeadline(clock, STAT_PROBE_TIMEOUT_MS, readStat(path), null);
}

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

export const THUMBNAIL_MAX_CONCURRENT = 2;
export const THUMBNAIL_MAX_SOURCE_BYTES = 20 * 1024 * 1024;

// Avoid materializing cloud placeholders or reading oversized originals.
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
  return (path, timeoutMs) => {
    const deadline =
      timeoutMs === undefined
        ? THUMBNAIL_TIMEOUT_MS
        : Math.min(THUMBNAIL_TIMEOUT_MS, Math.max(0, timeoutMs));
    if (deadline <= 0 || running >= THUMBNAIL_MAX_CONCURRENT)
      return Promise.resolve(null);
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
    return withDeadline(clock, deadline, work, null, () => {
      late = true;
    });
  };
}

export function createRealpathProbe(
  clock: MainClock,
  resolve: (path: string) => Promise<string> = (path) => realpath(path)
) {
  return (path: string): Promise<string | null> =>
    withDeadline(clock, STAT_PROBE_TIMEOUT_MS, resolve(path), null);
}
