// The desktop voice call's `comma.voice.v1` socket (docs/messaging-voice.md#websocket-voice-api). The core runs the
// call (packages/core/src/voice-call.ts) and gives this socket its voice key: the key stays in Main, and the
// socket's text messages and RTT go back to the core. The call's audio goes between the socket and the main window, in the
// order Salix sent it: frames, the marks it asks to hear back once played, and a clear when the caller interrupts.
// The window's audio runs from the call's first open until the core closes the call: a socket that drops mid-call and
// is reopened (`session.resume`) keeps the same speaker and microphone, so the caller hears no restart.
//
// A text-only call (Quick Control Computer's) uses no window audio: Main sends 20 ms of silence every 15 s once the
// session started (an older Salix ends a call with no audio for 60 s; a current one keeps a `text_only` call open
// without it) and tells Salix at once that each mark was played.
import type {
  VoiceCallSocketEvent,
  VoiceCallSocketOp,
} from "@comma/core/utility-protocol";
import type { VoiceCallAudio } from "@comma/native-bridge";
import { WebSocket } from "ws";
import { clockInterval, realMainClock, type MainClock } from "../../clock";

const SUBPROTOCOL = "comma.voice.v1";
/** Salix's own limit on a frame (text or audio). */
const MAX_FRAME_BYTES = 16 * 1024;
/** 20 ms of `pcm16_24k` silence, and how often a text-only call sends it. */
const SILENCE = new Uint8Array(960);
const KEEP_ALIVE_MS = 15_000;

/** What this module uses of a `ws` client socket. */
export interface VoiceSocketLike {
  send(data: string | Uint8Array, options?: { binary: boolean }): void;
  close(code: number): void;
  terminate(): void;
  ping(data: string): void;
  on(event: "ping", listener: () => void): void;
  on(event: "pong", listener: (data: Buffer) => void): void;
  on(event: "open", listener: () => void): void;
  on(
    event: "message",
    listener: (data: Buffer | ArrayBuffer | Buffer[], binary: boolean) => void
  ): void;
  on(event: "error", listener: (error: Error) => void): void;
  on(event: "close", listener: (code: number, reason: Buffer) => void): void;
}

export interface VoiceCallSocketDeps {
  /** What the socket did, for the core. */
  tell(event: VoiceCallSocketEvent): void;
  /** The call's audio, for the main window. */
  audio(event: VoiceCallAudio): void;
  /** Opens the socket (tests give a stand-in). */
  connect?(url: URL, key: string): VoiceSocketLike;
  logger?: { warn(message: string, meta?: Record<string, unknown>): void };
  clock?: MainClock;
}

const connectWs = (url: URL, key: string): VoiceSocketLike => {
  const socket = new WebSocket(url, SUBPROTOCOL, {
    headers: { Authorization: `Bearer ${key}` },
    maxPayload: MAX_FRAME_BYTES,
    handshakeTimeout: 15_000,
  });
  return {
    ping: (data) => socket.ping(data),
    send: (data, options) => socket.send(data, options ?? {}),
    close: (code) => socket.close(code),
    terminate: () => socket.terminate(),
    on: ((event: string, listener: (...args: unknown[]) => void) => {
      socket.on(event, listener);
    }) as VoiceSocketLike["on"],
  };
};

export class VoiceCallSocket {
  readonly #deps: VoiceCallSocketDeps;
  #socket: VoiceSocketLike | null = null;
  #open = false;
  // The microphone stays on across reconnects. Core must send session.start or session.resume first.
  #firstFrameSent = false;
  /** Whether the window's call audio is on (told `start`, not yet `stop`). */
  #audio = false;
  /** The call is text only: no window audio, and silence keeps it alive. */
  #textOnly = false;
  #stopKeepAlive: (() => void) | undefined;

  constructor(deps: VoiceCallSocketDeps) {
    this.#deps = deps;
  }

