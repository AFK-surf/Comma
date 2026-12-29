import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  createSpring,
  placeSpring,
  retargetSpring,
  springAtRest,
  springStateAt,
} from "@comma/ui/motion";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { homeSprings, startMoving, stopMoving, type HomeMover } from "./homeMotion";

/** A Space's page, and where it lies along the way. */
export interface TravelPage {
  readonly id: string;
  readonly slot: number;
}

export interface TravelView {
  /** The pages drawn: the one shown, and while it moves the one beside it. */
  readonly pages: readonly TravelPage[];
  /** The page most in view: it lends its look to what stands between pages. */
  readonly nearest: string;
}

export const travelGap = 16;
/** How much a pull past the last Space gives. */
const edgeGive = 0.55;
/** A pull ends when the wheel is quiet this long. */
const wheelQuiet = 90;

/**
 * Where the reader is among their Spaces, as one running number. The pages, the
 * indicator and the ground read the same number each frame, so a finger resting
 * half way holds all of them half way.
 *
 * A page is given its place along the way when it is first needed, beside the
 * one shown: going to a far Space is one page's travel, not a flight over those
 * between.
 */
export class SpaceTravel implements HomeMover {
  private view: TravelView;
  private readonly spring = createSpring(homeSprings.travel, 0, uiClock.monotonic());
  private target: TravelPage;
  private readonly watchers = new Set<() => void>();
  private readonly followers = new Set<(travel: SpaceTravel) => void>();
  /** A pull under way: where it began, and how far it has gone. */
  private pull:
    | { from: number; by: number; at: number; speed: number; home: TravelPage }
    | undefined;
  private quiet: CancelUiTimer | undefined;
  private spent = false;
  private resting = true;
  /** Stays drawn out of view: a widget of its is being carried. */
  private kept: string | undefined;

  constructor(
    active: string,
    private readonly host: {
      /** The Spaces, in order. */
      order: () => readonly string[];
      width: () => number;
      /** The reader arrived at this Space, or is about to. */
      arrive: (id: string) => void;
    }
  ) {
    this.target = { id: active, slot: 0 };
    this.view = { pages: [this.target], nearest: active };
  }

  readonly snapshot = () => this.view;
  readonly subscribe = (listener: () => void) => {
    this.watchers.add(listener);
    return () => void this.watchers.delete(listener);
  };
  /** Draws `follower` now and on every frame that moves. */
  readonly follow = (follower: (travel: SpaceTravel) => void) => {
    this.followers.add(follower);
    follower(this);
    return () => void this.followers.delete(follower);
  };

  get at() {
    return springStateAt(this.spring, uiClock.monotonic()).position;
  }
  /** Nothing is on its way. */
  get settled() {
    return this.resting;
  }
  /** How much of `id` is in view, 0 to 1. */
  share(id: string, at = this.at) {
    const page = this.view.pages.find((item) => item.id === id);
    return page ? Math.max(0, 1 - Math.abs(at - page.slot)) : 0;
  }

  keep(id: string | undefined) {
    this.kept = id;
    if (!id && this.resting) this.show([this.target]);
  }

  private show(pages: readonly TravelPage[], at = this.at) {
    const nearest = pages.reduce((best, page) =>
      Math.abs(page.slot - at) < Math.abs(best.slot - at) ? page : best
    ).id;
    const same =
      pages.length === this.view.pages.length &&
      pages.every((page, index) => page === this.view.pages[index]);
    if (same && nearest === this.view.nearest) return;
    this.view = { pages: same ? this.view.pages : pages, nearest };
    for (const watcher of this.watchers) watcher();
  }

  /** The page for `id`, given a place beside the one headed for. */
  private page(id: string): TravelPage {
    const known = this.view.pages.find((page) => page.id === id);
    if (known) return known;
    const order = this.host.order();
    const step = order.indexOf(id) > order.indexOf(this.target.id) ? 1 : -1;
    const taken = this.view.pages.find((page) => page.id === this.kept)?.slot;
    const slot = this.target.slot + step;
    const page = { id, slot: slot === taken ? slot + step : slot };
    // Turning back past a page still leaving: that place is this one's now.
    this.show([...this.view.pages.filter((one) => one.slot !== page.slot), page]);
    return page;
  }

