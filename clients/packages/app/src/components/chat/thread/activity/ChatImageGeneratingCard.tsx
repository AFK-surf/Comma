/**
 * Chat live image generation skeleton card (`mode: 0`) and 1150ms refraction
 * reveal overlay (`mode: 1`).
 *
 * 100% reuses the Whiteboard normal-map + Comma Brand OKLCH GPU shader
 * (`WhiteboardSkeletonShader` from `whiteboard/engine/skeletonShader.ts`) —
 * zero duplicated shader source or normal-map texture.
 *
 * Invariants:
 * - Single ref-counted `WhiteboardSkeletonShader` + single `uiClock.frame` loop
 *   shared across mounted chat cards; automatically stops rAF and disposes
 *   WebGL resources when no active animated card remains (`idle_2s == 0`).
 * - Zero per-frame React re-renders and zero per-frame DOM layout reads.
 * - `prefers-reduced-motion`: skeleton renders one static tinted frame with 0
 *   continuous rAF loop; reveal completes immediately with 0 animation.
 */

import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import { memo, useEffect, useLayoutEffect, useRef, useState } from "react";
import { useCommaUiThemeName } from "../../../commaUiTheme";
import { REVEAL_ANIM_DURATION_MS } from "../../../whiteboard/engine/fsm";
import { resolveCanvasBackground } from "../../../whiteboard/engine/schema";
import {
  WhiteboardSkeletonShader,
  type SkeletonCrop,
  type SkeletonDrawParams,
} from "../../../whiteboard/engine/skeletonShader";

const DEFAULT_SKELETON_W = 320;
const DEFAULT_SKELETON_H = 240;

interface ScheduledCard {
  readonly id: number;
  readonly isAnimated: () => boolean;
  readonly isDark: () => boolean;
  readonly draw: (shader: WhiteboardSkeletonShader, nowMs: number) => void;
}

class ChatSkeletonScheduler {
  private shader: WhiteboardSkeletonShader | null = null;
  private readonly cards = new Map<number, ScheduledCard>();
  private nextId = 1;
  private cancelFrame: CancelUiTimer | null = null;
  private needsOneShotDraw = false;

  register(card: Omit<ScheduledCard, "id">): () => void {
    const id = this.nextId;
    this.nextId += 1;
    this.cards.set(id, { ...card, id });
    this.ensureShader();
    this.scheduleImmediateOrLoop();
    return () => {
      this.cards.delete(id);
      if (this.cards.size === 0) {
        this.stopFrame();
        this.shader?.dispose();
        this.shader = null;
      } else {
        this.syncLoopState();
      }
    };
  }

  /** Triggers a single redraw (e.g. after resize, theme switch, or image load). */
  requestRedraw(): void {
    if (this.cards.size === 0) return;
    this.needsOneShotDraw = true;
    this.syncLoopState();
  }

  /** Number of currently registered cards (for diagnostics/tests). */
  get activeCardCount(): number {
    return this.cards.size;
  }

  /** True when a rAF tick is currently scheduled (for `idle_2s == 0` tests). */
  get isLoopScheduled(): boolean {
    return this.cancelFrame !== null;
  }

  private ensureShader(): WhiteboardSkeletonShader {
    if (!this.shader) {
      this.shader = new WhiteboardSkeletonShader({
        onReady: () => {
          this.requestRedraw();
        },
      });
    }
    return this.shader;
  }

  private hasAnimatedCard(): boolean {
    for (const card of this.cards.values()) {
      if (card.isAnimated()) return true;
    }
    return false;
  }

  private scheduleImmediateOrLoop(): void {
    this.needsOneShotDraw = true;
    this.syncLoopState();
  }

  private syncLoopState(): void {
    const shouldTick = this.needsOneShotDraw || this.hasAnimatedCard();
    if (shouldTick && this.cancelFrame === null) {
      this.cancelFrame = uiClock.frame(() => {
        this.cancelFrame = null;
        this.tick();
      });
    } else if (!shouldTick && this.cancelFrame !== null) {
      this.stopFrame();
    }
  }

