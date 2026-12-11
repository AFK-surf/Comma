// Shared stand-ins for lane F's tests: a sensor focus builder and Main's manual clock (it starts at
// `TEST_CLOCK_START` and moves only when a test moves it).
import { ManualMainClock } from "../../test-clock";
import type { SensorFocus } from "../sensor-protocol";

export const HOME = "/Users/ada";

export function testClock() {
  return new ManualMainClock();
}

export function focus(
  text: string,
  overrides: {
    bundleId?: string;
    appName?: string;
    pid?: number;
    windowId?: number | null;
    title?: string;
    role?: string;
    subrole?: string | null;
    editable?: boolean;
    markedTextLength?: number | null;
    cjk?: boolean;
    fullscreen?: boolean;
    veto?: SensorFocus["veto"];
    frame?: { x: number; y: number; width: number; height: number } | null;
    requestId?: string;
    pageOrigin?: string | null;
    documentPath?: string | null;
    focusChangeEpoch?: number;
    elementHash?: number | null;
    textBounds?: { x: number; y: number; width: number; height: number } | null;
  } = {}
): SensorFocus {
  const veto = overrides.veto ?? null;
  return {
    type: "focus",
    ...(overrides.requestId ? { requestId: overrides.requestId } : {}),
    seq: 1,
    app: {
      bundleId: overrides.bundleId ?? "com.tinyspeck.slackmacgap",
      name: overrides.appName ?? "Slack",
      pid: overrides.pid ?? 501,
    },
    window: {
      windowId: overrides.windowId === undefined ? 42 : overrides.windowId,
      title: overrides.title ?? "Grace Hopper (DM) - Slack",
      frame: { x: 0, y: 0, width: 1200, height: 800 },
      documentPath: overrides.documentPath ?? null,
      pageOrigin: veto ? null : (overrides.pageOrigin ?? null),
      fullscreen: overrides.fullscreen ?? false,
    },
    element: {
      role: overrides.role ?? "AXTextArea",
      subrole: overrides.subrole ?? null,
      editable: overrides.editable ?? true,
      value: veto ? null : text,
      frame:
        overrides.frame === undefined
          ? { x: 300, y: 700, width: 800, height: 40 }
          : overrides.frame,
      markedTextLength:
        overrides.markedTextLength === undefined ? 0 : overrides.markedTextLength,
      ...(overrides.textBounds === undefined
        ? {}
        : { textBounds: overrides.textBounds }),
    },
    cjkInputSource: overrides.cjk ?? false,
    focusChangeEpoch: overrides.focusChangeEpoch ?? 1,
    elementHash: overrides.elementHash === undefined ? 7001 : overrides.elementHash,
    veto,
  };
}
