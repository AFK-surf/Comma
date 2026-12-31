import { uiClock } from "@comma/ui/clock";
import {
  createSpring,
  placeSpring,
  retargetSpring,
  springAtRest,
  springStateAt,
  type Spring,
} from "@comma/ui/motion";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { homeSprings, startMoving, stopMoving, type HomeMover } from "./homeMotion";
import {
  dragWidgetRows,
  layoutWidgets,
  trailingWidgetSlot,
  type HomeWidgetSize,
  type WidgetLayout,
  type WidgetRow,
} from "./widgetGrid";

/** A widget's corner, held through a change of size. */
const corner = 20;
const leastScale = 0.01;
const slotKey = Symbol("slot");
const trailingKey = Symbol("trailing");

interface Card {
  node: HTMLElement;
  x: Spring;
  y: Spring;
  size?: HomeWidgetSize | undefined;
  /** How large it is once at rest. */
  box: { width: number; height: number };
  /** The plate on its way from the size it had, 0 to 1. */
  grow?: { width: number; height: number; at: Spring; turns: boolean } | undefined;
  plate?: HTMLElement | null | undefined;
  body?: HTMLElement | null | undefined;
}

/**
 * Where the widgets of one Space are drawn. React says which rows there are;
 * from there to the next rows every widget is moved here, by transform alone.
 * Sizes are the stylesheet's, from the grid's width and a Large widget's own
 * content, so a drag, a new order and a narrower rail all leave the widgets'
 * insides as they are.
 */
export class WidgetGridMotion implements HomeMover {
  layout: WidgetLayout = { rects: new Map(), height: 0 };
  rows: readonly WidgetRow[] = [];
  width = 0;
  /** The grid's own width changed since the widgets were last measured. */
  private reflows = true;
  private readonly cards = new Map<string | symbol, Card>();
  private trailingVisible = false;
  private gridHeight = 0;
  /** The grid stands higher or lower than it did, for what stands under it. */
  onHeight: (() => void) | undefined;
  /** Being dragged: it is drawn by the drag, over everything. */
  private held: string | undefined;
  /** Being pulled to another size: it is drawn by the pull, in its own place. */
  private sized: string | undefined;
  /** How high each responsive (`medium`/`large`) widget stands at the quantized grid width. */
  private readonly contents = new Map<string, number>();
  private readonly contentWidths = new Map<string, number>();
  private readonly seeded = new Set<string>();
  private readonly observer =
    typeof ResizeObserver === "undefined"
      ? undefined
      : new ResizeObserver((entries) => {
          let changed = false;
          for (const { target } of entries)
            changed = this.measure(target as HTMLElement) || changed;
          // A page that came in grows its card and the others make way; a rail
          // drawn narrower only takes everything with it.
          if (changed) this.place(this.rows, this.reflows || isReducedMotionEnabled());
          this.reflows = false;
        });

  node!: HTMLElement;
  scroller!: HTMLElement;

  /** The widgets in it come first (attach): React mounts them before what holds them. */
  mount(node: HTMLElement, scroller: HTMLElement) {
    this.node = node;
    this.scroller = scroller;
  }

  private measure(node: HTMLElement): boolean {
    const { size, widgetId } = node.dataset;
    if (!widgetId || (size !== "medium" && size !== "large") || this.away(widgetId))
      return false;
    const height = node.offsetHeight;
    if (!(height > 0)) return false;
    const prev = this.contents.get(widgetId);
    const prevWidth = this.contentWidths.get(widgetId);
    if (
      prev !== undefined &&
      prevWidth !== undefined &&
      Math.abs(prevWidth - this.width) <= 0.5 &&
      Math.abs(prev - height) < 0.5
    ) {
      this.seeded.delete(widgetId);
      return false;
    }
    this.contents.set(widgetId, height);
    this.contentWidths.set(widgetId, this.width);
    this.seeded.delete(widgetId);
    return true;
  }

  /** Current grid width in CSS pixels. */
  getWidth(): number {
    return this.width;
  }

  /**
   * Temporarily seeds a cross-Space dragged card's untransformed layout height in this target grid
   * so the open placeholder matches the carried card's real height before it mounts here.
   */
  seedHeldHeight(id: string, height: number, width: number) {
    if (!(height > 0) || Math.abs(width - this.width) > 0.5) return;
    if (!this.contents.has(id)) {
      this.contents.set(id, height);
      this.contentWidths.set(id, this.width);
      this.seeded.add(id);
    }
  }

