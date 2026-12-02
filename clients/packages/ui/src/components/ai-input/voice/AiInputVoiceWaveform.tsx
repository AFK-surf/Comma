/* oxlint-disable jsx-a11y/prefer-tag-over-role -- Canvas waveform is a named graphic, not a raster image. */
import { useEffect, useRef } from "react";
import { uiClock, type CancelUiTimer } from "../../../clock";
import { isReducedMotionEnabled, subscribeToReducedMotion } from "../../../tokens";
import { cx } from "../../utils";
import {
  AI_INPUT_VOICE_WAVEFORM_BAR_GAP,
  AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH,
  AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX,
  AI_INPUT_VOICE_WAVEFORM_RESTING_OPACITY,
  AI_INPUT_VOICE_WAVEFORM_STEP_MS,
  DictationStrip,
  voiceWaveformEdgeMaskImage,
} from "./voiceRecording";

const BAR_STEP = AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH + AI_INPUT_VOICE_WAVEFORM_BAR_GAP;
const MIN_CANVAS_WIDTH_PX = Math.ceil(BAR_STEP * 2);
const CENTER_Y = AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX / 2;
const DOT_HALF_SPAN = 0.01;

const readActiveColor = (element: HTMLElement) => {
  const styles = getComputedStyle(element);
  return styles.getPropertyValue("--color-fg-primary").trim() || "#1a1b1e";
};

const ensureCanvasResolution = (
  canvas: HTMLCanvasElement,
  context: CanvasRenderingContext2D,
  cssWidth: number
) => {
  const devicePixelRatio = window.devicePixelRatio || 1;
  const width = Math.max(1, Math.round(cssWidth * devicePixelRatio));
  const height = Math.round(AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX * devicePixelRatio);
  if (canvas.width !== width || canvas.height !== height) {
    canvas.width = width;
    canvas.height = height;
    canvas.style.width = `${cssWidth}px`;
    canvas.style.height = `${AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX}px`;
  }
  context.setTransform(devicePixelRatio, 0, 0, devicePixelRatio, 0, 0);
};

const paintStrip = (
  context: CanvasRenderingContext2D,
  strip: DictationStrip,
  activeColor: string,
  reducedMotion: boolean,
  cssWidth: number
) => {
  context.clearRect(0, 0, cssWidth, AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX);
  context.lineWidth = AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH;
  context.lineCap = "round";
  context.strokeStyle = activeColor;

  // With reduced motion on, the strip steps a bar at a time and bars arrive at
  // their full height (matching Android DictationWaveformView).
  const offset = reducedMotion ? strip.entered : strip.travelled;
  const originX = cssWidth - offset * BAR_STEP;
  const first = Math.floor((-originX - BAR_STEP) / BAR_STEP);
  const restingEnd = Math.min(0, strip.entered);

  // Pass 1: faint resting dots left of the first entered bar (opacity 0.4).
  if (first < restingEnd) {
    context.globalAlpha = AI_INPUT_VOICE_WAVEFORM_RESTING_OPACITY;
    context.beginPath();
    for (let index = first; index < restingEnd; index += 1) {
      const x = originX + index * BAR_STEP + AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH / 2;
      if (x < -BAR_STEP || x > cssWidth + BAR_STEP) continue;
      context.moveTo(x, CENTER_Y - DOT_HALF_SPAN);
      context.lineTo(x, CENTER_Y + DOT_HALF_SPAN);
    }
    context.stroke();
  }

  // Pass 2: opaque entered bars (including silent bars) pushing resting dots left.
  const enteredStart = Math.max(0, first);
  if (enteredStart < strip.entered) {
    context.globalAlpha = 1;
    context.beginPath();
    for (let index = enteredStart; index < strip.entered; index += 1) {
      const x = originX + index * BAR_STEP + AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH / 2;
      if (x < -BAR_STEP || x > cssWidth + BAR_STEP) continue;
      const fullHeight =
        AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH +
        strip.height(index) *
          (AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX - AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH);
      const tall = reducedMotion
        ? fullHeight
        : AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH +
          (fullHeight - AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH) * strip.growth(index);
      const halfSpan = Math.max(
        DOT_HALF_SPAN,
        (tall - AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH) / 2
      );
      context.moveTo(x, CENTER_Y - halfSpan);
      context.lineTo(x, CENTER_Y + halfSpan);
    }
    context.stroke();
  }

  context.globalAlpha = 1;
};

