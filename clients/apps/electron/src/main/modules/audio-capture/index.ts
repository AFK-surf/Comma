import { randomUUID } from "node:crypto";
import { mkdir, readdir, rename, rm } from "node:fs/promises";
import { join } from "node:path";
import type {
  AudioCaptureSource,
  AudioCaptureOpenRecordingsFolderResult,
  AudioCaptureOpenSavedInput,
  AudioCaptureOpenSavedResult,
  AudioCaptureSourcesResult,
  AudioCaptureStartInput,
  AudioCaptureState,
  AudioCaptureStopInput,
  AudioCaptureStopResult,
  AudioCaptureMicrophones,
  AudioCaptureRecording,
  AudioCaptureSelectMicrophoneInput,
} from "@comma/native-bridge";
import { realMainClock, type MainClock } from "../../clock";
import { getCurrentNativeSessionAdmission } from "../session/native-session-admission";
import {
  loadNativeAudioCapture,
  type NativeAudioCapture,
  type NativeAudioTap,
} from "./native-audio";
import { frameLevel, repairIncompleteWavHeader, WavSink } from "./wav";
import { mixMono, readWavPcm } from "./mix";
import {
  MicrophoneDeniedError,
  MicrophoneRestartError,
  MicrophoneStartAbortedError,
  type MicrophoneCapture,
  type MicrophoneSession,
} from "./microphone";
import type { AudioCaptureDriveStore, RecordingDriveTarget } from "./drive-recordings";
import type { RecordingEncoder } from "./encoder";

/** Bound one recording's PCM file before handing it to Drive. */
const MAX_RECORDING_BYTES = 480 * 1024 * 1024;
const DEFAULT_MAX_DURATION_MS = 2 * 60 * 60 * 1_000;
/** Matches the composer waveform step so published levels map 1:1 to bars. */
const LEVEL_PUBLISH_INTERVAL_MS = 80;
/** Attack is immediate, release is smoothed; a meter that only falls slowly. */
const LEVEL_RELEASE = 0.65;
/** All-zero PCM for this long after start is treated as a missing TCC grant. */
const SILENCE_SUSPECT_MS = 4_000;
const MAX_MIC_RECOVERY_ATTEMPTS = 2;
const MIC_RECOVERY_STABLE_MS = 5_000;
const MIC_RECOVERY_DELAY_MS = 250;
/**
 * While macOS has no answer for system audio recording, the grant is read again
 * this often: one in-process query, only during the one recording a device runs,
 * and only until the person answers the system prompt.
 */
const SYSTEM_AUDIO_ACCESS_RECHECK_MS = 2_000;
const MACOS_AUDIO_CAPTURE_SETTINGS_URL =
  "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture";
/** Windows' own page for which apps may use the microphone. */
const WINDOWS_MICROPHONE_SETTINGS_URL = "ms-settings:privacy-microphone";

export interface AudioCaptureLogger {
  warn(message: string, context: Record<string, unknown>): void;
}

/**
 * What the operating system says about recording the system's audio: `undecided`
 * while it has not asked the person yet, `unknown` when it cannot be read.
 */
export type SystemAudioAccess = "granted" | "denied" | "undecided" | "unknown";

export interface AudioCaptureProvider {
  cancel(input: void): Promise<AudioCaptureState>;
  openPermissionSettings(input: void): Promise<{ opened: boolean }>;
  openRecordingsFolder(input: void): Promise<AudioCaptureOpenRecordingsFolderResult>;
  openSaved(input: AudioCaptureOpenSavedInput): Promise<AudioCaptureOpenSavedResult>;
  pause(input: void): Promise<AudioCaptureState>;
  resume(input: void): Promise<AudioCaptureState>;
  sources(input: void): Promise<AudioCaptureSourcesResult>;
  microphones(input: void): Promise<AudioCaptureMicrophones>;
  selectMicrophone(
    input: AudioCaptureSelectMicrophoneInput
  ): Promise<AudioCaptureState>;
  start(input: AudioCaptureStartInput): Promise<AudioCaptureState>;
  state(input: void): Promise<AudioCaptureState>;
  stop(input: AudioCaptureStopInput): Promise<AudioCaptureStopResult>;
}

type ActiveCapture = {
  driveTarget: RecordingDriveTarget;
  ownerUserId: string;
  capped: boolean;
  channels: number;
  micAbort: AbortController | undefined;
  micLevel: number;
  micPath: string;
  micSession: MicrophoneSession | undefined;
  micSink: WavSink | undefined;
  microphone: AudioCaptureState["microphone"];
  microphoneDeviceId: string | undefined;
  micGeneration: number;
  micRecoveryAttempts: number;
  micRecoveryInProgress: boolean;
  micSessionFirstFrameAtMs: number | undefined;
  micSessionLastFrameAtMs: number | undefined;
  micTask: Promise<void> | undefined;
  maxDurationMs: number;
  path: string;
  /** Frames are dropped, not queued, while paused; both tracks skip the same wall time. */
  paused: boolean;
  pausedAtMs: number;
  /** Wall time spent paused so far; excluded from the silence and length heuristics. */
  pausedTotalMs: number;
  pending: Float32Array[];
  sampleRate: number;
  /** A non-zero sample has arrived; distinguishes silence from a denied tap. */
  sawSignal: boolean;
  sink: WavSink | undefined;
  source: AudioCaptureSource;
  startedAtMs: number;
  archiveAtMs: number;
  /** The meeting's platform, for a meeting's recording: it names the file with the recording's times. */
  platform: string | undefined;
  stopped: boolean;
  tap: NativeAudioTap;
};

