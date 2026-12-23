import { spawn, type ChildProcess } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { copyFile, mkdir, readFile, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { expect, it } from "vitest";
import {
  audioCaptureStartCapability,
  audioCaptureStopCapability,
} from "@comma/native-bridge";
import { sessionProductLease } from "@comma/session-contract";
import type { MainClock } from "../clock";
import { AudioCaptureService } from "../modules/audio-capture";
import {
  HelperMicrophoneCapture,
  type MicrophoneCapture,
  type MicrophoneHostProcess,
} from "../modules/audio-capture/microphone";
import type {
  NativeAudioCapture,
  NativeAudioTapInput,
} from "../modules/audio-capture/native-audio";
import {
  MainCredentialGate,
  MainNativeSessionAdmissionGuard,
} from "../modules/session";
import { acceptVerified } from "../../test-support/session-gate";

it("reaps a real helper that ignores EOF and SIGTERM", async () => {
  let child: ChildProcess | undefined;
  const capture = new HelperMicrophoneCapture({
    executablePath: process.execPath,
    stopGraceMs: 50,
    spawn: () => {
      child = spawn(
        process.execPath,
        [
          "-e",
          [
            "process.on('SIGTERM', () => {});",
            "process.stdin.resume();",
            "process.stderr.write(JSON.stringify({event: 'ready'}) + '\\n');",
            "setInterval(() => {}, 100);",
          ].join("\n"),
        ],
        { stdio: ["pipe", "pipe", "pipe"] }
      );
      return child as unknown as MicrophoneHostProcess;
    },
  });
  try {
    const session = await capture.start({
      sampleRate: 48000,
      onError: () => {},
      onFrames: () => {},
    });
    // Stop settles only once it observes the exit, which the SIGKILL brings.
    await session.stop();
    expect(child?.signalCode).toBe("SIGKILL");
  } finally {
    if (child && child.exitCode === null && child.signalCode === null) {
      const exited = once(child, "exit");
      child.kill("SIGKILL");
      await exited;
    }
  }
});

it("drains Process 1 tail PCM after stderr error and aligns Process 2 pre-buffered stdout at exact sample offset", async () => {
  const children: ChildProcess[] = [];
  const tempDir = mkdtempSync(join(tmpdir(), "comma-mic-process-"));
  const recordingsDir = join(tempDir, "recordings");
  const driveRoot = join(tempDir, "drive");
  let savedWav = Buffer.alloc(0);

  let monoNowMs = 1_000;
  const recoveryScheduled = Promise.withResolvers<void>();
  const timers: Array<{ at: number; run: () => void; cancelled: boolean }> = [];
  const clock: MainClock = {
    now: () => 1_700_000_000_000 + monoNowMs,
    monotonicNowMs: () => monoNowMs,
    setTimer: (ms, run) => {
      const entry = { at: monoNowMs + ms, run, cancelled: false };
      timers.push(entry);
      if (ms === 250) {
        recoveryScheduled.resolve();
      }
      return () => {
        entry.cancelled = true;
      };
    },
  };
  const triggerRecoveryTimer = () => {
    monoNowMs += 300;
    for (const entry of timers) {
      if (!entry.cancelled && entry.at <= monoNowMs) {
        entry.cancelled = true;
        entry.run();
      }
    }
  };

  // Process 1 writes 20 ms pulse (0.2), then on stdin trigger writes stderr `error` FIRST,
  // followed by a tail 20 ms pulse (0.4) to stdout and exit(5), proving tail PCM is drained
  // rather than dropped when stderr error precedes stdout consumption.
  // Process 2 pre-buffers its 20 ms pulse (0.6) in the OS stdout pipe BEFORE writing `ready`
  // on stderr, proving stdout data already queued at ready aligns at the exact sample offset.
  const firstScript = [
    "const head = Buffer.alloc(960 * 2);",
    "const tail = Buffer.alloc(960 * 2);",
    "for (let i = 0; i < 960; i++) {",
    "  head.writeInt16LE(Math.round(0.2 * 0x8000), i * 2);",
    "  tail.writeInt16LE(Math.round(0.4 * 0x8000), i * 2);",
    "}",
    "process.stderr.write(JSON.stringify({ event: 'ready', sampleRate: 48000 }) + String.fromCharCode(10));",
    "process.stdout.write(head);",
    "process.stdin.once('data', () => {",
    "  process.stderr.write(JSON.stringify({ event: 'error', message: 'audio_queue_stopped' }) + String.fromCharCode(10));",
    "  process.stdout.write(tail, () => process.exit(5));",
    "});",
    "process.stdin.on('end', () => process.exit(0));",
  ].join("");
  const secondScript = [
    "const buf = Buffer.alloc(960 * 2);",
    "for (let i = 0; i < 960; i++) buf.writeInt16LE(Math.round(0.6 * 0x8000), i * 2);",
    "process.stdout.write(buf, () => {",
    "  process.stderr.write(JSON.stringify({ event: 'ready', sampleRate: 48000 }) + String.fromCharCode(10));",
    "});",
    "process.stdin.resume();",
    "process.stdin.on('end', () => process.exit(0));",
  ].join("");

  let spawnCount = 0;
  let firstChild: ChildProcess | undefined;
  let firstSamples = 0;
  let secondSamples = 0;
  const firstHeadReceived = Promise.withResolvers<void>();
  const firstExited = Promise.withResolvers<void>();
  const secondFramesReceived = Promise.withResolvers<void>();

  const helper = new HelperMicrophoneCapture({
    clock,
    executablePath: process.execPath,
    spawn: () => {
      spawnCount += 1;
      const child = spawn(
        process.execPath,
        ["-e", spawnCount === 1 ? firstScript : secondScript],
        { stdio: ["pipe", "pipe", "pipe"] }
      );
      children.push(child);
      if (spawnCount === 1) {
        firstChild = child;
        child.once("exit", () => firstExited.resolve());
      }
      return child as unknown as MicrophoneHostProcess;
    },
  });

  const microphone: MicrophoneCapture = {
    available: () => helper.available(),
    devices: () => helper.devices(),
    start: (options) => {
      const generation = spawnCount + 1;
      return helper.start({
        ...options,
        onFrames: (frames) => {
          options.onFrames(frames);
          if (generation === 1) {
            firstSamples += frames.length;
            if (firstSamples >= 960) firstHeadReceived.resolve();
          } else {
            secondSamples += frames.length;
            if (secondSamples >= 960) secondFramesReceived.resolve();
          }
        },
      });
    },
  };

  let emitSystemFrames: ((frames: Float32Array) => void) | undefined;
  const native: NativeAudioCapture = {
    applications: () => [],
    isUsingMicrophone: () => false,
    onApplicationListChanged: () => () => undefined,
    tapApplication: () => {
      throw new Error("unexpected");
    },
    tapSystem: (input: NativeAudioTapInput) => {
      emitSystemFrames = input.onFrames;
      return { channels: 2, sampleRate: 48_000, stop: () => {} };
    },
  };

  const target = { space: "comma-drive", localRoot: driveRoot };
  const service = new AudioCaptureService({
    clock,
    drive: {
      open: async () => ({ status: "opened" as const }),
      save: async (sourcePath: string) => {
        savedWav = await readFile(sourcePath);
        const dest = join(driveRoot, "recording", basename(sourcePath));
        await mkdir(join(driveRoot, "recording"), { recursive: true });
        await copyFile(sourcePath, dest);
        return {
          driveFile: { space: target.space, path: `recording/${basename(sourcePath)}` },
          file: {
            mediaType: "audio/mp4" as const,
            name: basename(sourcePath),
            size: (await stat(sourcePath)).size,
          },
        };
      },
      target: async () => target,
    },
    encoder: {
      encode: async (sourcePath: string) => {
        const out = sourcePath.replace(/\.wav$/, ".m4a");
        await copyFile(sourcePath, out);
        return out;
      },
    },
    loadNative: async () => native,
    microphone,
    onStateChanged: () => {},
    recordingsDir,
  });

  const authority = new MainCredentialGate({
    authorityInstanceId: "authority-process-test",
    trustedAudience: "https://api.comma.example",
  });
  const signedIn = acceptVerified(authority, {
    audience: "https://api.comma.example",
    email: "capture@example.com",
    expiresAtEpochSeconds: 1_900_000_000,
    sessionId: "session-process-test",
    token: "main_secret",
    userId: "user-process-test",
  });
  const session = sessionProductLease(signedIn);
  if (!session) throw new Error("Expected signed-in Session lease.");
  const guard = new MainNativeSessionAdmissionGuard(authority);

  try {
    await guard.run({
      contract: audioCaptureStartCapability.contract,
      handler: () =>
        service.start({
          microphone: true,
          session,
          source: { kind: "system" },
        }),
      input: { microphone: true, session, source: { kind: "system" } },
    });

    // 0..20 ms system audio alongside Process 1's initial 20 ms pulse (0.2).
    await firstHeadReceived.promise;
    emitSystemFrames?.(new Float32Array(48 * 20 * 2).fill(0));

    // Trigger stderr error + tail 20 ms pulse (0.4) + exit(5).
    firstChild?.stdin?.write("fail\n");
    await firstExited.promise;
    await recoveryScheduled.promise;

    // 20..210 ms system audio (20 ms during tail pulse + 150 ms dropout + 20 ms during Process 2).
    emitSystemFrames?.(new Float32Array(48 * 190 * 2).fill(0));
    triggerRecoveryTimer();
    await secondFramesReceived.promise;

    const result = await guard.run({
      contract: audioCaptureStopCapability.contract,
      handler: () => service.stop({ session }),
      input: { session },
    });
    expect(result.status).toBe("ready");
    expect(spawnCount).toBe(2);

    // Exact 16 kHz mono layout (16 samples/ms):
    //   0..319   (0..20 ms):   Process 1 head pulse (0.2 -> 0.1 mixed)
    //   320..639 (20..40 ms):  Process 1 tail pulse written after stderr error (0.4 -> 0.2 mixed)
    //   640..3039 (40..190 ms): 150 ms dropout silence (0.0)
    //   3040..3359 (190..210 ms): Process 2 pre-buffered pulse (0.6 -> 0.3 mixed)
    const totalSamples = (savedWav.byteLength - 44) / 2;
    expect(totalSamples).toBe(3360);
    const sampleAt = (idx: number) => savedWav.readInt16LE(44 + idx * 2) / 0x8000;
    expect(sampleAt(10)).toBeCloseTo(0.1, 2);
    expect(sampleAt(400)).toBeCloseTo(0.2, 2);
    expect(sampleAt(640)).toBeCloseTo(0, 3);
    expect(sampleAt(3039)).toBeCloseTo(0, 3);
    let secondPulseStart = -1;
    for (let i = 640; i < totalSamples; i += 1) {
      if (sampleAt(i) > 0.25) {
        secondPulseStart = i;
        break;
      }
    }
    expect(secondPulseStart).toBe(3040);
    expect(sampleAt(3050)).toBeCloseTo(0.3, 2);
  } finally {
    await service.close();
    for (const child of children) {
      if (child.exitCode === null && child.signalCode === null) {
        const exited = once(child, "exit");
        child.kill("SIGKILL");
        await exited;
      }
    }
    rmSync(tempDir, { force: true, recursive: true });
  }
});
