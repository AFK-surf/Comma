import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { rmSync } from "node:fs";
import { chmod, mkdir, rename, rm, writeFile } from "node:fs/promises";
import { createServer, type Server, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, normalize, resolve as resolvePath } from "node:path";
import { realMainClock, type MainClock } from "./clock";
import type {
  PointToAskDriveCommand,
  PointToAskDriveOptions,
  PointToAskDriveResult,
} from "./point-to-ask";

export const POINT_TO_ASK_BRIDGE_PAIRING_FILENAME = "point-to-ask-bridge.json";
export const POINT_TO_ASK_BRIDGE_SOCKET_FILENAME = "point-to-ask.sock";
export const POINT_TO_ASK_BRIDGE_MAX_LINE_BYTES = 64 * 1024;
const UNIX_SOCKET_PATH_MAX_BYTES = 103;
const DEFAULT_REQUEST_TIMEOUT_MS = 12_000;

export type PointToAskBridgePairing = {
  socketPath: string;
  token: string;
  pid: number;
};

export type PointToAskBridgeOptions = {
  runtimeRoot: string;
  controller: {
    drive(
      command: PointToAskDriveCommand,
      options?: PointToAskDriveOptions
    ): Promise<PointToAskDriveResult>;
  };
  clock?: Pick<MainClock, "now" | "setTimer"> | undefined;
  createServer?: ((listener: (socket: Socket) => void) => Server) | undefined;
  logger?:
    | { warn(message: string, context?: Record<string, unknown>): void }
    | undefined;
  requestTimeoutMs?: number | undefined;
};

export function pointToAskBridgePairingPath(runtimeRoot: string): string {
  return join(runtimeRoot, "computer-use", POINT_TO_ASK_BRIDGE_PAIRING_FILENAME);
}

export function pointToAskBridgeSocketPath(
  runtimeRoot: string,
  tempRoot = normalize(tmpdir())
): string {
  const preferred = join(
    runtimeRoot,
    "computer-use",
    POINT_TO_ASK_BRIDGE_SOCKET_FILENAME
  );
  if (Buffer.byteLength(preferred) <= UNIX_SOCKET_PATH_MAX_BYTES) {
    return preferred;
  }
  const digest = createHash("sha256")
    .update(normalize(resolvePath(runtimeRoot)))
    .digest("hex")
    .slice(0, 16);
  const candidate = join(tempRoot, "comma-pta", `${digest}.sock`);
  if (Buffer.byteLength(candidate) <= UNIX_SOCKET_PATH_MAX_BYTES) {
    return candidate;
  }
  const tempDigest = createHash("sha256").update(tempRoot).digest("hex").slice(0, 12);
  return join("/tmp", `comma-pta-${tempDigest}`, `${digest}.sock`);
}

function tokensEqual(expected: string, actual: unknown): boolean {
  if (typeof actual !== "string" || !actual) return false;
  const expectedBuf = Buffer.from(expected, "utf8");
  const actualBuf = Buffer.from(actual, "utf8");
  if (expectedBuf.length !== actualBuf.length) return false;
  return timingSafeEqual(expectedBuf, actualBuf);
}

