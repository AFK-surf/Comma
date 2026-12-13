import {
  buildDictationSocketUrl,
  DICTATION_BATCH_MAX_DURATION_MS,
  DICTATION_BATCH_MAX_SAMPLES,
  DICTATION_LIVE_BACKLOG_MAX_SAMPLES,
  DICTATION_LIVE_CONNECT_TIMEOUT_MS,
  DICTATION_LIVE_FINALIZE_TIMEOUT_MS,
  DICTATION_LIVE_MAX_DURATION_MS,
  DICTATION_MP4_MIME_CANDIDATES,
  DICTATION_STREAM_CHUNK_SAMPLES,
  DICTATION_TARGET_SAMPLE_RATE,
  DICTATION_TICKET_TIMEOUT_MS,
  encodePcm16ToM4a,
  mergeDictationSegments,
  parseDictationSocketFrame,
  resampleTo16kPcm16,
  type DictationCaretRange,
} from "@comma/core/chat";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import type { AiInputVoicePhase } from "@comma/ui/components/ai-input";

export type DictationErrorKind =
  | "empty"
  | "failed"
  | "interrupted"
  | "mic-failed"
  | "permission"
  | "unavailable";

export interface DictationSnapshot {
  liveTranscript: string | undefined;
  /** True while the microphone is still initializing (timer paused at 0:00, resting dots). */
  pending: boolean;
  phase: AiInputVoicePhase;
  voiceLevel: number | undefined;
}

export interface DictationTicketResult {
  ticket: string;
  url: string;
}

export interface DictationControllerDeps {
  /** Synchronous preflight check before entering recording (enabled, desktop prompt, voice call, mic API). */
  beforeStart: () => boolean;
  fetchTicket: () => Promise<DictationTicketResult | null>;
  onError: (kind: DictationErrorKind) => void;
  onInsert: (text: string, caret?: DictationCaretRange) => void;
  readCaret: () => DictationCaretRange | undefined;
  transcribeBatch: (audio: Uint8Array) => Promise<string>;
}

const IDLE_SNAPSHOT: DictationSnapshot = {
  liveTranscript: undefined,
  pending: false,
  phase: "idle",
  voiceLevel: undefined,
};

const RECORDER_STOP_TIMEOUT_MS = 500;

type LiveChannelState = "waiting" | "on" | "off";

interface ActiveDictationRun {
  audioContext: AudioContext | null;
  batchChunks: Blob[];
  batchPcm: Int16Array[];
  batchPcmSamples: number;
  batchPcmTruncated: boolean;
  cancelled: boolean;
  caret: DictationCaretRange | undefined;
  connectTimer: CancelUiTimer | null;
  liveDone: boolean;
  liveDoneResolve: (() => void) | null;
  liveEnded: boolean;
  liveFailed: boolean;
  liveState: LiveChannelState;
  liveWaitResolve: (() => void) | null;
  maxTimer: CancelUiTimer | null;
  mode: "live" | "batch";
  pendingPcm: number[];
  processor: ScriptProcessorNode | null;
  recorder: MediaRecorder | null;
  recordingStartedAt: number;
  runId: number;
  segments: Map<number, string>;
  socket: WebSocket | null;
  socketOpen: boolean;
  source: MediaStreamAudioSourceNode | null;
  status: "acquiring-mic" | "recording" | "transcribing";
  stream: MediaStream | null;
  ticketSettled: boolean;
  ticketTimer: CancelUiTimer | null;
  ticketUnavailable: boolean;
}

function pickMp4MimeType(): string | undefined {
  if (typeof MediaRecorder === "undefined") return undefined;
  for (const candidate of DICTATION_MP4_MIME_CANDIDATES) {
    if (MediaRecorder.isTypeSupported(candidate)) return candidate;
  }
  return undefined;
}

function isPermissionDeniedError(error: unknown): boolean {
  if (!(error instanceof Error)) return false;
  return (
    error.name === "NotAllowedError" ||
    error.name === "PermissionDeniedError" ||
    error.name === "SecurityError"
  );
}

function stopStreamTracks(stream: MediaStream | null): void {
  if (!stream) return;
  for (const track of stream.getTracks()) {
    try {
      track.stop();
    } catch {
      // Ignore already-stopped media tracks.
    }
  }
}

