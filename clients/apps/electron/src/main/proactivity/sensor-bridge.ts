// Main's end of the sensor (REQ-SENS-01): a Unix socket in a private directory, the sensor started through
// LaunchServices as the Comma Computer Use helper (`open -n -g … --args --proactivity-sensor --socket <path>`, so the
// helper's Accessibility grant applies and the process is neither Electron's child nor the Computer Use daemon), and
// a session that admits the sensor's first line only when it carries the token. Stopping asks the sensor to quit,
// closes the socket and removes the directory within 500 ms whatever the sensor does.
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

/** How long the sensor has to connect and say hello after it was started. */
export const SENSOR_HELLO_TIMEOUT_MS = 10_000;
/** How long Main waits for the sensor's answer to a command. */
export const SENSOR_REQUEST_TIMEOUT_MS = 1_000;
/** REQ-SENS-01: the sensor is gone this long after it was told to stop. */
export const SENSOR_STOP_BUDGET_MS = 500;
/** The longest line either side reads (ComputerUseHost `ProactivityLineBuffer` reads the same). */
export const SENSOR_MAX_LINE_BYTES = 64 * 1024;

/** One line-oriented connection: what a socket is to the session, and what a test fakes. */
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
  /** The focus moved to another element, before its value is read (optional for a sensor that never says it). */
  focusMoved?(message: Extract<SensorToMain, { type: "focus_moved" }>): void;
  /** The tracked window's frame changed (optional: only lanes R and T track a window). */
  windowGeometry?(message: Extract<SensorToMain, { type: "window_geometry" }>): void;
  closed(): void;
}

type Answer = Extract<
  SensorToMain,
  { type: "paste_result" | "restore_result" | "copy_result" | "focus" }
>;

/** The admitted conversation with one sensor: requests by id, answers matched back, the rest as events. */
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

  /** Sends a command that answers by `requestId`; null when no answer came in time or the sensor went away. */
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

/** What stands for a focus line that failed its schema: no content, privacy unknown. */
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

/** A socket as a `SensorLink`, cutting newline-delimited lines and refusing oversized ones. */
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

/** Starts the sensor app; the default goes through LaunchServices with `open`. */
export type LaunchSensor = (args: {
  helperApp: string;
  socketPath: string;
  token: string;
}) => Promise<void>;

export interface SensorProcessOptions {
  clock: MainClock;
  /** The standalone Computer Use helper app (`CommaComputerUseDaemon --prepare-app`). */
  prepareHelperApp: () => Promise<string>;
  launch: LaunchSensor;
  /** Where the private socket directory goes; short, as Unix socket paths are. */
  socketParent: string;
  events: SensorEvents;
  onFailure: (reason: "launch_failed" | "hello_timeout") => void;
}

/** A listening private socket: where it is and how to take it down (server closed, socket and directory removed). */
export interface SensorListener {
  socketPath: string;
  close(): Promise<void>;
}
export type OpenSensorListener = (
  parent: string,
  onConnection: (link: SensorLink) => void
) => Promise<SensorListener>;

/** A 0700 directory from `mkdtemp` under `parent` holding one Unix socket `s`. */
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

/** One running sensor: its socket server, the launch, and the admitted session. */
export class SensorProcess {
  readonly #options: SensorProcessOptions;
  readonly #openListener: OpenSensorListener;
  #listener: SensorListener | undefined;
  #session: SensorSession | undefined;
  #cancelHello: (() => void) | undefined;
  #stopped = false;
  /** This start ended in failure: a sensor that says hello later is shut down, never admitted. */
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

  /** This start failed for good: the outcome is final, and a sensor that connects later is turned away. */
  #fail(reason: "launch_failed" | "hello_timeout") {
    if (this.#stopped || this.#failed) return;
    this.#failed = true;
    this.#cancelHello?.();
    this.#session?.close();
    this.#session = undefined;
    this.#options.onFailure(reason);
  }

  /** Tells the sensor to quit and tears everything down; settles within `SENSOR_STOP_BUDGET_MS`. */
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

/** `open -n -g <helper> --env COMMA_PROACTIVITY_SENSOR_TOKEN=… --args --proactivity-sensor --socket <path>`. */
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
