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
// The window reports what its audio measured (`voiceCall.reportAudio`); Salix hears the latest as `client.metrics`
// every 10 s while connected and once before a hang-up. No audio or text goes in it.
//
// Bounds: one call at a time; one key request and one delete per call; at most one workspace list read per call; at
// most 9 socket opens per drop; one metrics frame per 10 s; 40 caption turns of at most 2,000 characters, every running
// delegation and the 8 newest finished.
import { CoreError, Priority, type Value } from "@comma/core-kernel";
import { DateTime, Duration, Effect, type Fiber } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import { voiceKeyCreatedSchema } from "./comma/schemas.ts";
import type {
  VoiceCallAudioStats,
  VoiceCallDelegation,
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
const START = JSON.stringify({
  type: "session.start",
  audio_format: "pcm16_24k",
  client: CLIENT,
});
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

const idle = (
  available: boolean,
  lastEnd: VoiceCallValue["lastEnd"] = null
): VoiceCallValue => ({
  available,
  phase: "idle",
  workspace: null,
  muted: false,
  connectedAt: null,
  agentName: null,
  routerCall: null,
  callState: null,
  transcripts: [],
  delegations: [],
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
    "voiceCall.reportAudio": { run: () => Effect.succeed(null) },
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
  /** The end reason sent on a `session.ended` frame before the socket closes. */
  #lastReason: string | null = null;
  /** Monotonic counter for unexpected call endings reported in `lastEnd`. */
  #endSeq = 0;
  /** Since the socket dropped: when the call is given up, and how many reopens were tried. */
  #drop: { deadline: number; attempts: number } | null = null;
  /** The pending reopen of a dropped call, or its 15 s deadline. */
  #resumeTimer: Fiber.Fiber<unknown, unknown> | null = null;
  #metricsTimer: Fiber.Fiber<unknown, unknown> | null = null;
  #stats: VoiceCallAudioStats | null = null;
  #transcriptSeq = 0;
  /** The interim (not final) end of the newest caption turn: replaced by the next fragment of that turn. */
  #interim = "";

  readonly #workspaces: Workspaces;

  constructor(ctx: Ctx, ports: VoiceCallPorts, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#ports = ports;
    this.#workspaces = workspaces;
    ctx.kernel.source("voiceCall", {
      start() {},
      stop() {},
      compute: (): Value => ({ ok: this.#value }),
    });
    ctx.kernel.calls({
      "voiceCall.start": {
        doing: true,
        run: (p) => {
          const workspace = (p as { workspace?: unknown } | null)?.workspace;
          if (
            typeof workspace !== "string" ||
            workspace === "" ||
            workspace.length > 256
          )
            return Effect.fail(CoreError.invalid("workspace is required"));
          return this.#start(workspace);
        },
      },
      "voiceCall.end": {
        run: () => Effect.sync(() => this.#hangUp()).pipe(Effect.as(null)),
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

  #start(workspace: string): Effect.Effect<null, CoreError> {
    if (this.#value.phase !== "idle")
      return Effect.fail(new CoreError("busy", "A call is already in progress."));
    const generation = ++this.#generation;
    this.#lastReason = null;
    this.#transcriptSeq = 0;
    this.#interim = "";
    this.#set({ ...idle(true), phase: "calling", workspace });
    const ctx = this.#ctx;
    const expiresAt = DateTime.formatIso(
      DateTime.makeUnsafe(ctx.now() + KEY_LIFETIME_MS)
    );
    return ctx.session.account().pipe(
      Effect.tap((account) => this.#callable(account, workspace)),
      Effect.flatMap((account) =>
        ctx.api.request(account, "POST", keysPath(workspace), voiceKeyCreatedSchema, {
          name: "Desktop call",
          expires_at: expiresAt,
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
          this.#ports.command({
            op: "open",
            url: created.sessions_url,
            key: created.key,
          });
        })
      ),
      Effect.tapError(() =>
        Effect.sync(() => {
          if (generation === this.#generation) this.#set(idle(true));
        })
      ),
      Effect.as(null)
    );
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

  #on(event: VoiceCallSocketEvent): void {
    if (this.#value.phase === "idle") return;
    switch (event.kind) {
      case "open":
        this.#ports.command({
          op: "send",
          text:
            this.#value.phase === "reconnecting" && this.#resumeToken
              ? JSON.stringify({
                  type: "session.resume",
                  resume_token: this.#resumeToken,
                  audio_format: "pcm16_24k",
                  client: CLIENT,
                })
              : START,
        });
        return;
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
        if (token) this.#resumeToken = token;
        const identity = identityOf(message);
        if (value.phase === "calling") {
          this.#set({
            ...value,
            ...identity,
            phase: "connected",
            connectedAt: this.#ctx.now(),
          });
          this.#startMetrics();
        } else if (value.phase === "reconnecting") {
          this.#stopResume();
          this.#set({ ...value, ...identity, phase: "connected" });
          this.#startMetrics();
        }
        return;
      }
      case "session.ended":
        if (typeof message.reason === "string") this.#lastReason = message.reason;
        return;
      case "call.identity": {
        const identity = identityOf(message);
        if (
          (identity.agentName ?? value.agentName) !== value.agentName ||
          (identity.routerCall ?? value.routerCall) !== value.routerCall
        )
          this.#set({ ...value, ...identity });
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
    const reason = this.#lastReason ?? (closeReason || null);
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
      this.#ports.command({ op: "open", url: this.#socket.url, key: this.#socket.key });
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
  #hangUp(): void {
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
    this.#generation++;
    this.#lastReason = null;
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
      }),
    });
  }

  #after(ms: number, run: () => void): Fiber.Fiber<unknown, unknown> {
    return this.#ctx.runner.fork(
      Effect.sleep(Duration.millis(ms)).pipe(Effect.andThen(Effect.sync(run)))
    );
  }

  #delegation(next: VoiceCallDelegation): void {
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
      };
      if (
        merged.status === current.status &&
        merged.summary === current.summary &&
        merged.taskId === current.taskId &&
        merged.taskTitle === current.taskTitle
      )
        return;
      const delegations = list.slice();
      delegations[index] = merged;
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
  };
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
