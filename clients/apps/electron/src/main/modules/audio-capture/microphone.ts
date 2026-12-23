import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import type { Readable, Writable } from "node:stream";
import {
  audioCaptureMicrophonesSchema,
  type AudioCaptureMicrophones,
} from "@comma/native-bridge";
import { realMainClock, type MainClock } from "../../clock";

/**
 * Microphone intake for Main.
 *
 * Main has no Web Audio, so the microphone is read by a tiny single-shot native
 * helper (`MicCaptureHost`, using direct CoreAudio input or AVAudioEngine with
 * voice processing) that streams raw Int16 mono PCM on stdout and JSON events on
 * stderr. This module owns the process; the capture service only sees Float32
 * frames and typed restart requests.
 */
export interface MicrophoneSession {
  stop(): Promise<void>;
}

export interface MicrophoneStartInput {
  deviceId?: string;
  forceDirect?: boolean;
  onError: (error: Error) => void;
  onFrames: (frames: Float32Array) => void;
  sampleRate: number;
  signal?: AbortSignal;
}

export interface MicrophoneCapture {
  available(): boolean;
  devices(): Promise<AudioCaptureMicrophones>;
  start(input: MicrophoneStartInput): Promise<MicrophoneSession>;
}

export interface MicrophoneHostProcess {
  readonly exitCode: number | null;
  readonly killed: boolean;
  readonly stderr: Readable | null;
  readonly stdin: Writable | null;
  readonly stdout: Readable | null;
  kill(signal?: NodeJS.Signals): boolean;
  on(event: "exit", listener: (code: number | null) => void): unknown;
  on(event: "error", listener: (error: Error) => void): unknown;
  once(event: "exit", listener: (code: number | null) => void): unknown;
}

export type SpawnMicrophoneHost = (
  executablePath: string,
  args: string[]
) => MicrophoneHostProcess;

const READY_TIMEOUT_MS = 8_000;
const RESTART_DRAIN_MS = 100;
const STOP_GRACE_MS = 1_500;
const EXIT_MICROPHONE_DENIED = 3;
const EXIT_VOICE_PROCESSING_SILENT = 4;
const EXIT_AUDIO_QUEUE_STOPPED = 5;

export class MicrophoneDeniedError extends Error {
  constructor() {
    super("Microphone access was denied by macOS.");
    this.name = "MicrophoneDeniedError";
  }
}

export class MicrophoneStartAbortedError extends Error {
  constructor() {
    super("Microphone start was cancelled.");
    this.name = "MicrophoneStartAbortedError";
  }
}

export type MicrophoneRestartMode = "direct" | "reopen";

export class MicrophoneRestartError extends Error {
  readonly mode: MicrophoneRestartMode;
  constructor(mode: MicrophoneRestartMode, message: string) {
    super(message);
    this.name = "MicrophoneRestartError";
    this.mode = mode;
  }
}

class MicrophoneReadyTimeoutError extends Error {
  readonly retryable: boolean;
  constructor(retryable = true) {
    super("The microphone helper did not become ready in time.");
    this.name = "MicrophoneReadyTimeoutError";
    this.retryable = retryable;
  }
}

class MicrophonePrematureSignalExitError extends Error {
  readonly retryable: boolean;
  constructor(retryable = true) {
    super("The microphone helper exited before it was ready (code null).");
    this.name = "MicrophonePrematureSignalExitError";
    this.retryable = retryable;
  }
}

export class HelperMicrophoneCapture implements MicrophoneCapture {
  readonly #clock: MainClock;
  readonly #executablePath: string;
  readonly #spawn: SpawnMicrophoneHost;
  readonly #readyTimeoutMs: number;
  readonly #stopGraceMs: number;

  constructor({
    clock = realMainClock,
    executablePath,
    readyTimeoutMs = READY_TIMEOUT_MS,
    stopGraceMs = STOP_GRACE_MS,
    spawn: spawnImpl = defaultSpawnMicrophoneHost,
  }: {
    /** Main's clock: the ready, enumeration and stop deadlines. */
    clock?: MainClock;
    executablePath: string;
    readyTimeoutMs?: number;
    stopGraceMs?: number;
    spawn?: SpawnMicrophoneHost;
  }) {
    this.#clock = clock;
    this.#executablePath = executablePath;
    this.#readyTimeoutMs = readyTimeoutMs;
    this.#stopGraceMs = stopGraceMs;
    this.#spawn = spawnImpl;
  }

