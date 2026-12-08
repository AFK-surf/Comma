// One Task per meeting: a bounded, durable command lane for the meeting's entry, its controls (recording, paused,
// dismiss, discard) and its saved audio (finalize), kept in device storage (`meeting-tasks`) across restarts and
// accounts. Each command carries the version it was saved with, and a resend sends the saved command again with the
// same identifiers, so the server applies it once.
//
// One fiber, the lane, owns the journal: it takes the lane's commands from one queue in turn, saves each before it
// answers its caller, then sends what the meeting saved. Commands are serialized by construction: nothing else writes
// the journal. A finalize that failed in a way a later try may fix is tried twice more, 5 s and 15 s after (a
// `Schedule` on the core's Clock), for the session it failed in. Outputs of a summarized meeting are archived by their
// own two workers (outputs.ts), which report to the lane. Archiving that failed (the Task ended without its outputs,
// did not attach them in time, or Drive failed) is shown once: later tries (a launch, a new session) are quiet until
// they save the outputs; a person's Retry shows its end again.
//
// Bounds: at most 32 retained meetings; one send at a time; two delayed retries of a failed finalize; a question about
// a meeting found after a restart holds the lane until it is answered.
import { lazySchema } from "@comma/chat-contract";
import {
  CoreError,
  fromUtf8,
  HostError,
  Priority,
  type Scoped,
  utf8,
} from "@comma/core-kernel";
import { type CommaLocale, formatDate } from "@comma/i18n";
import * as messages from "@comma/i18n/messages";
import {
  Cause,
  DateTime,
  Deferred,
  Duration,
  Effect,
  Exit,
  type Fiber,
  Option,
  Queue,
  Schedule,
  Stream,
} from "effect";
import { z } from "zod";
import type { Account } from "../account.ts";
import { REQUEST_TIMEOUT_MS, route } from "../api.ts";
import { workspaceBootstrapSchema } from "../comma/schemas.ts";
import type {
  MeetingPendingSyncItem,
  MeetingTaskReference,
  WorkspaceSummary,
} from "../contract.ts";
import type { Ctx } from "../ctx.ts";
import type {
  MeetingLocalFile,
  MeetingPorts,
  MeetingPresenceMeeting,
  MeetingRecording,
  SessionLease,
} from "../host.ts";
import {
  canRetryMeetingSubmission,
  meetingArchiveError,
  type MeetingArchiveFailure,
  meetingSubmissionError,
  type MeetingSubmissionStage,
} from "./errors.ts";
import {
  archiveMeetingOutputs,
  type MeetingOutputEnd,
  meetingOutputEnd,
  meetingOutputExtensions,
  type MeetingOutputJob,
} from "./outputs.ts";
import { meetingCommand } from "./ports.ts";
import { getWorkspaceCapabilities } from "../workspace-capabilities.ts";
import {
  ACTIVE_WORKSPACE_KIND_META,
  ACTIVE_WORKSPACE_META,
  LOST_WORKSPACE_META,
  workspaceUsable,
  type Workspaces,
} from "../workspaces.ts";
import type { Workspace } from "../comma/schemas.ts";

/** Where the journal is kept on the device. */
export const MEETING_JOURNAL_KEY = "meeting-tasks";

/** Key prefix shared by manually started recordings (no OS meeting detector presence). */
export const MANUAL_KEY_PREFIX = "manual:";

export function isManualMeetingKey(key: string): boolean {
  return key.startsWith(MANUAL_KEY_PREFIX);
}

/**
 * Returns the workspace ID to isolate recordings under in Electron Main's local non-synced folder
 * when the meeting's workspace lacks `localDrive` (e.g. Team / Guest / lost Team Workspace).
 */
export interface MeetingStartTarget {
  archiveAtMs?: number;
  localStorageWorkspaceId?: string;
}

export interface RetryPendingOptions {
  person?: boolean;
  occurrenceId?: string | undefined;
  rebindToActive?: boolean | undefined;
}

export function localStorageWorkspaceIdFor(
  workspaces: Workspaces,
  account: Account | null | undefined,
  entryWorkspaceId?: string
): string | undefined {
  if (!account) return undefined;
  const list = workspaces.list(account);
  const lost = workspaces.lostTarget(account);
  if (entryWorkspaceId) {
    if (lost?.id === entryWorkspaceId) return lost.id;
    if (list && list.length > 0) {
      const matched = list.find((workspace) => workspace.id === entryWorkspaceId);
      if (matched) {
        return getWorkspaceCapabilities(matched).has("localDrive")
          ? undefined
          : matched.id;
      }
    }
    // Fail closed when the workspace list is not loaded yet or the bound workspace is absent
    // so recordings never silently spill into personal Drive.
    return entryWorkspaceId;
  }
  if (lost) return lost.id;
  const active = workspaces.targetForAccount(account);
  if (active) {
    return getWorkspaceCapabilities(active).has("localDrive") ? undefined : active.id;
  }
  // Workspace list has not loaded yet (cold start / offline): fail closed for a lost or
  // non-standard persisted selection while keeping confirmed personal ("standard") or
  // default unselected accounts on personal Synchronicity Drive.
  if (list === null) {
    const persistedLost = account.meta<WorkspaceSummary>(LOST_WORKSPACE_META);
    if (persistedLost?.id) return persistedLost.id;
    const persistedActive = account.meta<string>(ACTIVE_WORKSPACE_META);
    if (persistedActive) {
      const persistedKind = account.meta<WorkspaceSummary["kind"]>(
        ACTIVE_WORKSPACE_KIND_META
      );
      return persistedKind === "standard" ? undefined : persistedActive;
    }
    return undefined;
  }
  return undefined;
}

export const meetingTaskReceiptSchema = lazySchema(() =>
  z.object({
    group_id: z.string(),
    task_id: z.string(),
    status: z.string(),
    meeting: z
      .object({
        occurrence_id: z.string(),
        name: z.string(),
        archive_date: z.string(),
        started_at: z.number(),
        phase: z.enum([
          "awaiting_recording",
          "recording",
          "paused",
          "dismissed",
          "discarded",
          "saving",
          "processing",
          "saved",
        ]),
        version: z.number().int().nonnegative(),
      })
      .strip(),
  })
);
export type MeetingTaskReceipt = z.infer<typeof meetingTaskReceiptSchema>;

type MeetingTaskCommand = { version: number } & (
  | { action: "recording" | "paused" | "dismiss" | "discard" }
  | {
      action: "finalize";
      smart_summary: boolean;
      recording: {
        recording_id: string;
        durationMs: number;
        driveFile: { space: string; path: string };
      };
      file:
        | { uploadedPath: string; name: string; mediaType: string; size: number }
        | { localFileRef: string; name: string; mediaType: string; size: number };
    }
);

const recordingSchema = lazySchema(() =>
  z
    .object({
      channels: z.number(),
      durationMs: z.number(),
      driveFile: z.object({ space: z.string(), path: z.string() }),
      file: z.object({
        mediaType: z.enum(["audio/wav", "audio/mp4"]),
        name: z.string(),
        size: z.number(),
      }),
      sampleRate: z.number(),
    })
    .strip()
);

const entrySchema = lazySchema(() =>
  z.object({
    /** `${audience}:${userId}`: whose meeting it is. */
    account: z.string(),
    /** The presence key of the meeting it was entered for (it moves to a replacement). */
    key: z.string(),
    app: z.string(),
    entry: z.object({
      occurrence_id: z.string(),
      name: z.string(),
      started_at: z.number(),
      archive_date: z.string(),
    }),
    workspace: z.object({ id: z.string(), group_id: z.string() }).optional(),
    receipt: meetingTaskReceiptSchema.optional(),
    file: z
      .object({
        localFileRef: z.string(),
        mediaType: z.string(),
        name: z.string(),
        size: z.number(),
      })
      .strip()
      .optional(),
    upload: z
      .object({
        groupId: z.string(),
        localFileRef: z.string(),
        uploadId: z.string(),
        partSize: z.number().int().positive(),
        etags: z.array(z.string()),
      })
      .strip()
      .optional(),
    uploaded: z
      .object({
        groupId: z.string(),
        localFileRef: z.string(),
        path: z.string(),
        name: z.string(),
        size: z.number().int().nonnegative(),
      })
      .strip()
      .optional(),
    outputs: z.array(z.enum(meetingOutputExtensions)).max(3).default([]),
    /** Archiving its outputs failed, and that was shown: later tries are quiet until they save them. */
    archiveFailureShown: z.boolean().optional(),
    version: z.number().int().nonnegative(),
    action: z
      .enum(["recording", "paused", "dismiss", "discard", "finalize"])
      .optional(),
    final: z
      .object({
        recording: recordingSchema,
        /** The saved recording's local copy, as Main named it (only Main reads it). */
        sourcePath: z.string(),
        recordingId: z.string(),
        smartSummary: z.boolean(),
      })
      .optional(),
  })
);
type Entry = z.infer<typeof entrySchema>;
const journalSchema = lazySchema(() => z.array(entrySchema).max(32));

const uploadStartSchema = lazySchema(() =>
  z.object({
    upload_id: z.string().min(1),
    part_size: z.number().int().positive(),
  })
);
const uploadPartSchema = lazySchema(() =>
  z.object({
    etag: z.string().min(1),
  })
);
const uploadCompleteSchema = lazySchema(() =>
  z.object({
    path: z.string().min(1),
    name: z.string().min(1),
    size: z.number().int().nonnegative(),
  })
);

