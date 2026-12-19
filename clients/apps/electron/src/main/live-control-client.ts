import type { VoiceKeyCreated } from "@comma/core/contract";
import { baseLocale, messages } from "@comma/i18n";
import type { CommaBuildFlavor } from "../release-config";
import log from "electron-log/main";
import { WebSocket } from "ws";
import type { QuickCuaStep } from "../quick-chat-host/messages";
import { clockInterval } from "./clock";
import type { QuickChatCua } from "./quick-chat";
import { readMainLocale } from "./main-locale";
import { localDoneText, localWorkingText, type QuickCuaOptions } from "./quick-cua";
import { CONNECTOR, type LocalApp } from "./quick-cua-local";

type Field = "type" | "state" | "code" | "command_id" | "say" | "text" | "summary";
const times = [
  "queue_ms",
  "observe_ms",
  "ttft_ms",
  "model_ms",
  "act_ms",
  "elapsed_ms",
] as const;
const counts = ["step", "steps", ...times] as const;
const validCount = (n: unknown) =>
  typeof n === "number" && Number.isInteger(n) && n >= 0 && n <= 2_147_483_647;
type ServerFrame = Partial<Record<Field, string>> &
  Partial<Record<(typeof counts)[number], number | null>> & {
    session_id?: string;
    model?: string;
    coord_space?: string;
    frame_source?: string;
    fallback?: boolean;
    speculated?: boolean;
    action?: { type: string; name?: string; text?: string };
    receipt?: { outcome: string; elapsed_ms?: number; reason?: string | null } | null;
  };
type CachedKey = { ws: string; key: string; url: URL; exp: number; revoke: () => void };
type Socket = Pick<WebSocket, "on" | "send" | "close" | "readyState">;
type Options = Pick<
  QuickCuaOptions,
  "clock" | "call" | "tell" | "workspace" | "canVoice" | "deviceId" | "local"
> & {
  locale?: QuickCuaOptions["locale"];
  fallback?: QuickChatCua;
  /** Unless false, Quick CUA's microphone goes over this socket until the server has no audio for it. */
  audio?: boolean;
  connect?(url: URL, key: string): Socket;
};
/** Audio waiting for `session.started`: about 8 s. */
const AUDIO_BACKLOG = 256 * 1024;

export function isLiveControlEnabled(
  flavor: CommaBuildFlavor,
  envVal = process.env.COMMA_LIVE_CONTROL
): boolean {
  return envVal === "1" || (envVal !== "0" && flavor === "staging");
}

export function liveControlUrl(sessionsUrl: string): URL | null {
  const url = URL.parse(sessionsUrl);
  if (!url || url.hash || url.search || url.username || url.password) return null;
  const local = ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
  if (url.protocol !== "wss:" && !(local && url.protocol === "ws:")) return null;
  if (!/^\/v1\/agent-groups\/[^/]+\/voice\/sessions$/.test(url.pathname)) return null;
  url.pathname = url.pathname.replace(/\/voice\/sessions$/, "/live-control/sessions");
  return url;
}

const connect = (url: URL, key: string) =>
  new WebSocket(url, "comma.cua.v1", {
    headers: { Authorization: `Bearer ${key}` },
    maxPayload: 64 * 1024,
  });

const actions = new Map([
  ["double_click", "Double-click"],
  ["right_click", "Right-click"],
  ["open_url", "Open URL"],
  ["system", "System"],
]);
for (const label of ["Click", "Drag", "Scroll", "Type", "Key", "Zoom", "Wait"])
  actions.set(label.toLowerCase(), label);
const uncertain = "Result unknown. Check the screen before trying again.";
const unavailable = "Live Control is unavailable on this device.";
const errors = new Map([
  ["secure_input", "Paused for secure input."],
  ["user_takeover", "You took control."],
  ["lease_lost", "Screen control was lost."],
  ["screen_locked", "The screen is locked."],
  ["permission_denied", "Check screen recording and accessibility permissions."],
  ["capture_failed", "Could not capture the screen."],
  ["unsupported_action", "Unsupported action."],
  ["stale_target", "The target window changed."],
  ["geom_changed", "The screen layout changed."],
  ["duplicate_action_id", "Duplicate action blocked."],
  ["invalid_frame", "Invalid Live Control message."],
  ["bounds", "The target is outside the screen."],
  ["command_failed", "The command failed."],
  ["step_failed", "The step failed."],
  ["model_unavailable", "Live Control model is unavailable."],
  ["max_steps", "Step limit reached."],
  ["too_many_rejections", "Repeated actions were rejected."],
  ["audio_unavailable", "Voice is unavailable."],
  ["audio_limit", "Voice limit reached."],
]);

