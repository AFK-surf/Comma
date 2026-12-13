// Watch metadata events only. A completed download must match its partial file and original authorization.
import { execFile } from "node:child_process";
import { watch, type FSWatcher } from "node:fs";
import { basename, join } from "node:path";

import { realMainClock } from "../clock";
import type { StatProbe } from "./file-probes";
import type { HotFileSource } from "./hot-file-pool";

const SCREENSHOT_NAME =
  /^(?:screenshot|screen shot|cleanshot|pinshot|shottr|xnip|snipaste|ishot|pixpin|snip|wechat|wxwork|截屏|屏幕快照|截圖|螢幕截圖|微信截图|企业微信截图|qq截图|飞书截图|スクリーンショット|스크린샷)(?=[\s\d_-]|\.|$)/iu;
const SCREENSHOT_EXTENSIONS = /\.(png|jpe?g|webp|heic|tiff?|gif)$/i;
const SCREENSHOT_RETRY_MS = 150;
const PARTIAL_DOWNLOAD = /\.(crdownload|part|download)$/i;
const MAX_PENDING_DOWNLOADS = 64;
const PENDING_DOWNLOAD_MS = 60 * 60 * 1000;

export type FileIntentListener<S> = (
  path: string,
  source: HotFileSource,
  stamp: S
) => void;

export interface FileIntentWatcherOptions {
  homeDirectory: string;
  statProbe: StatProbe;
  readScreenshotDirectory?: () => Promise<string | null>;
  readScreenshotName?: () => Promise<string | null>;
  watchDirectory?: (directory: string, onName: (name: string) => void) => () => void;
  setTimer?: (ms: number, fn: () => void) => () => void;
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

function readScreencaptureDefault(key: "location" | "name"): Promise<string | null> {
  return new Promise((resolve) => {
    execFile(
      "/usr/bin/defaults",
      ["read", "com.apple.screencapture", key],
      { encoding: "utf8", timeout: 2_000 },
      (error, stdout) => resolve(error ? null : stdout.trim() || null)
    );
  });
}

export function readScreencaptureLocation(): Promise<string | null> {
  return readScreencaptureDefault("location");
}

export function readScreencaptureName(): Promise<string | null> {
  return readScreencaptureDefault("name");
}

function escapeRegExp(value: string) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function sameStamp(a: unknown, b: unknown) {
  return a !== null && b !== null && JSON.stringify(a) === JSON.stringify(b);
}

export type FileIntentWatch = (() => void) & { reset(): void };

export function watchFileIntents<S>(
  options: FileIntentWatcherOptions,
  onFile: FileIntentListener<S>,
  stamp: () => S
): FileIntentWatch {
  const watchDirectory = options.watchDirectory ?? defaultWatchDirectory;
  const setTimer = options.setTimer ?? ((ms, fn) => realMainClock.setTimer(ms, fn));
  const stops: (() => void)[] = [];
  const retryCancels = new Set<() => void>();
  let stopped = false;
  const admitWhenPresent = (
    path: string,
    source: HotFileSource,
    taken: S = stamp()
  ) => {
    void options.statProbe(path).then((stat) => {
      if (stopped) return;
      if (stat && stat.size !== 0) {
        onFile(path, source, taken);
        return;
      }
      if (source !== "screenshot") return;
      let cancel: (() => void) | undefined;
      cancel = setTimer(SCREENSHOT_RETRY_MS, () => {
        if (cancel) retryCancels.delete(cancel);
        if (stopped) return;
        void options.statProbe(path).then((retried) => {
          if (retried && retried.size !== 0 && !stopped) onFile(path, source, taken);
        });
      });
      retryCancels.add(cancel);
    });
  };
  const downloads = join(options.homeDirectory, "Downloads");
  const pending = new Map<
    string,
    {
      state: "checking" | "confirmed";
      token: number;
      seenAt: number;
      stamp: S;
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
  void Promise.all([
    (options.readScreenshotDirectory ?? readScreencaptureLocation)().catch(() => null),
    (options.readScreenshotName ?? readScreencaptureName)().catch(() => null),
  ]).then(([location, prefix]) => {
    if (stopped) return;
    const trimmed = prefix?.trim().normalize("NFC");
    const customScreenshotName = trimmed
      ? new RegExp(`^${escapeRegExp(trimmed)}(?=[\\s\\d_-]|\\.|$)`, "iu")
      : null;
    const directory =
      location?.replace(/^~(?=\/|$)/, options.homeDirectory) ??
      join(options.homeDirectory, "Desktop");
    stops.push(
      watchDirectory(directory, (name) => {
        const normalized = name.normalize("NFC");
        if (
          normalized.startsWith(".") ||
          (!SCREENSHOT_NAME.test(normalized) && !customScreenshotName?.test(normalized))
        )
          return;
        // A screenshot is an image: `Screenshot notes.pdf` is not one.
        if (!SCREENSHOT_EXTENSIONS.test(normalized)) return;
        admitWhenPresent(join(directory, basename(name)), "screenshot");
      })
    );
  });
  const stop = () => {
    stopped = true;
    pending.clear();
    for (const cancel of retryCancels) cancel();
    retryCancels.clear();
    for (const stopOne of stops.splice(0)) stopOne();
  };
  return Object.assign(stop, { reset: () => pending.clear() });
}
