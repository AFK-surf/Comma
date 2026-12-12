// Use bounded Spotlight metadata only. Prewarming cannot establish T0 intent or consent to read content.
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

import type { MainClock } from "../clock";
import { hotFileRejection } from "./hot-file-pool";

export const PREWARM_DEADLINE_MS = 2_000;
export const PREWARM_MAX_FILES = 500;

const DOCUMENT_TYPES = [
  "public.composite-content",
  "public.presentation",
  "public.spreadsheet",
  "public.plain-text",
  "public.image",
]
  .map((type) => `kMDItemContentTypeTree == "${type}"`)
  .join(" || ");

const recordedAt = (file: PrewarmedFile) => file.openedAtMs ?? file.modifiedAtMs ?? 0;

export interface PrewarmedFile {
  path: string;
  openedAtMs?: number;
  modifiedAtMs?: number;
}

const LAST_USED = "kMDItemLastUsedDate";
const CONTENT_CHANGE = "kMDItemFSContentChangeDate";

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
