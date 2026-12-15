// The offline evaluation of lane F's ranking (REQ-GOV-02). It scores decisions against labels; it is no substitute
// for the 200+ labelled real-person blind samples per lane and the on-device P95 that gate a rollout. Two inputs,
// both redacted JSONL:
//
// - decided samples: one labelled moment each, with what the engine decided in shadow mode and, when the card was
//   really shown, the host's measured delivery latency;
// - replay cases: one labelled moment each with the text, the hot files and the ranker's recorded answer, which this
//   tool runs through the real `LaneFEngine` (on its own manual clock, with no file system and no network).
//
// A third input runs the same replay cases against the real ranker (`--live`): each moment goes through the real
// engine, and its one T1 call goes to a `file-decide` endpoint over the network, on the real clock. It runs only when
// `FILE_DECIDE_URL`, `FILE_DECIDE_TOKEN` and `FILE_DECIDE_WORKSPACE_ID` are set; no test or CI job sets them.
//
// Every replay first passes the text through the service's own entry (`laneFEntry`), with the case's two switches: a
// text it stops is decided by no engine and sends nothing, and one it lets through reaches the engine with the
// switches it gives. The two pools hold what the case writes: each file by its source, and a window's document
// (`ax_document`) by where the focus was when it was reported (`composerFocus`). Nothing else of the service is
// replayed: no settling of the text, no keeping or dropping of a card on screen, and no veto.
//
// It reports two separate things. `ranking` (any sample, replays included): how many files the engine chose, how
// many were the labelled file (with a Wilson interval), abstention shares, the share that timed out or was skipped,
// and the engine's decision latency. `liveDelivery` (only samples with real-device `live` evidence: the host's
// `shown` time and the moment the card stopped mattering): cards on screen, correct-and-timely cards, Timely Recall
// and delivery latency — all null without such samples. A replayed choice is never a delivered card. Only the blind
// split counts.
//
//   pnpm --dir clients/apps/electron exec tsx src/main/proactivity/test/offline-eval.ts samples.jsonl
//   pnpm --dir clients/apps/electron exec tsx src/main/proactivity/test/offline-eval.ts --replay cases.jsonl
//   FILE_DECIDE_URL=… FILE_DECIDE_TOKEN=… FILE_DECIDE_WORKSPACE_ID=… \
//     pnpm --dir clients/apps/electron exec tsx src/main/proactivity/test/offline-eval.ts --live cases.jsonl
import { z } from "zod";

import { realMainClock, type MainClock } from "../../clock";
import { ProactivityGovernance, ProactivityTelemetry } from "../arbiter-and-governance";
import { fileDecideBody, fileDecideResponseSchema } from "../proactive-api";
import { HotFilePool, T0_SOURCES, T1_SOURCES } from "../hot-file-pool";
import {
  LaneFEngine,
  type FileDecideRequest,
  type FileDecideResponse,
} from "../lane-f-engine";
import { laneFEntry } from "../scope-and-veto";
import { WorkingSet } from "../working-set";

/**
 * `tuning` calibrates the thresholds, `blind` alone measures them (never tuned on, its answers never written into
 * the moment), and `regression` holds engineering fixtures whose labelled file is written in: they check the
 * engine's behaviour and never count toward a ranking's precision.
 */
const SPLIT = z.enum(["tuning", "blind", "regression"]);

const decisionSchema = z.discriminatedUnion("kind", [
  z
    .object({
      kind: z.literal("shown"),
      file: z.string(),
      via: z.enum(["T0-A", "T1"]),
    })
    .strict(),
  z.object({ kind: z.literal("abstained"), reason: z.string() }).strict(),
]);

