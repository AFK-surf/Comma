// A chat file's bytes (`files.read`): a message's attachment, an agent's blob, a file uploaded to the group, or the
// person's own avatar, read for the account's session and answered whole with the type the server gave. The UI shows,
// saves, copies or opens them; it never names the request. A read is whole, so it is bounded at 10 MB and the bytes
// come back through the core's channel like any answer; a larger attachment plays or downloads in ranges instead
// (`fileStream`, file-streams.ts). It asks for no more than its bound: an attachment, which can be of any size, answers
// that span and names its whole size; the other sources are bounded by the server and answer whole.
//
// The desktop app also saves a chat file into Downloads (`files.save`): Main reads it, a message's attachment from its
// media URL and any other file under the session, and writes it as it arrives, so a file of any size saves without the
// core or a window holding it. Elsewhere (the web) a browser downloads a message's attachment from its media URL itself
// (`files.link`). A media URL is the blob store's signed URL: the bytes never pass through the Comma server.
//
// A message's attachment in a Task a station hosts (`hosted`) is read from its station: whole and bounded as a read is,
// or a part at a time (HOSTED_PART, its station's `/parts`) for a span or a save, at any size. The desktop saves it
// into Downloads a part at a time (Main's `saveOpen` / `saveWrite` / `saveClose`). It has no link (`no_link`): the
// web reads it a part at a time and hands it to the browser.
//
// Bounds: signed media URLs are cached per account (up to 128 entries, refreshed 60s before expiry, in-flight mints
// deduplicated, failed direct reads cooled down for 60s) when the host supports direct media reads (`Host.readMediaUrl`),
// falling back once to the Comma API proxy on direct refusal or transport error; stopped when the UI lets the call go or
// the session closes; a file over 10 MB fails `too_large` after at most 10 MB and a byte arrived; a read is given up
// after 10 minutes in total.
import { lazySchema } from "@comma/chat-contract";
import {
  chatAgentBlobRefSchema,
  chatAttachmentDownloadMaxBytes,
} from "@comma/chat-contract";
import { CoreError, type HostError, utf8 } from "@comma/core-kernel";
import { Effect, Fiber, type Exit } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import {
  isGroupImagePreviewPath,
  isGroupUploadPath,
  isTaskFilePath,
  taskFileOwner,
} from "./chat/model/protocol.ts";
import type { FileBytes, FileRange } from "./contract.ts";

type FileRequest =
  | { method: "GET"; path: string }
  | { method: "POST"; path: string; body: unknown };
import {
  collaborationTaskPath,
  conversationBasePath,
  isCollaboratorWhiteboardUpload,
} from "./collaborations.ts";
import type { Ctx } from "./ctx.ts";
import { header, MEDIA_TOO_LARGE_ERROR } from "./host.ts";
import { ACTIVE_WORKSPACE_META } from "./workspaces.ts";

export const FILE_READ_TIMEOUT_MS = 600_000;

const id = lazySchema(() => z.string().min(1).max(160));
export const fileSourceSchema = lazySchema(() =>
  z.discriminatedUnion("source", [
    z
      .object({
        source: z.literal("attachment"),
        group: id,
        conversation: id,
        message: id,
        index: z.number().int().nonnegative(),
      })
      .strict(),
    z
      .object({
        source: z.literal("agent-blob"),
        group: id,
        agent: id,
        blobRef: chatAgentBlobRefSchema,
      })
      .strict(),
    z
      .object({
        source: z.literal("group-file"),
        group: id,
        /** A Task together's file: the Task whose folder holds it. */
        task: id.optional(),
        path: z
          .string()
          .max(1024)
          .refine((path) => isGroupUploadPath(path) || isTaskFilePath(path)),
      })
      .strict(),
    z.object({ source: z.literal("avatar"), revision: id }).strict(),
    z
      .object({
        source: z.literal("sender-avatar"),
        workspace: id,
        request: id,
        revision: id,
      })
      .strict(),
    z
      .object({
        source: z.literal("recipient-avatar"),
        request: id,
        revision: id,
        workspace: id.optional(),
      })
      .strict(),
    z
      .object({
        source: z.literal("target-avatar"),
        grant: id,
        revision: id,
        workspace: id.optional(),
      })
      .strict(),
    z
      .object({
        source: z.literal("grant-avatar"),
        workspace: id,
        grant: id,
        revision: id,
      })
      .strict(),
    z
      .object({
        source: z.literal("colleague-avatar"),
        workspace: id,
        colleague: id,
        revision: id,
      })
      .strict(),
    z
      .object({
        source: z.literal("collaboration-avatar"),
        group: id,
        task: id,
        user: id,
        revision: id,
      })
      .strict(),
    z
      .object({
        source: z.literal("whiteboard-avatar"),
        group: id,
        board: id,
        user: id,
        revision: id,
      })
      .strict(),
    z
      .object({
        source: z.literal("link-preview-avatar"),
        ref: z.string().min(1).max(4096),
      })
      .strict(),
    z.object({ source: z.literal("team-icon"), workspace: id, revision: id }).strict(),
    z.object({ source: z.literal("org-icon"), workspace: id, revision: id }).strict(),
    z
      .object({
        source: z.literal("ui-cas-media"),
        path: z
          .string()
          .min(18)
          .max(1024)
          .refine(
            (p) =>
              p.startsWith("/v1/comma/cas/ui/") &&
              !p.includes("..") &&
              !p.includes("?") &&
              !p.includes("#") &&
              !p.includes("\\") &&
              !/\s/.test(p)
          ),
      })
      .strict(),
  ])
);

