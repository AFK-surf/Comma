import { getWorkspaceCapabilities } from "./workspace-capabilities.ts";
// The desktop's voice call to the Router: `voiceCall.start` makes a voice key for the call (one hour, deleted when the
// call ends), Main opens the `comma.voice.v1` socket with it (docs/messaging-voice.md#websocket-voice-api), and the
// call is `calling` until Salix answers `session.started`, then `connected` until the call ends. The call's audio goes
// between Main's socket and the window's speaker and microphone; only the socket's text messages come here: who the
// call speaks as (`session.started`, `call.identity`), what the Router is doing (`call.state`), the work it took on
// (`delegation.updated`) and the captions (`transcript`). A host without the socket (the web) makes no calls.
//
// A team workspace has no calls (product decision, zanwei.guo, 2026-12-01): `voiceCall.start` refuses one of a team
// workspace, or of one the account does not have, before any request (`forbidden`, `not_found`).
//
// A connected call whose socket drops for no reason of the call's own (not a hang-up, a `session.ended`, or a close
// that says the call cannot go on) is `reconnecting`: Main opens a new socket with the same key and the first frame is
// `session.resume` with the token `session.started` gave, after 0.5 s, 1.5 s, then every 3 s, for at most 15 s from the
// drop. Salix answers `session.started` with `resumed` and the call is `connected` again, with the same start time;
// a close 4404 (the call is gone) or the 15 s passing ends it.
//
// How the Router takes the call is Salix's to say (`call.mode`, again on each resume): `voice`, or `cua`, where it does
// work on a computer and shows its steps as text. A call started for that (`initialMode` `cua`) asks for it once Salix
// answers, and is text only: the window plays and records nothing (Main keeps the socket alive and acknowledges the
// Router's audio itself), since its requests come as text (`voiceCall.sendCommand`, `call.command`). A request goes
// once Salix says the call speaks as the Router; until then it waits, and it fails when the call ends first (every way
// a call ends goes through `#reset`), when Salix says it does not, or when it is withdrawn. Each call has its number
// (`generation`), which a request or a hang-up can name, so neither reaches another call.
//
// The window reports what its audio measured (`voiceCall.reportAudio`); Salix hears the latest as `client.metrics`
// every 10 s while connected and once before a hang-up. No audio or text goes in it.
//
// Bounds: one call at a time; one key request and one delete per call; at most one workspace list read per call; at
// most 9 socket opens per drop; one metrics frame per 10 s; 40 caption turns of at most 2,000 characters, every running
// delegation and the 8 newest finished; 8 requests waiting for the call to connect (Salix's own bound on requests in
// flight).
import { CoreError, Priority, type Value } from "@comma/core-kernel";
import { DateTime, Deferred, Duration, Effect, type Fiber } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import { voiceKeyCreatedSchema } from "./comma/schemas.ts";
import type {
  VoiceCallAudioStats,
  VoiceCallDelegation,
  VoiceCallFile,
  VoiceCallMode,
  VoiceCallState,
  VoiceCallTranscript,
  VoiceCallValue,
} from "./contract.ts";
import type { Ctx } from "./ctx.ts";
import type { Account } from "./account.ts";
import type { VoiceCallPorts, VoiceCallSocketEvent } from "./host.ts";
import type { Workspaces } from "./workspaces.ts";

const keysPath = (ws: string) => route`/v1/comma/workspaces/${ws}/voice-api-keys`;

/** How long a call's key lasts if it is never deleted (the app quit mid-call). */
const KEY_LIFETIME_MS = 60 * 60 * 1000;
const CLIENT = "comma-desktop/1";
const MAX_FILES = 8;
const MAX_FILE_PATH = 4_096;
const MAX_FILE_LABEL = 160;
/** How long Salix keeps a dropped call for its `session.resume`. */
const RESUME_WINDOW_MS = 15_000;
/** The wait before each reopen of a dropped call's socket; the last repeats until the window ends. */
const RESUME_BACKOFF_MS = [500, 1_500, 3_000] as const;
/**
 * Close codes Salix ends a call with: a normal end, a bad frame, the key gone, the call gone, a busy Group, a refusal.
 * Any other close resumes: the connection dropped (1006), or Salix lost the socket (4408 `pong_timeout`, 4410
 * `slow_reader`) and holds the call for its resume.
 */
const FINAL_CLOSE_CODES = new Set([1000, 4400, 4401, 4404, 4409, 4503]);
/** 4408 close reasons that end the call rather than lose its socket: no `session.start`, or no audio for 60 s. */
const FINAL_CLOSE_REASONS = new Set(["idle_timeout", "start_timeout"]);
const END = JSON.stringify({ type: "session.end" });
const METRICS_EVERY_MS = 10_000;
const MAX_TRANSCRIPTS = 40;
const MAX_TRANSCRIPT_CHARS = 2_000;
/** Finished delegations kept, besides every one still running (as Salix's `replay_delegations`). */
const MAX_DELEGATIONS = 8;
const MAX_TEXT = 256;
/** A request's text, in UTF-8 bytes (`call.command`). */
const MAX_COMMAND_BYTES = 4_096;
/** Serialized `call.command` JSON frame limit in UTF-8 bytes (matches Salix's 16 KB frame cap). */
const MAX_COMMAND_FRAME_BYTES = 16_384;
/** A Task id the Router names, in UTF-8 bytes. */
const MAX_TASK_ID_BYTES = 256;
/** Cancelled delegations of the call Salix has not yet said ended, oldest dropped first. */
const MAX_CANCELLED = 32;