  command(op: VoiceCallSocketOp): void {
    switch (op.op) {
      case "open":
        this.#textOnly = op.textOnly === true;
        this.#connect(op.url, op.key);
        return;
      case "send":
        if (!this.#open || !this.#socket) return;
        this.#socket.send(op.text);
        this.#firstFrameSent = true;
        if (this.#textOnly && !this.#stopKeepAlive)
          this.#stopKeepAlive = clockInterval(
            this.#deps.clock ?? realMainClock,
            KEEP_ALIVE_MS,
            () => {
              if (this.#firstFrameSent) this.#socket?.send(SILENCE, { binary: true });
            }
          );
        return;
      case "close":
        this.#close();
        return;
    }
  }

  /** One frame of the window's microphone. */
  microphone(pcm: Uint8Array): void {
    if (!this.#firstFrameSent || this.#textOnly) return;
    if (pcm.byteLength === 0 || pcm.byteLength > MAX_FRAME_BYTES || pcm.byteLength % 2)
      return;
    this.#socket?.send(pcm, { binary: true });
  }

  /** The window played the audio before the mark `name`. */
  played(name: string): void {
    if (this.#firstFrameSent)
      this.#socket?.send(JSON.stringify({ type: "output.played", name }));
  }

  #connect(url: string, key: string): void {
    this.#drop();
    let parsed: URL;
    try {
      parsed = new URL(url);
      if (parsed.protocol !== "wss:" && parsed.protocol !== "ws:")
        throw new Error("not a socket URL");
    } catch {
      this.#deps.tell({ kind: "closed", code: 0, reason: "bad_url" });
      return;
    }
    const socket = (this.#deps.connect ?? connectWs)(parsed, key);
    this.#socket = socket;
    const mine = () => this.#socket === socket;
    // One probe on open, then reuse Salix's 15 s heartbeat. No extra timer or pending queue.
    const clock = this.#deps.clock ?? realMainClock;
    const now = () => clock.monotonicNowMs?.() ?? clock.now();
    let sent = -Infinity;
    let pending = false;
    const probe = () => {
      if (!mine() || !this.#open || this.#textOnly) return;
      const time = now();
      if (time - sent < 10_000) return;
      sent = time;
      pending = true;
      socket.ping(String(sent));
    };
    socket.on("ping", probe);
    socket.on("pong", (data) => {
      if (!mine() || !pending || data.toString() !== String(sent)) return;
      pending = false;
      this.#deps.tell({ kind: "rtt", ms: Math.max(0, Math.round(now() - sent)) });
    });
    socket.on("open", () => {
      if (!mine()) return;
      this.#open = true;
      this.#firstFrameSent = false;
      if (!this.#audio && !this.#textOnly) {
        this.#audio = true;
        this.#deps.audio({ kind: "start" });
      }
      this.#deps.tell({ kind: "open" });
      probe();
    });
    socket.on("message", (data, binary) => {
      if (!mine()) return;
      if (binary) {
        if (this.#textOnly) return;
        const pcm = bytes(data);
        if (pcm.byteLength > 0 && pcm.byteLength % 2 === 0)
          this.#deps.audio({ kind: "audio", pcm });
        return;
      }
      const text = bytes(data).toString();
      const message = parse(text);
      if (message?.type === "output.mark" && typeof message.name === "string") {
        // Nothing plays a text-only call's audio: its marks are played at once.
        if (this.#textOnly) this.played(message.name);
        else this.#deps.audio({ kind: "mark", name: message.name });
      } else if (message?.type === "output.clear" && !this.#textOnly)
        this.#deps.audio({ kind: "clear" });
      this.#deps.tell({ kind: "message", text });
    });
    socket.on("error", (error) => {
      if (mine())
        this.#deps.logger?.warn("Voice call socket failed", { error: error.message });
    });
    socket.on("close", (code, reason) => {
      if (!mine()) return;
      this.#resetSocket();
      // The window keeps its audio: the core reopens the call or closes it.
      this.#deps.tell({ kind: "closed", code, reason: reason.toString() });
    });
  }

  /** The core ended the call: Salix hears the caller leave and the window's audio stops. The core is not told. */
  #close(): void {
    this.#drop();
    if (!this.#audio) return;
    this.#audio = false;
    this.#deps.audio({ kind: "stop" });
  }

  #resetSocket(): void {
    this.#socket = null;
    this.#open = false;
    this.#firstFrameSent = false;
    this.#stopKeepAlive?.();
    this.#stopKeepAlive = undefined;
  }

  /** Lets the socket go, if any, without telling the core. */
  #drop(): void {
    const socket = this.#socket;
    if (!socket) return;
    const open = this.#open;
    this.#resetSocket();
    if (open) socket.close(1000);
    else socket.terminate();
  }
}

function bytes(data: Buffer | ArrayBuffer | Buffer[]): Buffer {
  if (Array.isArray(data)) return Buffer.concat(data);
  return Buffer.isBuffer(data) ? data : Buffer.from(data);
}

function parse(text: string): { type?: unknown; name?: unknown } | null {
  try {
    const value = JSON.parse(text) as unknown;
    return value && typeof value === "object" ? (value as { type?: unknown }) : null;
  } catch {
    return null;
  }
}
