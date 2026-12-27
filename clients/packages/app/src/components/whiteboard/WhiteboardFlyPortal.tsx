import { useEffect, useLayoutEffect, useRef, useSyncExternalStore } from "react";
import { createPortal } from "react-dom";
import {
  whiteboardFly,
  type WhiteboardFlight,
  type WhiteboardFlyController,
} from "./whiteboardFlyTransition";

/**
 * Shows the picture flying from the chat to the whiteboard, over the whole
 * window: no pane between the two clips it. Renders nothing while none flies,
 * and React renders it only when a flight starts, finds its card, or ends.
 */
export function WhiteboardFlyPortal({
  controller = whiteboardFly,
}: {
  controller?: WhiteboardFlyController | undefined;
}) {
  const flight = useSyncExternalStore(
    controller.subscribe,
    controller.getFlight,
    controller.getFlight
  );
  useEffect(() => controller.registerPortal(), [controller]);
  if (!flight) return null;
  return createPortal(
    <FlyingPicture controller={controller} flight={flight} key={flight.id} />,
    document.body
  );
}

function FlyingPicture({
  controller,
  flight,
}: {
  controller: WhiteboardFlyController;
  flight: WhiteboardFlight;
}) {
  const rootRef = useRef<HTMLDivElement | null>(null);
  const shadowRef = useRef<HTMLDivElement | null>(null);
  const pictureRef = useRef<HTMLDivElement | null>(null);
  const { id } = flight;
  const { snapshot } = flight.source;

  useLayoutEffect(() => {
    const root = rootRef.current;
    const shadow = shadowRef.current;
    const picture = pictureRef.current;
    if (!root || !shadow || !picture) return undefined;
    snapshot.className = "block size-full";
    picture.replaceChildren(snapshot);
    return controller.attach(id, { root, shadow, picture });
  }, [controller, id, snapshot]);

  return (
    <div
      aria-hidden="true"
      className="pointer-events-none fixed inset-0 z-(--z-index-modal-overlay) overflow-hidden"
      data-testid="whiteboard-fly"
      ref={rootRef}
    >
      <div
        className="absolute top-0 left-0 origin-top-left rounded-md opacity-0 shadow-2xl will-change-[transform,opacity]"
        ref={shadowRef}
      />
      <div
        className="absolute top-0 left-0 origin-top-left will-change-transform"
        data-testid="whiteboard-fly-picture"
        ref={pictureRef}
      />
    </div>
  );
}

/** True while a picture is on its way to this board. */
export function useWhiteboardFlightInbound(boardKey: string): boolean {
  return useSyncExternalStore(
    whiteboardFly.subscribe,
    () => whiteboardFly.getFlight()?.boardKey === boardKey,
    () => false
  );
}
