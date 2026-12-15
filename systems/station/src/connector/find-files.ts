// Fast read-only metadata file search (`find_files`). Never reads file contents, OCR, or clipboard.
// On macOS, queries Spotlight via `/usr/bin/mdfind -onlyin <home>` without passing protected folders
// (Desktop/Documents/Downloads) to avoid remote TCC prompts.
import { execFile } from "node:child_process";
import { realpathSync } from "node:fs";
import { lstat, realpath } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, extname, relative, resolve, sep } from "node:path";
import { Effect } from "effect";
import { pathInsideRoot } from "./fs-methods.ts";

export const FIND_FILES_MAX_QUERY_BYTES = 160;
export const FIND_FILES_DEFAULT_LIMIT = 8;
export const FIND_FILES_MAX_LIMIT = 20;
export const FIND_FILES_MAX_RECENT_HOURS = 8760;
export const FIND_FILES_TIMEOUT_MS = 2_000;
export const FIND_FILES_MAX_STAT_CANDIDATES = 80;
const STAT_CONCURRENCY = 8;
const SPOTLIGHT_MAX_BUFFER_BYTES = 512 * 1024;
const DEFAULT_RECENT_DAYS_SECONDS = 30 * 24 * 3600;
const ATTR_SEP = "   kMDItemFSContentChangeDate = ";

export const FILE_KINDS = ["any", "image", "document", "screenshot", "video", "audio"] as const;
export type FileKind = (typeof FILE_KINDS)[number];
export type ResolvedFileKind = Exclude<FileKind, "any"> | "other";
export type FindFileEntry = { path: string; name: string; size_bytes: number; modified_at_ms: number; ext: string; kind: ResolvedFileKind };
export type FindFilesResult = { ok: true; files: FindFileEntry[]; truncated: boolean; timed_out: boolean; source: "spotlight" | "unsupported"; note?: string };
export type FindFilesStat = { isFile: boolean; isSymbolicLink: boolean; size: number; mtimeMs: number; realPath?: string };
export type SpotlightOutput = string | { stdout: string; truncated?: boolean };
export type ScheduleTimer = (fn: () => void, ms: number) => () => void;
export type FindFilesDeps = {
  platform?: NodeJS.Platform;
  homeDir?: () => string;
  nowMs?: () => number;
  timeoutMs?: number;
  schedule?: ScheduleTimer;
  runSpotlight?: (args: readonly string[], signal: AbortSignal) => Promise<SpotlightOutput>;
  statFile?: (path: string) => Promise<FindFilesStat | null>;
};