/** The most of a file of a Task a station hosts one read of a part takes: its station's part. */
export const HOSTED_PART = 8 * 1024 * 1024;

/** The files of Tasks Comma's server does not keep (a Task a station hosts): read where they are kept. */
export interface HostedFiles {
  owns(conversation: string): boolean;
  /** File `index` of message `message`: at most `max` bytes, failing `too_large` past them. */
  readAttachment(
    group: string,
    conversation: string,
    message: string,
    index: number,
    max: number,
    options?: { thumb?: boolean }
  ): Effect.Effect<{ bytes: Uint8Array; type: string }, CoreError>;
  /** Up to `length` bytes of it from `offset` (at most HOSTED_PART), and its whole size. */
  readAttachmentPart(
    group: string,
    conversation: string,
    message: string,
    index: number,
    offset: number,
    length: number
  ): Effect.Effect<{ bytes: Uint8Array; type: string; size: number }, CoreError>;
}

/**
 * Reads attachment `source` of a Task `hosted` keeps a part at a time from its start, giving each part to `write` in
 * order: its whole size once the last is written. An empty file has no part.
 */
export function readHostedParts(
  hosted: HostedFiles,
  source: { group: string; conversation: string; message: string; index: number },
  write: (bytes: Uint8Array, size: number) => Effect.Effect<void, CoreError | HostError>
): Effect.Effect<number, CoreError | HostError> {
  return Effect.gen(function* () {
    let offset = 0;
    for (;;) {
      const part = yield* hosted.readAttachmentPart(
        source.group,
        source.conversation,
        source.message,
        source.index,
        offset,
        HOSTED_PART
      );
      if (part.bytes.byteLength > 0) yield* write(part.bytes, part.size);
      offset += part.bytes.byteLength;
      if (offset >= part.size) return part.size;
      // A part that gave nothing would be asked for again forever: the file changed under it.
      if (part.bytes.byteLength === 0)
        return yield* Effect.fail(
          new CoreError("not_found", "The file changed on the machine; open it again.")
        );
    }
  });
}

type Source = z.output<typeof fileSourceSchema>;

/** `source` when it is a message's attachment in a Task `hosted` keeps. */
function hostedAttachment(
  hosted: HostedFiles | undefined,
  source: Source
): (Source & { source: "attachment" }) | null {
  return source.source === "attachment" && hosted?.owns(source.conversation)
    ? source
    : null;
}

/**
 * `pendingAvatar` answers an avatar revision the server does not have yet: one on its way up, which the profile shows
 * meanwhile (profile.ts). `hosted` reads the files of Tasks Comma's server does not keep.
 */