  private stopFrame(): void {
    this.needsOneShotDraw = false;
    if (this.cancelFrame !== null) {
      const cancel = this.cancelFrame;
      this.cancelFrame = null;
      cancel();
    }
  }

  private tick(): void {
    if (this.cards.size === 0) return;
    this.needsOneShotDraw = false;
    const shader = this.ensureShader();
    const nowMs = uiClock.monotonic();

    // Snapshot cards so a card finishing its reveal and unregistering during draw
    // does not disturb iteration.
    const snapshot = [...this.cards.values()];
    if (snapshot.length === 0) return;

    const firstIsDark = snapshot[0]!.isDark();
    const bgHex = resolveCanvasBackground("default", firstIsDark ? "dark" : "light");
    shader.beginFrame(bgHex, firstIsDark);
    for (let i = 0; i < snapshot.length; i += 1) {
      const card = snapshot[i]!;
      if (!this.cards.has(card.id)) continue;
      card.draw(shader, nowMs);
    }
    shader.endFrame();

    this.syncLoopState();
  }
}

export const chatSkeletonScheduler = new ChatSkeletonScheduler();

function getCanvas2dContext(
  canvas: HTMLCanvasElement
): CanvasRenderingContext2D | null {
  if (typeof navigator !== "undefined" && /jsdom/i.test(navigator.userAgent)) {
    return null;
  }
  return canvas.getContext("2d");
}

function readDevicePixelRatio(): number {
  if (typeof window === "undefined") return 1;
  const dpr = window.devicePixelRatio;
  return Number.isFinite(dpr) && dpr > 0 ? Math.min(3, dpr) : 1;
}

function syncCanvasBackingStore(
  canvas: HTMLCanvasElement,
  cssW: number,
  cssH: number,
  dpr: number
): void {
  const targetW = Math.max(1, Math.round(cssW * dpr));
  const targetH = Math.max(1, Math.round(cssH * dpr));
  if (canvas.width !== targetW) canvas.width = targetW;
  if (canvas.height !== targetH) canvas.height = targetH;
}

function computeCoverCrop(
  imgW: number,
  imgH: number,
  boxW: number,
  boxH: number,
  out: SkeletonCrop
): void {
  if (imgW <= 0 || imgH <= 0 || boxW <= 0 || boxH <= 0) {
    out.u0 = 0;
    out.v0 = 0;
    out.u1 = 1;
    out.v1 = 1;
    return;
  }
  const imgAspect = imgW / imgH;
  const boxAspect = boxW / boxH;
  if (Math.abs(imgAspect - boxAspect) < 0.005) {
    out.u0 = 0;
    out.v0 = 0;
    out.u1 = 1;
    out.v1 = 1;
    return;
  }
  if (imgAspect > boxAspect) {
    const visibleU = boxAspect / imgAspect;
    const u0 = (1 - visibleU) * 0.5;
    out.u0 = u0;
    out.v0 = 0;
    out.u1 = 1 - u0;
    out.v1 = 1;
  } else {
    const visibleV = imgAspect / boxAspect;
    const v0 = (1 - visibleV) * 0.5;
    out.u0 = 0;
    out.v0 = v0;
    out.u1 = 1;
    out.v1 = 1 - v0;
  }
}

export interface ChatImageGeneratingCardProps {
  /** Deterministic seed identity for the normal-map wave phase. */
  nodeId: string;
  /** False when the conversation surface is retained but not visible. */
  surfaceActive?: boolean | undefined;
  /** Fill the positioned parent card (`inset: 0`) for seamless loading-slot handoff. */
  fill?: boolean | undefined;
}