/** A delegation or Task id: a non-blank string of at most `MAX_TASK_ID_BYTES` UTF-8 bytes. */
function boundedId(value: unknown): string | null {
  return typeof value === "string" &&
    value.trim() !== "" &&
    new TextEncoder().encode(value).length <= MAX_TASK_ID_BYTES
    ? value
    : null;
}

function cancelledFrame(delegationId: string, taskId: string): string {
  return JSON.stringify({
    type: "call.task_cancelled",
    delegation_id: delegationId,
    task_id: taskId,
  });
}
const MAX_WAITING_COMMANDS = 8;
/** A computer's `device_id`, as Salix accepts it. */
const DEVICE_ID = /^[A-Za-z0-9._:-]{1,128}$/u;
/**
 * A request's own id (`client_request_id`, as Salix accepts it): it can be withdrawn by it while it waits, and Salix
 * names it on every update of the request's delegation.
 */
const COMMAND_ID = /^[A-Za-z0-9._:-]{1,64}$/u;

const idle = (
  available: boolean,
  lastEnd: VoiceCallValue["lastEnd"] = null
): VoiceCallValue => ({
  available,
  phase: "idle",
  generation: null,
  callId: null,
  textOnly: false,
  workspace: null,
  muted: false,
  connectedAt: null,
  agentName: null,
  routerCall: null,
  callState: null,
  callMode: "voice",
  callDeviceId: null,
  transcripts: [],
  delegations: [],
  files: [],
  lastEnd,
});

const unavailable = () =>
  Effect.fail(new CoreError("unavailable", "Voice calls are unavailable here."));

/** The topic with no voice call socket (a host without Main: the web). */
export function registerNoVoiceCall(ctx: Ctx): void {
  ctx.kernel.source("voiceCall", {
    start() {},
    stop() {},
    compute: (): Value => ({ ok: idle(false) }),
  });
  ctx.kernel.calls({
    "voiceCall.start": { run: unavailable },
    "voiceCall.end": { run: () => Effect.succeed(null) },
    "voiceCall.dismissEnd": { run: () => Effect.succeed(null) },
    "voiceCall.setMuted": { run: unavailable },
    "voiceCall.setMode": { run: unavailable },
    "voiceCall.sendCommand": { run: unavailable },
    "voiceCall.withdrawCommand": { run: () => Effect.succeed(false) },
    "voiceCall.taskCancelled": { run: () => Effect.succeed(null) },
    "voiceCall.reportAudio": { run: () => Effect.succeed(null) },
  });
}

type Mode = { mode: VoiceCallMode; deviceId: string | null };

/** `deviceId` as given: absent or null is none; anything else must be a `device_id` Salix accepts. */
function deviceIdOf(p: unknown): string | null | undefined {
  const deviceId = (p as { deviceId?: unknown } | null)?.deviceId;
  if (deviceId === undefined || deviceId === null) return null;
  return typeof deviceId === "string" && DEVICE_ID.test(deviceId)
    ? deviceId
    : undefined;
}

function modeOf(value: unknown): VoiceCallMode | null {
  return value === "voice" || value === "cua" ? value : null;
}

function modeFrame({ mode, deviceId }: Mode): string {
  return JSON.stringify({
    type: "call.mode",
    mode,
    ...(deviceId ? { device_id: deviceId } : {}),
  });
}

const statsSchema = z
  .object({
    underruns: z.number().int().min(0).max(1_000_000),
    bufferMs: z.number().min(0).max(60_000),
    jitterMs: z.number().min(0).max(60_000),
  })
  .strict();