  available() {
    return existsSync(this.#executablePath);
  }

  /** One bounded enumeration per menu open; never starts an audio engine. */
  devices(): Promise<AudioCaptureMicrophones> {
    const child = this.#spawn(this.#executablePath, ["--list-devices"]);
    return new Promise((resolve, reject) => {
      let bytes = Buffer.alloc(0);
      const cancelTimeout = this.#clock.setTimer(this.#readyTimeoutMs, () => {
        child.kill("SIGKILL");
        reject(new Error("Microphone enumeration timed out."));
      });
      child.stdout?.on("data", (chunk: Buffer) => {
        bytes = Buffer.concat([bytes, chunk]);
        if (bytes.length > 128 * 2048) {
          cancelTimeout();
          child.kill("SIGKILL");
          reject(new Error("Microphone list exceeded its size limit."));
        }
      });
      child.on("error", (error) => {
        cancelTimeout();
        reject(error);
      });
      child.on("exit", (code) => {
        cancelTimeout();
        try {
          if (code !== 0) throw new Error("Microphone enumeration failed.");
          resolve(
            audioCaptureMicrophonesSchema.parse(JSON.parse(bytes.toString("utf8")))
          );
        } catch (error) {
          reject(error);
        }
      });
    });
  }

  async start(input: MicrophoneStartInput): Promise<MicrophoneSession> {
    if (input.signal?.aborted) {
      throw new MicrophoneStartAbortedError();
    }
    const readMonotonicMs = () => this.#clock.monotonicNowMs?.() ?? this.#clock.now();
    const startedAtMs = readMonotonicMs();
    if (input.forceDirect) {
      return await this.#startOnce(input, {
        fullTimeoutMs: this.#readyTimeoutMs,
        readMonotonicMs,
        startedAtMs,
        timeoutMs: this.#readyTimeoutMs,
        voiceProcessing: false,
      });
    }
    const firstTimeoutMs =
      this.#readyTimeoutMs > 1
        ? Math.floor(this.#readyTimeoutMs / 2)
        : this.#readyTimeoutMs;
    try {
      return await this.#startOnce(input, {
        fullTimeoutMs: this.#readyTimeoutMs,
        readMonotonicMs,
        startedAtMs,
        timeoutMs: firstTimeoutMs,
        voiceProcessing: true,
      });
    } catch (error) {
      if (!isRetryableStartupError(error) || input.signal?.aborted) {
        throw error;
      }
      const elapsedMs = Math.max(0, readMonotonicMs() - startedAtMs);
      const remainingMs = Math.min(
        this.#readyTimeoutMs,
        this.#readyTimeoutMs - elapsedMs
      );
      if (remainingMs <= 0) {
        throw error;
      }
      return await this.#startOnce(input, {
        fullTimeoutMs: this.#readyTimeoutMs,
        readMonotonicMs,
        startedAtMs,
        timeoutMs: remainingMs,
        voiceProcessing: false,
      });
    }
  }

  #startOnce(
    input: MicrophoneStartInput,
    options: {
      fullTimeoutMs: number;
      readMonotonicMs: () => number;
      startedAtMs: number;
      timeoutMs: number;
      voiceProcessing: boolean;
    }
  ): Promise<MicrophoneSession> {
    if (input.signal?.aborted) {
      return Promise.reject(new MicrophoneStartAbortedError());
    }
    const args = [
      "--sample-rate",
      String(Math.round(input.sampleRate)),
      ...(input.deviceId ? ["--device", input.deviceId] : []),
      ...(options.voiceProcessing ? [] : ["--no-voice-processing"]),
    ];
    const child = this.#spawn(this.#executablePath, args);
    const decoder = new Int16FrameDecoder(input.onFrames);
    let ready = false;
    let settled = false;
    let stopping = false;
    let exited = false;
    let stdoutEnded = !child.stdout;
    let postReadyErrorReported = false;
    let pendingRestartError: MicrophoneRestartError | undefined;
    let cancelRestartDrain: (() => void) | undefined;
    let alreadyDirectInput = !options.voiceProcessing;
    let stopTask: Promise<void> | undefined;

    const onStdoutData = (chunk: Buffer) => {
      if (stopping) return;
      decoder.push(chunk);
    };

    const flushPendingRestartError = () => {
      if (stopping || !pendingRestartError) return;
      const deferred = pendingRestartError;
      pendingRestartError = undefined;
      cancelRestartDrain?.();
      cancelRestartDrain = undefined;
      input.onError(deferred);
    };

    const onStdoutEnded = () => {
      if (stdoutEnded) return;
      stdoutEnded = true;
      flushPendingRestartError();
    };

    const reportPostReadyError = (error: Error) => {
      if (stopping || postReadyErrorReported) return;
      postReadyErrorReported = true;
      if (error instanceof MicrophoneRestartError && !stdoutEnded && child.stdout) {
        // Let already-written tail PCM drain from stdout before Main starts the
        // next helper, bounded so a wedged child can never stall recovery.
        pendingRestartError = error;
        cancelRestartDrain = this.#clock.setTimer(RESTART_DRAIN_MS, () => {
          cancelRestartDrain = undefined;
          flushPendingRestartError();
        });
        return;
      }
      input.onError(error);
    };

    return new Promise<MicrophoneSession>((resolve, reject) => {
      const stop = () =>
        (stopTask ??= new Promise<void>((done) => {
          stopping = true;
          pendingRestartError = undefined;
          cancelRestartDrain?.();
          cancelRestartDrain = undefined;
          if (exited || child.exitCode !== null) {
            done();
            return;
          }
          // A helper that ignores its stop must still die while a test clock stands still.
          const cancelForce = realMainClock.setTimer(this.#stopGraceMs, () => {
            // A sent signal is not an observed exit.
            if (!exited) child.kill("SIGKILL");
          });
          child.once("exit", () => {
            cancelForce();
            done();
          });
          // EOF on stdin is the helper's stop signal; SIGTERM is the backstop.
          try {
            child.stdin?.end();
          } catch {
            /* the pipe is already gone */
          }
          try {
            child.kill("SIGTERM");
          } catch {
            /* already exited */
          }
        }));

      const onAbort = () => {
        if (ready || settled) return;
        void stop();
        settleReject(new MicrophoneStartAbortedError());
      };

      const cleanupStartup = () => {
        cancelTimeout();
        input.signal?.removeEventListener("abort", onAbort);
      };

      const settleResolve = (session: MicrophoneSession) => {
        if (settled) return;
        settled = true;
        cleanupStartup();
        resolve(session);
      };

      const settleReject = (error: Error) => {
        if (settled) return;
        settled = true;
        cleanupStartup();
        reject(error);
      };

      const onTimeout = () => {
        if (ready || settled) return;
        void stop();
        settleReject(new MicrophoneReadyTimeoutError(!alreadyDirectInput));
      };

      let cancelTimeout = this.#clock.setTimer(options.timeoutMs, onTimeout);

      input.signal?.addEventListener("abort", onAbort, { once: true });

      let stderrBuffer = "";
      child.stderr?.on("data", (chunk: Buffer | string) => {
        stderrBuffer += chunk.toString();
        let newline = stderrBuffer.indexOf("\n");
        while (newline !== -1) {
          const line = stderrBuffer.slice(0, newline).trim();
          stderrBuffer = stderrBuffer.slice(newline + 1);
          newline = stderrBuffer.indexOf("\n");
          if (!line) continue;
          const event = parseHostEvent(line);
          if (!event) continue;
          if (
            event.event === "starting" &&
            event.voiceProcessing === false &&
            !ready &&
            !settled &&
            !alreadyDirectInput
          ) {
            alreadyDirectInput = true;
            cancelTimeout();
            const elapsedMs = Math.max(
              0,
              options.readMonotonicMs() - options.startedAtMs
            );
            const remainingFullMs = Math.max(0, options.fullTimeoutMs - elapsedMs);
            if (remainingFullMs === 0) {
              onTimeout();
            } else {
              cancelTimeout = this.#clock.setTimer(remainingFullMs, onTimeout);
            }
          } else if (event.event === "ready" && !ready && !stopping) {
            ready = true;
            // Attach stdout only once ready so pre-ready frames can never leak
            // and the first PCM chunk stays buffered in the pipe until ready.
            if (child.stdout) {
              if (child.stdout.readableEnded) {
                stdoutEnded = true;
              } else {
                child.stdout.once("end", onStdoutEnded);
                child.stdout.once("close", onStdoutEnded);
              }
              child.stdout.on("data", onStdoutData);
            }
            settleResolve({ stop: () => stop() });
          } else if (event.event === "error") {
            if (!ready) {
              const error =
                event.message === "microphone_denied"
                  ? new MicrophoneDeniedError()
                  : new Error(event.message || "The microphone helper failed.");
              void stop();
              settleReject(error);
            } else {
              reportPostReadyError(classifyPostReadyError(event.message, undefined));
            }
          }
        }
      });

      child.on("error", (error) => {
        if (!ready) settleReject(error);
        else reportPostReadyError(error);
      });

      child.on("exit", (code) => {
        exited = true;
        if (!ready) {
          settleReject(
            input.signal?.aborted
              ? new MicrophoneStartAbortedError()
              : code === EXIT_MICROPHONE_DENIED
                ? new MicrophoneDeniedError()
                : code === null
                  ? new MicrophonePrematureSignalExitError(!alreadyDirectInput)
                  : new Error(
                      `The microphone helper exited before it was ready (code ${code}).`
                    )
          );
        } else if (code !== 0) {
          reportPostReadyError(classifyPostReadyError(undefined, code));
        }
      });
    });
  }
}

