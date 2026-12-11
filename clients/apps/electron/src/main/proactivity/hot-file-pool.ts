// The intent hot file pool (REQ-SENS-03): what this person just made, downloaded, copied or opened, as metadata only.
// It lives in Main's memory, starts empty at launch (no disk scan), keeps an entry at most 14 days, and stays within
// 2,000 entries and 2 MB, dropping the least recently seen first. It never reads a file's contents: a file's
// identity is its `inodeKey` and `mtime`, taken off Main's thread (`file-probes.ts`).
import { basename, extname, isAbsolute, sep } from "node:path";

import type { MainClock } from "../clock";

/** Sources Main can trust as "this person just produced or picked this file"; only these may go out on T0. */
export const T0_SOURCES = [
  "screenshot",
  "clipboard_file_url",
  "download_complete",
  "comma_attachment",
] as const;
/**
 * Weaker sources: an autosave, a sync or a build writes the same way, and Spotlight's record of a file recently used
 * or changed (`spotlight_recent`, read in the background) says nothing of this moment, so they only ever reach the T1
 * ranker.
 */
export const T1_SOURCES = [
  "ax_document",
  "user_dir_write",
  "spotlight_recent",
] as const;
export type HotFileSource = (typeof T0_SOURCES)[number] | (typeof T1_SOURCES)[number];
export type HotFileTier = "T0" | "T1";

export function tierOfSource(source: HotFileSource): HotFileTier {
  return (T0_SOURCES as readonly string[]).includes(source) ? "T0" : "T1";
}

export const HOT_POOL_MAX_AGE_MS = 14 * 24 * 60 * 60 * 1000;
export const HOT_POOL_MAX_ENTRIES = 2_000;
export const HOT_POOL_MAX_BYTES = 2 * 1024 * 1024;
export const HOT_POOL_MAX_PATH_BYTES = 512;
export const HOT_POOL_MAX_NAME_BYTES = 160;
export const HOT_POOL_MAX_EDGES = 5;
export const HOT_POOL_MAX_EDGE_BYTES = 96;
/** What an entry costs beyond its strings: the object, its numbers and the map slot. */
const ENTRY_OVERHEAD_BYTES = 192;

/** Directories whose files are build output, caches or tool state, never something a person means to send. */
const EXCLUDED_SEGMENTS = new Set([
  "node_modules",
  ".git",
  "target",
  "build",
  "dist",
  "DerivedData",
  ".cache",
]);
/** Download states that are not a finished file a person sends (partial downloads, installers, temporaries). */
const EXCLUDED_DOWNLOAD_EXTENSIONS = new Set([
  ".crdownload",
  ".part",
  ".download",
  ".dmg",
  ".pkg",
  ".tmp",
]);

export interface HotFileStat {
  /** `dev:ino`: the file, whatever it is named. */
  inodeKey: string;
  mtimeMs: number;
}

export interface HotFile {
  path: string;
  fileName: string;
  /** Lowercase extension without the dot; empty when there is none. */
  ext: string;
  /** The strongest source seen: T0 once any T0 source admitted it, and a T1 source never makes it T0. */
  tier: HotFileTier;
  sources: HotFileSource[];
  firstSeenMs: number;
  lastSeenMs: number;
  /** When a T0 source last admitted it: what "just produced" (T0-A's 180 s) is measured from. */
  t0SeenMs: number | null;
  /** Where it came from, as short labels (the app or chat it came through), at most 5 of 96 bytes. */
  sourceEdges: string[];
  stat: HotFileStat | null;
  /** A card for it was accepted or dismissed: T0-A never offers it again. */
  recommended: boolean;
  /**
   * When it was last open, as far as Main knows: in front as a window's document, or Spotlight's last-used date.
   * Null when unknown.
   */
  openedAtMs: number | null;
  /** Its `mtime` as last known (a probe, or Spotlight's record); null when unknown. */
  modifiedAtMs: number | null;
}

