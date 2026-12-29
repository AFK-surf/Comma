import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import type { SpringConfig } from "@comma/ui/motion";

/**
 * One frame loop for everything that moves on Home's left side. It runs only
 * while something moves, and each mover works its state out of the frame's time
 * (@comma/ui/motion), so a frame writes transforms and opacity and nothing else.
 */
export interface HomeMover {
  /** Writes the state at `now`; false once it is at rest. */
  step(now: number): boolean;
}

const moving = new Set<HomeMover>();
let frame: CancelUiTimer | undefined;

function tick(now: number) {
  frame = undefined;
  for (const mover of moving) if (!mover.step(now)) moving.delete(mover);
  if (moving.size > 0) frame = uiClock.frame(tick);
}

export function startMoving(mover: HomeMover) {
  moving.add(mover);
  frame ??= uiClock.frame(tick);
}

export function stopMoving(mover: HomeMover) {
  moving.delete(mover);
  if (moving.size > 0) return;
  frame?.();
  frame = undefined;
}

/** A spring by how long it takes to answer (s) and how much it overshoots (1 = none). */
const springOf = (response: number, damping: number): SpringConfig => {
  const omega = (2 * Math.PI) / response;
  return { stiffness: omega * omega, damping: 2 * damping * omega };
};

/** `homeSprings.place`, for what the browser moves by itself. */
export const homeEasing = "cubic-bezier(0.23, 1, 0.32, 1)";
/** How long that takes. */
export const homeMoves = 320;

export const homeSprings = {
  /** Space to Space. */
  travel: springOf(0.36, 1),
  /** Widgets making room, and a dropped one landing. */
  place: springOf(0.32, 0.86),
  resize: springOf(0.34, 1),
} as const;
