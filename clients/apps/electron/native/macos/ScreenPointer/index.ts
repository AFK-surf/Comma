import { createRequire } from "node:module";
import type { ScreenContext } from "@comma/chat-contract";

export type ScreenBounds = { x: number; y: number; w: number; h: number };
export type ScreenPointerHit = {
  found: boolean;
  protected: boolean;
  windowOnly: boolean;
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
  stale?: boolean;
  protected: boolean;
  windowOnly: boolean;
  screenContext?: ScreenContext;
  screenshotPngBase64?: string;
};
export type ScreenPointerPlatform = {
  beginSession(): void;
  endSession(): void;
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
