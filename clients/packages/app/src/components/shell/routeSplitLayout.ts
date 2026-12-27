import { shellLayout } from "@comma/ui/tokens";

/** What the route's width allows of a page with a sidebar. */
export interface RouteSplitRoom {
  /** Too narrow for two: the page shows its sidebar or its canvas. */
  single: boolean;
  /** The canvas asks for more than the sidebar leaves it. */
  crowded: boolean;
}

export const routeSplitRoomy: RouteSplitRoom = { crowded: false, single: false };

/** The same object while nothing flips, so a drag of the window renders only at a threshold. */
export function resolveRouteSplitRoom({
  canvasWants,
  previous,
  routeWidth,
  sidebarWidth,
}: {
  canvasWants: number | undefined;
  previous: RouteSplitRoom;
  routeWidth: number;
  sidebarWidth: number;
}): RouteSplitRoom {
  const single = routeWidth <= shellLayout.singlePageWidth;
  const crowded =
    !single && canvasWants !== undefined && routeWidth < sidebarWidth + canvasWants;
  return single === previous.single && crowded === previous.crowded
    ? previous
    : { crowded, single };
}

/** The widest the sidebar may be dragged: the canvas keeps what it asks for. */
export const sidebarRoom = (routeWidth: number, canvasWants: number | undefined) =>
  Math.min(
    shellLayout.sidebarMaxWidth,
    routeWidth - (canvasWants ?? shellLayout.canvasMinWidth)
  );