/**
 * Main owns the platform audio tap.
 *
 * Captured audio is written straight to a Main-private file and never crosses
 * the bridge; renderers observe a bounded state snapshot (status, duration,
 * meter level) and, once a recording is stopped, a logical Drive file reference.
 * The tap is a single-session resource, so a second `start` is refused rather
 * than queued.
 */
export class AudioCaptureService implements AudioCaptureProvider {
  readonly #loadNative: () => Promise<NativeAudioCapture | undefined>;
  readonly #microphone: MicrophoneCapture | undefined;
  readonly #clock: MainClock;
  readonly #onStateChanged: (state: AudioCaptureState) => void;
  readonly #openExternalUrl: (url: string) => Promise<void>;
  readonly #openPath: (path: string) => Promise<string>;
  readonly #recordingsDir: string;
  readonly #systemAudioAccess: (() => Promise<SystemAudioAccess>) | undefined;
  readonly #drive: AudioCaptureDriveStore;
  readonly #encoder: RecordingEncoder;
  readonly #logger: AudioCaptureLogger | undefined;
  readonly #onSaved:
    | ((
        recording: AudioCaptureRecording,
        target: RecordingDriveTarget,
        sourcePath: string
      ) => Promise<void>)
    | undefined;
  #starting: Promise<AudioCaptureState> | undefined;
  #startAbort: AbortController | undefined;
  #startCancelled = false;
  #startStopRequested = false;
  #startOwnerUserId: string | undefined;
  #cancelling: Promise<AudioCaptureState> | undefined;
  #closed = false;
  #active: ActiveCapture | undefined;
  #available: boolean | undefined;
  #level = 0;
  #levelPublishedAtMs = 0;
  /** The operating system's last answer; `unknown` leaves the silence heuristic in charge. */
  #access: SystemAudioAccess = "unknown";
  #accessReadAtMs = 0;
  #accessReading: Promise<void> | undefined;
  #permission: AudioCaptureState["permission"] = "unknown";
  #reason: string | undefined;
  #revision = 1;
  #status: AudioCaptureState["status"] = "idle";

  constructor({
    clock = realMainClock,
    loadNative = loadNativeAudioCapture,
    microphone,
    onStateChanged,
    openExternalUrl = async () => {
      throw new Error("Opening system settings is unavailable in this runtime.");
    },
    openPath = async () => "Opening folders is unavailable in this runtime.",
    recordingsDir,
    systemAudioAccess,
    drive,
    encoder,
    logger,
    onSaved,
  }: {
    /** Main's clock: when a recording starts, pauses and stops, and the level meter's pace. */
    clock?: MainClock;
    loadNative?: () => Promise<NativeAudioCapture | undefined>;
    /** Microphone intake; absent means system audio only. */
    microphone?: MicrophoneCapture | undefined;
    onStateChanged: (state: AudioCaptureState) => void;
    openExternalUrl?: (url: string) => Promise<void>;
    openPath?: (path: string) => Promise<string>;
    recordingsDir: string;
    /**
     * The operating system's grant for recording system audio (macOS "System
     * Audio Recording Only", which Screen Recording does not give). Absent, the
     * grant is guessed from the tap's silence.
     */
    systemAudioAccess?: (() => Promise<SystemAudioAccess>) | undefined;
    drive: AudioCaptureDriveStore;
    encoder: RecordingEncoder;
    /** Main's diagnostics log; user-facing reasons stay short. */
    logger?: AudioCaptureLogger | undefined;
    onSaved?: (
      recording: AudioCaptureRecording,
      target: RecordingDriveTarget,
      sourcePath: string
    ) => Promise<void>;
  }) {
    this.#loadNative = loadNative;
    this.#microphone = microphone;
    this.#clock = clock;
    this.#onStateChanged = onStateChanged;
    this.#openExternalUrl = openExternalUrl;
    this.#openPath = openPath;
    this.#recordingsDir = recordingsDir;
    this.#systemAudioAccess = systemAudioAccess;
    this.#drive = drive;
    this.#encoder = encoder;
    this.#logger = logger;
    this.#onSaved = onSaved;
  }

