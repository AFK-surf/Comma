// The offline evaluation of lane F's ranking (REQ-GOV-02). It scores decisions against labels; it is no substitute
// for the 200+ labelled real-person blind samples per lane and the on-device P95 that gate a rollout. Two inputs,
// both redacted JSONL:
//
// - decided samples: one labelled moment each, with what the engine decided in shadow mode and, when the card was
//   really shown, the host's measured delivery latency;
// - replay cases: one labelled moment each with the text, the hot files and the ranker's recorded answer, which this
//   tool runs through the real `LaneFEngine` (on its own manual clock, with no file system and no network).
//
// It reports two separate things. `ranking` (any sample, replays included): how many files the engine chose, how
// many were the labelled file (with a Wilson interval), abstention shares, the share that timed out or was skipped,
// and the engine's decision latency. `liveDelivery` (only samples with real-device `live` evidence: the host's
// `shown` time and the moment the card stopped mattering): cards on screen, correct-and-timely cards, Timely Recall
// and delivery latency — all null without such samples. A replayed choice is never a delivered card. Only the blind
// split counts.
//
//   pnpm --dir clients/apps/electron exec tsx src/main/proactivity/offline-eval.ts samples.jsonl
//   pnpm --dir clients/apps/electron exec tsx src/main/proactivity/offline-eval.ts --replay cases.jsonl
import { z } from "zod";

import type { MainClock } from "../clock";
import { ProactivityGovernance, ProactivityTelemetry } from "./arbiter-and-governance";
import { HotFilePool, T0_SOURCES, T1_SOURCES } from "./hot-file-pool";
import { LaneFEngine, type FileDecideResponse } from "./lane-f-engine";

const decisionSchema = z.discriminatedUnion("kind", [
  z
    .object({
      kind: z.literal("shown"),
      file: z.string(),
      via: z.enum(["T0-A", "T0-B", "T1"]),
    })
    .strict(),
  z.object({ kind: z.literal("abstained"), reason: z.string() }).strict(),
]);

export const evalSampleSchema = z
  .object({
    id: z.string(),
    split: z.enum(["tuning", "blind"]),
    /** A labeller found a moment where offering a file would have helped. */
    opportunity: z.boolean(),
    /** The file that would have helped (redacted id), when `opportunity`. */
    expectedFile: z.string().nullable().default(null),
    decision: decisionSchema,
    /** From the settled text to the engine's decision. */
    engineDecisionLatencyMs: z.number().nonnegative().optional(),
    /**
     * Evidence from a real device: when the host said `shown` (null when no card reached the screen) and until
     * when the card would still have helped, both from the settled text. Absent on replays and static samples.
     */
    live: z
      .object({
        shownLatencyMs: z.number().nonnegative().nullable(),
        opportunityDeadlineMs: z.number().nonnegative(),
      })
      .strict()
      .optional(),
  })
  .strict();
export type EvalSample = z.infer<typeof evalSampleSchema>;

/** A replayable moment: what the engine saw, and what the ranker answered then (null: no answer in time). */
export const replayCaseSchema = z
  .object({
    id: z.string(),
    split: z.enum(["tuning", "blind"]),
    opportunity: z.boolean(),
    expectedFile: z.string().nullable().default(null),
    text: z.string().max(500),
    appBundleId: z.string(),
    localMatchEnabled: z.boolean().default(true),
    cloudRankEnabled: z.boolean().default(true),
    files: z
      .array(
        z
          .object({
            /** A redacted file name that keeps its words and extension (`q3-roadmap.pdf`). */
            name: z.string().min(1).max(160),
            source: z.enum([...T0_SOURCES, ...T1_SOURCES]),
            ageSec: z.number().nonnegative(),
          })
          .strict()
      )
      .max(64),
    ranker: z
      .object({
        answer: z
          .object({
            need_bp: z.number(),
            pick: z.string(),
            top1_bp: z.number(),
            margin_bp: z.number(),
          })
          .strict()
          .nullable(),
        latencyMs: z.number().nonnegative(),
      })
      .strict()
      .optional(),
  })
  .strict();
export type ReplayCase = z.infer<typeof replayCaseSchema>;

/** Abstentions that mean the ranker did not answer usefully in time (a timeout, a skip or a yield). */
const TIMEOUT_REASONS = new Set(["t1_no_answer", "t1_late", "t1_budget"]);

function wilson(successes: number, total: number): [number, number] | null {
  if (total === 0) return null;
  const z95 = 1.96;
  const p = successes / total;
  const denominator = 1 + (z95 * z95) / total;
  const centre = p + (z95 * z95) / (2 * total);
  const margin =
    z95 * Math.sqrt((p * (1 - p)) / total + (z95 * z95) / (4 * total * total));
  return [(centre - margin) / denominator, (centre + margin) / denominator];
}

function parseJsonl<T>(text: string, schema: z.ZodType<T>): T[] {
  return text
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
    .map((line, index) => {
      const parsed = schema.safeParse(JSON.parse(line));
      if (!parsed.success)
        throw new Error(`Line ${index + 1}: ${parsed.error.message}`);
      return parsed.data;
    });
}