export const evalSampleSchema = z
  .object({
    id: z.string(),
    split: SPLIT,
    /** A labeller found a moment where offering a file would have helped. */
    opportunity: z.boolean(),
    /** The file that would have helped (redacted id), when `opportunity`. */
    expectedFile: z.string().nullable().default(null),
    decision: decisionSchema,
    /** From the settled text to the engine's decision. */
    engineDecisionLatencyMs: z.number().nonnegative().optional(),
    /**
     * The files local recall handed to T1 (replays, by `fileIdentity`): what a ranker could choose from. Recorded
     * also when the run has no ranker to ask.
     */
    t1Candidates: z.array(z.string()).optional(),
    /** A T1 request left for a ranker. Absent when none did: no ranker, a spent budget, a changed policy. */
    t1RequestSent: z.literal(true).optional(),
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
    split: SPLIT,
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
            /**
             * Its folder under the home directory (`Downloads` otherwise). Two files of one name live in two folders;
             * a file with a folder is labelled and picked as `folder/name`.
             */
            dir: z
              .string()
              .regex(/^[^/.][^/]*(?:\/[^/.][^/]*)*$/)
              .max(160)
              .optional(),
            source: z.enum([...T0_SOURCES, ...T1_SOURCES]),
            ageSec: z.number().nonnegative(),
            /**
             * Whole days, on the calendar of the Mac that runs the replay, since its `mtime`; it was last modified
             * when the pool saw it otherwise. A case that turns on a period gives it.
             */
            modifiedDaysAgo: z.number().int().nonnegative().optional(),
            /** Whole days, as for `modifiedDaysAgo`, since it was last open, as Spotlight records it; unknown otherwise. */
            openedDaysAgo: z.number().int().nonnegative().optional(),
            /** Seconds since it was last in front as a window's document (the working set); never otherwise. */
            frontAgoSec: z.number().nonnegative().optional(),
            /**
             * A window's document (`ax_document`) only, and required there: whether the focus was in a message box
             * the service accepts (no veto) when the document was reported. `true`: it enters the pool the local
             * answer reads; `false` (another app, an input method composing, a box too small…): only the ranker's.
             */
            composerFocus: z.boolean().optional(),
          })
          .strict()
      )
      .max(64),
    ranker: z
      .object({
        /**
         * The recorded answer. `pickFile` names the chosen file (by `fileIdentity`) instead of `pick`: the replay
         * answers the id the request gave a candidate of that name and modified date, or `none` when no single
         * candidate is it (two candidates alike in both are alike to any ranker).
         */
        answer: z
          .object({
            need_bp: z.number(),
            pick: z.string().optional(),
            pickFile: z.string().optional(),
            top1_bp: z.number(),
            margin_bp: z.number(),
          })
          .strict()
          .refine(
            (answer) => (answer.pick === undefined) !== (answer.pickFile === undefined),
            {
              message: "exactly one of pick and pickFile",
            }
          )
          .nullable(),
        latencyMs: z.number().nonnegative(),
      })
      .strict()
      .optional(),
  })
  .strict()
  .superRefine((entry, context) => {
    for (const file of entry.files)
      if ((file.source === "ax_document") !== (file.composerFocus !== undefined))
        context.addIssue({
          code: "custom",
          message:
            file.source === "ax_document"
              ? `case ${entry.id}: the window's document ${file.name} needs composerFocus`
              : `case ${entry.id}: ${file.name} (${file.source}) takes no composerFocus`,
        });
  })
  // A recorded answer is written by whoever wrote the case: it measures the replay, never the ranker.
  .refine((entry) => !(entry.split === "blind" && entry.ranker?.answer != null), {
    message:
      "a blind case carries no recorded ranker answer: label it regression, or ask the real ranker (--live)",
  });
export type ReplayCase = z.infer<typeof replayCaseSchema>;

/** Abstentions that mean the ranker did not answer usefully in time (a timeout, a skip or a yield). */
const TIMEOUT_REASONS = new Set(["t1_no_answer", "t1_timeout", "t1_late", "t1_budget"]);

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
/**
 * Every replay's "now": noon on 15 May 2026 on the calendar of the Mac that runs it, the middle of its week, month
 * and quarter. `modifiedDaysAgo` counts whole days on that calendar too. So "now" and every such file have the same
 * calendar date in every time zone, and a period a case names holds the same of them wherever the replay runs.
 */
export const REPLAY_NOW = new Date(2026, 4, 15, 12).getTime();
/** Noon, `days` whole calendar days before `REPLAY_NOW`. */
const replayDaysAgo = (days: number) => new Date(2026, 4, 15 - days, 12).getTime();

/** Lets promise callbacks run (an engine step that awaits only settled work). */
async function drain() {
  for (let i = 0; i < 20; i++) await Promise.resolve();
}

/** A clock a replay can set its time on. */
interface ReplayClock extends MainClock {
  advanceTo(time: number): Promise<void>;
}