export function registerFiles(
  ctx: Ctx,
  pendingAvatar: (revision: string) => FileBytes | undefined = () => undefined,
  hosted: () => HostedFiles | undefined = () => undefined,
  activeWorkspaceId: () => string | undefined = () => undefined
): void {
  ctx.kernel.calls({
    "files.read": {
      // A read the UI let go (the preview closed, the person cancelled) stops its request.
      cancellable: true,
      run: (p) => {
        const parsed = fileSourceSchema.safeParse(p);
        if (!parsed.success) throw CoreError.invalid("not a file source");
        const local =
          parsed.data.source === "avatar"
            ? pendingAvatar(parsed.data.revision)
            : undefined;
        return local
          ? Effect.succeed(local)
          : readFile(ctx, hosted(), parsed.data, activeWorkspaceId);
      },
    },
    "files.readRange": {
      cancellable: true,
      run: (p) => {
        const parsed = rangeSchema.safeParse(p);
        if (!parsed.success) throw CoreError.invalid("not a span of a file");
        return readRange(
          ctx,
          hosted(),
          parsed.data.source,
          parsed.data.offset,
          parsed.data.length,
          activeWorkspaceId
        );
      },
    },
    "files.link": {
      run: (p) => {
        const parsed = fileSourceSchema.safeParse(p);
        if (!parsed.success) throw CoreError.invalid("not a file source");
        return link(ctx, hosted(), parsed.data, activeWorkspaceId);
      },
    },
    "files.save": {
      run: (p) => {
        const parsed = saveSchema.safeParse(p);
        if (!parsed.success) throw CoreError.invalid("not a file to save");
        return save(
          ctx,
          hosted(),
          parsed.data.source,
          parsed.data.name,
          activeWorkspaceId
        );
      },
    },
  });
}

const saveSchema = lazySchema(() =>
  z.object({
    source: fileSourceSchema,
    name: z.string().min(1).max(1024),
  })
);
const rangeSchema = lazySchema(() =>
  z.object({
    source: fileSourceSchema,
    offset: z.number().int().nonnegative(),
    length: z.number().int().positive().max(chatAttachmentDownloadMaxBytes),
  })
);
const CONTENT_RANGE = /^bytes (\d+)-(\d+)\/(\d+)$/;
const MEDIA_URL_CACHE_MAX = 128;
const MEDIA_URL_FRESH_MS = 60_000;
const MEDIA_DIRECT_COOLDOWN_MS = 60_000;
const MEDIA_DIRECT_COOLDOWN_MAX = 128;

type MediaUrlEntry = { url: string; expiresAtMs: number };
type InFlightMediaMint = {
  exit?: Exit.Exit<MediaUrlEntry, CoreError>;
  fiber?: Fiber.Fiber<MediaUrlEntry, CoreError>;
  listeners: Set<(exit: Exit.Exit<MediaUrlEntry, CoreError>) => void>;
};

const mediaUrlCache = new WeakMap<Account, Map<string, MediaUrlEntry>>();
const mediaUrlInFlight = new WeakMap<Account, Map<string, InFlightMediaMint>>();
const mediaDirectCooldown = new WeakMap<Account, Map<string, number>>();

function storeMediaUrl(account: Account, path: string, media: MediaUrlEntry): void {
  let map = mediaUrlCache.get(account);
  if (!map) {
    map = new Map();
    mediaUrlCache.set(account, map);
  }
  map.delete(path);
  while (map.size >= MEDIA_URL_CACHE_MAX) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
  map.set(path, media);
}

export function isMediaDirectCoolingDown(
  ctx: Ctx,
  account: Account,
  path: string
): boolean {
  const map = mediaDirectCooldown.get(account);
  const until = map?.get(path);
  if (until === undefined) return false;
  if (ctx.now() >= until) {
    map!.delete(path);
    return false;
  }
  return true;
}

export function markMediaDirectCooldown(
  ctx: Ctx,
  account: Account,
  path: string
): void {
  let map = mediaDirectCooldown.get(account);
  if (!map) {
    map = new Map();
    mediaDirectCooldown.set(account, map);
  }
  map.delete(path);
  while (map.size >= MEDIA_DIRECT_COOLDOWN_MAX) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
  map.set(path, ctx.now() + MEDIA_DIRECT_COOLDOWN_MS);
}

