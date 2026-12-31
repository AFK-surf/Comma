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
import {
  resizeWidget,
  sizeWidget,
  type HomeWidgetSize,
  type WidgetRow,
} from "./widgetGrid";
import type { WidgetGridMotion } from "./widgetGridMotion";

/** What the hand on a widget's corner asks of Home. */
export interface WidgetResizeHost {
  grid(spaceId: string): WidgetGridMotion | undefined;
  activeSpace(): string;
  /** This widget is in hand: its page stays drawn, and the rows wait. */
  held(widgetId: string | undefined): void;
  /** Draws what the widget shows at `size`, before this returns; its own size without one. */
  show(widgetId: string, size: HomeWidgetSize | undefined): void;
  /** The size it was let go at, kept and drawn before this returns. */
  resize(widgetId: string, size: HomeWidgetSize): void;
}

/** How soft what a widget shows is midway between two sizes. */
const softest = 12;

interface Drawn {
  x: number;
  y: number;
  width: number;
  height: number;
  /** 0 at a size it rests at, 1 midway. */
  soft: number;
}

interface Hand {
  id: string;
  node: HTMLElement;
  body: HTMLElement | null;
  grid: WidgetGridMotion;
  drawn: Drawn;
  /** How high it rests at the size it shows. */
  high: number;
}

interface Pull extends Hand {
  pointer: number;
  /** The pointer and the scroller as the corner was taken, and the widget then. */
  startX: number;
  startY: number;
  scrolledFrom: number;
  start: Drawn;
  from: HomeWidgetSize;
  size: HomeWidgetSize;
  before: readonly WidgetRow[];
}

/**
 * Pulling a widget larger or smaller by its corner. The corner stays under the
 * pointer, and the widget is laid out as large as it is drawn. What it shows is
 * softest midway, where it turns into the other size's, and the others make room
 * for the size it would take. The layout is told once, as the corner is let go.
 */
export class WidgetResize implements HomeMover {
  private pull: Pull | undefined;
  /** Let go, on its way to the size it takes. */
  private landing: (Hand & { from: Drawn }) | undefined;
  private readonly at = createSpring(homeSprings.resize, 0, 0);

  constructor(
    private readonly root: HTMLElement,
    private readonly host: WidgetResizeHost
  ) {
    root.addEventListener("pointerdown", this.onDown);
    root.addEventListener("pointerover", this.onOver);
    root.addEventListener("pointerleave", this.clearSeam);
  }

  get carrying() {
    return this.pull?.id;
  }

  dispose() {
    this.cancel();
    this.land();
    this.root.removeEventListener("pointerdown", this.onDown);
    this.root.removeEventListener("pointerover", this.onOver);
    this.root.removeEventListener("pointerleave", this.clearSeam);
    this.clearSeam();
  }

  /**
   * The seam the column is made wider by lies over the edge of the cards beside it,
   * and over the corner of one the pointer is on: there it gives way to that.
   */
  private readonly onOver = (event: PointerEvent) => {
    const grip = (event.target as Element)
      .closest("[data-widget-id]")
      ?.querySelector("[data-widget-grip]");
    const at = grip?.getBoundingClientRect();
    for (const seam of this.seams()) {
      const over = seam.getBoundingClientRect();
      const beside = !at || at.right <= over.left || at.left >= over.right;
      seam.style.clipPath = beside
        ? ""
        : `path(evenodd, "M0 0H${over.width}V${over.height}H0ZM0 ${at.top - over.top}H${over.width}V${at.bottom - over.top}H0Z")`;
    }
  };

  private readonly clearSeam = () => {
    for (const seam of this.seams()) seam.style.clipPath = "";
  };

  private seams() {
    return this.root.ownerDocument.querySelectorAll<HTMLElement>("[data-rail-seam]");
  }

  private readonly onDown = (event: PointerEvent) => {
    if (event.button !== 0 || !event.isPrimary || this.pull) return;
    const grip = (event.target as Element).closest("[data-widget-grip]");
    const node = grip?.closest<HTMLElement>("[data-widget-id]");
    const id = node?.dataset.widgetId;
    const caught = this.landing?.id === id ? this.landing : undefined;
    // Taken again on its way, it goes on from where it is.
    if (caught) this.stopLanding();
    else this.land();
    if (!node || !id) return;
    const grid = this.host.grid(this.host.activeSpace());
    const rect = grid?.layout.rects.get(id);
    const place = grid?.rows.flat().find((one) => one.id === id);
    if (!grid || !rect || !place) {
      if (caught) this.rest(caught);
      return;
    }
    const start = caught?.drawn ?? { ...rect, soft: 0 };
    this.pull = {
      id,
      node,
      body: node.querySelector<HTMLElement>("[data-widget-body]"),
      grid,
      drawn: start,
      high: rect.height,
      start,
      pointer: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
      scrolledFrom: grid.scroller.scrollTop,
      from: place.size,
      size: place.size,
      before: grid.rows,
    };
    const view = this.root.ownerDocument.defaultView!;
    view.addEventListener("pointermove", this.onMove);
    view.addEventListener("pointerup", this.onUp);
    view.addEventListener("pointercancel", this.onCancel);
    view.addEventListener("blur", this.onCancel);
    view.addEventListener("keydown", this.onKey, true);
    this.root.setAttribute("data-sizing", "");
    grid.size(id);
    this.host.held(id);
    node.setAttribute("data-sizing", "");
    this.draw(this.pull, start);
  };

