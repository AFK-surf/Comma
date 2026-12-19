import { constants } from "node:fs";
import { lstat, open, realpath } from "node:fs/promises";
import { basename, isAbsolute, sep } from "node:path";

import type { AnchorType, StrongAnchor } from "./anchor-trigger";
import { clipBytes, type HotFile } from "./hot-file-pool";
import { redactSensitiveTextSafe } from "./scope-and-veto";

export type Companion = { anchor_type: AnchorType; anchor_key: string };
export type LocalDoc = { name: string; excerpt: string };
export type DocSource = (signal: AbortSignal) => Promise<LocalDoc[]>;

// The server accepts narrower Slack and Linear keys than the local URL parser.
export function fitsAnchorKey({ type, key }: StrongAnchor) {
  if (type === "slack") return key.length <= 256 && /\/\d{1,12}\.\d{6}$/.test(key);
  if (type === "linear") return /\/[A-Z][A-Z0-9]{0,9}-\d{1,9}$/.test(key);
  return true;
}

export class CompanionHistory {
  readonly #visits = new Map<string, { type: AnchorType; at: number }>();

  clear() {
    this.#visits.clear();
  }

  // Only the strong anchor that made a breakpoint, never the observation or its URL.
  visit(anchor: StrongAnchor, at: number) {
    if (anchor.documentEdge || anchor.type === "desktop_note" || !fitsAnchorKey(anchor))
      return;
    const { type, key } = anchor;
    this.#visits.delete(key);
    this.#visits.set(key, { type, at });
    if (this.#visits.size > 8) this.#visits.delete(this.#visits.keys().next().value!);
  }

  recent(primary: string, now: number): Companion[] {
    const out: Companion[] = [];
    for (const [key, { type, at }] of this.#visits) {
      if (now < at || now - at >= 600_000) this.#visits.delete(key);
      else if (key !== primary) out.unshift({ anchor_type: type, anchor_key: key });
    }
    return out.slice(0, 3);
  }
}

// Count escapes, quotes, commas and brackets as they appear on the wire.
export function boundedDocs(docs: readonly LocalDoc[]): LocalDoc[] {
  const out: LocalDoc[] = [];
  for (const doc of docs.slice(0, 2)) {
    const name = clipBytes(doc.name, 128);
    const left =
      8192 - Buffer.byteLength(JSON.stringify([...out, { name, excerpt: "" }]));
    const excerpt = clipBytes(doc.excerpt, 4096, left);
    if (name && excerpt) out.push({ name, excerpt });
  }
  return out;
}

export function allowedDocRoot(path: string, home: string) {
  return (
    path.length <= 1024 &&
    path.startsWith("/") &&
    path !== "/" &&
    path !== home &&
    !home.startsWith(path + "/") &&
    path !== "/Volumes" &&
    !/^\/(?:etc|System|private|var|tmp|usr|bin|sbin|dev)(?:\/|$)/i.test(path) &&
    !path
      .split("/")
      .some((part) => part.startsWith(".") || part.toLowerCase() === "library")
  );
}

export async function authorizedDocFolder(path: string | null, home: string) {
  if (!path || !allowedDocRoot(path, home)) return null;
  try {
    return (await realpath(path)) === path && (await lstat(path)).isDirectory()
      ? path
      : null;
  } catch {
    return null;
  }
}

const sensitive = /\.env|secret|token|key|credential|password|\.pem|\.p12/i;
const maxBytes = 256 * 1024;
const readFlags = constants.O_RDONLY | constants.O_NONBLOCK | constants.O_NOFOLLOW;
const age = 30 * 60_000;

function redact(text: string, path: string) {
  const clean = text
    .slice(0, 8192)
    .replace(
      /-----BEGIN [^-\r\n]*PRIVATE KEY-----[\s\S]*?(?:-----END [^-\r\n]*PRIVATE KEY-----|$)/gi,
      "[redacted]"
    );
  if (/\.csv$/i.test(path)) {
    const header = text.trimStart().split(/[\r\n]/, 1)[0]!;
    if (/(?:key|token|secret|password|credential)["' ]*(?:,|$)/i.test(header))
      return "";
  }
  const redacted = redactSensitiveTextSafe(
    clean.replace(
      /^.*(?:key|token|secret|password|credential|authorization)["'\s]*[:=]\s*.*$/gim,
      "[redacted]"
    )
  );
  return redacted.ok ? redacted.text : "";
}

// Candidates must already have passed Lane F's path exclusions. A pool entry is never consent.
export async function collectAuthorizedLocalDocs(
  files: readonly Pick<HotFile, "path" | "lastSeenMs" | "openedAtMs" | "t0SeenMs">[],
  roots: () => readonly string[],
  now: number,
  signal: AbortSignal
): Promise<LocalDoc[]> {
  const allowed = (path: string, consent = roots()) =>
    !signal.aborted &&
    consent.some((root) => isAbsolute(root) && path.startsWith(root + sep));
  const recent = (time: number | null) =>
    time !== null && time <= now && now - time <= age;
  const seen = new Set<string>();
  const docs: (LocalDoc & { path: string; valid: () => Promise<boolean> })[] = [];
  const consent = roots();
  const candidates = files
    .toSorted((a, b) => b.lastSeenMs - a.lastSeenMs)
    .filter(({ path }) => {
      const name = basename(path);
      if (
        !allowed(path, consent) ||
        seen.has(path) ||
        path.split(sep).some((part) => part.startsWith(".")) ||
        sensitive.test(name) ||
        !/\.(md|txt|rst|csv)$/i.test(name)
      )
        return false;
      seen.add(path);
      return true;
    });
  for (const { path, openedAtMs, t0SeenMs } of candidates.slice(0, 8)) {
    if (docs.length === 2 || signal.aborted) break;
    try {
      if (!allowed(path) || (await realpath(path)) !== path || !allowed(path)) continue;
      const s = await lstat(path, { bigint: true });
      if (
        !s.isFile() ||
        s.nlink !== 1n ||
        !s.blocks ||
        s.size > maxBytes ||
        ![Number(s.mtimeMs), openedAtMs, t0SeenMs].some(recent)
      )
        continue;
      if (!allowed(path)) continue;
      const file = await open(path, readFlags);
      try {
        const valid = async (stat = lstat(path, { bigint: true })) => {
          const current = await stat;
          return (
            current.dev === s.dev &&
            current.ino === s.ino &&
            current.ctimeNs === s.ctimeNs &&
            (await realpath(path)) === path &&
            allowed(path)
          );
        };
        if (!(await valid(file.stat({ bigint: true })))) continue;
        const buf = Buffer.alloc(Number(s.size) + 1);
        if ((await file.read(buf)).bytesRead !== Number(s.size)) continue;
        const text = new TextDecoder("utf-8", { fatal: true }).decode(
          buf.subarray(0, -1)
        );
        if (!text.trim() || text.includes("\0")) continue;
        const excerpt = redact(text, path);
        if (excerpt.trim()) docs.push({ path, name: basename(path), excerpt, valid });
      } finally {
        await file.close();
      }
    } catch {
      /* An unreadable, missing or invalid file contributes nothing. */
    }
  }
  const valid = await Promise.all(docs.map((doc) => doc.valid().catch(() => false)));
  return boundedDocs(docs.filter((doc, i) => valid[i] && allowed(doc.path)));
}
