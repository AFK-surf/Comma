import type { PointToAskView } from "@comma/native-bridge";
import { afterEach, describe, expect, it, vi } from "vitest";
import { canStartPointToAskDictation } from "../PointToAskWindow";
import { DictationController } from "../chat/composer/dictationController";

function panelView(overrides: Partial<PointToAskView> = {}): PointToAskView {
  return {
    selection: 1,
    mode: "panel",
    originX: 0,
    originY: 0,
    appName: "Safari",
    summary: "Submit button",
    protectedTarget: false,
    status: "ready",
    draftText: "",
    messages: [],
    ...overrides,
  };
}

describe("PointToAskWindow dictation preflight with DictationController", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("blocks getUserMedia, fetchTicket, and batch transcription in bridgeOwned mode for both WebSocket and no-WebSocket paths", async () => {
    for (const hasWebSocket of [true, false]) {
      const getUserMedia = vi.fn(async () => {
        throw new Error("should not be called");
      });
      vi.stubGlobal("navigator", {
        mediaDevices: { getUserMedia },
      });
      if (!hasWebSocket) {
        vi.stubGlobal("WebSocket", undefined);
      }

      const fetchTicket = vi.fn(
        () => new Promise<{ ticket: string; url: string } | null>(() => undefined)
      );
      const transcribeBatch = vi.fn(async () => "never");
      const onError = vi.fn();
      const onInsert = vi.fn();
      const view = panelView({ bridgeOwned: true });

      const controller = new DictationController({
        beforeStart: () =>
          canStartPointToAskDictation(view) &&
          typeof navigator?.mediaDevices?.getUserMedia === "function",
        fetchTicket,
        transcribeBatch,
        onError,
        onInsert,
        readCaret: () => undefined,
      });

      controller.start();
      await Promise.resolve();

      expect(getUserMedia).not.toHaveBeenCalled();
      expect(fetchTicket).not.toHaveBeenCalled();
      expect(transcribeBatch).not.toHaveBeenCalled();
      expect(onError).not.toHaveBeenCalled();
      expect(controller.getSnapshot().phase).toBe("idle");
      controller.cancel();
    }
  });

  it("allows manual panel dictation to reach getUserMedia when bridgeOwned is unset", async () => {
    const getUserMedia = vi.fn(() => new Promise<MediaStream>(() => undefined));
    vi.stubGlobal("navigator", {
      mediaDevices: { getUserMedia },
    });

    const fetchTicket = vi.fn(async () => null);
    const view = panelView();

    const controller = new DictationController({
      beforeStart: () =>
        canStartPointToAskDictation(view) &&
        typeof navigator?.mediaDevices?.getUserMedia === "function",
      fetchTicket,
      transcribeBatch: vi.fn(async () => ""),
      onError: vi.fn(),
      onInsert: vi.fn(),
      readCaret: () => undefined,
    });

    controller.start();
    await Promise.resolve();

    expect(getUserMedia).toHaveBeenCalledTimes(1);
    expect(controller.getSnapshot().phase).toBe("recording");
    controller.cancel();
  });
});
