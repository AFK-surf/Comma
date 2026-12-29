import { uiClock } from "@comma/ui/clock";
import {
  createSpring,
  placeSpring,
  retargetSpring,
  springAtRest,
  springStateAt,
} from "@comma/ui/motion";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { homeSprings, startMoving, stopMoving, type HomeMover } from "./homeMotion";

/** How far the page under steps aside (px), and how small it gets. */
const aside = 24;
const asideScale = 0.98;

type Layer = "stage" | "pane";

/**
 * One level deeper on the left side, and back: the page that comes slides in
 * from the right over the one it covers, which steps aside, and going back is
 * the same way in reverse. One spring for both, so it turns round wherever it
 * is, at the speed it has.
 *
 * What was made in a pane is not a way back: its page comes in from the right
 * over the pane it was made in (`land`).
 */
export class PaneTravel implements HomeMover {
  /** 0: only the page under shows. 1: the one over covers it. */
  private readonly spring = createSpring(homeSprings.travel, 0, uiClock.monotonic());
  private over: Layer = "pane";
  private stage: HTMLElement | undefined;
  private pane: HTMLElement | undefined;

  /** `onClosed`: the pane is out of sight, and may go. */
  constructor(private readonly onClosed: () => void) {}

  readonly attachStage = (node: HTMLElement | null) => {
    this.stage = node ?? undefined;
  };
  readonly attachPane = (node: HTMLElement | null) => {
    this.pane = node ?? undefined;
    this.draw(springStateAt(this.spring, uiClock.monotonic()).position);
  };

  private get open() {
    return (this.spring.target === 1) === (this.over === "pane");
  }

  go(open: boolean) {
    if (open === this.open) return;
    this.head(open === (this.over === "pane") ? 1 : 0);
  }

  /** The page made in the pane takes its place. */
  land() {
    if (!this.open) return;
    this.over = "stage";
    placeSpring(this.spring, uiClock.monotonic(), 0);
    this.head(1);
  }

  private head(target: 0 | 1) {
    const now = uiClock.monotonic();
    retargetSpring(this.spring, now, target);
    startMoving(this);
    this.draw(springStateAt(this.spring, now).position);
  }

  step(now: number) {
    const state = springStateAt(this.spring, now);
    if (!springAtRest(state, this.spring.target, 0.001, 0.02)) {
      this.draw(state.position);
      return true;
    }
    const { open } = this;
    this.over = "pane";
    placeSpring(this.spring, now, open ? 1 : 0);
    this.draw(open ? 1 : 0);
    if (!open) this.onClosed();
    return false;
  }

  private draw(at: number) {
    const still = isReducedMotionEnabled();
    const over = this.over === "pane" ? this.pane : this.stage;
    const under = this.over === "pane" ? this.stage : this.pane;
    if (over) {
      over.style.transform =
        at === 1 || still ? "" : `translate3d(${(1 - at) * 100}%, 0, 0)`;
      over.style.opacity = still && at !== 1 ? String(at) : "";
      over.style.visibility = "";
      over.style.zIndex = "2";
    }
    if (under) {
      under.style.transform =
        at === 0 || still
          ? ""
          : `translate3d(${-aside * at}px, 0, 0) scale(${1 - (1 - asideScale) * at})`;
      // Gone before the words of the other page are over its own.
      under.style.opacity = at === 0 ? "" : String(Math.max(0, 1 - 1.8 * at));
      under.style.visibility = at === 1 ? "hidden" : "";
      under.style.zIndex = "1";
    }
  }

  dispose() {
    stopMoving(this);
  }
}
