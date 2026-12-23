import { EventEmitter } from "node:events";
import { PassThrough } from "node:stream";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { settle } from "@comma/test-utils/settle";

import {
  HelperMicrophoneCapture,
  Int16FrameDecoder,
  MicrophoneDeniedError,
  MicrophoneRestartError,
  MicrophoneStartAbortedError,
  type MicrophoneHostProcess,
} from "../modules/audio-capture/microphone";
import { mixMono } from "../modules/audio-capture/mix";

// The file's timers run on the test's clock: a test moves it.
beforeEach(() => {
  vi.useFakeTimers();
});

class FakeHost extends EventEmitter implements MicrophoneHostProcess {
  exitCode: number | null = null;
  killed = false;
  stderr = new PassThrough();
  stdin = new PassThrough();
  stdout = new PassThrough();
  signals: string[] = [];

  get stdinEnded() {
    return this.stdin.writableEnded;
  }

  kill(signal?: NodeJS.Signals) {
    this.signals.push(signal ?? "SIGTERM");
    this.killed = true;
    return true;
  }

  ready(sampleRate = 48_000) {
    this.stderr.write(`${JSON.stringify({ event: "ready", sampleRate })}\n`);
  }

  exit(code: number) {
    this.exitCode = code;
    this.emit("exit", code);
  }
}

function int16Bytes(values: number[]) {
  const buffer = Buffer.alloc(values.length * 2);
  values.forEach((value, index) => buffer.writeInt16LE(value, index * 2));
  return buffer;
}

describe("Int16FrameDecoder", () => {
  it("scales whole samples and carries a trailing odd byte to the next chunk", () => {
    const frames: Float32Array[] = [];
    const decoder = new Int16FrameDecoder((chunk) => frames.push(chunk));
    const bytes = int16Bytes([0x7fff, -0x8000, 0]);
    decoder.push(bytes.subarray(0, 3));
    decoder.push(bytes.subarray(3));
    expect(frames.map((chunk) => Array.from(chunk))).toEqual([
      [0x7fff / 0x8000],
      [-1, 0],
    ]);
  });
});

