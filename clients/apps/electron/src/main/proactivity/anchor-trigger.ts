// Lanes T and R on this device (REQ-TR-01, REQ-TR-06, REQ-ARCH-01/03, REQ-SENS-05): which of the six strong anchors
// the focused window shows, the natural breakpoints at them, and the one trigger that leaves this Mac for them. All of
// it is local and synchronous (well under 5 ms): a URL is parsed with `new URL()` and exact host and path grammar, never
// a fuzzy pattern over text, and the trigger carries only `{workspace_id, anchor_type, anchor_key, breakpoint_kind,
// device_id, auth_epoch, client_ts}` — no URL, title, excerpt or any text of the screen.

/** The six strong anchor kinds (pr2-contracts §2). */
export const ANCHOR_TYPES = [
  "slack",
  "github",
  "github_run",
  "linear",
  "notion",
  "drive",
] as const;
export type AnchorType = (typeof ANCHOR_TYPES)[number];

export const BREAKPOINT_KINDS = [
  "window_switch",
  "tab_switch",
  "copy_then_switch",
  "idle_pause",
] as const;
export type BreakpointKind = (typeof BREAKPOINT_KINDS)[number];

export interface StrongAnchor {
  type: AnchorType;
  /** The canonical key the server derives the root from (`slack:<host>/<channel>/<ts>`, …). */
  key: string;
  /** Notion and Drive: evidence of a root, never a root of its own; they never claim a ready draft (REQ-TR-01). */
  documentEdge: boolean;
}

export type AnchorRejection =
  | "not_url"
  | "not_https"
  | "userinfo"
  | "port"
  | "unknown_host"
  | "bad_path"
  | "dm_or_private_group_out_of_scope";

export type AnchorParse =
  | { ok: true; anchor: StrongAnchor }
  | { ok: false; reason: AnchorRejection };

