import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type MutableRefObject,
} from "react";
import {
  computeRollingShifts,
  diffRollingNumber,
  evaluateRollingEase,
  ROLLING_ENTER_ONLY_DELAY_MS,
  ROLLING_ENTER_ONLY_DURATION_MS,
  ROLLING_GROW_SHIFT_MS,
  ROLLING_LEAVE_ONLY_DURATION_MS,
  ROLLING_NUMBER_DELAY_MS,
  ROLLING_NUMBER_DURATION_MS,
  ROLLING_SHRINK_SHIFT_DELAY_MS,
  ROLLING_SHRINK_SHIFT_MS,
  rollingEnterAlpha,
  rollingExitAlpha,
  rollingSoloExitAlpha,
  type RollingPlan,
} from "./rollingNumberModel";

const useIsomorphicLayoutEffect =
  typeof window !== "undefined" ? useLayoutEffect : useEffect;

export type RollingSlotEntry = {
  readonly value: string;
  readonly rev: number;
};

type RollPhase =
  | { readonly kind: "idle"; readonly shown: string }
  | {
      readonly kind: "pending";
      readonly shown: string;
      readonly target: string;
      readonly dueAt: number;
    }
  | { readonly kind: "rolling"; readonly plan: RollingPlan };

type QueuedRoll = {
  readonly target: string;
  readonly dueAt: number;
};

export type RollingNumberProps = {
  /** Formatted metric string to display (e.g. `"2,380"`, `"$232"`, `"↓ 29%"`). */
  value: string;
  /** Delay in ms before starting the digit roll after a data refresh (default 2000ms). */
  delayMs?: number | undefined;
  /**
   * Optional monotonic refresh generation (e.g. widget payload revision).
   * When provided, only value changes accompanied by a `trigger` change start a delayed roll;
   * in-place local state changes (same `trigger`) snap immediately with zero input lag.
   */
  trigger?: number | undefined;
  /**
   * True only during the render pass triggered by an external payload refresh.
   * Prevents remounts from local tab switches, collapses, or state edits from re-triggering a 2s delay.
   */
  isRefresh?: boolean | undefined;
  /** Optional stable semantic slot key + widget-scoped value history to survive structural remounts. */
  slotKey?: string | undefined;
  slotHistory?: Map<string, RollingSlotEntry> | undefined;
};

export type RollingNumberHandle = {
  readonly phase: RollPhase;
  /** Active value driving typography/ink sizing (holds old value during 2s pending, switches at roll start). */
  readonly displayText: string;
  /** True while holding old value during the 2s wait (including the commit frame entering pending). */
  readonly isPending: boolean;
  readonly outRefs: MutableRefObject<Array<HTMLSpanElement | null>>;
  readonly inRefs: MutableRefObject<Array<HTMLSpanElement | null>>;
  readonly colRefs: MutableRefObject<Array<HTMLSpanElement | null>>;
  /** Optional ref for a trailing sibling (e.g. metric unit `star` / `jobs` / `USD`) so it glides horizontally in lockstep via GPU translate3d with 0 layout reflow. */
  readonly trailRef: MutableRefObject<HTMLSpanElement | null>;
};

const MASK_STYLE: CSSProperties = {
  display: "inline-grid",
  position: "relative",
  overflow: "hidden",
  verticalAlign: "baseline",
  paddingBlock: "0.18em",
  marginBlock: "-0.18em",
  maskImage:
    "linear-gradient(to bottom, transparent 0%, #000 18%, #000 82%, transparent 100%)",
  WebkitMaskImage:
    "linear-gradient(to bottom, transparent 0%, #000 18%, #000 82%, transparent 100%)",
};

const LEAVING_ANCHOR_STYLE: CSSProperties = {
  display: "inline-block",
  position: "relative",
  width: 0,
  verticalAlign: "baseline",
};

const LEAVING_MASK_STYLE: CSSProperties = {
  ...MASK_STYLE,
  position: "absolute",
  left: 0,
  top: 0,
  pointerEvents: "none",
};

const LAYER_STYLE: CSSProperties = {
  gridArea: "1 / 1",
  willChange: "transform, opacity",
};

function prefersReducedMotion(): boolean {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return false;
  }
  return window.matchMedia("(prefers-reduced-motion: reduce)").matches;
}

function isDocumentHidden(): boolean {
  return typeof document !== "undefined" && document.visibilityState === "hidden";
}

function writeSlot(
  slotHistory: Map<string, RollingSlotEntry> | undefined,
  slotKey: string | undefined,
  value: string,
  rev: number
): void {
  if (!slotHistory || !slotKey) return;
  slotHistory.set(slotKey, { value, rev });
}

