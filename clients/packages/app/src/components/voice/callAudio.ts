/* eslint-disable unicorn/require-post-message-target-origin, unicorn/prefer-add-event-listener -- MessagePort messages take no origin, and a port starts on its onmessage. */
// The desktop voice call's speaker and microphone (the core's voice-call.ts runs the call; Main holds its socket). Both
// run on the window's audio rendering thread (callAudioWorklet.ts), so a busy main thread does not stutter the call:
// the Router's 24 kHz PCM16 goes to the playout processor, which plays it behind an adaptive jitter buffer, answers each
// mark once the audio before it has played, and fades out on a clear (the caller spoke over it); the capture processor
// hands back 20 ms frames of the microphone in the same format, with the browser's echo cancellation. Muted, the frames
// keep coming as silence, as the phones send them, since the server ends a call whose audio stops.
//
// Levels (the caller's and the Router's, 0..1, about 25 a second) are for the call's visuals only and stay in this
// window. What the playout measured (underruns, its buffer, the frames' arrival jitter) goes to `stats` once a second.
//
// Audio and marks that come before the worklet has loaded wait for it, in order. Microphone frames that a stalled main
// thread receives more than a second after they were taken are dropped, so the call does not send a burst of old audio
// when the thread comes back.
import { uiClock } from "@comma/ui/clock";
// Vite bundles the worklet module on its own and gives its URL (`?worker&url`, typed by vite/client).
// oxlint-disable-next-line import/default -- the default export is made by Vite, not the module.
import workletUrl from "./callAudioWorklet.module.ts?worker&url";
import {
  CAPTURE_PROCESSOR,
  type CaptureCommand,
  type CaptureEvent,
  PLAYOUT_PROCESSOR,
  type PlayoutCommand,
  type PlayoutEvent,
} from "./callAudioWorklet";

const SAMPLE_RATE = 24_000;
/** A gap longer than this between the Router's frames is a pause in its speech, not jitter (as iOS). */
const PAUSE_MS = 300;
/** Microphone frames older than this when they reach the main thread are dropped. */
const MAX_CAPTURE_LAG_S = 1;

export interface CallAudioStats {
  underruns: number;
  bufferMs: number;
  jitterMs: number;
}

export interface CallAudioOut {
  microphone(pcm: Uint8Array): void;
  played(name: string): void;
  stats?(stats: CallAudioStats): void;
  /** A chosen device is gone (unplugged, or refused): the call went on with the system's. */
  deviceGone?(kind: "microphone" | "speaker"): void;
}

export interface CallAudioLevels {
  /** The caller's microphone, 0..1 (0 while muted). */
  user: number;
  /** The Router's voice as it plays, 0..1. */
  agent: number;
}

export interface CallAudioDevices {
  /** `deviceId` of the microphone; null for the system's. */
  microphone?: string | null;
  /** `deviceId` of the speaker; null for the system's. */
  speaker?: string | null;
}

/** Where the worklet module is loaded from: the bundled module, unless a test gives its own. */
export interface CallAudioOptions {
  moduleUrl?: string;
}

type SinkContext = AudioContext & { setSinkId?: (id: string) => Promise<void> };

function openMicrophone(deviceId: string | null): Promise<MediaStream> {
  return navigator.mediaDevices.getUserMedia({
    audio: {
      ...(deviceId ? { deviceId: { exact: deviceId } } : {}),
      channelCount: 1,
      echoCancellation: true,
      noiseSuppression: true,
      autoGainControl: true,
    },
  });
}

/** Whether a device request failed because the device is not there (rather than refused). */
function isDeviceGone(error: unknown): boolean {
  const name = (error as { name?: unknown } | null)?.name;
  return name === "OverconstrainedError" || name === "NotFoundError";
}

