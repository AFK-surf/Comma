// The desktop working set: what this person has had in front lately, as a behaviour trail in Main's memory only. It
// is built from events Main already has (a focused window's local document, a strong anchor of a page, a copied
// file): no new Accessibility read, no window title, nothing written and nothing sent. Lane F reads it to rank a
// document just in front for its T1 ranker and to tell it `front_ago_sec`; lanes T and R may read it later.
//
// Two kinds of link are kept apart:
//   - weak (ordering only, never identity): the resource was in front, the person switched to it, copied it;
//   - strong (identity; reserved, nothing sets one yet): an authorized thread, a verified attachment, a choice the
//     person made. Later lanes add them with their own authority.
//
// Bounded: at most `WORKING_SET_MAX_ENTRIES` resources of at most `WORKING_SET_MAX_KEY_BYTES` each, the least recently
// in front dropped first; `clear` forgets everything (another account, workspace or authorization epoch, the sensor
// off).
import type { MainClock } from "../clock";

export const WORKING_SET_MAX_ENTRIES = 256;
export const WORKING_SET_MAX_KEY_BYTES = 1_024;
/** How long a resource stays in the working set after it was last in front. */
export const WORKING_SET_RETENTION_MS = 24 * 60 * 60 * 1000;

export type WorkingSetResource =
  /** A local file, by its canonical path. */
  | { kind: "file"; key: string }
  /** A strong anchor of lanes T and R (`anchor-trigger.ts`), by its anchor key. */
  | { kind: "anchor"; key: string };

/** Weak links order resources; strong links say what a resource is (reserved for later lanes). */
export type WorkingSetLink =
  | { strength: "weak"; reason: "front" | "switch" | "clipboard" }
  | {
      strength: "strong";
      reason: "authorized_thread" | "verified_attachment" | "person_selected";
      to: string;
    };

export interface WorkingSetEntry {
  resource: WorkingSetResource;
  /** The app it was in front in (a bundle id), when known. */
  appBundleId: string | null;
  firstFrontMs: number;
  lastFrontMs: number;
  /** How often the person came back to it. */
  switches: number;
  links: WorkingSetLink[];
}

const MAX_LINKS = 8;

export class WorkingSet {
  readonly #clock: MainClock;
  /** Least recently in front first (an entry moves to the end when it comes to front). */
  readonly #entries = new Map<string, WorkingSetEntry>();
  #front: string | undefined;

  constructor(clock: MainClock) {
    this.#clock = clock;
  }

  get size() {
    return this.#entries.size;
  }

  /** `resource` is in front now (a focus showed it); null when the front shows none. */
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

  /** The person copied this file: a weak link, without bringing it to front. */
  noteClipboard(path: string) {
    const entry = this.#entries.get(`file:${path}`);
    if (entry)
      entry.links = withLink(entry.links, { strength: "weak", reason: "clipboard" });
  }

  /** Milliseconds since the file at `path` was last in front, or null when the working set does not know it. */
  frontAgoMs(path: string): number | null {
    const entry = this.#entries.get(`file:${path}`);
    if (!entry) return null;
    const ago = this.#clock.now() - entry.lastFrontMs;
    return ago > WORKING_SET_RETENTION_MS ? null : Math.max(0, ago);
  }

  /** The resources in front within `withinMs`, most recent first. */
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

/** Adds `link` once, keeping the latest `MAX_LINKS`. */
function withLink(links: WorkingSetLink[], link: WorkingSetLink) {
  const same = (other: WorkingSetLink) =>
    JSON.stringify(other) === JSON.stringify(link);
  return [...links.filter((other) => !same(other)), link].slice(-MAX_LINKS);
}