const unknownResult = new Set([
  "outcome_unknown",
  "transport_error",
  "command_timeout",
]);
const knownCode = (code = "") =>
  errors.has(code) || unknownResult.has(code) ? code : "other";
const singleLine = (value: string) => value.trim().replace(/\s+/gu, " ");
const folded = (value: string) => singleLine(value).toLowerCase();

// One connection per desktop, one command, one startup or idle deadline and one heartbeat.
export class LiveControlClient implements QuickChatCua {
  #epoch: number | undefined;
  #workspace: string | undefined;
  #generation = 0;
  #connection:
    | {
        device: string;
        session?: string;
        socket?: Socket;
        revoke?: () => void;
        heartbeat?: () => void;
        awaitingPong?: boolean;
        deadline?: (() => void) | undefined;
        pendingDraft?: string | undefined;
        /** Audio frames before `session.started`, in order, and the bytes of their PCM. */
        audio?: (object | Buffer)[] | undefined;
        audioBytes?: number | undefined;
        /** The utterance this connection began (`audio.begin`) and has not ended. */
        utterance?: string | undefined;
        sealed?: Set<string> | undefined;
        pendingCancels?: Set<string> | undefined;
      }
    | undefined;
  #key: CachedKey | undefined;
  #command: { requestId: string; text: string; sent: boolean } | undefined;
  #localOp: { id: string; opening: boolean; clear: () => void } | undefined;
  #typed = new Set<string>();
  #steps: QuickCuaStep[] = [];
  #feedback: string | undefined;
  /** The server took no audio this session: the helper transcribes, as without Live Control. */
  #noAudio = false;