/** A clock that moves only when the replay moves it; its timers run in due order. Self-contained, no test helper. */
class ManualEvalClock implements ReplayClock {
  #now: number;
  #timers: { due: number; run: () => void }[] = [];
  constructor(start: number) {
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

/** A running clock (Main's real one), set to the replay's time: the network call runs on its time from there. */
class ShiftedClock implements ReplayClock {
  readonly #base: MainClock;
  #offset = 0;
  constructor(base: MainClock) {
    this.#base = base;
  }
  now() {
    return this.#base.now() + this.#offset;
  }
  setTimer(ms: number, run: () => void) {
    return this.#base.setTimer(ms, run);
  }
  async advanceTo(time: number) {
    this.#offset = time - this.#base.now();
  }
}

/**
 * Runs one case through the real engine, as the service would: its text through the service's gate, then its files
 * in a fresh pool (each admitted `ageSec` before `REPLAY_NOW`, modified `modifiedDaysAgo` before it), every file
 * present and Spotlight empty. `settle` moves time until the decision is made.
 */
/** How a replay labels a file: `folder/name` when the case gives it a folder, its name otherwise. */
function fileIdentity(file: { name: string; dir?: string | undefined }) {
  return file.dir === undefined ? file.name : `${file.dir}/${file.name}`;
}

/** A ranker for a replay: it also gets each candidate's `fileIdentity` (null when two files fit its metadata). */
type ReplayRanker = (
  request: FileDecideRequest,
  signal: AbortSignal,
  identities: (string | null)[]
) => Promise<FileDecideResponse | null>;

/** An age as the server words it for the ranker (`age/1` in `proactive_file_decide_endpoints.ex`): whole units. */
function ageWords(seconds: number | undefined) {
  if (seconds === undefined) return undefined;
  if (seconds < 60) return `${seconds} s`;
  if (seconds < 3_600) return `${Math.floor(seconds / 60)} min`;
  if (seconds < 86_400) return `${Math.floor(seconds / 3_600)} h`;
  return `${Math.floor(seconds / 86_400)} d`;
}

/**
 * What a ranker can tell a candidate by is what the server's question says of it, and that words an age in whole
 * minutes, hours or days. Two candidates alike in all of it are one to the ranker (16 min old both, at 1000 and
 * 1001 seconds), so a recorded `pickFile` can name neither.
 */
const asRanked = (candidate: FileDecideRequest["candidates"][number]) =>
  JSON.stringify({
    ...candidate,
    id: undefined,
    age_sec: ageWords(candidate.age_sec),
    front_ago_sec: ageWords(candidate.front_ago_sec),
  });

async function runCase(
  entry: ReplayCase,
  clock: ReplayClock,
  fileDecide: ReplayRanker | undefined,
  settle: (done: () => boolean) => Promise<void>
): Promise<EvalSample> {
  const base = {
    id: entry.id,
    split: entry.split,
    opportunity: entry.opportunity,
    expectedFile: entry.expectedFile,
  };
  const reach = laneFEntry(entry.text);
  if (reach.kind !== "evaluate")
    return {
      ...base,
      engineDecisionLatencyMs: 0,
      decision: {
        kind: "abstained",
        reason: reach.kind === "refused" ? "hard_refusal" : "length",
      },
    };
  const now = REPLAY_NOW;
  const pool = new HotFilePool({ clock, homeDirectory: REPLAY_HOME });
  const workingSet = new WorkingSet(clock);
  const recallPool = new HotFilePool({ clock, homeDirectory: REPLAY_HOME });
  const mtimes = new Map<string, number>();
  const identityOf = new Map<string, string>();
  const pathOf = (file: ReplayCase["files"][number]) =>
    `${REPLAY_HOME}/${file.dir ?? "Downloads"}/${file.name}`;
  // Every admission and every time a document was in front, in the order they happened.
  const events = [
    ...entry.files.map((file) => ({
      at: now - file.ageSec * 1000,
      file,
      front: false,
    })),
    ...entry.files
      .filter((file) => file.frontAgoSec !== undefined)
      .map((file) => ({ at: now - file.frontAgoSec! * 1000, file, front: true })),
  ].toSorted((a, b) => a.at - b.at || Number(a.front) - Number(b.front));
  for (const { at, file, front } of events) {
    await clock.advanceTo(at);
    const path = pathOf(file);
    if (front) {
      workingSet.observeFront({ kind: "file", key: path });
      continue;
    }
    // Spotlight's record, and a window's document reported with no message box in focus, only the ranker reads.
    (file.source === "spotlight_recent" ||
    (file.source === "ax_document" && !file.composerFocus)
      ? recallPool
      : pool
    ).admit({
      path,
      source: file.source,
      ...(file.openedDaysAgo === undefined
        ? {}
        : { openedAtMs: replayDaysAgo(file.openedDaysAgo) }),
      // Only Spotlight's record tells the pool a file's `mtime` before any probe.
      ...(file.modifiedDaysAgo === undefined || file.source !== "spotlight_recent"
        ? {}
        : { modifiedAtMs: replayDaysAgo(file.modifiedDaysAgo) }),
    });
    identityOf.set(path, fileIdentity(file));
    mtimes.set(
      path,
      file.modifiedDaysAgo === undefined
        ? now - file.ageSec * 1000
        : replayDaysAgo(file.modifiedDaysAgo)
    );
  }
  await clock.advanceTo(now);
  // The candidates the engine hands to T1, each by the file it is on this Mac (its path, never guessed back from
  // what the request says of it), also when no ranker is there to ask.
  let recalledForT1: string[] | undefined;
  let requestSent = false;
  const tellable = (request: FileDecideRequest, identities: readonly string[]) =>
    request.candidates.map((candidate, index) =>
      request.candidates.filter((other) => asRanked(other) === asRanked(candidate))
        .length === 1
        ? identities[index]!
        : null
    );
  const engine = new LaneFEngine({
    clock,
    pool,
    governance: new ProactivityGovernance(clock),
    telemetry: new ProactivityTelemetry(clock),
    homeDirectory: REPLAY_HOME,
    recallPool,
    workingSet,
    statProbe: async (path) => ({ inodeKey: path, mtimeMs: mtimes.get(path) ?? now }),
    spotlight: async () => ({ paths: [], truncated: false }),
    onT1Candidates: (candidates) => {
      recalledForT1 = candidates.map(
        (candidate) => identityOf.get(candidate.file.path) ?? candidate.file.fileName
      );
    },
    ...(fileDecide
      ? {
          fileDecide: (request: FileDecideRequest, signal: AbortSignal) => {
            requestSent = true;
            return fileDecide(request, signal, tellable(request, recalledForT1!));
          },
        }
      : {}),
  });
  const settledAtMs = clock.now();
  const settledAtMonoMs = clock.monotonicNowMs?.() ?? settledAtMs;
  const state = { done: false };
  const pending = engine
    .decide({
      text: entry.text,
      appBundleId: entry.appBundleId,
      placeLabels: [entry.appBundleId],
      scopeKey: entry.id,
      settledAtMs,
      settledAtMonoMs,
      guard: { authEpoch: 0, contextEpoch: 1, windowId: 1, inputTextHash: entry.id },
      isGuardCurrent: () => true,
      isDismissed: () => false,
      localOnly: false,
      localMatchEnabled: entry.localMatchEnabled,
      cloudRankEnabled: entry.cloudRankEnabled,
    })
    .finally(() => {
      state.done = true;
    });
  await settle(() => state.done);
  const decision = await pending;
  return {
    ...base,
    engineDecisionLatencyMs: clock.now() - settledAtMs,
    ...(recalledForT1 ? { t1Candidates: recalledForT1 } : {}),
    ...(requestSent ? { t1RequestSent: true as const } : {}),
    // A replay puts no card on a screen: it carries no `live` evidence.
    decision:
      decision.kind === "show"
        ? {
            kind: "shown",
            file:
              identityOf.get(decision.candidate.file.path) ??
              decision.candidate.file.fileName,
            via: decision.via,
          }
        : { kind: "abstained", reason: decision.reason },
  };
}

/** The recorded answer, with `pickFile` resolved to the id the request gave that file (`none` when it has none). */
function recordedAnswer(
  answer: NonNullable<NonNullable<ReplayCase["ranker"]>["answer"]>,
  identities: (string | null)[]
): FileDecideResponse {
  const { pickFile, pick, ...rest } = answer;
  if (pickFile === undefined) return { ...rest, pick: pick! };
  const index = identities.indexOf(pickFile);
  return { ...rest, pick: index === -1 ? "none" : `c${index}` };
}

/**
 * Runs each case through the real engine on its own manual clock, the ranker answering what was recorded after its
 * recorded latency.
 */
export async function replayLaneF(cases: readonly ReplayCase[]): Promise<EvalSample[]> {
  const samples: EvalSample[] = [];
  for (const entry of cases) {
    const maxAge =
      Math.max(
        0,
        ...entry.files.flatMap((file) => [file.ageSec, file.frontAgoSec ?? 0])
      ) * 1000;
    // The replay clock starts at the oldest file; each file is admitted at its own moment.
    const clock = new ManualEvalClock(REPLAY_NOW - maxAge);
    const ranker = entry.ranker;
    const fileDecide: ReplayRanker | undefined = ranker
      ? (_request, _signal, identities) =>
          new Promise<FileDecideResponse | null>((resolve) => {
            clock.setTimer(ranker.latencyMs, () =>
              resolve(ranker.answer ? recordedAnswer(ranker.answer, identities) : null)
            );
          })
      : undefined;
    samples.push(
      await runCase(entry, clock, fileDecide, async (done) => {
        // Time moves exactly to each timer the engine set (its deadlines, the ranker's recorded latency), no further.
        await clock.advanceTo(clock.now());
        for (let step = 0; step < 64 && !done(); step++) {
          const due = clock.nextDue();
          if (due === undefined) break;
          await clock.advanceTo(due);
        }
      })
    );
  }
  return samples;
}

export interface LiveRanker {
  /** The `file-decide` endpoint's full URL. */
  url: string;
  token: string;
  workspaceId: string;
  fetch?: typeof globalThis.fetch;
  /** The clock the T1 budget runs on (Main's real clock). */
  clock?: MainClock;
}

/**
 * Runs each case through the real engine against the real ranker over the network, on the real clock (the 500 ms
 * T1 budget included). Only the case's recorded `ranker` is ignored.
 */
export async function liveLaneF(
  cases: readonly ReplayCase[],
  {
    url,
    token,
    workspaceId,
    fetch = globalThis.fetch,
    clock = realMainClock,
  }: LiveRanker
): Promise<EvalSample[]> {
  const fileDecide: ReplayRanker = async (request, signal) => {
    try {
      const response = await fetch(url, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          authorization: `Bearer ${token}`,
        },
        body: JSON.stringify(fileDecideBody(request, workspaceId)),
        signal,
      });
      if (!response.ok) return null;
      const parsed = fileDecideResponseSchema.safeParse(await response.json());
      return parsed.success && parsed.data.ok ? parsed.data : null;
    } catch {
      return null;
    }
  };
  const samples: EvalSample[] = [];
  for (const entry of cases)
    samples.push(
      await runCase(entry, new ShiftedClock(clock), fileDecide, async () => undefined)
    );
  return samples;
}

