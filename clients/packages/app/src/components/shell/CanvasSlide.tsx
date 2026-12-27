import { Component, type ReactNode, type RefObject } from "react";
import { commaSplitPanelGap } from "../shellGeometry";

/** Ends at the card's right edge, and goes with it: a header's controls, the details, a thread beside the chat, the Router. */
const trailing = [
  ":is(.comma-content-header, .comma-router-thread-header) > :not(:first-child)",
  '[data-slot="task-board-toolbar-actions"]',
  ".comma-task-panel",
  ".comma-home-tasks-rail",
  ".comma-router-floating-layer",
].join();
/** Stands on the card's centre line: a conversation or a page's one column, and what floats over a list. */
const centered = [
  ".comma-chat-route > .comma-content-header ~ *",
  ".comma-fp-chat-hemisphere",
  ".comma-people-detail",
  ".comma-apps-route",
  ".comma-plugins-route",
  ".comma-chat-main",
  '[data-slot="selection-bar"]',
].join();
const header = ":is(.comma-content-header, .comma-router-thread-header)";

interface Placed {
  /** Where the card's right edge is drawn. */
  edge: number;
  /** Where each part is drawn: its right edge, or its middle. */
  parts: Map<HTMLElement, number>;
}

/**
 * The card beside the right sidebar, moving with it. The sidebar takes its width in one step, so the card and all in
 * it lay out once; this then draws the card's edge, and what stands by the edge or on the centre line, from where they
 * were to where they are, on the sidebar's own transition. Only paint moves. Turned back half way, everything goes on
 * from where it is drawn.
 */
export class CanvasSlide extends Component<{
  children: ReactNode;
  /** False where the card takes its new width at once. */
  enabled?: boolean;
  /** Whether the right sidebar is open. */
  open: boolean;
  /** Holds the outlet and the right sidebar. */
  root: RefObject<HTMLElement | null>;
}> {
  private running: Animation[] = [];

  override getSnapshotBeforeUpdate(previous: { open: boolean }): Placed | null {
    const root = this.props.root.current;
    if (this.props.enabled === false || previous.open === this.props.open || !root)
      return null;
    const surface = sidebarSurface(root);
    const card = shownCard(root);
    if (!surface || !card) return null;
    return {
      edge: surface.getBoundingClientRect().left - commaSplitPanelGap,
      parts: place(card),
    };
  }

  override componentDidUpdate(_props: unknown, _state: unknown, before: Placed | null) {
    const root = this.props.root.current;
    if (!before || !root) return;
    for (const animation of this.running) animation.cancel();
    this.running = [];
    const surface = sidebarSurface(root);
    const card = shownCard(root);
    const timing = surface && slideTiming(surface);
    if (!card || !timing) return;

    const edge = card.getBoundingClientRect().right;
    // How far right of its place the edge starts; under zero, left of it.
    const offset = before.edge - edge;
    const beyond = Math.max(0, offset);
    const moved = new Map<HTMLElement, number>();
    const above = (part: HTMLElement) => {
      for (let at = part.parentElement; at && at !== root; at = at.parentElement) {
        const by = moved.get(at);
        if (by !== undefined) return by;
      }
      return 0;
    };
    // What clips a part on its way in from beyond the card's edge lets it be seen, as the card does.
    const clipping = new Set<HTMLElement>();
    const parts = place(card);
    const steps: [HTMLElement, Keyframe[], CompositeOperation][] = [];
    for (const [part, at] of parts) {
      const from = before.parts.get(part);
      if (from === undefined) continue;
      const by = from - at;
      const own = by - above(part);
      moved.set(part, by);
      if (Math.abs(own) < 0.5) continue;
      steps.push([
        part,
        [{ translate: `${own}px 0px` }, { translate: "0px 0px" }],
        "add",
      ]);
      if (own <= 0) continue;
      for (let up = part.parentElement; up && up !== card; up = up.parentElement)
        if (/hidden|clip/.test(getComputedStyle(up).overflowX)) clipping.add(up);
    }
    if (beyond > 0) {
      // A header's hairline reaches the edge while the edge is still out there.
      for (const bar of card.querySelectorAll<HTMLElement>(header)) {
        if (above(bar) !== 0 || bar.getBoundingClientRect().right < edge - 1) continue;
        const held = {
          paddingRight: `calc(${getComputedStyle(bar).paddingRight} + ${beyond}px)`,
          width: `calc(100% + ${beyond}px)`,
        };
        steps.push([bar, [held, held], "replace"]);
      }
    }
    for (const box of clipping)
      steps.push([box, [{ overflow: "visible" }, { overflow: "visible" }], "replace"]);
    // The card is held as wide as it was, its content as wide as it is, and its edge is cut back to its place.
    const held =
      beyond > 0
        ? {
            borderRight: `${beyond}px solid transparent`,
            marginRight: `${-beyond}px`,
            overflow: "visible",
          }
        : {};
    const cut = (right: number) => ({
      ...held,
      clipPath: `inset(-0.5px ${right}px -0.5px -0.5px round ${getComputedStyle(card).borderTopRightRadius})`,
    });
    steps.push([card, [cut(beyond - offset), cut(beyond)], "replace"]);
    // The widths are read: from here on, only written.
    this.running = steps.map(([part, keyframes, composite]) =>
      part.animate(keyframes, { ...timing, composite })
    );
  }

  override componentWillUnmount() {
    for (const animation of this.running) animation.cancel();
  }

  override render() {
    return this.props.children;
  }
}

const sidebarSurface = (root: HTMLElement) =>
  root.querySelector<HTMLElement>(
    ":scope > .comma-chat-sidebar > .comma-chat-sidebar-surface"
  );

/** The page's own card where it has one (RouteSplit), or the outlet, which is the card of the others. */
function shownCard(root: HTMLElement) {
  const outlet = root.querySelector<HTMLElement>(":scope > .comma-route-outlet");
  const page = outlet?.dataset.split;
  const card = page
    ? outlet.querySelector<HTMLElement>(
        `.comma-route-split[data-page="${page}"] .comma-route-canvas`
      )
    : outlet;
  return card?.offsetWidth ? card : undefined;
}

/** The parts that move in the card shown, outermost first. */
function place(card: HTMLElement) {
  const parts = new Map<HTMLElement, number>();
  const outlet = card.closest<HTMLElement>(".comma-route-outlet");
  const floating = outlet?.querySelector<HTMLElement>(
    ":scope > .comma-router-floating-layer"
  );
  const found = [...card.querySelectorAll<HTMLElement>(`${trailing}, ${centered}`)];
  if (floating && !card.contains(floating)) found.push(floating);
  for (const part of found) {
    // A page kept mounted under this one is not drawn.
    if (part.closest('[data-comma-surface-paused="true"]')) continue;
    const { left, right, width } = part.getBoundingClientRect();
    if (width > 0) parts.set(part, part.matches(trailing) ? right : (left + right) / 2);
  }
  return parts;
}

/** The duration and curve the sidebar's surface is moving on; none when it moves at once (reduced motion). */
function slideTiming(surface: HTMLElement) {
  const slide = surface
    .getAnimations?.()
    .find(
      (animation) =>
        animation instanceof CSSTransition &&
        animation.transitionProperty === "transform"
    );
  const timing = slide?.effect?.getComputedTiming();
  return (
    timing && { duration: Number(timing.duration), easing: timing.easing ?? "linear" }
  );
}
