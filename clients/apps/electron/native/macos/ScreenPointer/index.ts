import { createRequire } from "node:module";
import type { ScreenContext } from "@comma/chat-contract";

export type ScreenBounds = { x: number; y: number; w: number; h: number };
export type ScreenPointerFillError =
  | "locked"
  | "no_accessibility"
  | "protected_target"
  | "app_not_found"
  | "app_not_frontmost"
  | "window_changed"
  | "target_not_editable"
  | "clipboard_sensitive"
  | "clipboard_too_large"
  | "clipboard_changed"
  | "write_failed"
  | "paste_failed";
export type ScreenPointerFillResult = {
  ok: boolean;
  error?: ScreenPointerFillError;
  clipboardRestored?: boolean;
};
export type ScreenPointerHit = {
  found: boolean;
  protected: boolean;
  windowOnly: boolean;
  editable?: boolean;
  hasSelection?: boolean;
  pid?: number;
  windowId?: number;
  bundleId?: string;
  appName?: string;
  appIcon?: string;
  summary?: string;
  bounds?: ScreenBounds;
};
export type ScreenPointerSnapshot = {
  aborted: boolean;
  abortReason?: string;
  stale?: boolean;
  protected: boolean;
  windowOnly: boolean;
  windowId?: number;
  editable?: boolean;
  hasSelection?: boolean;
  screenContext?: ScreenContext;
  screenshotPngBase64?: string;
  appIcon?: string;
};
export type ScreenPointerPlatform = {
  beginSession(): void;
  endSession(): void;
  requestScreenCaptureAccess?(): boolean;
  hitTestAsync(
    x: number,
    y: number,
    bundleId: string
  ): Promise<ScreenPointerHit | null>;
  snapshotAsync(
    x: number,
    y: number,
    pid: number,
    windowId: number,
    left: number,
    top: number,
    width: number,
    height: number,
    windowOnly: boolean
  ): Promise<ScreenPointerSnapshot>;
  snapshotRegionAsync(
    x: number,
    y: number,
    width: number,
    height: number,
    expectedWindowId?: number
  ): Promise<ScreenPointerSnapshot>;
  fillBackAsync(
    pid: number,
    windowId: number,
    left: number,
    top: number,
    width: number,
    height: number,
    text: string
  ): Promise<ScreenPointerFillResult>;
};

export function loadScreenPointerAddon(
  binaryPath: string
): ScreenPointerPlatform | undefined {
  try {
    return createRequire(binaryPath)(binaryPath) as ScreenPointerPlatform;
  } catch {
    return undefined;
  }
}