/** A count over its own raw denominator. */
export interface Ratio {
  count: number;
  of: number;
}
const ratio = (count: number, of: number): Ratio => ({ count, of });
const isLocal = (via: string) => via !== "T1";
const isRanked = (via: string) => via === "T1";
/** The sample's choice, made by a `via` that passes, is its labelled file. */
const choseRight = (sample: EvalSample, via: (via: string) => boolean) =>
  sample.decision.kind === "shown" &&
  via(sample.decision.via) &&
  sample.decision.file === sample.expectedFile;

/**
 * One split's three layers, each over its own raw denominator, with a layer the run did not measure named
 * `unmeasured` instead of a number:
 *
 *   1. `candidateRecall`: labelled moments whose file the local recall found: answered locally, or among the at
 *      most 8 candidates of the T1 request (recall@8). Always measured: it is the engine's own work.
 *   2. `ranker`: what the T1 ranker chose, over its choices (precision) and over the moments whose file reached it.
 *      Measured only against the real ranker (`liveLaneF`); a replay's recorded or labelled answer is no Jev.
 *   3. `hostTimely`: cards a real Mac put on screen in time, over its labelled moments. Measured only from samples
 *      with real-device `live` evidence.
 *
 * Also: local (T0) answers and how many were right; what moments without an opportunity cost: choices,
 * `t1CandidateSets` (local recall had candidates for T1) and `t1Requests` (a request left for a ranker; none does
 * in a run without one); and how many T1 requests the ranker left unclassified (no usable answer: skipped, failed
 * or late).
 */
