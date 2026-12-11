// The file sources Main watches itself while the sensor is on: ~/Downloads and where macOS saves screenshots. Only
// directory events are watched (no scan, no history at start), each new name is checked off Main's thread with the
// 30 ms stat probe, and nothing is read. No other folder is watched. The screenshot folder is the Desktop by default,
// which macOS protects: this watch is as it was before the ranker's own sources, and Settings says it.
//
// A name appearing in Downloads proves little (a sync, an unzip or a save lands there too), so it is only a T1
// `user_dir_write`. It is a T0 `download_complete` only when the browser's partial file for that same name
// (`.crdownload`, `.part`) was seen first and the final name then appeared: the rename that ends a download. Safari's
// `.download` is a bundle directory, which the stat probe (files only) never confirms, so a Safari download stays a T1
// `user_dir_write` until its timing is modelled on its own.
import { execFile } from "node:child_process";
import { watch, type FSWatcher } from "node:fs";
import { basename, join } from "node:path";

import type { StatProbe } from "./file-probes";
import type { HotFileSource } from "./hot-file-pool";

/**
 * macOS screenshot names: the localized word, then a space, a digit or the end of the stem. `\b` would miss the CJK
 * names (`截屏 2026-12-10 14.32.png`), so the separator is matched explicitly.
 */
const SCREENSHOT_NAME =
  /^(?:screenshot|screen shot|截屏|屏幕快照|截圖|螢幕截圖|スクリーンショット|스크린샷)(?=[\s\d_-]|\.|$)/iu;
/** What macOS (and the person) save screenshots as. */
const SCREENSHOT_EXTENSIONS = /\.(png|jpe?g|webp|heic|tiff?|gif)$/i;
/** A browser's partial download: only these turn into a finished download when the final name appears (Safari's
 * `.download` never does, see above). */
const PARTIAL_DOWNLOAD = /\.(crdownload|part|download)$/i;
/** Partial downloads whose final name may still appear, at most this many and this long. */
const MAX_PENDING_DOWNLOADS = 64;
const PENDING_DOWNLOAD_MS = 60 * 60 * 1000;

/** Called with the stamp taken when the raw directory event arrived, before any probe. */
export type FileIntentListener<S> = (
  path: string,
  source: HotFileSource,
  stamp: S
) => void;

export interface FileIntentWatcherOptions {
  homeDirectory: string;
  statProbe: StatProbe;
  /** Where macOS saves screenshots (`com.apple.screencapture location`); the Desktop when unset. */
  readScreenshotDirectory?: () => Promise<string | null>;
  watchDirectory?: (directory: string, onName: (name: string) => void) => () => void;
  /** Milliseconds since the epoch (Main's clock). */
  now: () => number;
}

function defaultWatchDirectory(directory: string, onName: (name: string) => void) {
  let watcher: FSWatcher | undefined;
  try {
    watcher = watch(directory, { persistent: false }, (event, name) => {
      if (event === "rename" && name) onName(name.toString());
    });
    watcher.on("error", () => watcher?.close());
  } catch {
    return () => undefined;
  }
  return () => watcher?.close();
}

export function readScreencaptureLocation(): Promise<string | null> {
  return new Promise((resolve) => {
    execFile(
      "/usr/bin/defaults",
      ["read", "com.apple.screencapture", "location"],
      { encoding: "utf8", timeout: 2_000 },
      (error, stdout) => resolve(error ? null : stdout.trim() || null)
    );
  });
}

function sameStamp(a: unknown, b: unknown) {
  return a !== null && b !== null && JSON.stringify(a) === JSON.stringify(b);
}

/** Starts the watchers; the returned function stops them. */
/** Stops the watchers; `reset` forgets the partial downloads seen so far (a new account or workspace). */
export type FileIntentWatch = (() => void) & { reset(): void };

