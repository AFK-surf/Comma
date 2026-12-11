// One card at a time, and few of them (REQ-GOV-01, REQ-GOV-03, REQ-ARCH-03, REQ-GOV-04). The arbiter decides whether
// lane F may show now; governance holds dismissals, cooldowns, mutes, daily budgets and the authorization epoch, all
// in Main's memory; telemetry keeps bounded latency and outcome records for the shadow evaluation.
import { createHash } from "node:crypto";

import type { MainClock } from "../clock";

// -- Arbiter ----------------------------------------------------------------------

export type ArbiterVerdict = "show" | "suppressed";

/**
 * `ActiveProposalArbiter`: explicit surfaces (AirDrop, a Settings preview, an active Computer Use run) outrank lane F,
 * which outranks lanes R and T's proposal rows. F reads the explicit flag before it shows, so it never shows first and
 * apologizes after. An R or T row asks first too: it shows only while neither an explicit surface nor an F card is up,
 * and it is taken down (synchronously, well inside REQ-GOV-01's 250 ms) the moment one of them comes.
 */
export class ActiveProposalArbiter {
  readonly #explicit = new Set<string>();
  #proposalFloatVisible = false;
  #fileCardVisible = false;
  readonly #hideFileCard: () => void;
  readonly #proposalFloatPreempted = new Set<() => void>();

  constructor({ hideFileCard }: { hideFileCard: () => void }) {
    this.#hideFileCard = hideFileCard;
  }

  get explicitActive() {
    return this.#explicit.size > 0;
  }

  get fileCardVisible() {
    return this.#fileCardVisible;
  }

  /** An explicit surface (`airdrop`, `settings_preview`, `computer_use`) became active or idle. */
  setExplicit(surface: string, active: boolean) {
    if (active) {
      this.#explicit.add(surface);
      if (this.#fileCardVisible) {
        this.#fileCardVisible = false;
        this.#hideFileCard();
      }
      this.#preemptProposalFloat();
    } else this.#explicit.delete(surface);
  }

  get proposalFloatVisible() {
    return this.#proposalFloatVisible;
  }

  setProposalFloatVisible(visible: boolean) {
    this.#proposalFloatVisible = visible;
  }

