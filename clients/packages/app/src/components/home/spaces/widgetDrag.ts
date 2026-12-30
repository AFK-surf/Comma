import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  insertWidget,
  removeWidget,
  widgetPlaces,
  type HomeWidgetSize,
  type WidgetPlace,
  type WidgetRow,
} from "./widgetGrid";
import type { WidgetGridMotion } from "./widgetGridMotion";
import { startMoving, stopMoving, type HomeMover } from "./homeMotion";

/** What the drag asks of Home: where things are, and what a drop means. */
export interface WidgetDragHost {
  grid(spaceId: string): WidgetGridMotion | undefined;
  activeSpace(): string;
  /** The Space whose icon is under the pointer. */
  spaceAt(x: number, y: number): string | undefined;
  /** Marks the icon a drop would go to. */
  aimAt(spaceId: string | undefined): void;
  showSpace(spaceId: string): void;
  /** No page is on its way. */
  settled(): boolean;
  /** This widget is in hand: its page stays drawn, and the rows wait. */
  held(widgetId: string | undefined): void;
  arrange(spaceId: string, places: readonly WidgetPlace[]): void;
  send(widgetId: string, spaceId: string): void;
}

const mouseSlack = 4;
const touchSlack = 8;
const touchHold = 300;
/** How long a widget rests on another Space's icon before that Space opens. */
const spaceDwell = 500;
const scrollEdge = 32;
/** Pixels a second at the very edge. */
const scrollSpeed = 720;

/** What takes the pointer itself: a press there never lifts the widget. */
const swallow = (click: Event) => {
  click.preventDefault();
  click.stopPropagation();
};

const ownsPointer =
  'input, textarea, select, iframe, [contenteditable="true"], [role="slider"], [data-no-drag]';

interface Press {
  id: string;
  size: HomeWidgetSize;
  node: HTMLElement;
  pointer: number;
  touch: boolean;
  startX: number;
  startY: number;
}

interface Flight extends Press {
  /** Where in the widget it is held. */
  grabX: number;
  grabY: number;
  width: number;
  height: number;
  fromWidth: number;
  x: number;
  y: number;
  fromSpace: string;
  spaceId: string;
  grid: WidgetGridMotion;
  /** The rows as they would be if let go now. */
  rows: readonly WidgetRow[];
  /** This grid's rows, and those of the Space it came from, before it was here. */
  before: readonly WidgetRow[];
  home: readonly WidgetRow[];
  /** The grid's corner on screen with its scroller at `scrolledFrom`. */
  origin: { x: number; y: number; scrolledFrom: number; view: DOMRect } | undefined;
  icon: string | undefined;
}

/**
 * Carrying a widget. While it is out it is drawn in the top layer, over the
 * pages and the bar, the same element with its insides as they are; what it
 * passes makes room by transform. The layout is told once, at the drop.
 */
export class WidgetDrag implements HomeMover {
  private press: Press | undefined;
  private flight: Flight | undefined;
  private hold: CancelUiTimer | undefined;
  private dwell: CancelUiTimer | undefined;
  /** The scroll under way at an edge: from where and when, and how fast. */
  private scroll: { from: number; since: number; speed: number } | undefined;

  constructor(
    private readonly root: HTMLElement,
    private readonly host: WidgetDragHost
  ) {
    root.addEventListener("pointerdown", this.onDown);
    root.addEventListener("dragstart", this.onNativeDrag);
    // Not passive: a widget held by touch keeps the page from scrolling.
    root.addEventListener("touchmove", this.onTouchMove, { passive: false });
  }

  get carrying() {
    return this.flight?.id;
  }

  dispose() {
    this.cancel();
    this.root.removeEventListener("pointerdown", this.onDown);
    this.root.removeEventListener("dragstart", this.onNativeDrag);
    this.root.removeEventListener("touchmove", this.onTouchMove);
  }

  private readonly onNativeDrag = (event: Event) => {
    if ((event.target as Element).closest?.("[data-widget-id]")) event.preventDefault();
  };
  private readonly onTouchMove = (event: TouchEvent) => {
    if (this.flight && event.cancelable) event.preventDefault();
  };

  private readonly onDown = (event: PointerEvent) => {
    if (event.button !== 0 || !event.isPrimary || this.press || this.flight) return;
    const target = event.target as Element;
    const node = target.closest<HTMLElement>("[data-widget-id]");
    if (!node || !this.root.contains(node) || target.closest(ownsPointer)) return;
    const { size, widgetId } = node.dataset;
    this.press = {
      id: widgetId!,
      size: size as HomeWidgetSize,
      node,
      pointer: event.pointerId,
      touch: event.pointerType === "touch",
      startX: event.clientX,
      startY: event.clientY,
    };
    const view = this.root.ownerDocument.defaultView!;
    view.addEventListener("pointermove", this.onMove);
    view.addEventListener("pointerup", this.onUp);
    view.addEventListener("pointercancel", this.onCancel);
    view.addEventListener("blur", this.onCancel);
    if (this.press.touch) this.hold = uiClock.after(touchHold, () => this.lift());
  };

