// REQ-GOV-01: explicit surfaces preempt file cards, which preempt proposal rows. Persist daily budgets only.
import { createHash } from "node:crypto";

import type { MainClock } from "../clock";
import { normalizeSiteHost } from "./scope-and-veto";

// -- Arbiter ----------------------------------------------------------------------

export type ArbiterVerdict = "show" | "suppressed";

export class ActiveProposalArbiter {
  readonly #explicit = new Set<string>();
  #proposalFloatVisible = false;
  #fileCardVisible = false;
  #explicitFileCardVisible = false;
  readonly #hideFileCard: () => void;
  readonly #hideFileCardListeners = new Set<() => void>();
  readonly #hideExplicitListeners = new Set<() => void>();
  readonly #proposalFloatPreempted = new Set<() => void>();

  constructor({
    hideFileCard = () => undefined,
    hideExplicitFileCard,
  }: { hideFileCard?: () => void; hideExplicitFileCard?: () => void } = {}) {
    this.#hideFileCard = hideFileCard;
    if (hideExplicitFileCard) this.#hideExplicitListeners.add(hideExplicitFileCard);
  }

  get explicitActive() {
    return this.#explicit.size > 0;
  }
  get fileCardVisible() {
    return this.#fileCardVisible;
  }
  get explicitFileCardVisible() {
    return this.#explicitFileCardVisible;
  }
  onHideFileCard(listener: () => void) {
    this.#hideFileCardListeners.add(listener);
    return () => void this.#hideFileCardListeners.delete(listener);
  }
  onHideExplicitFileCard(listener: () => void) {
    this.#hideExplicitListeners.add(listener);
    return () => void this.#hideExplicitListeners.delete(listener);
  }

