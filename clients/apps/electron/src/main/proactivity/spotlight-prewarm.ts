// The background warm-up of lane F's pool from Spotlight's own records (REQ-SENS-03): when the service asks (once files
// may enter the pool, and again after it was emptied; `ProactivityService`), off every decision path, the files this
// person used or changed in the last 30 days, as metadata only. It asks the Spotlight index with `mdfind` and reads
// nothing of any file: no content, no thumbnail, and no download of an iCloud file that is not on this Mac (Spotlight
// answers from its index; a dataless file stays dataless).
//
// Three channels, in order, at most `PREWARM_MAX_FILES` files the pool would take in all (each line meets the pool's
// path exclusions as it is read, so a folder or an excluded path takes no place), read as they stream, and the reading
// stopped at `PREWARM_DEADLINE_MS`; the files are then handed on one at a time, with no deadline for the whole:
//   1. every file (no folder) under the home directory last used in 30 days, with its last-used and content change
//      dates (`kMDItemLastUsedDate`, `kMDItemFSContentChangeDate`): so the probe knows when each was changed, too;
//   2. documents changed in 7 days in Downloads (`kMDItemFSContentChangeDate`);
//   3. the same over 30 days.
//
// Nothing here may make macOS ask the person for a folder (measured on macOS 27 with a fresh ad-hoc app as the
// responsible process): metadata calls (`lstat`, `stat`, `realpath`, `getattrlist`) on a file in Desktop or Documents
// ask nothing; `access` consults the folder's permission without asking; listing such a folder (`opendir`) asks, and
// `mdfind -onlyin ~/Documents` waits on that question. A query over the whole home folder asks nothing: Spotlight
// leaves out what the app may not read, so channel 1 finds files in Desktop, Documents and iCloud Drive only once the
// person allowed them. Channels 2 and 3 search only Downloads, which Main already watches. Every path still meets the
// pool's exclusions; each enters as `spotlight_recent`, a T1-only source, and is only ever probed with metadata calls.
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

import type { MainClock } from "../clock";
import { hotFileRejection } from "./hot-file-pool";

export const PREWARM_DEADLINE_MS = 2_000;
export const PREWARM_MAX_FILES = 500;

/** Kinds a person sends as a document: Office and PDF files, decks, sheets, plain text and images. */
const DOCUMENT_TYPES = [
  "public.composite-content",
  "public.presentation",
  "public.spreadsheet",
  "public.plain-text",
  "public.image",
]
  .map((type) => `kMDItemContentTypeTree == "${type}"`)
  .join(" || ");

/** When Spotlight says the file was last used or changed (0 when it says neither). */
const recordedAt = (file: PrewarmedFile) => file.openedAtMs ?? file.modifiedAtMs ?? 0;

export interface PrewarmedFile {
  path: string;
  /** Spotlight's last-used date (channel 1). */
  openedAtMs?: number;
  /** Spotlight's content change date (every channel). */
  modifiedAtMs?: number;
}

const LAST_USED = "kMDItemLastUsedDate";
const CONTENT_CHANGE = "kMDItemFSContentChangeDate";

/** Runs one `mdfind`, calling `onLine` with each line as it comes; resolves when it ends or `signal` stops it. */
export type MdfindRunner = (
  args: string[],
  onLine: (line: string) => void,
  signal: AbortSignal
) => Promise<void>;

const runMdfind: MdfindRunner = (args, onLine, signal) =>
  new Promise((resolve) => {
    let child: ReturnType<typeof spawn>;
    try {
      child = spawn("/usr/bin/mdfind", args, {
        stdio: ["ignore", "pipe", "ignore"],
        signal,
      });
    } catch {
      resolve();
      return;
    }
    child.on("error", () => resolve());
    const lines = createInterface({ input: child.stdout! });
    lines.on("line", onLine);
    child.on("close", () => resolve());
  });

/**
 * `path   kMDItemA = 2026-12-10 19:58:59 +0000   kMDItemB = (null)` (`mdfind -attr A -attr B`): the path and each
 * date it has, of `kMDItemLastUsedDate` and `kMDItemFSContentChangeDate`.
 */