export function watchFileIntents<S>(
  options: FileIntentWatcherOptions,
  onFile: FileIntentListener<S>,
  stamp: () => S
): FileIntentWatch {
  const watchDirectory = options.watchDirectory ?? defaultWatchDirectory;
  const stops: (() => void)[] = [];
  let stopped = false;
  const admitWhenPresent = (
    path: string,
    source: HotFileSource,
    taken: S = stamp()
  ) => {
    void options.statProbe(path).then((stat) => {
      if (stat && !stopped) onFile(path, source, taken);
    });
  };
  const downloads = join(options.homeDirectory, "Downloads");
  /**
   * Final name → its partial file: `checking` from the event until its stat answers, `confirmed` once it was seen to
   * exist. The token ties a stat's answer to the entry it was made for: an answer for an entry already removed (the
   * final name came, a reset) or replaced is dropped.
   */
  const pending = new Map<
    string,
    {
      state: "checking" | "confirmed";
      token: number;
      seenAt: number;
      stamp: S;
      /** The partial file's identity when it was confirmed: a finished download is the same file renamed. */
      inodeKey?: string;
    }
  >();
  let nextToken = 0;
  stops.push(
    watchDirectory(downloads, (raw) => {
      const name = basename(raw);
      if (name.startsWith(".")) return;
      const now = options.now();
      for (const [finalName, entry] of pending)
        if (now - entry.seenAt > PENDING_DOWNLOAD_MS) pending.delete(finalName);
      const taken = stamp();
      if (PARTIAL_DOWNLOAD.test(name)) {
        const finalName = name.replace(PARTIAL_DOWNLOAD, "");
        if (!finalName) return;
        // A partial file is recorded once, under the epochs it first appeared under, and confirmed only if it exists:
        // the event of its disappearing (the rename that ends the download) never records or refreshes anything.
        if (pending.has(finalName)) return;
        const token = ++nextToken;
        pending.set(finalName, { state: "checking", token, seenAt: now, stamp: taken });
        if (pending.size > MAX_PENDING_DOWNLOADS)
          pending.delete(pending.keys().next().value!);
        void options.statProbe(join(downloads, name)).then((stat) => {
          const entry = pending.get(finalName);
          if (entry?.token !== token) return;
          if (stat && !stopped && sameStamp(entry.stamp, stamp())) {
            entry.state = "confirmed";
            entry.inodeKey = stat.inodeKey;
          } else pending.delete(finalName);
        });
        return;
      }
      const partial = pending.get(name);
      pending.delete(name);
      const path = join(downloads, name);
      void options.statProbe(path).then((stat) => {
        if (!stat || stopped) return;
        // A download finishes into T0 only as the confirmed partial file itself, renamed (the same inode), under the
        // same account and policy it started under. A partial file still being checked, seen before a switch, or
        // cancelled and replaced by another file of the same name proves nothing.
        const finished =
          partial?.state === "confirmed" &&
          partial.inodeKey === stat.inodeKey &&
          sameStamp(partial.stamp, taken);
        onFile(path, finished ? "download_complete" : "user_dir_write", taken);
      });
    })
  );
  void (options.readScreenshotDirectory ?? readScreencaptureLocation)()
    .catch(() => null)
    .then((location) => {
      if (stopped) return;
      const directory =
        location?.replace(/^~(?=\/|$)/, options.homeDirectory) ??
        join(options.homeDirectory, "Desktop");
      stops.push(
        watchDirectory(directory, (name) => {
          if (name.startsWith(".") || !SCREENSHOT_NAME.test(name)) return;
          // A screenshot is an image: `Screenshot notes.pdf` is not one.
          if (!SCREENSHOT_EXTENSIONS.test(name)) return;
          admitWhenPresent(join(directory, basename(name)), "screenshot");
        })
      );
    });
  const stop = () => {
    stopped = true;
    pending.clear();
    for (const stopOne of stops.splice(0)) stopOne();
  };
  return Object.assign(stop, { reset: () => pending.clear() });
}