function finiteNumber(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function optionalPositiveInt(
  value: unknown
): { ok: true; value: number | undefined } | { ok: false } {
  if (value === undefined || value === null) return { ok: true, value: undefined };
  if (typeof value === "number" && Number.isInteger(value) && value > 0) {
    return { ok: true, value };
  }
  return { ok: false };
}

function parseDriveCommand(
  raw: Record<string, unknown>
):
  | { ok: true; command: PointToAskDriveCommand }
  | { ok: false; error: string; message: string } {
  const op = typeof raw.op === "string" ? raw.op.trim() : "";
  const parsedWindowId = optionalPositiveInt(raw.expectedWindowId);
  if (!parsedWindowId.ok) {
    return {
      ok: false,
      error: "invalid_argument",
      message: "expectedWindowId must be a positive integer when provided.",
    };
  }
  const expectedWindowId = parsedWindowId.value;
  switch (op) {
    case "state":
      return { ok: true, command: { op: "state" } };
    case "open":
      return { ok: true, command: { op: "open" } };
    case "cancel":
      return { ok: true, command: { op: "cancel" } };
    case "hover": {
      const x = finiteNumber(raw.x);
      const y = finiteNumber(raw.y);
      if (x === undefined || y === undefined) {
        return {
          ok: false,
          error: "invalid_argument",
          message: "hover requires finite numeric x and y.",
        };
      }
      return {
        ok: true,
        command: {
          op: "hover",
          x,
          y,
          ...(expectedWindowId !== undefined ? { expectedWindowId } : {}),
        },
      };
    }
    case "select": {
      const hasX = raw.x !== undefined && raw.x !== null;
      const hasY = raw.y !== undefined && raw.y !== null;
      if (!hasX && !hasY) {
        return {
          ok: true,
          command: {
            op: "select",
            ...(expectedWindowId !== undefined ? { expectedWindowId } : {}),
          },
        };
      }
      const x = finiteNumber(raw.x);
      const y = finiteNumber(raw.y);
      if (x === undefined || y === undefined) {
        return {
          ok: false,
          error: "invalid_argument",
          message: "select requires finite numeric x and y when provided.",
        };
      }
      return {
        ok: true,
        command: {
          op: "select",
          x,
          y,
          ...(expectedWindowId !== undefined ? { expectedWindowId } : {}),
        },
      };
    }
    case "select_region": {
      const x = finiteNumber(raw.x);
      const y = finiteNumber(raw.y);
      const w = finiteNumber(raw.w);
      const h = finiteNumber(raw.h);
      if (
        x === undefined ||
        y === undefined ||
        w === undefined ||
        h === undefined ||
        w <= 0 ||
        h <= 0
      ) {
        return {
          ok: false,
          error: "invalid_argument",
          message: "select_region requires finite x, y and positive w, h.",
        };
      }
      return {
        ok: true,
        command: {
          op: "select_region",
          x,
          y,
          w,
          h,
          ...(expectedWindowId !== undefined ? { expectedWindowId } : {}),
        },
      };
    }
    case "submit": {
      const text = typeof raw.text === "string" ? raw.text : "";
      if (!text.trim()) {
        return {
          ok: false,
          error: "invalid_argument",
          message: "submit requires non-empty text.",
        };
      }
      return { ok: true, command: { op: "submit", text } };
    }
    default:
      return {
        ok: false,
        error: "invalid_op",
        message: `Unsupported Point to Ask op: ${JSON.stringify(op)}`,
      };
  }
}

export class PointToAskBridge {
  readonly #runtimeRoot: string;
  readonly #pairingPath: string;
  readonly #socketPath: string;
  readonly #controller: PointToAskBridgeOptions["controller"];
  readonly #clock: Pick<MainClock, "now" | "setTimer">;
  readonly #createServer: (listener: (socket: Socket) => void) => Server;
  readonly #logger: PointToAskBridgeOptions["logger"];
  readonly #requestTimeoutMs: number;

  #server: Server | undefined;
  #token = "";
  #sockets = new Set<Socket>();
  #readTimers = new Set<() => void>();
  #pendingAborts = new Set<AbortController>();
  #desiredEnabled = false;
  #disposed = false;
  #lifecycleTail: Promise<void> = Promise.resolve();
  #requestQueue: Promise<void> = Promise.resolve();

  constructor(options: PointToAskBridgeOptions) {
    this.#runtimeRoot = options.runtimeRoot;
    this.#pairingPath = pointToAskBridgePairingPath(this.#runtimeRoot);
    this.#socketPath = pointToAskBridgeSocketPath(this.#runtimeRoot);
    this.#controller = options.controller;
    this.#clock = options.clock ?? realMainClock;
    this.#createServer = options.createServer ?? ((listener) => createServer(listener));
    this.#logger = options.logger;
    this.#requestTimeoutMs = options.requestTimeoutMs ?? DEFAULT_REQUEST_TIMEOUT_MS;
  }

  get pairingPath(): string {
    return this.#pairingPath;
  }

  get socketPath(): string {
    return this.#socketPath;
  }

  get active(): boolean {
    return this.#server !== undefined;
  }

  sync(enabled: boolean): Promise<void> {
    if (this.#disposed) return this.#lifecycleTail;
    this.#desiredEnabled = enabled;
    if (!enabled) {
      this.#removePairingFileSync();
    }
    this.#lifecycleTail = this.#lifecycleTail
      .then(() => (enabled ? this.#start() : this.#stop()))
      .catch((error: unknown) => {
        this.#logger?.warn("Point to Ask bridge lifecycle sync failed.", {
          enabled,
          error: error instanceof Error ? error.message : String(error),
        });
      });
    return this.#lifecycleTail;
  }

  dispose(): Promise<void> {
    this.#disposed = true;
    this.#desiredEnabled = false;
    this.#removePairingFileSync();
    this.#lifecycleTail = this.#lifecycleTail
      .then(() => this.#stop())
      .catch(() => undefined);
    return this.#lifecycleTail;
  }

  #removePairingFileSync() {
    try {
      rmSync(this.#pairingPath, { force: true });
    } catch {
      // Ignore cleanup failures during teardown.
    }
  }

  async #start(): Promise<void> {
    if (this.#disposed || !this.#desiredEnabled) {
      await this.#stop();
      return;
    }
    if (this.#server) return;

    const pairingDir = dirname(this.#pairingPath);
    const socketDir = dirname(this.#socketPath);
    await mkdir(pairingDir, { recursive: true, mode: 0o700 });
    if (socketDir !== pairingDir) {
      await mkdir(socketDir, { recursive: true, mode: 0o700 });
    }
    await rm(this.#socketPath, { force: true });

    const token = randomBytes(32).toString("hex");
    const server = this.#createServer((socket) => {
      this.#handleConnection(socket);
    });
    server.on("error", (error) => {
      this.#logger?.warn("Point to Ask bridge server error.", {
        error: error.message,
      });
    });

    await new Promise<void>((resolve, reject) => {
      const onError = (error: Error) => {
        server.off("listening", onListening);
        reject(error);
      };
      const onListening = () => {
        server.off("error", onError);
        resolve();
      };
      server.once("error", onError);
      server.once("listening", onListening);
      server.listen(this.#socketPath);
    });

    // Track server immediately after listen succeeds so chmod/pairing failures always close it.
    this.#server = server;
    this.#token = token;
    try {
      await chmod(this.#socketPath, 0o600);
    } catch (error) {
      await this.#stop();
      throw error;
    }

    if (this.#disposed || !this.#desiredEnabled) {
      await this.#stop();
      return;
    }

    const tmpPath = `${this.#pairingPath}.tmp.${process.pid}.${randomBytes(4).toString("hex")}`;
    const pairing: PointToAskBridgePairing = {
      socketPath: this.#socketPath,
      token,
      pid: process.pid,
    };
    const payload = `${JSON.stringify(pairing)}\n`;
    try {
      await writeFile(tmpPath, payload, { mode: 0o600 });
      await chmod(tmpPath, 0o600);
      if (this.#disposed || !this.#desiredEnabled) {
        await rm(tmpPath, { force: true });
        await this.#stop();
        return;
      }
      await rename(tmpPath, this.#pairingPath);
    } catch (error) {
      await rm(tmpPath, { force: true }).catch(() => undefined);
      await this.#stop();
      throw error;
    }
  }

  async #stop(): Promise<void> {
    this.#removePairingFileSync();
    const server = this.#server;
    this.#server = undefined;
    this.#token = "";
    for (const cancelRead of this.#readTimers) {
      cancelRead();
    }
    this.#readTimers.clear();
    for (const abort of this.#pendingAborts) {
      abort.abort();
    }
    this.#pendingAborts.clear();
    for (const socket of this.#sockets) {
      socket.destroy();
    }
    this.#sockets.clear();
    if (server) {
      await new Promise<void>((resolve) => {
        server.close(() => resolve());
      });
    }
    try {
      rmSync(this.#socketPath, { force: true });
    } catch {
      // Ignore cleanup failures.
    }
  }

  #handleConnection(socket: Socket) {
    this.#sockets.add(socket);
    let buffer: Buffer = Buffer.alloc(0);
    let handled = false;
    let responded = false;
    const requestAbort = new AbortController();
    this.#pendingAborts.add(requestAbort);
    let cancelReadTimer: (() => void) | undefined;
    const clearReadTimer = () => {
      if (!cancelReadTimer) return;
      const cancel = cancelReadTimer;
      cancelReadTimer = undefined;
      this.#readTimers.delete(cancel);
      cancel();
    };

    const respond = (payload: Record<string, unknown>) => {
      clearReadTimer();
      responded = true;
      this.#pendingAborts.delete(requestAbort);
      if (socket.destroyed) return;
      try {
        socket.end(`${JSON.stringify(payload)}\n`);
      } catch {
        socket.destroy();
      }
    };

    const readTimer = this.#clock.setTimer(this.#requestTimeoutMs, () => {
      cancelReadTimer = undefined;
      this.#readTimers.delete(readTimer);
      if (handled) return;
      handled = true;
      requestAbort.abort();
      this.#pendingAborts.delete(requestAbort);
      respond({
        ok: false,
        error: "timeout",
        message: "Point to Ask bridge request timed out while reading.",
      });
      socket.destroy();
    });
    cancelReadTimer = readTimer;
    this.#readTimers.add(readTimer);

    const processLine = (line: string) => {
      if (handled) return;
      handled = true;
      clearReadTimer();
      let parsed: unknown;
      try {
        parsed = JSON.parse(line);
      } catch {
        respond({
          ok: false,
          error: "invalid_json",
          message: "Request must be valid JSON.",
        });
        return;
      }
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
        respond({
          ok: false,
          error: "invalid_request",
          message: "Request must be a JSON object.",
        });
        return;
      }
      const record = parsed as Record<string, unknown>;
      if (!this.#token || !tokensEqual(this.#token, record.token)) {
        respond({
          ok: false,
          error: "unauthorized",
          message: "Invalid bridge token.",
        });
        return;
      }
      const command = parseDriveCommand(record);
      if (!command.ok) {
        respond(command);
        return;
      }
      this.#enqueueDrive(command.command, requestAbort).then(
        (result) => respond(result),
        (error: unknown) =>
          respond({
            ok: false,
            error: "internal_error",
            message: error instanceof Error ? error.message : String(error),
          })
      );
    };

    socket.on("data", (chunk: Buffer) => {
      if (handled) return;
      if (buffer.length + chunk.length > POINT_TO_ASK_BRIDGE_MAX_LINE_BYTES) {
        const newlineInChunk = chunk.indexOf(0x0a);
        if (
          newlineInChunk < 0 ||
          buffer.length + newlineInChunk > POINT_TO_ASK_BRIDGE_MAX_LINE_BYTES
        ) {
          handled = true;
          clearReadTimer();
          requestAbort.abort();
          this.#pendingAborts.delete(requestAbort);
          socket.destroy();
          return;
        }
      }
      buffer = buffer.length === 0 ? chunk : Buffer.concat([buffer, chunk]);
      const newline = buffer.indexOf(0x0a);
      if (newline >= 0) {
        const line = buffer.subarray(0, newline).toString("utf8").trim();
        processLine(line);
      }
    });

    socket.on("end", () => {
      clearReadTimer();
      if (!handled && buffer.length > 0) {
        const line = buffer.toString("utf8").trim();
        if (line) processLine(line);
      }
    });

    socket.on("error", () => {
      clearReadTimer();
      if (!responded) requestAbort.abort();
      this.#pendingAborts.delete(requestAbort);
      socket.destroy();
    });

    socket.on("close", () => {
      clearReadTimer();
      if (!responded) requestAbort.abort();
      this.#pendingAborts.delete(requestAbort);
      this.#sockets.delete(socket);
    });
  }

  #enqueueDrive(
    command: PointToAskDriveCommand,
    requestAbort: AbortController
  ): Promise<PointToAskDriveResult> {
    return new Promise<PointToAskDriveResult>((resolve) => {
      let settled = false;
      let dispatched = false;
      let releaseTurn: (() => void) | undefined;

      const finish = (result: PointToAskDriveResult) => {
        if (settled) return;
        settled = true;
        cancelTimer();
        requestAbort.signal.removeEventListener("abort", onAbort);
        releaseTurn?.();
        releaseTurn = undefined;
        resolve(result);
      };

      const onAbort = () => {
        finish({
          ok: false,
          error: "cancelled",
          message: "Point to Ask bridge request was cancelled.",
        });
      };

      // Start timeout budget immediately at enqueue time so queued wait counts toward timeout.
      const onTimeout = () => {
        if (settled) return;
        if (dispatched) {
          finish({
            ok: false,
            error: "timeout_in_flight",
            message: "Point to Ask bridge request timed out after message dispatch.",
          });
          return;
        }
        requestAbort.signal.removeEventListener("abort", onAbort);
        requestAbort.abort();
        finish({
          ok: false,
          error: "timeout",
          message: "Point to Ask bridge request timed out.",
        });
      };

      if (requestAbort.signal.aborted) {
        settled = true;
        resolve({
          ok: false,
          error: "cancelled",
          message: "Point to Ask bridge request was cancelled before execution.",
        });
        return;
      }

      const deadline = this.#clock.now() + this.#requestTimeoutMs;
      const cancelTimer = this.#clock.setTimer(this.#requestTimeoutMs, onTimeout);
      requestAbort.signal.addEventListener("abort", onAbort, { once: true });

      this.#requestQueue = this.#requestQueue.then(
        () =>
          new Promise<void>((resolveTurn) => {
            if (settled || requestAbort.signal.aborted) {
              resolveTurn();
              return;
            }
            if (this.#clock.now() >= deadline) {
              onTimeout();
              resolveTurn();
              return;
            }
            releaseTurn = resolveTurn;
            void this.#controller
              .drive(command, {
                signal: requestAbort.signal,
                onDispatched: () => {
                  dispatched = true;
                },
              })
              .then(
                (result) => finish(result),
                (error: unknown) =>
                  finish({
                    ok: false,
                    error: "internal_error",
                    message: error instanceof Error ? error.message : String(error),
                  })
              );
          })
      );
    });
  }
}