  /** Clears a temporary cross-Space seeded height (e.g. when leaving or cancelling a drag). */
  clearSeededHeight(id: string) {
    if (!this.seeded.delete(id)) return;
    this.contents.delete(id);
    this.contentWidths.delete(id);
  }

  /** Drawn by the hand that has it. */
  private away(id: string | symbol) {
    return id === this.held || id === this.sized;
  }

  contentOf(id: string) {
    return this.contents.get(id) ?? 0;
  }

  setContent(id: string, height: number) {
    this.contents.set(id, height);
    this.contentWidths.set(id, this.width);
    this.seeded.delete(id);
  }

  attach(id: string, node: HTMLElement): () => void {
    const card = this.card(node);
    card.plate = node.querySelector<HTMLElement>("[data-widget-plate]");
    card.body = node.querySelector<HTMLElement>("[data-widget-body]");
    this.cards.set(id, card);
    this.observer?.observe(node);
    return () => {
      this.observer?.unobserve(node);
      if (this.cards.get(id) === card) {
        this.cards.delete(id);
        this.contents.delete(id);
        this.contentWidths.delete(id);
        this.seeded.delete(id);
      }
    };
  }

  /** The open place the dragged widget would take. */
  attachSlot(node: HTMLElement): () => void {
    this.cards.set(slotKey, this.card(node));
    return () => this.cards.delete(slotKey);
  }

  /** The pure view-layer trailing "New widget" slot (never in `rows` or `layout.rects`). */
  attachTrailing(node: HTMLElement): () => void {
    const card = this.card(node);
    this.cards.set(trailingKey, card);
    return () => {
      if (this.cards.get(trailingKey) === card) this.cards.delete(trailingKey);
    };
  }

  setTrailingVisible(visible: boolean) {
    this.trailingVisible = visible;
  }

  private card(node: HTMLElement): Card {
    const now = uiClock.monotonic();
    return {
      node,
      x: createSpring(homeSprings.place, 0, now),
      y: createSpring(homeSprings.place, 0, now),
      box: { width: 0, height: 0 },
    };
  }

  /** The rail's width follows the pointer, and so does everything in it. */
  setWidth(width: number) {
    if (width === this.width) return;
    this.width = width;
    this.reflows = true;
    // Invalidate stale width measurements and re-measure live responsive cards at the new width.
    for (const [id, measuredW] of this.contentWidths) {
      if (Math.abs(measuredW - width) > 0.5) {
        this.contents.delete(id);
        this.contentWidths.delete(id);
      }
    }
    for (const { id, size } of this.rows.flat()) {
      const card = this.cards.get(id);
      if (card && (size === "medium" || size === "large")) this.measure(card.node);
    }
    this.place(this.rows, true);
  }