const SLACK_HOST = /^([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)\.slack\.com$/;
const SLACK_CHANNEL = /^C[A-Z0-9]{6,}$/;
const SLACK_DM_OR_GROUP = /^[DG][A-Z0-9]{6,}$/;
const SLACK_PERMALINK_TS = /^p(\d{7,20})$/;
const SLACK_THREAD_TS = /^\d{1,14}\.\d{6}$/;
const GITHUB_OWNER = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/;
const GITHUB_REPO = /^[A-Za-z0-9._-]{1,100}$/;
const POSITIVE_INTEGER = /^[1-9]\d{0,15}$/;
const LINEAR_SLUG = /^[a-z0-9][a-z0-9-]{0,63}$/;
const LINEAR_ISSUE = /^([A-Za-z][A-Za-z0-9]{0,15})-([1-9]\d{0,15})$/;
const NOTION_ID = /([0-9a-fA-F]{32})$/;
const DRIVE_FILE_ID = /^[A-Za-z0-9_-]{20,128}$/;
const DOCS_KINDS = new Set(["document", "spreadsheets", "presentation"]);

const reject = (reason: AnchorRejection): AnchorParse => ({ ok: false, reason });
const accept = (type: AnchorType, key: string): AnchorParse => ({
  ok: true,
  anchor: { type, key, documentEdge: type === "notion" || type === "drive" },
});

/** The path's segments, decoded; null when one does not decode or is empty (a `//`). */
function segments(pathname: string): string[] | null {
  const parts = pathname.split("/").slice(1);
  if (parts.at(-1) === "") parts.pop();
  try {
    const decoded = parts.map((part) => decodeURIComponent(part));
    return decoded.every((part) => part !== "" && !part.includes("/")) ? decoded : null;
  } catch {
    return null;
  }
}

/**
 * The strong anchor a URL names, by the formal grammar of pr2-contracts §2, or why it names none. Only `https:`, no
 * user info, no port, exact hosts; the query and fragment are ignored except Slack's `thread_ts`.
 */
export function parseStrongAnchor(raw: string): AnchorParse {
  if (raw.length > 2_048) return reject("not_url");
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return reject("not_url");
  }
  if (url.protocol !== "https:") return reject("not_https");
  if (url.username !== "" || url.password !== "") return reject("userinfo");
  if (url.port !== "") return reject("port");
  const host = url.hostname;
  const path = segments(url.pathname);
  if (!path) return reject("bad_path");

  const slackHost = SLACK_HOST.exec(host);
  if (slackHost) {
    const [archives, channel, permalink] = path;
    if (path.length !== 3 || archives !== "archives") return reject("bad_path");
    if (SLACK_DM_OR_GROUP.test(channel!))
      return reject("dm_or_private_group_out_of_scope");
    if (!SLACK_CHANNEL.test(channel!)) return reject("bad_path");
    const stamp = SLACK_PERMALINK_TS.exec(permalink!);
    if (!stamp) return reject("bad_path");
    const threadTs = url.searchParams.get("thread_ts");
    let ts: string;
    if (threadTs !== null) {
      if (!SLACK_THREAD_TS.test(threadTs)) return reject("bad_path");
      ts = threadTs;
    } else {
      const digits = stamp[1]!;
      ts = `${digits.slice(0, -6)}.${digits.slice(-6)}`;
    }
    return accept("slack", `slack:${slackHost[1]}/${channel}/${ts}`);
  }

  if (host === "github.com") {
    const [owner, repo, kind, ...rest] = path;
    if (
      !owner ||
      !repo ||
      !GITHUB_OWNER.test(owner) ||
      !GITHUB_REPO.test(repo) ||
      repo === "." ||
      repo === ".."
    )
      return reject("bad_path");
    const repoKey = `${owner.toLowerCase()}/${repo.toLowerCase()}`;
    if ((kind === "pull" || kind === "issues") && rest.length === 1) {
      if (!POSITIVE_INTEGER.test(rest[0]!)) return reject("bad_path");
      return accept("github", `github:${repoKey}/${kind}/${rest[0]}`);
    }
    if (kind === "actions" && rest.length === 2 && rest[0] === "runs") {
      if (!POSITIVE_INTEGER.test(rest[1]!)) return reject("bad_path");
      return accept("github_run", `github_run:${repoKey}/${rest[1]}`);
    }
    return reject("bad_path");
  }

  if (host === "linear.app") {
    const [slug, issue, id] = path;
    if (path.length < 3 || issue !== "issue") return reject("bad_path");
    const workspace = slug!.toLowerCase();
    if (!LINEAR_SLUG.test(workspace)) return reject("bad_path");
    const found = LINEAR_ISSUE.exec(id!);
    if (!found) return reject("bad_path");
    return accept(
      "linear",
      `linear:${workspace}/${found[1]!.toUpperCase()}-${found[2]}`
    );
  }

  if (host === "notion.so" || host === "www.notion.so") {
    const id = path.length > 0 ? NOTION_ID.exec(path.at(-1)!) : null;
    if (!id) return reject("bad_path");
    return accept("notion", `notion:${id[1]!.toLowerCase()}`);
  }

  if (host === "docs.google.com") {
    const [kind, d, fileId] = path;
    if (path.length < 3 || !DOCS_KINDS.has(kind!) || d !== "d")
      return reject("bad_path");
    if (!DRIVE_FILE_ID.test(fileId!)) return reject("bad_path");
    return accept("drive", `drive:${fileId}`);
  }
  if (host === "drive.google.com") {
    const [file, d, fileId] = path;
    if (path.length < 3 || file !== "file" || d !== "d") return reject("bad_path");
    if (!DRIVE_FILE_ID.test(fileId!)) return reject("bad_path");
    return accept("drive", `drive:${fileId}`);
  }

  return reject("unknown_host");
}

/** The whole body of `POST /v1/comma/proactive/anchor-trigger`: nothing else is ever sent (REQ-SENS-05). */
export interface AnchorTriggerBody {
  workspace_id: string;
  anchor_type: AnchorType;
  anchor_key: string;
  breakpoint_kind: BreakpointKind;
  device_id: string;
  auth_epoch: number;
  client_ts: number;
}