/**
 * Live `320×240` (`4:3`, `12px` radius, `0.5px` hairline border) GPU skeleton
 * card rendered right under the Chat activity line while `image.generate` runs,
 * or filling an attachment loading slot (`fill: true`) until its image blob loads.
 */
export const ChatImageGeneratingCard = memo(function ChatImageGeneratingCard({
  nodeId,
  surfaceActive = true,
  fill = false,
}: ChatImageGeneratingCardProps) {
  const isDark = useCommaUiThemeName() === "Dark mode";
  const containerRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const sizeRef = useRef({ w: DEFAULT_SKELETON_W, h: DEFAULT_SKELETON_H });
  const inViewportRef = useRef(true);
  const surfaceActiveRef = useRef(surfaceActive);
  surfaceActiveRef.current = surfaceActive;
  const isDarkRef = useRef(isDark);
  isDarkRef.current = isDark;
  const nodeIdRef = useRef(nodeId);
  nodeIdRef.current = nodeId;

  const drawParamsRef = useRef<SkeletonDrawParams>({
    nodeId,
    nowMs: 0,
    x: 0,
    y: 0,
    w: DEFAULT_SKELETON_W,
    h: DEFAULT_SKELETON_H,
    dpr: 1,
    mode: 0,
    revealP: 0,
    reducedMotion: false,
    image: null,
    imageWidth: 0,
    imageHeight: 0,
    crop: { u0: 0, v0: 0, u1: 1, v1: 1 },
  });

  useEffect(() => {
    chatSkeletonScheduler.requestRedraw();
  }, [isDark, surfaceActive, nodeId]);

  useLayoutEffect(() => {
    const container = containerRef.current;
    const canvas = canvasRef.current;
    if (!container || !canvas) return;

    const measure = () => {
      const rect = container.getBoundingClientRect();
      const w = rect.width > 0 ? rect.width : DEFAULT_SKELETON_W;
      const h = rect.height > 0 ? rect.height : DEFAULT_SKELETON_H;
      if (sizeRef.current.w !== w || sizeRef.current.h !== h) {
        sizeRef.current = { w, h };
      }
      syncCanvasBackingStore(canvas, w, h, readDevicePixelRatio());
    };
    measure();

    let resizeObserver: ResizeObserver | null = null;
    if (typeof ResizeObserver !== "undefined") {
      resizeObserver = new ResizeObserver(() => {
        measure();
        chatSkeletonScheduler.requestRedraw();
      });
      resizeObserver.observe(container);
    }

    let intersectionObserver: IntersectionObserver | null = null;
    if (typeof IntersectionObserver !== "undefined") {
      intersectionObserver = new IntersectionObserver((entries) => {
        const entry = entries[entries.length - 1];
        if (!entry) return;
        const visible = entry.isIntersecting;
        if (inViewportRef.current !== visible) {
          inViewportRef.current = visible;
          chatSkeletonScheduler.requestRedraw();
        }
      });
      intersectionObserver.observe(container);
    }

    const unregister = chatSkeletonScheduler.register({
      isAnimated: () =>
        surfaceActiveRef.current && inViewportRef.current && !isReducedMotionEnabled(),
      isDark: () => isDarkRef.current,
      draw: (shader, nowMs) => {
        const currentCanvas = canvasRef.current;
        if (!currentCanvas) return;
        const ctx = getCanvas2dContext(currentCanvas);
        if (!ctx) return;
        const dpr = readDevicePixelRatio();
        const { w, h } = sizeRef.current;
        syncCanvasBackingStore(currentCanvas, w, h, dpr);
        ctx.save();
        ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
        const p = drawParamsRef.current;
        p.nodeId = nodeIdRef.current;
        p.nowMs = nowMs;
        p.x = 0;
        p.y = 0;
        p.w = w;
        p.h = h;
        p.dpr = dpr;
        p.mode = 0;
        p.revealP = 0;
        p.reducedMotion = isReducedMotionEnabled();
        p.image = null;
        p.imageWidth = 0;
        p.imageHeight = 0;
        shader.draw(ctx, p);
        ctx.restore();
      },
    });

    return () => {
      unregister();
      resizeObserver?.disconnect();
      intersectionObserver?.disconnect();
    };
  }, []);

  return (
    <div
      aria-busy="true"
      className={
        fill
          ? "comma-chat-image-generating-card comma-chat-image-generating-card--fill"
          : "comma-chat-image-generating-card"
      }
      data-fill={fill ? "true" : undefined}
      data-testid="chat-image-generating-card"
      ref={containerRef}
    >
      <canvas
        aria-hidden="true"
        className="comma-chat-image-generating-card-canvas"
        data-testid="chat-image-generating-canvas"
        ref={canvasRef}
      />
    </div>
  );
});