export function parseEvalJsonl(text: string): EvalSample[] {
  return parseJsonl(text, evalSampleSchema);
}

export function parseReplayJsonl(text: string): ReplayCase[] {
  return parseJsonl(text, replayCaseSchema);
}

function percentile(sorted: readonly number[], q: number) {
  return sorted[Math.min(sorted.length - 1, Math.ceil(q * sorted.length) - 1)]!;
}

type Spread = { count: number; p50: number; p95: number } | null;

export interface EvalReport {
  note: string;
  samples: number;
  /** What the ranking chose, from any sample, replays included. */
  ranking: {
    /** Samples where the engine chose a file. */
    selectedCount: number;
    /** Chosen files that are the labelled file, over all choices; null without a choice. */
    correctMatchRate: number | null;
    /** Wilson 95 % interval of `correctMatchRate`. */
    correctMatchInterval: [number, number] | null;
    /** Each abstention reason over all abstentions. */
    abstentionShare: Record<string, number>;
    /** Timed-out, skipped or yielded rankings over all samples. */
    timeoutShare: number | null;
    engineDecisionLatencyMs: Spread;
    byVia: Record<string, { selected: number; correct: number }>;
  };
  /**
   * What really reached a screen in time, only from samples with real-device evidence (`live`). Every field is
   * null without such samples: a replayed choice is never a delivered card.
   */
  liveDelivery: {
    exposures: number | null;
    correctTimely: number | null;
    /** Correct and timely cards over the live samples' labelled opportunities. */
    timelyRecall: number | null;
    deliveryLatencyMs: Spread;
  };
}

function spread(values: number[]): Spread {
  const sorted = values.toSorted((a, b) => a - b);
  return sorted.length === 0
    ? null
    : {
        count: sorted.length,
        p50: percentile(sorted, 0.5),
        p95: percentile(sorted, 0.95),
      };
}

const OFFLINE_NOTE =
  "Offline ranking evaluation only: not a substitute for the 200+ labelled blind samples per lane or on-device P95.";

export function evaluateBlindSet(samples: readonly EvalSample[]): EvalReport {
  const blind = samples.filter((sample) => sample.split === "blind");
  let selected = 0;
  let correct = 0;
  let abstained = 0;
  let timedOut = 0;
  const reasons: Record<string, number> = {};
  const byVia: EvalReport["ranking"]["byVia"] = {};
  const engine: number[] = [];
  for (const sample of blind) {
    if (sample.engineDecisionLatencyMs !== undefined)
      engine.push(sample.engineDecisionLatencyMs);
    const decision = sample.decision;
    if (decision.kind === "abstained") {
      abstained++;
      reasons[decision.reason] = (reasons[decision.reason] ?? 0) + 1;
      if (TIMEOUT_REASONS.has(decision.reason)) timedOut++;
      continue;
    }
    selected++;
    const via = (byVia[decision.via] ??= { selected: 0, correct: 0 });
    via.selected++;
    if (sample.opportunity && decision.file === sample.expectedFile) {
      correct++;
      via.correct++;
    }
  }
  const abstentionShare: Record<string, number> = {};
  for (const [reason, count] of Object.entries(reasons))
    abstentionShare[reason] = abstained === 0 ? 0 : count / abstained;

  const live = blind.filter((sample) => sample.live !== undefined);
  let exposures = 0;
  let correctTimely = 0;
  let liveOpportunities = 0;
  const delivery: number[] = [];
  for (const sample of live) {
    if (sample.opportunity) liveOpportunities++;
    const shown = sample.live!.shownLatencyMs;
    if (sample.decision.kind !== "shown" || shown === null) continue;
    exposures++;
    delivery.push(shown);
    if (
      sample.opportunity &&
      sample.decision.file === sample.expectedFile &&
      shown <= sample.live!.opportunityDeadlineMs
    )
      correctTimely++;
  }
  const hasLive = live.length > 0;
  return {
    note: OFFLINE_NOTE,
    samples: blind.length,
    ranking: {
      selectedCount: selected,
      correctMatchRate: selected === 0 ? null : correct / selected,
      correctMatchInterval: wilson(correct, selected),
      abstentionShare,
      timeoutShare: blind.length === 0 ? null : timedOut / blind.length,
      engineDecisionLatencyMs: spread(engine),
      byVia,
    },
    liveDelivery: {
      exposures: hasLive ? exposures : null,
      correctTimely: hasLive ? correctTimely : null,
      timelyRecall:
        hasLive && liveOpportunities > 0 ? correctTimely / liveOpportunities : null,
      deliveryLatencyMs: spread(delivery),
    },
  };
}

const REPLAY_HOME = "/Users/replay";
/** Where every replay's clock starts: a fixed instant, so a run never depends on when it ran. */
const REPLAY_EPOCH = Date.UTC(2026, 0, 1);

/** Lets promise callbacks run (an engine step that awaits only settled work). */
async function drain() {
  for (let i = 0; i < 20; i++) await Promise.resolve();
}