export function cachedMediaUrl(
  ctx: Ctx,
  account: Account,
  path: string
): Effect.Effect<MediaUrlEntry, CoreError> {
  return Effect.suspend(() => {
    const entries = mediaUrlCache.get(account);
    const existing = entries?.get(path);
    if (existing && existing.expiresAtMs - ctx.now() > MEDIA_URL_FRESH_MS) {
      // Refresh LRU order.
      entries!.delete(path);
      entries!.set(path, existing);
      return Effect.succeed(existing);
    }
    let inFlightMap = mediaUrlInFlight.get(account);
    if (!inFlightMap) {
      inFlightMap = new Map();
      mediaUrlInFlight.set(account, inFlightMap);
    }
    let inFlight = inFlightMap.get(path);
    const isOwner = !inFlight;
    if (!inFlight) {
      inFlight = { listeners: new Set() };
      inFlightMap.set(path, inFlight);
    }
    const entry = inFlight;
    const awaitEntry = Effect.callback<MediaUrlEntry, CoreError>((resume) => {
      if (entry.exit) {
        resume(entry.exit);
        return;
      }
      const onDone = (exit: Exit.Exit<MediaUrlEntry, CoreError>) => resume(exit);
      entry.listeners.add(onDone);
      return Effect.suspend(() => {
        entry.listeners.delete(onDone);
        if (!entry.exit && entry.listeners.size === 0) {
          const current = mediaUrlInFlight.get(account);
          if (current?.get(path) === entry) current.delete(path);
          if (entry.fiber) return Fiber.interrupt(entry.fiber);
        }
        return Effect.void;
      });
    });
    if (!isOwner) return awaitEntry;
    const runMint = mintMediaUrl(ctx, account, path).pipe(
      Effect.tap((media) => Effect.sync(() => storeMediaUrl(account, path, media))),
      Effect.onExit((exit) =>
        Effect.sync(() => {
          entry.exit = exit;
          const current = mediaUrlInFlight.get(account);
          if (current?.get(path) === entry) current.delete(path);
          for (const listener of entry.listeners) listener(exit);
          entry.listeners.clear();
        })
      )
    );
    return Effect.forkDetach(runMint).pipe(
      Effect.tap((fiber) =>
        Effect.sync(() => {
          entry.fiber = fiber;
        })
      ),
      Effect.andThen(awaitEntry)
    );
  });
}

export function evictMediaUrl(
  account: Account,
  path: string,
  expectedUrl: string
): boolean {
  const entries = mediaUrlCache.get(account);
  const current = entries?.get(path);
  if (current && current.url !== expectedUrl) return false;
  entries?.delete(path);
  return true;
}

function parsePartialRange(
  response: { status: number; headers: [string, string][]; body: Uint8Array },
  offset: number,
  length: number
): FileRange | null {
  const match = header(response, "content-range")?.match(CONTENT_RANGE);
  if (!match) return null;
  const start = Number(match[1]);
  const end = Number(match[2]);
  const total = Number(match[3]);
  if (
    !Number.isSafeInteger(start) ||
    !Number.isSafeInteger(end) ||
    !Number.isSafeInteger(total) ||
    start !== offset ||
    end < start ||
    end >= total ||
    response.body.byteLength !== end - start + 1 ||
    response.body.byteLength > length
  ) {
    return null;
  }
  return {
    bytes: response.body,
    type: header(response, "content-type") ?? "",
    size: total,
  };
}

function parseRangeResponse(
  response: { status: number; headers: [string, string][]; body: Uint8Array },
  offset: number,
  length: number
): Effect.Effect<FileRange, CoreError> {
  if (response.status === 206) {
    const partial = parsePartialRange(response, offset, length);
    if (!partial)
      return Effect.fail(
        new CoreError("invalid_response", "The server returned an invalid range.")
      );
    return Effect.succeed(partial);
  }
  const type = header(response, "content-type") ?? "";
  if (response.body.byteLength > chatAttachmentDownloadMaxBytes)
    return Effect.fail(new CoreError("too_large", "The file is larger than 10 MB."));
  return Effect.succeed({
    bytes: response.body.subarray(offset, offset + length),
    type,
    size: response.body.byteLength,
  });
}