function parseUploadJson<S extends z.ZodType>(
  schema: S,
  body: Uint8Array
): Effect.Effect<z.infer<S>, CoreError> {
  return Effect.suspend(() => {
    try {
      const parsed = schema.safeParse(JSON.parse(fromUtf8(body)));
      if (!parsed.success)
        return Effect.fail(
          new CoreError("invalid_response", "Invalid upload response.")
        );
      return Effect.succeed(parsed.data);
    } catch {
      return Effect.fail(new CoreError("invalid_response", "Invalid upload response."));
    }
  });
}

/** A meeting's Task as the recorder shows it. */
export type MeetingTaskState = {
  task?: MeetingTaskReference;
  status: "pending" | "synced" | "error";
  error?: string;
  /**
   * `missing`: the Task ended without attaching its outputs; `pending`: it did not attach them in time; `error`:
   * reading or saving them in Drive failed.
   */
  archive?: "done" | "missing" | "pending" | "error";
  recording?: MeetingRecording;
};

/** A meeting command's failure, as a person reads it; `retryable` when a later try may succeed on its own. */
export class MeetingTaskError extends Error {
  readonly retryable: boolean;

  constructor(message: string, retryable = false) {
    super(message);
    this.retryable = retryable;
  }
}

/** A failed finalize, tried again twice: 5 s and 15 s after. */
const RETRY = { schedule: Schedule.exponential(Duration.seconds(5), 3), times: 2 };

/** Stall retry delays (ms) for multipart upload/finalize; reset whenever a part completes. */
const UPLOAD_RETRY_DELAYS_MS = [5_000, 15_000, 45_000, 60_000, 60_000] as const;

const NON_RESNAPSHOT_HOST_ERRORS = new Set([
  "Local file reader is unavailable.",
  "Local recording file is empty.",
  "Local recording slice was shorter than expected.",
]);

type Reply<A> = Deferred.Deferred<A, MeetingTaskError>;
type Command =
  | {
      kind: "enter";
      meeting: MeetingPresenceMeeting;
      rebindActive?: boolean;
      reply: Reply<MeetingStartTarget>;
    }
  | {
      kind: "change";
      meeting: MeetingPresenceMeeting;
      action: "recording" | "paused" | "dismiss" | "discard";
      reply: Reply<void>;
    }
  | {
      kind: "finalize";
      key: string;
      recording: MeetingRecording;
      sourcePath: string;
      smartSummary: boolean;
      reply: Reply<MeetingTaskReference>;
    }
  | { kind: "archiveTime"; key: string; reply: Reply<number | undefined> }
  | {
      kind: "startTarget";
      key: string;
      reply: Reply<{ archiveAtMs?: number; localStorageWorkspaceId?: string }>;
    }
  /** `person`: a person's Retry, which shows how archiving ends again, a failure shown before included. */
  | {
      kind: "retry";
      person: boolean;
      occurrenceId?: string | undefined;
      rebindToActive?: boolean | undefined;
      reply: Reply<void>;
    }
  /** Removes a finalized entry from the pending recovery queue without deleting files on disk. */
  | { kind: "discardPending"; id: string; reply: Reply<void> }
  /** A scheduled retry of a failed finalize, for the session it failed in. */
  | {
      kind: "resend";
      id: string;
      lease: SessionLease;
      reply: Reply<MeetingTaskReference>;
    }
  /** The outputs saved so far (an archive worker's checkpoint). */
  | { kind: "checkpoint"; job: MeetingOutputJob; reply: Reply<void> }
  /** An archive worker ended its job. */
  | { kind: "archived"; job: MeetingOutputJob; end: MeetingOutputEnd }
  /** The meetings present now: stale unrecorded or orphaned manual Tasks are closed. */
  | {
      kind: "settle";
      meetings: readonly MeetingPresenceMeeting[];
      presenceAvailable: boolean;
      captureKnown: boolean;
      liveManualKey: string | undefined;
    };

/** The Task the server saved for `entry`, and the workspace that opens it. */
function taskReference(entry: Entry): MeetingTaskReference | undefined {
  if (!entry.receipt || !entry.workspace) return undefined;
  return {
    groupId: entry.receipt.group_id,
    taskId: entry.receipt.task_id,
    workspaceId: entry.workspace.id,
  };
}

/** The server archives a dismissed meeting and cancels a discarded one. It rejects every newer command. */
function closedWithoutAudio(entry: Entry): boolean {
  const phase = entry.receipt?.meeting.phase;
  return !entry.final && (phase === "dismissed" || phase === "discarded");
}

/** How an unfinalized meeting is closed without audio: unrecorded ones are dismissed, recorded ones discarded. */
function closeAction(entry: Entry): "dismiss" | "discard" {
  const phase = entry.receipt?.meeting.phase;
  return entry.action === "recording" ||
    entry.action === "paused" ||
    phase === "recording" ||
    phase === "paused"
    ? "discard"
    : "dismiss";
}

/**
 * A new meeting's Task title: when the meeting started, after its platform's name. Another browser's name is no
 * meeting's platform (only Comma's browser knows its page's), so that title has the time alone. The summary's
 * heading replaces it (outputs.ts).
 */
function meetingTitle(
  meeting: MeetingPresenceMeeting,
  startedAt: number,
  locale: CommaLocale
): string {
  const time = formatDate(startedAt, locale, {
    month: "short",
    day: "numeric",
    hour: "numeric",
    minute: "2-digit",
  });
  return (meeting.kind === "browser" && !meeting.browserTabId) ||
    meeting.kind === "manual"
    ? messages.meeting_task_title({ time }, { locale })
    : messages.meeting_task_title_app({ app: meeting.name, time }, { locale });
}

function sameLease(a: SessionLease, b: SessionLease | null): boolean {
  return (
    b !== null &&
    a.audience === b.audience &&
    a.authorityInstanceId === b.authorityInstanceId &&
    a.generation === b.generation &&
    a.sessionId === b.sessionId
  );
}

/** The archive workers, for one account: the jobs they hold, and the ids held. */
interface Outputs {
  account: string;
  scope: Scoped;
  jobs: Queue.Queue<MeetingOutputJob>;
  held: Set<string>;
}

const asTaskError = (error: unknown) =>
  error instanceof MeetingTaskError
    ? error
    : new MeetingTaskError(error instanceof Error ? error.message : String(error));

export class MeetingTasks {
  readonly #ctx: Ctx;
  readonly #ports: MeetingPorts;
  readonly #workspaces: Workspaces;
  readonly #publish: (key: string, state: MeetingTaskState) => void;
  readonly #onPendingChanged: ((items: MeetingPendingSyncItem[]) => void) | undefined;
  readonly #locale: () => CommaLocale;
  readonly #scope: Scoped;
  readonly #commands = Effect.runSync(Queue.unbounded<Command>());
  // The lane's own: only its fiber reads or writes these.
  #entries: Entry[] = [];
  /** `${account}:${presence key}` → the occurrence that owns that key now. */
  readonly #current = new Map<string, string>();
  readonly #retries = new Map<string, Fiber.Fiber<unknown, unknown>>();
  readonly #pendingErrors = new Map<string, string>();
  readonly #archiveFailures = new Map<string, MeetingArchiveFailure>();
  readonly #lastPendingById = new Map<
    string,
    { json: string; item: MeetingPendingSyncItem }
  >();
  #lastPendingJson = "[]";
  #uploadingId: string | undefined;
  #loadError: string | undefined;
  #outputs: Outputs | null = null;
  #closed = false;

  constructor(
    ctx: Ctx,
    ports: MeetingPorts,
    workspaces: Workspaces,
    publish: (key: string, state: MeetingTaskState) => void,
    locale: () => CommaLocale,
    onPendingChanged?: (items: MeetingPendingSyncItem[]) => void
  ) {
    this.#ctx = ctx;
    this.#ports = ports;
    this.#workspaces = workspaces;
    this.#publish = publish;
    this.#onPendingChanged = onPendingChanged;
    this.#locale = locale;
    this.#scope = ctx.runner.child();
    workspaces.onChange(() => {
      this.refreshPending();
    });
    ctx.runner.fork(
      this.#load().pipe(
        Effect.andThen(
          Stream.fromQueue(this.#commands).pipe(
            Stream.runForEach((command) => this.#handle(command))
          )
        )
      ),
      this.#scope
    );
  }

  /** The signed-in account as the journal names it (`${audience}:${userId}`). */
  account(): string | undefined {
    const value = this.#ctx.session.value();
    return value.phase === "signed_in"
      ? `${value.audience}:${value.userId}`
      : undefined;
  }