function stopCaptureNodes(run: ActiveDictationRun): void {
  run.maxTimer?.();
  run.maxTimer = null;
  try {
    run.processor?.disconnect();
  } catch {
    // Ignore already-disconnected audio nodes.
  }
  run.processor = null;
  try {
    run.source?.disconnect();
  } catch {
    // Ignore already-disconnected audio nodes.
  }
  run.source = null;
}

function stopStreamAndContext(run: ActiveDictationRun): void {
  stopStreamTracks(run.stream);
  run.stream = null;
  if (run.audioContext) {
    void run.audioContext.close().catch(() => undefined);
    run.audioContext = null;
  }
}

function closeSocket(socket: WebSocket | null): void {
  if (!socket) return;
  try {
    if (
      socket.readyState === WebSocket.OPEN ||
      socket.readyState === WebSocket.CONNECTING
    ) {
      socket.close(1000);
    }
  } catch {
    // Ignore socket close errors.
  }
}

async function stopRecorderSafely(recorder: MediaRecorder | null): Promise<void> {
  if (!recorder || recorder.state === "inactive") return;
  await new Promise<void>((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      cancelTimeout();
      resolve();
    };
    const cancelTimeout = uiClock.after(RECORDER_STOP_TIMEOUT_MS, finish);
    recorder.addEventListener("stop", finish, { once: true });
    try {
      recorder.stop();
    } catch {
      finish();
    }
  });
}

function teardownRun(run: ActiveDictationRun | null): void {
  if (!run) return;
  run.cancelled = true;
  run.liveState = "off";
  run.ticketTimer?.();
  run.ticketTimer = null;
  run.connectTimer?.();
  run.connectTimer = null;
  stopCaptureNodes(run);
  if (run.recorder && run.recorder.state !== "inactive") {
    try {
      run.recorder.stop();
    } catch {
      // Ignore recorder stop errors during teardown.
    }
  }
  run.recorder = null;
  run.batchPcm.length = 0;
  run.batchPcmSamples = 0;
  run.batchPcmTruncated = false;
  stopStreamAndContext(run);
  closeSocket(run.socket);
  run.socket = null;
  const waitResolve = run.liveWaitResolve;
  run.liveWaitResolve = null;
  waitResolve?.();
  const doneResolve = run.liveDoneResolve;
  run.liveDoneResolve = null;
  doneResolve?.();
}

/**
 * Pure, framework-agnostic composer dictation session controller.
 *
 * Decouples local audio capture from live ticket/WebSocket setup:
 * 1. While the microphone is initializing (`acquiring-mic`), the recording strip
 *    mounts immediately with `pending: true` (timer paused at 0:00, resting dots,
 *    prompt inert so the captured caret never goes stale, Esc/hold-release active).
 * 2. The moment `getUserMedia` resolves, capture starts immediately (`ScriptProcessor`
 *    feeding the live meter + bounded 64-frame PCM backlog, plus parallel `audio/mp4`
 *    `MediaRecorder` when supported or a 60 s capped 16 kHz PCM->M4A `sowt` buffer
 *    otherwise), and `pending` clears so timer ticking always implies audio is being
 *    captured for transcription.
 * 3. `fetchTicket` (2 s timeout) and `WebSocket` connect (3 s timeout) attach in
 *    parallel. Early confirmation with MP4 backup transcribes immediately via batch
 *    and never leaks a late socket; live drops fall back to batch with a remaining
 *    60 s budget (rescuing partial live segments if batch fails), or stop immediately
 *    and insert the complete live transcript with `interrupted` when the PCM->M4A
 *    buffer is already truncated past 60 s and live segments exist.
 */
export class DictationController {
  #deps: DictationControllerDeps;
  #listeners = new Set<() => void>();
  #run: ActiveDictationRun | null = null;
  #runId = 0;
  #snapshot: DictationSnapshot = IDLE_SNAPSHOT;

  constructor(deps: DictationControllerDeps) {
    this.#deps = deps;
  }

  setDeps(deps: DictationControllerDeps): void {
    this.#deps = deps;
  }

