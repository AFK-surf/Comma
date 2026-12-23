/* eslint-disable unicorn/require-post-message-target-origin, unicorn/prefer-add-event-listener -- MessagePort messages take no origin, and a port starts on its onmessage. */
// The call's audio processors, which run on the window's audio rendering thread (an AudioWorklet), not the main thread:
//
// - `comma-call-capture` takes the microphone (the context runs at 24 kHz) and posts 20 ms frames of PCM16 (480
//   samples) to the main thread, each as a transferable `Int16Array`, zeroed while muted, with the frame's level.
// - `comma-call-playout` plays the Router's PCM16 from a ring buffer behind an adaptive jitter buffer: a run of speech
//   starts once 80 ms is queued (or once it has waited that long); short gaps crossfade from a decaying
//   last sample. Longer stalls raise the next startup target but wait at most 40 ms to resume. Each calm 10 s
//   lowers the target by 40 ms. A clear drops
//   the queue at once and plays out the next 10 ms of it as a fading tail, mixed with whatever plays next, so nothing
//   that comes after the clear (more audio, another clear) cuts the fade short. Marks are answered once the samples
//   queued before them have played.
//
// callAudioWorklet.module.ts registers them in the worklet (bundled on its own and loaded from the app's origin, which
// the renderer's Content-Security-Policy allows for scripts); tests run the same function against a stand-in scope.

/** What `defineCallAudioProcessors` needs of the worklet's global scope. */
export interface CallAudioWorkletScope {
  sampleRate: number;
  /** The audio context's time in seconds (read as each frame is taken). */
  readonly currentTime: number;
  AudioWorkletProcessor: new () => { readonly port: MessagePort };
  registerProcessor(name: string, processor: unknown): void;
}

/** Messages to the playout processor. */
export type PlayoutCommand =
  | { type: "audio"; pcm: Int16Array }
  | { type: "mark"; name: string }
  | { type: "clear" };

/** Messages from the playout processor. */
export type PlayoutEvent =
  | { type: "played"; name: string }
  | { type: "level"; level: number }
  | { type: "stats"; underruns: number; bufferMs: number; queuedMs: number };

/** Messages to and from the capture processor. */
export type CaptureCommand = { type: "mute"; muted: boolean };
/** `time`: the audio context's time (s) as the frame was taken, so a frame the main thread gets late can be dropped. */
export type CaptureEvent = {
  type: "frame";
  pcm: Int16Array;
  level: number;
  time: number;
};

export const CAPTURE_PROCESSOR = "comma-call-capture";
export const PLAYOUT_PROCESSOR = "comma-call-playout";

/** Root mean square of samples, scaled so speech reads about 0.3..1. */
function levelOf(sumSquares: number, count: number): number {
  return count === 0 ? 0 : Math.min(1, Math.sqrt(sumSquares / count) * 4);
}