/** A clock that moves only when the replay moves it; its timers run in due order. Self-contained, no test helper. */
class ManualEvalClock implements MainClock {
  #now: number;
  #timers: { due: number; run: () => void }[] = [];
  constructor(start = REPLAY_EPOCH) {
    this.#now = start;
  }
  now() {
    return this.#now;
  }
  setTimer(ms: number, run: () => void) {
    const timer = { due: this.#now + Math.max(0, ms), run };
    this.#timers.push(timer);
    return () => {
      this.#timers = this.#timers.filter((entry) => entry !== timer);
    };
  }
  /** When the earliest timer falls due; undefined when none waits. */
  nextDue() {
    return this.#timers.reduce<number | undefined>(
      (earliest, timer) =>
        earliest === undefined || timer.due < earliest ? timer.due : earliest,
      undefined
    );
  }
  async advanceTo(time: number) {
    await drain();
    for (;;) {
      const next = this.#timers.toSorted((a, b) => a.due - b.due)[0];
      if (!next || next.due > time) break;
      this.#timers = this.#timers.filter((entry) => entry !== next);
      this.#now = Math.max(this.#now, next.due);
      next.run();
      await drain();
    }
    this.#now = Math.max(this.#now, time);
    await drain();
  }
}

/**
 * Runs each case through the real engine: its files in a fresh pool (as if seen `ageSec` ago), every file present,
 * Spotlight empty, and the ranker answering what was recorded after its recorded latency on the manual clock.
 */
export async function replayLaneF(cases: readonly ReplayCase[]): Promise<EvalSample[]> {
  const samples: EvalSample[] = [];
  for (const entry of cases) {
    const oldestFirst = entry.files.toSorted((a, b) => b.ageSec - a.ageSec);
    const maxAge = Math.max(0, ...oldestFirst.map((file) => file.ageSec)) * 1000;
    // The replay clock starts at the oldest file; each file is admitted at its own moment.
    const replayClock = new ManualEvalClock();
    const now = replayClock.now() + maxAge;
    const replayPool = new HotFilePool({
      clock: replayClock,
      homeDirectory: REPLAY_HOME,
    });
    for (const file of oldestFirst) {
      await replayClock.advanceTo(now - file.ageSec * 1000);
      replayPool.admit({
        path: `${REPLAY_HOME}/Downloads/${file.name}`,
        source: file.source,
      });
    }
    await replayClock.advanceTo(now);
    const ranker = entry.ranker;
    const engine = new LaneFEngine({
      clock: replayClock,
      pool: replayPool,
      governance: new ProactivityGovernance(replayClock),
      telemetry: new ProactivityTelemetry(replayClock),
      homeDirectory: REPLAY_HOME,
      statProbe: async () => ({ inodeKey: "replay", mtimeMs: 0 }),
      spotlight: async () => [],
      ...(ranker
        ? {
            fileDecide: () =>
              new Promise<FileDecideResponse | null>((resolve) => {
                replayClock.setTimer(ranker.latencyMs, () => resolve(ranker.answer));
              }),
          }
        : {}),
    });
    const settledAtMs = replayClock.now();
    const guard = {
      authEpoch: 0,
      contextEpoch: 1,
      windowId: 1,
      inputTextHash: entry.id,
    };
    const state = { done: false };
    const pending = engine
      .decide({
        text: entry.text,
        appBundleId: entry.appBundleId,
        placeLabels: [entry.appBundleId],
        scopeKey: entry.id,
        settledAtMs,
        guard,
        isGuardCurrent: () => true,
        isDismissed: () => false,
        localOnly: false,
        localMatchEnabled: entry.localMatchEnabled,
        cloudRankEnabled: entry.cloudRankEnabled,
      })
      .finally(() => {
        state.done = true;
      });
    // Time moves exactly to each timer the engine set (its deadlines, the ranker's recorded latency), no further.
    await replayClock.advanceTo(replayClock.now());
    for (let step = 0; step < 64 && !state.done; step++) {
      const due = replayClock.nextDue();
      if (due === undefined) break;
      await replayClock.advanceTo(due);
    }
    const decision = await pending;
    const latencyMs = replayClock.now() - settledAtMs;
    samples.push({
      id: entry.id,
      split: entry.split,
      opportunity: entry.opportunity,
      expectedFile: entry.expectedFile,
      engineDecisionLatencyMs: latencyMs,
      // A replay puts no card on a screen: it carries no `live` evidence.
      decision:
        decision.kind === "show"
          ? { kind: "shown", file: decision.candidate.file.fileName, via: decision.via }
          : { kind: "abstained", reason: decision.reason },
    });
  }
  return samples;
}

const invokedPath = process.argv[1] ?? "";
if (invokedPath.endsWith("offline-eval.ts") && process.argv[2]) {
  const replay = process.argv[2] === "--replay";
  const samplesPath = replay ? process.argv[3] : process.argv[2];
  if (samplesPath)
    void import("node:fs/promises").then(async ({ readFile }) => {
      const text = await readFile(samplesPath, "utf8");
      const samples = replay
        ? await replayLaneF(parseReplayJsonl(text))
        : parseEvalJsonl(text);
      process.stdout.write(`${JSON.stringify(evaluateBlindSet(samples), null, 2)}\n`);
    });
}