function classifyPostReadyError(
  message: string | undefined,
  code: number | null | undefined
): Error {
  if (message === "microphone_denied" || code === EXIT_MICROPHONE_DENIED) {
    return new MicrophoneDeniedError();
  }
  if (message === "voice_processing_silent" || code === EXIT_VOICE_PROCESSING_SILENT) {
    return new MicrophoneRestartError("direct", "Voice processing produced silence.");
  }
  if (
    message === "audio_queue_stopped" ||
    message?.startsWith("audio_queue_enqueue_failed") ||
    code === EXIT_AUDIO_QUEUE_STOPPED
  ) {
    return new MicrophoneRestartError("reopen", message || "Microphone input stopped.");
  }
  return new Error(
    message || `The microphone helper exited unexpectedly (code ${code}).`
  );
}

function isRetryableStartupError(error: unknown): boolean {
  return (
    (error instanceof MicrophoneReadyTimeoutError ||
      error instanceof MicrophonePrematureSignalExitError) &&
    error.retryable
  );
}

/** Turns arbitrary byte chunks into whole Int16 samples scaled to [-1, 1]. */
export class Int16FrameDecoder {
  readonly #onFrames: (frames: Float32Array) => void;
  #carry: Buffer | null = null;

  constructor(onFrames: (frames: Float32Array) => void) {
    this.#onFrames = onFrames;
  }