export class VoiceCall {
  readonly #ctx: Ctx;
  readonly #ports: VoiceCallPorts;
  #value: VoiceCallValue = idle(true);
  /** The call's key, once made: deleted when the call ends. */
  #key: { workspace: string; id: string } | null = null;
  /** Where the call's socket opens and with what key: a dropped call reopens it. Never in the topic. */
  #socket: { url: string; key: string } | null = null;
  /** What `session.resume` names the call by, from `session.started`. Never in the topic. */
  #resumeToken: string | null = null;
  /** Each call's number: work of a call that ended does nothing to the next. */
  #generation = 0;
  /** Monotonic counter for pending `#start` admission checks; incremented by newer starts or hang-ups. */
  #startSeq = 0;
  /** The end reason sent on a `session.ended` frame before the socket closes. */
  #lastReason: string | null = null;
  /** The error code/message recorded from an `error` frame before the socket closes. */
  #lastError: string | null = null;
  /** The `local_device_id` already sent on the current socket, to backfill once ready on cold boot. */
  #sentLocalDeviceId: string | null = null;
  /** Monotonic counter for unexpected call endings reported in `lastEnd`. */
  #endSeq = 0;
  /** Since the socket dropped: when the call is given up, and how many reopens were tried. */
  #drop: { deadline: number; attempts: number } | null = null;
  /** The pending reopen of a dropped call, or its 15 s deadline. */
  #resumeTimer: Fiber.Fiber<unknown, unknown> | null = null;
  #metricsTimer: Fiber.Fiber<unknown, unknown> | null = null;
  #rttMs: number | undefined;
  #stats: VoiceCallAudioStats | null = null;
  #transcriptSeq = 0;
  /** The interim (not final) end of the newest caption turn: replaced by the next fragment of that turn. */
  #interim = "";
  /** The mode asked for before the call could hear it: sent once Salix answers. */
  #askedMode: Mode | null = null;
  /** Requests made before Salix said the call speaks as the Router, sent in order once it does. */
  #waiting: {
    id: string | null;
    frame: string;
    sent: Deferred.Deferred<null, CoreError>;
  }[] = [];

  /**
   * This call's delegations whose Task was cancelled here (`voiceCall.taskCancelled`), by delegation id, until Salix
   * says they ended: told again, before any request, when the call resumes.
   */
  #cancelled = new Map<string, string>();

  readonly #workspaces: Workspaces;
  readonly #localDeviceId?: ((workspace: string) => string | undefined) | undefined;

  get callId(): string | null {
    return this.#value.callId;
  }

  constructor(
    ctx: Ctx,
    ports: VoiceCallPorts,
    workspaces: Workspaces,
    localDeviceId?: (workspace: string) => string | undefined
  ) {
    this.#ctx = ctx;
    this.#ports = ports;
    this.#workspaces = workspaces;
    this.#localDeviceId = localDeviceId;
    ctx.kernel.source("voiceCall", {
      start() {},
      stop() {},
      compute: (): Value => ({ ok: this.#value }),
    });
    ctx.kernel.calls({
      "voiceCall.start": {
        doing: true,
        run: (p) => {
          const raw = p as { workspace?: unknown; initialMode?: unknown } | null;
          const workspace = raw?.workspace;
          if (
            typeof workspace !== "string" ||
            workspace === "" ||
            workspace.length > 256
          )
            return Effect.fail(CoreError.invalid("workspace is required"));
          const mode =
            raw?.initialMode === undefined ? "voice" : modeOf(raw.initialMode);
          const deviceId = deviceIdOf(p);
          if (!mode)
            return Effect.fail(CoreError.invalid("initialMode is voice or cua"));
          if (deviceId === undefined)
            return Effect.fail(CoreError.invalid("deviceId is not a device id"));
          return this.#start(workspace, mode === "cua" ? { mode, deviceId } : null);
        },
      },
      "voiceCall.setMode": {
        run: (p) =>
          Effect.suspend(() => {
            const mode = modeOf((p as { mode?: unknown } | null)?.mode);
            const deviceId = deviceIdOf(p);
            if (!mode) return Effect.fail(CoreError.invalid("mode is voice or cua"));
            if (deviceId === undefined)
              return Effect.fail(CoreError.invalid("deviceId is not a device id"));
            if (this.#value.phase === "idle")
              return Effect.fail(new CoreError("unavailable", "There is no call."));
            const asked = { mode, deviceId: mode === "cua" ? deviceId : null };
            if (this.#value.phase === "connected") this.#send(modeFrame(asked));
            else this.#askedMode = asked;
            return Effect.succeed(null);
          }),
      },
      "voiceCall.sendCommand": {
        run: (p) => Effect.suspend(() => this.#command(p)),
      },
      "voiceCall.withdrawCommand": {
        run: (p) =>
          Effect.sync(() => {
            const raw = p as { id?: unknown; generation?: unknown } | null;
            const id = raw?.id;
            // A request of another call is not this call's to give back.
            if (
              raw?.generation !== undefined &&
              raw.generation !== this.#value.generation
            )
              return false;
            const index = this.#waiting.findIndex((w) => w.id === id);
            if (typeof id !== "string" || index < 0) return false;
            const [withdrawn] = this.#waiting.splice(index, 1);
            Effect.runSync(
              Deferred.fail(withdrawn!.sent, new CoreError("cancelled", "Withdrawn."))
            );
            return true;
          }),
      },
      "voiceCall.taskCancelled": {
        run: (p) =>
          Effect.suspend(() => {
            const raw = p as {
              delegationId?: unknown;
              taskId?: unknown;
              generation?: unknown;
            } | null;
            const delegationId = boundedId(raw?.delegationId);
            const taskId = boundedId(raw?.taskId);
            if (!delegationId || !taskId)
              return Effect.fail(
                CoreError.invalid(
                  "delegationId and taskId name a delegation and its Task"
                )
              );
            // A Task of another call, or no call: nothing to tell.
            if (
              (raw?.generation !== undefined &&
                raw.generation !== this.#value.generation) ||
              this.#value.phase === "idle"
            )
              return Effect.succeed(null);
            // Kept until Salix says the delegation ended, so a resumed socket tells it again.
            this.#cancelled.delete(delegationId);
            this.#cancelled.set(delegationId, taskId);
            if (this.#cancelled.size > MAX_CANCELLED) {
              const [oldest] = this.#cancelled.keys();
              this.#cancelled.delete(oldest!);
            }
            if (this.#value.phase === "connected")
              this.#send(cancelledFrame(delegationId, taskId));
            return Effect.succeed(null);
          }),
      },
      "voiceCall.end": {
        run: (p) =>
          Effect.sync(() => {
            // A hang-up for another call (its number, mode or Workspace) does nothing to this one.
            const params = p as Record<string, unknown> | null;
            const keys = ["generation", "textOnly", "workspace"] as const;
            const other = keys.some(
              (k) => (params?.[k] ?? this.#value[k]) !== this.#value[k]
            );
            if (!other) this.#hangUp();
          }).pipe(Effect.as(null)),
      },
      "voiceCall.dismissEnd": {
        run: (p) =>
          Effect.sync(() => {
            const id = (p as { id?: unknown } | null)?.id;
            if (typeof id === "number" && this.#value.lastEnd?.id === id)
              this.#set({ ...this.#value, lastEnd: null });
          }).pipe(Effect.as(null)),
      },
      "voiceCall.setMuted": {
        run: (p) =>
          Effect.suspend(() => {
            const muted = (p as { muted?: unknown } | null)?.muted;
            if (typeof muted !== "boolean")
              return Effect.fail(CoreError.invalid("muted is a boolean"));
            if (this.#value.phase !== "idle" && this.#value.muted !== muted)
              this.#set({ ...this.#value, muted });
            return Effect.succeed(null);
          }),
      },
      "voiceCall.reportAudio": {
        run: (p) =>
          Effect.suspend(() => {
            const parsed = statsSchema.safeParse(p);
            if (!parsed.success)
              return Effect.fail(CoreError.invalid("audio stats are invalid"));
            // Kept for the next metrics frame only: nothing the topic shows changes.
            if (this.#value.phase !== "idle") this.#stats = parsed.data;
            return Effect.succeed(null);
          }),
      },
    });
    ports.listen((event) => this.#on(event));
    // Another account's call is not this one's.
    let account = ctx.session.accountKey();
    ctx.session.onChange(() => {
      const next = ctx.session.accountKey();
      if (next === account) return;
      account = next;
      this.#hangUp();
    });
  }

  close(): void {
    this.#hangUp();
  }

  /** Reports `local_device_id` if the call is already connected and the local connector just became ready. */
  localDeviceChanged(): void {
    this.#syncLocalDeviceId();
  }

  #start(
    workspace: string,
    mode: Mode | null
  ): Effect.Effect<{ generation: number }, CoreError> {
    const textOnly = mode !== null;
    if (this.#value.phase !== "idle" && this.#value.textOnly === textOnly)
      return Effect.fail(new CoreError("busy", "A call is already in progress."));
    const startSeq = ++this.#startSeq;
    const startAccount = this.#ctx.session.accountKey();
    const ctx = this.#ctx;
    const expiresAt = DateTime.formatIso(
      DateTime.makeUnsafe(ctx.now() + KEY_LIFETIME_MS)
    );
    let generation: number | null = null;
    return ctx.session.account().pipe(
      Effect.tap((account) => this.#callable(account, workspace)),
      Effect.flatMap((account) =>
        Effect.suspend(() => {
          if (
            startSeq !== this.#startSeq ||
            this.#ctx.session.accountKey() !== startAccount
          )
            return Effect.fail(
              new CoreError("cancelled", "Call start was superseded.")
            );
          if (this.#value.phase !== "idle") {
            if (this.#value.textOnly === textOnly)
              return Effect.fail(
                new CoreError("busy", "A call is already in progress.")
              );
            // Opposite-kind call (voice <-> text-only Quick CUA): hang up atomically after admission passes.
            this.#hangUp(false);
          }
          generation = ++this.#generation;
          this.#lastReason = null;
          this.#lastError = null;
          this.#sentLocalDeviceId = null;
          this.#transcriptSeq = 0;
          this.#interim = "";
          this.#askedMode = mode;
          this.#set({
            ...idle(true),
            phase: "calling",
            generation,
            workspace,
            textOnly,
            muted: textOnly,
          });
          return ctx.api.request(
            account,
            "POST",
            keysPath(workspace),
            voiceKeyCreatedSchema,
            {
              name: "Desktop call",
              expires_at: expiresAt,
            }
          );
        })
      ),
      Effect.flatMap((created) =>
        Effect.sync(() => {
          if (generation !== this.#generation) {
            // Hung up while the key was made.
            this.#deleteKey({ workspace, id: created.key_id });
            return;
          }
          this.#key = { workspace, id: created.key_id };
          this.#socket = { url: created.sessions_url, key: created.key };
          this.#open();
        })
      ),
      Effect.tapError(() =>
        Effect.sync(() => {
          if (generation !== null && generation === this.#generation) this.#reset(null);
        })
      ),
      Effect.map(() => ({ generation: generation! }))
    );
  }

  #open(): void {
    const socket = this.#socket;
    if (!socket) return;
    this.#ports.command({
      op: "open",
      url: socket.url,
      key: socket.key,
      ...(this.#value.textOnly ? { textOnly: true } : {}),
    });
  }

  /**
   * `voiceCall.sendCommand`: sent now on a connected call that speaks as the Router, else once Salix says it does. One
   * that names a call (`generation`) goes only on that call.
   */
  #command(p: unknown): Effect.Effect<null, CoreError> {
    const raw = p as {
      text?: unknown;
      id?: unknown;
      generation?: unknown;
      activeApp?: unknown;
    } | null;
    const text = raw?.text;
    const deviceId = deviceIdOf(p);
    if (typeof text !== "string" || text.trim() === "")
      return Effect.fail(CoreError.invalid("text is required"));
    if (new TextEncoder().encode(text).length > MAX_COMMAND_BYTES)
      return Effect.fail(CoreError.invalid("text is at most 4,096 bytes"));
    if (deviceId === undefined)
      return Effect.fail(CoreError.invalid("deviceId is not a device id"));
    const id = raw?.id ?? null;
    if (id !== null && (typeof id !== "string" || !COMMAND_ID.test(id)))
      return Effect.fail(CoreError.invalid("id is not a request id"));
    const rawApp = typeof raw?.activeApp === "string" ? raw.activeApp.trim() : "";
    const activeApp =
      rawApp && new TextEncoder().encode(rawApp).length <= 128 ? rawApp : null;
    const { phase, routerCall, generation } = this.#value;
    if (phase === "idle")
      return Effect.fail(new CoreError("unavailable", "There is no call."));
    if (raw?.generation !== undefined && raw.generation !== generation)
      return Effect.fail(new CoreError("gone", "That call ended."));
    if (routerCall === false) return Effect.fail(notRouter());
    const frame = JSON.stringify({
      type: "call.command",
      text,
      ...(deviceId ? { device_id: deviceId } : {}),
      ...(id ? { client_request_id: id } : {}),
      ...(activeApp ? { active_app: activeApp } : {}),
    });
    if (new TextEncoder().encode(frame).length > MAX_COMMAND_FRAME_BYTES)
      return Effect.fail(CoreError.invalid("command frame is at most 16,384 bytes"));
    if (phase === "connected" && routerCall === true) {
      this.#send(frame);
      return Effect.succeed(null);
    }
    if (this.#waiting.length >= MAX_WAITING_COMMANDS)
      return Effect.fail(
        new CoreError("busy", "Too many requests are waiting for the call.")
      );
    return Effect.gen({ self: this }, function* () {
      const sent = yield* Deferred.make<null, CoreError>();
      this.#waiting.push({ id, frame, sent });
      return yield* Deferred.await(sent);
    });
  }

  /** Salix answered: the mode asked for goes. */
  #sendAskedMode(): void {
    const asked = this.#askedMode;
    this.#askedMode = null;
    if (asked) this.#send(modeFrame(asked));
  }

  /** The requests that waited go once the call speaks as the Router, and fail once Salix says it does not. */
  #sendCancelled(): void {
    for (const [delegationId, taskId] of this.#cancelled)
      this.#send(cancelledFrame(delegationId, taskId));
  }

  #flush(): void {
    const { phase, routerCall } = this.#value;
    if (phase !== "connected" || routerCall === null || this.#waiting.length === 0)
      return;
    const waiting = this.#waiting;
    this.#waiting = [];
    for (const { frame, sent } of waiting) {
      if (routerCall) this.#send(frame);
      Effect.runSync(
        routerCall ? Deferred.succeed(sent, null) : Deferred.fail(sent, notRouter())
      );
    }
  }

  #send(text: string): void {
    this.#ports.command({ op: "send", text });
  }

  /** Whether `workspace` takes calls: the account has it, and it is not a team workspace. */
  #callable(account: Account, workspace: string): Effect.Effect<void, CoreError> {
    return Effect.gen({ self: this }, function* () {
      if (!this.#workspaces.list(account))
        yield* this.#workspaces.refresh(Priority.asked).pipe(Effect.ignore);
      const found = this.#workspaces.list(account)?.find((w) => w.id === workspace);
      if (!found)
        return yield* Effect.fail(new CoreError("not_found", "No such workspace."));
      if (!getWorkspaceCapabilities(found).has("voice"))
        return yield* Effect.fail(
          new CoreError("forbidden", "Team workspaces have no calls.")
        );
    });
  }

  #localDeviceIdAttr(): { local_device_id?: string } {
    const ws = this.#value.workspace;
    const id = ws ? this.#localDeviceId?.(ws) : undefined;
    return typeof id === "string" && DEVICE_ID.test(id) ? { local_device_id: id } : {};
  }

  #syncLocalDeviceId(): void {
    if (this.#value.phase !== "connected") return;
    const id = this.#localDeviceIdAttr().local_device_id ?? null;
    if (!id || id === this.#sentLocalDeviceId) return;
    this.#sentLocalDeviceId = id;
    this.#send(JSON.stringify({ type: "call.local_device", local_device_id: id }));
  }

  #on(event: VoiceCallSocketEvent): void {
    if (this.#value.phase === "idle") return;
    switch (event.kind) {
      case "rtt":
        this.#rttMs = event.ms;
        return;
      case "open": {
        this.#rttMs = undefined;
        const dev = this.#localDeviceIdAttr();
        this.#sentLocalDeviceId = dev.local_device_id ?? null;
        this.#ports.command({
          op: "send",
          text:
            this.#value.phase === "reconnecting" && this.#resumeToken
              ? JSON.stringify({
                  type: "session.resume",
                  resume_token: this.#resumeToken,
                  audio_format: "pcm16_24k",
                  client: CLIENT,
                  ...dev,
                })
              : JSON.stringify({
                  type: "session.start",
                  audio_format: "pcm16_24k",
                  client: CLIENT,
                  ...dev,
                  // Quick Control Computer's text-only channel: no voice model, no speech, no call ending in Home.
                  ...(this.#value.textOnly ? { text_only: true } : {}),
                }),
        });
        return;
      }
      case "message":
        this.#message(event.text);
        return;
      case "closed":
        this.#closed(event.code, event.reason);
        return;
    }
  }

  #message(text: string): void {
    const message = parseMessage(text);
    if (!message) return;
    const value = this.#value;
    switch (message.type) {
      case "session.started": {
        const token = str(message.resume_token, 4_096);
        const callId = str(message.call_id);
        const identity = identityOf(message);
        if (value.phase === "calling") {
          if (token) this.#resumeToken = token;
          this.#lastError = null;
          this.#set({
            ...value,
            ...identity,
            callId: callId ?? value.callId,
            phase: "connected",
            connectedAt: this.#ctx.now(),
          });
          this.#startMetrics();
          this.#syncLocalDeviceId();
          this.#sendAskedMode();
          this.#sendCancelled();
          this.#flush();
        } else if (value.phase === "reconnecting") {
          if (
            message.resumed !== true ||
            value.callId === null ||
            callId !== value.callId ||
            message.audio_format !== "pcm16_24k"
          ) {
            this.#giveUp();
            return;
          }
          if (token) this.#resumeToken = token;
          this.#lastError = null;
          this.#stopResume();
          this.#set({ ...value, ...identity, callId, phase: "connected" });
          this.#startMetrics();
          this.#syncLocalDeviceId();
          this.#sendAskedMode();
          // Places freed while the socket was down are freed before a waiting request takes one.
          this.#sendCancelled();
          this.#flush();
        }
        return;
      }
      case "error": {
        const code =
          str(message.code) ??
          (typeof message.code === "number" && Number.isFinite(message.code)
            ? String(message.code)
            : null);
        const errMsg = str(message.message);
        this.#lastError = code ?? errMsg ?? "error";
        return;
      }
      case "call.mode": {
        const mode = modeOf(message.mode);
        if (!mode) return;
        const deviceId = mode === "cua" ? str(message.device_id) : null;
        if (mode !== value.callMode || deviceId !== value.callDeviceId)
          this.#set({ ...value, callMode: mode, callDeviceId: deviceId });
        return;
      }
      case "session.ended":
        if (typeof message.reason === "string") this.#lastReason = message.reason;
        if (value.files?.length) this.#set({ ...value, files: [] });
        return;
      case "call.file": {
        const file = callFileOf(message);
        if (file) this.#file(file);
        return;
      }
      case "call.identity": {
        const identity = identityOf(message);
        if (
          (identity.agentName ?? value.agentName) !== value.agentName ||
          (identity.routerCall ?? value.routerCall) !== value.routerCall
        )
          this.#set({ ...value, ...identity });
        // Salix may say whose call it is after it answered.
        this.#flush();
        return;
      }
      case "call.state": {
        const state = message.state;
        if (isCallState(state) && state !== value.callState)
          this.#set({ ...value, callState: state });
        return;
      }
      case "delegation.updated": {
        const delegation = delegationOf(message);
        if (delegation) this.#delegation(delegation);
        return;
      }
      case "transcript": {
        const role =
          message.role === "caller" || message.role === "agent" ? message.role : null;
        if (role && typeof message.text === "string" && message.text !== "")
          this.#transcript(role, message.text, message.final !== false);
        return;
      }
    }
  }

  #closed(code: number, closeReason: string): void {
    const phase = this.#value.phase;
    if (phase === "idle") return;
    const reason = this.#lastReason ?? (closeReason || null) ?? this.#lastError;
    if (
      (phase === "connected" || phase === "reconnecting") &&
      this.#lastReason === null &&
      this.#resumeToken !== null &&
      this.#socket !== null &&
      !FINAL_CLOSE_CODES.has(code) &&
      !FINAL_CLOSE_REASONS.has(closeReason)
    ) {
      this.#reconnect();
      return;
    }
    if (phase === "reconnecting") {
      // The call could not be resumed: Salix no longer has it, or refused this socket.
      this.#finish({
        id: ++this.#endSeq,
        phase: "connected",
        reason: "connection_lost",
      });
      return;
    }
    const lastEnd =
      reason && shouldReportEnd(phase, reason)
        ? { id: ++this.#endSeq, phase, reason }
        : null;
    this.#finish(lastEnd);
  }

  /** The socket dropped mid-call: reopen it after the next wait, unless the 15 s since the drop are up. */
  #reconnect(): void {
    const now = this.#ctx.now();
    if (!this.#drop) {
      this.#drop = { deadline: now + RESUME_WINDOW_MS, attempts: 0 };
      this.#stopMetrics();
      this.#set({ ...this.#value, phase: "reconnecting", callState: null });
    }
    const drop = this.#drop;
    const wait =
      RESUME_BACKOFF_MS[Math.min(drop.attempts, RESUME_BACKOFF_MS.length - 1)]!;
    const generation = this.#generation;
    this.#stopResume(false);
    if (now + wait >= drop.deadline) {
      this.#resumeTimer = this.#after(drop.deadline - now, () => {
        if (generation === this.#generation) this.#giveUp();
      });
      return;
    }
    drop.attempts += 1;
    this.#resumeTimer = this.#after(wait, () => {
      if (generation !== this.#generation || !this.#socket) return;
      // The reopen's own failure comes back as another close: the next wait, or the end.
      this.#open();
      this.#resumeTimer = this.#after(
        Math.max(0, drop.deadline - this.#ctx.now()),
        () => {
          if (generation === this.#generation && this.#value.phase === "reconnecting")
            this.#giveUp();
        }
      );
    });
  }

  #giveUp(): void {
    this.#finish({ id: ++this.#endSeq, phase: "connected", reason: "connection_lost" });
  }

  /** The person hung up: the socket closes (Salix ends the call), or the key being made is given up. */
  #hangUp(invalidateStart = true): void {
    if (invalidateStart) this.#startSeq++;
    if (this.#value.phase === "idle") {
      if (this.#value.lastEnd !== null && this.#value.lastEnd !== undefined)
        this.#set(idle(true, null));
      return;
    }
    if (this.#value.phase === "connected") {
      // Salix ends the call at once, rather than holding it for a resume.
      this.#sendMetrics();
      this.#ports.command({ op: "send", text: END });
    }
    this.#finish(null);
  }

  #finish(lastEnd: VoiceCallValue["lastEnd"]): void {
    this.#lastReason = null;
    this.#lastError = null;
    this.#sentLocalDeviceId = null;
    this.#stopResume();
    this.#stopMetrics();
    this.#stats = null;
    this.#resumeToken = null;
    this.#socket = null;
    this.#interim = "";
    const key = this.#key;
    this.#key = null;
    if (key) this.#deleteKey(key);
    // Closes the socket if it is still open (Salix hears the caller leave), and ends the window's audio, which runs
    // from the call's first open to its end, across reopens.
    this.#ports.command({ op: "close" });
    // A text-only call is no phone call: its end is never reported as one.
    this.#reset(this.#value.textOnly ? null : lastEnd);
  }

  /**
   * Every way a call ends, from a refused dial to a hang-up: the next call has a new number, and nothing asked of this
   * one (its mode, its waiting requests, which fail) reaches it.
   */
  #reset(lastEnd: VoiceCallValue["lastEnd"]): void {
    this.#generation++;
    this.#askedMode = null;
    this.#cancelled.clear();
    const waiting = this.#waiting;
    this.#waiting = [];
    for (const { sent } of waiting)
      Effect.runSync(
        Deferred.fail(
          sent,
          new CoreError("unavailable", "The call ended before the request was sent.")
        )
      );
    this.#set(idle(true, lastEnd));
  }

  #stopResume(clearDrop = true): void {
    if (this.#resumeTimer) this.#ctx.runner.interrupt(this.#resumeTimer);
    this.#resumeTimer = null;
    if (clearDrop) this.#drop = null;
  }

  #startMetrics(): void {
    this.#stopMetrics();
    const generation = this.#generation;
    this.#metricsTimer = this.#ctx.runner.fork(
      Effect.forever(
        Effect.sleep(Duration.millis(METRICS_EVERY_MS)).pipe(
          Effect.andThen(
            Effect.sync(() => {
              if (generation === this.#generation && this.#value.phase === "connected")
                this.#sendMetrics();
            })
          )
        )
      )
    );
  }

  #stopMetrics(): void {
    if (this.#metricsTimer) this.#ctx.runner.interrupt(this.#metricsTimer);
    this.#metricsTimer = null;
  }

  #sendMetrics(): void {
    const stats = this.#stats;
    if (!stats) return;
    this.#ports.command({
      op: "send",
      text: JSON.stringify({
        type: "client.metrics",
        underruns: stats.underruns,
        jitter_ms: Math.round(stats.jitterMs),
        buffer_ms: Math.round(stats.bufferMs),
        rtt_ms: this.#rttMs,
      }),
    });
  }

  #after(ms: number, run: () => void): Fiber.Fiber<unknown, unknown> {
    return this.#ctx.runner.fork(
      Effect.sleep(Duration.millis(ms)).pipe(Effect.andThen(Effect.sync(run)))
    );
  }

  #file(next: VoiceCallFile): void {
    const list = this.#value.files ?? [];
    if (list.some((f) => f.id === next.id)) return;
    this.#set({ ...this.#value, files: [...list, next].slice(-MAX_FILES) });
  }

  #delegation(next: VoiceCallDelegation): void {
    if (next.status === "done" || next.status === "failed")
      this.#cancelled.delete(next.id);
    const list = this.#value.delegations;
    const index = list.findIndex((d) => d.id === next.id);
    if (index >= 0) {
      const current = list[index]!;
      // A later update keeps what an earlier one said and this one leaves out.
      const merged: VoiceCallDelegation = {
        id: next.id,
        status: next.status,
        summary: next.summary ?? current.summary,
        taskId: next.taskId ?? current.taskId,
        taskTitle: next.taskTitle ?? current.taskTitle,
        clientRequestId: next.clientRequestId ?? current.clientRequestId,
      };
      if (
        merged.status === current.status &&
        merged.summary === current.summary &&
        merged.taskId === current.taskId &&
        merged.taskTitle === current.taskTitle &&
        merged.clientRequestId === current.clientRequestId
      )
        return;
      const delegations = list.slice();
      if (
        current.status !== "done" &&
        current.status !== "failed" &&
        (merged.status === "done" || merged.status === "failed")
      ) {
        delegations.splice(index, 1);
        delegations.push(merged);
      } else {
        delegations[index] = merged;
      }
      this.#set({ ...this.#value, delegations: boundDelegations(delegations) });
      return;
    }
    this.#set({
      ...this.#value,
      delegations: boundDelegations([...list, next]),
    });
  }

  /**
   * A caption fragment: Salix sends each speaker's words as they are committed, so a fragment of the newest turn's
   * speaker continues it and another speaker's starts a new turn. A fragment that is not final is replaced by the next.
   */
  #transcript(role: "caller" | "agent", text: string, final: boolean): void {
    const list = this.#value.transcripts;
    const last = list.at(-1);
    let transcripts: VoiceCallTranscript[];
    if (last && last.role === role) {
      const committed = last.text.slice(0, last.text.length - this.#interim.length);
      this.#interim = final ? "" : text;
      transcripts = list.slice(0, -1);
      transcripts.push({
        id: last.id,
        role,
        text: (committed + text).slice(-MAX_TRANSCRIPT_CHARS),
        final,
      });
    } else {
      this.#interim = final ? "" : text;
      transcripts = [
        ...list,
        {
          id: ++this.#transcriptSeq,
          role,
          text: text.slice(-MAX_TRANSCRIPT_CHARS),
          final,
        },
      ].slice(-MAX_TRANSCRIPTS);
    }
    this.#set({ ...this.#value, transcripts });
  }

  #deleteKey(key: { workspace: string; id: string }): void {
    const ctx = this.#ctx;
    ctx.runner.fork(
      ctx.session.account().pipe(
        Effect.flatMap((account) =>
          ctx.api.request(
            account,
            "DELETE",
            `${keysPath(key.workspace)}/${encodeURIComponent(key.id)}`,
            z.object({ deleted: z.boolean() })
          )
        ),
        // It expires on its own within the hour.
        Effect.ignore
      )
    );
  }

  #set(next: VoiceCallValue): void {
    this.#value = next;
    this.#ctx.kernel.store.invalidate({ topic: "voiceCall" });
  }
}

