import type { BrowserViewValue } from "@comma/core-client";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { BrowserViewport } from "./browserInput";

type StreamFrame = NonNullable<BrowserViewValue["frame"]>;

type QueuedFrame = {
  frame: StreamFrame;
  tabId: string;
  generation: number;
};

/**
 * Draws the newest frame the core streamed onto the canvas.
 * Keeps a 2-slot decode queue (1 decoding + 1 pending) so the final frame before
 * an idle period is never dropped, validates `(tabId, generation)` on completion
 * so late decodes from a previous tab never paint over the current target, and
 * atomically updates `viewport` + `presentedTarget` only after `drawImage` runs.
 */
export function useBrowserStream(frame: BrowserViewValue["frame"], tabId = "") {
  const canvas = useRef<HTMLCanvasElement>(null);
  const viewport = useRef<BrowserViewport>({ width: 1280, height: 720 });
  const decoding = useRef(false);
  const pending = useRef<QueuedFrame | null>(null);
  const target = useRef({ tabId, generation: 0 });
  const activeDecodeId = useRef(0);
  const alive = useRef(true);
  const [presentedTarget, setPresentedTarget] = useState<{
    tabId: string;
    generation: number;
  } | null>(null);
  const [decodeError, setDecodeError] = useState(false);

  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
      activeDecodeId.current += 1;
      pending.current = null;
      decoding.current = false;
    };
  }, []);

  const resetTarget = (nextTabId: string) => {
    target.current = { tabId: nextTabId, generation: target.current.generation + 1 };
    activeDecodeId.current += 1;
    decoding.current = false;
    pending.current = null;
    setPresentedTarget(null);
    setDecodeError(false);
    const surface = canvas.current;
    if (surface) {
      surface.getContext("2d")?.clearRect(0, 0, surface.width, surface.height);
    }
  };

  const hasFrame = frame != null;
  useLayoutEffect(() => {
    if (target.current.tabId !== tabId || !hasFrame) {
      resetTarget(tabId);
    }
  }, [tabId, hasFrame]);

  const seq = frame?.seq;
  useEffect(() => {
    if (!frame) return;
    if (target.current.tabId !== tabId) {
      resetTarget(tabId);
    }
    const entry: QueuedFrame = {
      frame,
      tabId,
      generation: target.current.generation,
    };

    const startDecode = (item: QueuedFrame) => {
      const decodeId = activeDecodeId.current;
      decoding.current = true;
      const image = new Image();
      const finish = (draw: boolean) => {
        if (
          !alive.current ||
          decodeId !== activeDecodeId.current ||
          target.current.tabId !== item.tabId ||
          target.current.generation !== item.generation
        ) {
          return;
        }
        if (draw && canvas.current) {
          const surface = canvas.current;
          const ctx = surface.getContext("2d");
          if (ctx) {
            if (image.naturalWidth > 0 && image.naturalHeight > 0) {
              if (
                surface.width !== image.naturalWidth ||
                surface.height !== image.naturalHeight
              ) {
                surface.width = image.naturalWidth;
                surface.height = image.naturalHeight;
              }
              // The screen keeps the page's proportions at its panel's width.
              surface.style.aspectRatio = `${image.naturalWidth}/${image.naturalHeight}`;
            }
            ctx.drawImage(image, 0, 0);
            viewport.current = {
              width: item.frame.width,
              height: item.frame.height,
            };
            setDecodeError(false);
            setPresentedTarget({
              tabId: item.tabId,
              generation: item.generation,
            });
          }
        } else if (!draw) {
          setDecodeError(true);
        }
        decoding.current = false;
        const next = pending.current;
        pending.current = null;
        if (
          next &&
          target.current.tabId === next.tabId &&
          target.current.generation === next.generation
        ) {
          startDecode(next);
        }
      };
      image.addEventListener("load", () => finish(true));
      image.addEventListener("error", () => finish(false));
      image.src = `data:image/jpeg;base64,${item.frame.data}`;
    };

    if (decoding.current) {
      pending.current = entry;
      return;
    }
    startDecode(entry);
    // A frame is drawn once, when it arrives.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [seq, tabId]);

  const presented = Boolean(
    frame &&
    presentedTarget &&
    presentedTarget.tabId === tabId &&
    presentedTarget.generation === target.current.generation
  );

  return { canvas, viewport, presented, decodeError };
}