  constructor(private readonly opts: Options) {}
  get liveAudio() {
    return this.opts.audio !== false && !this.#noAudio;
  }
  workspace() {
    return this.opts.workspace();
  }
  workspaceChanged() {
    const ws = this.workspace();
    if (this.#workspace !== ws) this.close();
    else if (this.#key && this.#key.ws !== ws) this.#dropKey();
  }
  preemptVoiceCall(workspace?: string) {
    this.opts.fallback?.preemptVoiceCall?.(workspace);
  }
  openTask(taskId: string) {
    return this.opts.fallback?.openTask(taskId);
  }

  listen(epoch: number, workspace: string | undefined) {
    if (workspace !== this.#workspace) this.close();
    if (this.#key && this.#key.ws !== this.workspace()) this.#dropKey();
    this.#workspace = workspace;
    if (this.#epoch !== epoch) this.#interruptLocal();
    this.#epoch = epoch;
    if (!this.#command) this.#steps = [];
    this.#ensure(workspace);
    this.#status();
  }

  #allowed(workspace?: string): workspace is string {
    return (
      !!workspace &&
      workspace === this.workspace() &&
      this.opts.canVoice?.(workspace) !== false
    );
  }

  #device(workspace?: string) {
    if (this.#allowed(workspace)) return this.opts.deviceId(workspace);
  }

  #ensure(workspace?: string) {
    if (!workspace || workspace !== this.#workspace) return false;
    const device = this.#device(workspace);
    if (!device) return false;
    if (this.#connection?.device !== device) {
      if (this.#connection) this.#disconnect();
      this.#connection = { device };
      void this.#open(this.#generation, workspace, device);
    } else if (this.#connection.heartbeat) this.#connection.deadline?.();
    return true;
  }

  async #open(generation: number, workspace: string, device_id: string) {
    const c = this.#connection!;
    const { clock, call } = this.opts;
    const current = () => generation === this.#generation;
    const lost = () => {
      const message = c.heartbeat ? uncertain : unavailable;
      if (current()) this.#disconnect(message, "failed", "transport_error");
    };
    c.deadline = clock.setTimer(10_000, lost);
    try {
      let entry = this.#key;
      if (!entry || entry.ws !== workspace || entry.exp - clock.now() <= 60_000) {
        this.#dropKey();
        const expiresAt = Math.floor(clock.now() / 1000) + 900;
        const params = { workspace, name: "Live Control", expiresAt };
        const created = (await call("voice.createKey", params)) as VoiceKeyCreated;
        const deletion = { workspace, key: created.key_id };
        let done = false;
        const revoke = () => {
          if (done) return;
          done = true;
          void call("voice.deleteKey", deletion).catch(() => {});
        };
        if (!current()) return revoke();
        c.revoke = revoke;
        const url = liveControlUrl(created.sessions_url);
        if (!url) return lost();
        entry = { ws: workspace, key: created.key, url, exp: expiresAt * 1000, revoke };
        this.#key = entry;
      }
      c.revoke = entry.revoke;
      const socket = (this.opts.connect ?? connect)(entry.url, entry.key);
      c.socket = socket;
      socket.on("close", lost);
      socket.on("error", lost);
      socket.on("open", () => {
        if (current() && !this.#start(device_id)) lost();
      });
      socket.on("message", (data, binary) => {
        if (!current()) return;
        try {
          if (binary) return lost();
          this.#receive(JSON.parse(data.toString()));
        } catch {
          lost();
        }
      });
    } catch {
      lost();
    }
  }

  #start(device_id: string) {
    const model = process.env.COMMA_LIVE_CONTROL_MODEL;
    const model_override =
      model === "claude-haiku-5-5" || model === "gpt-6.1-terra" ? model : null;
    const start = { type: "session.start", device_id, environment: "desktop" };
    const audio = this.liveAudio ? { audio: { format: "pcm16_16k" } } : {};
    return this.#send({ ...start, crop: "active_window", model_override, ...audio });
  }

  /** The helper's microphone, only on the connection `listen` opened; an utterance's end that cannot go fails. */
  audio({ type, commandId, pcm }: Record<string, unknown>, workspace?: string) {
    const epoch = this.#epoch;
    const id = typeof commandId === "string" ? commandId : undefined;
    const ours =
      this.liveAudio && workspace === this.#workspace && this.#allowed(workspace);
    const c = ours && epoch !== undefined ? this.#connection : undefined;
    let frame: object | Buffer | undefined;
    if (type === "cuaAudioBegin" && c && id) {
      c.utterance = id;
      frame = { type: "audio.begin", command_id: id };
    } else if (type === "cuaAudioChunk" && c?.utterance && typeof pcm === "string") {
      frame = Buffer.from(pcm, "base64");
    } else if (type === "cuaAudioEnd" && id) {
      if (c?.utterance === id) {
        c.utterance = undefined;
        (c.sealed ??= new Set()).add(id);
        frame = { type: "audio.end", command_id: id };
      } else if (epoch !== undefined) {
        const code = "audio_unavailable";
        this.opts.tell({ type: "cuaTranscriptError", epoch, commandId: id, code });
      }
    } else if (type === "cuaAudioCancel" && c) {
      if (!id || c.utterance === id) c.utterance = undefined;
      if (id) c.sealed?.delete(id);
      else c.sealed?.clear();
      frame = { type: "audio.cancel", command_id: id };
    }
    if (!frame || !c) return;
    if (c.heartbeat) return void this.#send(frame);
    c.audioBytes = (c.audioBytes ?? 0) + (Buffer.isBuffer(frame) ? frame.length : 0);
    if (c.audioBytes > AUDIO_BACKLOG) return this.#disconnect();
    (c.audio ??= []).push(frame);
  }

  warm(workspace?: string, draft?: string) {
    const busy = this.#command || this.#localOp;
    if (busy || this.#epoch === undefined || !this.#ensure(workspace)) return;
    const trimmed = draft?.trim();
    const hint =
      trimmed && Buffer.byteLength(trimmed, "utf8") <= 4096 ? trimmed : undefined;
    if (!this.#connection?.heartbeat) {
      if (hint && this.#connection) this.#connection.pendingDraft = hint;
      return;
    }
    this.#connection.pendingDraft = undefined;
    this.#send({ type: "frame.prefetch", draft: hint });
  }

  submit(requestId: string, text: string, workspace?: string, _app?: string) {
    if (
      this.#epoch === undefined ||
      workspace !== this.#workspace ||
      !this.#allowed(workspace)
    )
      return this.#reject(requestId, unavailable);
    this.#interruptLocal();
    const local = this.opts.local;
    const connectedClause = this.#command && CONNECTOR.test(text.trimStart());
    if (this.#connection) this.#connection.pendingDraft = undefined;
    if (this.#command && !this.#command.sent) this.cancel(workspace);
    if (!local || connectedClause) return this.#remote(requestId, text, workspace);
    const op = { id: requestId, opening: false, clear: () => {} };
    this.#localOp = op;
    const matched = async (app: LocalApp | null) => {
      if (this.#localOp !== op || op.opening) return;
      op.clear();
      if (!this.#allowed(workspace)) return this.#interruptLocal();
      if (!app) {
        this.#localOp = undefined;
        return this.#remote(requestId, text, workspace);
      }
      if (this.#command) {
        this.#cancelRemote();
        if (!this.#connection) return this.#interruptLocal();
      }
      op.opening = true;
      this.#steps = [];
      const locale = { locale: readMainLocale(this.opts.locale ?? baseLocale) };
      this.opts.tell({ type: "result", requestId, ok: true });
      this.#append(localWorkingText(app, locale), "working");
      const ok = await local.open(app).then(
        () => true,
        () => false
      );
      if (this.#localOp !== op) return;
      this.#localOp = undefined;
      this.#finish(
        ok
          ? localDoneText(app, locale)
          : messages.quick_control_computer_failed({}, locale),
        ok ? "done" : "failed"
      );
    };
    op.clear = this.opts.clock.setTimer(250, () => void matched(null));
    void local.match(text).then(matched, () => matched(null));
  }

  #interruptLocal(message = "Stopped") {
    const op = this.#localOp;
    if (!op) return;
    this.#localOp = undefined;
    op.clear();
    if (op.opening) this.#append(message, "stopped");
    else this.#reject(op.id, message);
  }

  #remote(requestId: string, text: string, workspace: string) {
    if (!this.#ensure(workspace)) return this.#reject(requestId, unavailable);
    this.#typed.clear();
    this.#feedback = undefined;
    this.#steps = [];
    this.#command = { requestId, text, sent: false };
    const c = this.#connection!;
    if (c.heartbeat) return this.#flush();
    c.deadline?.();
    c.deadline = this.opts.clock.setTimer(10_000, () =>
      this.#disconnect(unavailable, "failed", "transport_error")
    );
  }

  #reject(requestId: string, message: string) {
    this.opts.tell({ type: "result", requestId, ok: false, message });
  }

  #send(frame: object | Buffer) {
    try {
      const socket = this.#connection?.socket;
      if (socket?.readyState !== WebSocket.OPEN) return false;
      socket.send(Buffer.isBuffer(frame) ? frame : JSON.stringify(frame));
      return true;
    } catch {
      return false;
    }
  }

  #flush() {
    if (!this.#command) return;
    const { requestId, text } = this.#command;
    if (this.#device(this.#workspace) !== this.#connection?.device)
      return this.#disconnect();
    const frame = { type: "user.command", command_id: requestId, text };
    if (!this.#send(frame))
      return this.#disconnect(unavailable, "failed", "transport_error");
    this.#command.sent = true;
    this.opts.tell({ type: "result", requestId, ok: true });
    this.#status();
  }

  #log(event: string, m: ServerFrame = {}) {
    const { model, coord_space, frame_source, fallback, action, receipt } = m;
    const fields: Record<string, unknown> = { session_id: this.#connection?.session };
    if (model === "claude-haiku-5-5" || model === "gpt-6.1-terra") fields.model = model;
    if (coord_space === "pixel" || coord_space === "normalized_1000")
      fields.coord_space = coord_space;
    if (frame_source && ["prefetch", "piggyback", "fetch"].includes(frame_source))
      fields.frame_source = frame_source;
    if (typeof fallback === "boolean") fields.fallback = fallback;
    if (typeof m.speculated === "boolean") fields.speculated = m.speculated;
    for (const key of counts) {
      if (event === "step" && key === "steps") continue;
      if (validCount(m[key]) || m[key] === null) fields[key] = m[key];
    }
    if (action && (actions.has(action.type) || action.type === "open_app"))
      fields.action_type = action.type;
    if (receipt && ["posted", "rejected", "unknown"].includes(receipt.outcome))
      fields.outcome = receipt.outcome;
    if (receipt?.reason) fields.reason = knownCode(receipt.reason);
    if (validCount(receipt?.elapsed_ms)) fields.mac_act_ms = receipt?.elapsed_ms;
    if (event === "error") fields.code = knownCode(m.code);
    try {
      log.info(`live_control.${event} ${JSON.stringify(fields)}`);
    } catch {
      // Logging must not interrupt socket cleanup or key revocation.
    }
  }

  #receive(m: ServerFrame) {
    const c = this.#connection!;
    if (m.type === "pong") {
      c.awaitingPong = false;
      return;
    }
    if (m.type === "session.started" && !c.heartbeat) {
      const id = m.session_id;
      if (typeof id === "string" && /^(?:[a-f0-9-]{36}|s\d{1,12})$/.test(id))
        c.session = id;
      this.#log("started", m);
      c.deadline?.();
      c.heartbeat = clockInterval(this.opts.clock, 20_000, () => {
        if (c.awaitingPong || !this.#send({ type: "ping" }))
          return this.#disconnect(uncertain, "failed", "transport_error");
        c.awaitingPong = true;
      });
      if (this.#epoch === undefined) this.dismiss();
      this.#flush();
      // Audio said meanwhile goes only from the device and workspace it was said for.
      if (c.audio?.length && this.#device(this.#workspace) !== c.device)
        return this.#disconnect();
      for (const frame of c.audio ?? []) if (!this.#send(frame)) break;
      c.audio = undefined;
      if (
        !this.#command &&
        this.#epoch !== undefined &&
        c.pendingDraft &&
        this.#device(this.#workspace) === c.device
      ) {
        const draft = c.pendingDraft;
        c.pendingDraft = undefined;
        this.#send({ type: "frame.prefetch", draft });
      }
      return;
    }
    if (m.type?.startsWith("transcript.")) return this.#transcript(m);
    const cmd = this.#command;
    const state = m.state;
    if (m.type === "error" || (m.type === "status" && state?.startsWith("paused_"))) {
      const code = m.code ?? state?.slice(7) ?? "";
      const paused = /^(secure_input|user_takeover|screen_locked|lease_lost)$/;
      if (unknownResult.has(code)) return this.#disconnect(uncertain, "failed", code);
      this.#log("error", { code });
      if (!c.heartbeat && code.startsWith("audio_") && this.liveAudio) {
        // No audio here: the same socket starts again without it, and the helper transcribes as before.
        this.#noAudio = true;
        c.audio = c.utterance = undefined;
        if (!this.#start(c.device)) return this.#disconnect();
        if (this.#epoch !== undefined)
          this.opts.tell({ type: "listenCua", epoch: this.#epoch });
        return;
      }
      const message = errors.get(code) ?? "Live Control failed.";
      if (paused.test(code)) return this.#disconnect(message, "stopped");
      if (!c.heartbeat) return this.#disconnect(message);
      this.#settleCancel(m.command_id);
      if (cmd && (!m.command_id || m.command_id === cmd.requestId))
        this.#finish(message, "failed");
      return;
    }
    if (m.type === "status" && state === "stopped")
      return this.#disconnect("Stopped", "stopped");
    const matches =
      cmd?.sent && (m.command_id === undefined || m.command_id === cmd.requestId);
    if (m.type === "step" && m.receipt?.outcome === "unknown") {
      if (matches) this.#log("step", m);
      return this.#disconnect(uncertain, "failed", "outcome_unknown");
    }
    // A newer command can already have failed while the previous handoff was pending.
    if (m.type === "handoff" && m.command_id && !cmd && c.heartbeat)
      return this.#disconnect();
    if (m.type === "status" && state === "idle") {
      this.#settleCancel(m.command_id);
      if (matches && m.command_id === cmd.requestId)
        return this.#finish("Stopped", "stopped");
      return;
    }
    if (m.type === "done") this.#settleCancel(m.command_id);
    // An idle status can belong to startup or the previous command. Only a matching terminal event completes this one.
    if (!matches) return;
    const safe = (value: unknown, fallback: string) => {
      if (typeof value !== "string") return fallback;
      const text = singleLine(value);
      const lower = text.toLowerCase();
      const prefix = Array.from(folded(cmd.text)).slice(0, 4).join("");
      if (!text || /salix_(vk|conn)_/i.test(text) || lower.includes(prefix))
        return fallback;
      for (const typed of this.#typed) if (lower.includes(typed)) return fallback;
      return text.replace(/(?:https?|wss?):\/\/\S+/gi, "[link]");
    };
    if (m.type === "step" && m.action) {
      this.#log("step", m);
      const { type, name, text } = m.action;
      if (type === "type" && typeof text === "string" && text.trim())
        this.#typed.add(folded(text));
      let label = actions.get(type) ?? "Working";
      if (type === "open_app") {
        label =
          typeof name === "string" && name.trim()
            ? safe(`Open ${name}`, "Open app")
            : "Open app";
      }
      this.#append(label, "working");
    }
    if (m.type === "say") {
      this.#feedback = safe(m.text, "Working");
      this.#status();
    }
    if (m.command_id !== cmd.requestId) return;
    if (m.type === "done" || m.type === "handoff") this.#log(m.type, m);
    if (m.type === "done") this.#finish(safe(m.say, "Done"), "done");
    if (m.type === "handoff") {
      this.#finish(`Handed off: ${safe(m.summary, "Task accepted")}`, "done");
      this.#disconnect();
    }
  }

  /** Live Control's words for an utterance, never logged: the helper hears them, and final ones run as the command. */
  #transcript({ type, command_id: id, text = "", code = "asr_failed" }: ServerFrame) {
    const c = this.#connection;
    const epoch = this.#epoch;
    const partial = type === "transcript.partial";
    const owned =
      epoch !== undefined && !!id && (id === c?.utterance || !!c?.sealed?.has(id));
    if (!partial && id) {
      if (c?.utterance === id) c.utterance = undefined;
      c?.sealed?.delete(id);
    }
    if (!owned || !id || epoch === undefined) {
      // Final words from a closed or superseded turn already run on the server: cancel only that ID.
      if (type === "transcript.final") {
        const frame = id
          ? { type: "user.cancel", command_id: id }
          : { type: "user.cancel" };
        if (!this.#send(frame))
          this.#disconnect(uncertain, "failed", "transport_error");
        else this.#trackCancel(id);
      }
      return;
    }
    if (type === "transcript.error")
      return this.opts.tell({ type: "cuaTranscriptError", epoch, commandId: id, code });
    const final = type === "transcript.final";
    this.opts.tell({ type: "cuaTranscript", epoch, commandId: id, text, final });
    if (!final) return;
    this.#interruptLocal();
    this.#typed.clear();
    this.#feedback = undefined;
    this.#steps = [];
    this.#command = { requestId: id, text, sent: true };
    this.opts.tell({ type: "result", requestId: id, ok: true });
    this.#status();
  }

  #withStep(text: string, state: QuickCuaStep["state"]): QuickCuaStep[] {
    const past = this.#steps
      .slice(-5)
      .map((step) =>
        step.state === "working" ? { ...step, state: "past" as const } : step
      );
    return [...past, { text: Array.from(text).slice(0, 160).join(""), state }];
  }

  #append(text: string, state: QuickCuaStep["state"]) {
    this.#feedback = undefined;
    this.#steps = this.#withStep(text, state);
    this.#status();
  }

  #status() {
    const epoch = this.#epoch;
    if (epoch === undefined) return;
    const running = this.#command?.sent || this.#localOp?.opening ? 1 : 0;
    const steps = this.#feedback
      ? this.#withStep(this.#feedback, "working")
      : this.#steps;
    this.opts.tell({ type: "cuaStatus", epoch, running, steps });
  }

  #finish(text: string, state: QuickCuaStep["state"]) {
    this.#command = undefined;
    this.#typed.clear();
    this.#append(text, state);
    this.#armIdle();
  }

  #armIdle() {
    const c = this.#connection;
    if (
      this.#epoch !== undefined ||
      this.#command ||
      this.#localOp ||
      !c?.heartbeat ||
      c.pendingCancels?.size
    )
      return;
    c.deadline?.();
    c.deadline = this.opts.clock.setTimer(15_000, () => {
      const keep = Boolean(this.#key && this.#key.exp - this.opts.clock.now() > 60_000);
      this.#disconnect(unavailable, "failed", undefined, !keep);
    });
  }

  #trackCancel(id?: string) {
    const c = this.#connection;
    if (!id || !c) return;
    (c.pendingCancels ??= new Set()).add(id);
    if (c.heartbeat) {
      c.deadline?.();
      c.deadline = undefined;
    }
  }

  #settleCancel(id?: string) {
    if (id && this.#connection?.pendingCancels?.delete(id)) this.#armIdle();
  }

  #dropKey() {
    const k = this.#key;
    this.#key = undefined;
    k?.revoke();
  }

  #disconnect(
    message = unavailable,
    state: QuickCuaStep["state"] = "failed",
    code?: string,
    revokeKey = true
  ) {
    const c = this.#connection;
    if (!c) return;
    const showStartupFailure = !c.heartbeat && !this.#localOp?.opening;
    if (code) this.#log("error", { code });
    if (
      state === "stopped" ||
      (code && unknownResult.has(code) && (this.#command || c.heartbeat))
    )
      this.#interruptLocal(state === "stopped" ? message : undefined);
    this.#generation++;
    this.#connection = undefined;
    if (this.#command && !this.#command.sent)
      this.#reject(this.#command.requestId, message);
    const warn =
      message === uncertain &&
      (this.#epoch !== undefined || Boolean(c.pendingCancels?.size));
    if (this.#command || showStartupFailure || warn) this.#finish(message, state);
    c.deadline?.();
    c.heartbeat?.();
    c.socket?.close();
    if (revokeKey) {
      if (this.#key?.revoke === c.revoke) this.#key = undefined;
      c.revoke?.();
    }
  }

  cancel(workspace: string) {
    if (workspace !== this.#workspace) return;
    this.#interruptLocal();
    this.#cancelRemote();
  }

  #cancelRemote() {
    const c = this.#connection;
    const hadAudio = Boolean(c?.utterance || c?.audio?.length || c?.sealed?.size);
    if (c) c.pendingDraft = c.audio = c.audioBytes = c.utterance = c.sealed = undefined;
    const cmd = this.#command;
    const sendCancel = cmd ? cmd.sent : hadAudio && !!c?.heartbeat && this.liveAudio;
    if (sendCancel && !this.#send({ type: "user.cancel" }))
      return this.#disconnect(uncertain, "failed", "transport_error");
    if (!cmd) return;
    if (cmd.sent) this.#trackCancel(cmd.requestId);
    else this.#reject(cmd.requestId, "Stopped");
    this.#finish("Stopped", "stopped");
  }

  // The session stops and its socket closes at once; a key with over a minute left here is kept for the next listening.
  async stop(workspace?: string) {
    if (workspace && workspace !== this.#workspace && workspace !== this.#key?.ws)
      return;
    this.#epoch = undefined;
    const key = this.#key;
    const keep = Boolean(
      key &&
      key.ws === this.#workspace &&
      key.ws === this.workspace() &&
      key.exp - this.opts.clock.now() > 60_000
    );
    this.#send({ type: "session.stop", reason: "user_stop" });
    this.#disconnect("Stopped", "stopped", undefined, !keep);
    this.#interruptLocal();
    if (!keep) this.#dropKey();
  }

  dismiss() {
    this.#epoch = undefined;
    if (!this.#localOp?.opening) this.#interruptLocal();
    const c = this.#connection;
    if (c) c.pendingDraft = c.audio = c.audioBytes = c.utterance = c.sealed = undefined;
    // Utterances not yet run never run.
    if (c?.heartbeat && this.liveAudio) this.#send({ type: "audio.cancel" });
    if (this.#command && !this.#command.sent) return this.#disconnect();
    this.#armIdle();
  }

  close() {
    this.#epoch = this.#workspace = undefined;
    this.#noAudio = false;
    this.#interruptLocal();
    this.#disconnect();
    this.#dropKey();
    this.#steps = [];
  }
  sessionEnded = this.close;
  shutDown = this.close;
}
