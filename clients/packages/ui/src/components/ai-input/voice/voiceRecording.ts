/** Voice-to-text composer visuals: layout, timing, and the no-capture fallback. */

/** Matches iOS DictationWaveformRenderer.barWidth (2.5pt) and Android BAR_WIDTH_DP. */
export const AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH = 2.5;
/** Matches iOS DictationWaveformRenderer.step (5.5pt = 2.5pt bar + 3pt gap). */
export const AI_INPUT_VOICE_WAVEFORM_BAR_GAP = 3;
/** Matches iOS maxHeight = min(rowHeight - 12, 26) inside the 36px desktop toolbar. */
export const AI_INPUT_VOICE_WAVEFORM_HEIGHT_PX = 24;
/** Resting dots are circular with diameter equal to the bar width. */
export const AI_INPUT_VOICE_WAVEFORM_BASELINE_HEIGHT =
  AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH;
/** Matches iOS DictationWaveformRenderer.interval (0.11s) and Android INTERVAL_MS (110ms): 50px/s. */
export const AI_INPUT_VOICE_WAVEFORM_STEP_MS = 110;
/** Matches iOS DictationWaveformRenderer.grow (0.7s) and Android GROW_MS (700ms). */
export const AI_INPUT_VOICE_WAVEFORM_BAR_ENTER_MS = 700;
/** Matches iOS DictationWaveformRenderer.restingOpacity (0.4) and Android RESTING_ALPHA (102/255). */
export const AI_INPUT_VOICE_WAVEFORM_RESTING_OPACITY = 0.4;
/** Matches iOS/Android frame-stall clamp: a stalled main thread resumes without jumping ahead. */
export const AI_INPUT_VOICE_WAVEFORM_STALL_MS = 100;
export const AI_INPUT_VOICE_WAVEFORM_FRAME_MS = 16;
export const AI_INPUT_VOICE_WAVEFORM_SLOTS = 512;
export const AI_INPUT_VOICE_DURATION_WIDTH_PX = 32;
/** Tab-style left fade next to plus — opacity mask, not a blurred overlay. */
export const AI_INPUT_VOICE_WAVEFORM_EDGE_FADE_PX = 24;
export const AI_INPUT_VOICE_WAVEFORM_EDGE_FADE_STOPS = 8;

const easeInOutCubic = (progress: number) =>
  progress < 0.5
    ? 4 * progress * progress * progress
    : 1 - Math.pow(-2 * progress + 2, 3) / 2;

export const createVoiceWaveformEdgeMaskImage = () => {
  const fadePx = AI_INPUT_VOICE_WAVEFORM_EDGE_FADE_PX;
  const stopCount = AI_INPUT_VOICE_WAVEFORM_EDGE_FADE_STOPS;
  const fadeStops = Array.from({ length: stopCount + 1 }, (_, index) => {
    const progress = index / stopCount;
    const alpha = easeInOutCubic(progress).toFixed(3);
    const offset = Number((fadePx * progress).toFixed(2));
    return `rgb(0 0 0 / ${alpha}) ${offset}px`;
  });

  return `linear-gradient(to right, ${fadeStops.join(", ")}, black ${fadePx}px, black 100%)`;
};

export const voiceWaveformEdgeMaskImage = createVoiceWaveformEdgeMaskImage();

const WAVEFORM_BAR_STEP =
  AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH + AI_INPUT_VOICE_WAVEFORM_BAR_GAP;

export const formatVoiceDuration = (durationSeconds: number) => {
  const totalSeconds = Math.max(0, Math.floor(durationSeconds));
  const minutes = Math.floor(totalSeconds / 60);
  const seconds = totalSeconds % 60;
  return `${minutes}:${seconds.toString().padStart(2, "0")}`;
};

export const voiceWaveformBarCountForWidth = (width: number) =>
  Math.max(
    1,
    Math.floor(
      (Math.max(width, WAVEFORM_BAR_STEP) + AI_INPUT_VOICE_WAVEFORM_BAR_GAP) /
        WAVEFORM_BAR_STEP
    )
  );

