// Only accept a sensor that authenticates its first line on the private socket.
import { randomBytes, timingSafeEqual } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer, type Socket } from "node:net";
import { join } from "node:path";

import type { MainClock } from "../clock";
import {
  parseSensorLine,
  type MainToSensor,
  type SensorFocus,
  type SensorToMain,
} from "./sensor-protocol";

export const SENSOR_HELLO_TIMEOUT_MS = 10_000;
export const SENSOR_REQUEST_TIMEOUT_MS = 1_000;
export const SENSOR_STOP_BUDGET_MS = 500;
export const SENSOR_MAX_LINE_BYTES = 64 * 1024;

export interface SensorLink {
  write(line: string): void;
  onLine(listener: (line: string) => void): void;
  onClose(listener: () => void): void;
  close(): void;
}

export interface SensorEvents {
  hello(message: Extract<SensorToMain, { type: "hello" }>): void;
  focus(focus: SensorFocus): void;
  clipboard(message: Extract<SensorToMain, { type: "clipboard" }>): void;
  environment(message: Extract<SensorToMain, { type: "environment" }>): void;
  focusMoved?(message: Extract<SensorToMain, { type: "focus_moved" }>): void;
  windowGeometry?(message: Extract<SensorToMain, { type: "window_geometry" }>): void;
  clipboardScreenshot?(
    message: Extract<SensorToMain, { type: "clipboard_screenshot" }>
  ): void;
  closed(): void;
}

type Answer = Extract<
  SensorToMain,
  { type: "paste_result" | "restore_result" | "copy_result" | "focus" }
>;

export class SensorSession {
  readonly #link: SensorLink;
  readonly #token: string;
  readonly #events: SensorEvents;
  readonly #clock: MainClock;
  #admitted = false;
  #closed = false;
  #nextId = 0;
  readonly #pending = new Map<string, (answer: Answer | null) => void>();

  constructor({
    link,
    token,
    events,
    clock,
  }: {
    link: SensorLink;
    token: string;
    events: SensorEvents;
    clock: MainClock;
  }) {
    this.#link = link;
    this.#token = token;
    this.#events = events;
    this.#clock = clock;
    link.onLine((line) => this.#receive(line));
    link.onClose(() => this.#closedByPeer());
  }

  get admitted() {
    return this.#admitted;
  }

  get closed() {
    return this.#closed;
  }

  send(message: MainToSensor) {
    if (!this.#admitted || this.#closed) return;
    this.#link.write(`${JSON.stringify(message)}\n`);
  }

  request<T extends Answer>(
    build: (requestId: string) => MainToSensor,
    timeoutMs = SENSOR_REQUEST_TIMEOUT_MS
  ): Promise<T | null> {
    if (!this.#admitted || this.#closed) return Promise.resolve(null);
    const requestId = `r${++this.#nextId}`;
    return new Promise<T | null>((resolve) => {
      const cancel = this.#clock.setTimer(timeoutMs, () => {
        if (this.#pending.delete(requestId)) resolve(null);
      });
      this.#pending.set(requestId, (answer) => {
        cancel();
        resolve(answer as T | null);
      });
      this.send(build(requestId));
    });
  }

  close() {
    if (this.#closed) return;
    this.send({ type: "shutdown" });
    this.#finish();
    this.#link.close();
  }

  #receive(line: string) {
    if (this.#closed) return;
    const message = parseSensorLine(line);
    if (!this.#admitted) {
      if (message?.type !== "hello" || !sameToken(message.token, this.#token)) {
        this.#finish();
        this.#link.close();
        return;
      }
      this.#admitted = true;
      this.#events.hello(message);
      return;
    }
    if (!message) {
      // A focus the schema refuses is a focus Main cannot judge: whatever card is up goes, as for a private field.
      if (isFocusLine(line)) this.#events.focus(UNREADABLE_FOCUS);
      return;
    }
    if (message.type === "hello") return;
    if ("requestId" in message && message.requestId !== undefined) {
      const resolve = this.#pending.get(message.requestId);
      if (resolve) {
        this.#pending.delete(message.requestId);
        resolve(message as Answer);
        if (message.type !== "focus") return;
      }
    }
    switch (message.type) {
      case "focus":
        this.#events.focus(message);
        return;
      case "clipboard":
        this.#events.clipboard(message);
        return;
      case "environment":
        this.#events.environment(message);
        return;
      case "focus_moved":
        this.#events.focusMoved?.(message);
        return;
      case "window_geometry":
        this.#events.windowGeometry?.(message);
        return;
      case "clipboard_screenshot":
        this.#events.clipboardScreenshot?.(message);
        return;
      default:
        return;
    }
  }

  #closedByPeer() {
    if (this.#closed) return;
    this.#finish();
  }

  #finish() {
    this.#closed = true;
    for (const resolve of this.#pending.values()) resolve(null);
    this.#pending.clear();
    if (this.#admitted) this.#events.closed();
  }
}

export const UNREADABLE_FOCUS: SensorFocus = {
  type: "focus",
  seq: 0,
  app: null,
  window: null,
  element: null,
  cjkInputSource: false,
  focusChangeEpoch: 0,
  elementHash: null,
  veto: "unknown_privacy",
};

function isFocusLine(line: string) {
  try {
    return (JSON.parse(line) as { type?: unknown } | null)?.type === "focus";
  } catch {
    return false;
  }
}

function sameToken(given: string, expected: string) {
  const a = Buffer.from(given);
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

export function socketLink(socket: Socket): SensorLink {
  const lineListeners: ((line: string) => void)[] = [];
  const closeListeners: (() => void)[] = [];
  let buffer = "";
  socket.setEncoding("utf8");
  socket.on("data", (chunk: string) => {
    buffer += chunk;
    if (buffer.length > SENSOR_MAX_LINE_BYTES && !buffer.includes("\n")) {
      socket.destroy();
      return;
    }
    let newline = buffer.indexOf("\n");
    while (newline >= 0) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      if (line.trim()) for (const listener of lineListeners) listener(line);
      newline = buffer.indexOf("\n");
    }
  });
  socket.on("close", () => {
    for (const listener of closeListeners) listener();
  });
  socket.on("error", () => socket.destroy());
  return {
    write: (line) => {
      if (!socket.destroyed) socket.write(line);
    },
    onLine: (listener) => lineListeners.push(listener),
    onClose: (listener) => closeListeners.push(listener),
    close: () => socket.end(() => socket.destroy()),
  };
}

export type LaunchSensor = (args: {
  helperApp: string;
  socketPath: string;
  token: string;
}) => Promise<void>;

export interface SensorProcessOptions {
  clock: MainClock;
  prepareHelperApp: () => Promise<string>;
  launch: LaunchSensor;
  socketParent: string;
  events: SensorEvents;
  onFailure: (reason: "launch_failed" | "hello_timeout") => void;
}

export interface SensorListener {
  socketPath: string;
  close(): Promise<void>;
}
export type OpenSensorListener = (
  parent: string,
  onConnection: (link: SensorLink) => void
) => Promise<SensorListener>;

export const openUnixSensorListener: OpenSensorListener = async (
  parent,
  onConnection
) => {
  const directory = await mkdtemp(join(parent, "cp-"));
  const removeDirectory = () => rm(directory, { recursive: true, force: true });
  const socketPath = join(directory, "s");
  const server = createServer((socket) => onConnection(socketLink(socket)));
  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(socketPath, () => resolve());
    });
  } catch (error) {
    server.close();
    await removeDirectory();
    throw error;
  }
  return {
    socketPath,
    close: async () => {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      await removeDirectory();
    },
  };
};

export class SensorProcess {
  readonly #options: SensorProcessOptions;
  readonly #openListener: OpenSensorListener;
  #listener: SensorListener | undefined;
  #session: SensorSession | undefined;
  #cancelHello: (() => void) | undefined;
  #stopped = false;
  #failed = false;