export class CallAudio {
  readonly #out: CallAudioOut;
  readonly #moduleUrl: string;
  #context: SinkContext | null = null;
  #stream: MediaStream | null = null;
  #source: MediaStreamAudioSourceNode | null = null;
  #capture: AudioWorkletNode | null = null;
  #playout: AudioWorkletNode | null = null;
  #muted = false;
  #stopped = false;
  /** The latest microphone choice: an earlier one whose stream comes later is dropped. */
  #microphoneRequest = 0;
  #levels: CallAudioLevels = { user: 0, agent: 0 };
  readonly #listeners = new Set<(levels: CallAudioLevels) => void>();
  /** How much the spacing of the Router's frames differs from their length, smoothed (RFC 3550), in ms. */
  #jitter = 0;
  /** When the last frame came (`uiClock.monotonic()`) and its length in ms; null at the start of a run. */
  #last: { at: number; ms: number } | null = null;
  /** What was played or marked before the worklet loaded, in order. */
  #pending: { command: PlayoutCommand; transfer: Transferable[] }[] = [];

  constructor(out: CallAudioOut, options: CallAudioOptions = {}) {
    this.#out = out;
    this.#moduleUrl = options.moduleUrl ?? workletUrl;
  }

  async start(devices: CallAudioDevices = {}): Promise<void> {
    const context: SinkContext = new AudioContext({
      sampleRate: SAMPLE_RATE,
      latencyHint: "interactive",
    });
    this.#context = context;
    await context.audioWorklet.addModule(this.#moduleUrl);
    if (this.#stopped) return;
    const playout = new AudioWorkletNode(context, PLAYOUT_PROCESSOR, {
      numberOfInputs: 0,
      numberOfOutputs: 1,
      outputChannelCount: [1],
    });
    playout.port.onmessage = (event: MessageEvent<PlayoutEvent>) =>
      this.#playoutEvent(event.data);
    playout.connect(context.destination);
    this.#playout = playout;
    for (const { command, transfer } of this.#pending.splice(0))
      playout.port.postMessage(command, transfer);
    if (devices.speaker) await this.setSpeaker(devices.speaker);

    const capture = new AudioWorkletNode(context, CAPTURE_PROCESSOR, {
      numberOfInputs: 1,
      numberOfOutputs: 1,
      outputChannelCount: [1],
    });
    capture.port.onmessage = (event: MessageEvent<CaptureEvent>) => {
      if (this.#stopped || event.data?.type !== "frame") return;
      const { pcm, level, time } = event.data;
      if (context.currentTime - time > MAX_CAPTURE_LAG_S) return;
      this.#out.microphone(new Uint8Array(pcm.buffer, pcm.byteOffset, pcm.byteLength));
      this.#setLevels({ ...this.#levels, user: this.#muted ? 0 : level });
    };
    // A processor runs while it leads somewhere; its output is silence.
    capture.connect(context.destination);
    this.#capture = capture;
    this.#sendCapture({ type: "mute", muted: this.#muted });
    await this.setMicrophone(devices.microphone ?? null);
  }

  /**
   * Takes the microphone `deviceId` (null: the system's), mid-call too. A device that is gone gives way to the
   * system's. Of choices made in quick succession, the last one wins whatever order their streams come in.
   */
  async setMicrophone(deviceId: string | null): Promise<void> {
    const context = this.#context;
    const capture = this.#capture;
    if (!context || !capture) return;
    const request = ++this.#microphoneRequest;
    let stream: MediaStream;
    try {
      stream = await openMicrophone(deviceId);
    } catch (error) {
      if (!deviceId || !isDeviceGone(error)) throw error;
      if (request !== this.#microphoneRequest) return;
      this.#out.deviceGone?.("microphone");
      stream = await openMicrophone(null);
    }
    if (
      this.#stopped ||
      this.#capture !== capture ||
      request !== this.#microphoneRequest
    ) {
      for (const track of stream.getTracks()) track.stop();
      return;
    }
    const source = context.createMediaStreamSource(stream);
    source.connect(capture);
    this.#source?.disconnect();
    for (const track of this.#stream?.getTracks() ?? []) track.stop();
    this.#source = source;
    this.#stream = stream;
  }

  /**
   * Plays the call through the speaker `deviceId` (null: the system's), where the platform can choose one. A device
   * that is gone gives way to the system's.
   */
  async setSpeaker(deviceId: string | null): Promise<void> {
    const context = this.#context;
    if (!context?.setSinkId) return;
    try {
      await context.setSinkId(deviceId ?? "");
    } catch (error) {
      if (!deviceId) throw error;
      this.#out.deviceGone?.("speaker");
      await context.setSinkId("");
    }
  }

  /** Whether the speaker can be chosen here. */
  static canChooseSpeaker(): boolean {
    return (
      typeof AudioContext !== "undefined" &&
      typeof (AudioContext.prototype as SinkContext).setSinkId === "function"
    );
  }

  setMuted(muted: boolean): void {
    this.#muted = muted;
    this.#sendCapture({ type: "mute", muted });
    if (muted) this.#setLevels({ ...this.#levels, user: 0 });
  }

  play(pcm: Uint8Array): void {
    if (this.#stopped || pcm.byteLength < 2) return;
    const samples = new Int16Array(pcm.byteLength >> 1);
    const view = new DataView(pcm.buffer, pcm.byteOffset, pcm.byteLength);
    for (let i = 0; i < samples.length; i++) samples[i] = view.getInt16(i * 2, true);
    this.#arrived(samples.length);
    this.#sendPlayout({ type: "audio", pcm: samples }, [samples.buffer]);
  }

  mark(name: string): void {
    this.#sendPlayout({ type: "mark", name });
  }

  /** The caller spoke over the Router: what is queued fades out and is dropped, and every mark counts as played. */
  clear(): void {
    this.#last = null;
    if (!this.#playout) {
      for (const { command } of this.#pending.splice(0))
        if (command.type === "mark") this.#out.played(command.name);
      return;
    }
    this.#sendPlayout({ type: "clear" });
  }

  /** Listens to the levels; answers the current ones at once. */
  onLevels(listener: (levels: CallAudioLevels) => void): () => void {
    this.#listeners.add(listener);
    listener(this.#levels);
    return () => this.#listeners.delete(listener);
  }

  stop(): void {
    this.#stopped = true;
    this.#pending = [];
    this.#capture?.port.close();
    this.#capture?.disconnect();
    this.#capture = null;
    this.#playout?.port.close();
    this.#playout?.disconnect();
    this.#playout = null;
    this.#source?.disconnect();
    this.#source = null;
    for (const track of this.#stream?.getTracks() ?? []) track.stop();
    this.#stream = null;
    void this.#context?.close().catch(() => undefined);
    this.#context = null;
    this.#setLevels({ user: 0, agent: 0 });
    this.#listeners.clear();
  }

  /**
   * RFC 3550's interarrival jitter, as the phones measure it: how far the time since the last frame is from that
   * frame's length, smoothed over 16 frames. A gap past a pause starts a new run of speech and is not counted.
   */
  #arrived(samples: number): void {
    const at = uiClock.monotonic();
    const ms = (samples * 1000) / SAMPLE_RATE;
    const last = this.#last;
    this.#last = { at, ms };
    if (!last) return;
    const deviation = Math.abs(at - last.at - last.ms);
    if (at - last.at - last.ms <= PAUSE_MS)
      this.#jitter += (deviation - this.#jitter) / 16;
  }

  #playoutEvent(event: PlayoutEvent): void {
    if (this.#stopped) return;
    switch (event.type) {
      case "played":
        this.#out.played(event.name);
        return;
      case "level":
        this.#setLevels({ ...this.#levels, agent: event.level });
        return;
      case "stats":
        this.#out.stats?.({
          underruns: event.underruns,
          bufferMs: event.bufferMs,
          jitterMs: Math.round(this.#jitter),
        });
        return;
    }
  }

  #setLevels(levels: CallAudioLevels): void {
    if (levels.user === this.#levels.user && levels.agent === this.#levels.agent)
      return;
    this.#levels = levels;
    for (const listener of this.#listeners) listener(levels);
  }

  #sendPlayout(command: PlayoutCommand, transfer: Transferable[] = []): void {
    if (this.#stopped) return;
    if (this.#playout) this.#playout.port.postMessage(command, transfer);
    else this.#pending.push({ command, transfer });
  }

  #sendCapture(command: CaptureCommand): void {
    this.#capture?.port.postMessage(command);
  }
}