export function parseMdfindLine(
  line: string,
  attributes: readonly string[]
): PrewarmedFile | null {
  const markers = attributes
    .map((attribute) => ({ attribute, at: line.lastIndexOf(`   ${attribute} = `) }))
    .filter(({ at }) => at !== -1)
    .toSorted((a, b) => a.at - b.at);
  const path = (markers.length === 0 ? line : line.slice(0, markers[0]!.at)).trim();
  if (!path.startsWith("/")) return null;
  const file: PrewarmedFile = { path };
  markers.forEach(({ attribute, at }, index) => {
    const raw = line
      .slice(at + `   ${attribute} = `.length, markers[index + 1]?.at ?? line.length)
      .trim();
    const match = /^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2}) ([+-]\d{2})(\d{2})$/.exec(
      raw
    );
    const ms = match
      ? Date.parse(`${match[1]}T${match[2]}${match[3]}:${match[4]}`)
      : NaN;
    if (!Number.isFinite(ms)) return;
    if (attribute === LAST_USED) file.openedAtMs = ms;
    if (attribute === CONTENT_CHANGE) file.modifiedAtMs = ms;
  });
  return file;
}

/**
 * Starts the warm-up in the background. Reading the index is bounded (`PREWARM_DEADLINE_MS`, `PREWARM_MAX_FILES`);
 * then `onFile` gets each file once, one after another, awaited (an admission probes the file, each probe bounded on
 * its own), with no deadline for the whole. `stop` ends it: no further file is handed on. `done` settles when it has
 * ended, stopped or not.
 */
export function prewarmRecentFiles(
  {
    clock,
    homeDirectory,
    tmpDirectories = [],
    run = runMdfind,
    exists = existsSync,
  }: {
    clock: MainClock;
    homeDirectory: string;
    tmpDirectories?: readonly string[];
    run?: MdfindRunner;
    exists?: (path: string) => boolean;
  },
  onFile: (file: PrewarmedFile) => void | Promise<void>
): { stop: () => void; done: Promise<void> } {
  const controller = new AbortController();
  const cancelDeadline = clock.setTimer(PREWARM_DEADLINE_MS, () => controller.abort());
  // Only a folder Main already reads (see above): searching inside another one waits on macOS asking for it.
  const roots = [join(homeDirectory, "Downloads")].filter((root) => exists(root));
  const channels: { args: string[]; attributes: string[]; downloads: boolean }[] = [
    {
      attributes: [LAST_USED, CONTENT_CHANGE],
      downloads: false,
      // A folder opened in Finder has a last-used date too.
      args: [
        "-onlyin",
        homeDirectory,
        `${LAST_USED} >= $time.today(-30) && kMDItemContentTypeTree != "public.folder"`,
      ],
    },
    ...[7, 30].map((days) => ({
      attributes: [CONTENT_CHANGE],
      downloads: true,
      args: [
        ...roots.flatMap((root) => ["-onlyin", root]),
        `${CONTENT_CHANGE} >= $time.today(-${days}) && (${DOCUMENT_TYPES})`,
      ],
    })),
  ];
  const seen = new Set<string>();
  const found: PrewarmedFile[] = [];
  let stopped = false;
  const done = (async () => {
    for (const { args, attributes, downloads } of channels) {
      if (controller.signal.aborted || seen.size >= PREWARM_MAX_FILES) break;
      if (downloads && roots.length === 0) continue;
      await run(
        [...attributes.flatMap((attribute) => ["-attr", attribute]), ...args],
        (line) => {
          if (seen.size >= PREWARM_MAX_FILES) {
            controller.abort();
            return;
          }
          const file = parseMdfindLine(line, attributes);
          if (!file || seen.has(file.path)) return;
          // Only a file the pool would take holds one of the places.
          if (hotFileRejection(file.path, { homeDirectory, tmpDirectories })) return;
          seen.add(file.path);
          found.push(file);
        },
        controller.signal
      ).catch(() => undefined);
    }
    cancelDeadline();
    // Admitted after the reading, one at a time, oldest first, so the most recent end up the pool's most recent.
    for (const file of found.toSorted((a, b) => recordedAt(a) - recordedAt(b))) {
      if (stopped) return;
      await onFile(file);
    }
  })().catch(() => undefined);
  return {
    stop: () => {
      stopped = true;
      cancelDeadline();
      controller.abort();
    },
    done,
  };
}
