// In-memory metadata only. T0 requires evidence of user intent. T1 may also rank passive observations.
import { basename, dirname, extname, isAbsolute, sep } from "node:path";

import type { MainClock } from "../clock";

export const T0_SOURCES = [
  "screenshot",
  "clipboard_file_url",
  "download_complete",
  "comma_attachment",
] as const;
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
export const EPHEMERAL_CLIPBOARD_SHOT_TTL_MS = 30 * 60 * 1000;
export const EPHEMERAL_CLIPBOARD_SHOT_MAX_COUNT = 8;
export const HOT_POOL_MAX_ENTRIES = 2_000;
export const HOT_POOL_MAX_BYTES = 2 * 1024 * 1024;
export const HOT_POOL_MAX_PATH_BYTES = 512;
export const HOT_POOL_MAX_NAME_BYTES = 160;
export const HOT_POOL_MAX_EDGES = 5;
export const HOT_POOL_MAX_EDGE_BYTES = 96;
export const HOT_POOL_MAX_CONTEXT_BYTES = 160;
const ENTRY_OVERHEAD_BYTES = 192;

const EXCLUDED_SEGMENTS = new Set([
  "node_modules",
  ".git",
  "target",
  "build",
  "dist",
  "DerivedData",
  ".cache",
]);
const EXCLUDED_DOWNLOAD_EXTENSIONS = new Set([
  ".crdownload",
  ".part",
  ".download",
  ".dmg",
  ".pkg",
  ".tmp",
]);

export interface HotFileStat {
  inodeKey: string;
  mtimeMs: number;
  size?: number;
}

export interface HotFile {
  // True only when the observed path was already canonical.
  directPath?: boolean;
  path: string;
  fileName: string;
  ext: string;
  tier: HotFileTier;
  sources: HotFileSource[];
  firstSeenMs: number;
  lastSeenMs: number;
  t0SeenMs: number | null;
  sourceEdges: string[];
  stat: HotFileStat | null;
  recommended: boolean;
  openedAtMs: number | null;
  modifiedAtMs: number | null;
  context?: string | undefined;
  ephemeralExpiresAtMs?: number | undefined;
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
  openedAtMs?: number | undefined;
  modifiedAtMs?: number | undefined;
  context?: string | undefined;
  allowedTempDir?: string | undefined;
}

function utf8Bytes(value: string) {
  return Buffer.byteLength(value, "utf8");
}

export function clipBytes(text: string, bytes: number, jsonBytes = Infinity) {
  if (jsonBytes === Infinity && utf8Bytes(text) <= bytes) return text;
  let end = 0;
  for (const ch of text) {
    bytes -= Buffer.byteLength(ch);
    if (jsonBytes !== Infinity) jsonBytes -= Buffer.byteLength(JSON.stringify(ch)) - 2;
    if (bytes < 0 || jsonBytes < 0) break;
    end += ch.length;
  }
  return text.slice(0, end);
}

export function hotFileRejection(
  path: string,
  {
    homeDirectory,
    tmpDirectories,
    allowedTempDir,
  }: {
    homeDirectory: string;
    tmpDirectories: readonly string[];
    allowedTempDir?: string;
  }
): HotFileRejection | null {
  if (!isAbsolute(path)) return "not_absolute";
  const name = basename(path);
  if (
    utf8Bytes(path) > HOT_POOL_MAX_PATH_BYTES ||
    utf8Bytes(name) > HOT_POOL_MAX_NAME_BYTES
  )
    return "too_long";
  const caches = `${homeDirectory}${sep}Library${sep}Caches`;
  const clipOk =
    allowedTempDir !== undefined &&
    dirname(path) === allowedTempDir &&
    extname(name).toLowerCase() === ".png";
  for (const root of [
    ...tmpDirectories,
    "/tmp",
    "/private/tmp",
    "/var/folders",
    "/private/var/folders",
    caches,
  ]) {
    if (clipOk && root !== caches) continue;
    if (path === root || path.startsWith(`${root}${sep}`)) return "excluded_directory";
  }
  if (
    path.includes("/Library/Caches/") ||
    (!clipOk &&
      path.includes("/Library/Containers/") &&
      (path.includes("/Data/tmp/") || path.includes("/Data/Temp/")))
  )
    return "excluded_directory";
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
    (entry.context ? utf8Bytes(entry.context) : 0) +
    entry.sourceEdges.reduce((sum, edge) => sum + utf8Bytes(edge), 0)
  );
}

export class HotFilePool {
  readonly #clock: MainClock;
  readonly #homeDirectory: string;
  readonly #tmpDirectories: readonly string[];
  readonly #maxEntries: number;
  readonly #maxBytes: number;
  // Insertion order is least recently seen first. Refresh by deleting before reinsertion.
  readonly #entries = new Map<string, HotFile>();
  readonly #ephemeral = new Set<string>();
  #bytes = 0;
  #rev = 0;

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

