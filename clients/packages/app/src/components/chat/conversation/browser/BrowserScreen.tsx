import { uiClock } from "@comma/ui/clock";
import { useCommaMessages } from "@comma/i18n/react";
import {
  useCallback,
  useEffect,
  useRef,
  type MouseEvent,
  type PointerEvent,
  type RefObject,
  type WheelEvent as ReactWheelEvent,
} from "react";
import type { BrowserViewInput as BrowserInput } from "@comma/core/contract";
import {
  keyDownInput,
  keyUpInput,
  modifierReleases,
  pointerInput,
  wheelInput,
  type BrowserViewport,
  type PointerInputType,
} from "./browserInput";

const POINTER_MOVE_THROTTLE_MS = 33;

/**
 * The remote tab's pixels, as wide as its box at the page's proportions. The reader's mouse and keyboard reach the
 * tab only while they control it, no JS dialog blocks input, and the current target's first frame has presented.
 */
export function BrowserScreen({
  canvas,
  controlling,
  dialogOpen = false,
  flushHeldRef,
  hasFrame = true,
  send,
  tab = "",
  viewport,
}: {
  canvas: RefObject<HTMLCanvasElement | null>;
  controlling: boolean;
  dialogOpen?: boolean;
  flushHeldRef?: RefObject<(() => void) | null>;
  hasFrame?: boolean;
  send: (input: BrowserInput, targetTab?: string) => void;
  tab?: string;
  viewport: RefObject<BrowserViewport>;
}) {
  const messages = useCommaMessages();
  const active = controlling && hasFrame && !dialogOpen;
  const lastMove = useRef(Number.NEGATIVE_INFINITY);
  const pressedPointer = useRef<{
    pointerId: number;
    button: "left" | "right" | "middle";
    x: number;
    y: number;
    tab: string;
  } | null>(null);
  const prevActive = useRef(active);
  const prevTab = useRef(tab);
  const sendRef = useRef(send);
  sendRef.current = send;

  const flushHeldToTarget = useCallback(
    (targetTab: string, includeModifiers: boolean) => {
      const held = pressedPointer.current;
      if (held) {
        pressedPointer.current = null;
        sendRef.current(
          {
            type: "mouseReleased",
            x: held.x,
            y: held.y,
            button: held.button,
            buttons: 0,
            clickCount: 1,
            modifiers: 0,
          },
          held.tab || targetTab
        );
      }
      if (includeModifiers) {
        for (const input of modifierReleases()) sendRef.current(input, targetTab);
      }
    },
    []
  );

  useEffect(() => {
    if (!flushHeldRef) return;
    flushHeldRef.current = () => {
      if (!active) return;
      flushHeldToTarget(tab, true);
    };
    return () => {
      flushHeldRef.current = null;
    };
  }, [active, flushHeldRef, flushHeldToTarget, tab]);

  useEffect(() => {
    const wasActive = prevActive.current;
    const oldTab = prevTab.current;
    prevActive.current = active;
    prevTab.current = tab;
    if (wasActive && (!active || oldTab !== tab)) {
      flushHeldToTarget(oldTab, true);
    } else if (!active) {
      pressedPointer.current = null;
    }
  }, [active, flushHeldToTarget, tab]);

  const releasePressedPointer = useCallback(
    (
      event?: PointerEvent<HTMLCanvasElement>,
      options?: { useHeldCoords?: boolean }
    ) => {
      const held = pressedPointer.current;
      if (!held) return;
      if (event && event.pointerId !== held.pointerId) return;
      pressedPointer.current = null;
      if (event && event.currentTarget.hasPointerCapture(event.pointerId)) {
        event.currentTarget.releasePointerCapture(event.pointerId);
      }
      if (!active) return;
      if (event && !options?.useHeldCoords) {
        const base = pointerInput(event, "mouseReleased", viewport.current);
        if (base.type === "mouseReleased") {
          send({ ...base, button: held.button, buttons: 0 }, held.tab || tab);
        }
        return;
      }
      send(
        {
          type: "mouseReleased",
          x: held.x,
          y: held.y,
          button: held.button,
          buttons: 0,
          clickCount: 1,
          modifiers: 0,
        },
        held.tab || tab
      );
    },
    [active, send, tab, viewport]
  );

  const releaseOnBlur = useCallback(() => {
    releasePressedPointer(undefined, { useHeldCoords: true });
    if (!active) return;
    for (const input of modifierReleases()) send(input, tab);
  }, [active, releasePressedPointer, send, tab]);

  useEffect(() => {
    if (!active) return;
    window.addEventListener("blur", releaseOnBlur);
    return () => window.removeEventListener("blur", releaseOnBlur);
  }, [active, releaseOnBlur]);

  useEffect(() => {
    const el = canvas.current;
    if (!el) return;
    const handleWheel = (event: globalThis.WheelEvent) => {
      if (!active) return;
      event.preventDefault();
      send(
        wheelInput(
          event as unknown as ReactWheelEvent<HTMLCanvasElement>,
          viewport.current
        ),
        tab
      );
    };
    el.addEventListener("wheel", handleWheel, { passive: false });
    return () => el.removeEventListener("wheel", handleWheel);
  }, [active, canvas, send, tab, viewport]);

  const pointer = (event: MouseEvent<HTMLCanvasElement>, type: PointerInputType) => {
    if (!active) return;
    event.preventDefault();
    if (type === "mousePressed") event.currentTarget.focus();
    const input = pointerInput(event, type, viewport.current);
    if (
      type === "mouseMoved" &&
      pressedPointer.current &&
      input.type === "mouseMoved"
    ) {
      pressedPointer.current.x = input.x;
      pressedPointer.current.y = input.y;
    }
    send(input, tab);
  };

  return (
    <canvas
      ref={canvas}
      width={1280}
      height={720}
      tabIndex={0}
      aria-label={messages.chat_browser_screen()}
      className="block aspect-video w-full outline-none focus-visible:ring-2"
      onContextMenu={(event) => event.preventDefault()}
      onPointerMove={(event) => {
        if (!active) return;
        if (
          pressedPointer.current &&
          event.pointerId !== pressedPointer.current.pointerId
        ) {
          return;
        }
        const now = uiClock.monotonic();
        if (now - lastMove.current < POINTER_MOVE_THROTTLE_MS) return;
        lastMove.current = now;
        pointer(event, "mouseMoved");
      }}
      onPointerDown={(event) => {
        if (!active) return;
        // Single-pointer tracking: ignore secondary pointers while one is already held.
        if (pressedPointer.current) return;
        event.currentTarget.setPointerCapture(event.pointerId);
        event.preventDefault();
        event.currentTarget.focus();
        const input = pointerInput(event, "mousePressed", viewport.current);
        if (input.type === "mousePressed") {
          pressedPointer.current = {
            pointerId: event.pointerId,
            button: input.button === "none" ? "left" : input.button,
            x: input.x,
            y: input.y,
            tab,
          };
        }
        send(input, tab);
      }}
      onPointerUp={(event) => {
        if (event.currentTarget.hasPointerCapture(event.pointerId)) {
          event.currentTarget.releasePointerCapture(event.pointerId);
        }
        const held = pressedPointer.current;
        if (!held || held.pointerId !== event.pointerId) return;
        pressedPointer.current = null;
        pointer(event, "mouseReleased");
      }}
      onPointerCancel={(event) => {
        releasePressedPointer(event);
      }}
      onLostPointerCapture={(event) => {
        releasePressedPointer(event, { useHeldCoords: true });
      }}
      onKeyDown={(event) => {
        if (!active || event.nativeEvent.isComposing) return;
        event.preventDefault();
        send(keyDownInput(event), tab);
      }}
      onKeyUp={(event) => {
        if (!controlling || !hasFrame) return;
        if (!dialogOpen) event.preventDefault();
        send(keyUpInput(event), tab);
      }}
      onBlur={releaseOnBlur}
    />
  );
}
