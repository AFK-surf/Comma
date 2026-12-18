import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { ManualMainClock } from "../test-clock";
import {
  clampMainWindowSize,
  loadMainWindowSize,
  MAIN_WINDOW_SIZE_FILE_NAME,
  trackMainWindowSize,
  type MainWindowSizeEvent,
  type MainWindowSizeLike,
} from "../main-window-size";
import { DEFAULT_MAIN_WINDOW_SIZE } from "../window-options";

function fakeWindow({
  bounds = { width: 1440, height: 1024 },
  normalBounds,
  maximized = false,
  minimized = false,
  fullScreen = false,
  simpleFullScreen = false,
}: {
  bounds?: { width: number; height: number };
  normalBounds?: { width: number; height: number };
  maximized?: boolean;
  minimized?: boolean;
  fullScreen?: boolean;
  simpleFullScreen?: boolean;
} = {}) {
  const listeners = new Map<MainWindowSizeEvent, Array<() => void>>();
  const state = {
    bounds,
    normalBounds: normalBounds ?? bounds,
    destroyed: false,
    maximized,
    minimized,
    fullScreen,
    simpleFullScreen,
  };
  const window: MainWindowSizeLike = {
    getBounds: () => ({ ...state.bounds }),
    getNormalBounds: () => ({ ...state.normalBounds }),
    isDestroyed: () => state.destroyed,
    isFullScreen: () => state.fullScreen,
    isMaximized: () => state.maximized,
    isMinimized: () => state.minimized,
    isSimpleFullScreen: () => state.simpleFullScreen,
    on: (event, listener) => {
      listeners.set(event, [...(listeners.get(event) ?? []), listener]);
    },
    off: (event, listener) => {
      listeners.set(
        event,
        (listeners.get(event) ?? []).filter((entry) => entry !== listener)
      );
    },
  };
  const emit = (event: MainWindowSizeEvent) => {
    for (const listener of listeners.get(event) ?? []) listener();
  };
  const listenerCount = () =>
    Array.from(listeners.values()).reduce((sum, list) => sum + list.length, 0);
  return { emit, listenerCount, state, window };
}

