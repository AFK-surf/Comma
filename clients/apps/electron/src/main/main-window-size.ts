import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { realMainClock, type MainClock } from "./clock";
import { MIN_MAIN_WINDOW_SIZE } from "./window-options";

export interface MainWindowSizeState {
  width: number;
  height: number;
  maximized?: boolean;
}

export type MainWindowSizeEvent =
  | "resize"
  | "resized"
  | "maximize"
  | "unmaximize"
  | "close"
  | "closed";

export interface MainWindowSizeLike {
  getBounds(): { width: number; height: number };
  getNormalBounds?(): { width: number; height: number };
  isDestroyed(): boolean;
  isFullScreen(): boolean;
  isMaximized(): boolean;
  isMinimized(): boolean;
  isSimpleFullScreen?(): boolean;
  on(event: MainWindowSizeEvent, listener: () => void): unknown;
  off?(event: MainWindowSizeEvent, listener: () => void): unknown;
  removeListener?(event: MainWindowSizeEvent, listener: () => void): unknown;
}

export const MAIN_WINDOW_SIZE_FILE_NAME = "main-window-size.json";
const RESIZE_SAVE_DEBOUNCE_MS = 250;

function validDimension(value: unknown): number | undefined {
  if (typeof value !== "number" || !Number.isFinite(value)) return undefined;
  const rounded = Math.round(value);
  return rounded > 0 ? rounded : undefined;
}

export function clampMainWindowSize(
  size: { width: number; height: number },
  workAreaSize?: { width: number; height: number } | undefined
): { width: number; height: number } {
  let width = Math.max(MIN_MAIN_WINDOW_SIZE.width, Math.round(size.width));
  let height = Math.max(MIN_MAIN_WINDOW_SIZE.height, Math.round(size.height));
  if (workAreaSize) {
    const maxWidth = validDimension(workAreaSize.width);
    const maxHeight = validDimension(workAreaSize.height);
    if (maxWidth !== undefined) {
      width = Math.min(width, Math.max(MIN_MAIN_WINDOW_SIZE.width, maxWidth));
    }
    if (maxHeight !== undefined) {
      height = Math.min(height, Math.max(MIN_MAIN_WINDOW_SIZE.height, maxHeight));
    }
  }
  return { width, height };
}

export function loadMainWindowSize(
  filePath: string,
  workAreaSize?: { width: number; height: number } | undefined
): MainWindowSizeState | undefined {
  let raw: unknown;
  try {
    raw = JSON.parse(readFileSync(filePath, "utf8"));
  } catch {
    return undefined;
  }
  if (!raw || typeof raw !== "object") return undefined;
  const candidate = raw as { width?: unknown; height?: unknown; maximized?: unknown };
  const width = validDimension(candidate.width);
  const height = validDimension(candidate.height);
  if (width === undefined || height === undefined) return undefined;
  const clamped = clampMainWindowSize({ width, height }, workAreaSize);
  return {
    ...clamped,
    ...(candidate.maximized === true ? { maximized: true } : {}),
  };
}

function serializeState(state: MainWindowSizeState): string {
  return JSON.stringify(
    state.maximized
      ? { width: state.width, height: state.height, maximized: true }
      : { width: state.width, height: state.height }
  );
}

function writeAtomicSync(filePath: string, content: string): void {
  const tmpPath = `${filePath}.tmp`;
  mkdirSync(dirname(filePath), { recursive: true });
  try {
    writeFileSync(tmpPath, content, "utf8");
    renameSync(tmpPath, filePath);
  } catch (error) {
    try {
      rmSync(tmpPath, { force: true });
    } catch {
      // Ignore cleanup failure when the original write already failed.
    }
    throw error;
  }
}