  private readonly onMove = (event: PointerEvent) => {
    const { pull } = this;
    if (!pull || event.pointerId !== pull.pointer) return;
    if (!pull.node.isConnected) return this.cancel();
    const { grid, start } = pull;
    const next = sizeWidget(
      grid.width,
      pull.from,
      grid.contentOf(pull.id),
      start.width + event.clientX - pull.startX,
      start.height +
        event.clientY -
        pull.startY +
        grid.scroller.scrollTop -
        pull.scrolledFrom
    );
    this.draw(pull, {
      ...next,
      // Against the grid's far edge it grows the other way.
      x: Math.max(0, Math.min(start.x, grid.width - next.width)),
      y: start.y,
    });
    if (next.size !== pull.size) this.turn(pull, next.size);
  };

  /** Shows the widget at the other size, and has the others make room for that. */
  private turn(pull: Pull, size: HomeWidgetSize) {
    const { before, from, grid, id, node } = pull;
    pull.size = size;
    this.host.show(id, size);
    pull.high = 0;
    if (size === "medium" || size === "large") {
      node.removeAttribute("data-sizing");
      node.style.width = "";
      node.style.height = "";
      if (pull.body) pull.body.style.height = "";
      pull.high = node.offsetHeight;
      grid.setContent(id, pull.high);
      node.setAttribute("data-sizing", "");
      this.draw(pull, pull.drawn);
    }
    grid.place(size === from ? before : resizeWidget(before, id, size));
  }

  private draw(hand: Hand, drawn: Drawn) {
    hand.drawn = drawn;
    const { body, node } = hand;
    node.style.width = `${drawn.width}px`;
    node.style.height = `${drawn.height}px`;
    node.style.transform = `translate3d(${drawn.x}px, ${drawn.y}px, 0)`;
    if (!body) return;
    // What it shows is laid out no lower than it will rest, and cut to the card: a
    // page leaves out what it has no room for, and would put that back at the end.
    const high = Math.max(drawn.height, hand.high);
    body.style.height = `${high}px`;
    body.style.clipPath = `inset(0 0 ${high - drawn.height}px round var(--space-corner))`;
    const soft = isReducedMotionEnabled() ? 0 : drawn.soft;
    body.style.filter = soft > 0.01 ? `blur(${soft * softest}px)` : "";
    body.style.opacity = soft > 0.01 ? String(1 - soft * 0.25) : "";
  }

  private letGo() {
    const view = this.root.ownerDocument.defaultView!;
    view.removeEventListener("pointermove", this.onMove);
    view.removeEventListener("pointerup", this.onUp);
    view.removeEventListener("pointercancel", this.onCancel);
    view.removeEventListener("blur", this.onCancel);
    view.removeEventListener("keydown", this.onKey, true);
    this.root.removeAttribute("data-sizing");
    this.pull = undefined;
  }

  private readonly onUp = (event: PointerEvent) => {
    const { pull } = this;
    if (!pull || event.pointerId !== pull.pointer) return;
    this.letGo();
    if (pull.size !== pull.from) this.host.resize(pull.id, pull.size);
    this.settle(pull);
  };

  private readonly onCancel = () => this.cancel();
  private readonly onKey = (event: KeyboardEvent) => {
    if (event.key !== "Escape") return;
    event.preventDefault();
    event.stopPropagation();
    this.cancel();
  };

  /** Puts the widget back to the size it had. */
  cancel() {
    const { pull } = this;
    if (!pull) return;
    this.letGo();
    if (pull.size !== pull.from) {
      this.host.show(pull.id, undefined);
      pull.grid.place(pull.before);
    }
    pull.high = pull.grid.layout.rects.get(pull.id)?.height ?? 0;
    this.settle(pull);
  }

  /** From where it was let go to its place, at the size it has now. */
  private settle({ body, drawn, grid, high, id, node }: Hand) {
    this.landing = { body, drawn, from: drawn, grid, high, id, node };
    this.host.held(undefined);
    if (isReducedMotionEnabled()) return this.land();
    const now = uiClock.monotonic();
    placeSpring(this.at, now, 0);
    retargetSpring(this.at, now, 1);
    startMoving(this);
  }

  step(now: number) {
    const { landing } = this;
    if (!landing) return false;
    // Read each time: what else changes on the way moves its place.
    const to = landing.grid.layout.rects.get(landing.id);
    const state = springStateAt(this.at, now);
    if (!to || !landing.node.isConnected || springAtRest(state, 1, 0.002, 0.05)) {
      this.land();
      return false;
    }
    const { from } = landing;
    const between = (a: number, b: number) => a + (b - a) * state.position;
    this.draw(landing, {
      x: between(from.x, to.x),
      y: between(from.y, to.y),
      width: between(from.width, to.width),
      height: between(from.height, to.height),
      soft: Math.max(0, between(from.soft, 0)),
    });
    return true;
  }

  private stopLanding() {
    this.landing = undefined;
    stopMoving(this);
  }

  /** At its place at once. */
  private land() {
    const { landing } = this;
    if (!landing) return;
    this.stopLanding();
    this.rest(landing);
  }

  /** The widget is the grid's again. */
  private rest({ body, grid, id, node }: Hand) {
    node.removeAttribute("data-sizing");
    node.style.width = "";
    node.style.height = "";
    if (body) {
      body.style.height = "";
      body.style.clipPath = "";
      body.style.filter = "";
      body.style.opacity = "";
    }
    grid.size(undefined);
    grid.stand(id);
  }
}