/** The body of `POST /v1/comma/proactive/proposals/claim`. */
export interface ClaimBody {
  workspace_id: string;
  anchor_type: AnchorType;
  anchor_key: string;
  device_id: string;
  auth_epoch: number;
  client_ts: number;
}

/** Copies only the whitelisted fields, so nothing else can ride along. */
export function anchorTriggerBody(fields: AnchorTriggerBody): AnchorTriggerBody {
  return {
    workspace_id: fields.workspace_id,
    anchor_type: fields.anchor_type,
    anchor_key: fields.anchor_key,
    breakpoint_kind: fields.breakpoint_kind,
    device_id: fields.device_id,
    auth_epoch: fields.auth_epoch,
    client_ts: fields.client_ts,
  };
}

export function claimBody(fields: ClaimBody): ClaimBody {
  return {
    workspace_id: fields.workspace_id,
    anchor_type: fields.anchor_type,
    anchor_key: fields.anchor_key,
    device_id: fields.device_id,
    auth_epoch: fields.auth_epoch,
    client_ts: fields.client_ts,
  };
}

// -- Breakpoints and presence ------------------------------------------------------------

/** What the sensor's focus says of the place, after the privacy vetoes (a vetoed focus has no URL). */
export interface AnchorObservation {
  /** The focused window's CGWindowID; null when none matched. */
  windowId: number | null;
  /** The focused browser tab's URL, when the sensor read one; null otherwise. */
  url: string | null;
  /** The focused window's frame in screen points, for the display it is on. */
  frame: { x: number; y: number; width: number; height: number } | null;
}

export interface Breakpoint {
  anchor: StrongAnchor;
  kind: BreakpointKind;
  /** Where the person is now (the window they switched to, or the anchor's own for `idle_pause`). */
  frame: AnchorObservation["frame"];
}

/** A natural pause while an anchor stays in front: the person reads, thinks, or waits. */
export const IDLE_PAUSE_MS = 45_000;
/** How long a left anchor is remembered for the T arrival check (longer than the 3-minute window it serves). */
const PRESENCE_KEPT_MS = 10 * 60 * 1000;
const PRESENCE_MAX = 64;

interface Visit {
  anchor: StrongAnchor | null;
  windowId: number | null;
  frame: AnchorObservation["frame"];
  /** The clipboard changed while the person was here. */
  copied: boolean;
  idleFired: boolean;
}

/**
 * Follows the focused place and says when the person reaches a natural breakpoint at a strong anchor: they leave it for
 * another window (`window_switch`) or tab (`tab_switch`), having copied from it (`copy_then_switch`), or stay on it
 * without moving for IDLE_PAUSE_MS (`idle_pause`). It remembers when each anchor was last in front, for REQ-TR-06's
 * arrival check, at most PRESENCE_MAX of them for PRESENCE_KEPT_MS.
 */