/**
 * 3-state machine (`idle` / `pending` / `rolling`) for NumberFlow-style rolling numbers.
 *
 * Performance invariants:
 * - Idle state (99.9% of time): 0 timers, 0 animation frames, 0 DOM listeners.
 * - Rolling state: updates GPU `translate3d` + `opacity` via direct DOM refs
 *   (0 React re-renders per frame, 0 layout reflow), and finishes any in-flight
 *   roll smoothly before queuing a newly arriving value (no 1-frame hard teleport).
 */
export function useRollingNumber({
  value,
  delayMs = ROLLING_NUMBER_DELAY_MS,
  trigger,
  isRefresh,
  slotKey,
  slotHistory,
}: RollingNumberProps): RollingNumberHandle {
  const rev = trigger ?? 0;

  const [phase, setPhase] = useState<RollPhase>(() => {
    const canRefreshOnMount =
      slotKey !== undefined &&
      slotHistory !== undefined &&
      trigger !== undefined &&
      trigger > 0 &&
      (isRefresh ?? true) &&
      !prefersReducedMotion() &&
      !isDocumentHidden();
    if (canRefreshOnMount) {
      const prev = slotHistory.get(slotKey);
      if (
        prev !== undefined &&
        prev.rev < trigger &&
        prev.value !== value &&
        diffRollingNumber(prev.value, value)
      ) {
        return {
          kind: "pending",
          shown: prev.value,
          target: value,
          dueAt: uiClock.monotonic() + Math.max(0, delayMs),
        };
      }
    }
    return { kind: "idle", shown: value };
  });

  const phaseRef = useRef(phase);
  phaseRef.current = phase;
  const latestValueRef = useRef(value);
  latestValueRef.current = value;
  const latestRevRef = useRef(rev);
  latestRevRef.current = rev;
  const slotKeyRef = useRef(slotKey);
  const slotHistoryRef = useRef(slotHistory);
  slotHistoryRef.current = slotHistory;
  const mountedRef = useRef(false);
  const prevTriggerRef = useRef(trigger);
  const queuedRef = useRef<QueuedRoll | null>(null);
  const delayCancelRef = useRef<CancelUiTimer | undefined>(undefined);
  const frameCancelRef = useRef<CancelUiTimer | undefined>(undefined);
  const outRefs = useRef<Array<HTMLSpanElement | null>>([]);
  const inRefs = useRef<Array<HTMLSpanElement | null>>([]);
  const colRefs = useRef<Array<HTMLSpanElement | null>>([]);
  const trailRef = useRef<HTMLSpanElement | null>(null);

  const clearTrailTransform = () => {
    const trailEl = trailRef.current;
    if (trailEl) {
      trailEl.style.transform = "";
    }
  };

  const clearScheduled = () => {
    delayCancelRef.current?.();
    delayCancelRef.current = undefined;
    frameCancelRef.current?.();
    frameCancelRef.current = undefined;
    clearTrailTransform();
  };

  // Flush the latest value to slotHistory on unmount while active so a tab switch
  // back within the same payload revision never re-triggers a stale 2s freeze.
  useEffect(() => {
    return () => {
      clearScheduled();
      queuedRef.current = null;
      const sk = slotKeyRef.current;
      const hist = slotHistoryRef.current;
      if (sk && hist && phaseRef.current.kind !== "idle") {
        const existing = hist.get(sk);
        if (!existing || existing.rev <= latestRevRef.current) {
          hist.set(sk, { value: latestValueRef.current, rev: latestRevRef.current });
        }
      }
    };
  }, []);

  // Reconcile incoming `value` / `trigger` / `slotKey` changes into the 3-state machine.
  useEffect(() => {
    if (!mountedRef.current) {
      mountedRef.current = true;
      prevTriggerRef.current = trigger;
      slotKeyRef.current = slotKey;
      const cur = phaseRef.current;
      // Record current rev immediately (preserving `shown` while pending) so subsequent
      // remounts within the same revision cannot re-trigger a 2s wait and pruning keeps this slot.
      writeSlot(slotHistory, slotKey, cur.kind === "pending" ? cur.shown : value, rev);
      return;
    }

    // If slotKey changed in-place (e.g. reused instance across a different semantic slot),
    // immediately reset to idle without rolling between unrelated metrics.
    if (slotKey !== slotKeyRef.current) {
      slotKeyRef.current = slotKey;
      prevTriggerRef.current = trigger;
      clearScheduled();
      queuedRef.current = null;
      writeSlot(slotHistory, slotKey, value, rev);
      setPhase({ kind: "idle", shown: value });
      return;
    }

    const triggerChanged =
      trigger === undefined ? true : trigger !== prevTriggerRef.current;
    prevTriggerRef.current = trigger;

    const cur = phaseRef.current;
    const curTarget =
      cur.kind === "pending"
        ? cur.target
        : cur.kind === "rolling"
          ? (queuedRef.current?.target ?? cur.plan.to)
          : cur.shown;

    if (value === curTarget) {
      // Touch rev in slotHistory so unchanged metrics survive post-commit slot pruning.
      const keepVal =
        cur.kind === "pending"
          ? cur.shown
          : cur.kind === "rolling"
            ? cur.plan.from
            : cur.shown;
      writeSlot(slotHistory, slotKey, keepVal, rev);
      return;
    }

    // While rolling A -> B: never hard-teleport mid-animation on a fresh external value C.
    // Let A -> B finish smoothly, then wait remaining delay and roll B -> C.
    if (cur.kind === "rolling") {
      if (!triggerChanged || prefersReducedMotion() || isDocumentHidden()) {
        clearScheduled();
        queuedRef.current = null;
        writeSlot(slotHistory, slotKey, value, rev);
        setPhase({ kind: "idle", shown: value });
        return;
      }
      if (value === cur.plan.to) {
        queuedRef.current = null;
      } else {
        queuedRef.current = {
          target: value,
          dueAt: uiClock.monotonic() + Math.max(0, delayMs),
        };
      }
      writeSlot(slotHistory, slotKey, cur.plan.from, rev);
      return;
    }

    const fromVal = cur.shown;

    // Revert cleanly back to idle if target returns to currently shown old value during pending.
    if (value === fromVal) {
      clearScheduled();
      queuedRef.current = null;
      writeSlot(slotHistory, slotKey, value, rev);
      setPhase({ kind: "idle", shown: value });
      return;
    }

    // Snap immediately on non-refresh interactive updates, reduced motion, hidden tab, or incompatible formats.
    if (
      !triggerChanged ||
      prefersReducedMotion() ||
      isDocumentHidden() ||
      !diffRollingNumber(fromVal, value)
    ) {
      clearScheduled();
      queuedRef.current = null;
      writeSlot(slotHistory, slotKey, value, rev);
      setPhase({ kind: "idle", shown: value });
      return;
    }

    // Cancel any existing delay and schedule a fresh 2s delay from now.
    clearScheduled();
    queuedRef.current = null;
    writeSlot(slotHistory, slotKey, fromVal, rev);
    setPhase({
      kind: "pending",
      shown: fromVal,
      target: value,
      dueAt: uiClock.monotonic() + Math.max(0, delayMs),
    });
  }, [value, trigger, delayMs, slotKey, slotHistory, rev]);

  // Schedule the wait timer when in `pending`, drive the rAF loop when in `rolling`,
  // and attach the visibilitychange listener ONLY while active.
  // Uses layout effect so width measurement & frame-0 GPU transforms apply synchronously
  // before the first paint (zero 1-frame jump on width-changing transitions).
  useIsomorphicLayoutEffect(() => {
    if (phase.kind === "idle") {
      clearTrailTransform();
      return undefined;
    }

    const snapToLatest = () => {
      clearScheduled();
      queuedRef.current = null;
      const latest = latestValueRef.current;
      writeSlot(slotHistory, slotKey, latest, latestRevRef.current);
      setPhase({ kind: "idle", shown: latest });
    };

    const onVisibilityChange = () => {
      if (isDocumentHidden()) snapToLatest();
    };
    if (typeof document !== "undefined") {
      document.addEventListener("visibilitychange", onVisibilityChange);
    }

    if (phase.kind === "pending") {
      clearTrailTransform();
      const waitMs = Math.max(0, phase.dueAt - uiClock.monotonic());
      delayCancelRef.current = uiClock.after(waitMs, () => {
        delayCancelRef.current = undefined;
        if (prefersReducedMotion() || isDocumentHidden()) {
          snapToLatest();
          return;
        }
        const plan = diffRollingNumber(phase.shown, phase.target);
        if (!plan) {
          snapToLatest();
          return;
        }
        // Do NOT overwrite slotHistory with `plan.to` until the roll actually settles.
        setPhase({ kind: "rolling", plan });
      });
    } else {
      const { plan } = phase;
      const startMs = uiClock.monotonic();
      const nCols = plan.columns.length;

      // Measure column widths ONCE synchronously before first paint (zero rAF layout reads).
      const fromWidths = Array.from({ length: nCols }, () => 0);
      const toWidths = Array.from({ length: nCols }, () => 0);
      let hasWidthShift = false;
      for (let i = 0; i < nCols; i++) {
        const col = plan.columns[i]!;
        if (col.kind === "static") {
          const w = colRefs.current[i]?.getBoundingClientRect().width ?? 0;
          fromWidths[i] = w;
          toWidths[i] = w;
        } else {
          const wf = col.from
            ? (outRefs.current[i]?.getBoundingClientRect().width ?? 0)
            : 0;
          const wt = col.to
            ? (inRefs.current[i]?.getBoundingClientRect().width ?? 0)
            : 0;
          fromWidths[i] = wf;
          toWidths[i] = wt;
          if (Math.abs(wf - wt) > 0.01) {
            hasWidthShift = true;
          }
        }
      }
      const applyFrame = (elapsedMs: number) => {
        const dir = plan.direction;
        for (let i = 0; i < nCols; i++) {
          const col = plan.columns[i]!;
          if (col.kind !== "roll") continue;
          const isEnteringOnly = col.from === "" && col.to !== "";
          const isLeavingOnly = col.from !== "" && col.to === "";
          const colDelay = isEnteringOnly
            ? ROLLING_ENTER_ONLY_DELAY_MS
            : isLeavingOnly
              ? 0
              : col.delayMs;
          const colDur = isEnteringOnly
            ? ROLLING_ENTER_ONLY_DURATION_MS
            : isLeavingOnly
              ? ROLLING_LEAVE_ONLY_DURATION_MS
              : ROLLING_NUMBER_DURATION_MS;
          const rawU = (elapsedMs - colDelay) / colDur;
          const u = rawU <= 0 ? 0 : rawU >= 1 ? 1 : rawU;
          const p = evaluateRollingEase(u);

          const outEl = outRefs.current[i];
          if (outEl) {
            const outY = -dir * 100 * p;
            outEl.style.transform = `translate3d(0, ${outY.toFixed(3)}%, 0)`;
            const alpha = isLeavingOnly ? rollingSoloExitAlpha(p) : rollingExitAlpha(p);
            outEl.style.opacity = alpha.toFixed(4);
          }

          const inEl = inRefs.current[i];
          if (inEl) {
            const inY = dir * 100 * (1 - p);
            inEl.style.transform = `translate3d(0, ${inY.toFixed(3)}%, 0)`;
            inEl.style.opacity = rollingEnterAlpha(p).toFixed(4);
          }
        }

        if (hasWidthShift) {
          const growRawU = elapsedMs / ROLLING_GROW_SHIFT_MS;
          const growU = growRawU <= 0 ? 0 : growRawU >= 1 ? 1 : growRawU;
          const growP = evaluateRollingEase(growU);

          const shrinkRawU =
            (elapsedMs - ROLLING_SHRINK_SHIFT_DELAY_MS) / ROLLING_SHRINK_SHIFT_MS;
          const shrinkU = shrinkRawU <= 0 ? 0 : shrinkRawU >= 1 ? 1 : shrinkRawU;
          const shrinkP = evaluateRollingEase(shrinkU);

          const { columnShifts, tailShift } = computeRollingShifts(
            plan,
            fromWidths,
            toWidths,
            growP,
            shrinkP
          );
          for (let i = 0; i < nCols; i++) {
            const colEl = colRefs.current[i];
            if (!colEl) continue;
            const dx = columnShifts[i] ?? 0;
            colEl.style.transform =
              Math.abs(dx) < 0.01 ? "" : `translate3d(${dx.toFixed(3)}px, 0, 0)`;
          }
          const trailEl = trailRef.current;
          if (trailEl) {
            trailEl.style.transform =
              Math.abs(tailShift) < 0.01
                ? ""
                : `translate3d(${tailShift.toFixed(3)}px, 0, 0)`;
          }
        }
      };

      // Paint t=0 synchronously before the first rAF tick so there is zero frame-0 flash.
      applyFrame(0);

      const step = () => {
        if (prefersReducedMotion() || isDocumentHidden()) {
          snapToLatest();
          return;
        }
        const elapsed = uiClock.monotonic() - startMs;
        if (elapsed >= plan.totalDurationMs) {
          frameCancelRef.current = undefined;
          clearTrailTransform();
          writeSlot(slotHistory, slotKey, plan.to, latestRevRef.current);
          const queued = queuedRef.current;
          queuedRef.current = null;
          if (queued && queued.target !== plan.to) {
            if (
              prefersReducedMotion() ||
              isDocumentHidden() ||
              !diffRollingNumber(plan.to, queued.target)
            ) {
              writeSlot(slotHistory, slotKey, queued.target, latestRevRef.current);
              setPhase({ kind: "idle", shown: queued.target });
            } else {
              setPhase({
                kind: "pending",
                shown: plan.to,
                target: queued.target,
                dueAt: queued.dueAt,
              });
            }
          } else {
            setPhase({ kind: "idle", shown: plan.to });
          }
          return;
        }
        applyFrame(elapsed);
        frameCancelRef.current = uiClock.frame(step);
      };
      frameCancelRef.current = uiClock.frame(step);
    }

    return () => {
      clearScheduled();
      if (typeof document !== "undefined") {
        document.removeEventListener("visibilitychange", onVisibilityChange);
      }
    };
  }, [phase, slotKey, slotHistory]);

  // Synchronously predict pending entry on the render where an external refresh arrives
  // so font-size and delta ink stay frozen for the entire 2000ms wait with zero 1-frame flash.
  const willPend =
    mountedRef.current &&
    slotKey === slotKeyRef.current &&
    phase.kind === "idle" &&
    (trigger === undefined || trigger !== prevTriggerRef.current) &&
    value !== phase.shown &&
    !prefersReducedMotion() &&
    !isDocumentHidden() &&
    diffRollingNumber(phase.shown, value) !== null;

  const isPending = phase.kind === "pending" || willPend;
  const displayText =
    phase.kind === "rolling"
      ? phase.plan.to
      : isPending
        ? phase.shown
        : mountedRef.current && slotKey !== slotKeyRef.current
          ? value
          : phase.shown;

  return { phase, displayText, isPending, outRefs, inRefs, colRefs, trailRef };
}