  /** Stands the widgets in `rows`: those that moved spring there, new ones are there. */
  place(rows: readonly WidgetRow[], instant = isReducedMotionEnabled()) {
    const prevRows = this.rows;
    const prevLayout = this.layout;
    this.rows = rows;
    // Read once, where a responsive widget is new here or takes another size.
    for (const { id, size } of rows.flat()) {
      const card = this.cards.get(id);
      if (card && (size === "medium" || size === "large") && card.size !== size)
        this.measure(card.node);
    }
    this.layout = layoutWidgets(rows, this.width, this.contents);
    const now = uiClock.monotonic();
    const trailing = this.cards.get(trailingKey);
    const trailingSlot =
      trailing && this.trailingVisible
        ? trailingWidgetSlot(rows, this.layout, this.width)
        : undefined;
    this.gridHeight = trailingSlot ? trailingSlot.height : this.layout.height;
    // Scroll anchoring: when scrolled down (`scrollTop > 0`), not dragging, not reflowing width,
    // and widget IDs + row topology up through the first visible anchor card are unchanged,
    // compensate `scroller.scrollTop` and shift cards (plus trailing slot) at/below the anchor in
    // the same frame so visible cards stay locked with 0px jump when an off-screen card above changes height.
    // For growth (`delta > 0`), grow DOM height (`openSlot`) BEFORE adjusting `scrollTop` so scrolling
    // at the bottom is never clamped by stale `scrollHeight`; for shrink (`delta < 0`), adjust `scrollTop`
    // before shrinking DOM height. Always shift cards by the actual applied `anchorDelta`.
    let anchorDelta = 0;
    let anchorFromY = Number.POSITIVE_INFINITY;
    let openedBeforeScroll = false;
    const scroller = this.scroller;
    if (
      scroller &&
      this.node &&
      scroller.scrollTop > 0 &&
      !this.held &&
      !this.reflows &&
      prevLayout.rects.size > 0
    ) {
      const prevFlat = prevRows.flat();
      const nextFlat = rows.flat();
      if (
        prevFlat.length === nextFlat.length &&
        prevFlat.length > 0 &&
        prevFlat.every((p, i) => p.id === nextFlat[i]!.id)
      ) {
        const topPad =
          this.node.getBoundingClientRect().top -
          scroller.getBoundingClientRect().top +
          scroller.scrollTop;
        const viewTop = scroller.scrollTop - topPad;
        let anchorIdx = -1;
        for (let i = 0; i < prevFlat.length; i++) {
          const r = prevLayout.rects.get(prevFlat[i]!.id);
          if (r && r.y + r.height > viewTop + 0.5) {
            anchorIdx = i;
            break;
          }
        }
        if (anchorIdx > 0) {
          let sameTopology = true;
          for (let i = 0; i <= anchorIdx; i++) {
            const id = prevFlat[i]!.id;
            const a = prevLayout.rects.get(id);
            const b = this.layout.rects.get(id);
            if (
              !a ||
              !b ||
              Math.abs(a.x - b.x) > 0.5 ||
              Math.abs(a.width - b.width) > 0.5
            ) {
              sameTopology = false;
              break;
            }
          }
          if (sameTopology) {
            const anchorId = prevFlat[anchorIdx]!.id;
            const prevAnchor = prevLayout.rects.get(anchorId)!;
            const nextAnchor = this.layout.rects.get(anchorId)!;
            const delta = nextAnchor.y - prevAnchor.y;
            if (Math.abs(delta) >= 0.5) {
              if (delta > 0) {
                this.openSlot(now);
                openedBeforeScroll = true;
              }
              const prevTop = scroller.scrollTop;
              scroller.scrollTop = prevTop + delta;
              const applied = scroller.scrollTop - prevTop;
              if (Math.abs(applied) >= 0.5) {
                anchorDelta = applied;
                anchorFromY = prevAnchor.y - 0.5;
              }
            }
          }
        }
      }
    }
    let moves = false;
    for (const row of rows) {
      for (const { id, size } of row) {
        const card = this.cards.get(id);
        const rect = this.layout.rects.get(id)!;
        if (!card) continue;
        const fresh = card.size === undefined;
        const turns = card.size !== size || card.grow?.turns === true;
        if (
          !fresh &&
          !instant &&
          (card.size !== size || card.box.height !== rect.height)
        ) {
          const { height, width } = this.shownSize(card, now);
          card.grow = {
            height,
            width,
            turns,
            at: createSpring(homeSprings.resize, 0, now),
          };
          retargetSpring(card.grow.at, now, 1);
        }
        if (instant) card.grow = undefined;
        const prevY = prevLayout.rects.get(id)?.y ?? rect.y;
        card.size = size;
        card.box = rect;
        if (anchorDelta !== 0 && !fresh && !instant && prevY >= anchorFromY) {
          const shifted = springStateAt(card.y, now).position + anchorDelta;
          placeSpring(card.y, now, Math.abs(shifted - rect.y) < 0.5 ? rect.y : shifted);
        }
        moves = this.aim(card, rect, now, instant || fresh) || moves;
        if (card.grow) moves = true;
        if (!this.away(id)) this.write(card, now);
      }
    }
    if (trailing && trailingSlot) {
      const fresh = trailing.box.width === 0;
      const prevTrailingY = springStateAt(trailing.y, now).position;
      trailing.box = trailingSlot.rect;
      if (anchorDelta !== 0 && !fresh && !instant && prevTrailingY >= anchorFromY) {
        const shifted = prevTrailingY + anchorDelta;
        placeSpring(
          trailing.y,
          now,
          Math.abs(shifted - trailingSlot.rect.y) < 0.5 ? trailingSlot.rect.y : shifted
        );
      }
      moves = this.aim(trailing, trailingSlot.rect, now, instant || fresh) || moves;
      this.write(trailing, now);
    }
    if (!openedBeforeScroll) this.openSlot(now);
    if (moves) startMoving(this);
  }

  private aim(card: Card, to: { x: number; y: number }, now: number, instant: boolean) {
    if (instant) {
      placeSpring(card.x, now, to.x);
      placeSpring(card.y, now, to.y);
      return false;
    }
    if (card.x.target !== to.x) retargetSpring(card.x, now, to.x);
    if (card.y.target !== to.y) retargetSpring(card.y, now, to.y);
    return !this.settled(card, now);
  }

  private settled({ x, y }: Card, now: number) {
    return [x, y].every((spring) =>
      springAtRest(springStateAt(spring, now), spring.target, 0.1, 4)
    );
  }

