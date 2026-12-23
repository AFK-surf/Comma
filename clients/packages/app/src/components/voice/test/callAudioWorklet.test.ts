import { describe, expect, it } from "vitest";
import {
  CAPTURE_PROCESSOR,
  type CaptureEvent,
  defineCallAudioProcessors,
  PLAYOUT_PROCESSOR,
  type PlayoutCommand,
  type PlayoutEvent,
} from "../callAudioWorklet";

// The call's audio processors as the audio thread runs them: 128-sample render quanta at 24 kHz, messages between
// quanta. A steady voice (every sample 0.5) makes every gap, step and fade visible in the output.

const RATE = 24_000;
const QUANTUM = 128;
const ms = (n: number) => Math.round((RATE * n) / 1000);

class FakePort {
  onmessage: ((event: { data: unknown }) => void) | null = null;
  readonly posted: unknown[] = [];
  postMessage(data: unknown): void {
    this.posted.push(data);
  }
}

type Processor = {
  port: FakePort;
  process(inputs: Float32Array[][], outputs: Float32Array[][]): boolean;
};

function processors() {
  const registered = new Map<string, new () => Processor>();
  const scope = { currentTime: 0 };
  defineCallAudioProcessors({
    sampleRate: RATE,
    get currentTime() {
      return scope.currentTime;
    },
    AudioWorkletProcessor: class {
      readonly port = new FakePort() as unknown as MessagePort;
    },
    registerProcessor: (name, processor) =>
      registered.set(name, processor as new () => Processor),
  });
  return {
    scope,
    playout: new (registered.get(PLAYOUT_PROCESSOR)!)(),
    capture: new (registered.get(CAPTURE_PROCESSOR)!)(),
  };
}

/** A playout processor, what it played, and what it said. */
function playout() {
  const { playout: node } = processors();
  const heard: number[] = [];
  const send = (command: PlayoutCommand) => node.port.onmessage!({ data: command });
  return {
    heard,
    events: () => node.port.posted as PlayoutEvent[],
    played: () =>
      (node.port.posted as PlayoutEvent[]).flatMap((e) =>
        e.type === "played" ? [e.name] : []
      ),
    stats: () =>
      (node.port.posted as PlayoutEvent[]).filter(
        (e): e is Extract<PlayoutEvent, { type: "stats" }> => e.type === "stats"
      ),
    /** `durationMs` of a steady voice. */
    speak: (durationMs: number, value = 0.5) =>
      send({
        type: "audio",
        pcm: new Int16Array(ms(durationMs)).fill(Math.round(value * 0x8000)),
      }),
    mark: (name: string) => send({ type: "mark", name }),
    clear: () => send({ type: "clear" }),
    /** Renders `durationMs` (whole quanta), as the audio thread would. */
    render: (durationMs: number) => {
      for (let done = 0; done < ms(durationMs); done += QUANTUM) {
        const out = new Float32Array(QUANTUM);
        node.process([], [[out]]);
        heard.push(...out);
      }
    },
  };
}

/** The longest run of silence between the first and last sound. */
function longestGap(samples: number[]): number {
  const first = samples.findIndex((s) => s !== 0);
  const last = samples.findLastIndex((s) => s !== 0);
  let longest = 0;
  let run = 0;
  for (let i = first; i <= last; i++) {
    run = samples[i] === 0 ? run + 1 : 0;
    longest = Math.max(longest, run);
  }
  return longest;
}

/** The largest change from one sample to the next: a click is a jump. */
function largestStep(samples: number[]): number {
  let largest = 0;
  for (let i = 1; i < samples.length; i++)
    largest = Math.max(largest, Math.abs(samples[i]! - samples[i - 1]!));
  return largest;
}