export function defineCallAudioProcessors(scope: CallAudioWorkletScope): void {
  const rate = scope.sampleRate;
  const ms = (n: number) => Math.round((rate * n) / 1000);
  const FRAME = ms(20);
  const START_TARGET = ms(80);
  const STEP = ms(40);
  const MAX_TARGET = ms(240);
  const CALM = ms(10_000);
  /** Audio that comes this soon after the queue ran dry continues the same run: the gap was an underrun (as iOS). */
  const LATE = ms(300);
  const FADE_IN = ms(5);
  const CLEAR_FADE = ms(10);
  /** Levels about 25 times a second, stats once a second. */
  const LEVEL_EVERY = ms(40);
  const STATS_EVERY = rate;
  /** 30 s of queue: Salix writes at most a little over a second ahead. */
  const CAPACITY = rate * 30;

  class Capture extends scope.AudioWorkletProcessor {
    #frame = new Int16Array(FRAME);
    #length = 0;
    #sum = 0;
    #muted = false;

    constructor() {
      super();
      this.port.onmessage = (event: MessageEvent<CaptureCommand>) => {
        if (event.data?.type === "mute") this.#muted = event.data.muted === true;
      };
    }

    process(inputs: Float32Array[][]): boolean {
      const input = inputs[0]?.[0];
      if (!input) return true;
      for (let i = 0; i < input.length; i++) {
        const sample = this.#muted ? 0 : Math.max(-1, Math.min(1, input[i]!));
        this.#sum += sample * sample;
        this.#frame[this.#length++] = sample < 0 ? sample * 0x8000 : sample * 0x7fff;
        if (this.#length === FRAME) {
          const pcm = this.#frame;
          const level = levelOf(this.#sum, FRAME);
          this.#frame = new Int16Array(FRAME);
          this.#length = 0;
          this.#sum = 0;
          this.port.postMessage(
            {
              type: "frame",
              pcm,
              level,
              time: scope.currentTime,
            } satisfies CaptureEvent,
            [pcm.buffer]
          );
        }
      }
      return true;
    }
  }

  class Playout extends scope.AudioWorkletProcessor {
    readonly #ring = new Float32Array(CAPACITY);
    /** Samples ever queued and ever taken from the queue: what is queued is their difference. */
    #written = 0;
    #read = 0;
    /** Marks waiting for their audio, oldest first, each at the count of samples queued before it. */
    #marks: { name: string; at: number }[] = [];
    #target = START_TARGET;
    /** Whether a run plays (else the queue fills to the target first). */
    #playing = false;
    /** Samples waited since the queue had something and did not play. */
    #waited = 0;
    /** Samples played since the run ran dry, while it is dry; -1 when not dry. */
    #dry = -1;
    #sinceUnderrun = 0;
    #underruns = 0;
    /** What a clear still plays: the fading tail of the run it dropped, already scaled, from `#tailRead` on. */
    readonly #tail = new Float32Array(CLEAR_FADE);
    #tailLength = 0;
    #tailRead = 0;
    // Bridge at most one frame. Synthetic samples never advance marks or enter the ring.
    #last = 0;
    #bridge = 0;
    #recovering = false;
    #gain = 0;
    #levelSum = 0;
    #levelCount = 0;
    #statsCount = 0;

    constructor() {
      super();
      this.port.onmessage = (event: MessageEvent<PlayoutCommand>) => {
        const command = event.data;
        if (command?.type === "audio") this.#queue(command.pcm);
        else if (command?.type === "mark") this.#mark(command.name);
        else if (command?.type === "clear") this.#clear();
      };
    }

    get #queued(): number {
      return this.#written - this.#read;
    }

    #queue(pcm: Int16Array): void {
      const count = pcm.length;
      // Never more than the ring holds: the oldest goes (Salix never gets this far ahead).
      if (this.#queued + count > CAPACITY)
        this.#read = this.#written + count - CAPACITY;
      for (let i = 0; i < count; i++)
        this.#ring[(this.#written + i) % CAPACITY] = pcm[i]! / 0x8000;
      this.#written += count;
      if (this.#dry >= 0) {
        if (this.#dry < LATE) {
          // Count even concealed gaps. Only longer gaps need more buffering.
          this.#underruns++;
          if (this.#dry < FRAME) this.#start();
          else {
            this.#recovering = true;
            this.#sinceUnderrun = 0;
            this.#target = Math.min(MAX_TARGET, this.#target + STEP);
          }
        }
        this.#dry = -1;
      }
    }

    #mark(name: string): void {
      if (this.#queued === 0 && this.#marks.length === 0) {
        this.port.postMessage({ type: "played", name } satisfies PlayoutEvent);
        return;
      }
      this.#marks.push({ name, at: this.#written });
    }

    /**
     * The caller spoke over the Router: drop the queue now and keep its next 10 ms as a tail that fades from the gain
     * it plays at to silence; every mark counts as played. What is left of an earlier clear's tail plays on as it was,
     * so a second clear neither restarts nor lengthens it.
     */
    #clear(): void {
      const fade = this.#playing ? Math.min(CLEAR_FADE, this.#queued) : 0;
      const left = this.#tailLength - this.#tailRead;
      const tail = this.#tail;
      tail.copyWithin(0, this.#tailRead, this.#tailLength);
      tail.fill(0, left);
      for (let i = 0; i < fade; i++)
        tail[i] =
          tail[i]! +
          this.#ring[(this.#read + i) % CAPACITY]! *
            this.#gain *
            ((fade - i) / (fade + 1));
      // A clear can also arrive during a gap, or between the last sample and the next quantum.
      const remaining = this.#playing && !this.#queued ? FRAME : this.#bridge;
      const bridge = Math.min(CLEAR_FADE, remaining);
      const gain = this.#playing && !this.#queued ? 1 : 1 - this.#gain;
      for (let i = 0; i < bridge; i++)
        tail[i] = tail[i]! + this.#last * gain * (remaining / FRAME) * (1 - i / bridge);
      this.#tailLength = Math.max(fade, left, bridge);
      this.#tailRead = 0;
      this.#drop();
      for (const mark of this.#marks.splice(0))
        this.port.postMessage({
          type: "played",
          name: mark.name,
        } satisfies PlayoutEvent);
    }

    #drop(): void {
      this.#recovering = false;
      this.#bridge = 0;
      this.#read = this.#written;
      this.#playing = false;
      this.#gain = 0;
      this.#waited = 0;
      // A clear ends the run: the next speech is a new run, not a stall.
      this.#dry = -1;
    }

    process(_inputs: Float32Array[][], outputs: Float32Array[][]): boolean {
      const output = outputs[0]?.[0];
      if (!output) return true;
      const frames = output.length;
      let level = 0;
      for (let i = 0; i < frames; i++) {
        if (!this.#playing && this.#queued > 0) {
          this.#waited++;
          const target = this.#recovering ? STEP : this.#target;
          if (this.#queued >= target || this.#waited >= target) this.#start();
        }
        let sample = 0;
        if (this.#playing) {
          const queued = this.#queued;
          if (queued === 0) {
            this.#playing = false;
            this.#gain = 0;
            this.#dry = 0;
            this.#bridge = FRAME;
          } else {
            this.#gain = Math.min(1, this.#gain + 1 / FADE_IN);
            sample = this.#take() * this.#gain;
          }
        }
        if (this.#bridge > 0) {
          sample += this.#last * (this.#bridge-- / FRAME) * (1 - this.#gain);
        }
        if (this.#playing && this.#queued === 0) this.#last = sample;
        if (this.#dry >= 0 && this.#dry < LATE && !this.#playing) this.#dry++;
        if (this.#tailRead < this.#tailLength)
          sample = Math.max(-1, Math.min(1, sample + this.#tail[this.#tailRead++]!));
        output[i] = sample;
        level += sample * sample;
      }
      for (let channel = 1; channel < (outputs[0]?.length ?? 0); channel++)
        outputs[0]![channel]!.set(output);
      this.#sinceUnderrun += frames;
      if (this.#sinceUnderrun >= CALM) {
        this.#target = Math.max(START_TARGET, this.#target - STEP);
        this.#sinceUnderrun -= CALM;
      }
      this.#answerMarks();
      this.#report(level, frames);
      return true;
    }

    #start(): void {
      this.#recovering = false;
      this.#playing = true;
      this.#waited = 0;
    }

    #take(): number {
      if (this.#queued === 0) return 0;
      const sample = this.#ring[this.#read % CAPACITY]!;
      this.#read++;
      return sample;
    }

    #answerMarks(): void {
      while (this.#marks.length > 0 && this.#marks[0]!.at <= this.#read)
        this.port.postMessage({
          type: "played",
          name: this.#marks.shift()!.name,
        } satisfies PlayoutEvent);
    }

    #report(sumSquares: number, frames: number): void {
      this.#levelSum += sumSquares;
      this.#levelCount += frames;
      if (this.#levelCount >= LEVEL_EVERY) {
        this.port.postMessage({
          type: "level",
          level: levelOf(this.#levelSum, this.#levelCount),
        } satisfies PlayoutEvent);
        this.#levelSum = 0;
        this.#levelCount = 0;
      }
      this.#statsCount += frames;
      if (this.#statsCount >= STATS_EVERY) {
        this.#statsCount = 0;
        this.port.postMessage({
          type: "stats",
          underruns: this.#underruns,
          bufferMs: Math.round((this.#target * 1000) / rate),
          queuedMs: Math.round((this.#queued * 1000) / rate),
        } satisfies PlayoutEvent);
      }
    }
  }

  scope.registerProcessor(CAPTURE_PROCESSOR, Capture);
  scope.registerProcessor(PLAYOUT_PROCESSOR, Playout);
}