  get rev() {
    return this.#rev;
  }

  admit({
    path,
    source,
    sourceEdge,
    openedAtMs,
    modifiedAtMs,
    context,
    allowedTempDir,
  }: HotFileAdmission): HotFile | HotFileRejection {
    const rejection = hotFileRejection(path, {
      homeDirectory: this.#homeDirectory,
      tmpDirectories: this.#tmpDirectories,
      ...(allowedTempDir !== undefined ? { allowedTempDir } : {}),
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
    if (existing) this.#remove(path);
    const fileName = existing?.fileName ?? basename(path);
    const sources = existing?.sources ?? [];
    const edges = existing?.sourceEdges ?? [];
    const previousOpen = existing?.openedAtMs ?? null;
    const entry: HotFile = {
      ...existing,
      path,
      fileName,
      ext: existing?.ext ?? extname(fileName).slice(1).toLowerCase(),
      tier: existing?.tier === "T0" ? "T0" : tier,
      sources: sources.includes(source) ? sources : [...sources, source],
      firstSeenMs: existing?.firstSeenMs ?? now,
      lastSeenMs: now,
      t0SeenMs: tier === "T0" ? now : (existing?.t0SeenMs ?? null),
      sourceEdges:
        edge && !edges.includes(edge)
          ? [...edges, edge].slice(-HOT_POOL_MAX_EDGES)
          : edges,
      // A new T0 event may replace a file at the same path. Probe its identity again.
      stat: tier === "T0" ? null : (existing?.stat ?? null),
      recommended: existing?.recommended ?? false,
      openedAtMs:
        opened === null ? previousOpen : Math.max(previousOpen ?? opened, opened),
      modifiedAtMs: modifiedAtMs ?? existing?.modifiedAtMs ?? null,
      ...(context?.trim()
        ? { context: clipBytes(context.trim(), HOT_POOL_MAX_CONTEXT_BYTES) }
        : existing?.context
          ? { context: existing.context }
          : {}),
      ...(allowedTempDir !== undefined
        ? { ephemeralExpiresAtMs: now + EPHEMERAL_CLIPBOARD_SHOT_TTL_MS }
        : {}),
    };
    this.#insert(entry);
    this.#rev += 1;
    return entry;
  }

  get(path: string): HotFile | undefined {
    const entry = this.#entries.get(path);
    if (!entry) return undefined;
    const now = this.#clock.now();
    if (
      now - entry.lastSeenMs > HOT_POOL_MAX_AGE_MS ||
      (entry.ephemeralExpiresAtMs !== undefined && now >= entry.ephemeralExpiresAtMs)
    ) {
      this.#remove(path);
      return undefined;
    }
    return entry;
  }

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

  setContext(path: string, context: string): boolean {
    const entry = this.#entries.get(path);
    const clipped = entry ? clipBytes(context.trim(), HOT_POOL_MAX_CONTEXT_BYTES) : "";
    if (!entry || !clipped) return false;
    this.#bytes += utf8Bytes(clipped) - (entry.context ? utf8Bytes(entry.context) : 0);
    entry.context = clipped;
    this.#evictOverflow();
    return true;
  }

  markRecommended(path: string) {
    const entry = this.#entries.get(path);
    if (entry) entry.recommended = true;
  }

  remove(path: string) {
    this.#remove(path);
  }

  clear() {
    this.#entries.clear();
    this.#ephemeral.clear();
    this.#bytes = 0;
    this.#rev += 1;
  }

  #insert(entry: HotFile) {
    this.#entries.set(entry.path, entry);
    if (entry.ephemeralExpiresAtMs !== undefined) {
      this.#ephemeral.add(entry.path);
      while (this.#ephemeral.size > EPHEMERAL_CLIPBOARD_SHOT_MAX_COUNT)
        this.#remove(this.#ephemeral.values().next().value!);
    }
    this.#bytes += entryBytes(entry);
    this.#evictOverflow();
  }

  #evictOverflow() {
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
    this.#ephemeral.delete(path);
    this.#bytes -= entryBytes(entry);
    this.#rev += 1;
  }

  #expire(now: number) {
    for (const [path, entry] of this.#entries) {
      if (now - entry.lastSeenMs <= HOT_POOL_MAX_AGE_MS) break;
      this.#remove(path);
    }
    for (const path of this.#ephemeral) {
      const entry = this.#entries.get(path);
      if (
        entry?.ephemeralExpiresAtMs !== undefined &&
        now >= entry.ephemeralExpiresAtMs
      )
        this.#remove(path);
    }
  }
}