  /** Goes to a Space: from wherever it is now, at the speed it has. */
  go(id: string, instant = isReducedMotionEnabled()) {
    if (this.pull) return;
    if (this.target.id === id) return;
    this.target = this.page(id);
    this.head(instant);
  }

  /** Is at a Space, with no way there: one just made where the reader stands. */
  put(id: string) {
    this.target = { id, slot: 0 };
    this.pull = undefined;
    this.resting = true;
    placeSpring(this.spring, uiClock.monotonic(), 0);
    stopMoving(this);
    this.show([this.target], 0);
    this.draw();
  }

  private head(instant: boolean, speed?: number) {
    const now = uiClock.monotonic();
    if (instant) placeSpring(this.spring, now, this.target.slot);
    else retargetSpring(this.spring, now, this.target.slot, speed);
    this.resting = false;
    startMoving(this);
    if (instant) this.step(now);
  }

  step(now: number) {
    const state = springStateAt(this.spring, now);
    const width = Math.max(1, this.host.width());
    const rests =
      !this.pull && springAtRest(state, this.spring.target, 0.3 / width, 6 / width);
    if (rests) {
      this.resting = true;
      placeSpring(this.spring, now, this.spring.target);
      this.show(
        this.view.pages.filter((page) => page === this.target || page.id === this.kept),
        this.spring.target
      );
    } else this.show(this.view.pages, state.position);
    this.draw();
    return !rests && !this.pull;
  }

  private draw() {
    for (const follower of this.followers) follower(this);
  }

  /** Follows a hand by `by` pixels toward the next Space (negative: the one before). */
  pullBy(by: number, time: number) {
    const width = this.host.width() + travelGap;
    const pull = (this.pull ??= {
      from: this.at,
      by: 0,
      at: time,
      speed: 0,
      home: this.target,
    });
    this.resting = false;
    stopMoving(this);
    const elapsed = Math.max(1, time - pull.at);
    pull.speed = pull.speed * 0.6 + ((by / width) * 1000 * 0.4) / elapsed;
    pull.at = time;
    pull.by += by / width;
    const order = this.host.order();
    const home = order.indexOf(pull.home.id);
    const way = pull.from + pull.by - pull.home.slot;
    const beside = order[home + Math.sign(way)];
    // One pull turns one page.
    const give = beside ? Math.max(-1, Math.min(1, way)) : pastEdge(way);
    if (beside && !this.view.pages.some((page) => page.id === beside)) {
      const slot = pull.home.slot + Math.sign(way);
      this.show([
        ...this.view.pages.filter((page) => page.slot !== slot),
        { id: beside, slot },
      ]);
    }
    const at = pull.home.slot + give;
    placeSpring(this.spring, uiClock.monotonic(), at);
    this.show(this.view.pages, at);
    this.draw();
    return Math.abs(give) >= 1 && beside !== undefined;
  }

  /** The hand let go: on to the page its speed carries it to. */
  release() {
    const { pull } = this;
    if (!pull) return;
    this.pull = undefined;
    const at = this.spring.target;
    const landing = at + Math.max(-1, Math.min(1, pull.speed * 0.18));
    this.target = this.view.pages.reduce((best, page) =>
      Math.abs(page.slot - landing) < Math.abs(best.slot - landing) ? page : best
    );
    this.head(isReducedMotionEnabled(), pull.speed);
    if (this.target.id !== pull.home.id) this.host.arrive(this.target.id);
  }

  /**
   * A sideways wheel. Its own momentum carries the page over; once it has
   * turned one, the rest of the same push is let run out.
   */
  wheel(by: number, time: number) {
    this.quiet?.();
    this.quiet = uiClock.after(wheelQuiet, () => {
      this.quiet = undefined;
      this.spent = false;
      this.release();
    });
    if (this.spent) return;
    if (this.pullBy(by, time)) {
      this.spent = true;
      this.release();
    }
  }

  dispose() {
    this.quiet?.();
    stopMoving(this);
  }
}

const pastEdge = (way: number) =>
  Math.sign(way) * (1 - 1 / ((Math.abs(way) * edgeGive) / 0.3 + 1)) * 0.3;
