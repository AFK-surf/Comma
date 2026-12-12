// In-memory recent activity. Weak links rank candidates but cannot establish identity.
import type { MainClock } from "../clock";

export const WORKING_SET_MAX_ENTRIES = 256;
export const WORKING_SET_MAX_KEY_BYTES = 1_024;
export const WORKING_SET_RETENTION_MS = 24 * 60 * 60 * 1000;

export type WorkingSetResource =
  | { kind: "file"; key: string }
  | { kind: "anchor"; key: string };

export type WorkingSetLink =
  | { strength: "weak"; reason: "front" | "switch" | "clipboard" }
  | {
      strength: "strong";
      reason: "authorized_thread" | "verified_attachment" | "person_selected";
      to: string;
    };

export interface WorkingSetEntry {
  resource: WorkingSetResource;
  appBundleId: string | null;
  firstFrontMs: number;
  lastFrontMs: number;
  switches: number;
  links: WorkingSetLink[];
}

const MAX_LINKS = 8;

export class WorkingSet {
  readonly #clock: MainClock;
  readonly #entries = new Map<string, WorkingSetEntry>();
  #front: string | undefined;

  constructor(clock: MainClock) {
    this.#clock = clock;
  }

  get size() {
    return this.#entries.size;
  }

  observeFront(resource: WorkingSetResource | null, appBundleId: string | null = null) {
    const now = this.#clock.now();
    if (!resource) {
      this.#front = undefined;
      return;
    }
    if (Buffer.byteLength(resource.key, "utf8") > WORKING_SET_MAX_KEY_BYTES) return;
    const id = `${resource.kind}:${resource.key}`;
    const existing = this.#entries.get(id);
    const cameBack = existing !== undefined && this.#front !== id;
    this.#entries.delete(id);
    this.#entries.set(id, {
      resource,
      appBundleId: appBundleId ?? existing?.appBundleId ?? null,
      firstFrontMs: existing?.firstFrontMs ?? now,
      lastFrontMs: now,
      switches: (existing?.switches ?? 0) + (cameBack ? 1 : 0),
      links: withLink(existing?.links ?? [], {
        strength: "weak",
        reason: cameBack ? "switch" : "front",
      }),
    });
    this.#front = id;
    this.#expire(now);
  }

  noteClipboard(path: string) {
    const entry = this.#entries.get(`file:${path}`);
    if (entry)
      entry.links = withLink(entry.links, { strength: "weak", reason: "clipboard" });
  }

  frontAgoMs(path: string): number | null {
    const entry = this.#entries.get(`file:${path}`);
    if (!entry) return null;
    const ago = this.#clock.now() - entry.lastFrontMs;
    return ago > WORKING_SET_RETENTION_MS ? null : Math.max(0, ago);
  }

  recent(withinMs: number): WorkingSetEntry[] {
    const now = this.#clock.now();
    return [...this.#entries.values()]
      .filter((entry) => now - entry.lastFrontMs <= withinMs)
      .toReversed();
  }

  clear() {
    this.#entries.clear();
    this.#front = undefined;
  }

  #expire(now: number) {
    for (const [id, entry] of this.#entries) {
      if (
        this.#entries.size <= WORKING_SET_MAX_ENTRIES &&
        now - entry.lastFrontMs <= WORKING_SET_RETENTION_MS
      )
        break;
      this.#entries.delete(id);
    }
  }
}

function withLink(links: WorkingSetLink[], link: WorkingSetLink) {
  const same = (other: WorkingSetLink) =>
    JSON.stringify(other) === JSON.stringify(link);
  return [...links.filter((other) => !same(other)), link].slice(-MAX_LINKS);
}