function readRangeViaMediaUrl(
  ctx: Ctx,
  account: Account,
  path: string,
  offset: number,
  length: number,
  deadline: number
): Effect.Effect<FileRange | null, CoreError> {
  const readMediaUrl = ctx.host.readMediaUrl;
  if (!readMediaUrl || isMediaDirectCoolingDown(ctx, account, path))
    return Effect.succeed(null);
  return Effect.gen(function* () {
    const mintRemainingMs = deadline - ctx.now();
    if (mintRemainingMs <= 0)
      return yield* Effect.fail(new CoreError("timeout", "The request timed out."));
    const media = yield* cachedMediaUrl(ctx, account, path).pipe(
      Effect.timeoutOrElse({
        duration: mintRemainingMs,
        orElse: () => Effect.fail(new CoreError("timeout", "The request timed out.")),
      }),
      Effect.catchIf(
        (error) => error.code !== "signed_out" && error.status !== 401,
        (error) => {
          if (error.code === "timeout" && deadline - ctx.now() <= 0) {
            return Effect.fail(error);
          }
          markMediaDirectCooldown(ctx, account, path);
          return Effect.succeed(null);
        }
      )
    );
    if (!media) return null;
    const fetchRemainingMs = deadline - ctx.now();
    if (fetchRemainingMs <= 0)
      return yield* Effect.fail(new CoreError("timeout", "The request timed out."));
    const sessionClosed = ctx.session
      .closed(account.lease)
      .pipe(
        Effect.andThen(Effect.fail(new CoreError("signed_out", "Sign in to continue.")))
      );
    const fetched = yield* readMediaUrl({
      url: media.url,
      headers: [["range", `bytes=${offset}-${offset + length - 1}`]],
      maxBytes: chatAttachmentDownloadMaxBytes + 1,
    }).pipe(
      Effect.mapError((error) =>
        error.message === MEDIA_TOO_LARGE_ERROR
          ? new CoreError("too_large", "The file is larger than 10 MB.")
          : new CoreError("media_fetch_failed", error.message)
      ),
      Effect.timeoutOrElse({
        duration: fetchRemainingMs,
        orElse: () => Effect.fail(new CoreError("timeout", "The request timed out.")),
      }),
      Effect.raceFirst(sessionClosed),
      Effect.catchIf(
        (error) => error.code === "media_fetch_failed",
        () => {
          if (evictMediaUrl(account, path, media.url))
            markMediaDirectCooldown(ctx, account, path);
          return Effect.succeed(null);
        }
      )
    );
    if (!fetched) return null;
    if (fetched.status === 416)
      return { bytes: new Uint8Array(), type: "", size: offset };
    if (fetched.status === 206) {
      const partial = parsePartialRange(fetched, offset, length);
      if (partial) return partial;
      if (evictMediaUrl(account, path, media.url))
        markMediaDirectCooldown(ctx, account, path);
      return null;
    }
    if (fetched.status === 200)
      return yield* parseRangeResponse(fetched, offset, length);
    if (evictMediaUrl(account, path, media.url))
      markMediaDirectCooldown(ctx, account, path);
    return null;
  });
}

/**
 * The span a `Range` names: a server that serves ranges (an attachment) answers just it; one that does not answers the
 * whole file, bounded as `files.read`, and the span is cut from it. A span past the end is empty.
 */
function readRange(
  ctx: Ctx,
  hosted: HostedFiles | undefined,
  source: Source,
  offset: number,
  length: number,
  activeWorkspaceId?: () => string | undefined,
  deadline?: number
): Effect.Effect<FileRange, CoreError> {
  const onStation = hostedAttachment(hosted, source);
  // Its station answers the span a part at a time: up to its part of it.
  if (onStation)
    return hosted!.readAttachmentPart(
      onStation.group,
      onStation.conversation,
      onStation.message,
      onStation.index,
      offset,
      length
    );
  const request = fileRequest(source, ctx, activeWorkspaceId);
  return Effect.gen(function* () {
    const resolvedDeadline = deadline ?? ctx.now() + FILE_READ_TIMEOUT_MS;
    const account = yield* ctx.session.account();
    if (
      request.method === "GET" &&
      hasMediaUrl(source, ctx, activeWorkspaceId) &&
      ctx.host.readMediaUrl
    ) {
      const direct = yield* readRangeViaMediaUrl(
        ctx,
        account,
        request.path,
        offset,
        length,
        resolvedDeadline
      );
      if (direct !== null) return direct;
    }
    const remainingMs = resolvedDeadline - ctx.now();
    if (remainingMs <= 0)
      return yield* Effect.fail(new CoreError("timeout", "The request timed out."));
    const response = yield* ctx.api
      .raw(account, request.method, request.path, {
        timeoutMs: remainingMs,
        headers: [
          ["range", `bytes=${offset}-${offset + length - 1}`],
          ...("body" in request
            ? ([["content-type", "application/json"]] as [string, string][])
            : []),
        ],
        ...("body" in request ? { body: utf8(JSON.stringify(request.body)) } : {}),
      })
      .pipe(
        Effect.catchIf(
          (error) => error.status === 416,
          () => Effect.succeed(null)
        )
      );
    if (response === null) return { bytes: new Uint8Array(), type: "", size: offset };
    return yield* parseRangeResponse(response, offset, length);
  });
}