export interface ChatImageRevealOverlayProps {
  /** Stable identifier for the revealing image card (also shader seed). */
  nodeId: string;
  /** Called once the 1150ms refraction reveal finishes (or immediately under reduced motion). */
  onComplete: () => void;
}

/**
 * One-shot 1150ms refraction reveal overlay (`mode: 1, revealP: 0 -> 1`) drawn
 * over a newly arrived generated image card. Unmounts its `<canvas>` completely
 * upon reaching `revealP >= 1` so idle frame loop is 0 (`idle_2s == 0`).
 */
export const ChatImageRevealOverlay = memo(function ChatImageRevealOverlay({
  nodeId,
  onComplete,
}: ChatImageRevealOverlayProps) {
  const isDark = useCommaUiThemeName() === "Dark mode";
  const [done, setDone] = useState(() => isReducedMotionEnabled());
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const isDarkRef = useRef(isDark);
  isDarkRef.current = isDark;
  const onCompleteRef = useRef(onComplete);
  onCompleteRef.current = onComplete;
  const completedRef = useRef(false);

  const drawParamsRef = useRef<SkeletonDrawParams>({
    nodeId,
    nowMs: 0,
    x: 0,
    y: 0,
    w: DEFAULT_SKELETON_W,
    h: DEFAULT_SKELETON_H,
    dpr: 1,
    mode: 0,
    revealP: 0,
    reducedMotion: false,
    image: null,
    imageWidth: 0,
    imageHeight: 0,
    crop: { u0: 0, v0: 0, u1: 1, v1: 1 },
  });

  useEffect(() => {
    if (done && !completedRef.current) {
      completedRef.current = true;
      onCompleteRef.current();
    }
  }, [done]);

  useLayoutEffect(() => {
    if (done) return;
    if (isReducedMotionEnabled()) {
      setDone(true);
      return;
    }
    const canvas = canvasRef.current;
    if (!canvas) return;
    const parent = canvas.parentElement;
    if (!parent) return;

    const sizeRef = { w: DEFAULT_SKELETON_W, h: DEFAULT_SKELETON_H };
    const measure = () => {
      const rect = parent.getBoundingClientRect();
      const w = rect.width > 0 ? rect.width : DEFAULT_SKELETON_W;
      const h = rect.height > 0 ? rect.height : DEFAULT_SKELETON_H;
      sizeRef.w = w;
      sizeRef.h = h;
      syncCanvasBackingStore(canvas, w, h, readDevicePixelRatio());
    };
    measure();

    let resizeObserver: ResizeObserver | null = null;
    if (typeof ResizeObserver !== "undefined") {
      resizeObserver = new ResizeObserver(() => {
        measure();
        chatSkeletonScheduler.requestRedraw();
      });
      resizeObserver.observe(parent);
    }

    const imgEl = parent.querySelector<HTMLImageElement>(
      "img.chat-panel-image-group-card-content"
    );
    let readyImage: HTMLImageElement | null = null;
    let revealStartMs: number | null = null;

    const finishReveal = () => {
      if (completedRef.current) return;
      completedRef.current = true;
      setDone(true);
      onCompleteRef.current();
    };

    const startRevealIfReady = (
      img: HTMLImageElement | null,
      fromLoadEvent = false
    ) => {
      if (!img) return;
      if (fromLoadEvent || (img.complete && img.naturalWidth > 0)) {
        readyImage = img;
        if (revealStartMs === null) {
          revealStartMs = uiClock.monotonic();
        }
        measure();
        chatSkeletonScheduler.requestRedraw();
      }
    };

    if (!imgEl) {
      finishReveal();
      return () => {
        resizeObserver?.disconnect();
      };
    }

    startRevealIfReady(imgEl, false);

    const handleLoad = () => {
      startRevealIfReady(imgEl, true);
    };
    const handleError = () => {
      finishReveal();
    };
    if (!readyImage) {
      imgEl.addEventListener("load", handleLoad, { once: true });
      imgEl.addEventListener("error", handleError, { once: true });
    }

    const unregister = chatSkeletonScheduler.register({
      isAnimated: () => !completedRef.current,
      isDark: () => isDarkRef.current,
      draw: (shader, nowMs) => {
        if (completedRef.current) return;
        const currentCanvas = canvasRef.current;
        if (!currentCanvas) return;

        // Check in case the image decoded synchronously before load fired.
        if (!readyImage && imgEl.complete && imgEl.naturalWidth > 0) {
          readyImage = imgEl;
          revealStartMs = nowMs;
          measure();
        }

        if (readyImage && revealStartMs !== null) {
          const revealP = Math.min(
            1,
            Math.max(0, (nowMs - revealStartMs) / REVEAL_ANIM_DURATION_MS)
          );
          if (revealP >= 1) {
            unregister();
            finishReveal();
            return;
          }
          const ctx = getCanvas2dContext(currentCanvas);
          if (!ctx) return;

          const dpr = readDevicePixelRatio();
          const { w, h } = sizeRef;
          syncCanvasBackingStore(currentCanvas, w, h, dpr);

          const p = drawParamsRef.current;
          p.nodeId = nodeId;
          p.nowMs = nowMs;
          p.x = 0;
          p.y = 0;
          p.w = w;
          p.h = h;
          p.dpr = dpr;
          p.reducedMotion = false;
          p.mode = 1;
          p.revealP = revealP;
          p.image = readyImage;
          p.imageWidth = readyImage.naturalWidth || w;
          p.imageHeight = readyImage.naturalHeight || h;
          computeCoverCrop(p.imageWidth, p.imageHeight, w, h, p.crop);

          ctx.save();
          ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
          shader.draw(ctx, p);
          ctx.restore();
          return;
        }

        const ctx = getCanvas2dContext(currentCanvas);
        if (!ctx) return;

        const dpr = readDevicePixelRatio();
        const { w, h } = sizeRef;
        syncCanvasBackingStore(currentCanvas, w, h, dpr);

        const p = drawParamsRef.current;
        p.nodeId = nodeId;
        p.nowMs = nowMs;
        p.x = 0;
        p.y = 0;
        p.w = w;
        p.h = h;
        p.dpr = dpr;
        p.reducedMotion = false;
        p.mode = 0;
        p.revealP = 0;
        p.image = null;
        p.imageWidth = 0;
        p.imageHeight = 0;

        ctx.save();
        ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
        shader.draw(ctx, p);
        ctx.restore();
      },
    });

    return () => {
      unregister();
      resizeObserver?.disconnect();
      if (imgEl) {
        imgEl.removeEventListener("load", handleLoad);
        imgEl.removeEventListener("error", handleError);
      }
    };
  }, [done, nodeId]);

  if (done) return null;

  return (
    <canvas
      aria-hidden="true"
      className="comma-chat-image-reveal-canvas"
      data-testid="chat-image-reveal-canvas"
      ref={canvasRef}
    />
  );
});