function notRouter(): CoreError {
  return new CoreError("forbidden", "The call does not speak as the Router.");
}

const NORMAL_END_REASONS = new Set([
  "completed",
  "caller_hangup",
  "agent_hangup",
  "max_duration",
]);

/** Every delegation still running and the newest finished ones, in the order they came. */
function boundDelegations(list: VoiceCallDelegation[]): VoiceCallDelegation[] {
  let finished = list.filter(
    (d) => d.status === "done" || d.status === "failed"
  ).length;
  if (finished <= MAX_DELEGATIONS) return list;
  return list.filter(
    (d) =>
      (d.status !== "done" && d.status !== "failed") || finished-- <= MAX_DELEGATIONS
  );
}

function shouldReportEnd(phase: "calling" | "connected", reason: string): boolean {
  if (reason === "billing_unavailable") return true;
  return phase === "calling" && !NORMAL_END_REASONS.has(reason);
}

const CALL_STATES = new Set<string>(["listening", "speaking", "thinking", "working"]);

function isCallState(value: unknown): value is VoiceCallState {
  return typeof value === "string" && CALL_STATES.has(value);
}

const DELEGATION_STATUSES = new Set<string>(["started", "progress", "done", "failed"]);

type Message = Record<string, unknown> & { type: string };

function str(value: unknown, max = MAX_TEXT): string | null {
  return typeof value === "string" && value !== "" ? value.slice(0, max) : null;
}