  constructor(options: SensorProcessOptions & { openListener?: OpenSensorListener }) {
    this.#options = options;
    this.#openListener = options.openListener ?? openUnixSensorListener;
  }

  get session() {
    return this.#session?.admitted && !this.#session.closed ? this.#session : undefined;
  }

  async start() {
    const { clock, events } = this.#options;
    const token = randomBytes(32).toString("base64url");
    let listener: SensorListener;
    try {
      listener = await this.#openListener(this.#options.socketParent, (link) => {
        // One sensor per process: a second connection is refused.
        if (this.#stopped || this.#failed || (this.#session && !this.#session.closed)) {
          link.close();
          return;
        }
        this.#session = new SensorSession({
          link,
          token,
          clock,
          events: {
            ...events,
            hello: (message) => {
              if (this.#failed || this.#stopped) {
                this.#session?.close();
                return;
              }
              this.#cancelHello?.();
              events.hello(message);
            },
          },
        });
      });
    } catch {
      if (!this.#stopped) this.#options.onFailure("launch_failed");
      return;
    }
    // Stopped while the socket was being made: take it down at once, nothing is left behind.
    if (this.#stopped) {
      await listener.close().catch(() => undefined);
      return;
    }
    this.#listener = listener;
    try {
      const helperApp = await this.#options.prepareHelperApp();
      if (this.#stopped) return;
      await this.#options.launch({ helperApp, socketPath: listener.socketPath, token });
    } catch {
      this.#fail("launch_failed");
      return;
    }
    if (this.#stopped || this.session) return;
    // The hello is timed from the moment the helper was launched, not from before its install step.
    this.#cancelHello = clock.setTimer(SENSOR_HELLO_TIMEOUT_MS, () => {
      if (!this.session) this.#fail("hello_timeout");
    });
  }

  #fail(reason: "launch_failed" | "hello_timeout") {
    if (this.#stopped || this.#failed) return;
    this.#failed = true;
    this.#cancelHello?.();
    this.#session?.close();
    this.#session = undefined;
    this.#options.onFailure(reason);
  }

  async stop() {
    this.#stopped = true;
    this.#cancelHello?.();
    this.#session?.close();
    this.#session = undefined;
    const listener = this.#listener;
    this.#listener = undefined;
    const teardown = (listener?.close() ?? Promise.resolve()).catch(() => undefined);
    await new Promise<void>((resolve) => {
      const cancel = this.#options.clock.setTimer(SENSOR_STOP_BUDGET_MS, resolve);
      void teardown.then(() => {
        cancel();
        resolve();
      });
    });
  }
}

export function openSensorLauncher(
  execute: (command: string, args: string[]) => Promise<{ code: number | null }>
): LaunchSensor {
  return async ({ helperApp, socketPath, token }) => {
    const result = await execute("/usr/bin/open", [
      "-n",
      "-g",
      "--env",
      `COMMA_PROACTIVITY_SENSOR_TOKEN=${token}`,
      helperApp,
      "--args",
      "--proactivity-sensor",
      "--socket",
      socketPath,
    ]);
    if (result.code !== 0) throw new Error("The proactivity sensor did not start.");
  };
}