  private letGo() {
    const view = this.root.ownerDocument.defaultView!;
    view.removeEventListener("pointermove", this.onMove);
    view.removeEventListener("pointerup", this.onUp);
    view.removeEventListener("pointercancel", this.onCancel);
    view.removeEventListener("blur", this.onCancel);
    view.removeEventListener("keydown", this.onKey, true);
    this.hold?.();
    this.dwell?.();
    this.hold = undefined;
    this.dwell = undefined;
    this.scroll = undefined;
    stopMoving(this);
    this.press = undefined;
    this.flight = undefined;
  }

  private readonly onMove = (event: PointerEvent) => {
    const { flight, press } = this;
    if (flight) {
      if (event.pointerId !== flight.pointer) return;
      flight.x = event.clientX;
      flight.y = event.clientY;
      this.draw(flight);
      this.settle(flight);
      return;
    }
    if (!press || event.pointerId !== press.pointer) return;
    const far = Math.hypot(event.clientX - press.startX, event.clientY - press.startY);
    // A finger that moves before the hold is up is scrolling.
    if (press.touch) {
      if (far > touchSlack) this.letGo();
      return;
    }
    if (far < mouseSlack) return;
    this.lift();
    if (this.flight) this.onMove(event);
  };

  private lift() {
    const { press } = this;
    if (!press) return;
    const spaceId = this.host.activeSpace();
    const grid = this.host.grid(spaceId);
    // A card held long enough may have gone meanwhile.
    if (!press.node.isConnected || !grid?.layout.rects.has(press.id))
      return this.letGo();
    const box = press.node.getBoundingClientRect();
    this.press = undefined;
    const flight: Flight = {
      ...press,
      grabX: press.startX - box.left,
      grabY: press.startY - box.top,
      width: box.width,
      height: press.node.offsetHeight || box.height,
      fromWidth: grid.getWidth(),
      x: press.startX,
      y: press.startY,
      fromSpace: spaceId,
      spaceId,
      grid,
      rows: grid.rows,
      before: grid.rows,
      home: grid.rows,
      origin: undefined,
      icon: undefined,
    };
    this.flight = flight;
    this.root.ownerDocument.defaultView!.addEventListener("keydown", this.onKey, true);
    this.root.ownerDocument.getSelection()?.removeAllRanges();
    grid.hold(press.id);
    this.host.held(press.id);
    press.node.style.width = `${box.width}px`;
    press.node.style.height = `${box.height}px`;
    // The top layer: over the scroller's edge and the bar, still its Space's look.
    if (press.node.showPopover) {
      press.node.setAttribute("popover", "manual");
      press.node.showPopover();
    }
    press.node.setAttribute("data-held", "");
    this.draw(flight);
  }

  private draw({ grabX, grabY, node, x, y }: Flight) {
    node.style.transform = `translate3d(${x - grabX}px, ${y - grabY}px, 0)`;
  }

  private origin(flight: Flight) {
    if (!flight.origin) {
      if (!this.host.settled()) return undefined;
      const { node, scroller } = flight.grid;
      const box = node.getBoundingClientRect();
      flight.origin = {
        x: box.left,
        y: box.top,
        scrolledFrom: scroller.scrollTop,
        view: scroller.getBoundingClientRect(),
      };
    }
    return flight.origin;
  }

  /** The held widget's corner, in the grid. */
  private inGrid(flight: Flight) {
    const origin = this.origin(flight);
    if (!origin) return undefined;
    const scrolled = flight.grid.scroller.scrollTop - origin.scrolledFrom;
    return {
      x: flight.x - flight.grabX - origin.x,
      y: flight.y - flight.grabY - origin.y + scrolled,
    };
  }

