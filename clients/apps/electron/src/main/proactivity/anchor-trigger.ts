// Parse strong anchors locally. Only canonical keys and authorized document excerpts may accompany a trigger.
import { clockTimeoutSignal, type MainClock } from "../clock";
import { boundedDocs, type Companion, type LocalDoc } from "./companion-context";
import { pageOriginHost } from "./scope-and-veto";

export const ANCHOR_TYPES = [
  "slack",
  "feishu",
  "lark",
  "github",
  "github_run",
  "linear",
  "notion",
  "drive",
  "gmail",
  "outlook",
  "desktop_note",
] as const;
export type AnchorType = (typeof ANCHOR_TYPES)[number];

export const BREAKPOINT_KINDS = [
  "window_switch",
  "tab_switch",
  "copy_then_switch",
  "idle_pause",
  "selection_pause",
] as const;
export type BreakpointKind = (typeof BREAKPOINT_KINDS)[number];

export const LOCAL_WRITING_INTENTS = [
  "prd",
  "comparison",
  "summary",
  "reply_draft",
  "prototype",
] as const;
export type LocalWritingIntent = (typeof LOCAL_WRITING_INTENTS)[number];

export interface StrongAnchor {
  type: AnchorType;
  key: string;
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

const SUITE_HOST =
  /^([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)\.(feishu\.cn|larksuite\.com)$/;
const DISCUSSION_PREFIX = new Map([
  ["/messenger/chat", "oc_"],
  ["/messenger/thread", "omt_"],
  ["/messenger/message", "om_"],
  ["/messenger", ""],
]);
const SUITE_ID = /^(?:oc|omt|om)_[A-Za-z0-9_-]{1,128}$/;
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

const OUTLOOK_HOSTS = new Set([
  "outlook.office.com",
  "outlook.office365.com",
  "outlook.live.com",
]);

function parseMailAnchor(raw: string, url: URL): AnchorParse {
  if (Buffer.byteLength(raw, "utf8") > 2_048) return reject("not_url");
  // Check the literal route before URL can remove dot segments or convert backslashes.
  const route = /^https:\/\/([a-z0-9.-]+)(?::443)?(\/[^?#]*)/i.exec(raw);
  if (route?.[1]?.toLowerCase() !== url.hostname || /[\\\s\p{Cc}]/u.test(raw))
    return reject("bad_path");
  const path = route[2]!;
  if (url.hostname === "mail.google.com") {
    if (!/^\/mail\/u\/\d+\/$/.test(path)) return reject("bad_path");
    const match =
      /^#(?:inbox|all|sent|starred|snoozed|drafts|imp|label\/([^/]+))\/([A-Za-z0-9_-]{8,128})$/.exec(
        url.hash
      );
    if (!match) return reject("bad_path");
    if (match[1]) {
      const label = segments("/" + match[1])?.[0];
      if (
        !label ||
        label === "." ||
        label.includes("..") ||
        /\\|\p{Cc}|%[\da-f]{2}/iu.test(label)
      )
        return reject("bad_path");
    }
    return accept("gmail", `gmail:${match[2]}`);
  }

  const match = /^\/mail\/(?:[A-Za-z0-9_-]+\/)*id\/([^/]+)$/.exec(path);
  const id = match && segments("/" + match[1])?.[0];
  if (!id || id.length < 8 || id.length > 256 || !/^[A-Za-z0-9_+-]+={0,2}$/.test(id))
    return reject("bad_path");
  return accept("outlook", `outlook:${id}`);
}

export type SlackChannel = { team: string; host: string; channel: string };

export function slackThread(raw: string) {
  if (raw.length > 2_048 || /[\\\s\p{Cc}]/u.test(raw)) return undefined;
  const web =
    /^https:\/\/app\.slack\.com\/client\/(T[A-Z0-9]{6,31})\/(C[A-Z0-9]{6,31})\/thread\/\2-(\d{1,12}\.\d{6})\/?(?:[?#].*)?$/.exec(
      raw
    );
  if (web) return { team: web[1]!, channel: web[2]!, ts: web[3]! };
}

export function slackArchive(raw: string, verified: SlackChannel) {
  const ref = slackThread(raw);
  const { team, host, channel } = verified;
  if (
    !ref ||
    channel !== ref.channel ||
    team !== ref.team ||
    !SLACK_HOST.test(host + ".slack.com")
  )
    return null;
  return `https://${host}.slack.com/archives/${channel}/p${ref.ts.replace(".", "")}`;
}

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
  if (host === "mail.google.com" || OUTLOOK_HOSTS.has(host))
    return parseMailAnchor(raw, url);
  const suite = SUITE_HOST.exec(host);
  if (suite) {
    // Match the server's literal path and query before URL decoding or path normalization.
    const route = /^https:\/\/([a-z0-9.-]+)(?::443)?(\/[^#]*)/i.exec(raw);
    if (route?.[1]?.toLowerCase() !== host || /[\\\s]/.test(raw))
      return reject("bad_path");
    const type = suite[2] === "feishu.cn" ? "feishu" : "lark";
    const path = route[2]!;
    let id: string;
    if (suite[1] === "applink") {
      const chat = "/client/chat/open?openChatId=";
      const message = "/client/message/open?id=";
      if (path.startsWith(chat + "oc_")) id = path.slice(chat.length);
      else if (path.startsWith(message + "om_")) id = path.slice(message.length);
      else return reject("bad_path");
    } else {
      const q = path.indexOf("?");
      const clean = (q === -1 ? path : path.slice(0, q)).replace(/\/$/, "");
      const slash = clean.lastIndexOf("/");
      const prefix = DISCUSSION_PREFIX.get(clean.slice(0, slash));
      id = clean.slice(slash + 1);
      if (prefix === undefined || !id.startsWith(prefix)) return reject("bad_path");
    }
    return SUITE_ID.test(id) ? accept(type, `${type}:${id}`) : reject("bad_path");
  }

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

export type LocalWritingPayload = {
  app_name: string;
  title?: string;
  text: string;
  selection_mode?: boolean;
  intent_hint?: LocalWritingIntent;
  page_origin?: string;
};

export interface AnchorTriggerBody extends ClaimBody {
  breakpoint_kind: BreakpointKind;
  on_demand_draft?: boolean;
  companion_anchors?: Companion[];
  local_docs?: LocalDoc[];
  local_writing?: LocalWritingPayload;
}

export interface ClaimBody {
  workspace_id: string;
  anchor_type: AnchorType;
  anchor_key: string;
  device_id: string;
  auth_epoch: number;
  client_ts: number;
}

export function anchorTriggerBody(fields: AnchorTriggerBody): AnchorTriggerBody {
  const companions = fields.companion_anchors
    ?.slice(0, 3)
    .map(({ anchor_type, anchor_key }) => ({ anchor_type, anchor_key }));
  const docs = boundedDocs(fields.local_docs ?? []);
  const localWriting = fields.local_writing
    ? (() => {
        const { page_origin, ...rest } = fields.local_writing;
        const validOrigin =
          page_origin && pageOriginHost(page_origin) ? page_origin.trim() : undefined;
        return validOrigin ? { ...rest, page_origin: validOrigin } : rest;
      })()
    : undefined;
  return {
    ...(companions?.length ? { companion_anchors: companions } : {}),
    ...(docs.length ? { local_docs: docs } : {}),
    ...(localWriting ? { local_writing: localWriting } : {}),
    ...(fields.on_demand_draft ? { on_demand_draft: true } : {}),
    ...claimBody(fields),
    breakpoint_kind: fields.breakpoint_kind,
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

export interface AnchorObservation {
  windowId: number | null;
  url: string | null;
  pageOrigin?: string | null;
  frame: { x: number; y: number; width: number; height: number } | null;
  selectionBounds?: { x: number; y: number; width: number; height: number } | null;
  localWriting?: {
    bundleId: string;
    appName: string;
    title: string | null;
    text: string;
    elementHash: number | null;
    selectionMode?: boolean;
    readonlyWebArea?: boolean;
  } | null;
}

export interface Breakpoint {
  anchor: StrongAnchor;
  kind: BreakpointKind;
  frame: AnchorObservation["frame"];
}

export const IDLE_PAUSE_MS = 15_000;
export const SELECTION_PAUSE_MS = 1_500;
const PRESENCE_KEPT_MS = 10 * 60 * 1000;
const PRESENCE_MAX = 64;

interface Visit {
  anchor: StrongAnchor | null;
  windowId: number | null;
  frame: AnchorObservation["frame"];
  copied: boolean;
  idleFired: boolean;
}

export class AnchorPresence {
  #visit: Visit = {
    anchor: null,
    windowId: null,
    frame: null,
    copied: false,
    idleFired: false,
  };
  readonly #left = new Map<string, number>();
  #visitStartedAt = 0;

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

  noteClipboardChange() {
    if (this.#visit.anchor) this.#visit.copied = true;
  }

  idle(now: number): Breakpoint | null {
    const visit = this.#visit;
    if (!visit.anchor || visit.idleFired || now - this.#visitStartedAt < IDLE_PAUSE_MS)
      return null;
    visit.idleFired = true;
    return { anchor: visit.anchor, kind: "idle_pause", frame: visit.frame };
  }

  idleDueIn(now: number): number | null {
    const visit = this.#visit;
    if (!visit.anchor || visit.idleFired) return null;
    return Math.max(0, this.#visitStartedAt + IDLE_PAUSE_MS - now);
  }

  inFront(anchorKey: string): boolean {
    return this.#visit.anchor?.key === anchorKey;
  }

  leftAgoMs(anchorKey: string, now: number): number {
    if (this.#visit.anchor?.key === anchorKey) return 0;
    const left = this.#left.get(anchorKey);
    if (left === undefined || now - left > PRESENCE_KEPT_MS)
      return Number.POSITIVE_INFINITY;
    return now - left;
  }

  get currentFrame() {
    return this.#visit.frame;
  }

  get currentWindowId() {
    return this.#visit.windowId;
  }

  moved(windowId: number, frame: NonNullable<AnchorObservation["frame"]>) {
    if (this.#visit.windowId === windowId) this.#visit = { ...this.#visit, frame };
  }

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

export class AuthEpochFence {
  requestSignal(clock: MainClock, timeoutMs: number, extra?: AbortSignal) {
    const signals = [this.signal, clockTimeoutSignal(clock, timeoutMs)];
    if (extra) signals.push(extra);
    return AbortSignal.any(signals);
  }

  #epoch = 0;
  #controller = new AbortController();

  get epoch() {
    return this.#epoch;
  }

  get signal() {
    return this.#controller.signal;
  }

  isCurrent(epoch: number) {
    return epoch === this.#epoch;
  }

  bump() {
    this.#epoch++;
    const old = this.#controller;
    this.#controller = new AbortController();
    old.abort(new DOMException("The authorization epoch moved.", "AbortError"));
    return this.#epoch;
  }
}