  subscribe = (listener: () => void): (() => void) => {
    this.#listeners.add(listener);
    return () => {
      this.#listeners.delete(listener);
    };
  };

  getSnapshot = (): DictationSnapshot => this.#snapshot;

  #emit(next: DictationSnapshot): void {
    if (
      next.phase === this.#snapshot.phase &&
      next.pending === this.#snapshot.pending &&
      next.liveTranscript === this.#snapshot.liveTranscript &&
      next.voiceLevel === this.#snapshot.voiceLevel
    ) {
      return;
    }
    this.#snapshot = next;
    for (const listener of this.#listeners) listener();
  }

  #isCurrent(run: ActiveDictationRun): boolean {
    return !run.cancelled && this.#run === run && this.#runId === run.runId;
  }

  #finishToIdle(run: ActiveDictationRun): void {
    if (this.#run === run) {
      this.#run = null;
    }
    teardownRun(run);
    this.#emit(IDLE_SNAPSHOT);
  }

  #scheduleMaxDuration(run: ActiveDictationRun, delayMs: number): void {
    run.maxTimer?.();
    run.maxTimer = uiClock.after(delayMs, () => {
      run.maxTimer = null;
      if (this.#isCurrent(run) && run.status === "recording") {
        void this.confirm();
      }
    });
  }

  #flushPendingPcm(run: ActiveDictationRun): void {
    const socket = run.socket;
    if (
      run.mode !== "live" ||
      run.liveState !== "on" ||
      run.liveFailed ||
      !run.socketOpen ||
      !socket ||
      socket.readyState !== WebSocket.OPEN
    ) {
      return;
    }
    while (run.pendingPcm.length >= DICTATION_STREAM_CHUNK_SAMPLES) {
      const slice = run.pendingPcm.splice(0, DICTATION_STREAM_CHUNK_SAMPLES);
      const frame = Int16Array.from(slice);
      socket.send(frame.buffer);
    }
  }

  #sendLiveEnd(run: ActiveDictationRun): void {
    const socket = run.socket;
    if (
      !socket ||
      run.liveFailed ||
      !run.socketOpen ||
      socket.readyState !== WebSocket.OPEN
    ) {
      return;
    }
    this.#flushPendingPcm(run);
    if (run.pendingPcm.length > 0) {
      const tail = Int16Array.from(run.pendingPcm.splice(0));
      socket.send(tail.buffer);
    }
    socket.send(JSON.stringify({ type: "end" }));
  }

  #abandonPendingLive(run: ActiveDictationRun): void {
    run.liveState = "off";
    run.mode = "batch";
    run.ticketTimer?.();
    run.ticketTimer = null;
    run.connectTimer?.();
    run.connectTimer = null;
    closeSocket(run.socket);
    run.socket = null;
    run.pendingPcm.length = 0;
  }

  #handleLiveFailure(run: ActiveDictationRun): void {
    if (!this.#isCurrent(run) || run.liveFailed) return;
    run.liveFailed = true;
    run.liveEnded = true;
    run.liveState = "off";
    run.ticketTimer?.();
    run.ticketTimer = null;
    run.connectTimer?.();
    run.connectTimer = null;
    closeSocket(run.socket);
    run.socket = null;

    const waitResolve = run.liveWaitResolve;
    run.liveWaitResolve = null;
    waitResolve?.();

    const doneResolve = run.liveDoneResolve;
    run.liveDoneResolve = null;
    doneResolve?.();

    if (run.status !== "recording") return;

    const elapsedMs = Math.max(0, uiClock.monotonic() - run.recordingStartedAt);
    const partial = mergeDictationSegments(run.segments);
    const pcmFallbackTruncated =
      !run.recorder &&
      (run.batchPcmTruncated || elapsedMs >= DICTATION_BATCH_MAX_DURATION_MS);
    if (
      (run.recorder && run.recorder.state !== "inactive") ||
      (!run.recorder && run.audioContext !== null && !(pcmFallbackTruncated && partial))
    ) {
      // Seamless fallback to the parallel MP4 backup recorder (or capped 60 s
      // PCM->M4A buffer when MediaRecorder lacks audio/mp4), capping remaining
      // time to 60 s.
      run.mode = "batch";
      run.pendingPcm.length = 0;
      const remainingMs = Math.max(0, DICTATION_BATCH_MAX_DURATION_MS - elapsedMs);
      if (remainingMs === 0) {
        void this.confirm();
      } else {
        this.#scheduleMaxDuration(run, remainingMs);
      }
      return;
    }

    // No active batch backup, or the 60 s PCM->M4A buffer is already truncated
    // while live segments exist: stop immediately and preserve the full live text.
    const caret = run.caret;
    const kind: DictationErrorKind = partial
      ? "interrupted"
      : run.ticketUnavailable
        ? "unavailable"
        : "failed";
    this.#finishToIdle(run);
    if (partial) {
      this.#deps.onInsert(partial, caret);
    }
    this.#deps.onError(kind);
  }

  #attachLiveSocket(run: ActiveDictationRun, ticket: DictationTicketResult): void {
    const wsUrl = buildDictationSocketUrl(ticket.url, ticket.ticket);
    const socket = new WebSocket(wsUrl);
    socket.binaryType = "arraybuffer";
    run.socket = socket;

    run.connectTimer = uiClock.after(DICTATION_LIVE_CONNECT_TIMEOUT_MS, () => {
      run.connectTimer = null;
      if (!this.#isCurrent(run) || run.socket !== socket || run.socketOpen) return;
      this.#handleLiveFailure(run);
    });

    socket.addEventListener("open", () => {
      if (
        !this.#isCurrent(run) ||
        run.liveState !== "waiting" ||
        run.liveFailed ||
        run.socket !== socket
      ) {
        closeSocket(socket);
        return;
      }
      run.connectTimer?.();
      run.connectTimer = null;
      run.socketOpen = true;
      run.liveState = "on";
      this.#flushPendingPcm(run);
      if (run.status === "transcribing") {
        this.#sendLiveEnd(run);
      }
      const waitResolve = run.liveWaitResolve;
      run.liveWaitResolve = null;
      waitResolve?.();
    });

    socket.addEventListener("message", (event) => {
      if (
        !this.#isCurrent(run) ||
        run.socket !== socket ||
        typeof event.data !== "string"
      ) {
        return;
      }
      const frame = parseDictationSocketFrame(event.data);
      if (!frame) return;
      if (frame.type === "partial" || frame.type === "final") {
        run.segments.set(frame.segment, frame.text);
        const merged = mergeDictationSegments(run.segments);
        this.#emit({
          ...this.#snapshot,
          liveTranscript: merged || undefined,
        });
      } else if (frame.type === "done") {
        run.liveDone = true;
        run.liveEnded = true;
        const doneResolve = run.liveDoneResolve;
        run.liveDoneResolve = null;
        doneResolve?.();
      } else if (frame.type === "error") {
        this.#handleLiveFailure(run);
      }
    });

    socket.addEventListener("error", () => {
      if (run.socket !== socket) return;
      this.#handleLiveFailure(run);
    });

    socket.addEventListener("close", () => {
      if (run.socket !== socket) return;
      if (!this.#isCurrent(run)) {
        run.liveEnded = true;
        const waitResolve = run.liveWaitResolve;
        run.liveWaitResolve = null;
        waitResolve?.();
        const doneResolve = run.liveDoneResolve;
        run.liveDoneResolve = null;
        doneResolve?.();
        return;
      }
      if (!run.liveDone) {
        this.#handleLiveFailure(run);
      } else {
        run.liveEnded = true;
        const doneResolve = run.liveDoneResolve;
        run.liveDoneResolve = null;
        doneResolve?.();
      }
    });
  }

  cancel = (): void => {
    this.#runId += 1;
    const current = this.#run;
    this.#run = null;
    teardownRun(current);
    this.#emit(IDLE_SNAPSHOT);
  };

  start = (): false | Promise<void> => {
    if (this.#run?.status === "acquiring-mic") {
      return Promise.resolve();
    }
    if (!this.#deps.beforeStart()) return false;

    // Tear down any existing run synchronously before starting a fresh one.
    if (this.#run) {
      teardownRun(this.#run);
      this.#run = null;
    }

    const canAttemptLive = typeof WebSocket !== "undefined";
    const runId = ++this.#runId;
    const run: ActiveDictationRun = {
      audioContext: null,
      batchChunks: [],
      batchPcm: [],
      batchPcmSamples: 0,
      batchPcmTruncated: false,
      cancelled: false,
      caret: this.#deps.readCaret(),
      connectTimer: null,
      liveDone: false,
      liveDoneResolve: null,
      liveEnded: false,
      liveFailed: false,
      liveState: canAttemptLive ? "waiting" : "off",
      liveWaitResolve: null,
      maxTimer: null,
      mode: canAttemptLive ? "live" : "batch",
      pendingPcm: [],
      processor: null,
      recorder: null,
      recordingStartedAt: 0,
      runId,
      segments: new Map(),
      socket: null,
      socketOpen: false,
      source: null,
      status: "acquiring-mic",
      stream: null,
      ticketSettled: false,
      ticketTimer: null,
      ticketUnavailable: false,
    };
    this.#run = run;
    // Enter the recording strip immediately with `pending: true` so the prompt
    // becomes inert at the exact moment the caret is read, Esc/hold-release work,
    // and the timer stays paused at 0:00 until audio capture actually starts.
    this.#emit({
      liveTranscript: undefined,
      pending: true,
      phase: "recording",
      voiceLevel: 0,
    });

    return this.#bootRun(run);
  };

  async #bootRun(run: ActiveDictationRun): Promise<void> {
    // Request a short-lived single-use ticket in parallel with opening the microphone.
    const ticketPromise =
      run.liveState === "waiting"
        ? this.#deps
            .fetchTicket()
            .then((result) => {
              run.ticketSettled = true;
              if (!result) run.ticketUnavailable = true;
              return result;
            })
            .catch(() => {
              run.ticketSettled = true;
              run.ticketUnavailable = true;
              return null;
            })
        : null;

    let stream: MediaStream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({
        audio: {
          autoGainControl: true,
          channelCount: 1,
          echoCancellation: true,
          noiseSuppression: true,
        },
      });
    } catch (error) {
      if (!this.#isCurrent(run)) return;
      this.#finishToIdle(run);
      this.#deps.onError(isPermissionDeniedError(error) ? "permission" : "mic-failed");
      return;
    }

    if (!this.#isCurrent(run)) {
      stopStreamTracks(stream);
      return;
    }
    run.stream = stream;

    try {
      const AudioCtx = window.AudioContext;
      if (!AudioCtx) {
        this.#finishToIdle(run);
        this.#deps.onError("unavailable");
        return;
      }

      const mp4Mime = pickMp4MimeType();

      const audioContext = new AudioCtx({
        latencyHint: "interactive",
        sampleRate: DICTATION_TARGET_SAMPLE_RATE,
      });
      run.audioContext = audioContext;
      const source = audioContext.createMediaStreamSource(stream);
      run.source = source;

      const processor = audioContext.createScriptProcessor(2048, 1, 1);
      run.processor = processor;

      if (mp4Mime) {
        try {
          const backupRecorder = new MediaRecorder(stream, { mimeType: mp4Mime });
          backupRecorder.addEventListener("dataavailable", (event) => {
            if (event.data.size > 0) run.batchChunks.push(event.data);
          });
          backupRecorder.start(250);
          run.recorder = backupRecorder;
        } catch {
          // Fall back to PCM->M4A batch capture when MediaRecorder fails to start.
        }
      }

      processor.addEventListener("audioprocess", (event) => {
        if (!this.#isCurrent(run) || run.status !== "recording") return;
        const input = event.inputBuffer.getChannelData(0);
        const { pcm, level } = resampleTo16kPcm16(input, audioContext.sampleRate);
        this.#emit({
          ...this.#snapshot,
          voiceLevel: level,
        });
        if (!run.recorder && pcm.length > 0) {
          if (run.batchPcmSamples + pcm.length > DICTATION_BATCH_MAX_SAMPLES) {
            run.batchPcmTruncated = true;
          }
          if (run.batchPcmSamples < DICTATION_BATCH_MAX_SAMPLES) {
            const remaining = DICTATION_BATCH_MAX_SAMPLES - run.batchPcmSamples;
            const chunk = pcm.length <= remaining ? pcm : pcm.slice(0, remaining);
            run.batchPcm.push(chunk);
            run.batchPcmSamples += chunk.length;
          }
        }
        if (run.liveState === "on" || run.liveState === "waiting") {
          for (let i = 0; i < pcm.length; i += 1) {
            run.pendingPcm.push(pcm[i]!);
          }
          if (run.liveState === "on") {
            this.#flushPendingPcm(run);
          } else if (run.pendingPcm.length > DICTATION_LIVE_BACKLOG_MAX_SAMPLES) {
            // Pre-connect backlog reached its bound: fall back to batch rather
            // than dropping the opening speech frames.
            this.#handleLiveFailure(run);
          }
        }
      });

      source.connect(processor);
      processor.connect(audioContext.destination);

      run.status = "recording";
      run.recordingStartedAt = uiClock.monotonic();
      this.#emit({
        liveTranscript: undefined,
        pending: false,
        phase: "recording",
        voiceLevel: 0,
      });
      this.#scheduleMaxDuration(
        run,
        run.liveState === "waiting"
          ? DICTATION_LIVE_MAX_DURATION_MS
          : DICTATION_BATCH_MAX_DURATION_MS
      );
    } catch {
      if (!this.#isCurrent(run)) {
        teardownRun(run);
        return;
      }
      this.#finishToIdle(run);
      this.#deps.onError("failed");
      return;
    }

    if (!ticketPromise) return;

    // Bound the wait for the ticket once audio capture is actively running.
    if (!run.ticketSettled && run.liveState === "waiting") {
      run.ticketTimer = uiClock.after(DICTATION_TICKET_TIMEOUT_MS, () => {
        run.ticketTimer = null;
        if (!this.#isCurrent(run) || run.liveState !== "waiting") return;
        this.#handleLiveFailure(run);
      });
    }

    const ticket = await ticketPromise;
    run.ticketTimer?.();
    run.ticketTimer = null;
    if (!this.#isCurrent(run) || run.liveState !== "waiting") return;

    if (!ticket?.url || !ticket?.ticket) {
      run.ticketUnavailable = true;
      this.#handleLiveFailure(run);
      return;
    }

    try {
      this.#attachLiveSocket(run, ticket);
    } catch {
      this.#handleLiveFailure(run);
    }
  }

  async #waitForLiveOpenOrFail(run: ActiveDictationRun): Promise<LiveChannelState> {
    if (run.liveState !== "waiting") return run.liveState;
    await new Promise<void>((resolve) => {
      run.liveWaitResolve = resolve;
    });
    return run.liveState;
  }

  async #waitForLiveDone(run: ActiveDictationRun): Promise<void> {
    const socket = run.socket;
    if (
      !socket ||
      run.liveEnded ||
      run.liveDone ||
      (socket.readyState !== WebSocket.OPEN &&
        socket.readyState !== WebSocket.CONNECTING)
    ) {
      return;
    }
    await new Promise<void>((resolve) => {
      const cancelTimeout = uiClock.after(DICTATION_LIVE_FINALIZE_TIMEOUT_MS, () => {
        run.liveDoneResolve = null;
        resolve();
      });
      run.liveDoneResolve = () => {
        cancelTimeout();
        resolve();
      };
    });
  }

  async #finalizeLiveOrFallback(run: ActiveDictationRun): Promise<void> {
    const liveTranscript = mergeDictationSegments(run.segments);
    if (liveTranscript) {
      const caret = run.caret;
      this.#finishToIdle(run);
      this.#deps.onInsert(liveTranscript, caret);
      return;
    }

    if (run.liveFailed && (run.batchChunks.length > 0 || run.batchPcmSamples > 0)) {
      await this.#confirmBatchChunks(run);
      return;
    }

    const failed = run.liveFailed;
    this.#finishToIdle(run);
    this.#deps.onError(failed ? "failed" : "empty");
  }

  confirm = async (): Promise<void> => {
    const run = this.#run;
    if (!run || run.status === "transcribing") return;

    // Confirmed or hold-released while the microphone was still initializing:
    // zero samples were captured, so abort cleanly with visible feedback.
    if (run.status === "acquiring-mic") {
      this.#finishToIdle(run);
      this.#deps.onError("empty");
      return;
    }

    run.status = "transcribing";
    this.#emit({
      liveTranscript: this.#snapshot.liveTranscript,
      pending: false,
      phase: "transcribing",
      voiceLevel: undefined,
    });

    try {
      stopCaptureNodes(run);
      await stopRecorderSafely(run.recorder);
      stopStreamAndContext(run);
      if (!this.#isCurrent(run)) return;

      if (run.mode === "live" && run.liveState === "on") {
        this.#sendLiveEnd(run);
        await this.#waitForLiveDone(run);
        if (!this.#isCurrent(run)) return;
        await this.#finalizeLiveOrFallback(run);
        return;
      }

      if (run.mode === "live" && run.liveState === "waiting") {
        if (run.batchChunks.length > 0) {
          this.#abandonPendingLive(run);
          await this.#confirmBatchChunks(run);
          return;
        }
        if (run.pendingPcm.length > 0) {
          const settledLiveState = await this.#waitForLiveOpenOrFail(run);
          if (!this.#isCurrent(run)) return;
          if (settledLiveState === "on") {
            await this.#waitForLiveDone(run);
            if (!this.#isCurrent(run)) return;
            await this.#finalizeLiveOrFallback(run);
            return;
          }
          if (run.batchPcmSamples > 0) {
            await this.#confirmBatchChunks(run);
            return;
          }
          const unavailable = run.ticketUnavailable;
          this.#finishToIdle(run);
          this.#deps.onError(unavailable ? "unavailable" : "failed");
          return;
        }
        this.#abandonPendingLive(run);
        this.#finishToIdle(run);
        this.#deps.onError("empty");
        return;
      }

      await this.#confirmBatchChunks(run);
    } catch {
      if (!this.#isCurrent(run)) return;
      const partial = mergeDictationSegments(run.segments);
      const caret = run.caret;
      this.#finishToIdle(run);
      if (partial) {
        this.#deps.onInsert(partial, caret);
        this.#deps.onError("interrupted");
        return;
      }
      this.#deps.onError("failed");
    }
  };

  async #confirmBatchChunks(run: ActiveDictationRun): Promise<void> {
    const fallbackLive = mergeDictationSegments(run.segments);
    let bytes: Uint8Array;
    if (run.batchChunks.length > 0) {
      const blob = new Blob(run.batchChunks, { type: "audio/mp4" });
      bytes = new Uint8Array(await blob.arrayBuffer());
    } else if (run.batchPcmSamples > 0) {
      const merged = new Int16Array(run.batchPcmSamples);
      let offset = 0;
      for (const chunk of run.batchPcm) {
        merged.set(chunk, offset);
        offset += chunk.length;
      }
      bytes = encodePcm16ToM4a(merged, DICTATION_TARGET_SAMPLE_RATE);
    } else {
      bytes = new Uint8Array(0);
    }
    if (!this.#isCurrent(run)) return;
    if (bytes.byteLength === 0) {
      const caret = run.caret;
      const failed = run.liveFailed;
      this.#finishToIdle(run);
      if (fallbackLive) {
        this.#deps.onInsert(fallbackLive, caret);
        this.#deps.onError("interrupted");
        return;
      }
      this.#deps.onError(failed ? "failed" : "empty");
      return;
    }

    let transcript: string;
    try {
      transcript = (await this.#deps.transcribeBatch(bytes)).trim();
    } catch {
      if (!this.#isCurrent(run)) return;
      const caret = run.caret;
      this.#finishToIdle(run);
      if (fallbackLive) {
        this.#deps.onInsert(fallbackLive, caret);
        this.#deps.onError("interrupted");
        return;
      }
      this.#deps.onError("failed");
      return;
    }

    if (!this.#isCurrent(run)) return;
    const caret = run.caret;
    this.#finishToIdle(run);
    if (!transcript) {
      if (fallbackLive) {
        this.#deps.onInsert(fallbackLive, caret);
        this.#deps.onError("interrupted");
        return;
      }
      this.#deps.onError("empty");
      return;
    }
    this.#deps.onInsert(transcript, caret);
  }
}