export const AiInputVoiceWaveform = ({
  className,
  label,
  level,
  paused = false,
}: {
  className?: string;
  label: string;
  /**
   * Measured 0..1 capture level. Omitted where no capture backs the strip —
   * Storybook, tests without mic capture — and the simulated envelope stands in.
   */
  level?: number;
  /** True while audio capture is initializing: paints only static resting dots. */
  paused?: boolean;
}) => {
  const viewportRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  // The paint loop runs outside React, so the newest level reaches it through
  // a ref instead of tearing down the animation on every meter update.
  const levelRef = useRef(level);

  useEffect(() => {
    levelRef.current = level;
  }, [level]);

  useEffect(() => {
    const viewport = viewportRef.current;
    const canvas = canvasRef.current;
    const context = canvas?.getContext("2d");
    if (!viewport || !canvas || !context) return;

    let cssWidth = Math.max(MIN_CANVAS_WIDTH_PX, Math.round(viewport.clientWidth));
    const strip = new DictationStrip();
    strip.reset(uiClock.monotonic());
    let cancelScheduled: CancelUiTimer | null = null;
    let reducedMotion = isReducedMotionEnabled();

    const paintStatic = () => {
      const activeColor = readActiveColor(canvas);
      ensureCanvasResolution(canvas, context, cssWidth);
      paintStrip(context, strip, activeColor, reducedMotion, cssWidth);
    };

    const scheduleNext = () => {
      if (paused) return;
      cancelScheduled?.();
      cancelScheduled = reducedMotion
        ? uiClock.after(AI_INPUT_VOICE_WAVEFORM_STEP_MS, () => {
            cancelScheduled = null;
            tick(uiClock.monotonic());
          })
        : uiClock.frame(tick);
    };

    const tick = (timestamp: number) => {
      cancelScheduled = null;
      const activeColor = readActiveColor(canvas);
      ensureCanvasResolution(canvas, context, cssWidth);
      strip.advance(timestamp, levelRef.current);
      paintStrip(context, strip, activeColor, reducedMotion, cssWidth);
      scheduleNext();
    };

    const syncWidth = (nextWidth: number) => {
      const measured = Math.max(MIN_CANVAS_WIDTH_PX, Math.round(nextWidth));
      if (measured === cssWidth) return;
      cssWidth = measured;
      if (paused) paintStatic();
    };

    syncWidth(viewport.clientWidth);
    if (paused) {
      paintStatic();
    } else {
      scheduleNext();
    }

    const resizeObserver =
      typeof ResizeObserver === "undefined"
        ? null
        : new ResizeObserver((entries) => {
            const nextWidth = entries[0]?.contentRect.width;
            if (nextWidth != null) syncWidth(nextWidth);
          });
    resizeObserver?.observe(viewport);

    const unsubscribeReducedMotion = subscribeToReducedMotion(() => {
      reducedMotion = isReducedMotionEnabled();
      strip.reset(uiClock.monotonic());
      if (paused) paintStatic();
      else scheduleNext();
    });

    return () => {
      cancelScheduled?.();
      cancelScheduled = null;
      resizeObserver?.disconnect();
      unsubscribeReducedMotion();
    };
  }, [paused]);

  return (
    <div
      aria-label={label}
      className={cx("relative min-w-0 flex-1 overflow-hidden", className)}
      data-slot="ai-input-voice-waveform"
      ref={viewportRef}
      role="img"
      style={{
        height: AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX,
        maskImage: voiceWaveformEdgeMaskImage,
        WebkitMaskImage: voiceWaveformEdgeMaskImage,
      }}
    >
      <canvas
        aria-hidden
        className="absolute inset-y-0 right-0 block"
        ref={canvasRef}
      />
    </div>
  );
};
