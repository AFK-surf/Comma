import { createConnection, type Socket } from "node:net";
import { Clock, Duration, Effect, Exit } from "effect";
import type { ComputerUseDesktopControl } from "./computer-use.ts";

type Message = Record<string, unknown>;

export type LiveControlTransportKind = "unix" | "named_pipe";

export type LiveControlTransport = {
  readonly kind: LiveControlTransportKind;
  /** Canonical endpoint key for single-owner lease reservation (Unix socket path or Windows Named Pipe path). */
  readonly endpoint: string;
  /** Opens a duplex byte stream to the live-control daemon using the platform transport. */
  connect: () => Socket;
  /** Ensures the live-control daemon is running and accepting connections on `endpoint`. */
  ensureDaemon: Effect.Effect<void, Error>;
  /** Local handshake authentication token (sent only in the initial `live.control` line). */
  authToken: () => string;
};

export type LiveControlDeps = {
  /** Platform transport adapter; null means live control is unsupported or unavailable on this host. */
  transport?: LiveControlTransport | null;
  /** Independent platform capability flag (defaults to `Boolean(transport)` when `transport` is given, else `Boolean(macOS)`). */
  hasLiveControl?: boolean;
  desktopControl?: ComputerUseDesktopControl;
  /** Legacy fields kept for direct Unix callers/tests. */
  socketPath?: string;
  macOS?: boolean;
  ensureDaemon?: Effect.Effect<void, Error>;
  authToken?: () => string;
};

export function makeUnixLiveControlTransport(opts: {
  socketPath: string;
  ensureDaemon: Effect.Effect<void, Error>;
  authToken: () => string;
}): LiveControlTransport {
  return {
    kind: "unix",
    endpoint: opts.socketPath,
    connect: () => createConnection({ path: opts.socketPath }),
    ensureDaemon: opts.ensureDaemon,
    authToken: opts.authToken,
  };
}

type Session = {
  id: string;
  socket?: Socket;
  unwatch?: () => void;
  touched?: boolean;
  ready: boolean;
  closing?: boolean;
  pending: Map<string, (reply?: Message) => void>;
};

// Workspace connectors in the same Station share a daemon. Reserve its endpoint before startup.
const occupied = new Set<string>();
const error = (code: string, message: string) => ({ ok: false, type: "error", code, message });
const invalid = (field: string) => error("invalid_params", `invalid ${field}`);
const lost = () => error("lease_lost", "no active live-control session");
const takeover = () => error("user_takeover", "the user took control of the screen");
const receipt = (action_id: unknown, outcome: string, reason: string) => ({
  ok: true, type: "act_receipt", action_id, outcome, reason,
  snapped_ax: null, cursor_pt: null, post_action_ts_ms: null, elapsed_ms: 0,
});
const text = (value: unknown): value is string => typeof value === "string" && !!value.trim();
const record = (value: unknown): value is Message => !!value && typeof value === "object" && !Array.isArray(value);
const nonNegInt = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
const keyRepeat = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value >= 1 && value <= 20;