describe("the call's playout", () => {
  it("holds a run of speech until 80 ms is queued, or until it has waited that long", () => {
    const a = playout();
    a.speak(100);
    a.render(10);
    // 100 ms queued: it plays at once, fading in over 5 ms.
    expect(a.heard[0]).toBeGreaterThan(0);
    expect(a.heard[0]).toBeLessThan(0.01);
    expect(a.heard.at(-1)).toBeCloseTo(0.5, 3);

    const b = playout();
    b.speak(40);
    b.render(70);
    // 40 ms queued, nothing more: silent until 80 ms have passed, then played whole rather than kept.
    expect(b.heard.every((s) => s === 0)).toBe(true);
    b.render(60);
    const first = b.heard.findIndex((s) => s !== 0);
    expect(first).toBe(ms(80) - 1);
    expect(b.heard[first + ms(40) - 1]).toBeCloseTo(0.5);
    b.render(20);
    // Once the real 40 ms has played, the bridge lasts at most one frame.
    expect(b.heard.filter((s) => s !== 0).length).toBe(ms(60));
  });

  it("plays frames that come late within its cushion without a gap or an underrun", () => {
    const a = playout();
    a.speak(100);
    // Then 20 ms frames in real time, each up to 30 ms late against its timeline: the 80 ms cushion takes it.
    const lateness = [0, 30, 10, 25, 0, 30, 5, 20, 0, 30, 15, 0];
    const arrivals = lateness
      .map((late, i) => 20 * (i + 1) + late)
      .toSorted((x, y) => x - y);
    let now = 0;
    for (const at of arrivals) {
      a.render(at - now);
      now = at;
      a.speak(20);
    }
    a.render(1_000);
    expect(longestGap(a.heard)).toBe(0);
    expect(a.stats().at(-1)?.underruns ?? 0).toBe(0);
    expect(a.stats().at(-1)?.bufferMs ?? 80).toBe(80);
  });

  it("bridges repeated short stalls without silence or growing the cushion", () => {
    const a = playout();
    for (let i = 0; i < 6; i++) {
      a.speak(96, i % 2 === 0 ? 0.5 : -0.5);
      a.render(106);
    }
    a.render(500);
    expect.soft(longestGap(a.heard)).toBe(0);
    expect.soft(largestStep(a.heard)).toBeLessThan(0.01);
    expect.soft(a.stats().at(-1)).toMatchObject({ underruns: 5, bufferMs: 80 });
  });

  it("fades the bridge on clear without replaying or delaying a mark", () => {
    const a = playout();
    a.speak(96);
    a.mark("end");
    a.render(101);
    expect(a.played()).toEqual(["end"]);
    a.clear();
    a.render(30);
    expect(largestStep(a.heard)).toBeLessThan(0.01);
    expect(a.heard.at(-1)).toBe(0);
    expect(a.played()).toEqual(["end"]);
  });

  it("limits the wait for a small frame after a longer stall", () => {
    const a = playout();
    a.speak(96);
    a.render(160);
    a.speak(20);
    a.mark("late");
    a.render(64);
    expect(a.played()).toEqual(["late"]);
  });

  it("fades out when the queue runs dry, raises the next startup cushion by 40 ms, and never jumps", () => {
    const a = playout();
    a.speak(100);
    a.render(100);
    // A 60 ms stall: the run ran dry, faded over one frame instead of stopping dead.
    a.render(60);
    a.speak(200);
    a.render(1_100);
    expect(largestStep(a.heard)).toBeLessThan(0.5 / ms(5) + 1e-3);
    const stats = a.stats().at(-1)!;
    expect(stats.underruns).toBe(1);
    expect(stats.bufferMs).toBe(120);
    // The gap is the stall itself, not a fixed 150 ms added to every late frame.
    expect(longestGap(a.heard)).toBeLessThan(ms(60) + 2 * QUANTUM);
  });

  it("takes a gap of more than 300 ms for a pause between sentences, not a stall", () => {
    const a = playout();
    a.speak(100);
    a.render(500); // Plays 100 ms, then 400 ms of silence.
    a.speak(100);
    a.render(1_000);
    expect(a.stats().at(-1)?.underruns).toBe(0);
    expect(a.stats().at(-1)?.bufferMs).toBe(80);
  });

  it("raises the cushion by 40 ms per stall up to 240 ms, and lowers it after 10 calm seconds", () => {
    const a = playout();
    a.speak(100);
    for (let i = 0; i < 6; i++) {
      // Each run plays, runs dry, and its next audio comes within 0.3 s: a stall each time (six, capped at 240).
      a.render(350);
      a.speak(100);
    }
    a.render(1_000);
    expect(a.stats().at(-1)?.bufferMs).toBe(240);

    // 10 s without a stall, then a pause and a new run: one step back.
    a.speak(10_000);
    a.render(11_000);
    a.speak(300);
    a.render(1_000);
    expect(a.stats().at(-1)?.bufferMs).toBe(200);
  });

  it("answers each mark once the audio before it has played, and all of them on a clear", () => {
    const a = playout();
    a.mark("before");
    expect(a.played()).toEqual(["before"]);
    a.speak(100);
    a.mark("m1");
    a.speak(100);
    a.mark("m2");
    a.render(90);
    expect(a.played()).toEqual(["before"]);
    a.render(30);
    expect(a.played()).toEqual(["before", "m1"]);
    a.clear();
    expect(a.played()).toEqual(["before", "m1", "m2"]);
  });

  it("fades out over 10 ms on a clear instead of cutting off, and the next speech is a new run", () => {
    const a = playout();
    a.speak(1_000);
    a.render(200);
    const before = a.heard.length;
    a.clear();
    a.render(40);
    const tail = a.heard.slice(before);
    const sounding = tail.filter((s) => s !== 0);
    expect(sounding.length).toBe(ms(10));
    // Linear: each sample a little quieter than the one before.
    expect(sounding.every((s, i) => i === 0 || s < sounding[i - 1]!)).toBe(true);
    expect(largestStep(a.heard.slice(before - 1))).toBeLessThan(0.5 / ms(10) + 1e-3);

    a.speak(200);
    a.render(1_000);
    expect(a.stats().at(-1)?.underruns).toBe(0);
  });

  it("finishes a clear's fade when new speech comes in the same batch", () => {
    const a = playout();
    a.speak(1_000);
    a.render(200);
    const before = a.heard.length;
    a.clear();
    a.speak(200);
    a.render(1_000);
    expect(largestStep(a.heard)).toBeLessThan(0.5 / ms(5) + 1e-3);
    // The fade plays out under the new run as it fades in: no silent sample between them, no jump.
    expect(a.heard.slice(before, before + ms(10)).every((s) => s > 0)).toBe(true);
  });

  it("finishes a clear's fade when new speech comes partway through it", () => {
    const a = playout();
    a.speak(1_000);
    a.render(200);
    a.clear();
    a.render(5); // One quantum: about 5.3 ms of the 10 ms fade.
    a.speak(200);
    a.render(1_000);
    expect(largestStep(a.heard)).toBeLessThan(0.5 / ms(5) + 1e-3);
  });

  it("lets a second clear during the fade neither restart nor lengthen it", () => {
    const a = playout();
    a.speak(1_000);
    a.render(200);
    const before = a.heard.length;
    a.clear();
    a.render(5);
    const mid = a.heard.length;
    a.clear();
    a.render(40);
    const tail = a.heard.slice(before);
    expect(tail.filter((s) => s !== 0).length).toBe(ms(10));
    // Never louder after the second clear than before it.
    expect(a.heard.slice(mid).every((s) => s <= a.heard[mid - 1]!)).toBe(true);
    expect(largestStep(a.heard.slice(before - 1))).toBeLessThan(0.5 / ms(10) + 1e-3);
  });

  it("reports the Router's level as it plays", () => {
    const a = playout();
    a.speak(300, 0.2);
    a.render(200);
    const levels = a.events().flatMap((e) => (e.type === "level" ? [e.level] : []));
    expect(Math.max(...levels)).toBeGreaterThan(0.5);
    a.render(400);
    const after = a.events().flatMap((e) => (e.type === "level" ? [e.level] : []));
    expect(after.at(-1)).toBe(0);
  });
});

