import { describe, expect, it } from "vitest";
import { opaqueWindowBackgroundColors } from "../window-background";
import {
  createMainWindowOptions,
  createOnboardingWindowOptions,
  createProactivePreviewWindowOptions,
} from "../window-options";

describe("createMainWindowOptions", () => {
  it("keeps the renderer isolated from Node APIs", () => {
    const options = createMainWindowOptions({
      platform: "linux",
      windowId: "win_main",
      windowRole: "main-window",
      preloadPath: "/tmp/comma-preload.js",
      productName: "Comma Test",
    });

    expect(options.webPreferences).toMatchObject({
      preload: "/tmp/comma-preload.js",
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true,
      webSecurity: true,
      additionalArguments: ["--window-id=win_main", "--window-role=main-window"],
    });
  });

  it("leaves Windows' window buttons to the window bar, so none are drawn twice", () => {
    const options = createMainWindowOptions({
      platform: "win32",
      windowId: "win_main",
      windowRole: "main-window",
      preloadPath: "/tmp/comma-preload.js",
      productName: "Comma Test",
    });

    expect(options.titleBarStyle).toBe("hidden");
    expect(options.titleBarOverlay).toBeUndefined();
  });

  it("uses a restored size when provided and keeps explicit bounds taking precedence", () => {
    const restored = createMainWindowOptions({
      platform: "darwin",
      windowId: "win_main",
      windowRole: "main-window",
      preloadPath: "/tmp/comma-preload.js",
      productName: "Comma Test",
      size: { width: 1120, height: 780 },
    });
    expect(restored.width).toBe(1120);
    expect(restored.height).toBe(780);
    expect(restored.minWidth).toBe(500);
    expect(restored.minHeight).toBe(640);

    const bounded = createMainWindowOptions({
      platform: "darwin",
      windowId: "win_panel",
      windowRole: "main-window",
      preloadPath: "/tmp/comma-preload.js",
      productName: "Comma Test",
      size: { width: 1120, height: 780 },
      bounds: { x: 40, y: 50, width: 420, height: 500 },
    });
    expect(bounded.x).toBe(40);
    expect(bounded.y).toBe(50);
    expect(bounded.width).toBe(420);
    expect(bounded.height).toBe(500);
    expect(bounded.minWidth).toBe(420);
    expect(bounded.minHeight).toBe(500);
  });
});

describe("createProactivePreviewWindowOptions", () => {
  it("opens a draft's preview on the app's ground, so a dark app shows no white first frame", () => {
    const webPreferences = { sandbox: true };
    expect(
      createProactivePreviewWindowOptions({ darkMode: true, webPreferences })
        .backgroundColor
    ).toBe(opaqueWindowBackgroundColors.dark);
    expect(
      createProactivePreviewWindowOptions({ webPreferences }).backgroundColor
    ).toBe(opaqueWindowBackgroundColors.light);
  });
});

describe("createOnboardingWindowOptions", () => {
  it("lays an isolated transparent sheet over the display at the normal window level", () => {
    const options = createOnboardingWindowOptions({
      bounds: { height: 1117, width: 1728, x: -1728, y: 0 },
      preloadPath: "/tmp/comma-preload.js",
      productName: "Comma Test",
      windowId: "win_onboarding",
      windowRole: "onboarding-window",
    });

    expect(options).toMatchObject({
      backgroundColor: "#00000000",
      frame: false,
      fullscreenable: false,
      hasShadow: false,
      height: 1117,
      maximizable: false,
      minimizable: false,
      movable: false,
      resizable: false,
      show: false,
      title: "Welcome to Comma Test",
      transparent: true,
      width: 1728,
      x: -1728,
      y: 0,
    });
    // Created at the normal level: its presenter raises it above the Dock only
    // while Comma is active, so the browser and System Settings come in front.
    expect(options.alwaysOnTop).toBeUndefined();
    expect(options.type).toBeUndefined();
    // Hidden in Mission Control, AppKit would count no Comma window on its
    // desktop, and coming back to that desktop would activate another app.
    expect(options.hiddenInMissionControl).toBeUndefined();
    // Its intro sound plays as it opens, without waiting for a press.
    expect(options.webPreferences).toMatchObject({
      preload: "/tmp/comma-preload.js",
      autoplayPolicy: "no-user-gesture-required",
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: true,
      webSecurity: true,
      additionalArguments: [
        "--window-id=win_onboarding",
        "--window-role=onboarding-window",
      ],
    });
  });
});