export function layeredReport(
  samples: readonly EvalSample[],
  { split, rankerMeasured }: { split: EvalSample["split"]; rankerMeasured: boolean }
) {
  const set = samples.filter((sample) => sample.split === split);
  const labelled = set.filter(
    (sample) => sample.opportunity && sample.expectedFile !== null
  );
  const reachedRanker = labelled.filter((sample) =>
    sample.t1Candidates?.includes(sample.expectedFile!)
  );
  const rankedChoices = set.filter(
    (sample) => sample.decision.kind === "shown" && sample.decision.via === "T1"
  );
  const localChoices = set.filter(
    (sample) => sample.decision.kind === "shown" && sample.decision.via !== "T1"
  );
  const live = labelled.filter((sample) => sample.live !== undefined);
  const withoutOpportunity = set.filter((sample) => !sample.opportunity);
  return {
    split,
    samples: set.length,
    candidateRecall: ratio(
      labelled.filter(
        (sample) =>
          choseRight(sample, isLocal) ||
          sample.t1Candidates?.includes(sample.expectedFile!)
      ).length,
      labelled.length
    ),
    ranker: rankerMeasured
      ? {
          precision: ratio(
            rankedChoices.filter(
              (sample) => sample.opportunity && choseRight(sample, isRanked)
            ).length,
            rankedChoices.length
          ),
          recallOfReached: ratio(
            reachedRanker.filter((sample) => choseRight(sample, isRanked)).length,
            reachedRanker.length
          ),
          unclassified: ratio(
            set.filter(
              (sample) =>
                sample.t1RequestSent &&
                sample.decision.kind === "abstained" &&
                TIMEOUT_REASONS.has(sample.decision.reason)
            ).length,
            set.filter((sample) => sample.t1RequestSent).length
          ),
        }
      : ("unmeasured" as const),
    hostTimely:
      live.length > 0
        ? ratio(
            live.filter(
              (sample) =>
                sample.decision.kind === "shown" &&
                sample.decision.file === sample.expectedFile &&
                sample.live!.shownLatencyMs !== null &&
                sample.live!.shownLatencyMs <= sample.live!.opportunityDeadlineMs
            ).length,
            live.length
          )
        : ("unmeasured" as const),
    local: ratio(
      localChoices.filter((sample) => sample.opportunity && choseRight(sample, isLocal))
        .length,
      localChoices.length
    ),
    withoutOpportunity: {
      moments: withoutOpportunity.length,
      choices: withoutOpportunity.filter((sample) => sample.decision.kind === "shown")
        .length,
      t1CandidateSets: withoutOpportunity.filter(
        (sample) => sample.t1Candidates !== undefined
      ).length,
      t1Requests: withoutOpportunity.filter((sample) => sample.t1RequestSent).length,
    },
  };
}