/** Speech-shaped envelope used when no measured capture level is supplied. */
export const simulatedVoiceLevel = (nowMs: number) => {
  const t = nowMs / 1000;
  const syllable = Math.max(0, Math.sin(t * 7.4));
  const phrase = 0.35 + 0.65 * (0.5 + 0.5 * Math.sin(t * 2.1));
  return Math.min(1, syllable * phrase * 0.88 + 0.1 * Math.random());
};

const clampUnit = (value: number) => Math.min(1, Math.max(0, value));

/**
 * The waveform's bars and clock, mirroring iOS `DictationWaveformRenderer` and
 * Android `DictationStrip`: a bar enters every 110ms at the trailing edge with
 * the peak level heard since the last one, pushes faint resting dots left at a
 * steady 50px/s, and grows from a dot to its target height over 700ms via
 * smoothstep.
 */
export class DictationStrip {
  private readonly heights = new Float32Array(AI_INPUT_VOICE_WAVEFORM_SLOTS);
  private start = -1;
  private last = 0;
  private now = 0;
  private peak = 0;

  /** Bars that have entered since the strip started. */
  entered = 0;

  /** How many bar steps the strip has travelled left. */
  get travelled(): number {
    return this.start < 0
      ? 0
      : Math.max(0, (this.now - this.start) / AI_INPUT_VOICE_WAVEFORM_STEP_MS);
  }

  reset(originMs?: number): void {
    this.start = originMs === undefined ? -1 : originMs;
    this.last = originMs ?? 0;
    this.now = originMs ?? 0;
    this.entered = 0;
    this.peak = 0;
    this.heights.fill(0);
  }

  /**
   * Advances the strip to `timeMs`. When `measuredLevel` is supplied (live
   * capture), frames accumulate the inter-step peak and clamp stalls >100ms
   * like iOS/Android. When omitted (simulated fallback), each step samples
   * `simulatedVoiceLevel` at its exact step time so any frame rate renders the
   * same bars at the same moment.
   */
  advance(timeMs: number, measuredLevel: number | undefined): void {
    if (this.start < 0) {
      this.start = timeMs;
      this.last = timeMs;
    }
    if (
      measuredLevel !== undefined &&
      timeMs - this.last > AI_INPUT_VOICE_WAVEFORM_STALL_MS
    ) {
      this.start += timeMs - this.last - AI_INPUT_VOICE_WAVEFORM_FRAME_MS;
    }
    this.last = timeMs;
    this.now = timeMs;

    if (measuredLevel !== undefined) {
      this.peak = Math.max(this.peak, clampUnit(measuredLevel));
    }

    const elapsed = this.now - this.start;
    while ((this.entered + 1) * AI_INPUT_VOICE_WAVEFORM_STEP_MS <= elapsed + 1e-6) {
      const stepTime =
        this.start + (this.entered + 1) * AI_INPUT_VOICE_WAVEFORM_STEP_MS;
      const level =
        measuredLevel === undefined
          ? clampUnit(simulatedVoiceLevel(stepTime))
          : Math.min(1, this.peak);
      this.heights[this.entered % AI_INPUT_VOICE_WAVEFORM_SLOTS] = level;
      this.entered += 1;
      this.peak = 0;
    }
  }

  /** Bar `index`'s level, 0..1. */
  height(index: number): number {
    return this.heights[index % AI_INPUT_VOICE_WAVEFORM_SLOTS] ?? 0;
  }

  /** Smoothstep growth progress (0..1) from dot to target height over 700ms. */
  growth(index: number): number {
    const elapsedSinceEnter =
      this.now - this.start - (index + 1) * AI_INPUT_VOICE_WAVEFORM_STEP_MS;
    const age = clampUnit(elapsedSinceEnter / AI_INPUT_VOICE_WAVEFORM_BAR_ENTER_MS);
    return age * age * (3 - 2 * age);
  }
}