  push(chunk: Buffer) {
    let bytes = this.#carry ? Buffer.concat([this.#carry, chunk]) : chunk;
    const usable = bytes.length - (bytes.length % 2);
    this.#carry = usable < bytes.length ? bytes.subarray(usable) : null;
    if (usable === 0) return;
    bytes = bytes.subarray(0, usable);
    const frames = new Float32Array(usable / 2);
    for (let i = 0; i < frames.length; i += 1) {
      frames[i] = bytes.readInt16LE(i * 2) / 0x8000;
    }
    this.#onFrames(frames);
  }
}

function parseHostEvent(
  line: string
): { event: string; message?: string; voiceProcessing?: boolean } | null {
  try {
    const parsed: unknown = JSON.parse(line);
    if (
      typeof parsed === "object" &&
      parsed !== null &&
      typeof (parsed as { event?: unknown }).event === "string"
    ) {
      const message = (parsed as { message?: unknown }).message;
      const voiceProcessing = (parsed as { voiceProcessing?: unknown }).voiceProcessing;
      return {
        event: (parsed as { event: string }).event,
        ...(typeof message === "string" ? { message } : {}),
        ...(typeof voiceProcessing === "boolean" ? { voiceProcessing } : {}),
      };
    }
  } catch {
    /* not JSON; ignore */
  }
  return null;
}

function defaultSpawnMicrophoneHost(executablePath: string, args: string[]) {
  return spawn(executablePath, args, {
    stdio: ["pipe", "pipe", "pipe"],
  }) as unknown as MicrophoneHostProcess;
}