describe("HelperMicrophoneCapture", () => {
  afterEach(() => vi.useRealTimers());
  const executablePath = "/tmp/MicCaptureHost";

  it("reports unavailable when the helper binary is missing", () => {
    expect(
      new HelperMicrophoneCapture({ executablePath: "/nonexistent" }).available()
    ).toBe(false);
  });

  it("enumerates actual helper devices without starting a recording", async () => {
    const host = new FakeHost();
    const spawn = vi.fn(() => host);
    const capture = new HelperMicrophoneCapture({ executablePath, spawn });
    const pending = capture.devices();
    const result = {
      devices: [{ id: "built-in", label: "MacBook Pro Microphone", isDefault: true }],
    };
    host.stdout.write(JSON.stringify(result));
    host.exit(0);
    await expect(pending).resolves.toEqual(result);
    expect(spawn).toHaveBeenCalledWith(executablePath, ["--list-devices"]);
  });

  it("opens the explicitly selected device instead of silently using the default", async () => {
    const host = new FakeHost();
    const spawn = vi.fn(() => host);
    const capture = new HelperMicrophoneCapture({ executablePath, spawn });
    const pending = capture.start({
      deviceId: "external-mic",
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    expect(spawn).toHaveBeenCalledWith(executablePath, [
      "--sample-rate",
      "48000",
      "--device",
      "external-mic",
    ]);
    host.ready();
    const session = await pending;
    host.exit(0);
    await session.stop();
  });

  it("resolves once the helper is ready and streams decoded frames", async () => {
    const host = new FakeHost();
    const spawn = vi.fn(() => host);
    const capture = new HelperMicrophoneCapture({ executablePath, spawn });
    const frames: Float32Array[] = [];
    const delivered = Promise.withResolvers<void>();
    const onError = vi.fn();

    const pending = capture.start({
      onError,
      onFrames: (f) => {
        frames.push(f);
        delivered.resolve();
      },
      sampleRate: 24_000,
    });
    expect(spawn).toHaveBeenCalledWith(executablePath, ["--sample-rate", "24000"]);
    host.ready(24_000);
    const session = await pending;

    host.stdout.write(int16Bytes([0x4000, -0x4000]));
    await delivered.promise;
    expect(frames.map((chunk) => Array.from(chunk))).toEqual([[0.5, -0.5]]);

    // EOF on stdin is the helper's stop signal, sent as stop begins.
    const stopped = session.stop();
    expect(host.stdinEnded).toBe(true);
    host.exit(0);
    await stopped;
    expect(onError).not.toHaveBeenCalled();
  });

  it("rejects with MicrophoneDeniedError when the helper exits with code 3", async () => {
    const host = new FakeHost();
    const capture = new HelperMicrophoneCapture({ executablePath, spawn: () => host });
    const pending = capture.start({
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    host.stderr.write(
      `${JSON.stringify({ event: "error", message: "microphone_denied" })}\n`
    );
    host.exit(3);
    await expect(pending).rejects.toBeInstanceOf(MicrophoneDeniedError);
  });

  it("surfaces an unexpected exit after ready through onError", async () => {
    const host = new FakeHost();
    const capture = new HelperMicrophoneCapture({ executablePath, spawn: () => host });
    const onError = vi.fn();
    const pending = capture.start({ onError, onFrames: vi.fn(), sampleRate: 48_000 });
    host.ready();
    await pending;
    host.exit(2);
    expect(onError).toHaveBeenCalledWith(
      expect.objectContaining({ message: expect.stringMatching(/code 2/) })
    );
  });

  it("shares stop completion and escalates until the exit is actually observed", async () => {
    vi.useFakeTimers();
    const host = new FakeHost();
    const capture = new HelperMicrophoneCapture({ executablePath, spawn: () => host });
    const pending = capture.start({
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    host.ready();
    const session = await pending;
    const first = session.stop();
    const second = session.stop();
    expect(first).toBe(second);
    expect(host.killed).toBe(true);
    await vi.advanceTimersByTimeAsync(1_500);
    expect(host.signals).toEqual(["SIGTERM", "SIGKILL"]);
    host.exit(0);
    await Promise.all([first, second]);
  });

  it("finishes stop when the helper already exited by signal", async () => {
    const host = new FakeHost();
    const capture = new HelperMicrophoneCapture({ executablePath, spawn: () => host });
    const pending = capture.start({
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    host.ready();
    const session = await pending;
    host.emit("exit", null);
    await session.stop();
    expect(host.signals).toEqual([]);
  });

  it("retries once with --no-voice-processing within the same ready budget when the first attempt times out", async () => {
    const hosts: FakeHost[] = [];
    const spawn = vi.fn(() => {
      const host = new FakeHost();
      hosts.push(host);
      return host;
    });
    const capture = new HelperMicrophoneCapture({
      executablePath,
      readyTimeoutMs: 20,
      spawn,
    });
    const pending = capture.start({
      deviceId: "BuiltInMicrophoneDevice",
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });

    await vi.advanceTimersByTimeAsync(10);
    expect(spawn).toHaveBeenCalledTimes(2);
    expect(spawn).toHaveBeenNthCalledWith(1, executablePath, [
      "--sample-rate",
      "48000",
      "--device",
      "BuiltInMicrophoneDevice",
    ]);
    expect(spawn).toHaveBeenNthCalledWith(2, executablePath, [
      "--sample-rate",
      "48000",
      "--device",
      "BuiltInMicrophoneDevice",
      "--no-voice-processing",
    ]);
    expect(hosts[0]?.signals).toEqual(["SIGTERM"]);

    hosts[1]?.ready();
    const session = await pending;
    hosts[0]?.emit("exit", null);
    hosts[1]?.exit(0);
    await session.stop();
  });

  it("retries once with --no-voice-processing when the first helper crashes by signal before ready", async () => {
    const hosts: FakeHost[] = [];
    const spawn = vi.fn(() => {
      const host = new FakeHost();
      hosts.push(host);
      return host;
    });
    const capture = new HelperMicrophoneCapture({
      executablePath,
      readyTimeoutMs: 20,
      spawn,
    });
    const pending = capture.start({
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    hosts[0]?.emit("exit", null);
    await Promise.resolve();
    expect(spawn).toHaveBeenCalledTimes(2);
    expect(spawn).toHaveBeenNthCalledWith(2, executablePath, [
      "--sample-rate",
      "48000",
      "--no-voice-processing",
    ]);
    hosts[1]?.ready();
    const session = await pending;
    hosts[1]?.exit(0);
    await session.stop();
  });

  it("uses monotonic clock for retry budget and ignores delayed exit of the timed-out helper", async () => {
    let wallNowMs = 1_700_000_000_000;
    let monoNowMs = 100;
    const timers: Array<{ at: number; run: () => void; cancelled: boolean }> = [];
    const clock = {
      now: () => wallNowMs,
      monotonicNowMs: () => monoNowMs,
      setTimer: (ms: number, run: () => void) => {
        const entry = { at: monoNowMs + ms, run, cancelled: false };
        timers.push(entry);
        return () => {
          entry.cancelled = true;
        };
      },
    };
    const advanceMono = (ms: number) => {
      monoNowMs += ms;
      for (const entry of timers) {
        if (!entry.cancelled && entry.at <= monoNowMs) {
          entry.cancelled = true;
          entry.run();
        }
      }
    };

    const hosts: FakeHost[] = [];
    const onError = vi.fn();
    const capture = new HelperMicrophoneCapture({
      clock,
      executablePath,
      readyTimeoutMs: 20,
      spawn: () => {
        const host = new FakeHost();
        hosts.push(host);
        return host;
      },
    });
    const pending = capture.start({
      onError,
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });

    wallNowMs -= 60_000;
    advanceMono(10);
    await Promise.resolve();
    expect(hosts).toHaveLength(2);
    const retryTimer = timers.at(-1);
    expect(retryTimer?.at).toBe(120);

    hosts[1]?.ready();
    const session = await pending;
    hosts[0]?.exit(2);
    expect(onError).not.toHaveBeenCalled();

    hosts[1]?.exit(0);
    await session.stop();
  });

  it("keeps the full ready budget without spawning a duplicate retry when the helper is already on direct input", async () => {
    let monoNowMs = 100;
    const timers: Array<{ at: number; run: () => void; cancelled: boolean }> = [];
    const clock = {
      now: () => 1_700_000_000_000,
      monotonicNowMs: () => monoNowMs,
      setTimer: (ms: number, run: () => void) => {
        const entry = { at: monoNowMs + ms, run, cancelled: false };
        timers.push(entry);
        return () => {
          entry.cancelled = true;
        };
      },
    };
    const advanceMono = (ms: number) => {
      monoNowMs += ms;
      for (const entry of timers) {
        if (!entry.cancelled && entry.at <= monoNowMs) {
          entry.cancelled = true;
          entry.run();
        }
      }
    };

    const hosts: FakeHost[] = [];
    const capture = new HelperMicrophoneCapture({
      clock,
      executablePath,
      readyTimeoutMs: 20,
      spawn: () => {
        const host = new FakeHost();
        hosts.push(host);
        return host;
      },
    });
    const pending = capture.start({
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });

    advanceMono(2);
    hosts[0]?.stderr.write(
      `${JSON.stringify({ event: "starting", backend: "audio_queue", voiceProcessing: false })}
`
    );
    advanceMono(12);
    await Promise.resolve();
    expect(hosts).toHaveLength(1);
    expect(hosts[0]?.signals).toEqual([]);

    hosts[0]?.ready();
    const session = await pending;
    hosts[0]?.exit(0);
    await session.stop();
  });

  it("starts directly with --no-voice-processing without retry when forceDirect is set", async () => {
    const hosts: FakeHost[] = [];
    const spawn = vi.fn(() => {
      const host = new FakeHost();
      hosts.push(host);
      return host;
    });
    const capture = new HelperMicrophoneCapture({
      executablePath,
      readyTimeoutMs: 20,
      spawn,
    });
    const pending = capture.start({
      deviceId: "BuiltInMicrophoneDevice",
      forceDirect: true,
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    expect(spawn).toHaveBeenCalledWith(executablePath, [
      "--sample-rate",
      "48000",
      "--device",
      "BuiltInMicrophoneDevice",
      "--no-voice-processing",
    ]);
    await vi.advanceTimersByTimeAsync(15);
    expect(spawn).toHaveBeenCalledTimes(1);
    hosts[0]?.ready();
    const session = await pending;
    hosts[0]?.exit(0);
    await session.stop();
  });

  it("maps post-ready VPIO silence (code 4) and AudioQueue stop (code 5) to a single MicrophoneRestartError and drains tail stdout PCM first", async () => {
    const hosts: FakeHost[] = [];
    const capture = new HelperMicrophoneCapture({
      executablePath,
      spawn: () => {
        const host = new FakeHost();
        hosts.push(host);
        return host;
      },
    });

    // Case 1: stderr error + exit arrive BEFORE tail stdout PCM finishes draining.
    const onError1 = vi.fn();
    const received1: number[] = [];
    const p1 = capture.start({
      onError: onError1,
      onFrames: (frames) => received1.push(...frames),
      sampleRate: 48_000,
    });
    hosts[0]?.ready();
    await p1;
    hosts[0]?.stderr.write(
      `${JSON.stringify({ event: "error", message: "voice_processing_silent" })}\n`
    );
    hosts[0]?.exit(4);
    // Still draining stdout: error has not fired yet and tail PCM is accepted.
    expect(onError1).not.toHaveBeenCalled();
    const ended = new Promise<void>((resolve) => {
      hosts[0]?.stdout.once("end", resolve);
    });
    hosts[0]?.stdout.write(int16Bytes([0x4000, -0x4000]));
    hosts[0]?.stdout.end();
    await ended;
    expect(received1).toEqual([0.5, -0.5]);
    expect(onError1).toHaveBeenCalledTimes(1);
    const err1 = onError1.mock.calls[0]?.[0];
    expect(err1).toBeInstanceOf(MicrophoneRestartError);
    expect((err1 as MicrophoneRestartError).mode).toBe("direct");

    // Case 2: stuck helper sends error + exit without closing stdout -> bounded drain timer fires.
    const onError2 = vi.fn();
    const p2 = capture.start({
      forceDirect: true,
      onError: onError2,
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    hosts[1]?.ready();
    await p2;
    hosts[1]?.stderr.write(
      `${JSON.stringify({ event: "error", message: "audio_queue_stopped" })}\n`
    );
    hosts[1]?.exit(5);
    expect(onError2).not.toHaveBeenCalled();
    vi.advanceTimersByTime(100);
    expect(onError2).toHaveBeenCalledTimes(1);
    const err2 = onError2.mock.calls[0]?.[0];
    expect(err2).toBeInstanceOf(MicrophoneRestartError);
    expect((err2 as MicrophoneRestartError).mode).toBe("reopen");
  });

  it("does not retry when microphone permission is denied", async () => {
    const spawn = vi.fn(() => {
      const host = new FakeHost();
      queueMicrotask(() => host.exit(3));
      return host;
    });
    const capture = new HelperMicrophoneCapture({
      executablePath,
      readyTimeoutMs: 20,
      spawn,
    });
    await expect(
      capture.start({ onError: vi.fn(), onFrames: vi.fn(), sampleRate: 48_000 })
    ).rejects.toBeInstanceOf(MicrophoneDeniedError);
    expect(spawn).toHaveBeenCalledTimes(1);
  });

  it("aborts pending startup immediately without retrying when signal fires", async () => {
    const host = new FakeHost();
    const spawn = vi.fn(() => host);
    const controller = new AbortController();
    const capture = new HelperMicrophoneCapture({
      executablePath,
      readyTimeoutMs: 8_000,
      spawn,
    });
    const pending = capture.start({
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
      signal: controller.signal,
    });
    controller.abort();
    await expect(pending).rejects.toBeInstanceOf(MicrophoneStartAbortedError);
    expect(spawn).toHaveBeenCalledTimes(1);
    expect(host.signals).toEqual(["SIGTERM"]);
    host.emit("exit", null);
  });

  it("escalates timed-out initializations even without a returned session", async () => {
    vi.useFakeTimers();
    const hosts: FakeHost[] = [];
    const capture = new HelperMicrophoneCapture({
      executablePath,
      readyTimeoutMs: 20,
      spawn: () => {
        const host = new FakeHost();
        hosts.push(host);
        return host;
      },
    });
    const pending = capture.start({
      onError: vi.fn(),
      onFrames: vi.fn(),
      sampleRate: 48_000,
    });
    const rejected = expect(pending).rejects.toThrow("did not become ready");
    await vi.advanceTimersByTimeAsync(20);
    await rejected;
    await vi.advanceTimersByTimeAsync(1_500);
    expect(hosts).toHaveLength(2);
    expect(hosts[0]?.signals).toEqual(["SIGTERM", "SIGKILL"]);
    expect(hosts[1]?.signals).toEqual(["SIGTERM", "SIGKILL"]);
    for (const host of hosts) host.emit("exit", null);
  });

  it("gives up on a helper that never reports ready", async () => {
    const hosts: FakeHost[] = [];
    const capture = new HelperMicrophoneCapture({
      executablePath,
      readyTimeoutMs: 20,
      spawn: () => {
        const host = new FakeHost();
        hosts.push(host);
        return host;
      },
    });
    await expect(
      settle(capture.start({ onError: vi.fn(), onFrames: vi.fn(), sampleRate: 48_000 }))
    ).rejects.toThrow(/did not become ready/);
    expect(hosts).toHaveLength(2);
    expect(hosts.every((host) => host.killed)).toBe(true);
  });
});

describe("mixMono", () => {
  it("averages both tracks and pads the shorter one with silence", () => {
    const mixed = mixMono(
      { sampleRate: 16_000, samples: new Float32Array([0.5, 0.5, 0.5]) },
      { sampleRate: 16_000, samples: new Float32Array([0.5, -0.5]) }
    );
    expect(Array.from(mixed.samples)).toEqual([0.5, 0, 0.25]);
    expect(mixed.sampleRate).toBe(16_000);
  });

  it("refuses mismatched sample rates", () => {
    expect(() =>
      mixMono(
        { sampleRate: 16_000, samples: new Float32Array(1) },
        { sampleRate: 24_000, samples: new Float32Array(1) }
      )
    ).toThrow(/resampling/);
  });
});