/** A hosted attachment whole, bounded as a read is. */
function hostedWhole(
  hosted: HostedFiles,
  source: Source & { source: "attachment" },
  options?: { thumb?: boolean }
) {
  return hosted
    .readAttachment(
      source.group,
      source.conversation,
      source.message,
      source.index,
      chatAttachmentDownloadMaxBytes,
      options
    )
    .pipe(
      Effect.mapError((error) =>
        error.code === "too_large"
          ? new CoreError("too_large", "The file is larger than 10 MB.")
          : error
      )
    );
}

const fromHost = (error: HostError) => CoreError.host(error);

function save(
  ctx: Ctx,
  hosted: HostedFiles | undefined,
  source: Source,
  fileName: string,
  activeWorkspaceId?: () => string | undefined
): Effect.Effect<{ downloadRef: string; fileName: string } | null, CoreError> {
  const desktop = ctx.host.desktop;
  const onStation = hostedAttachment(hosted, source);
  const request = fileRequest(source, ctx, activeWorkspaceId);
  return Effect.gen(function* () {
    if (!desktop)
      return yield* Effect.fail(new CoreError("unsupported", "No Downloads folder."));
    // Read from its station a part at a time, it is written into Downloads as it is read; a read that fails leaves
    // nothing of it there.
    if (onStation) {
      const { id: saving } = yield* desktop
        .saveOpen(fileName)
        .pipe(Effect.mapError(fromHost));
      yield* readHostedParts(hosted!, onStation, (bytes) =>
        desktop.saveWrite(saving, bytes).pipe(Effect.mapError(fromHost))
      ).pipe(
        Effect.mapError((error) =>
          error instanceof CoreError ? error : CoreError.host(error)
        ),
        Effect.tapError(() => Effect.ignore(desktop.saveClose(saving, false)))
      );
      return yield* desktop.saveClose(saving, true).pipe(Effect.mapError(fromHost));
    }
    if (request.method !== "GET")
      return yield* Effect.fail(CoreError.invalid("not a file read with a GET"));
    const account = yield* ctx.session.account();
    // An attachment or an upload is read from its media URL, so its bytes never pass through the Comma server; any
    // other file through the API under the session. Mint a fresh signed URL per save so retries never hit a stale or
    // broken cached URL and large downloads get the full expiry window.
    const from = hasMediaUrl(source, ctx, activeWorkspaceId)
      ? { url: (yield* mintMediaUrl(ctx, account, request.path)).url }
      : { path: request.path, lease: account.lease };
    const saved = yield* desktop
      .saveStream({ ...from, fileName })
      .pipe(Effect.mapError((error) => CoreError.host(error)));
    if (saved && "status" in saved) {
      if (saved.status === 401) ctx.session.rejected(account.lease, 401);
      return yield* Effect.fail(
        new CoreError(saved.code, "The server refused the file.", saved.status)
      );
    }
    return saved;
  });
}