const EXCLUDED_SEGMENTS = new Set([".git", "node_modules", "DerivedData", "tmp"]);
const TEMP_EXTENSIONS = new Set(["crdownload", "part", "download", "tmp"]);
const IMAGE_EXTS = new Set(["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "svg", "avif"]);
const DOC_EXTS = new Set(["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "markdown", "rtf", "csv", "pages", "numbers", "key", "epub", "odt", "ods", "odp"]);
const VIDEO_EXTS = new Set(["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "wmv"]);
const AUDIO_EXTS = new Set(["mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "aiff"]);
const SCREENSHOT_NAME_RE = /(screenshot|screen shot|截屏|屏幕快照)/i;

const extClause = (exts: ReadonlySet<string>) => `(${Array.from(exts, (ext) => `kMDItemFSName == "*.${ext}"c`).join(" || ")})`;

const KIND_PREDICATES: Record<Exclude<FileKind, "any">, string> = {
  image: extClause(IMAGE_EXTS),
  screenshot: `(${extClause(IMAGE_EXTS)} && (kMDItemIsScreenCapture == 1 || kMDItemFSName == "*screenshot*"cd || kMDItemFSName == "*screen shot*"cd || kMDItemFSName == "*截屏*"cd || kMDItemDisplayName == "*截屏*"cd || kMDItemFSName == "*屏幕快照*"cd || kMDItemDisplayName == "*屏幕快照*"cd))`,
  document: extClause(DOC_EXTS),
  video: extClause(VIDEO_EXTS),
  audio: extClause(AUDIO_EXTS),
};

const defaultSchedule: ScheduleTimer = (fn, ms) => { const t = setTimeout(fn, Math.max(1, ms)); return () => clearTimeout(t); };

/** Escapes a literal for a Spotlight double-quoted wildcard value to prevent predicate injection. */
export const escapeSpotlightLiteral = (raw: string) => raw.replace(/[\x00-\x1f\x7f]/g, " ").replace(/([\\"*?])/g, "\\$1");

function intInRange(value: unknown, name: string, min: number, max: number): number | undefined {
  if (value === undefined || value === null) return undefined;
  if (typeof value !== "number" || !Number.isInteger(value) || value < min || value > max) throw new Error(`${name} must be an integer between ${min} and ${max}`);
  return value;
}

function parseParams(params: Record<string, unknown>) {
  let query = "";
  if (params.query !== undefined && params.query !== null) {
    if (typeof params.query !== "string") throw new Error("query must be a string");
    if (params.query.includes("\0")) throw new Error("query must not contain NUL bytes");
    query = params.query.trim();
    if (Buffer.byteLength(query, "utf8") > FIND_FILES_MAX_QUERY_BYTES) throw new Error(`query exceeds ${FIND_FILES_MAX_QUERY_BYTES} bytes`);
  }
  let kind: FileKind = "any";
  if (params.kind !== undefined && params.kind !== null && params.kind !== "") {
    if (typeof params.kind !== "string" || !(FILE_KINDS as readonly string[]).includes(params.kind)) throw new Error(`kind must be one of: ${FILE_KINDS.join(", ")}`);
    kind = params.kind as FileKind;
  }
  return { query, kind, recentHours: intInRange(params.recent_hours, "recent_hours", 1, FIND_FILES_MAX_RECENT_HOURS), limit: intInRange(params.limit, "limit", 1, FIND_FILES_MAX_LIMIT) ?? FIND_FILES_DEFAULT_LIMIT };
}

export function buildSpotlightArgs(homeDir: string, query: string, kind: FileKind, recentHours?: number): string[] {
  const clauses = ['kMDItemContentTypeTree != "public.folder"'];
  if (query !== "") {
    const escaped = escapeSpotlightLiteral(query);
    clauses.push(`(kMDItemFSName == "*${escaped}*"cd || kMDItemDisplayName == "*${escaped}*"cd)`);
  }
  if (kind !== "any") clauses.push(KIND_PREDICATES[kind]);
  if (recentHours !== undefined) clauses.push(`kMDItemFSContentChangeDate >= $time.now(-${recentHours * 3600})`);
  else if (query === "" && kind === "any") clauses.push(`kMDItemFSContentChangeDate >= $time.now(-${DEFAULT_RECENT_DAYS_SECONDS})`);
  return ["-onlyin", homeDir, "-attr", "kMDItemFSContentChangeDate", clauses.join(" && ")];
}

function parseSpotlightLine(line: string): { path: string; changedMs: number } | null {
  const idx = line.lastIndexOf(ATTR_SEP);
  if (idx < 0) return line.trim() ? { path: line.trim(), changedMs: 0 } : null;
  const rawPath = line.slice(0, idx).trim();
  if (!rawPath) return null;
  const rawDate = line.slice(idx + ATTR_SEP.length).trim();
  const parsed = rawDate === "(null)" ? Number.NaN : Date.parse(rawDate);
  return { path: rawPath, changedMs: Number.isFinite(parsed) ? parsed : 0 };
}

const normalizedExt = (name: string) => extname(name).toLowerCase().replace(/^\./, "");

function classifyKind(name: string, ext: string, filter: FileKind): ResolvedFileKind {
  if (IMAGE_EXTS.has(ext)) return filter === "screenshot" || SCREENSHOT_NAME_RE.test(name) ? "screenshot" : "image";
  if (DOC_EXTS.has(ext)) return "document";
  if (VIDEO_EXTS.has(ext)) return "video";
  if (AUDIO_EXTS.has(ext)) return "audio";
  return "other";
}

const matchesKind = (fileKind: ResolvedFileKind, filter: FileKind) =>
  filter === "any" || (filter === "image" ? fileKind === "image" || fileKind === "screenshot" : fileKind === filter);

function isAllowedCandidate(homeDir: string, rawPath: string): string | null {
  const resolved = resolve(rawPath);
  if (!pathInsideRoot(homeDir, resolved) || resolved === homeDir) return null;
  const parts = relative(homeDir, resolved).split(sep).filter(Boolean);
  if (parts.length === 0) return null;
  if (parts[0] === "Library" && parts[1] !== "Mobile Documents" && parts[1] !== "CloudStorage") return null;
  for (const part of parts) {
    if (part.startsWith(".") || EXCLUDED_SEGMENTS.has(part)) return null;
  }
  return TEMP_EXTENSIONS.has(normalizedExt(parts[parts.length - 1]!)) ? null : resolved;
}

function relevanceScore(name: string, query: string): number {
  if (query === "") return 0;
  const n = name.toLowerCase();
  const q = query.toLowerCase();
  return n === q ? 3 : n.startsWith(q) ? 2 : n.includes(q) ? 1 : 0;
}

function withDeadline<T>(ms: number, work: Promise<T>, schedule: ScheduleTimer): Promise<{ timedOut: true } | { timedOut: false; value: T }> {
  let cancel: (() => void) | undefined;
  return Promise.race([
    work.then((value) => ({ timedOut: false as const, value })),
    new Promise<{ timedOut: true }>((res) => { cancel = schedule(() => res({ timedOut: true }), ms); }),
  ]).finally(() => { cancel?.(); });
}

function defaultRunSpotlight(args: readonly string[], signal: AbortSignal): Promise<{ stdout: string; truncated: boolean }> {
  return new Promise((res, rej) => {
    execFile("/usr/bin/mdfind", [...args], { encoding: "utf8", maxBuffer: SPOTLIGHT_MAX_BUFFER_BYTES, signal, killSignal: "SIGKILL" }, (error, stdout) => {
      if (!error) return res({ stdout, truncated: false });
      if ((error as NodeJS.ErrnoException).code === "ERR_CHILD_PROCESS_STDIO_MAXBUFFER" && typeof stdout === "string") {
        return res({ stdout, truncated: true });
      }
      rej(error);
    });
  });
}

async function defaultStatFile(path: string): Promise<FindFilesStat | null> {
  try {
    const info = await lstat(path);
    if (info.isSymbolicLink() || !info.isFile()) {
      return { isFile: info.isFile(), isSymbolicLink: info.isSymbolicLink(), size: info.size, mtimeMs: info.mtimeMs };
    }
    return { isFile: true, isSymbolicLink: false, size: info.size, mtimeMs: info.mtimeMs, realPath: await realpath(path) };
  } catch {
    return null;
  }
}

export function findFiles(params: Record<string, unknown>, deps: FindFilesDeps = {}): Effect.Effect<FindFilesResult, Error> {
  return Effect.tryPromise({
    try: async (): Promise<FindFilesResult> => {
      const { query, kind, recentHours, limit } = parseParams(params);
      const currentPlatform = deps.platform ?? process.platform;
      if (currentPlatform !== "darwin") {
        return { ok: true, files: [], truncated: false, timed_out: false, source: "unsupported", note: `fast metadata file search is not supported on ${currentPlatform}` };
      }
      let homeDir = resolve((deps.homeDir ?? homedir)());
      try { homeDir = realpathSync(homeDir); } catch {}
      const nowMs = deps.nowMs ?? Date.now;
      const timeoutMs = deps.timeoutMs ?? FIND_FILES_TIMEOUT_MS;
      const schedule = deps.schedule ?? defaultSchedule;
      const runSpotlight = deps.runSpotlight ?? defaultRunSpotlight;
      const statFile = deps.statFile ?? defaultStatFile;
      const deadline = nowMs() + timeoutMs;
      const controller = new AbortController();
      let timedOut = false;
      const cancelSpotlightTimer = schedule(() => { timedOut = true; controller.abort(); }, timeoutMs);

      let stdout = "";
      let truncated = false;
      try {
        const raw = await runSpotlight(buildSpotlightArgs(homeDir, query, kind, recentHours), controller.signal);
        stdout = typeof raw === "string" ? raw : raw.stdout;
        if (typeof raw !== "string" && raw.truncated) {
          truncated = true;
          stdout = stdout.slice(0, stdout.lastIndexOf("\n") + 1);
        }
      } catch (error) {
        if (timedOut || controller.signal.aborted || (error as { name?: string })?.name === "AbortError") {
          return { ok: true, files: [], truncated: true, timed_out: true, source: "spotlight" };
        }
        throw error;
      } finally {
        cancelSpotlightTimer();
      }

      const seen = new Set<string>();
      const matched: Array<{ path: string; name: string; ext: string; fileKind: ResolvedFileKind; changedMs: number }> = [];
      for (const line of stdout.split("\n")) {
        const parsed = parseSpotlightLine(line);
        const allowed = parsed ? isAllowedCandidate(homeDir, parsed.path) : null;
        if (!allowed || seen.has(allowed)) continue;
        seen.add(allowed);
        const name = basename(allowed);
        const ext = normalizedExt(name);
        const fileKind = classifyKind(name, ext, kind);
        if (!matchesKind(fileKind, kind)) continue;
        matched.push({ path: allowed, name, ext, fileKind, changedMs: parsed!.changedMs });
      }
      matched.sort((a, b) => relevanceScore(b.name, query) - relevanceScore(a.name, query) || b.changedMs - a.changedMs);
      if (matched.length > FIND_FILES_MAX_STAT_CANDIDATES) truncated = true;
      const candidates = matched.slice(0, FIND_FILES_MAX_STAT_CANDIDATES);

      const cutoffMs = recentHours !== undefined ? nowMs() - recentHours * 3600_000 : undefined;
      const entries: FindFileEntry[] = [];
      for (let i = 0; i < candidates.length; i += STAT_CONCURRENCY) {
        const remaining = deadline - nowMs();
        if (remaining <= 0) { timedOut = true; truncated = true; break; }
        const batch = candidates.slice(i, i + STAT_CONCURRENCY);
        const raced = await withDeadline(remaining, Promise.all(batch.map((c) => statFile(c.path).catch(() => null))), schedule);
        if (raced.timedOut) { timedOut = true; truncated = true; break; }
        for (let j = 0; j < batch.length; j++) {
          const item = batch[j]!;
          const info = raced.value[j];
          if (!info || info.isSymbolicLink || !info.isFile) continue;
          if (info.realPath && !pathInsideRoot(homeDir, resolve(info.realPath))) continue;
          if (cutoffMs !== undefined && info.mtimeMs < cutoffMs) continue;
          entries.push({ path: item.path, name: item.name, size_bytes: Math.max(0, Math.trunc(info.size)), modified_at_ms: Math.trunc(info.mtimeMs), ext: item.ext, kind: item.fileKind });
        }
      }

      entries.sort((a, b) => relevanceScore(b.name, query) - relevanceScore(a.name, query) || b.modified_at_ms - a.modified_at_ms || (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
      if (entries.length > limit) truncated = true;
      return { ok: true, files: entries.slice(0, limit), truncated, timed_out: timedOut, source: "spotlight" };
    },
    catch: (e) => (e instanceof Error ? e : new Error(String(e))),
  });
}