  async openPermissionSettings(): Promise<{ opened: boolean }> {
    try {
      await this.#openExternalUrl(
        process.platform === "win32"
          ? WINDOWS_MICROPHONE_SETTINGS_URL
          : MACOS_AUDIO_CAPTURE_SETTINGS_URL
      );
      return { opened: true };
    } catch {
      return { opened: false };
    }
  }

  /**
   * Repairs any crash-interrupted WAVE headers in Main's local recordings folder
   * (excluding active capture files) and opens the folder in the OS file manager.
   */
  async openRecordingsFolder(): Promise<AudioCaptureOpenRecordingsFolderResult> {
    let repairedCount = 0;
    try {
      await mkdir(this.#recordingsDir, { recursive: true });
      const activePaths = new Set(
        [this.#active?.path, this.#active?.micPath].filter(Boolean)
      );
      const entries = await readdir(this.#recordingsDir);
      for (const name of entries) {
        if (!name.toLowerCase().endsWith(".wav")) continue;
        const fullPath = join(this.#recordingsDir, name);
        if (activePaths.has(fullPath)) continue;
        if (await repairIncompleteWavHeader(fullPath)) repairedCount += 1;
      }
      const failure = await this.#openPath(this.#recordingsDir);
      return { opened: !failure, repairedCount };
    } catch {
      return { opened: false, repairedCount };
    }
  }

  async state(): Promise<AudioCaptureState> {
    await this.#resolveNative();
    return this.#snapshot();
  }

  async sources(): Promise<AudioCaptureSourcesResult> {
    const native = await this.#resolveNative();
    if (!native) return { applications: [] };
    try {
      return {
        applications: native
          .applications()
          .filter((application) => application.processId > 0)
          .slice(0, 256),
      };
    } catch {
      return { applications: [] };
    }
  }

  /** `meeting`: the meeting it records, its platform and the time its recording is archived by. */
  async start(
    input: AudioCaptureStartInput,
    meeting?: {
      platform: string;
      archiveAtMs?: number | undefined;
      localStorageWorkspaceId?: string | undefined;
    }
  ): Promise<AudioCaptureState> {
    const admission = getCurrentNativeSessionAdmission();
    if (this.#closed) throw new Error("Audio capture is closed.");
    if (
      this.#starting ||
      this.#cancelling ||
      this.#active ||
      this.#status === "finalizing"
    ) {
      throw new Error("A recording is already in progress.");
    }
    this.#startCancelled = false;
    this.#startStopRequested = false;
    this.#startOwnerUserId = admission.principalUserId;
    const startAbort = new AbortController();
    this.#startAbort = startAbort;
    const starting = this.#start(
      input,
      admission.principalUserId,
      startAbort.signal,
      meeting
    );
    this.#starting = starting;
    try {
      return await starting;
    } finally {
      this.#starting = undefined;
      this.#startStopRequested = false;
      this.#startOwnerUserId = undefined;
      if (this.#startAbort === startAbort) {
        this.#startAbort = undefined;
      }
    }
  }

  async #start(
    input: AudioCaptureStartInput,
    ownerUserId: string,
    signal: AbortSignal,
    meeting?: {
      platform: string;
      archiveAtMs?: number | undefined;
      localStorageWorkspaceId?: string | undefined;
    }
  ): Promise<AudioCaptureState> {
    const native = await this.#resolveNative();
    if (!native || this.#startCancelled) return this.#snapshot();
    if (this.#active) {
      // Refuse loudly: returning the in-flight snapshot would let a second
      // caller mistake someone else's recording for its own.
      throw new Error("A recording is already in progress.");
    }

    // Fix this recording's owner and logical target at the start.
    let driveTarget: RecordingDriveTarget;
    try {
      driveTarget = await this.#drive.target({
        ...(meeting?.localStorageWorkspaceId
          ? { localStorageWorkspaceId: meeting.localStorageWorkspaceId }
          : {}),
        signal,
      });
    } catch (error) {
      if (this.#startCancelled) return this.#snapshot();
      throw error;
    }
    if (this.#startCancelled) return this.#snapshot();
    // A denied grant is known before the first frame: the tap gives no error for it.
    await this.#readSystemAudioAccess();
    if (this.#startCancelled) return this.#snapshot();
    const startedAtMs = this.#clock.now();
    const path = join(this.#recordingsDir, recordingFileName(startedAtMs));
    let capture: ActiveCapture | undefined;

    const onFrames = (frames: Float32Array) => {
      if (!capture || capture.stopped || capture.paused) return;
      if (!capture.sink) {
        capture.pending.push(frames);
        return;
      }
      this.#ingest(capture, frames);
    };
    const onError = () => {
      if (!capture) return;
      this.#capTap(capture, "The system audio tap stopped unexpectedly.");
    };

    let tap: NativeAudioTap;
    try {
      await mkdir(this.#recordingsDir, { recursive: true });
      if (this.#startCancelled) return this.#snapshot();
      tap =
        input.source.kind === "application"
          ? native.tapApplication({
              onError,
              onFrames,
              processId: input.source.processId,
            })
          : native.tapSystem({
              excludedProcessIds: [process.pid],
              onError,
              onFrames,
            });
    } catch (error) {
      return this.#publish({ reason: startFailureReason(error) });
    }

    capture = {
      driveTarget,
      ownerUserId,
      capped: false,
      channels: tap.channels,
      micAbort: undefined,
      micLevel: 0,
      micPath: path.replace(/\.wav$/, ".mic.wav"),
      micSession: undefined,
      micSink: undefined,
      microphone: "off",
      microphoneDeviceId: undefined,
      micGeneration: 0,
      micRecoveryAttempts: 0,
      micRecoveryInProgress: false,
      micSessionFirstFrameAtMs: undefined,
      micSessionLastFrameAtMs: undefined,
      micTask: undefined,
      maxDurationMs: input.maxDurationMs ?? DEFAULT_MAX_DURATION_MS,
      path,
      paused: false,
      pausedAtMs: 0,
      pausedTotalMs: 0,
      pending: [],
      sampleRate: tap.sampleRate,
      sawSignal: false,
      sink: undefined,
      source: input.source,
      startedAtMs,
      archiveAtMs: meeting?.archiveAtMs ?? startedAtMs,
      platform: meeting?.platform,
      stopped: false,
      tap,
    };
    this.#active = capture;
    this.#level = 0;
    this.#levelPublishedAtMs = 0;
    this.#publish({ reason: undefined });

    try {
      // Frames start arriving the moment the tap opens, so they queue until the
      // sink exists rather than being dropped on the floor.
      const sink = await WavSink.open({
        channels: tap.channels,
        path,
        sampleRate: tap.sampleRate,
      });
      // A late open stays owned until cancellation drains.
      if (this.#startCancelled) {
        await sink.discard();
        return this.#snapshot();
      }
      capture.sink = sink;
      const pending = capture.pending.splice(0, capture.pending.length);
      for (const frames of pending) this.#ingest(capture, frames);
      if (input.microphone && !this.#startCancelled && !this.#startStopRequested) {
        await this.#changeMicrophone(capture, "default");
      }
      if (!this.#startCancelled) this.#publish({ status: "recording" });
    } catch (error) {
      await this.#teardown(capture);
      if (this.#active === capture) this.#active = undefined;
      if (this.#startCancelled) return this.#snapshot();
      return this.#publish({ reason: startFailureReason(error), status: "idle" });
    }

    return this.#snapshot();
  }

  async stop(
    _input: AudioCaptureStopInput,
    afterSaved = this.#onSaved
  ): Promise<AudioCaptureStopResult> {
    const admission = getCurrentNativeSessionAdmission();
    if (this.#starting && this.#startOwnerUserId === admission.principalUserId) {
      this.#startStopRequested = true;
    }
    if (this.#active && this.#active.ownerUserId === admission.principalUserId) {
      this.#active.micAbort?.abort();
    }
    // Stop and close preserve captured audio; cancel discards it.
    await this.#starting?.catch(() => undefined);
    const capture = this.#active;
    if (!capture) return { status: "unavailable" };
    if (capture.ownerUserId !== admission.principalUserId) {
      return {
        status: "unavailable",
        reason: "Sign in to the account that started this recording to save it.",
      };
    }

    // Claiming the stop admits exactly one finalizer.
    this.#publish({ status: "finalizing" });
    const endedAtMs = this.#clock.now();
    this.#stopTap(capture);
    this.#active = undefined;
    const micSummary = await this.#finishMicrophone(capture);

    let summary;
    try {
      summary = await capture.sink?.finalize();
    } catch {
      await rm(capture.path, { force: true });
      this.#publish({ reason: "The recording could not be written.", status: "idle" });
      return { status: "unavailable" };
    }

    if (summary && summary.byteLength > 0 && micSummary && micSummary.byteLength > 0) {
      try {
        summary = await this.#mixMicrophone(capture, summary.sampleRate);
      } catch (error) {
        // The system track is still a valid recording on its own.
        this.#publish({ reason: `Microphone mix failed: ${describeError(error)}` });
      }
    }
    await rm(capture.micPath, { force: true }).catch(() => undefined);

    if (!summary || summary.byteLength === 0) {
      await rm(capture.path, { force: true });
      this.#publish({ reason: "The recording captured no audio.", status: "idle" });
      return { status: "unavailable" };
    }

    let encodedPath: string;
    try {
      encodedPath = await this.#encoder.encode(capture.path);
    } catch (error) {
      this.#logger?.warn("Recording compression failed.", {
        sampleRate: summary.sampleRate,
        channels: summary.channels,
        byteLength: summary.byteLength,
        durationMs: summary.durationMs,
        ...encoderFailure(error),
      });
      const reason =
        "The recording could not be compressed. The WAV is retained in Comma's local recordings folder on this device.";
      this.#publish({ reason, status: "idle" });
      return { reason, status: "unavailable" };
    }

    try {
      const saved = await this.#drive.save(
        encodedPath,
        capture.driveTarget,
        capture.archiveAtMs,
        capture.platform === undefined
          ? undefined
          : { platform: capture.platform, startedAtMs: capture.startedAtMs, endedAtMs }
      );
      // Ack -> Cleanup. Cleanup failure leaves a spare copy;
      // it cannot turn a confirmed Drive save into a reported failure.
      await rm(capture.path, { force: true }).catch(() => undefined);
      const recording = {
        channels: summary.channels,
        durationMs: summary.durationMs,
        ...saved,
        sampleRate: summary.sampleRate,
      };
      // Background consumers use the confirmed Drive copy, not the encoder scratch
      // file. A saved meeting journal can retry this path after callback failure
      // or restart, even after the scratch file is removed.
      if (afterSaved) {
        void Promise.resolve()
          .then(() =>
            afterSaved(
              recording,
              capture.driveTarget,
              join(capture.driveTarget.localRoot, recording.driveFile.path)
            )
          )
          .catch(() => console.warn("Recording transcription did not complete."))
          .finally(() => rm(encodedPath, { force: true }).catch(() => undefined));
      } else {
        await rm(encodedPath, { force: true }).catch(() => undefined);
      }
      return {
        recording,
        status: "ready",
      };
    } catch (error) {
      this.#logger?.warn(
        capture.driveTarget.localOnly
          ? "Recording save to local recordings folder failed."
          : "Recording save to Drive failed.",
        {
          error: describeError(error),
        }
      );
      const reason = capture.driveTarget.localOnly
        ? "The recording could not be saved. The WAV and M4A are retained in Comma's local recordings folder on this device."
        : "The recording could not be saved to Drive. The WAV and M4A are retained in Comma's local recordings folder on this device.";
      // Failure retains the completed file without retrying Put.
      this.#publish({ reason, status: "idle" });
      return { reason, status: "unavailable" };
    } finally {
      if (this.#status !== "idle") this.#publish({ status: "idle" });
    }
  }

  async openSaved(
    input: AudioCaptureOpenSavedInput
  ): Promise<AudioCaptureOpenSavedResult> {
    getCurrentNativeSessionAdmission();
    return this.#drive.open(input.driveFile);
  }

  async cancel(): Promise<AudioCaptureState> {
    if (this.#cancelling) return this.#cancelling;
    const cancelling = this.#cancel();
    this.#cancelling = cancelling;
    try {
      return await cancelling;
    } finally {
      this.#cancelling = undefined;
    }
  }

  async #cancel(): Promise<AudioCaptureState> {
    // Cancel invalidates admission even before a tap exists.
    this.#startCancelled = true;
    this.#startAbort?.abort();
    const capture = this.#active;
    if (!capture && !this.#starting) return this.#snapshot();
    this.#publish({ status: "finalizing" });
    this.#active = undefined;
    if (capture) this.#stopTap(capture);
    // Do not report cleanup complete while a late sink/helper can still open.
    await this.#starting?.catch(() => undefined);
    if (capture) await this.#teardown(capture);
    return this.#publish({ reason: undefined, status: "idle" });
  }

  /**
   * Holds the recording without releasing the tap or the microphone helper:
   * frames are dropped rather than written, so the bytes-derived duration
   * freezes and both tracks stay aligned on resume.
   */
  async pause(): Promise<AudioCaptureState> {
    const capture = this.#active;
    if (!capture || this.#status !== "recording") return this.#snapshot();
    capture.paused = true;
    capture.pausedAtMs = this.#clock.now();
    capture.micLevel = 0;
    this.#level = 0;
    return this.#publish({ status: "paused" });
  }

  async resume(): Promise<AudioCaptureState> {
    const capture = this.#active;
    if (!capture || this.#status !== "paused") return this.#snapshot();
    capture.pausedTotalMs += Math.max(0, this.#clock.now() - capture.pausedAtMs);
    this.#alignTracks(capture);
    capture.paused = false;
    return this.#publish({ status: "recording" });
  }

  /**
   * The system tap and the microphone helper deliver chunks on unrelated
   * cadences, so each side drops a different amount of audio around a pause.
   * Pad the shorter track with silence so both resume from the same instant;
   * otherwise the offset would accumulate across pauses and the mix would
   * drift. Both sinks share one input and one output rate.
   */
  #alignTracks(capture: ActiveCapture, pendingMicInputFrames = 0) {
    const system = capture.sink;
    const mic = capture.micSink;
    if (!system || !mic) return;
    const pendingOutputSamples =
      pendingMicInputFrames > 0
        ? Math.round(
            (pendingMicInputFrames * system.outputSampleRate) / capture.sampleRate
          )
        : 0;
    const deltaSamples =
      system.byteLength / 2 - pendingOutputSamples - mic.byteLength / 2;
    if (deltaSamples === 0) return;
    const frames = Math.round(
      (Math.abs(deltaSamples) * capture.sampleRate) / system.outputSampleRate
    );
    if (frames <= 0) return;
    if (deltaSamples > 0) mic.write(new Float32Array(frames));
    else if (pendingMicInputFrames === 0)
      system.write(new Float32Array(frames * capture.channels));
  }

  #monotonicNowMs() {
    return this.#clock.monotonicNowMs?.() ?? this.#clock.now();
  }

  #waitAbortable(ms: number, signal: AbortSignal): Promise<void> {
    if (signal.aborted) return Promise.reject(new MicrophoneStartAbortedError());
    if (ms <= 0) return Promise.resolve();
    return new Promise<void>((resolve, reject) => {
      const onAbort = () => {
        cancelTimer();
        reject(new MicrophoneStartAbortedError());
      };
      const cancelTimer = this.#clock.setTimer(ms, () => {
        signal.removeEventListener("abort", onAbort);
        resolve();
      });
      signal.addEventListener("abort", onAbort, { once: true });
    });
  }

  /**
   * Releases the audio tap on Main exit while preserving any captured audio on
   * disk as a finalized WAVE file so an unexpected quit or update never erases
   * an in-flight meeting recording.
   */
  async close() {
    this.#closed = true;
    this.#startCancelled = true;
    this.#startAbort?.abort();
    const capture = this.#active;
    if (!capture && !this.#starting) return;
    this.#publish({ status: "finalizing" });
    this.#active = undefined;
    if (capture) this.#stopTap(capture);
    await this.#starting?.catch(() => undefined);
    if (capture) await this.#teardownPreservingAudio(capture);
    this.#publish({ reason: undefined, status: "idle" });
  }

  async #teardownPreservingAudio(capture: ActiveCapture) {
    capture.micGeneration += 1;
    capture.micAbort?.abort();
    capture.micAbort = undefined;
    capture.micLevel = 0;
    const micSession = capture.micSession;
    capture.micSession = undefined;
    await micSession?.stop().catch(() => undefined);
    await capture.micTask?.catch(() => undefined);
    for (const sink of [capture.sink, capture.micSink]) {
      if (!sink) continue;
      if (sink.byteLength > 0) {
        await sink.finalize().catch(() => undefined);
      } else {
        await sink.discard().catch(() => undefined);
      }
    }
    capture.sink = undefined;
    capture.micSink = undefined;
  }

  async microphones(): Promise<AudioCaptureMicrophones> {
    if (!this.#microphone?.available()) return { devices: [] };
    return this.#microphone.devices();
  }

  async selectMicrophone(
    input: AudioCaptureSelectMicrophoneInput
  ): Promise<AudioCaptureState> {
    const admission = getCurrentNativeSessionAdmission();
    const capture = this.#active;
    if (!capture || capture.stopped || this.#starting)
      throw new Error("No recording is available to change.");
    if (capture.ownerUserId !== admission.principalUserId)
      throw new Error("Sign in to the account that started this recording.");
    if (capture.micTask) {
      if (!capture.micRecoveryInProgress) {
        throw new Error("The microphone is still changing.");
      }
      // A manual device pick always preempts an in-flight background recovery.
      capture.micRecoveryInProgress = false;
      capture.micGeneration += 1;
      capture.micAbort?.abort();
      this.#publish({});
      await capture.micTask.catch(() => undefined);
      if (capture.stopped || this.#active !== capture) {
        throw new Error("No recording is available to change.");
      }
    }
    capture.micRecoveryAttempts = 0;
    await this.#changeMicrophone(capture, input.deviceId);
    return this.#snapshot();
  }

  /** One transition: retire callbacks before stopping the helper. */
  #changeMicrophone(
    capture: ActiveCapture,
    deviceId: string | null,
    options?: {
      delayMs?: number;
      forceDirect?: boolean;
      isRecovery?: boolean;
    }
  ): Promise<void> {
    const isRecovery = options?.isRecovery ?? false;
    capture.micRecoveryInProgress = isRecovery;
    const task = this.#replaceMicrophone(capture, deviceId, options);
    capture.micTask = task;
    this.#publish({});
    return task.finally(() => {
      if (capture.micTask === task) {
        capture.micTask = undefined;
        capture.micRecoveryInProgress = false;
      }
      if (this.#active === capture) this.#publish({});
    });
  }

  #tryScheduleMicRecovery(
    capture: ActiveCapture,
    deviceId: string,
    error: MicrophoneRestartError,
    alreadyForcedDirect: boolean
  ): boolean {
    if (error.mode === "direct") {
      if (alreadyForcedDirect) return false;
      void this.#changeMicrophone(capture, deviceId, {
        forceDirect: true,
        isRecovery: true,
      });
      return true;
    }
    const firstFrameAt = capture.micSessionFirstFrameAtMs;
    const lastFrameAt = capture.micSessionLastFrameAtMs;
    capture.micSessionFirstFrameAtMs = undefined;
    capture.micSessionLastFrameAtMs = undefined;
    if (
      firstFrameAt !== undefined &&
      lastFrameAt !== undefined &&
      lastFrameAt - firstFrameAt >= MIC_RECOVERY_STABLE_MS
    ) {
      capture.micRecoveryAttempts = 0;
    }
    if (capture.micRecoveryAttempts >= MAX_MIC_RECOVERY_ATTEMPTS) {
      return false;
    }
    capture.micRecoveryAttempts += 1;
    void this.#changeMicrophone(capture, deviceId, {
      delayMs: MIC_RECOVERY_DELAY_MS,
      forceDirect: true,
      isRecovery: true,
    });
    return true;
  }

  async #replaceMicrophone(
    capture: ActiveCapture,
    deviceId: string | null,
    options?: {
      delayMs?: number;
      forceDirect?: boolean;
      isRecovery?: boolean;
    }
  ): Promise<void> {
    const generation = ++capture.micGeneration;
    capture.micAbort?.abort();
    capture.micAbort = undefined;
    capture.microphone = "off";
    capture.micLevel = 0;
    capture.micSessionFirstFrameAtMs = undefined;
    capture.micSessionLastFrameAtMs = undefined;
    const previous = capture.micSession;
    capture.micSession = undefined;
    await previous?.stop();
    if (capture.stopped || capture.micGeneration !== generation) return;
    if (deviceId === null) {
      capture.microphoneDeviceId = undefined;
      return;
    }
    const microphone = this.#microphone;
    if (!microphone?.available()) {
      capture.microphone = "unavailable";
      return;
    }
    const forceDirect = options?.forceDirect ?? false;
    const isRecovery = options?.isRecovery ?? false;
    try {
      // Append to the same mic track across device changes; earlier speech is retained.
      capture.micSink ??= await WavSink.open({
        channels: 1,
        path: capture.micPath,
        sampleRate: capture.sampleRate,
      });
      if (
        capture.stopped ||
        this.#startStopRequested ||
        capture.micGeneration !== generation
      ) {
        return;
      }
      const micAbort = new AbortController();
      capture.micAbort = micAbort;
      let accepting = false;
      const pendingSessionFrames: Float32Array[] = [];
      let failed: Error | undefined;
      let session: MicrophoneSession | undefined;
      try {
        if (options?.delayMs && options.delayMs > 0) {
          await this.#waitAbortable(options.delayMs, micAbort.signal);
          if (
            capture.stopped ||
            this.#startStopRequested ||
            capture.micGeneration !== generation
          ) {
            return;
          }
        }
        session = await microphone.start({
          deviceId,
          ...(forceDirect ? { forceDirect: true } : {}),
          sampleRate: capture.sampleRate,
          signal: micAbort.signal,
          onError: (error) => {
            if (capture.stopped || capture.micGeneration !== generation) return;
            accepting = false;
            failed = error;
            if (
              error instanceof MicrophoneRestartError &&
              this.#active === capture &&
              session !== undefined &&
              capture.micSession === session &&
              this.#tryScheduleMicRecovery(capture, deviceId, error, forceDirect)
            ) {
              return;
            }
            capture.microphone = "unavailable";
            if (this.#active === capture)
              this.#publish({
                reason: `Microphone stopped: ${error.message}`.slice(0, 200),
              });
          },
          onFrames: (frames) => {
            if (capture.stopped || capture.micGeneration !== generation) return;
            if (!accepting) {
              // Buffer first-chunk frames delivered between `ready` and promise
              // continuation so Process B's opening audio is never dropped.
              if (!capture.paused) pendingSessionFrames.push(frames);
              return;
            }
            if (capture.paused) return;
            if (frames.length > 0) {
              const now = this.#monotonicNowMs();
              capture.micSessionFirstFrameAtMs ??= now;
              capture.micSessionLastFrameAtMs = now;
            }
            capture.micSink?.write(frames);
            capture.micLevel = Math.max(
              frameLevel(frames),
              capture.micLevel * LEVEL_RELEASE
            );
          },
        });
      } finally {
        if (capture.micAbort === micAbort) capture.micAbort = undefined;
      }
      // Stop/cancel may have won while the helper was opening. Never revive it.
      if (capture.stopped || capture.micGeneration !== generation) {
        await session.stop();
        return;
      }
      const flushPendingFrames = () => {
        const pending = pendingSessionFrames.splice(0, pendingSessionFrames.length);
        const pendingSamples = pending.reduce((sum, chunk) => sum + chunk.length, 0);
        this.#alignTracks(capture, pendingSamples);
        if (capture.paused) return;
        for (const frames of pending) {
          if (frames.length > 0) {
            const now = this.#monotonicNowMs();
            capture.micSessionFirstFrameAtMs ??= now;
            capture.micSessionLastFrameAtMs = now;
          }
          capture.micSink?.write(frames);
          capture.micLevel = Math.max(
            frameLevel(frames),
            capture.micLevel * LEVEL_RELEASE
          );
        }
      };
      if (failed) {
        if (
          failed instanceof MicrophoneRestartError &&
          pendingSessionFrames.length > 0
        ) {
          flushPendingFrames();
        }
        await session.stop();
        if (
          failed instanceof MicrophoneRestartError &&
          this.#active === capture &&
          this.#tryScheduleMicRecovery(capture, deviceId, failed, forceDirect)
        ) {
          return;
        }
        throw failed;
      }
      flushPendingFrames();
      capture.micSession = session;
      capture.microphoneDeviceId = deviceId;
      capture.microphone = "on";
      accepting = true;
      this.#publish({ reason: undefined });
    } catch (error) {
      if (
        capture.stopped ||
        capture.micGeneration !== generation ||
        this.#active !== capture ||
        error instanceof MicrophoneStartAbortedError
      ) {
        return;
      }
      if (
        isRecovery &&
        !(error instanceof MicrophoneDeniedError) &&
        capture.micRecoveryAttempts < MAX_MIC_RECOVERY_ATTEMPTS
      ) {
        capture.micRecoveryAttempts += 1;
        await this.#replaceMicrophone(capture, deviceId, {
          delayMs: MIC_RECOVERY_DELAY_MS * 2,
          forceDirect: true,
          isRecovery: true,
        });
        return;
      }
      capture.microphone = "unavailable";
      this.#publish({
        reason: `Microphone unavailable: ${describeError(error)}`.slice(0, 200),
      });
    }
  }

  /** Stops the helper and closes the microphone track; returns its summary. */
  async #finishMicrophone(capture: ActiveCapture) {
    await capture.micTask?.catch(() => undefined);
    const session = capture.micSession;
    capture.micSession = undefined;
    if (session) await session.stop().catch(() => undefined);
    const sink = capture.micSink;
    capture.micSink = undefined;
    if (!sink) return undefined;
    try {
      return await sink.finalize();
    } catch {
      return undefined;
    }
  }

  /**
   * Replaces the system track with the average of system + microphone. Both
   * sinks were opened with the same input rate, so they share an output rate
   * and mix sample for sample without resampling.
   */
  async #mixMicrophone(capture: ActiveCapture, sampleRate: number) {
    const [system, microphone] = await Promise.all([
      readWavPcm(capture.path),
      readWavPcm(capture.micPath),
    ]);
    const mixed = mixMono(system, microphone);
    const mixedPath = capture.path.replace(/\.wav$/, ".mixed.wav");
    const sink = await WavSink.open({ channels: 1, path: mixedPath, sampleRate });
    sink.write(mixed.samples);
    const summary = await sink.finalize();
    await rename(mixedPath, capture.path);
    return summary;
  }

  #ingest(capture: ActiveCapture, frames: Float32Array) {
    const sink = capture.sink;
    if (!sink || capture.stopped || capture.paused) return;
    sink.write(frames);
    const level = frameLevel(frames);
    this.#level = Math.max(level, this.#level * LEVEL_RELEASE);

    const elapsedMs = this.#clock.now() - capture.startedAtMs - capture.pausedTotalMs;
    if (this.#access !== "unknown") {
      // The operating system's answer stands. The tap's frames cannot stand in
      // for it: they also carry the default microphone, so a tap without the
      // grant is not silent.
      if (this.#access === "undecided") this.#recheckSystemAudioAccess();
    } else if (level > 0 && !capture.sawSignal) {
      capture.sawSignal = true;
      if (this.#permission !== "granted") {
        this.#permission = "granted";
        this.#publish({});
      }
    } else if (
      !capture.sawSignal &&
      this.#permission === "unknown" &&
      elapsedMs >= SILENCE_SUSPECT_MS
    ) {
      // The tap delivers silence rather than an error when macOS has not
      // granted system audio recording; surface it so the UI can point at the
      // privacy pane instead of showing a flat waveform forever.
      this.#permission = "suspected_denied";
      this.#publish({});
    }
    if (elapsedMs >= capture.maxDurationMs || sink.byteLength >= MAX_RECORDING_BYTES) {
      this.#capTap(capture, "The recording reached its length limit.");
      return;
    }

    const nowMs = this.#clock.now();
    if (nowMs - this.#levelPublishedAtMs < LEVEL_PUBLISH_INTERVAL_MS) return;
    this.#levelPublishedAtMs = nowMs;
    this.#publish({});
  }

  /** Stops the tap but keeps the session open so `stop` can still claim it. */
  #capTap(capture: ActiveCapture, reason: string) {
    if (capture.capped) return;
    capture.capped = true;
    this.#stopTap(capture);
    this.#publish({ reason });
  }

  #stopTap(capture: ActiveCapture) {
    capture.micAbort?.abort();
    capture.micAbort = undefined;
    if (capture.stopped) return;
    capture.stopped = true;
    try {
      capture.tap.stop();
    } catch {
      /* A tap that refuses to stop is already gone. */
    }
  }

  async #teardown(capture: ActiveCapture) {
    this.#stopTap(capture);
    await this.#finishMicrophone(capture).catch(() => undefined);
    await rm(capture.micPath, { force: true }).catch(() => undefined);
    if (capture.sink) {
      await capture.sink.discard().catch(() => undefined);
      return;
    }
    await rm(capture.path, { force: true }).catch(() => undefined);
  }

  /** Reads the operating system's grant; an unreadable grant changes nothing. */
  #readSystemAudioAccess(): Promise<void> {
    const read = this.#systemAudioAccess;
    if (!read) return Promise.resolve();
    this.#accessReading ??= (async () => {
      let access: SystemAudioAccess = "unknown";
      try {
        access = await read();
      } catch {
        /* an unreadable grant is unknown */
      }
      this.#accessReadAtMs = this.#clock.now();
      this.#access = access;
      if (access === "unknown") return;
      const permission =
        access === "granted"
          ? "granted"
          : access === "denied"
            ? "suspected_denied"
            : "unknown";
      if (permission === this.#permission) return;
      this.#permission = permission;
      this.#publish({});
    })().finally(() => {
      this.#accessReading = undefined;
    });
    return this.#accessReading;
  }

  /** The person may answer macOS's prompt at any time while the tap runs. */
  #recheckSystemAudioAccess() {
    if (this.#accessReading) return;
    if (this.#clock.now() - this.#accessReadAtMs < SYSTEM_AUDIO_ACCESS_RECHECK_MS)
      return;
    void this.#readSystemAudioAccess();
  }

  async #resolveNative() {
    if (this.#available === false) return undefined;
    const native = await this.#loadNative();
    this.#available = Boolean(native);
    if (!native) {
      this.#status = "unavailable";
      this.#reason = "Audio capture is unavailable in this runtime.";
    } else if (this.#status === "unavailable") {
      this.#status = "idle";
      this.#reason = undefined;
    }
    return native;
  }

  #publish(patch: {
    reason?: string | undefined;
    status?: AudioCaptureState["status"];
  }) {
    if ("reason" in patch) this.#reason = patch.reason;
    if (patch.status) this.#status = patch.status;
    if (patch.status === "idle") this.#level = 0;
    this.#revision += 1;
    const snapshot = this.#snapshot();
    this.#onStateChanged(snapshot);
    return snapshot;
  }

  #snapshot(): AudioCaptureState {
    const capture = this.#active;
    return {
      available: this.#available ?? false,
      capped: capture?.capped ?? false,
      channels: capture ? 1 : 0,
      durationMs: capture?.sink?.durationMs ?? 0,
      level:
        this.#status === "recording"
          ? Math.max(this.#level, capture?.micLevel ?? 0)
          : 0,
      microphone: capture?.microphone ?? "off",
      microphoneChanging: Boolean(capture?.micTask && !capture.micRecoveryInProgress),
      ...(capture?.microphoneDeviceId
        ? { microphoneDeviceId: capture.microphoneDeviceId }
        : {}),
      permission: this.#permission,
      ...(this.#reason ? { reason: this.#reason } : {}),
      revision: this.#revision,
      sampleRate: capture?.sink?.outputSampleRate ?? 0,
      ...(capture ? { source: capture.source } : {}),
      status: this.#status,
    };
  }
}