  #hideProactive() {
    if (!this.#fileCardVisible) return;
    this.#fileCardVisible = false;
    this.#hideFileCard();
    for (const listener of this.#hideFileCardListeners) listener();
  }

  setExplicit(surface: string, active: boolean) {
    if (!active) return void this.#explicit.delete(surface);
    this.#explicit.add(surface);
    this.#hideProactive();
    if (this.#explicitFileCardVisible) {
      this.#explicitFileCardVisible = false;
      for (const listener of this.#hideExplicitListeners) listener();
    }
    this.#preemptProposalFloat();
  }

  get proposalFloatVisible() {
    return this.#proposalFloatVisible;
  }

  setProposalFloatVisible(visible: boolean) {
    this.#proposalFloatVisible = visible;
  }

  requestProposalFloat(): ArbiterVerdict {
    return this.#explicit.size > 0 ||
      this.#fileCardVisible ||
      this.#explicitFileCardVisible
      ? "suppressed"
      : "show";
  }

  onProposalFloatPreempted(listener: () => void) {
    this.#proposalFloatPreempted.add(listener);
    return () => void this.#proposalFloatPreempted.delete(listener);
  }

  #preemptProposalFloat() {
    if (!this.#proposalFloatVisible) return;
    this.#proposalFloatVisible = false;
    for (const listener of this.#proposalFloatPreempted) listener();
  }

  requestFileCard(): ArbiterVerdict {
    if (this.#explicit.size > 0 || this.#explicitFileCardVisible) return "suppressed";
    this.#preemptProposalFloat();
    this.#fileCardVisible = true;
    return "show";
  }

  fileCardHidden() {
    this.#fileCardVisible = false;
  }

  requestExplicitFileCard(): ArbiterVerdict {
    if (this.#explicit.size > 0) return "suppressed";
    this.#hideProactive();
    this.#preemptProposalFloat();
    this.#explicitFileCardVisible = true;
    return "show";
  }

  explicitFileCardHidden() {
    this.#explicitFileCardVisible = false;
  }
}

// -- Governance ---------------------------------------------------------------------

export const DISMISS_TTL_MS = 24 * 60 * 60 * 1000;
export const APP_COOLDOWN_MS = 30 * 60 * 1000;
export const DAILY_SHOW_LIMIT = 8;
export const DAILY_T1_LIMIT = 120;

export interface DismissKey {
  authEpoch: number;
  appBundleId: string;
  peerHash: string;
  canonicalPath: string;
  windowId?: number;
}

const twoDigits = (n: number) => String(n).padStart(2, "0");

function dayOf(ms: number) {
  const date = new Date(ms);
  return `${date.getFullYear()}-${twoDigits(date.getMonth() + 1)}-${twoDigits(date.getDate())}`;
}

function savedDay(state: PersistedGovernance): string | null {
  if (state.version === 2) return state.day;
  const parts = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(state.day);
  if (!parts) return null;
  const month = Number(parts[2]) + 1;
  const date = Number(parts[3]);
  if (month > 12 || date < 1 || date > 31) return null;
  return `${parts[1]}-${twoDigits(month)}-${twoDigits(date)}`;
}

export interface PersistedGovernance {
  version: 1 | 2;
  day: string;
  shownToday: number;
  t1Today: number;
  ownerKey?: string;
  mutedSiteHosts?: string[];
  pausedUntilMs?: number;
}

export function isPersistedGovernance(value: unknown): value is PersistedGovernance {
  const v = value as Partial<PersistedGovernance> | null;
  if (
    !v ||
    (v.version !== 1 && v.version !== 2) ||
    typeof v.day !== "string" ||
    !Number.isInteger(v.shownToday) ||
    !Number.isInteger(v.t1Today)
  )
    return false;
  if (
    v.ownerKey !== undefined &&
    (typeof v.ownerKey !== "string" || v.ownerKey.length > 128)
  )
    return false;
  if (
    v.mutedSiteHosts !== undefined &&
    (!Array.isArray(v.mutedSiteHosts) ||
      v.mutedSiteHosts.length > 256 ||
      !v.mutedSiteHosts.every(
        (h) => typeof h === "string" && normalizeSiteHost(h) === h
      ))
  )
    return false;
  if (
    v.pausedUntilMs !== undefined &&
    (typeof v.pausedUntilMs !== "number" ||
      !Number.isSafeInteger(v.pausedUntilMs) ||
      v.pausedUntilMs <= 0)
  )
    return false;
  return true;
}

export class ProactivityGovernance {
  readonly #clock: MainClock;
  readonly #onChanged: ((state: PersistedGovernance) => void) | undefined;
  #authEpoch = 0;
  readonly #dismissals = new Map<string, number>();
  readonly #cooldowns = new Map<string, number>();
  #day: string;
  #shownToday = 0;
  #t1Today = 0;

  constructor(clock: MainClock, onChanged?: (state: PersistedGovernance) => void) {
    this.#clock = clock;
    this.#onChanged = onChanged;
    this.#day = dayOf(clock.now());
  }

  restore(state: PersistedGovernance) {
    const now = this.#clock.now();
    if (savedDay(state) === dayOf(now)) {
      this.#shownToday = Math.max(this.#shownToday, state.shownToday);
      this.#t1Today = Math.max(this.#t1Today, state.t1Today);
    }
  }

  persisted(): PersistedGovernance {
    this.#rollDay();
    return {
      version: 2,
      day: this.#day,
      shownToday: this.#shownToday,
      t1Today: this.#t1Today,
    };
  }

  #changed() {
    this.#onChanged?.(this.persisted());
  }

  get authEpoch() {
    return this.#authEpoch;
  }

  bumpAuthEpoch() {
    this.#authEpoch++;
    // Dismissals name files and conversations of the old account: they go. Device counters stay.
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

  showBlocked(appBundleId: string): "cooldown" | "daily_limit" | null {
    this.#rollDay();
    const now = this.#clock.now();
    const cooldown = this.#cooldowns.get(`F|${appBundleId}`);
    if (cooldown !== undefined && cooldown > now) return "cooldown";
    if (this.#shownToday >= DAILY_SHOW_LIMIT) return "daily_limit";
    return null;
  }

  isDismissed(key: DismissKey) {
    if (this.#dismissals.size === 0) return false;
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

  get dismissalCount() {
    return this.#dismissals.size;
  }

  recordShown() {
    this.#rollDay();
    this.#shownToday++;
    this.#changed();
  }

  takeT1Call(): boolean {
    this.#rollDay();
    if (this.#t1Today >= DAILY_T1_LIMIT) return false;
    this.#t1Today++;
    this.#changed();
    return true;
  }

  recordAccepted(key: DismissKey) {
    if (key.windowId !== undefined)
      this.#dismissals.set(
        takenKeyDigest(key, key.windowId),
        this.#clock.now() + DISMISS_TTL_MS
      );
  }

  recordRejected(
    key: DismissKey,
    _appName: string,
    { explicit }: { explicit: boolean }
  ) {
    const now = this.#clock.now();
    for (const [digest, until] of this.#dismissals)
      if (until <= now) this.#dismissals.delete(digest);
    if (explicit) this.#dismissals.set(dismissKeyDigest(key), now + DISMISS_TTL_MS);
    this.#cooldowns.set(`F|${key.appBundleId}`, now + APP_COOLDOWN_MS);
  }

  resetCooldowns() {
    this.#dismissals.clear();
    this.#cooldowns.clear();
    this.#changed();
  }
}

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

export type LatencyStage =
  | "f_total_with_debounce"
  | "f_t0_stable_to_unoccluded_receipt"
  | "f_t0_stable_to_frame"
  | "f_spotlight"
  | "f_t1_end_to_end";

export type OutcomeKind =
  | "shown"
  | "accepted"
  | "dismissed"
  | "ignored"
  | "withdrawn"
  | "abstained";

export const FUNNEL_STAGES = [
  "hard_refusal",
  "non_file_target",
  "decided",
  "no_evidence",
  "no_evidence_lexical",
  "no_candidates",
  "t0_selected",
  "t0_exact_selected",
  "t0_l0_selected",
  "t0_shown",
  "t1_budget_cap",
  "t1_sent",
  "t1_selected",
  "t1_shown",
  "t1_skipped",
  "t1_abstained",
  "t1_timeout",
  "t1_no_answer",
  "host_skipped",
  "abstained_other",
] as const;
export type FunnelStage = (typeof FUNNEL_STAGES)[number];

export interface TelemetryRecord {
  atMs: number;
  kind: "latency" | "outcome";
  stage?: LatencyStage;
  ms?: number;
  outcome?: OutcomeKind;
  reason?: string;
  via?: "T0-A" | "T1";
  shadow?: boolean;
}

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

  funnel(stage: FunnelStage) {
    this.#funnel.set(stage, (this.#funnel.get(stage) ?? 0) + 1);
  }

  funnelSnapshot(): Readonly<Record<FunnelStage, number>> {
    return Object.fromEntries(
      FUNNEL_STAGES.map((stage) => [stage, this.#funnel.get(stage) ?? 0])
    ) as Record<FunnelStage, number>;
  }

  records(): readonly TelemetryRecord[] {
    return this.#records;
  }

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