function readNormalSize(
  window: MainWindowSizeLike
): { width: number; height: number } | undefined {
  const source =
    typeof window.getNormalBounds === "function"
      ? window.getNormalBounds()
      : window.getBounds();
  const width = validDimension(source.width);
  const height = validDimension(source.height);
  if (width === undefined || height === undefined) return undefined;
  return {
    width: Math.max(MIN_MAIN_WINDOW_SIZE.width, width),
    height: Math.max(MIN_MAIN_WINDOW_SIZE.height, height),
  };
}

function detachListener(
  window: MainWindowSizeLike,
  event: MainWindowSizeEvent,
  listener: () => void
): void {
  if (typeof window.off === "function") {
    window.off(event, listener);
  } else if (typeof window.removeListener === "function") {
    window.removeListener(event, listener);
  }
}

export interface MainWindowSizeTracker {
  /** Synchronously captures and flushes the latest size to disk (safe on close/quit). */
  flush(): void;
  /** Cancels pending timers and detaches listeners without touching disk. */
  dispose(): void;
}

/**
 * Tracks the primary main window's normal size and maximized state and persists
 * them atomically to `filePath` so the next launch restores the last closed size.
 */
export function trackMainWindowSize(
  window: MainWindowSizeLike,
  {
    clock = realMainClock,
    debounceMs = RESIZE_SAVE_DEBOUNCE_MS,
    filePath,
    initialState,
    log,
  }: {
    clock?: MainClock;
    debounceMs?: number;
    filePath: string;
    initialState?: MainWindowSizeState | undefined;
    log?: { warn(message: string): void };
  }
): MainWindowSizeTracker {
  let disposed = false;
  let cancelDebounce: (() => void) | undefined;
  let lastSavedPayload: string | undefined = initialState
    ? serializeState(initialState)
    : undefined;

  const capture = (): MainWindowSizeState | undefined => {
    if (window.isDestroyed()) return undefined;
    const isFullScreen =
      window.isFullScreen() ||
      (typeof window.isSimpleFullScreen === "function" && window.isSimpleFullScreen());
    if (window.isMinimized() || isFullScreen) {
      return undefined;
    }
    const normal = readNormalSize(window);
    if (!normal) return undefined;
    return window.isMaximized()
      ? { width: normal.width, height: normal.height, maximized: true }
      : { width: normal.width, height: normal.height };
  };

  const capturePayload = (): string | undefined => {
    const state = capture();
    return state ? serializeState(state) : undefined;
  };
  // What the window was when tracking began: a `resize` that leaves it there (the
  // system laying the window out as it shows) is no size the user chose.
  const baselinePayload = lastSavedPayload ?? capturePayload();

  const flush = () => {
    cancelDebounce?.();
    cancelDebounce = undefined;
    if (disposed) return;
    const state = capture();
    if (!state) return;
    const payload = serializeState(state);
    if (payload === lastSavedPayload) return;
    try {
      writeAtomicSync(filePath, payload);
      lastSavedPayload = payload;
    } catch (error: unknown) {
      log?.warn(
        `main window size save failed: ${error instanceof Error ? error.message : String(error)}`
      );
    }
  };

  const scheduleSave = () => {
    if (disposed) return;
    cancelDebounce?.();
    cancelDebounce = undefined;
    const payload = capturePayload();
    if (payload === undefined || payload === (lastSavedPayload ?? baselinePayload))
      return;
    cancelDebounce = clock.setTimer(debounceMs, flush);
  };

  const onClosed = () => {
    cancelDebounce?.();
    cancelDebounce = undefined;
  };

  const bindings: Array<[MainWindowSizeEvent, () => void]> = [
    ["resize", scheduleSave],
    ["resized", flush],
    ["maximize", flush],
    ["unmaximize", flush],
    ["close", flush],
    ["closed", onClosed],
  ];
  for (const [event, listener] of bindings) {
    window.on(event, listener);
  }

  return {
    flush,
    dispose() {
      if (disposed) return;
      disposed = true;
      cancelDebounce?.();
      cancelDebounce = undefined;
      for (const [event, listener] of bindings) {
        detachListener(window, event, listener);
      }
    },
  };
}