describe("the call's capture", () => {
  it("hands over 20 ms PCM16 frames with their level, and silence while muted", () => {
    const { capture, scope } = processors();
    const feed = (value: number, quanta: number) => {
      for (let i = 0; i < quanta; i++, scope.currentTime += QUANTUM / RATE)
        capture.process(
          [[new Float32Array(QUANTUM).fill(value)]],
          [[new Float32Array(QUANTUM)]]
        );
    };
    const frames = () => capture.port.posted as CaptureEvent[];
    feed(0.5, 15);
    // 15 quanta are 1,920 samples: four frames of 480.
    expect(frames()).toHaveLength(4);
    expect(frames()[0]!.pcm).toHaveLength(480);
    expect(frames()[0]!.pcm[0]).toBe(16_383);
    expect(frames()[0]!.level).toBeGreaterThan(0.5);
    // Each frame says when it was taken, in the context's time.
    expect(frames()[1]!.time).toBeCloseTo((7 * QUANTUM) / RATE, 6);

    capture.port.onmessage!({ data: { type: "mute", muted: true } });
    feed(0.5, 15);
    const muted = frames().slice(5);
    expect(muted.length).toBeGreaterThan(0);
    expect(muted.every((f) => f.pcm.every((s) => s === 0) && f.level === 0)).toBe(true);
  });
});