/**
 * Pure presentation node for a `useRollingNumber` handle.
 * Idle & Pending render a single plain text node; Rolling mounts clipped GPU reels
 * ONLY on changed digits, laid out at the final (`to`) geometry with continuous
 * GPU `translate3d` horizontal compensation (zero gap, zero final-frame jump).
 */
export function RollingNumberView({ handle }: { handle: RollingNumberHandle }) {
  const { phase, outRefs, inRefs, colRefs } = handle;
  if (phase.kind !== "rolling") {
    return <>{phase.shown}</>;
  }

  const { plan } = phase;
  const dir = plan.direction;
  outRefs.current.length = plan.columns.length;
  inRefs.current.length = plan.columns.length;
  colRefs.current.length = plan.columns.length;

  return (
    <span
      aria-label={plan.to}
      style={{ display: "inline-flex", alignItems: "baseline" }}
    >
      {plan.columns.map((col, idx) => {
        if (col.kind === "static") {
          return (
            <span
              key={idx}
              ref={(el) => {
                colRefs.current[idx] = el;
              }}
              aria-hidden="true"
              style={{ display: "inline-block" }}
            >
              {col.text}
            </span>
          );
        }
        if (!col.to && col.from) {
          return (
            <span key={idx} aria-hidden="true" style={LEAVING_ANCHOR_STYLE}>
              <span style={{ visibility: "hidden", pointerEvents: "none" }}>
                {"\u200B"}
              </span>
              <span
                ref={(el) => {
                  colRefs.current[idx] = el;
                }}
                style={LEAVING_MASK_STYLE}
              >
                <span
                  ref={(el) => {
                    outRefs.current[idx] = el;
                  }}
                  style={{
                    ...LAYER_STYLE,
                    transform: "translate3d(0, 0%, 0)",
                    opacity: 1,
                  }}
                >
                  {col.from}
                </span>
              </span>
            </span>
          );
        }
        return (
          <span
            key={idx}
            ref={(el) => {
              colRefs.current[idx] = el;
            }}
            aria-hidden="true"
            style={MASK_STYLE}
          >
            <span
              style={{
                gridArea: "1 / 1",
                visibility: "hidden",
                pointerEvents: "none",
              }}
            >
              {col.to}
            </span>
            {col.from ? (
              <span
                ref={(el) => {
                  outRefs.current[idx] = el;
                }}
                style={{
                  ...LAYER_STYLE,
                  transform: "translate3d(0, 0%, 0)",
                  opacity: 1,
                }}
              >
                {col.from}
              </span>
            ) : null}
            <span
              ref={(el) => {
                inRefs.current[idx] = el;
              }}
              style={{
                ...LAYER_STYLE,
                transform: `translate3d(0, ${dir * 100}%, 0)`,
                opacity: 0,
              }}
            >
              {col.to}
            </span>
          </span>
        );
      })}
    </span>
  );
}

/**
 * NumberFlow-style per-digit rolling number with a 2s post-refresh delay.
 */
export function RollingNumber(props: RollingNumberProps) {
  const handle = useRollingNumber(props);
  return <RollingNumberView handle={handle} />;
}