/** Every split a run holds, each in its layers. */
function layersBySplit(samples: readonly EvalSample[], rankerMeasured: boolean) {
  return [...new Set(samples.map((sample) => sample.split))].map((split) =>
    layeredReport(samples, { split, rankerMeasured })
  );
}

const invokedPath = process.argv[1] ?? "";
if (invokedPath.endsWith("offline-eval.ts") && process.argv[2]) {
  const mode = process.argv[2];
  const samplesPath = mode === "--replay" || mode === "--live" ? process.argv[3] : mode;
  if (samplesPath)
    void import("node:fs/promises").then(async ({ readFile }) => {
      const text = await readFile(samplesPath, "utf8");
      if (mode === "--live") {
        const { FILE_DECIDE_URL, FILE_DECIDE_TOKEN, FILE_DECIDE_WORKSPACE_ID } =
          process.env;
        if (!FILE_DECIDE_URL || !FILE_DECIDE_TOKEN || !FILE_DECIDE_WORKSPACE_ID) {
          process.stderr.write(
            "--live needs FILE_DECIDE_URL, FILE_DECIDE_TOKEN and FILE_DECIDE_WORKSPACE_ID\n"
          );
          process.exitCode = 2;
          return;
        }
        const samples = await liveLaneF(parseReplayJsonl(text), {
          url: FILE_DECIDE_URL,
          token: FILE_DECIDE_TOKEN,
          workspaceId: FILE_DECIDE_WORKSPACE_ID,
        });
        const report = {
          blind: evaluateBlindSet(samples),
          layers: layersBySplit(samples, true),
        };
        process.stdout.write(`${JSON.stringify(report, null, 2)}\n`);
        return;
      }
      if (mode === "--replay") {
        const samples = await replayLaneF(parseReplayJsonl(text));
        const report = {
          blind: evaluateBlindSet(samples),
          layers: layersBySplit(samples, false),
        };
        process.stdout.write(`${JSON.stringify(report, null, 2)}\n`);
        return;
      }
      process.stdout.write(
        `${JSON.stringify(evaluateBlindSet(parseEvalJsonl(text)), null, 2)}\n`
      );
    });
}