describe("main-window-size", () => {
  let tempDir: string;
  let filePath: string;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "comma-main-window-size-"));
    filePath = join(tempDir, MAIN_WINDOW_SIZE_FILE_NAME);
  });

  afterEach(() => {
    rmSync(tempDir, { force: true, recursive: true });
  });

  it("returns undefined when no file exists or the file is corrupt", () => {
    expect(loadMainWindowSize(filePath)).toBeUndefined();

    writeFileSync(filePath, "{not-json", "utf8");
    expect(loadMainWindowSize(filePath)).toBeUndefined();

    writeFileSync(filePath, JSON.stringify({ width: -10, height: 800 }), "utf8");
    expect(loadMainWindowSize(filePath)).toBeUndefined();
  });

  it("clamps restored dimensions to minimum size and display work area", () => {
    expect(clampMainWindowSize({ width: 320, height: 400 })).toEqual({
      width: 500,
      height: 640,
    });
    expect(
      clampMainWindowSize({ width: 2200, height: 1400 }, { width: 1512, height: 944 })
    ).toEqual({
      width: 1512,
      height: 944,
    });

    writeFileSync(
      filePath,
      JSON.stringify({ width: 2400, height: 1500, maximized: false }),
      "utf8"
    );
    expect(loadMainWindowSize(filePath, { width: 1440, height: 900 })).toEqual({
      width: 1440,
      height: 900,
    });
  });

  it("synchronously persists the resized size on window close and restores it next launch", () => {
    const clock = new ManualMainClock();
    const { emit, state, window } = fakeWindow({
      bounds: { width: 1440, height: 1024 },
    });
    trackMainWindowSize(window, { clock, filePath });

    state.bounds = { width: 1120, height: 780 };
    state.normalBounds = { width: 1120, height: 780 };
    emit("resize");
    emit("close");

    expect(loadMainWindowSize(filePath)).toEqual({ width: 1120, height: 780 });
  });

  it("flushes synchronously on quit before debounce fires", () => {
    const clock = new ManualMainClock();
    const { emit, state, window } = fakeWindow({
      bounds: { width: 1440, height: 1024 },
    });
    const tracker = trackMainWindowSize(window, { clock, filePath });

    state.bounds = { width: 980, height: 720 };
    state.normalBounds = { width: 980, height: 720 };
    emit("resize");
    tracker.flush();

    expect(loadMainWindowSize(filePath)).toEqual({ width: 980, height: 720 });
  });

  it("persists debounced resize updates so an abrupt kill still keeps the last size", async () => {
    const clock = new ManualMainClock();
    const { emit, state, window } = fakeWindow({
      bounds: { width: 1440, height: 1024 },
    });
    trackMainWindowSize(window, { clock, debounceMs: 250, filePath });

    state.bounds = { width: 1200, height: 840 };
    state.normalBounds = { width: 1200, height: 840 };
    emit("resize");
    await clock.advanceTo(clock.now() + 200);
    expect(loadMainWindowSize(filePath)).toBeUndefined();

    await clock.advanceTo(clock.now() + 50);
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1200, height: 840 });
  });

  it("reads normal bounds so transitional maximize/zoom resizes never clobber the normal size", () => {
    const clock = new ManualMainClock();
    const { emit, state, window } = fakeWindow({
      bounds: { width: 1100, height: 760 },
      normalBounds: { width: 1100, height: 760 },
    });
    trackMainWindowSize(window, { clock, filePath });

    // Transitional zoom/maximize resize changes getBounds() while getNormalBounds() stays at normal size.
    state.bounds = { width: 1680, height: 1000 };
    emit("resized");
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1100, height: 760 });
  });

  it("does not overwrite normal size when minimized or full-screen", () => {
    const clock = new ManualMainClock();
    const { emit, state, window } = fakeWindow({
      bounds: { width: 1180, height: 820 },
    });
    const tracker = trackMainWindowSize(window, { clock, filePath });
    tracker.flush();
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1180, height: 820 });

    state.fullScreen = true;
    state.bounds = { width: 1728, height: 1117 };
    emit("close");
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1180, height: 820 });

    state.fullScreen = false;
    state.minimized = true;
    state.bounds = { width: 160, height: 28 };
    tracker.flush();
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1180, height: 820 });
  });

  it("persists maximized and unmaximized transitions via window events", () => {
    const clock = new ManualMainClock();
    const { emit, state, window } = fakeWindow({
      bounds: { width: 1100, height: 760 },
      normalBounds: { width: 1100, height: 760 },
    });
    trackMainWindowSize(window, { clock, filePath });

    state.maximized = true;
    state.bounds = { width: 1920, height: 1040 };
    emit("maximize");
    expect(loadMainWindowSize(filePath)).toEqual({
      width: 1100,
      height: 760,
      maximized: true,
    });

    state.maximized = false;
    state.bounds = { width: 1150, height: 790 };
    state.normalBounds = { width: 1150, height: 790 };
    emit("unmaximize");
    expect(JSON.parse(readFileSync(filePath, "utf8"))).toEqual({
      width: 1150,
      height: 790,
    });
  });

  it("keeps a resize that leaves the window at its tracked size off disk", async () => {
    const clock = new ManualMainClock();
    const { emit, state, window } = fakeWindow({
      bounds: { width: 1440, height: 900 },
    });
    trackMainWindowSize(window, { clock, debounceMs: 250, filePath });

    // The system lays the shown window out without changing its size.
    emit("resize");
    expect(clock.nextDue()).toBeUndefined();
    await clock.advanceTo(clock.now() + 300);
    expect(loadMainWindowSize(filePath)).toBeUndefined();

    state.bounds = { width: 1200, height: 840 };
    state.normalBounds = { width: 1200, height: 840 };
    emit("resize");
    await clock.advanceTo(clock.now() + 250);
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1200, height: 840 });

    // Back to what is saved before the debounce ends: nothing is left pending.
    state.bounds = { width: 1000, height: 700 };
    state.normalBounds = { width: 1000, height: 700 };
    emit("resize");
    state.bounds = { width: 1200, height: 840 };
    state.normalBounds = { width: 1200, height: 840 };
    emit("resize");
    expect(clock.nextDue()).toBeUndefined();
  });

  it("still saves the tracked size on close and on an explicit flush", () => {
    const clock = new ManualMainClock();
    const { emit, window } = fakeWindow({
      bounds: { width: 1440, height: 900 },
    });
    const tracker = trackMainWindowSize(window, { clock, filePath });

    emit("resize");
    tracker.flush();
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1440, height: 900 });

    rmSync(filePath);
    const closing = fakeWindow({ bounds: { width: 1440, height: 900 } });
    trackMainWindowSize(closing.window, { clock, filePath });
    closing.emit("resize");
    closing.emit("close");
    expect(loadMainWindowSize(filePath)).toEqual({ width: 1440, height: 900 });
  });

  it("fits the default size into a smaller display work area", () => {
    expect(
      clampMainWindowSize(DEFAULT_MAIN_WINDOW_SIZE, { width: 1512, height: 944 })
    ).toEqual({ width: 1440, height: 944 });
    expect(
      clampMainWindowSize(DEFAULT_MAIN_WINDOW_SIZE, { width: 1280, height: 1415 })
    ).toEqual({ width: 1280, height: 1024 });
  });

  it("detaches listeners and does not write after dispose", () => {
    const clock = new ManualMainClock();
    const { emit, listenerCount, state, window } = fakeWindow({
      bounds: { width: 1000, height: 700 },
    });
    const tracker = trackMainWindowSize(window, { clock, filePath });
    expect(listenerCount()).toBeGreaterThan(0);

    tracker.dispose();
    expect(listenerCount()).toBe(0);

    state.bounds = { width: 900, height: 680 };
    state.normalBounds = { width: 900, height: 680 };
    emit("resize");
    emit("close");
    tracker.flush();

    expect(loadMainWindowSize(filePath)).toBeUndefined();
  });
});