export type HotFileRejection =
  | "not_absolute"
  | "too_long"
  | "excluded_directory"
  | "hidden"
  | "partial_or_installer";

export interface HotFileAdmission {
  path: string;
  source: HotFileSource;
  sourceEdge?: string | undefined;
  /** When it was last open, if the source knows (Spotlight's last-used date); a window's document is open now. */
  openedAtMs?: number | undefined;
  /** Its `mtime`, if the source knows it (Spotlight's record). */
  modifiedAtMs?: number | undefined;
}

function utf8Bytes(value: string) {
  return Buffer.byteLength(value, "utf8");
}

/** Cuts `value` to at most `max` UTF-8 bytes without splitting a character. */
function clipBytes(value: string, max: number) {
  if (utf8Bytes(value) <= max) return value;
  let out = "";
  for (const char of value) {
    if (utf8Bytes(out + char) > max) break;
    out += char;
  }
  return out;
}

/** Why `path` never enters the pool, or null when it may. Pure: reads nothing from disk. */
export function hotFileRejection(
  path: string,
  {
    homeDirectory,
    tmpDirectories,
  }: { homeDirectory: string; tmpDirectories: readonly string[] }
): HotFileRejection | null {
  if (!isAbsolute(path)) return "not_absolute";
  const name = basename(path);
  if (
    utf8Bytes(path) > HOT_POOL_MAX_PATH_BYTES ||
    utf8Bytes(name) > HOT_POOL_MAX_NAME_BYTES
  )
    return "too_long";
  for (const root of [
    ...tmpDirectories,
    "/tmp",
    "/private/tmp",
    "/var/folders",
    "/private/var/folders",
    `${homeDirectory}${sep}Library${sep}Caches`,
  ]) {
    if (path === root || path.startsWith(`${root}${sep}`)) return "excluded_directory";
  }
  const segments = path.split(sep).filter(Boolean);
  const directories = segments.slice(0, -1);
  if (directories.some((segment) => EXCLUDED_SEGMENTS.has(segment)))
    return "excluded_directory";
  if (segments.some((segment) => segment.startsWith("."))) return "hidden";
  if (EXCLUDED_DOWNLOAD_EXTENSIONS.has(extname(name).toLowerCase()))
    return "partial_or_installer";
  return null;
}

function entryBytes(entry: HotFile) {
  return (
    ENTRY_OVERHEAD_BYTES +
    utf8Bytes(entry.path) +
    utf8Bytes(entry.fileName) +
    entry.sourceEdges.reduce((sum, edge) => sum + utf8Bytes(edge), 0)
  );
}

export class HotFilePool {
  readonly #clock: MainClock;
  readonly #homeDirectory: string;
  readonly #tmpDirectories: readonly string[];
  readonly #maxEntries: number;
  readonly #maxBytes: number;
  /** Least recently seen first (a seen entry moves to the end). */
  readonly #entries = new Map<string, HotFile>();
  #bytes = 0;

  constructor({
    clock,
    homeDirectory,
    tmpDirectories = [],
    maxEntries = HOT_POOL_MAX_ENTRIES,
    maxBytes = HOT_POOL_MAX_BYTES,
  }: {
    clock: MainClock;
    homeDirectory: string;
    tmpDirectories?: readonly string[];
    maxEntries?: number;
    maxBytes?: number;
  }) {
    this.#clock = clock;
    this.#homeDirectory = homeDirectory;
    this.#tmpDirectories = tmpDirectories;
    this.#maxEntries = maxEntries;
    this.#maxBytes = maxBytes;
  }

  get size() {
    return this.#entries.size;
  }

  get bytes() {
    return this.#bytes;
  }