/** Who a `session.started` or `call.identity` says the call speaks as: only what it says. */
function identityOf(
  message: Message
): Partial<Pick<VoiceCallValue, "agentName" | "routerCall">> {
  const agentName = str(message.agent_name);
  return {
    ...(agentName ? { agentName } : {}),
    ...(typeof message.router_call === "boolean"
      ? { routerCall: message.router_call }
      : {}),
  };
}

function delegationOf(message: Message): VoiceCallDelegation | null {
  const id = str(message.delegation_id);
  const status = message.status;
  if (!id || typeof status !== "string" || !DELEGATION_STATUSES.has(status))
    return null;
  return {
    id,
    status: status as VoiceCallDelegation["status"],
    summary: str(message.summary, 1_000),
    taskId: str(message.task_id),
    taskTitle: str(message.task_title),
    clientRequestId:
      typeof message.client_request_id === "string" &&
      COMMAND_ID.test(message.client_request_id)
        ? message.client_request_id
        : null,
  };
}

function callFileOf(message: Message): VoiceCallFile | null {
  const { id, device_id: deviceId, path } = message;
  if (
    typeof id !== "string" ||
    id.length === 0 ||
    id.length > 64 ||
    typeof deviceId !== "string" ||
    !DEVICE_ID.test(deviceId) ||
    typeof path !== "string" ||
    path.length === 0 ||
    path.length > MAX_FILE_PATH ||
    path.includes("\0") ||
    path.includes("\r") ||
    path.includes("\n") ||
    (!path.startsWith("/") && !path.startsWith("~/"))
  )
    return null;
  const label = str(message.label, MAX_FILE_LABEL);
  return { id, deviceId, path, ...(label ? { label } : {}) };
}

function parseMessage(text: string): Message | null {
  try {
    const message = JSON.parse(text) as Record<string, unknown> | null;
    if (!message || typeof message !== "object" || typeof message.type !== "string")
      return null;
    return message as Message;
  } catch {
    return null;
  }
}