function describeError(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

/** The helper's exit and its last JSON `{"event":"error","message":...}` stderr line. */
function encoderFailure(error: unknown): Record<string, unknown> {
  const failure = (error ?? {}) as {
    code?: unknown;
    killed?: unknown;
    signal?: unknown;
    stderr?: unknown;
  };
  const stderr = typeof failure.stderr === "string" ? failure.stderr.trim() : "";
  return {
    ...(failure.code !== undefined ? { code: failure.code } : {}),
    ...(failure.signal ? { signal: failure.signal } : {}),
    ...(failure.killed !== undefined ? { killed: failure.killed } : {}),
    ...helperOutput(stderr),
    error: describeError(error),
  };
}

function helperOutput(stderr: string): Record<string, string> {
  if (!stderr) return {};
  for (const line of stderr.split("\n").toReversed()) {
    try {
      const { message } = JSON.parse(line) as { message?: unknown };
      if (typeof message === "string") return { helperMessage: message.slice(0, 500) };
    } catch {
      // Not one of the helper's JSON event lines.
    }
  }
  return { stderr: stderr.slice(0, 500) };
}

function recordingFileName(startedAtMs: number) {
  const stamp = new Date(startedAtMs)
    .toISOString()
    .replace(/[:.]/g, "-")
    .replace(/Z$/, "");
  return `comma-recording-${stamp}-${randomUUID()}.wav`;
}

function startFailureReason(error: unknown) {
  const message = error instanceof Error ? error.message : String(error);
  return message.trim().slice(0, 200) || "The system audio tap could not be opened.";
}