  /** Adds or refreshes `path`; returns the entry, or why it was refused. */
  admit({
    path,
    source,
    sourceEdge,
    openedAtMs,
    modifiedAtMs,
  }: HotFileAdmission): HotFile | HotFileRejection {
    const rejection = hotFileRejection(path, {
      homeDirectory: this.#homeDirectory,
      tmpDirectories: this.#tmpDirectories,
    });
    if (rejection) return rejection;
    const now = this.#clock.now();
    this.#expire(now);
    const tier = tierOfSource(source);
    const existing = this.#entries.get(path);
    const edge = sourceEdge
      ? clipBytes(sourceEdge, HOT_POOL_MAX_EDGE_BYTES)
      : undefined;
    const opened =
      source === "ax_document"
        ? now
        : openedAtMs === undefined
          ? null
          : Math.min(now, openedAtMs);
    let entry: HotFile;
    if (existing) {
      this.#remove(path);
      entry = {
        ...existing,
        tier: existing.tier === "T0" || tier === "T0" ? "T0" : "T1",
        sources: existing.sources.includes(source)
          ? existing.sources
          : [...existing.sources, source],
        lastSeenMs: now,
        t0SeenMs: tier === "T0" ? now : existing.t0SeenMs,
        sourceEdges:
          edge && !existing.sourceEdges.includes(edge)
            ? [...existing.sourceEdges, edge].slice(-HOT_POOL_MAX_EDGES)
            : existing.sourceEdges,
        // A new T0 event is a new file moment (the same path written again); its identity is probed afresh.
        stat: tier === "T0" ? null : existing.stat,
        openedAtMs:
          opened === null
            ? existing.openedAtMs
            : Math.max(existing.openedAtMs ?? opened, opened),
        modifiedAtMs: modifiedAtMs ?? existing.modifiedAtMs,
      };
    } else {
      const fileName = basename(path);
      entry = {
        path,
        fileName,
        ext: extname(fileName).slice(1).toLowerCase(),
        tier,
        sources: [source],
        firstSeenMs: now,
        lastSeenMs: now,
        t0SeenMs: tier === "T0" ? now : null,
        sourceEdges: edge ? [edge] : [],
        stat: null,
        recommended: false,
        openedAtMs: opened,
        modifiedAtMs: modifiedAtMs ?? null,
      };
    }
    this.#insert(entry);
    return entry;
  }

  get(path: string): HotFile | undefined {
    const entry = this.#entries.get(path);
    if (entry && this.#clock.now() - entry.lastSeenMs > HOT_POOL_MAX_AGE_MS) {
      this.#remove(path);
      return undefined;
    }
    return entry;
  }

  /** Live entries, most recently seen first. */
  entries(): HotFile[] {
    this.#expire(this.#clock.now());
    return [...this.#entries.values()].toReversed();
  }

  setStat(path: string, stat: HotFileStat | null) {
    const entry = this.#entries.get(path);
    if (!entry) return;
    entry.stat = stat;
    if (stat) entry.modifiedAtMs = stat.mtimeMs;
  }

  /** The person accepted or dismissed a card for it. */
  markRecommended(path: string) {
    const entry = this.#entries.get(path);
    if (entry) entry.recommended = true;
  }

  remove(path: string) {
    this.#remove(path);
  }

  /** Forgets everything (a new authorization epoch, or the sensor turned off). */
  clear() {
    this.#entries.clear();
    this.#bytes = 0;
  }

  #insert(entry: HotFile) {
    this.#entries.set(entry.path, entry);
    this.#bytes += entryBytes(entry);
    while (this.#entries.size > this.#maxEntries || this.#bytes > this.#maxBytes) {
      const oldest = this.#entries.keys().next();
      if (oldest.done) break;
      this.#remove(oldest.value);
    }
  }

  #remove(path: string) {
    const entry = this.#entries.get(path);
    if (!entry) return;
    this.#entries.delete(path);
    this.#bytes -= entryBytes(entry);
  }

  #expire(now: number) {
    for (const [path, entry] of this.#entries) {
      if (now - entry.lastSeenMs <= HOT_POOL_MAX_AGE_MS) break;
      this.#remove(path);
    }
  }
}
