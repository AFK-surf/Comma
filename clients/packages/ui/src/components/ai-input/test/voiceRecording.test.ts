import { describe, expect, it } from "vitest";
import {
  AI_INPUT_VOICE_WAVEFORM_BAR_ENTER_MS,
  AI_INPUT_VOICE_WAVEFORM_BAR_GAP,
  AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH,
  AI_INPUT_VOICE_WAVEFORM_EDGE_FADE_PX,
  AI_INPUT_VOICE_WAVEFORM_RESTING_OPACITY,
  AI_INPUT_VOICE_WAVEFORM_STEP_MS,
  DictationStrip,
  createVoiceWaveformEdgeMaskImage,
  formatVoiceDuration,
  voiceWaveformBarCountForWidth,
} from "../voice/voiceRecording";

describe("voice recording helpers", () => {
  it("formats elapsed time as m:ss", () => {
    expect(formatVoiceDuration(0)).toBe("0:00");
    expect(formatVoiceDuration(5.9)).toBe("0:05");
    expect(formatVoiceDuration(65)).toBe("1:05");
  });

  // Old behavior: bar width 2px, step 5px (80ms), 220ms cubic-bezier growth.
  // New behavior: matches iOS DictationWaveformRenderer and Android DictationStrip
  // (2.5px bar, 5.5px step, 110ms interval = 50px/s, 700ms smoothstep growth, 0.4 resting opacity).
  it("matches iOS and Android waveform geometry and timing constants", () => {
    expect(AI_INPUT_VOICE_WAVEFORM_BAR_WIDTH).toBe(2.5);
    expect(AI_INPUT_VOICE_WAVEFORM_BAR_GAP).toBe(3);
    expect(AI_INPUT_VOICE_WAVEFORM_STEP_MS).toBe(110);
    expect(AI_INPUT_VOICE_WAVEFORM_BAR_ENTER_MS).toBe(700);
    expect(AI_INPUT_VOICE_WAVEFORM_RESTING_OPACITY).toBe(0.4);
  });

  it("accumulates peak audio level between 110ms bar entries and smoothstep-grows over 700ms", () => {
    const strip = new DictationStrip();
    strip.reset(0);
    strip.advance(30, 0.2);
    strip.advance(60, 0.85);
    strip.advance(90, 0.1);
    expect(strip.entered).toBe(0);
    strip.advance(110, 0.15);
    expect(strip.entered).toBe(1);
    expect(strip.height(0)).toBeCloseTo(0.85, 4);
    // At entry instant (t=110ms), growth is 0; step smoothly in 50ms frames to +350ms (0.5) and +700ms (1.0).
    expect(strip.growth(0)).toBe(0);
    for (let t = 160; t <= 110 + 350; t += 50) strip.advance(t, 0);
    expect(strip.growth(0)).toBeCloseTo(0.5, 4);
    for (let t = 110 + 400; t <= 110 + 700; t += 50) strip.advance(t, 0);
    expect(strip.growth(0)).toBe(1);
  });

  it("clamps main-thread frame stalls (>100ms) during measured capture instead of jumping ahead", () => {
    const strip = new DictationStrip();
    strip.reset(0);
    strip.advance(16, 0.5);
    // A 500ms stall resumes smoothly (+16ms) rather than emitting 4 bars at once.
    strip.advance(516, 0.5);
    expect(strip.entered).toBe(0);
    expect(strip.travelled).toBeCloseTo(32 / 110, 3);
  });

  it("fits at least one bar into a narrow waveform", () => {
    expect(voiceWaveformBarCountForWidth(0)).toBe(1);
    expect(voiceWaveformBarCountForWidth(24)).toBeGreaterThan(1);
  });

  it("fades the waveform edge with an easing opacity mask", () => {
    const mask = createVoiceWaveformEdgeMaskImage();

    expect(mask.startsWith("linear-gradient(to right, ")).toBe(true);
    expect(mask).toContain("rgb(0 0 0 / 0.000) 0px");
    expect(mask).toContain(
      `rgb(0 0 0 / 1.000) ${AI_INPUT_VOICE_WAVEFORM_EDGE_FADE_PX}px`
    );
    expect(mask).toContain("black 100%");
    expect(mask).not.toContain("transparent");
  });
});