export class AnchorPresence {
  #visit: Visit = {
    anchor: null,
    windowId: null,
    frame: null,
    copied: false,
    idleFired: false,
  };
  /** anchor key → when the person left it. */
  readonly #left = new Map<string, number>();
  #visitStartedAt = 0;

  /** A new focus. Returns the breakpoint it makes, if any. */
  observe(observation: AnchorObservation, now: number): Breakpoint | null {
    const parsed = observation.url ? parseStrongAnchor(observation.url) : null;
    const anchor = parsed?.ok ? parsed.anchor : null;
    const previous = this.#visit;
    const sameWindow = observation.windowId === previous.windowId;
    const sameAnchor = anchor?.key === previous.anchor?.key;
    if (sameWindow && sameAnchor) {
      this.#visit = { ...previous, frame: observation.frame ?? previous.frame };
      return null;
    }
    let breakpoint: Breakpoint | null = null;
    if (previous.anchor) {
      this.#remember(previous.anchor.key, now);
      breakpoint = {
        anchor: previous.anchor,
        kind: previous.copied
          ? "copy_then_switch"
          : sameWindow
            ? "tab_switch"
            : "window_switch",
        frame: observation.frame,
      };
    }
    this.#visit = {
      anchor,
      windowId: observation.windowId,
      frame: observation.frame,
      copied: false,
      idleFired: false,
    };
    this.#visitStartedAt = now;
    if (anchor) this.#left.delete(anchor.key);
    return breakpoint;
  }

  /**
   * The person went into a protected window or screen: the anchor in front is left (for the arrival check) but this is
   * no breakpoint of it, and what comes after starts a visit of its own.
   */
  interrupt(now: number) {
    if (this.#visit.anchor) this.#remember(this.#visit.anchor.key, now);
    this.#visit = {
      anchor: null,
      windowId: null,
      frame: null,
      copied: false,
      idleFired: false,
    };
  }

  /** The clipboard changed (its count moved): a copy from the place in front. */
  noteClipboardChange() {
    if (this.#visit.anchor) this.#visit.copied = true;
  }

  /** The anchor in front has been still IDLE_PAUSE_MS: its one `idle_pause`, or null. */
  idle(now: number): Breakpoint | null {
    const visit = this.#visit;
    if (!visit.anchor || visit.idleFired || now - this.#visitStartedAt < IDLE_PAUSE_MS)
      return null;
    visit.idleFired = true;
    return { anchor: visit.anchor, kind: "idle_pause", frame: visit.frame };
  }

  /** When the current visit's idle pause falls due (ms from now), or null when there is none to wait for. */
  idleDueIn(now: number): number | null {
    const visit = this.#visit;
    if (!visit.anchor || visit.idleFired) return null;
    return Math.max(0, this.#visitStartedAt + IDLE_PAUSE_MS - now);
  }

  /** Whether the anchor is in front now (not merely left a moment ago). */
  inFront(anchorKey: string): boolean {
    return this.#visit.anchor?.key === anchorKey;
  }

  /** How long ago the person left the anchor: 0 while it is in front; Infinity when not seen (or long ago). */
  leftAgoMs(anchorKey: string, now: number): number {
    if (this.#visit.anchor?.key === anchorKey) return 0;
    const left = this.#left.get(anchorKey);
    if (left === undefined || now - left > PRESENCE_KEPT_MS)
      return Number.POSITIVE_INFINITY;
    return now - left;
  }

  /** The focused window's frame and CGWindowID, where proposal rows go. */
  get currentFrame() {
    return this.#visit.frame;
  }

  get currentWindowId() {
    return this.#visit.windowId;
  }

  /** The focused window moved or was resized (no breakpoint: the same place). */
  moved(windowId: number, frame: NonNullable<AnchorObservation["frame"]>) {
    if (this.#visit.windowId === windowId) this.#visit = { ...this.#visit, frame };
  }

  /** Another account, workspace or epoch: nothing of the old one is remembered. */
  reset() {
    this.#visit = {
      anchor: null,
      windowId: null,
      frame: null,
      copied: false,
      idleFired: false,
    };
    this.#left.clear();
    this.#visitStartedAt = 0;
  }

  #remember(key: string, now: number) {
    this.#left.delete(key);
    this.#left.set(key, now);
    for (const [old, at] of this.#left)
      if (this.#left.size > PRESENCE_MAX || now - at > PRESENCE_KEPT_MS)
        this.#left.delete(old);
      else break;
  }
}

// -- Authorization epoch ------------------------------------------------------------------

/**
 * REQ-ARCH-03: the authorization epoch of lanes T and R. Any change of who or what is allowed (account, workspace,
 * sensor, automatic messages) moves it: every request started under the old one is aborted at once, and an answer that
 * still arrives is refused because its epoch is no longer current.
 */
export class AuthEpochFence {
  #epoch = 0;
  #controller = new AbortController();

  get epoch() {
    return this.#epoch;
  }

  /** The signal of the current epoch: it aborts when the epoch moves. */
  get signal() {
    return this.#controller.signal;
  }

  isCurrent(epoch: number) {
    return epoch === this.#epoch;
  }

  /** Moves the epoch and aborts everything in flight. Returns the new epoch. */
  bump() {
    this.#epoch++;
    const old = this.#controller;
    this.#controller = new AbortController();
    old.abort(new DOMException("The authorization epoch moved.", "AbortError"));
    return this.#epoch;
  }
}