export function makeLiveControl(deps: LiveControlDeps) {
  const { desktopControl } = deps;
  const useExplicitTransport = deps.transport !== undefined;
  const supported = useExplicitTransport
    ? (deps.hasLiveControl ?? true) && deps.transport !== null
    : (deps.hasLiveControl ?? Boolean(deps.macOS));
  const endpoint = useExplicitTransport ? (deps.transport?.endpoint ?? "") : (deps.socketPath ?? "");
  const dial = useExplicitTransport
    ? (deps.transport?.connect ?? (() => createConnection({ path: endpoint })))
    : () => createConnection({ path: endpoint });
  const ensureDaemon = useExplicitTransport
    ? (deps.transport?.ensureDaemon ?? Effect.fail(new Error("live control transport is not available")))
    : (deps.ensureDaemon ?? Effect.fail(new Error("live control daemon is not available")));
  const authToken = useExplicitTransport
    ? (deps.transport?.authToken ?? (() => ""))
    : (deps.authToken ?? (() => ""));

  let active: Session | undefined;
  let sequence = 0;
  const confirmed = new Set<string>();
  const markConfirmed = (id: string) => { confirmed.delete(id); confirmed.add(id); if (confirmed.size > 64) confirmed.delete(confirmed.values().next().value!); };

  function close(s: Session) {
    if (active !== s) return;
    active = undefined;
    occupied.delete(endpoint);
    s.unwatch?.();
    s.socket?.destroy();
    if (s.touched) desktopControl?.endAgent(s.id);
    for (const finish of s.pending.values()) finish();
    s.pending.clear();
  }

  function connect(s: Session) {
    const socket = dial();
    s.socket = socket;
    const stop = () => close(s);
    socket.on("error", stop).once("end", stop).once("close", stop);
    socket.setEncoding("utf8");
    let buffer = "";
    let bytes = 0;
    socket.on("data", (chunk: string) => {
      let start = 0;
      while (active === s && start < chunk.length) {
        const end = chunk.indexOf("\n", start);
        const part = chunk.slice(start, end < 0 ? undefined : end);
        bytes += Buffer.byteLength(part);
        if (bytes > 8 * 1024 * 1024) return stop();
        buffer += part;
        if (end < 0) return;
        try {
          const reply: unknown = JSON.parse(buffer);
          if (!record(reply)) return stop();
          const id = s.pending.has("") ? "" : reply.id;
          if (typeof id !== "string") return stop();
          const finish = s.pending.get(id);
          s.pending.delete(id);
          finish?.(reply);
        } catch {
          return stop();
        }
        start = end + 1;
        buffer = "";
        bytes = 0;
      }
    });
  }

  // One deadline per admitted RPC, bounded by the connector's request slots. Never resend a write.
  function request(s: Session, body: Message, timeoutMs?: number) {
    const opening = body.control === "live.control";
    const act = body.op === "act";
    const stopping = body.op === "stop";
    const id = opening ? "" : String(++sequence);
    const failed = () => {
      if (act) return receipt(body.action_id, "unknown", "transport_error");
      return !stopping && desktopControl?.held() ? takeover() : error("transport_error", "live-control connection failed");
    };
    return Effect.callback<Message>((resume) => {
      if (!stopping && desktopControl?.held()) {
        close(s);
        return resume(Effect.succeed(act ? receipt(body.action_id, "rejected", "user_takeover") : takeover()));
      }
      if (active !== s) return resume(Effect.succeed(lost()));
      s.pending.set(id, (reply) => {
        if (reply && reply.type !== "error") {
          const expected = act ? "act_receipt" : body.op === "frame_req" ? "frame" : "ack";
          const invalidReceipt = act && (reply.action_id !== body.action_id || !text(reply.outcome) || !["posted", "rejected", "unknown"].includes(reply.outcome));
          if (reply.type !== expected || reply.ok !== true || invalidReceipt) {
            close(s);
            reply = undefined;
          }
        }
        resume(Effect.succeed(reply ?? failed()));
      });
      try {
        if (opening) connect(s);
        if (act) {
          s.touched = true;
          desktopControl?.touchAgent(s.id);
        }
        s.socket!.write(JSON.stringify(opening ? body : { id, ...body }) + "\n");
      } catch {
        close(s);
      }
      return Effect.sync(() => close(s));
    }).pipe(
      Effect.timeoutOrElse({
        duration: Duration.millis(timeoutMs ?? (act ? 8000 : 5000)),
        orElse: () => Effect.sync(() => {
          close(s);
          return failed();
        }),
      }),
    );
  }

  function requestCancelAct(s: Session, action_id: string) {
    const id = String(++sequence);
    const failed = (message: string) => error("transport_error", message);
    return Effect.callback<Message>((resume) => {
      if (active !== s || !s.ready || s.closing) return resume(Effect.succeed({ ok: true, type: "ack" }));
      s.pending.set(id, (reply) => {
        if (!reply) return resume(Effect.succeed(failed("live-control cancel_act failed")));
        if (reply.type === "error") return resume(Effect.succeed(reply));
        if (reply.type === "ack" && reply.ok === true) return resume(Effect.succeed(reply));
        return resume(Effect.succeed(failed("live-control cancel_act invalid reply")));
      });
      try {
        s.socket!.write(JSON.stringify({ id, op: "cancel_act", action_id }) + "\n");
      } catch {
        s.pending.delete(id);
        resume(Effect.succeed(failed("live-control cancel_act write failed")));
      }
      return Effect.sync(() => { s.pending.delete(id); });
    }).pipe(
      Effect.timeoutOrElse({
        duration: Duration.millis(1500),
        orElse: () => Effect.sync(() => {
          s.pending.delete(id);
          return failed("live-control cancel_act timed out");
        }),
      }),
    );
  }

  function call(p: Message): Effect.Effect<Message, Error> {
    return Effect.gen(function* () {
      const { op, session_id, action_id, action } = p;
      if (!text(session_id)) return invalid("session_id");
      if (!supported) return error("unsupported_platform", "live control is not supported on this platform");
      const s = active?.id === session_id ? active : undefined;
      if (op === "close") {
        if (!s) return confirmed.has(session_id) ? { ok: true, type: "ack" } : error("transport_error", "live-control release unconfirmed");
        if (!s.ready || s.closing) {
          if (!s.closing) close(s);
          return error("transport_error", "live-control release unconfirmed");
        }
        s.closing = true; s.ready = false;
        const reply = yield* request(s, { op: "stop" }, 500).pipe(Effect.ensuring(Effect.sync(() => close(s))));
        if (reply.type === "ack" && reply.ok === true) {
          markConfirmed(s.id);
          return { ok: true, type: "ack" };
        }
        return error("transport_error", "live-control close failed");
      }
      if (op === "cancel_act") {
        if (!text(action_id)) return invalid("action_id");
        if (!s?.ready || s.closing) return { ok: true, type: "ack" };
        return yield* requestCancelAct(s, action_id);
      }
      if (op !== "open" && op !== "act" && op !== "frame_req" && op !== "heartbeat") return invalid("op");
      if (op === "act" && !text(action_id)) return invalid("action_id");
      if (desktopControl?.held()) {
        if (active) close(active);
        return op === "act" ? receipt(action_id, "rejected", "user_takeover") : takeover();
      }

      const { max_width, crop, watchdog_ms = 5000, ax_mode, ax_base_seq } = p;
      if (op === "open" || op === "frame_req") {
        if (max_width !== undefined && !Number.isSafeInteger(max_width)) return invalid("max_width");
        if (crop !== undefined && crop !== "active_window" && crop !== "display") return invalid("crop");
      }
      if (op === "open" && ax_mode !== undefined && ax_mode !== "off" && ax_mode !== "snapshot" && ax_mode !== "delta") return invalid("ax_mode");
      if ((op === "frame_req" || op === "act") && ax_base_seq !== undefined && !nonNegInt(ax_base_seq)) return invalid("ax_base_seq");
      const width = typeof max_width === "number" ? Math.max(320, Math.min(1920, max_width)) : undefined;
      if (op === "open") {
        if (typeof watchdog_ms !== "number" || !Number.isSafeInteger(watchdog_ms) || watchdog_ms <= 0) return invalid("watchdog_ms");
        if (s?.ready) return { ok: true, type: "ack" };
        if (occupied.has(endpoint)) return error("lease_lost", "another live-control session is active");
        confirmed.delete(session_id);
        const next: Session = { id: session_id, pending: new Map(), ready: false };
        active = next;
        occupied.add(endpoint);
        next.unwatch = desktopControl?.watchHold((held) => { if (held) close(next); });
        const options = {
          max_width: width ?? 1280, crop: crop ?? "active_window", watchdog_ms,
          ...(ax_mode !== undefined ? { ax_mode } : {}),
        };
        return yield* ensureDaemon.pipe(
          Effect.flatMap(() => active === next
            ? request(next, { control: "live.control", auth_token: authToken(), session_id, options })
            : Effect.succeed(desktopControl?.held() ? takeover() : lost())),
          Effect.orElseSucceed(() => error("transport_error", "could not start the live-control daemon")),
          Effect.map((reply) => {
            if (reply.type === "ack" && reply.ok === true && active === next) next.ready = true;
            else close(next);
            return reply;
          }),
          Effect.onExit((exit) => Exit.isFailure(exit) ? Effect.sync(() => close(next)) : Effect.void),
        );
      }
      if (op === "act") {
        if (!record(action) || !text(action.type)) return invalid("action.type");
        if (action.type === "key" && action.repeat !== undefined && !keyRepeat(action.repeat)) return invalid("action.repeat");
        if (action.type === "batch") {
          const steps = action.steps;
          if (
            !Array.isArray(steps) || steps.length < 1 || steps.length > 6 ||
            steps.some((step, idx) => !record(step) || !text(step.type) || step.type === "batch" || step.type === "point" ||
              ((step.type === "open_app" || step.type === "open_url") && idx < steps.length - 1) ||
              (step.type === "key" && step.repeat !== undefined && !keyRepeat(step.repeat)))
          ) {
            return invalid("action.steps");
          }
        }
      }
      if (!s?.ready) return lost();
      if (op === "heartbeat") return yield* request(s, { op });
      if (op === "frame_req") {
        const { zoom_rect, min_frame_seq, min_capture_ts_ms } = p;
        return yield* request(s, { op, max_width: width, crop, zoom_rect, min_frame_seq, min_capture_ts_ms, ax_base_seq });
      }
      const { expected_frame_seq, expected_geom_gen, anchor_window_id, return_frame_after_ms: delay } = p;
      if (delay !== undefined && !nonNegInt(delay)) return invalid("return_frame_after_ms");
      const return_frame_after_ms = delay === undefined ? undefined : Math.min(300, delay);
      const actTimeoutMs = record(action) && action.type === "batch" ? 15_000 : 8_000;
      const start = yield* Clock.monotonicTimeNanos;
      const reply = yield* request(s, {
        op, action_id, expected_frame_seq, expected_geom_gen, anchor_window_id, action, return_frame_after_ms, ax_base_seq,
      }, actTimeoutMs);
      if (reply.type === "act_receipt" && !("id" in reply)) {
        return { ...reply, elapsed_ms: Number(((yield* Clock.monotonicTimeNanos) - start) / 1_000_000n) };
      }
      return reply;
    });
  }

  function closeAll() {
    if (active) close(active);
  }
  return { call, closeAll };
}