  /** What the widget is over now, and what makes room for it. */
  private settle(flight: Flight) {
    const icon = this.host.spaceAt(flight.x, flight.y);
    if (icon !== flight.icon) {
      flight.icon = icon;
      this.dwell?.();
      this.dwell = undefined;
      this.host.aimAt(icon === flight.spaceId ? undefined : icon);
      if (icon && icon !== flight.spaceId)
        this.dwell = uiClock.after(spaceDwell, () => this.turnTo(flight, icon));
    }
    if (icon) return this.scrollBy(flight, 0);
    const at = this.inGrid(flight);
    if (!at) return;
    const next = flight.grid.dragRows(flight.rows, flight.id, at);
    if (next !== flight.rows) {
      flight.rows = next;
      flight.grid.place(flight.rows);
    }
    const { view } = flight.origin!;
    const above = view.top + scrollEdge - flight.y;
    const below = flight.y - (view.bottom - scrollEdge);
    const push = above > 0 ? -above : below > 0 ? below : 0;
    this.scrollBy(flight, Math.max(-1, Math.min(1, push / scrollEdge)) * scrollSpeed);
  }

  private scrollBy(flight: Flight, speed: number) {
    if (speed === (this.scroll?.speed ?? 0)) return;
    this.scroll = speed
      ? { from: flight.grid.scroller.scrollTop, since: uiClock.monotonic(), speed }
      : undefined;
    if (this.scroll) startMoving(this);
    else stopMoving(this);
  }

  step(now: number) {
    const { flight, scroll } = this;
    if (!flight || !scroll) return false;
    const { scroller } = flight.grid;
    const to = scroll.from + (scroll.speed * Math.max(0, now - scroll.since)) / 1000;
    const end = scroller.scrollHeight - scroller.clientHeight;
    scroller.scrollTop = to;
    this.settle(flight);
    return to > 0 && to < end;
  }

  /** Opens another Space with the widget still in hand: it stands on top there. */
  private turnTo(flight: Flight, spaceId: string) {
    this.dwell = undefined;
    this.leave(flight);
    this.host.aimAt(undefined);
    this.host.showSpace(spaceId);
    const grid = this.host.grid(spaceId);
    if (!grid) return this.cancel();
    const home = spaceId === flight.fromSpace;
    flight.spaceId = spaceId;
    flight.grid = grid;
    flight.origin = undefined;
    flight.before = home ? flight.home : grid.rows;
    flight.rows = home ? flight.home : insertWidget(grid.rows, flight);
    if (!home) grid.seedHeldHeight(flight.id, flight.height, flight.fromWidth);
    grid.hold(flight.id);
    grid.place(flight.rows);
  }

  /** The grid it is over closes up. Its own Space's keeps it in hand. */
  private leave({ before, fromSpace, grid, home, id, spaceId }: Flight) {
    if (spaceId === fromSpace) return grid.place(removeWidget(home, id));
    grid.hold(undefined);
    grid.clearSeededHeight(id);
    grid.place(before);
  }

  private down(flight: Flight) {
    const { node } = flight;
    flight.grid.hold(undefined);
    this.host.grid(flight.fromSpace)?.hold(undefined);
    node.removeAttribute("data-held");
    if (node.hasAttribute("popover")) {
      if (node.isConnected) node.hidePopover();
      node.removeAttribute("popover");
    }
    node.style.width = "";
    node.style.height = "";
    this.host.aimAt(undefined);
    this.host.held(undefined);
  }

  private readonly onUp = (event: PointerEvent) => {
    const { flight } = this;
    if (!flight) return this.letGo();
    if (event.pointerId !== flight.pointer) return;
    // The press that lifted it is not a press on what is in it.
    const view = this.root.ownerDocument.defaultView!;
    view.addEventListener("click", swallow, { capture: true, once: true });
    uiClock.after(0, () => view.removeEventListener("click", swallow, true));

    const at = this.inGrid(flight);
    const { grid, icon, id, rows, spaceId } = flight;
    this.letGo();
    this.down(flight);
    if (icon && icon !== spaceId) {
      grid.clearSeededHeight(id);
      this.host.send(id, icon);
      return;
    }
    this.host.arrange(spaceId, widgetPlaces(rows));
    grid.land(id, at ?? { x: 0, y: 0 });
  };

  private readonly onCancel = () => this.cancel();
  private readonly onKey = (event: KeyboardEvent) => {
    if (event.key !== "Escape") return;
    event.preventDefault();
    event.stopPropagation();
    this.cancel();
  };

  /** Puts the widget back where it was. */
  cancel() {
    const { flight } = this;
    if (!flight) return this.letGo();
    const away = flight.spaceId !== flight.fromSpace;
    const at = away ? undefined : this.inGrid(flight);
    this.letGo();
    if (away) this.leave(flight);
    this.down(flight);
    if (away) this.host.showSpace(flight.fromSpace);
    const grid = this.host.grid(flight.fromSpace);
    if (!grid) return;
    grid.place(flight.home);
    const rect = grid.layout.rects.get(flight.id);
    if (rect) grid.land(flight.id, at ?? rect);
  }
}