  /** The meeting `meeting` is in now: its Task entered (once per presence key), its entry saved before any request. */
  enter(
    meeting: MeetingPresenceMeeting,
    options?: { rebindActive?: boolean }
  ): Effect.Effect<MeetingStartTarget, MeetingTaskError> {
    return this.#ask((reply) => ({
      kind: "enter",
      meeting,
      ...(options?.rebindActive ? { rebindActive: true } : {}),
      reply,
    }));
  }

  /** A control of the meeting: saved before it answers, then sent on the lane. */
  change(
    meeting: MeetingPresenceMeeting,
    action: "recording" | "paused" | "dismiss" | "discard"
  ): Effect.Effect<void, MeetingTaskError> {
    return this.#ask((reply) => ({ kind: "change", meeting, action, reply }));
  }

  /** The meeting's saved audio: kept with a recording id of its own, then delivered to its Task. */
  finalize(
    key: string,
    recording: MeetingRecording,
    sourcePath: string,
    smartSummary: boolean
  ): Effect.Effect<MeetingTaskReference, MeetingTaskError> {
    return this.#ask((reply) => ({
      kind: "finalize",
      key,
      recording,
      sourcePath,
      smartSummary,
      reply,
    }));
  }

  /** When the meeting started (its recording is archived on that day); none without a saved Task. */
  archiveTime(key: string): Effect.Effect<number | undefined, MeetingTaskError> {
    return this.#ask((reply) => ({ kind: "archiveTime", key, reply }));
  }

  /** Recording start context for `key`: archive timestamp and whether to isolate audio in local non-synced storage. */
  startTarget(
    key: string
  ): Effect.Effect<
    { archiveAtMs?: number; localStorageWorkspaceId?: string },
    MeetingTaskError
  > {
    return this.#ask((reply) => ({ kind: "startTarget", key, reply }));
  }

  /**
   * Sends the account's saved commands that wait again, and archives outputs that wait. `person`: a person's Retry,
   * which shows how archiving ends again, a failure shown before included.
   */
  retryPending(
    personOrOptions: boolean | RetryPendingOptions = false
  ): Effect.Effect<void, MeetingTaskError> {
    const opts: RetryPendingOptions =
      typeof personOrOptions === "boolean"
        ? { person: personOrOptions }
        : personOrOptions;
    return this.#ask((reply) => ({
      kind: "retry",
      person: opts.person ?? false,
      ...(opts.occurrenceId ? { occurrenceId: opts.occurrenceId } : {}),
      ...(opts.rebindToActive ? { rebindToActive: true } : {}),
      reply,
    }));
  }

  /** Drops one finalized recording from the pending sync queue; files in Drive/local disk stay intact. */
  discardPending(occurrenceId: string): Effect.Effect<void, MeetingTaskError> {
    return this.#ask((reply) => ({ kind: "discardPending", id: occurrenceId, reply }));
  }

  refreshPending(): void {
    if (!this.#closed) this.#notifyPending();
  }

  /** Snapshot of finalized local recordings still uploading, queued, or failed for the signed-in account. */
  pendingSyncs(): MeetingPendingSyncItem[] {
    const account = this.account();
    if (!account || this.#closed) return [];
    const items: MeetingPendingSyncItem[] = [];
    for (const entry of this.#entries) {
      if (entry.account !== account || !entry.final) continue;
      const id = entry.entry.occurrence_id;
      const versionPending =
        entry.action === "finalize" &&
        (entry.receipt?.meeting.version ?? -1) < entry.version;
      const uploadError = this.#pendingErrors.get(id);
      const archiveFailure = this.#archiveFailures.get(id);
      const isUploading = this.#uploadingId === id;
      if (!versionPending && !isUploading && !uploadError && !archiveFailure) continue;
      const totalParts =
        entry.upload && entry.file && entry.file.size > 0
          ? Math.max(1, Math.ceil(entry.file.size / entry.upload.partSize))
          : undefined;
      const uploadProgress =
        entry.upload && totalParts !== undefined
          ? {
              uploadedParts: Math.min(entry.upload.etags.length, totalParts),
              totalParts,
            }
          : undefined;
      const status: MeetingPendingSyncItem["status"] = isUploading
        ? "uploading"
        : uploadError || archiveFailure
          ? "error"
          : "pending";
      const archive = !uploadError ? archiveFailure : undefined;
      const error =
        uploadError ??
        (archive
          ? meetingArchiveError(archive, this.#locale(), {
              localOnly: this.#isLocalArchiveTarget(entry),
            })
          : undefined);
      const task = taskReference(entry);
      const workspaceInfo = this.#workspaceInfoFor(entry);
      const candidate: MeetingPendingSyncItem = {
        occurrenceId: id,
        title: entry.entry.name,
        archiveDate: entry.entry.archive_date,
        startedAt: entry.entry.started_at,
        status,
        ...(archive ? { archive } : {}),
        ...(error ? { error } : {}),
        ...(uploadProgress ? { uploadProgress } : {}),
        recording: entry.final.recording,
        ...(task ? { task } : {}),
        ...(workspaceInfo.workspaceId
          ? { workspaceId: workspaceInfo.workspaceId }
          : {}),
        ...(workspaceInfo.workspaceName
          ? { workspaceName: workspaceInfo.workspaceName }
          : {}),
        ...(workspaceInfo.workspaceKind
          ? { workspaceKind: workspaceInfo.workspaceKind }
          : {}),
      };
      const json = JSON.stringify(candidate);
      const cached = this.#lastPendingById.get(id);
      if (cached && cached.json === json) {
        items.push(cached.item);
      } else {
        this.#lastPendingById.set(id, { json, item: candidate });
        items.push(candidate);
      }
    }
    const activeIds = new Set(items.map((item) => item.occurrenceId));
    for (const id of this.#lastPendingById.keys()) {
      if (!activeIds.has(id)) this.#lastPendingById.delete(id);
    }
    return items.toSorted((a, b) => b.startedAt - a.startedAt);
  }

  /**
   * The meetings present now. A Task entered for a meeting that ended unrecorded while nothing saw it end (Comma
   * quit, the Mac slept, the recorder showed an error, the account changed) is dismissed, so it does not stay in
   * progress. One left by a restart while its app still holds a meeting stays, for the continuity question.
   * Manual recordings that are no longer live are dismissed (if unrecorded) or discarded (if interrupted mid-capture).
   */
  settle(options: {
    meetings: readonly MeetingPresenceMeeting[];
    presenceAvailable: boolean;
    captureKnown: boolean;
    liveManualKey?: string | undefined;
  }): void {
    if (!this.#closed)
      Queue.offerUnsafe(this.#commands, {
        kind: "settle",
        meetings: options.meetings,
        presenceAvailable: options.presenceAvailable,
        captureKnown: options.captureKnown,
        liveManualKey: options.liveManualKey,
      });
  }

  close(): void {
    this.#closed = true;
    this.#ctx.runner.close(this.#scope);
  }

  #ask<A>(command: (reply: Reply<A>) => Command): Effect.Effect<A, MeetingTaskError> {
    return Effect.gen({ self: this }, function* () {
      if (this.#closed)
        return yield* Effect.fail(new MeetingTaskError("Meeting sync is closed."));
      const reply = yield* Deferred.make<A, MeetingTaskError>();
      yield* Queue.offer(this.#commands, command(reply));
      return yield* Deferred.await(reply);
    });
  }

  /** The journal from device storage, or once from the one Main kept before the core. */
  #load(): Effect.Effect<void> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const kept = yield* Effect.exit(ctx.host.storageGet(MEETING_JOURNAL_KEY));
      let text: string | null = "";
      let legacy = false;
      if (Exit.isSuccess(kept)) {
        if (kept.value) text = fromUtf8(kept.value);
        else {
          const old = yield* Effect.exit(meetingCommand(this.#ports, "legacy", null));
          text = Exit.isSuccess(old) ? old.value : "";
          legacy = true;
        }
      }
      if (text === null) return;
      const entries =
        text.length > 512_000
          ? Option.none()
          : yield* Effect.option(
              Effect.try(() => journalSchema.parse(JSON.parse(text)))
            );
      if (Option.isNone(entries)) {
        this.#loadError =
          "Saved meeting sync data could not be read. Audio recording remains available; restore the meeting journal before syncing Tasks.";
        return;
      }
      this.#entries = entries.value;
      // Main's journal is carried over once: from now on the device keeps it.
      if (legacy) yield* Effect.ignore(this.#persist());
      this.#notifyPending();
    });
  }

  /** One command, start to end; what it fails with is its caller's. */
  #handle(command: Command): Effect.Effect<void> {
    const answer = <A>(reply: Reply<A>, effect: Effect.Effect<A, unknown>) =>
      effect.pipe(
        Effect.mapError(asTaskError),
        Effect.exit,
        Effect.flatMap((exit) => Deferred.done(reply, exit)),
        Effect.asVoid
      );
    switch (command.kind) {
      case "enter":
        return Effect.suspend(() => {
          const ready = this.#ready();
          if (ready) return answer(command.reply, ready);
          const key = `${this.account()}:${command.meeting.key}`;
          if (this.#current.has(key)) {
            const existing = this.#get(command.meeting.key);
            if (!command.rebindActive || !existing) {
              return answer(
                command.reply,
                Effect.sync(() => this.#startTargetFor(existing))
              );
            }
            return this.#rebindIfNeeded(command.meeting, existing, command.reply);
          }
          return this.#enter(command.meeting).pipe(
            Effect.exit,
            Effect.flatMap((exit) => {
              if (!Exit.isSuccess(exit)) {
                return Deferred.done(
                  command.reply,
                  Exit.fail(asTaskError(Cause.squash(exit.cause)))
                );
              }
              const target = this.#startTargetFor(exit.value);
              if (this.#isSyncLocallyBlocked(exit.value)) {
                return this.#syncQuietly(exit.value).pipe(
                  Effect.andThen(Deferred.done(command.reply, Exit.succeed(target)))
                );
              }
              return Deferred.done(command.reply, Exit.succeed(target)).pipe(
                Effect.andThen(this.#syncQuietly(exit.value))
              );
            }),
            Effect.ignoreCause
          );
        });
      case "change":
        return this.#change(command);
      case "finalize":
        return answer(command.reply, this.#finalize(command));
      case "archiveTime":
        return answer(
          command.reply,
          Effect.sync(() => this.#get(command.key)?.entry.started_at)
        );
      case "startTarget":
        return answer(
          command.reply,
          Effect.sync(() => this.#startTargetFor(this.#get(command.key)))
        );
      case "retry":
        return answer(
          command.reply,
          this.#retryPending({
            person: command.person,
            occurrenceId: command.occurrenceId,
            rebindToActive: command.rebindToActive,
          })
        );
      case "discardPending":
        return answer(command.reply, this.#discardPending(command.id));
      case "resend":
        return answer(
          command.reply,
          Effect.suspend(() => {
            const entry = this.#entries.find(
              (e) => e.entry.occurrence_id === command.id
            );
            if (!entry || this.#closed || entry.account !== this.account())
              return Effect.fail(new MeetingTaskError("The meeting account changed."));
            this.#show(entry, "pending");
            return this.#sync(entry, { lease: command.lease });
          })
        );
      case "checkpoint":
        return answer(
          command.reply,
          Effect.suspend(() => {
            const entry = this.#entries.find(
              (e) => e.entry.occurrence_id === command.job.id
            );
            if (!entry) return Effect.void;
            entry.outputs = [...command.job.completed];
            return this.#persist();
          })
        );
      case "settle":
        return this.#settle(
          command.meetings,
          command.presenceAvailable,
          command.captureKnown,
          command.liveManualKey
        );
      case "archived":
        return Effect.gen({ self: this }, function* () {
          const { job, end } = command;
          this.#outputs?.held.delete(job.id);
          if (this.#closed || job.account !== this.account()) return;
          const entry = this.#entries.find((e) => e.entry.occurrence_id === job.id);
          if (!entry) return;
          // A failure shown once is tried again quietly (a launch, a new session) until the outputs are saved.
          // Keep it visible in `pendingSyncs` so Settings always offers Retry/Discard and never ghosts the 32-entry cap.
          const shown = entry.archiveFailureShown === true;
          if (!shown || end === "done") {
            this.#publish(entry.key, {
              status: "synced",
              task: {
                groupId: job.groupId,
                taskId: job.taskId,
                workspaceId: job.workspaceId,
              },
              archive: end === "settled" ? "missing" : end,
              recording: job.recording,
            });
          }
          if (end === "done") {
            this.#pendingErrors.delete(job.id);
            this.#archiveFailures.delete(job.id);
            if (shown) delete entry.archiveFailureShown;
          } else {
            this.#pendingErrors.delete(job.id);
            this.#archiveFailures.set(job.id, end === "settled" ? "missing" : end);
            if (!shown) entry.archiveFailureShown = true;
          }
          if (shown ? end === "done" : end !== "done")
            yield* Effect.ignore(this.#persist());
          this.#notifyPending();
        });
    }
  }

  #notifyPending(): void {
    if (this.#closed || !this.#onPendingChanged) return;
    const items = this.pendingSyncs();
    const json = JSON.stringify(items);
    if (json === this.#lastPendingJson) return;
    this.#lastPendingJson = json;
    this.#onPendingChanged(items);
  }

  #isSyncLocallyBlocked(entry: Entry): boolean {
    if (!entry.workspace) return false;
    const account = this.#ctx.session.current();
    if (!account || `${account.lease.audience}:${account.userId}` !== entry.account) {
      return false;
    }
    if (this.#workspaces.lost(account)?.id === entry.workspace.id) return true;
    const list = this.#workspaces.list(account);
    if (!list || list.length === 0) return false;
    const bound = list.find((w) => w.id === entry.workspace!.id);
    return !bound || !workspaceUsable(bound);
  }

  #startTargetFor(entry: Entry | undefined): MeetingStartTarget {
    const archiveAtMs = entry?.entry.started_at;
    const localStorageWorkspaceId = localStorageWorkspaceIdFor(
      this.#workspaces,
      this.#ctx.session.current(),
      entry?.workspace?.id
    );
    return {
      ...(archiveAtMs !== undefined ? { archiveAtMs } : {}),
      ...(localStorageWorkspaceId ? { localStorageWorkspaceId } : {}),
    };
  }

  #isLocalArchiveTarget(entry: Entry): boolean {
    if (entry.final?.recording.driveFile.space.startsWith("local:")) return true;
    const workspaceId = entry.workspace?.id;
    if (!workspaceId) return false;
    const currentAccount = this.#ctx.session.current();
    const wsList =
      currentAccount &&
      `${currentAccount.lease.audience}:${currentAccount.userId}` === entry.account
        ? this.#workspaces.list(currentAccount)
        : null;
    const matchedWs = wsList?.find((w) => w.id === workspaceId);
    return matchedWs ? !getWorkspaceCapabilities(matchedWs).has("localDrive") : false;
  }

  #workspaceInfoFor(entry: Entry): {
    workspaceId?: string;
    workspaceName?: string;
    workspaceKind?: WorkspaceSummary["kind"];
  } {
    const account = this.#ctx.session.current();
    const sameAccount = Boolean(
      account && `${account.lease.audience}:${account.userId}` === entry.account
    );
    const workspaceId = entry.workspace?.id;
    if (!workspaceId) {
      if (sameAccount && account && entry.receipt?.group_id) {
        const byGroup = this.#workspaces
          .list(account)
          ?.find((workspace) => workspace.group_id === entry.receipt!.group_id);
        if (byGroup) {
          return {
            workspaceId: byGroup.id,
            workspaceName: byGroup.org_name ?? byGroup.name,
            ...(byGroup.kind ? { workspaceKind: byGroup.kind } : {}),
          };
        }
      }
      return {};
    }
    if (!sameAccount || !account) {
      return { workspaceId };
    }
    const lost = this.#workspaces.lost(account);
    if (lost?.id === workspaceId) {
      return {
        workspaceId,
        workspaceName: lost.orgName ?? lost.name,
        ...(lost.kind ? { workspaceKind: lost.kind } : {}),
      };
    }
    const matched = this.#workspaces
      .list(account)
      ?.find((workspace) => workspace.id === workspaceId);
    if (!matched) return { workspaceId };
    return {
      workspaceId,
      workspaceName: matched.org_name ?? matched.name,
      ...(matched.kind ? { workspaceKind: matched.kind } : {}),
    };
  }

  #discardPending(occurrenceId: string): Effect.Effect<void, unknown> {
    return Effect.gen({ self: this }, function* () {
      const account = this.account();
      if (!account) return;
      const target = this.#entries.find(
        (e) => e.account === account && e.entry.occurrence_id === occurrenceId
      );
      if (!target) return;
      const previousEntries = this.#entries;
      const removedCurrent: [string, string][] = [];
      this.#entries = this.#entries.filter((e) => e !== target);
      for (const [k, id] of this.#current) {
        if (id === occurrenceId) {
          removedCurrent.push([k, id]);
          this.#current.delete(k);
        }
      }
      const persisted = yield* Effect.exit(this.#persist());
      if (Exit.isFailure(persisted)) {
        this.#entries = previousEntries;
        for (const [k, id] of removedCurrent) this.#current.set(k, id);
        return yield* Effect.failCause(persisted.cause);
      }
      const retry = this.#retries.get(occurrenceId);
      if (retry) {
        this.#ctx.runner.interrupt(retry);
        this.#retries.delete(occurrenceId);
      }
      this.#pendingErrors.delete(occurrenceId);
      this.#archiveFailures.delete(occurrenceId);
      this.#notifyPending();
    });
  }

  /** Why the lane cannot take a meeting now, if it cannot. */
  #ready(): Effect.Effect<never, MeetingTaskError> | null {
    if (this.#loadError) return Effect.fail(new MeetingTaskError(this.#loadError));
    if (this.#closed)
      return Effect.fail(new MeetingTaskError("Meeting sync is closed."));
    if (!this.account())
      return Effect.fail(new MeetingTaskError("Sign in to sync this meeting."));
    return null;
  }

  /**
   * Rebinds an unrecorded detected meeting to the currently active workspace when the person
   * switched workspaces between detection and starting recording.
   */
  #rebindIfNeeded(
    meeting: MeetingPresenceMeeting,
    existing: Entry,
    reply: Reply<MeetingStartTarget>
  ): Effect.Effect<void> {
    const account = this.#ctx.session.current();
    const accountKey = this.account();
    if (
      !account ||
      !accountKey ||
      `${account.lease.audience}:${account.userId}` !== existing.account
    )
      return Deferred.done(reply, Exit.succeed(this.#startTargetFor(existing))).pipe(
        Effect.asVoid
      );
    const lost = this.#workspaces.lostTarget(account);
    const active = lost ? null : this.#workspaces.targetForAccount(account);
    const workspaceKnown = lost !== null || active !== undefined;
    const targetWorkspace = lost
      ? { id: lost.id, group_id: lost.groupId }
      : active
        ? { id: active.id, group_id: active.group_id }
        : undefined;
    const targetWorkspaceId = targetWorkspace?.id ?? null;
    const currentWorkspaceId = existing.workspace?.id ?? null;
    const canRebind =
      workspaceKnown &&
      !existing.final &&
      !closedWithoutAudio(existing) &&
      !existing.action &&
      (!existing.receipt || existing.receipt.meeting.phase === "awaiting_recording") &&
      currentWorkspaceId !== targetWorkspaceId;
    if (!canRebind)
      return Deferred.done(reply, Exit.succeed(this.#startTargetFor(existing))).pipe(
        Effect.asVoid
      );
    if (!existing.receipt) {
      // Update binding before recording starts. Rotate occurrence_id when a prior workspace
      // was already bound so an uncertain/dropped POST on the old group never shares an id.
      return Effect.gen({ self: this }, function* () {
        if (existing.workspace) {
          existing.entry = {
            ...existing.entry,
            occurrence_id: this.#uuid(),
          };
          this.#current.set(
            `${accountKey}:${existing.key}`,
            existing.entry.occurrence_id
          );
        }
        if (targetWorkspace) existing.workspace = targetWorkspace;
        else delete existing.workspace;
        yield* this.#persist();
        this.#show(existing, "pending");
        return existing;
      }).pipe(
        Effect.exit,
        Effect.flatMap((exit) =>
          Deferred.done(
            reply,
            Exit.isSuccess(exit)
              ? Exit.succeed(this.#startTargetFor(exit.value))
              : Exit.fail(asTaskError(Cause.squash(exit.cause)))
          ).pipe(
            Effect.andThen(
              Exit.isSuccess(exit) ? this.#syncQuietly(exit.value) : Effect.void
            )
          )
        ),
        Effect.ignoreCause
      );
    }
    return Effect.gen({ self: this }, function* () {
      const replacement = yield* this.#enter(meeting, existing);
      existing.action = "dismiss";
      existing.version++;
      yield* this.#persist();
      return { dismissed: existing, replacement };
    }).pipe(
      Effect.exit,
      Effect.flatMap((exit) =>
        Deferred.done(
          reply,
          Exit.isSuccess(exit)
            ? Exit.succeed(this.#startTargetFor(exit.value.replacement))
            : Exit.fail(asTaskError(Cause.squash(exit.cause)))
        ).pipe(
          Effect.andThen(
            Exit.isSuccess(exit)
              ? this.#syncQuietly(exit.value.dismissed).pipe(
                  Effect.andThen(this.#syncQuietly(exit.value.replacement))
                )
              : Effect.void
          )
        )
      ),
      Effect.ignoreCause
    );
  }

  /** Saves a new occurrence for `meeting` (or resumes the one before a restart, when the person says so). */
  #enter(
    meeting: MeetingPresenceMeeting,
    replaced?: Entry
  ): Effect.Effect<Entry, unknown> {
    return Effect.gen({ self: this }, function* () {
      const account = this.account()!;
      // A restarted detector cannot prove continuity. Ask before reusing its old Task.
      // A replaced occurrence keeps its live presence key, which proves continuity.
      // A restarted core adopting a live manual capture keeps its unique `manual:<now>:<seq>` key,
      // which proves continuity without asking.
      const owned = new Set(this.#current.values());
      const exactManual =
        !replaced && meeting.kind === "manual"
          ? this.#entries.find(
              (e) =>
                e.account === account &&
                e.key === meeting.key &&
                !e.final &&
                !closedWithoutAudio(e) &&
                e.action !== "dismiss" &&
                e.action !== "discard" &&
                !owned.has(e.entry.occurrence_id)
            )
          : undefined;
      const currentAccount = this.#ctx.session.current();
      const accountMatches =
        currentAccount !== null &&
        `${currentAccount.lease.audience}:${currentAccount.userId}` === account;
      const lostWorkspace = accountMatches
        ? this.#workspaces.lostTarget(currentAccount)
        : null;
      const activeWorkspace =
        accountMatches && !lostWorkspace
          ? this.#workspaces.targetForAccount(currentAccount)
          : undefined;
      // Persist the intended workspace even while provisioning or lost so local:T audio and
      // journal binding stay locked to that workspace and can never be hijacked after switching.
      const intendedWorkspace = lostWorkspace
        ? { id: lostWorkspace.id, group_id: lostWorkspace.groupId }
        : activeWorkspace
          ? { id: activeWorkspace.id, group_id: activeWorkspace.group_id }
          : undefined;
      const prior =
        replaced || meeting.kind === "manual"
          ? undefined
          : this.#entries.find(
              (e) =>
                e.account === account &&
                !isManualMeetingKey(e.key) &&
                e.app === meeting.name &&
                !e.final &&
                !closedWithoutAudio(e) &&
                e.action !== "dismiss" &&
                e.action !== "discard" &&
                !owned.has(e.entry.occurrence_id) &&
                (intendedWorkspace === undefined ||
                  e.workspace?.id === intendedWorkspace.id)
            );
      let entry: Entry | undefined = exactManual;
      if (prior) {
        // Main asks whether this is the app's previous meeting.
        const answer = yield* meetingCommand(this.#ports, "recover", {
          name: prior.app,
        });
        if (answer === "resume") entry = prior;
        else if (!prior.action) {
          // The person declined an unrecorded occurrence; dismiss it cleanly.
          // Do not auto-discard an already-recorded/paused server Task without confirmation.
          prior.action = "dismiss";
          prior.version++;
          yield* this.#persist();
          yield* this.#syncQuietly(prior);
        }
      }
      if (this.account() !== account || this.#closed)
        return yield* Effect.fail(new MeetingTaskError("The meeting account changed."));
      if (!entry) {
        // The replaced occurrence keeps the key until its replacement is saved.
        this.#entries = this.#entries.filter(
          (e) =>
            e === replaced ||
            !(
              closedWithoutAudio(e) ||
              (e.receipt &&
                e.receipt.meeting.version === e.version &&
                (e.action === "dismiss" ||
                  e.action === "discard" ||
                  (e.action === "finalize" &&
                    (!e.final?.smartSummary || e.outputs.length === 3))))
            )
        );
        const retained = new Set(this.#entries.map((e) => e.entry.occurrence_id));
        for (const [currentKey, id] of this.#current)
          if (!retained.has(id)) this.#current.delete(currentKey);
        if (this.#entries.length >= 32)
          return yield* Effect.fail(
            new MeetingTaskError(
              "32 meetings are waiting to sync. Resolve them before creating another meeting Task."
            )
          );
        const now = DateTime.makeZonedUnsafe(this.#ctx.now(), {
          timeZone: DateTime.zoneMakeLocal(),
        });
        // The same meeting keeps its start time (so its title) and the archive date of its recording.
        const startedAt = replaced?.entry.started_at ?? DateTime.toEpochMillis(now);
        entry = {
          account,
          key: meeting.key,
          app: meeting.name,
          version: 0,
          outputs: [],
          ...(intendedWorkspace ? { workspace: intendedWorkspace } : {}),
          entry: {
            occurrence_id: this.#uuid(),
            name: meetingTitle(meeting, startedAt, this.#locale()),
            started_at: startedAt,
            archive_date: replaced?.entry.archive_date ?? DateTime.formatIsoDate(now),
          },
        };
        this.#entries.push(entry);
      }
      const saved = entry;
      saved.key = meeting.key;
      yield* this.#persist();
      this.#current.set(`${account}:${meeting.key}`, saved.entry.occurrence_id);
      // The closed occurrence leaves the journal with the next write, now that its key moved.
      if (replaced && closedWithoutAudio(replaced))
        this.#entries = this.#entries.filter((e) => e !== replaced);
      this.#show(saved, "pending");
      return saved;
    });
  }

  #change(command: Extract<Command, { kind: "change" }>): Effect.Effect<void> {
    const { meeting, action, reply } = command;
    return Effect.gen({ self: this }, function* () {
      const ready = this.#ready();
      if (ready) return yield* ready;
      let entry = this.#get(meeting.key);
      if (!entry) {
        entry = yield* this.#enter(meeting);
        yield* this.#syncQuietly(entry);
      }
      if (entry.final) return null;
      if (
        entry.action === "dismiss" ||
        entry.action === "discard" ||
        closedWithoutAudio(entry)
      ) {
        // Presence can offer the same meeting again after its occurrence closed.
        if (action === "dismiss" || action === "discard") return null;
        entry = yield* this.#enter(meeting, entry);
      }
      entry.action = action === "dismiss" ? closeAction(entry) : action;
      entry.version++;
      yield* this.#persist();
      this.#show(entry, "pending");
      return entry;
    }).pipe(
      Effect.exit,
      Effect.flatMap((exit) =>
        Deferred.done(
          reply,
          Exit.isSuccess(exit)
            ? Exit.void
            : Exit.fail(asTaskError(Cause.squash(exit.cause)))
        ).pipe(
          Effect.andThen(
            Exit.isSuccess(exit) && exit.value
              ? this.#syncQuietly(exit.value)
              : Effect.void
          )
        )
      ),
      Effect.ignoreCause
    );
  }

  #finalize(
    command: Extract<Command, { kind: "finalize" }>
  ): Effect.Effect<MeetingTaskReference, MeetingTaskError> {
    return Effect.gen({ self: this }, function* () {
      const entry = this.#get(command.key);
      if (!entry)
        return yield* Effect.fail(
          new MeetingTaskError("This meeting has no saved Task association.")
        );
      if (!entry.final) {
        entry.final = {
          recording: command.recording,
          sourcePath: command.sourcePath,
          smartSummary: command.smartSummary,
          recordingId: this.#uuid(),
        };
        entry.action = "finalize";
        entry.version++;
        const saved = yield* Effect.exit(this.#persist());
        if (Exit.isFailure(saved)) {
          const message = meetingSubmissionError(
            "journal",
            saved.cause,
            this.#locale()
          );
          this.#show(entry, "error", message);
          this.#report(entry, "journal", message);
          return yield* Effect.fail(new MeetingTaskError(message));
        }
      }
      this.#show(entry, "pending");
      return yield* this.#sync(entry, { schedule: true });
    });
  }

  #retryPending(options: {
    person: boolean;
    occurrenceId?: string | undefined;
    rebindToActive?: boolean | undefined;
  }): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      if (this.#loadError || this.#closed) return;
      const account = this.account();
      // Archive workers of another account stop, without writing what they read.
      if (this.#outputs && this.#outputs.account !== account) {
        this.#ctx.runner.close(this.#outputs.scope);
        this.#outputs = null;
      }
      const { person, occurrenceId, rebindToActive } = options;
      const matchesTarget = (e: Entry) =>
        e.account === account &&
        (!occurrenceId || e.entry.occurrence_id === occurrenceId);
      const shown = person
        ? this.#entries.filter((e) => matchesTarget(e) && e.archiveFailureShown)
        : [];
      let clearedArchive = false;
      for (const entry of shown) delete entry.archiveFailureShown;
      if (person) {
        for (const entry of this.#entries) {
          if (
            matchesTarget(entry) &&
            this.#archiveFailures.delete(entry.entry.occurrence_id)
          ) {
            clearedArchive = true;
          }
        }
      }
      if (shown.length > 0) yield* Effect.ignore(this.#persist());
      if (clearedArchive) this.#notifyPending();

      const currentAccount = this.#ctx.session.current();
      // Explicit cross-workspace rebind requires a specific occurrenceId so callers
      // cannot accidentally bulk-rebind every pending recording across workspaces.
      const targetWorkspace: Workspace | null =
        person &&
        rebindToActive &&
        Boolean(occurrenceId) &&
        currentAccount &&
        `${currentAccount.lease.audience}:${currentAccount.userId}` === account &&
        !this.#workspaces.lostTarget(currentAccount)
          ? (this.#workspaces.targetForAccount(currentAccount) ?? null)
          : null;
      const usableTarget =
        targetWorkspace && workspaceUsable(targetWorkspace) ? targetWorkspace : null;

      const watchedEntries = this.#entries.filter(matchesTarget);
      const pending = watchedEntries.filter(
        (entry) =>
          !closedWithoutAudio(entry) &&
          (!entry.receipt ||
            entry.receipt.meeting.version < entry.version ||
            entry.receipt.meeting.phase === "saving")
      );
      const oldClosures: {
        account: Account;
        groupId: string;
        occurrenceId: string;
        action: "dismiss" | "discard";
        version: number;
      }[] = [];

      if (usableTarget && currentAccount) {
        let reboundAny = false;

        for (const entry of pending) {
          if (
            !entry.final ||
            entry.workspace?.id === usableTarget.id ||
            (entry.receipt && entry.receipt.meeting.version >= entry.version)
          ) {
            continue;
          }
          const oldId = entry.entry.occurrence_id;
          const oldReceipt = entry.receipt;
          const oldWorkspace = entry.workspace;
          const retryFiber = this.#retries.get(oldId);
          if (retryFiber) {
            this.#ctx.runner.interrupt(retryFiber);
            this.#retries.delete(oldId);
          }
          this.#pendingErrors.delete(oldId);
          this.#archiveFailures.delete(oldId);

          const newId = this.#uuid();
          entry.entry = { ...entry.entry, occurrence_id: newId };
          entry.workspace = {
            id: usableTarget.id,
            group_id: usableTarget.group_id,
          };
          entry.receipt = undefined;
          entry.upload = undefined;
          entry.uploaded = undefined;
          entry.outputs = [];
          delete entry.archiveFailureShown;
          // Keep entry.final.recording.driveFile pointing at the real audio file on disk
          // so Open folder / Open recording stays valid; #watchOutputs isolates archive outputs.
          for (const [k, v] of this.#current) {
            if (v === oldId) this.#current.set(k, newId);
          }
          if (
            oldReceipt &&
            oldWorkspace &&
            (oldReceipt.meeting.phase === "awaiting_recording" ||
              oldReceipt.meeting.phase === "recording" ||
              oldReceipt.meeting.phase === "paused")
          ) {
            oldClosures.push({
              account: currentAccount,
              groupId: oldWorkspace.group_id,
              occurrenceId: oldId,
              action:
                oldReceipt.meeting.phase === "awaiting_recording"
                  ? "dismiss"
                  : "discard",
              version: oldReceipt.meeting.version + 1,
            });
          }
          reboundAny = true;
        }
        if (reboundAny) {
          yield* Effect.ignore(this.#persist());
          this.#notifyPending();
        }
      }

      for (const entry of watchedEntries) {
        this.#watchOutputs(entry);
      }
      for (const close of oldClosures) {
        yield* Effect.ignore(
          this.#ctx.api.request(
            close.account,
            "POST",
            route`/v1/comma/groups/${close.groupId}/meeting-tasks/${close.occurrenceId}`,
            meetingTaskReceiptSchema,
            { action: close.action, version: close.version }
          )
        );
      }
      for (const entry of pending)
        yield* Effect.exit(this.#sync(entry, { schedule: true }));
    });
  }

  #settle(
    meetings: readonly MeetingPresenceMeeting[],
    presenceAvailable: boolean,
    captureKnown: boolean,
    liveManualKey: string | undefined
  ): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      if (this.#ready()) return;
      const account = this.account();
      const owned = new Set(this.#current.values());
      const stale: { entry: Entry; action: "dismiss" | "discard" }[] = [];
      for (const e of this.#entries) {
        if (e.account !== account || e.final || closedWithoutAudio(e)) continue;
        if (isManualMeetingKey(e.key)) {
          if (e.action === "dismiss" || e.action === "discard") continue;
          const action = closeAction(e);
          if (!captureKnown && action === "discard") continue;
          if (liveManualKey === e.key) continue;
          stale.push({ entry: e, action });
          continue;
        }
        if (
          presenceAvailable &&
          !e.action &&
          !meetings.some(
            (m) =>
              m.key === e.key || (m.name === e.app && !owned.has(e.entry.occurrence_id))
          )
        ) {
          stale.push({ entry: e, action: "dismiss" });
        }
      }
      if (stale.length === 0) return;
      for (const { entry, action } of stale) {
        entry.action = action;
        entry.version++;
      }
      yield* this.#persist();
      for (const { entry } of stale) yield* this.#syncQuietly(entry);
    }).pipe(Effect.ignore);
  }

  #get(key: string): Entry | undefined {
    const id = this.#current.get(`${this.account()}:${key}`);
    return this.#entries.find((e) => e.entry.occurrence_id === id);
  }

  /** The journal as it is now, in device storage. */
  #persist(): Effect.Effect<void, HostError> {
    return Effect.suspend(() =>
      this.#ctx.host.storageSet(
        MEETING_JOURNAL_KEY,
        utf8(JSON.stringify(this.#entries))
      )
    );
  }

  #uuid(): string {
    const bytes = new Uint8Array(16);
    this.#ctx.host.randomBytes(bytes);
    bytes[6] = (bytes[6]! & 0x0f) | 0x40;
    bytes[8] = (bytes[8]! & 0x3f) | 0x80;
    const hex = [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  }

  #show(entry: Entry, status: MeetingTaskState["status"], error?: string): void {
    if (entry.account !== this.account() || this.#closed) return;
    // Only the occurrence that owns the key publishes. A closed occurrence without a key
    // has no view, and its late result must not overwrite a replacement's saved card.
    const owner = this.#current.get(`${entry.account}:${entry.key}`);
    const closed =
      entry.action === "dismiss" ||
      entry.action === "discard" ||
      closedWithoutAudio(entry);
    if (owner ? owner !== entry.entry.occurrence_id : closed) return;
    const task = taskReference(entry);
    this.#publish(entry.key, {
      status,
      ...(task ? { task } : {}),
      ...(error ? { error } : {}),
    });
  }

  #report(entry: Entry, stage: MeetingSubmissionStage, message: string): void {
    console.warn("Meeting submission failed", {
      occurrenceId: entry.entry.occurrence_id,
      version: entry.version,
      stage,
      message,
    });
  }

  /** A summarized meeting's outputs, to the archive workers (one job per meeting at a time). */
  #watchOutputs(entry: Entry): void {
    if (
      !entry.final?.smartSummary ||
      !entry.receipt ||
      !entry.workspace ||
      entry.receipt.meeting.phase !== "processing" ||
      entry.outputs.length === 3 ||
      entry.account !== this.account()
    )
      return;
    const outputs = this.#outputs ?? this.#startOutputs(entry.account);
    if (outputs.held.has(entry.entry.occurrence_id)) return;
    outputs.held.add(entry.entry.occurrence_id);
    const isolatedSpace = `local:${entry.workspace.id}`;
    const outputRecording =
      this.#isLocalArchiveTarget(entry) &&
      entry.final.recording.driveFile.space !== isolatedSpace
        ? {
            ...entry.final.recording,
            driveFile: {
              ...entry.final.recording.driveFile,
              space: isolatedSpace,
            },
          }
        : entry.final.recording;
    Queue.offerUnsafe(outputs.jobs, {
      id: entry.entry.occurrence_id,
      account: entry.account,
      workspaceId: entry.workspace.id,
      groupId: entry.receipt.group_id,
      taskId: entry.receipt.task_id,
      title: entry.entry.name,
      recording: outputRecording,
      completed: [...entry.outputs],
    });
  }

  /** Two archive workers for `account`'s jobs: each job reports its checkpoints and its end to the lane. */
  #startOutputs(account: string): Outputs {
    const scope = this.#ctx.runner.child(this.#scope);
    const jobs = Effect.runSync(Queue.unbounded<MeetingOutputJob>());
    const outputs = { account, scope, jobs, held: new Set<string>() };
    this.#outputs = outputs;
    this.#ctx.runner.fork(
      Stream.fromQueue(jobs).pipe(
        Stream.mapEffect(
          (job) =>
            archiveMeetingOutputs(this.#ctx, this.#ports, job, () =>
              this.#ask((reply) => ({ kind: "checkpoint", job, reply }))
            ).pipe(
              Effect.exit,
              Effect.map((exit) =>
                Queue.offerUnsafe(this.#commands, {
                  kind: "archived",
                  job,
                  end: meetingOutputEnd(exit),
                })
              )
            ),
          { concurrency: 2, unordered: true }
        ),
        Stream.runDrain
      ),
      scope
    );
    return outputs;
  }

  /** Sends what `entry` saved; its failure is published, not thrown. */
  #syncQuietly(entry: Entry): Effect.Effect<void> {
    return Effect.ignore(this.#sync(entry, { schedule: true }));
  }

  /**
   * Sends what `entry` saved. `schedule`: a finalize that fails in a way a later try may fix is tried again on its own
   * (any earlier such retry of it ends: this send is newer). `lease`: a scheduled retry, sent only for that session.
   */
  #sync(
    entry: Entry,
    options: { schedule?: boolean; lease?: SessionLease }
  ): Effect.Effect<MeetingTaskReference, MeetingTaskError> {
    const ctx = this.#ctx;
    const id = entry.entry.occurrence_id;
    if (options.schedule) {
      const retry = this.#retries.get(id);
      if (retry) ctx.runner.interrupt(retry);
      this.#retries.delete(id);
    }
    let stage: MeetingSubmissionStage = "prepare";
    let lease: SessionLease | undefined;
    const send = Effect.gen({ self: this }, function* () {
      if (this.#closed || entry.account !== this.account())
        return yield* Effect.fail(new MeetingTaskError("The meeting account changed."));
      const account: Account = yield* ctx.session.account();
      if (`${account.lease.audience}:${account.userId}` !== entry.account)
        return yield* Effect.fail(new MeetingTaskError("The meeting account changed."));
      // A scheduled retry goes only for the session it was scheduled in.
      if (options.lease && !sameLease(options.lease, account.lease))
        return yield* Effect.fail(new CoreError("signed_out", "The session changed."));
      const current = account.lease;
      lease = current;
      if (!entry.workspace) {
        entry.workspace = yield* this.#resolveWorkspace(account);
        yield* this.#persist();
      } else {
        if (!this.#workspaces.list(account)) {
          yield* Effect.ignore(this.#workspaces.refresh(Priority.asked));
        }
        const lost = this.#workspaces.lost(account);
        if (lost?.id === entry.workspace.id) {
          return yield* Effect.fail(
            new CoreError(
              "workspace_lost",
              "The team workspace is no longer available."
            )
          );
        }
        const list = this.#workspaces.list(account);
        if (list && list.length > 0) {
          const bound = list.find((w) => w.id === entry.workspace!.id);
          if (!bound) {
            return yield* Effect.fail(
              new CoreError(
                "workspace_lost",
                "The team workspace is no longer available."
              )
            );
          }
          if (!workspaceUsable(bound)) {
            return yield* Effect.fail(
              new CoreError("unavailable", "Workspace is not ready.", 503)
            );
          }
        }
      }
      const workspace = entry.workspace;
      const boundWorkspaceMeta = this.#workspaces
        .list(account)
        ?.find((w) => w.id === workspace.id);
      const workspaceHasLocalDrive = boundWorkspaceMeta
        ? getWorkspaceCapabilities(boundWorkspaceMeta).has("localDrive")
        : !entry.final?.recording.driveFile.space.startsWith("local:");
      if (!entry.receipt) {
        entry.receipt = yield* ctx.api.request(
          account,
          "POST",
          route`/v1/comma/groups/${workspace.group_id}/meeting-tasks`,
          meetingTaskReceiptSchema,
          entry.entry
        );
        yield* this.#persist();
      }
      // A resend reuses the saved command and its idempotency identifiers.
      let recoveredMissingUpload = false;
      let fallbackToLegacyRef = false;
      let resnapshotted = false;
      while (
        !closedWithoutAudio(entry) &&
        (entry.receipt.meeting.version < entry.version ||
          (entry.final && entry.receipt.meeting.phase === "saving"))
      ) {
        const version = entry.version;
        let command: MeetingTaskCommand;
        if (entry.final) {
          const { recording, sourcePath, smartSummary, recordingId } = entry.final;
          if (!entry.file) {
            stage = "snapshot";
            entry.file = yield* meetingCommand(this.#ports, "snapshot", {
              lease: current,
              sourcePath,
            });
            yield* this.#persist();
          }
          const file: MeetingLocalFile = entry.file;
          if (
            !fallbackToLegacyRef &&
            ctx.host.uploadsLocalFiles &&
            ctx.host.readLocalFile
          ) {
            if (
              entry.uploaded &&
              (entry.uploaded.groupId !== workspace.group_id ||
                entry.uploaded.localFileRef !== file.localFileRef ||
                entry.uploaded.size !== file.size)
            ) {
              entry.uploaded = undefined;
              yield* this.#persist();
            }
            if (!entry.uploaded) {
              stage = "upload";
              const uploadExit = yield* Effect.exit(
                this.#uploadRecording(account, workspace.group_id, entry, file)
              );
              if (Exit.isFailure(uploadExit)) {
                const uploadError = Option.getOrUndefined(
                  Cause.findErrorOption(uploadExit.cause)
                );
                if (
                  !resnapshotted &&
                  sourcePath &&
                  uploadError instanceof HostError &&
                  !NON_RESNAPSHOT_HOST_ERRORS.has(uploadError.message)
                ) {
                  resnapshotted = true;
                  entry.file = undefined;
                  entry.upload = undefined;
                  entry.uploaded = undefined;
                  yield* this.#persist();
                  continue;
                }
                return yield* Effect.failCause(uploadExit.cause);
              }
            }
            const uploaded = entry.uploaded!;
            command = {
              action: "finalize",
              version,
              smart_summary: smartSummary,
              recording: {
                recording_id: recordingId,
                durationMs: recording.durationMs,
                driveFile: recording.driveFile,
              },
              file: {
                uploadedPath: uploaded.path,
                name: file.name,
                mediaType: file.mediaType,
                size: file.size,
              },
            };
          } else {
            stage = "register";
            yield* meetingCommand(this.#ports, "register", {
              lease: current,
              workspaceId: workspace.id,
              file,
            });
            command = {
              action: "finalize",
              version,
              smart_summary: smartSummary,
              recording: {
                recording_id: recordingId,
                durationMs: recording.durationMs,
                driveFile: recording.driveFile,
              },
              file: {
                localFileRef: file.localFileRef,
                name: file.name,
                mediaType: file.mediaType,
                size: file.size,
              },
            };
          }
        } else {
          command = {
            action: entry.action as "recording" | "paused" | "dismiss" | "discard",
            version,
          };
        }
        stage = "submit";
        const submitResult = yield* Effect.exit(
          ctx.api.request(
            account,
            "POST",
            route`/v1/comma/groups/${workspace.group_id}/meeting-tasks/${id}`,
            meetingTaskReceiptSchema,
            command
          )
        );
        if (Exit.isFailure(submitResult)) {
          const submitError = Option.getOrUndefined(
            Cause.findErrorOption(submitResult.cause)
          );
          if (
            command.action === "finalize" &&
            "uploadedPath" in command.file &&
            !recoveredMissingUpload &&
            submitError instanceof CoreError &&
            submitError.code === "task_upload_unavailable"
          ) {
            recoveredMissingUpload = true;
            entry.uploaded = undefined;
            entry.upload = undefined;
            yield* this.#persist();
            continue;
          }
          if (
            command.action === "finalize" &&
            "uploadedPath" in command.file &&
            workspaceHasLocalDrive &&
            !fallbackToLegacyRef &&
            submitError instanceof CoreError &&
            submitError.status === 400
          ) {
            fallbackToLegacyRef = true;
            continue;
          }
          return yield* Effect.failCause(submitResult.cause);
        }
        entry.receipt = submitResult.value;
        stage = "confirm";
        yield* this.#persist();
        if (command.action === "finalize" && "localFileRef" in command.file)
          yield* Effect.ignore(
            meetingCommand(this.#ports, "markBound", {
              localFileRef: command.file.localFileRef,
            })
          );
      }
      if (this.#uploadingId === id) this.#uploadingId = undefined;
      this.#pendingErrors.delete(id);
      this.#archiveFailures.delete(id);
      this.#show(entry, "synced");
      this.#watchOutputs(entry);
      this.#notifyPending();
      return {
        groupId: entry.receipt.group_id,
        taskId: entry.receipt.task_id,
        workspaceId: workspace.id,
      };
    });
    return send.pipe(
      Effect.catch((error: unknown) =>
        Effect.suspend(() => {
          if (this.#uploadingId === id) this.#uploadingId = undefined;
          const boundInfo = this.#workspaceInfoFor(entry);
          const message = meetingSubmissionError(stage, error, this.#locale(), {
            teamWorkspace: boundInfo.workspaceKind === "team",
          });
          const retryable =
            Boolean(entry.final && lease) && canRetryMeetingSubmission(stage, error);
          if (entry.final) {
            this.#archiveFailures.delete(id);
            this.#pendingErrors.set(id, message);
          }
          this.#show(entry, "error", message);
          this.#report(entry, stage, message);
          this.#notifyPending();
          const failure = new MeetingTaskError(message, retryable);
          if (options.schedule && retryable && lease)
            this.#scheduleRetry(entry, lease, failure);
          return Effect.fail(failure);
        })
      )
    );
  }

  /**
   * Resolves the active workspace for a meeting Task without crossing Team/Personal boundaries:
   * a lost or provisioning Team Workspace never falls back to a personal workspace.
   */
  #resolveWorkspace(
    account: Account
  ): Effect.Effect<{ id: string; group_id: string }, CoreError | MeetingTaskError> {
    return Effect.gen({ self: this }, function* () {
      if (this.#workspaces.lostTarget(account))
        return yield* Effect.fail(
          new CoreError("workspace_lost", "The team workspace is no longer available.")
        );
      if (!this.#workspaces.list(account)) {
        yield* this.#workspaces.refresh(Priority.asked);
      }
      if (this.#workspaces.lostTarget(account))
        return yield* Effect.fail(
          new CoreError("workspace_lost", "The team workspace is no longer available.")
        );
      const resolved = this.#workspaces.targetForAccount(account);
      if (resolved) {
        if (!workspaceUsable(resolved))
          return yield* Effect.fail(new MeetingTaskError("Workspace is not ready."));
        return { id: resolved.id, group_id: resolved.group_id };
      }
      const bootstrap = yield* this.#ctx.api.request(
        account,
        "POST",
        route`/v1/comma/me/bootstrap`,
        workspaceBootstrapSchema,
        {}
      );
      if (bootstrap.status !== "ready")
        return yield* Effect.fail(new MeetingTaskError("Workspace is not ready."));
      return {
        id: bootstrap.workspace.id,
        group_id: bootstrap.workspace.group_id,
      };
    });
  }

  /**
   * Uploads a meeting recording in resumable parts via `Comma.GroupFiles` multipart endpoints,
   * persisting progress in the journal after each part so restarts and sleep resume where they
   * left off. An expired server upload (HTTP 404) is discarded and restarted once automatically.
   */
  #uploadRecording(
    account: Account,
    groupId: string,
    entry: Entry,
    file: MeetingLocalFile
  ): Effect.Effect<void, CoreError | HostError> {
    const ctx = this.#ctx;
    const id = entry.entry.occurrence_id;
    const persist = () => this.#persist();
    const setUploading = (active: boolean) => {
      this.#uploadingId = active
        ? id
        : this.#uploadingId === id
          ? undefined
          : this.#uploadingId;
      if (active) {
        this.#pendingErrors.delete(id);
        this.#archiveFailures.delete(id);
      }
      this.#notifyPending();
    };
    const notifyProgress = () => this.#notifyPending();
    return Effect.gen(function* () {
      const readLocalFile = ctx.host.readLocalFile;
      if (!readLocalFile)
        return yield* new HostError("Local file reader is unavailable.");
      if (!Number.isInteger(file.size) || file.size <= 0)
        return yield* new HostError("Local recording file is empty.");
      setUploading(true);

      for (let attempt = 0; attempt < 2; attempt++) {
        if (
          entry.upload &&
          (entry.upload.groupId !== groupId ||
            entry.upload.localFileRef !== file.localFileRef ||
            entry.upload.partSize <= 0 ||
            entry.upload.etags.length > Math.ceil(file.size / entry.upload.partSize))
        ) {
          entry.upload = undefined;
          yield* persist();
        }
        const resumed = Boolean(entry.upload);
        if (!entry.upload) {
          const started = yield* ctx.api.request(
            account,
            "POST",
            route`/v1/comma/groups/${groupId}/uploads`,
            uploadStartSchema,
            { size: file.size }
          );
          entry.upload = {
            groupId,
            localFileRef: file.localFileRef,
            uploadId: started.upload_id,
            partSize: started.part_size,
            etags: [],
          };
          yield* persist();
          notifyProgress();
        }
        const upload = entry.upload;
        const basePath = route`/v1/comma/groups/${groupId}/uploads/${upload.uploadId}`;
        const totalParts = Math.ceil(file.size / upload.partSize);
        let expired = false;

        for (let part = upload.etags.length + 1; part <= totalParts; part++) {
          const offset = (part - 1) * upload.partSize;
          const expectedLength = Math.min(upload.partSize, file.size - offset);
          const body = yield* readLocalFile.call(
            ctx.host,
            file.localFileRef,
            offset,
            expectedLength
          );
          if (body.byteLength !== expectedLength)
            return yield* new HostError(
              "Local recording slice was shorter than expected."
            );
          const partExit = yield* Effect.exit(
            ctx.api.raw(account, "PUT", `${basePath}/parts/${part}`, {
              headers: [["content-type", "application/octet-stream"]],
              body,
              timeoutMs:
                REQUEST_TIMEOUT_MS + Math.ceil(body.byteLength / 8_192) * 1_000,
            })
          );
          if (Exit.isFailure(partExit)) {
            const err = Option.getOrUndefined(Cause.findErrorOption(partExit.cause));
            if (
              resumed &&
              attempt === 0 &&
              err instanceof CoreError &&
              (err.status === 404 || err.status === 400)
            ) {
              entry.upload = undefined;
              yield* persist();
              expired = true;
              break;
            }
            return yield* Effect.failCause(partExit.cause);
          }
          const parsedPart = yield* parseUploadJson(
            uploadPartSchema,
            partExit.value.body
          );
          upload.etags.push(parsedPart.etag);
          yield* persist();
          notifyProgress();
        }
        if (expired) continue;

        const doneExit = yield* Effect.exit(
          ctx.api.raw(account, "POST", `${basePath}/complete`, {
            headers: [["content-type", "application/json"]],
            body: utf8(JSON.stringify({ name: file.name, etags: upload.etags })),
            timeoutMs: REQUEST_TIMEOUT_MS + Math.ceil(file.size / 8_388_608) * 1_000,
          })
        );
        if (Exit.isFailure(doneExit)) {
          const err = Option.getOrUndefined(Cause.findErrorOption(doneExit.cause));
          if (
            resumed &&
            attempt === 0 &&
            err instanceof CoreError &&
            (err.status === 404 || err.status === 400)
          ) {
            entry.upload = undefined;
            yield* persist();
            continue;
          }
          return yield* Effect.failCause(doneExit.cause);
        }
        const done = yield* parseUploadJson(uploadCompleteSchema, doneExit.value.body);
        if (done.size !== file.size) {
          entry.upload = undefined;
          yield* persist();
          return yield* Effect.fail(
            new CoreError("invalid_response", "Uploaded recording size mismatch.")
          );
        }
        entry.uploaded = {
          groupId,
          localFileRef: file.localFileRef,
          path: done.path,
          name: done.name,
          size: done.size,
        };
        entry.upload = undefined;
        yield* persist();
        setUploading(false);
        return;
      }
    });
  }

  /** Tries the failed finalize again on the retry schedule, while the session it failed in is the current one. */
  #scheduleRetry(entry: Entry, lease: SessionLease, failure: MeetingTaskError): void {
    const id = entry.entry.occurrence_id;
    const useUploadBudget = Boolean(
      this.#ctx.host.uploadsLocalFiles && this.#ctx.host.readLocalFile
    );
    if (!useUploadBudget) {
      let first = true;
      const resend = Effect.suspend(() => {
        if (first) {
          first = false;
          return Effect.fail(failure);
        }
        return this.#ask<MeetingTaskReference>((reply) => ({
          kind: "resend",
          id,
          lease,
          reply,
        }));
      });
      const fiber = this.#ctx.runner.fork(
        Effect.ignore(
          Effect.retry(resend, {
            ...RETRY,
            while: (error: MeetingTaskError) =>
              error.retryable &&
              !this.#closed &&
              sameLease(lease, this.#ctx.session.lease()),
          })
        ),
        this.#scope
      );
      this.#retries.set(id, fiber as Fiber.Fiber<unknown, unknown>);
      return;
    }

    const progressKey = () =>
      `${entry.upload?.uploadId ?? ""}:${entry.upload?.etags.length ?? 0}:${entry.uploaded?.path ?? ""}`;
    const isAlive = () => !this.#closed && sameLease(lease, this.#ctx.session.lease());
    const resendOnce = () =>
      this.#ask<MeetingTaskReference>((reply) => ({
        kind: "resend",
        id,
        lease,
        reply,
      }));
    const fiber = this.#ctx.runner.fork(
      Effect.gen(function* () {
        let lastProgress = progressKey();
        let stalls = 0;
        let lastError: MeetingTaskError = failure;
        while (
          lastError.retryable &&
          isAlive() &&
          stalls < UPLOAD_RETRY_DELAYS_MS.length
        ) {
          const delayMs = UPLOAD_RETRY_DELAYS_MS[stalls]!;
          yield* Effect.sleep(Duration.millis(delayMs));
          if (!isAlive()) return;
          const attempt = yield* Effect.exit(resendOnce());
          if (Exit.isSuccess(attempt)) return;
          const err = Option.getOrUndefined(Cause.findErrorOption(attempt.cause));
          if (!(err instanceof MeetingTaskError) || !err.retryable) return;
          lastError = err;
          const currentProgress = progressKey();
          if (currentProgress !== lastProgress) {
            lastProgress = currentProgress;
            stalls = 0;
          } else {
            stalls += 1;
          }
        }
      }),
      this.#scope
    );
    this.#retries.set(id, fiber as Fiber.Fiber<unknown, unknown>);
  }
}