const mediaSchema = lazySchema(() =>
  z.object({
    url: z.string().regex(/^https?:\/\//),
    expires_at: z.number(),
  })
);

/**
 * Whether `source` has a media URL (`mintMediaUrl`): a message's attachment, or a file uploaded to the group other than
 * an image preview (which the server reads only after checking it is the image it says).
 */
export function hasMediaUrl(
  source: Source,
  ctx?: Ctx,
  activeWorkspaceId?: () => string | undefined
): boolean {
  if (source.source === "attachment") return true;
  if (source.source !== "group-file") return false;
  if (
    isGroupImagePreviewPath(source.path) ||
    // A Task together's file is read only through that Task's own route.
    isTaskFilePath(source.path)
  ) {
    return false;
  }
  // Collaborator whiteboard uploads are served only via GET …/whiteboard/uploads/:name (no POST …/media route).
  if (
    source.task &&
    source.path.startsWith("/uploads/") &&
    ctx &&
    isCollaboratorWhiteboardUpload(
      ctx,
      { groupId: source.group, conversationId: source.task },
      activeWorkspaceId
    )
  ) {
    return false;
  }
  return true;
}

/**
 * The media URL for the attachment `path` names (`POST …/media`), and when it expires: a URL the blob store signed, which
 * anyone holding it reads the attachment from until then, with no session.
 */
export function mintMediaUrl(ctx: Ctx, account: Account, path: string) {
  return ctx.api.request(account, "POST", `${path}/media`, mediaSchema).pipe(
    Effect.map((media) => ({
      url: media.url,
      expiresAtMs: media.expires_at * 1000,
    }))
  );
}

/**
 * A URL a browser downloads a message's attachment from itself, at any size: its media URL, which answers it as an
 * attachment under its own name. Not on the desktop, which saves through Main (`files.save`), nor for other sources.
 */
function link(
  ctx: Ctx,
  hosted: HostedFiles | undefined,
  source: Source,
  activeWorkspaceId?: () => string | undefined
): Effect.Effect<{ url: string }, CoreError> {
  return Effect.gen(function* () {
    if (ctx.host.desktop)
      return yield* Effect.fail(
        new CoreError("unsupported", "The desktop saves files.")
      );
    if (hostedAttachment(hosted, source))
      return yield* Effect.fail(
        new CoreError(
          "no_link",
          "A file on a machine has no link to download it from: it is read whole (`files.read`)."
        )
      );
    if (!hasMediaUrl(source, ctx, activeWorkspaceId))
      return yield* Effect.fail(
        new CoreError("unsupported", "Not a message's attachment or an upload.")
      );
    const account = yield* ctx.session.account();
    // External consumers (browser download iframes, native AVURLAsset retries) cannot report HTTP errors back to the
    // core to evict a cached URL, so `files.link` always mints a fresh signed media URL.
    const media = yield* mintMediaUrl(
      ctx,
      account,
      fileRequest(source, ctx, activeWorkspaceId).path
    );
    return { url: media.url };
  });
}

/** The request that reads `source`: for the core's own read, and for a download to the device (downloads.ts). */
export function fileRequest(
  source: z.output<typeof fileSourceSchema>,
  ctx?: Ctx,
  activeWorkspaceId?: () => string | undefined
): FileRequest {
  if (source.source === "sender-avatar")
    return {
      method: "GET" as const,
      path: route`/v1/comma/workspaces/${source.workspace}/task-requests/${source.request}/sender-avatar/${source.revision}`,
    };
  if (source.source === "team-icon")
    return {
      method: "GET" as const,
      path: `${route`/v1/comma/workspaces/${source.workspace}/team-admin/icon`}?v=${encodeURIComponent(source.revision)}`,
    };
  // Versioned by its revision (`org_icon_hash`): the answer is cached for a day, and a changed icon is another URL.
  if (source.source === "org-icon")
    return {
      method: "GET" as const,
      path: `${route`/v1/comma/workspaces/${source.workspace}/org-icon`}?${new URLSearchParams({ v: source.revision })}`,
    };
  if (source.source === "ui-cas-media")
    return {
      method: "GET" as const,
      path: source.path,
    };
  if (source.source === "link-preview-avatar")
    return {
      method: "GET" as const,
      path: route`/v1/comma/link-preview-avatars/${source.ref}`,
    };
  if (source.source === "target-avatar") {
    const ws =
      source.workspace ??
      activeWorkspaceId?.() ??
      ctx?.session.current()?.meta<string>(ACTIVE_WORKSPACE_META);
    return {
      method: "GET" as const,
      path: `${route`/v1/comma/task-request-targets/${source.grant}/avatar/${source.revision}`}${ws ? `?workspace_id=${encodeURIComponent(ws)}` : ""}`,
    };
  }
  if (source.source === "grant-avatar")
    return {
      method: "GET" as const,
      path: route`/v1/comma/workspaces/${source.workspace}/task-request-grants/${source.grant}/avatar/${source.revision}`,
    };
  if (source.source === "colleague-avatar")
    return {
      method: "GET" as const,
      path: route`/v1/comma/workspaces/${source.workspace}/team-colleagues/${source.colleague}/avatar/${source.revision}`,
    };
  if (source.source === "collaboration-avatar")
    return {
      method: "GET" as const,
      path: `${collaborationTaskPath({ groupId: source.group, conversationId: source.task })}${route`/members/${source.user}/avatar/${source.revision}`}`,
    };
  if (source.source === "whiteboard-avatar")
    return {
      method: "GET" as const,
      path: route`/v1/comma/whiteboards/${source.group}/${source.board}/avatars/${source.user}/${source.revision}`,
    };
  if (source.source === "recipient-avatar") {
    const ws =
      source.workspace ??
      activeWorkspaceId?.() ??
      ctx?.session.current()?.meta<string>(ACTIVE_WORKSPACE_META);
    return {
      method: "GET" as const,
      path: `${route`/v1/comma/sent-task-requests/${source.request}/recipient-avatar/${source.revision}`}${ws ? `?workspace_id=${encodeURIComponent(ws)}` : ""}`,
    };
  }
  const groupPath =
    source.source === "avatar" ? "" : route`/v1/comma/groups/${source.group}`;
  return source.source === "avatar"
    ? { method: "GET" as const, path: route`/v1/comma/me/avatar/${source.revision}` }
    : source.source === "attachment"
      ? {
          method: "GET" as const,
          // A Task together the account joined reads its attachments by the member's own route.
          path: `${
            ctx
              ? conversationBasePath(ctx, {
                  groupId: source.group,
                  conversationId: source.conversation,
                })
              : `${groupPath}${route`/conversations/${source.conversation}`}`
          }${route`/messages/${source.message}/attachments/${String(source.index)}`}`,
        }
      : source.source === "agent-blob"
        ? {
            method: "POST" as const,
            path: `${groupPath}${route`/agents/${source.agent}/resources`}`,
            body: { ref: source.blobRef },
          }
        : (() => {
            const taskId = taskFileOwner(source.path, source.task);
            if (taskId) {
              return {
                // A Task together's file, read from its own folder by its host or a member.
                method: "GET" as const,
                path: `${collaborationTaskPath({ groupId: source.group, conversationId: taskId })}/files?${new URLSearchParams({ path: source.path })}`,
              };
            }
            if (
              source.task &&
              source.path.startsWith("/uploads/") &&
              ctx &&
              isCollaboratorWhiteboardUpload(
                ctx,
                { groupId: source.group, conversationId: source.task },
                activeWorkspaceId
              )
            ) {
              return {
                method: "GET" as const,
                path: `${collaborationTaskPath({ groupId: source.group, conversationId: source.task })}${route`/whiteboard/uploads/${source.path.slice("/uploads/".length)}`}`,
              };
            }
            return isGroupImagePreviewPath(source.path)
              ? {
                  method: "GET" as const,
                  path: `${groupPath}/files?${new URLSearchParams({ path: source.path })}`,
                }
              : {
                  method: "GET" as const,
                  path: `${groupPath}${route`/uploads/${source.path.slice("/uploads/".length)}`}`,
                };
          })();
}

/**
 * The whole file, asked as its span up to one byte past the bound: an attachment answers no more than that and names its
 * whole size, so a larger one fails without the rest of it arriving.
 */
/** A chat file whole (`files.read`): one a Task a station hosts from its station (`hosted`), else from Comma's server. */
export function readFile(
  ctx: Ctx,
  hosted: HostedFiles | undefined,
  source: Source,
  activeWorkspaceId?: () => string | undefined,
  options?: { thumb?: boolean }
): Effect.Effect<FileBytes, CoreError> {
  // Its station answers it whole, bounded as a read is.
  const onStation = hostedAttachment(hosted, source);
  if (onStation) return hostedWhole(hosted!, onStation, options);
  return Effect.gen(function* () {
    const deadline = ctx.now() + FILE_READ_TIMEOUT_MS;
    const first = yield* readRange(
      ctx,
      hosted,
      source,
      0,
      chatAttachmentDownloadMaxBytes + 1,
      activeWorkspaceId,
      deadline
    );
    if (first.size > chatAttachmentDownloadMaxBytes)
      return yield* Effect.fail(
        new CoreError("too_large", "The file is larger than 10 MB.")
      );
    if (first.bytes.byteLength === first.size)
      return { bytes: first.bytes, type: first.type };
    if (first.bytes.byteLength === 0 || first.bytes.byteLength > first.size)
      return yield* Effect.fail(
        new CoreError("invalid_response", "The server returned a truncated file.")
      );
    const out = new Uint8Array(first.size);
    out.set(first.bytes, 0);
    let offset = first.bytes.byteLength;
    while (offset < first.size) {
      const next = yield* readRange(
        ctx,
        hosted,
        source,
        offset,
        first.size - offset,
        activeWorkspaceId,
        deadline
      );
      if (
        next.bytes.byteLength === 0 ||
        next.size !== first.size ||
        offset + next.bytes.byteLength > first.size
      ) {
        return yield* Effect.fail(
          new CoreError("invalid_response", "The server returned a truncated file.")
        );
      }
      out.set(next.bytes, offset);
      offset += next.bytes.byteLength;
    }
    return { bytes: out, type: first.type };
  });
}