  private shownSize({ box, grow }: Card, now: number) {
    if (!grow) return box;
    const { position } = springStateAt(grow.at, now);
    return {
      width: grow.width + (box.width - grow.width) * position,
      height: grow.height + (box.height - grow.height) * position,
    };
  }

  step(now: number) {
    let moves = false;
    for (const [id, card] of this.cards) {
      if (this.away(id)) continue;
      const rests = this.settled(card, now);
      if (rests) this.aim(card, { x: card.x.target, y: card.y.target }, now, true);
      const { grow } = card;
      if (grow && springAtRest(springStateAt(grow.at, now), 1, 0.002, 0.05))
        card.grow = undefined;
      this.write(card, now);
      if (rests && !card.grow) card.node.removeAttribute("data-landing");
      else moves = true;
    }
    return moves;
  }

  private write(card: Card, now: number) {
    const x = springStateAt(card.x, now).position;
    const y = springStateAt(card.y, now).position;
    card.node.style.transform = `translate3d(${x}px, ${y}px, 0)`;
    const { body, grow, plate } = card;
    if (!plate || !body) return;
    if (!grow) {
      if (plate.style.transform) {
        plate.style.transform = "";
        plate.style.borderRadius = "";
        body.style.opacity = "";
      }
      return;
    }
    // The plate grows out of the size it had, its corner kept round; what is in
    // it is laid out once, for the size it comes to, and shows from half way.
    const shown = this.shownSize(card, now);
    // Never none: the corner is told over it.
    const sx = Math.max(leastScale, shown.width / Math.max(1, card.box.width));
    const sy = Math.max(leastScale, shown.height / Math.max(1, card.box.height));
    plate.style.transform = `scale(${sx}, ${sy})`;
    plate.style.borderRadius = `${corner / sx}px / ${corner / sy}px`;
    // A page that lands comes in by itself (`widgetMaking.ts`).
    if (!grow.turns || body.hasAttribute("data-lands")) return;
    const progress = springStateAt(grow.at, now).position;
    body.style.opacity = String(Math.min(1, Math.max(0, progress * 2 - 1)));
  }

  /** Rows after dragging `id` to top-left `at` in grid coordinates. */
  dragRows(
    rows: readonly WidgetRow[],
    id: string,
    at: { readonly x: number; readonly y: number }
  ): readonly WidgetRow[] {
    return dragWidgetRows(rows, this.width, this.contents, id, at.x, at.y);
  }

  /** `id` is drawn by the drag, and its place here, if it has one, stands open. */
  hold(id: string | undefined) {
    this.held = id;
    this.openSlot(uiClock.monotonic());
  }

  /** `id` is drawn by the pull on its corner. */
  size(id: string | undefined) {
    this.sized = id;
  }

  /** `id` stands in its place at once. */
  stand(id: string) {
    const card = this.cards.get(id);
    const rect = this.layout.rects.get(id);
    if (!card || !rect) return;
    const now = uiClock.monotonic();
    card.grow = undefined;
    card.box = rect;
    this.aim(card, rect, now, true);
    this.write(card, now);
  }

  private openSlot(now: number) {
    // How far the page scrolls is told once the widget is down.
    const height = `${this.gridHeight}px`;
    const current = Number.parseFloat(this.node.style.height) || 0;
    if (
      (!this.held || this.gridHeight > current) &&
      this.node.style.height !== height
    ) {
      this.node.style.height = height;
      this.onHeight?.();
    }
    const slot = this.cards.get(slotKey);
    if (!slot) return;
    const rect = this.held && this.layout.rects.get(this.held);
    slot.node.toggleAttribute("data-open", Boolean(rect));
    if (!rect) return;
    slot.node.style.width = `${rect.width}px`;
    slot.node.style.height = `${rect.height}px`;
    this.aim(slot, rect, now, true);
    this.write(slot, now);
  }

  /** The widget let go at `from` springs to its place. */
  land(id: string, from: { x: number; y: number }) {
    const card = this.cards.get(id);
    const rect = this.layout.rects.get(id);
    if (!card || !rect) return;
    const now = uiClock.monotonic();
    if (isReducedMotionEnabled()) this.aim(card, rect, now, true);
    else {
      this.aim(card, from, now, true);
      this.aim(card, rect, now, false);
      card.node.setAttribute("data-landing", "");
      startMoving(this);
    }
    this.write(card, now);
  }

  dispose() {
    this.observer?.disconnect();
    stopMoving(this);
  }
}