  /** Lane R or T asks to show its rows; on `show` the caller shows them now. */
  requestProposalFloat(): ArbiterVerdict {
    if (this.#explicit.size > 0 || this.#fileCardVisible) return "suppressed";
    return "show";
  }

  /** Called, synchronously, when the R/T rows must go (an F card or an explicit surface came). */
  onProposalFloatPreempted(listener: () => void) {
    this.#proposalFloatPreempted.add(listener);
    return () => void this.#proposalFloatPreempted.delete(listener);
  }

  #preemptProposalFloat() {
    if (!this.#proposalFloatVisible) return;
    this.#proposalFloatVisible = false;
    for (const listener of this.#proposalFloatPreempted) listener();
  }

  /** Lane F asks to show; on `show` the caller shows the card now. */
  requestFileCard(): ArbiterVerdict {
    if (this.#explicit.size > 0) return "suppressed";
    this.#preemptProposalFloat();
    this.#fileCardVisible = true;
    return "show";
  }

  /** The F card is gone (hidden, acted on or replaced). */
  fileCardHidden() {
    this.#fileCardVisible = false;
  }
}

// -- Governance ---------------------------------------------------------------------

export const DISMISS_TTL_MS = 24 * 60 * 60 * 1000;
export const APP_COOLDOWN_MS = 30 * 60 * 1000;
export const MUTE_AFTER_REJECTIONS = 3;
export const MUTE_MS = 7 * 24 * 60 * 60 * 1000;
export const DAILY_SHOW_LIMIT = 8;
export const DAILY_T1_LIMIT = 120;

export interface DismissKey {
  authEpoch: number;
  appBundleId: string;
  peerHash: string;
  canonicalPath: string;
  /** The window the card stood beside: a file taken there stays quiet in that window only. */
  windowId?: number;
}

export interface MutedApp {
  bundleId: string;
  appName: string;
  mutedUntilMs: number;
}

const twoDigits = (n: number) => String(n).padStart(2, "0");

/** The local calendar day of `ms`, which the daily budgets reset on: `YYYY-MM-DD`. */
function dayOf(ms: number) {
  const date = new Date(ms);
  return `${date.getFullYear()}-${twoDigits(date.getMonth() + 1)}-${twoDigits(date.getDate())}`;
}

/**
 * The calendar day a saved state was written on. Version 1 wrote it with a zero-based month and no padding
 * (`2026-11-11` for 11 December 2026); version 2 writes `YYYY-MM-DD`. Null when a version 1 day is no date.
 */
function savedDay(state: PersistedGovernance): string | null {
  if (state.version === 2) return state.day;
  const parts = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(state.day);
  if (!parts) return null;
  const month = Number(parts[2]) + 1;
  const date = Number(parts[3]);
  if (month > 12 || date < 1 || date > 31) return null;
  return `${parts[1]}-${twoDigits(month)}-${twoDigits(date)}`;
}

/**
 * What governance keeps across restarts: device-level counters and mute ends, with no path, text or app name.
 * Written to a small local state file so a restart does not reset the daily budgets or a 7-day mute.
 */
export interface PersistedGovernance {
  /** 1: `day` has a zero-based month (written before the day key was fixed); 2: `day` is `YYYY-MM-DD`. */
  version: 1 | 2;
  day: string;
  shownToday: number;
  t1Today: number;
  mutes: { bundleId: string; mutedUntilMs: number }[];
}

export function isPersistedGovernance(value: unknown): value is PersistedGovernance {
  const v = value as Partial<PersistedGovernance> | null;
  return (
    !!v &&
    (v.version === 1 || v.version === 2) &&
    typeof v.day === "string" &&
    Number.isInteger(v.shownToday) &&
    Number.isInteger(v.t1Today) &&
    Array.isArray(v.mutes) &&
    v.mutes.length <= 256 &&
    v.mutes.every(
      (mute) =>
        typeof mute?.bundleId === "string" &&
        mute.bundleId.length <= 255 &&
        Number.isFinite(mute.mutedUntilMs)
    )
  );
}

export class ProactivityGovernance {
  readonly #clock: MainClock;
  readonly #onChanged: ((state: PersistedGovernance) => void) | undefined;
  #authEpoch = 0;
  /** Digest of (auth epoch, app, conversation, path) → when the dismissal ends; no path is kept in the clear. */
  readonly #dismissals = new Map<string, number>();
  /** `(lane, app)` → when its cooldown ends. */
  readonly #cooldowns = new Map<string, number>();
  readonly #rejections = new Map<string, number>();
  readonly #mutes = new Map<string, MutedApp>();
  #day: string;
  #shownToday = 0;
  #t1Today = 0;

  constructor(clock: MainClock, onChanged?: (state: PersistedGovernance) => void) {
    this.#clock = clock;
    this.#onChanged = onChanged;
    this.#day = dayOf(clock.now());
  }

  /** Takes back the counters and mutes saved before a restart; a saved day that is over counts nothing. */
  restore(state: PersistedGovernance) {
    const now = this.#clock.now();
    if (savedDay(state) === dayOf(now)) {
      this.#shownToday = Math.max(this.#shownToday, state.shownToday);
      this.#t1Today = Math.max(this.#t1Today, state.t1Today);
    }
    for (const mute of state.mutes)
      if (mute.mutedUntilMs > now && !this.#mutes.has(mute.bundleId))
        this.#mutes.set(mute.bundleId, {
          bundleId: mute.bundleId,
          appName: mute.bundleId,
          mutedUntilMs: mute.mutedUntilMs,
        });
  }

  persisted(): PersistedGovernance {
    this.#rollDay();
    return {
      version: 2,
      day: this.#day,
      shownToday: this.#shownToday,
      t1Today: this.#t1Today,
      mutes: this.mutedApps().map(({ bundleId, mutedUntilMs }) => ({
        bundleId,
        mutedUntilMs,
      })),
    };
  }

  #changed() {
    this.#onChanged?.(this.persisted());
  }

  get authEpoch() {
    return this.#authEpoch;
  }

  /** REQ-ARCH-03: a new account, workspace or a sensor switched off. Returns the new epoch. */
  bumpAuthEpoch() {
    this.#authEpoch++;
    // Dismissals name files and conversations of the old account: they go. Device counters and mutes stay.
    this.#dismissals.clear();
    return this.#authEpoch;
  }

  #rollDay() {
    const today = dayOf(this.#clock.now());
    if (today !== this.#day) {
      this.#day = today;
      this.#shownToday = 0;
      this.#t1Today = 0;
    }
  }

  stats() {
    this.#rollDay();
    return {
      shownCount: this.#shownToday,
      dailyShowLimit: DAILY_SHOW_LIMIT,
      t1Calls: this.#t1Today,
      dailyT1Limit: DAILY_T1_LIMIT,
    };
  }

  mutedApps(): MutedApp[] {
    const now = this.#clock.now();
    for (const [bundleId, mute] of this.#mutes)
      if (mute.mutedUntilMs <= now) this.#mutes.delete(bundleId);
    return [...this.#mutes.values()];
  }

  /** Why lane F may not show in `appBundleId` now, or null. */
  showBlocked(appBundleId: string): "muted" | "cooldown" | "daily_limit" | null {
    this.#rollDay();
    const now = this.#clock.now();
    const mute = this.#mutes.get(appBundleId);
    if (mute && mute.mutedUntilMs > now) return "muted";
    const cooldown = this.#cooldowns.get(`F|${appBundleId}`);
    if (cooldown !== undefined && cooldown > now) return "cooldown";
    if (this.#shownToday >= DAILY_SHOW_LIMIT) return "daily_limit";
    return null;
  }

  /** Dismissed in this conversation, or taken in this window. */
  isDismissed(key: DismissKey) {
    return (
      this.#quiet(dismissKeyDigest(key)) ||
      (key.windowId !== undefined && this.#quiet(takenKeyDigest(key, key.windowId)))
    );
  }

  #quiet(digest: string) {
    const until = this.#dismissals.get(digest);
    if (until === undefined) return false;
    if (until > this.#clock.now()) return true;
    this.#dismissals.delete(digest);
    return false;
  }

  /** How many dismissals are kept (for tests and diagnostics). */
  get dismissalCount() {
    return this.#dismissals.size;
  }

  recordShown() {
    this.#rollDay();
    this.#shownToday++;
    this.#changed();
  }

  /** May the T1 ranker be called once more today? Counts the call when it may. */
  takeT1Call(): boolean {
    this.#rollDay();
    if (this.#t1Today >= DAILY_T1_LIMIT) return false;
    this.#t1Today++;
    this.#changed();
    return true;
  }

  /**
   * The person took the file: it is in that window's draft now, so offering it there again is noise. It stays quiet
   * in that window (at most 24 h), not in the whole conversation: a new draft has the same title until it gets a
   * subject. The app is not cooled down and its rejection count starts again.
   */
  recordAccepted(key: DismissKey) {
    this.#rejections.delete(key.appBundleId);
    if (key.windowId !== undefined)
      this.#dismissals.set(
        takenKeyDigest(key, key.windowId),
        this.#clock.now() + DISMISS_TTL_MS
      );
  }

  /**
   * The person dismissed a card (or let it go unused): the same file in the same conversation stays quiet 24 h, the
   * app 30 min, and a third rejection in a row mutes the app for 7 days.
   */
  recordRejected(
    key: DismissKey,
    appName: string,
    { explicit }: { explicit: boolean }
  ) {
    const now = this.#clock.now();
    for (const [digest, until] of this.#dismissals)
      if (until <= now) this.#dismissals.delete(digest);
    if (explicit) this.#dismissals.set(dismissKeyDigest(key), now + DISMISS_TTL_MS);
    this.#cooldowns.set(`F|${key.appBundleId}`, now + APP_COOLDOWN_MS);
    const count = (this.#rejections.get(key.appBundleId) ?? 0) + 1;
    this.#rejections.set(key.appBundleId, count);
    if (count >= MUTE_AFTER_REJECTIONS) {
      this.#rejections.delete(key.appBundleId);
      this.#mutes.set(key.appBundleId, {
        bundleId: key.appBundleId,
        appName,
        mutedUntilMs: now + MUTE_MS,
      });
      this.#changed();
    }
  }

  unmute(bundleId: string) {
    const had = this.#mutes.delete(bundleId);
    this.#rejections.delete(bundleId);
    this.#cooldowns.delete(`F|${bundleId}`);
    if (had) this.#changed();
    return had;
  }

  /** Settings › Reset: dismissals, cooldowns, rejection counts and mutes go; the daily budgets stay. */
  resetCooldowns() {
    this.#dismissals.clear();
    this.#cooldowns.clear();
    this.#rejections.clear();
    this.#mutes.clear();
    this.#changed();
  }
}

/** A one-way digest of the dismissal: the path and conversation cannot be read back from memory. */
function dismissKeyDigest(key: DismissKey) {
  return createHash("sha256")
    .update(
      JSON.stringify([key.authEpoch, key.appBundleId, key.peerHash, key.canonicalPath])
    )
    .digest("base64url");
}

function takenKeyDigest(key: DismissKey, windowId: number) {
  return createHash("sha256")
    .update(
      JSON.stringify([
        "taken",
        key.authEpoch,
        key.appBundleId,
        windowId,
        key.canonicalPath,
      ])
    )
    .digest("base64url");
}

// -- Telemetry --------------------------------------------------------------------

/**
 * REQ-F-02 / REQ-GOV-04: each latency is reported on its own, never as one blended number.
 *
 * - `f_t0_stable_to_unoccluded_receipt`: settled text → Host `shown` receipt (ordered in, unoccluded on the
 *   first display-link refresh callback). What production Main can honestly measure.
 * - `f_t0_stable_to_frame`: settled text → proven hardware first-frame pixels on screen. Remains empty (`null`)
 *   in production Main because AppKit/display-link cannot prove WindowServer composition; verified separately by
 *   on-device presentation measurement.
 */
export type LatencyStage =
  | "f_total_with_debounce"
  | "f_t0_stable_to_unoccluded_receipt"
  | "f_t0_stable_to_frame"
  | "f_spotlight"
  | "f_t1_end_to_end";

/** `ignored`: the card timed out untouched, which is no rejection. */
export type OutcomeKind =
  | "shown"
  | "accepted"
  | "dismissed"
  | "ignored"
  | "withdrawn"
  | "abstained";

/**
 * Lane F's funnel, one counter per gate a settled text passes or stops at: no text, no file name, no path, only
 * counts. `hard_refusal` and `non_file_target` stop before the engine (`fileSuggestionGate`); `no_evidence` is a
 * moment the engine would not ask its ranker about, `no_evidence_lexical` one where a file's name still matched (the
 * share that a wider admission would ask about). `abstained_other` holds the engine's remaining abstentions (a
 * switch off, the context moved, a bulk paste).
 */
export const FUNNEL_STAGES = [
  "hard_refusal",
  "non_file_target",
  "decided",
  "no_evidence",
  "no_evidence_lexical",
  "no_candidates",
  "t0_direct",
  "t1_budget_cap",
  "t1_sent",
  "t1_shown",
  "t1_abstained",
  "t1_timeout",
  "t1_no_answer",
  "abstained_other",
] as const;
export type FunnelStage = (typeof FUNNEL_STAGES)[number];

export interface TelemetryRecord {
  atMs: number;
  kind: "latency" | "outcome";
  stage?: LatencyStage;
  ms?: number;
  outcome?: OutcomeKind;
  /** Why it abstained or was withdrawn; a fixed vocabulary, never text or paths. */
  reason?: string;
  via?: "T0-A" | "T0-B" | "T1";
  /** Shadow mode: decided but not shown. */
  shadow?: boolean;
}

/** In-memory ring of at most `capacity` records: aggregate facts only, no text, file names or paths. */
export class ProactivityTelemetry {
  readonly #records: TelemetryRecord[] = [];
  readonly #funnel = new Map<FunnelStage, number>();
  readonly #capacity: number;
  readonly #clock: MainClock;

  constructor(clock: MainClock, capacity = 1_000) {
    this.#clock = clock;
    this.#capacity = capacity;
  }

  latency(stage: LatencyStage, ms: number) {
    this.#push({ atMs: this.#clock.now(), kind: "latency", stage, ms });
  }

  outcome(
    outcome: OutcomeKind,
    details: Pick<TelemetryRecord, "reason" | "via" | "shadow"> = {}
  ) {
    this.#push({ atMs: this.#clock.now(), kind: "outcome", outcome, ...details });
  }

  /** Counts one settled text at `stage` of lane F's funnel. */
  funnel(stage: FunnelStage) {
    this.#funnel.set(stage, (this.#funnel.get(stage) ?? 0) + 1);
  }

  /** A copy of the funnel's counters, every stage present. */
  funnelSnapshot(): Readonly<Record<FunnelStage, number>> {
    return Object.fromEntries(
      FUNNEL_STAGES.map((stage) => [stage, this.#funnel.get(stage) ?? 0])
    ) as Record<FunnelStage, number>;
  }

  records(): readonly TelemetryRecord[] {
    return this.#records;
  }

  /** P50/P95/P99 of one stage, or null without samples. */
  percentiles(stage: LatencyStage) {
    const values = this.#records
      .filter((record) => record.kind === "latency" && record.stage === stage)
      .map((record) => record.ms!)
      .toSorted((a, b) => a - b);
    if (values.length === 0) return null;
    const at = (q: number) =>
      values[Math.min(values.length - 1, Math.ceil(q * values.length) - 1)]!;
    return { count: values.length, p50: at(0.5), p95: at(0.95), p99: at(0.99) };
  }

  #push(record: TelemetryRecord) {
    this.#records.push(record);
    if (this.#records.length > this.#capacity) this.#records.shift();
  }
}
