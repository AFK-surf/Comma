import { closeElectronTestApp } from "./close-electron-test-app";
import { expect } from "../../../e2e/helpers/native-expect";
import { type Locator, type Page } from "@playwright/test";
import { electron, test } from "./electron-test";
import {
  setElectronNativeTheme,
  setElectronWindowContentSize,
  setElectronWindowFullScreen,
} from "./electron-operations";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { findElectronWindowByNativeRole as findWindowByNativeRole } from "../src/test-support/electron-native-window";
import { findElectronWindowByRole } from "../src/test-support/electron-window";
import { recordElectronOnboardingCompleted } from "../../../e2e/helpers/electron-profile";
import { startSessionProjectionStub } from "../../../e2e/helpers/session-fixture";
import { startChatSmokeStub } from "../../../e2e/p0/chat-stub";
import { waitForImageDimensions } from "./e2e-wait-helpers";

const electronAppDir = resolve(process.cwd(), "apps/electron");
const electronMain = resolve(electronAppDir, ".vite/build/main.js");
const SHELL_E2E_TOKEN = "comma_sess_shell_e2e";
const SHELL_E2E_EMAIL = "shell-e2e@example.com";

interface ElectronTestEnvOptions {
  apiBaseUrl?: string;
  signedIn?: boolean;
}

function electronTestEnv({ apiBaseUrl, signedIn = true }: ElectronTestEnvOptions = {}) {
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...env } = process.env;
  return {
    ...env,
    NODE_ENV: "test",
    // Seed the session through the main-owned SecureStore (the kernel's bearer
    // authority), not renderer localStorage — the renderer never holds the raw
    // token. The hook only seeds when BOTH a base URL and token are present; the
    // Main verifies the seeded credential against this fixture before exposing
    // the signed-in projection to any renderer.
    COMMA_API_BASE_URL: apiBaseUrl ?? shellSessionStub.baseUrl,
    ...(signedIn
      ? {
          COMMA_ELECTRON_STARTUP_SESSION_TOKEN: SHELL_E2E_TOKEN,
          COMMA_ELECTRON_STARTUP_SESSION_EMAIL: SHELL_E2E_EMAIL,
        }
      : {}),
  };
}

async function expectWindowDragRegions(page: Page) {
  // The window bar starts at the frame's top edge — no shell margin above it —
  // so a drag at the top of the window grabs the bar itself.
  const windowBar = page.locator(".comma-window-bar");
  await expect(windowBar).toBeVisible();
  expect(
    await windowBar.evaluate(
      (element) =>
        new Promise<{
          appRegion: string;
          shellAppRegion: string;
          startsAtFrameTop: boolean;
        }>((done) => {
          const read = () => {
            const shell = document.querySelector<HTMLElement>(".comma-app-shell");
            if (!shell) return undefined;
            return {
              appRegion:
                getComputedStyle(element).getPropertyValue("-webkit-app-region"),
              shellAppRegion:
                getComputedStyle(shell).getPropertyValue("-webkit-app-region"),
              startsAtFrameTop:
                Math.abs(
                  element.getBoundingClientRect().top -
                    shell.getBoundingClientRect().top
                ) < 0.5,
            };
          };
          const check = () => {
            const value = read();
            if (
              value &&
              value.appRegion === "drag" &&
              value.shellAppRegion === "drag" &&
              value.startsAtFrameTop
            ) {
              cleanup();
              done(value);
            }
          };
          const resizeObserver = new ResizeObserver(check);
          const mutationObserver = new MutationObserver(check);
          const cleanup = () => {
            resizeObserver.disconnect();
            mutationObserver.disconnect();
          };
          resizeObserver.observe(element);
          const shell = document.querySelector<HTMLElement>(".comma-app-shell");
          if (shell) resizeObserver.observe(shell);
          mutationObserver.observe(document.documentElement, {
            attributes: true,
            childList: true,
            subtree: true,
          });
          check();
        })
    )
  ).toEqual({ appRegion: "drag", shellAppRegion: "drag", startsAtFrameTop: true });

  // The panel below the bar is no-drag and paints no drag strip of its own.
  const contentPanel = page.locator(".comma-content");
  await expect(contentPanel).toBeVisible();
  expect(
    await contentPanel.evaluate((element) => ({
      appRegion: getComputedStyle(element).getPropertyValue("-webkit-app-region"),
      dragStrip: getComputedStyle(element, "::before").content,
    }))
  ).toEqual({ appRegion: "no-drag", dragStrip: "none" });
  // The window bar is the frame's drag surface. Probe the empty run between
  // the history buttons and the search pill: Chromium subtracts every no-drag
  // box from the drag boxes, so the element under that point must belong to
  // the bar with no no-drag ancestor between it and the bar.
  expect(
    await page.getByTestId("comma-window-bar").evaluate(
      (bar) =>
        new Promise<{ appRegion: string; topmostDragSurface: boolean }>((done) => {
          const read = () => {
            const history = bar.querySelector<HTMLElement>(".comma-window-history");
            const search = bar.querySelector<HTMLElement>(
              '[data-testid="comma-window-bar-search"]'
            );
            if (!history || !search) return undefined;
            const barRect = bar.getBoundingClientRect();
            const x =
              (history.getBoundingClientRect().right +
                search.getBoundingClientRect().left) /
              2;
            const topmost = document.elementFromPoint(
              x,
              barRect.top + barRect.height / 2
            );
            let topmostDragSurface =
              topmost instanceof HTMLElement && bar.contains(topmost);
            for (
              let element = topmost as HTMLElement | null;
              topmostDragSurface && element && element !== bar;
              element = element.parentElement
            ) {
              if (
                getComputedStyle(element).getPropertyValue("-webkit-app-region") ===
                "no-drag"
              ) {
                topmostDragSurface = false;
              }
            }
            return {
              appRegion: getComputedStyle(bar).getPropertyValue("-webkit-app-region"),
              topmostDragSurface,
            };
          };
          const check = () => {
            const value = read();
            if (value && value.appRegion === "drag" && value.topmostDragSurface) {
              cleanup();
              done(value);
            }
          };
          const resizeObserver = new ResizeObserver(check);
          const mutationObserver = new MutationObserver(check);
          const cleanup = () => {
            resizeObserver.disconnect();
            mutationObserver.disconnect();
          };
          resizeObserver.observe(bar);
          mutationObserver.observe(bar, {
            attributes: true,
            childList: true,
            subtree: true,
          });
          check();
        })
    )
  ).toEqual({ appRegion: "drag", topmostDragSurface: true });
  // Electron gives a box its parent's app region and registers every box that
  // has one at its unclipped rect. Content scrolled up out of a no-drag panel
  // must not carry the region, or it cuts holes into the window bar above;
  // neither may anything inside it that sets one of its own. A probe header
  // with controls, as chat cards and page titles carry, stands in for the
  // content this page does not show.
  const scrollContents = page.locator(
    '.comma-content [data-slot="scroll-area-content"]'
  );
  await expect(scrollContents.first()).toBeAttached();
  expect(
    await scrollContents.evaluateAll((contents) => {
      const probe = document.createElement("header");
      probe.innerHTML =
        '<a href="#">a</a><button>b</button><input /><div role="button">c</div>';
      contents[0]!.append(probe);
      const carrying = contents
        .flatMap((content) => [content, ...Array.from(content.querySelectorAll("*"))])
        .filter(
          (element) =>
            getComputedStyle(element).getPropertyValue("-webkit-app-region") !== "none"
        )
        .map((element) => element.outerHTML.slice(0, 120));
      probe.remove();
      return carrying;
    })
  ).toEqual([]);
  // The Chat Sidebar toggle is a window-bar control: it opts out of the drag
  // surface and nothing paints over it.
  const newTabButton = page
    .getByTestId("comma-window-bar")
    .getByRole("button", { exact: true, name: "New tab" });
  await expect(newTabButton).toBeVisible();
  expect(
    await newTabButton.evaluate(
      (button) =>
        new Promise<{
          appRegion: string;
          inWindowBar: boolean;
          isTopmost: boolean;
        }>((done) => {
          const read = () => {
            const rect = button.getBoundingClientRect();
            const topmostButton = document
              .elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2)
              ?.closest("button");
            return {
              appRegion:
                getComputedStyle(button).getPropertyValue("-webkit-app-region"),
              inWindowBar: button.closest('[data-testid="comma-window-bar"]') !== null,
              isTopmost: topmostButton === button,
            };
          };
          const check = () => {
            const value = read();
            if (value.appRegion === "no-drag" && value.inWindowBar && value.isTopmost) {
              cleanup();
              done(value);
            }
          };
          const resizeObserver = new ResizeObserver(check);
          const mutationObserver = new MutationObserver(check);
          const cleanup = () => {
            resizeObserver.disconnect();
            mutationObserver.disconnect();
          };
          resizeObserver.observe(button);
          mutationObserver.observe(document.body, {
            attributes: true,
            childList: true,
            subtree: true,
          });
          check();
        })
    )
  ).toEqual({ appRegion: "no-drag", inWindowBar: true, isTopmost: true });
}

// The rail's last item opens the account's menu; its Settings item raises
// Settings as a modal over whatever route is open (it is not a location).
async function openAppSettingsFromRail(page: Page) {
  await page.getByRole("button", { exact: true, name: "Account" }).click();
  await page.getByRole("menuitem", { exact: true, name: "Settings" }).click();
  await expect(page.getByRole("dialog", { name: "Settings sections" })).toBeVisible();
}

type CssRgb = { b: number; g: number; r: number };

const readLocatorCssRgb = (locator: Locator, property: "backgroundColor" | "color") =>
  locator.evaluate((element, propertyName) => {
    const color = getComputedStyle(element)[propertyName];
    const canvas = document.createElement("canvas");
    canvas.width = 1;
    canvas.height = 1;
    const context = canvas.getContext("2d");
    if (!context) {
      throw new Error("2d canvas is unavailable.");
    }
    context.fillStyle = color;
    context.fillRect(0, 0, 1, 1);
    const pixel = context.getImageData(0, 0, 1, 1).data;
    const r = pixel[0];
    const g = pixel[1];
    const b = pixel[2];
    if (r == null || g == null || b == null) {
      throw new Error("canvas pixel is unavailable.");
    }
    return { b, g, r };
  }, property);

const isNearNeutralDarkRgb = ({ b, g, r }: CssRgb) => {
  const spread = Math.max(r, g, b) - Math.min(r, g, b);
  return r >= 8 && r <= 40 && g >= 8 && g <= 40 && b >= 8 && b <= 40 && spread <= 16;
};

async function readShellContentSurface(page: Page, accessibleName: string) {
  return page.getByRole("region", { name: accessibleName }).evaluate((element) => {
    const shell = element.closest<HTMLElement>(".comma-app-shell");
    if (!shell) throw new Error("App shell is unavailable.");

    const rect = element.getBoundingClientRect();
    const shellRect = shell.getBoundingClientRect();
    const style = getComputedStyle(element);
    return {
      background: style.backgroundColor,
      borderRadius: style.borderRadius,
      borderWidth: style.borderWidth,
      bounds: {
        height: Math.round(rect.height),
        width: Math.round(rect.width),
        x: Math.round(rect.x),
        y: Math.round(rect.y),
      },
      boxShadow: style.boxShadow,
      insets: {
        bottom: Math.round(shellRect.bottom - rect.bottom),
        left: Math.round(rect.left - shellRect.left),
        right: Math.round(shellRect.right - rect.right),
        top: Math.round(rect.top - shellRect.top),
      },
    };
  });
}

async function installHomeReturnFrameProbe(page: Page) {
  await page.evaluate(() => {
    type ElementFrame = {
      display: string;
      height: number;
      opacity: string;
      present: boolean;
      visibility: string;
      width: number;
    };
    type BadHomeFrame = {
      at: number;
      chat: ElementFrame;
      composerInsideChat: boolean;
      composerPresent: boolean;
      deck: ElementFrame;
      greeting: ElementFrame;
      hash: string;
      layout: ElementFrame;
    };
    type HomeReturnFrameProbe = {
      badFrames: BadHomeFrame[];
      frameSamples: number;
      homeSurfaceSeen: boolean;
      legacyAddedNodes: number;
      observer: MutationObserver;
      rafId: number;
      running: boolean;
      sample: () => void;
    };
    const scope = window as typeof window & {
      commaHomeReturnFrameProbe?: HomeReturnFrameProbe;
    };

    if (scope.commaHomeReturnFrameProbe) {
      throw new Error("Home return frame probe is already installed.");
    }

    const probe: HomeReturnFrameProbe = {
      badFrames: [],
      frameSamples: 0,
      homeSurfaceSeen: false,
      legacyAddedNodes: 0,
      observer: undefined as unknown as MutationObserver,
      rafId: 0,
      running: true,
      sample: () => {},
    };
    // oxlint-disable-next-line unicorn/consistent-function-scoping -- Playwright serializes this browser callback without outer functions.
    const elementFrame = (element: HTMLElement | null): ElementFrame => {
      if (!element) {
        return {
          display: "missing",
          height: 0,
          opacity: "0",
          present: false,
          visibility: "missing",
          width: 0,
        };
      }

      const rect = element.getBoundingClientRect();
      const style = getComputedStyle(element);
      return {
        display: style.display,
        height: rect.height,
        opacity: style.opacity,
        present: true,
        visibility: style.visibility,
        width: rect.width,
      };
    };
    // oxlint-disable-next-line unicorn/consistent-function-scoping -- Playwright serializes this browser callback without outer functions.
    const isVisibleFrame = (frame: ElementFrame) =>
      frame.present &&
      frame.display !== "none" &&
      frame.visibility !== "hidden" &&
      Number(frame.opacity) > 0.001 &&
      frame.width > 0 &&
      frame.height > 0;
    // oxlint-disable-next-line unicorn/consistent-function-scoping -- Playwright serializes this browser callback without outer functions.
    const isLegacyElement = (element: Element) =>
      element.matches(".comma-home-route") ||
      (element.matches("h1") &&
        ["What do you want to do", "你想做什么"].includes(
          element.textContent?.trim() ?? ""
        ));
    const containsLegacySurface = (node: Node) => {
      if (!(node instanceof Element)) return false;
      return (
        isLegacyElement(node) ||
        Array.from(node.querySelectorAll(".comma-home-route, h1")).some(isLegacyElement)
      );
    };

    probe.sample = () => {
      const homeHash = window.location.hash === "" || window.location.hash === "#/";
      const routeOutlet = document.querySelector<HTMLElement>(
        '[data-testid="comma-route-outlet"]'
      );
      if (!probe.homeSurfaceSeen) {
        if (!homeHash || !routeOutlet) return;
        probe.homeSurfaceSeen = true;
      }

      probe.frameSamples += 1;
      const desk = routeOutlet?.querySelector<HTMLElement>(
        '[data-testid="home-first-principles"]'
      );
      const layout = desk?.querySelector<HTMLElement>(
        ':scope > [data-testid="home-desk-layout"]'
      );
      const greet = layout?.querySelector<HTMLElement>(
        ':scope > [data-testid="home-greet-rail"]'
      );
      const chat = layout?.querySelector<HTMLElement>(":scope > .comma-home-chat");
      const greeting = greet?.querySelector<HTMLElement>(
        '[data-testid="fp-greeting-column"]'
      );
      const deckTrigger = greeting?.querySelector<HTMLElement>(
        '[data-testid="fp-greeting-subtitle"]'
      );
      const homeRoute = chat?.querySelector<HTMLElement>(
        '.comma-chat-route[data-variant="home"]'
      );
      const composer = homeRoute?.querySelector<HTMLElement>(".comma-chat-composer");
      const layoutFrame = elementFrame(layout ?? null);
      const greetingFrame = elementFrame(greeting ?? null);
      const chatFrame = elementFrame(chat ?? null);
      const deckTriggerFrame = elementFrame(deckTrigger ?? null);
      const composerInsideChat = Boolean(!composer || homeRoute?.contains(composer));
      const starter = Boolean(homeRoute?.querySelector('[data-testid="chat-empty"]'));
      const history = homeRoute?.querySelector(
        '[data-message-id="msg-assistant-smoke"]'
      );
      const canonicalHome =
        document.querySelectorAll('[data-testid="home-first-principles"]').length ===
          1 &&
        document.querySelectorAll('[data-testid="home-desk-layout"]').length === 1 &&
        composerInsideChat &&
        Boolean(history) &&
        !starter &&
        isVisibleFrame(layoutFrame) &&
        isVisibleFrame(greetingFrame) &&
        isVisibleFrame(chatFrame) &&
        isVisibleFrame(deckTriggerFrame);

      if (!canonicalHome && probe.badFrames.length < 20) {
        probe.badFrames.push({
          at: probe.frameSamples,
          chat: chatFrame,
          composerInsideChat,
          composerPresent: Boolean(composer),
          deck: deckTriggerFrame,
          greeting: greetingFrame,
          hash: window.location.hash,
          layout: layoutFrame,
        });
      }
    };

    if (
      document.querySelector(".comma-home-route") ||
      Array.from(document.querySelectorAll("h1")).some(isLegacyElement)
    ) {
      probe.legacyAddedNodes += 1;
    }
    probe.observer = new MutationObserver((records) => {
      for (const record of records) {
        if (containsLegacySurface(record.target)) probe.legacyAddedNodes += 1;
        for (const node of record.addedNodes) {
          if (containsLegacySurface(node)) probe.legacyAddedNodes += 1;
        }
      }
    });
    probe.observer.observe(document.body, {
      childList: true,
      subtree: true,
    });

    const sampleFrame = () => {
      probe.sample();
      if (probe.running) {
        probe.rafId = window.requestAnimationFrame(sampleFrame);
      }
    };
    probe.rafId = window.requestAnimationFrame(sampleFrame);
    scope.commaHomeReturnFrameProbe = probe;
  });
}

async function finishHomeReturnFrameProbe(page: Page) {
  return page.evaluate(() => {
    type HomeReturnFrameProbe = {
      badFrames: unknown[];
      frameSamples: number;
      homeSurfaceSeen: boolean;
      legacyAddedNodes: number;
      observer: MutationObserver;
      rafId: number;
      running: boolean;
      sample: () => void;
    };
    const scope = window as typeof window & {
      commaHomeReturnFrameProbe?: HomeReturnFrameProbe;
    };
    const probe = scope.commaHomeReturnFrameProbe;
    if (!probe) throw new Error("Home return frame probe was not installed.");

    probe.running = false;
    window.cancelAnimationFrame(probe.rafId);
    probe.observer.disconnect();
    probe.sample();
    const result = {
      badFrames: probe.badFrames,
      frameSamples: probe.frameSamples,
      homeSurfaceSeen: probe.homeSurfaceSeen,
      legacyAddedNodes: probe.legacyAddedNodes,
    };
    delete scope.commaHomeReturnFrameProbe;
    return result;
  });
}

async function waitForPaintFrames(page: Page, frameCount = 2) {
  await page.evaluate(
    (count) =>
      new Promise<void>((done) => {
        let remaining = count;
        const next = () => {
          remaining -= 1;
          if (remaining <= 0) {
            done();
            return;
          }
          window.requestAnimationFrame(next);
        };
        window.requestAnimationFrame(next);
      }),
    frameCount
  );
}

// Isolate userData so the seeded SecureStore session never touches the
// developer's real profile. On hooks so the tmp dir is removed even if launch
// throws before the test body's try/finally runs.
let userDataDir: string;
let shellSessionStub: Awaited<ReturnType<typeof startSessionProjectionStub>>;

test.beforeAll(async () => {
  shellSessionStub = await startSessionProjectionStub({
    email: SHELL_E2E_EMAIL,
    profile: {
      avatarId: "avt_shell_e2e",
      avatarPngBase64:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
      name: "Shell Avatar",
    },
  });
});

test.afterAll(async () => {
  await shellSessionStub.close();
});

test.beforeEach(async () => {
  userDataDir = await mkdtemp(join(tmpdir(), "comma-shell-e2e-"));
  // Every stub here signs the shell account in.
  recordElectronOnboardingCompleted(userDataDir, [shellSessionStub.userId]);
});

test(
  "electron keeps native window backing aligned with Comma appearance while signed out",
  { tag: "@shared-app" },
  async ({ sharedElectron: { app, mainWindow: appWindow } }) => {
    const waitForMainWindowBacking = (expected: string) =>
      app.evaluate(({ BrowserWindow }, expectedColor) => {
        const mainWindow = BrowserWindow.getAllWindows().find((candidate) => {
          const url = candidate.webContents.getURL();
          return url.length > 0 && new URL(url).hash === "";
        });
        if (!mainWindow) return undefined;
        const current = mainWindow.getBackgroundColor().toLowerCase();
        if (current === expectedColor) return current;
        return new Promise<string>((done) => {
          const hadOwn = Object.prototype.hasOwnProperty.call(
            mainWindow,
            "setBackgroundColor"
          );
          const origSetBackgroundColor = mainWindow.setBackgroundColor;
          const restore = () => {
            if (hadOwn) {
              mainWindow.setBackgroundColor = origSetBackgroundColor;
            } else {
              delete (mainWindow as unknown as Record<string, unknown>)
                .setBackgroundColor;
            }
          };
          mainWindow.setBackgroundColor = function (color: string) {
            origSetBackgroundColor.call(this, color);
            const next = mainWindow.getBackgroundColor().toLowerCase();
            if (next === expectedColor) {
              restore();
              done(next);
            }
          };
          const rechecked = mainWindow.getBackgroundColor().toLowerCase();
          if (rechecked === expectedColor) {
            restore();
            done(rechecked);
          }
        });
      }, expected);
    try {
      await expect(
        appWindow.getByRole("heading", { name: "Welcome to Comma" })
      ).toBeVisible();
      // Over a system material (macOS vibrancy, Windows acrylic) the native
      // backing stays clear and the page paints the theme's opaque ground when
      // Comma's theme differs from the system's (window-options.ts, styles.css).
      // Electron reports the clear #00000000 as #000000. The renderer marks the
      // material before it renders, so the welcome heading means it is set.
      const overMaterial = await appWindow.evaluate(
        () => document.documentElement.dataset.commaWindowMaterial !== undefined
      );

      await setElectronNativeTheme(app, "light");

      await appWindow.evaluate(() =>
        window.commaNative!.appPreferences.update({
          clientSettings: { appearance: { theme: "dark" } },
        })
      );
      await expect(appWindow.locator("html")).toHaveAttribute(
        "data-theme",
        "Dark mode"
      );
      const loginShell = appWindow.locator(".app-login-shell");
      await loginShell.evaluate((element) =>
        Promise.allSettled(
          element
            .getAnimations({ subtree: true })
            .map((animation) => animation.finished)
        )
      );
      const background = await readLocatorCssRgb(loginShell, "backgroundColor");
      expect(
        isNearNeutralDarkRgb(background),
        `login shell background ${JSON.stringify(background)}`
      ).toBe(true);

      expect(await waitForMainWindowBacking(overMaterial ? "#000000" : "#0f0f10")).toBe(
        overMaterial ? "#000000" : "#0f0f10"
      );

      await setElectronNativeTheme(app, "dark");
      await appWindow.evaluate(() =>
        window.commaNative!.appPreferences.update({
          clientSettings: { appearance: { theme: "light" } },
        })
      );
      await expect(appWindow.locator("html")).toHaveAttribute(
        "data-theme",
        "Light mode"
      );
      expect(await waitForMainWindowBacking(overMaterial ? "#000000" : "#f4f4f5")).toBe(
        overMaterial ? "#000000" : "#f4f4f5"
      );
    } finally {
      // The theme the test set stands in for the operating system's: the app does not own it.
      await setElectronNativeTheme(app, "system");
    }
  }
);

test.afterEach(async () => {
  await rm(userDataDir, { recursive: true, force: true });
});

test("electron Appearance lists installed font families", { tag: "@mac" }, async () => {
  const app = await electron.launch({
    args: [electronMain, `--user-data-dir=${userDataDir}`],
    cwd: electronAppDir,
    env: electronTestEnv(),
  });

  try {
    const appWindow = await findWindowByNativeRole(app, "main-window");
    await appWindow.waitForLoadState("domcontentloaded");
    await appWindow.evaluate(() => {
      window.location.hash = "#/settings?category=appearance";
    });
    const fontTrigger = appWindow.getByRole("button", { name: /Select font$/ });
    await expect(fontTrigger).toHaveText("Default");
    await fontTrigger.click();

    // Main grants Comma's renderer the local-fonts check, so Chromium lists the
    // installed families; under a denied check the menu holds Default alone.
    // The first read in a renderer can take seconds.
    const options = appWindow.locator('[data-slot="dropdown-option"]');
    await expect(options.nth(1)).toBeAttached();
    expect(await options.count()).toBeGreaterThan(1);
    expect((await options.nth(1).textContent()) ?? "").not.toBe("");
  } finally {
    await closeElectronTestApp(app);
  }
});

test(
  "electron shell exposes the isolated bridge and native surfaces",
  { tag: "@shared-app" },
  async ({ sharedElectron: { mainWindow: appWindow, signIn, useApi } }) => {
    useApi(shellSessionStub.server);
    await signIn({ email: SHELL_E2E_EMAIL, userId: shellSessionStub.userId });
    {
      await readShellContentSurface(appWindow, "Content");
      await expectWindowDragRegions(appWindow);
      if (process.platform === "darwin") {
        // window-options.ts paints the traffic lights at {x: 12, y: 15}: three
        // 12px buttons 8px apart, so a 52x12 rectangle. The window bar's
        // leading slot must hold that rectangle whole, and no control of the
        // bar may reach into it.
        expect(
          await appWindow.getByTestId("comma-window-bar").evaluate(
            (bar) =>
              new Promise<{
                overlapping: (string | null)[];
                slotHoldsLights: boolean;
              }>((done) => {
                const lights = { bottom: 27, left: 12, right: 64, top: 15 };
                const read = () => {
                  const slotEl = bar.querySelector(
                    '[data-testid="comma-native-window-controls"]'
                  );
                  if (!slotEl) return undefined;
                  const slot = slotEl.getBoundingClientRect();
                  const overlapping = Array.from(bar.querySelectorAll("button"))
                    .filter((button) => {
                      const rect = button.getBoundingClientRect();
                      return (
                        rect.left < lights.right &&
                        rect.right > lights.left &&
                        rect.top < lights.bottom &&
                        rect.bottom > lights.top
                      );
                    })
                    .map((button) => button.getAttribute("aria-label"));
                  return {
                    overlapping,
                    slotHoldsLights:
                      slot.left <= lights.left &&
                      slot.top <= lights.top &&
                      slot.right >= lights.right &&
                      slot.bottom >= lights.bottom,
                  };
                };
                const check = () => {
                  const value = read();
                  if (
                    value &&
                    value.overlapping.length === 0 &&
                    value.slotHoldsLights
                  ) {
                    cleanup();
                    done(value);
                  }
                };
                const resizeObserver = new ResizeObserver(check);
                const mutationObserver = new MutationObserver(check);
                const cleanup = () => {
                  resizeObserver.disconnect();
                  mutationObserver.disconnect();
                };
                resizeObserver.observe(bar);
                mutationObserver.observe(bar, {
                  attributes: true,
                  childList: true,
                  subtree: true,
                });
                check();
              })
          )
        ).toEqual({ overlapping: [], slotHoldsLights: true });
      }
      await expect(
        appWindow.evaluate(() => {
          const rendererWindow = window as Window & {
            commaNative?: unknown;
            require?: unknown;
            process?: unknown;
          };
          return {
            hasCommaNative: typeof rendererWindow.commaNative === "object",
            connectorStatusType:
              typeof rendererWindow.commaNative === "object" &&
              rendererWindow.commaNative !== null &&
              "connector" in rendererWindow.commaNative
                ? typeof (
                    rendererWindow.commaNative as {
                      connector?: { status?: unknown };
                    }
                  ).connector?.status
                : "missing",
            requireType: typeof rendererWindow.require,
            processType: typeof rendererWindow.process,
          };
        })
      ).resolves.toEqual({
        hasCommaNative: true,
        connectorStatusType: "function",
        requireType: "undefined",
        processType: "undefined",
      });

      // The Inbox page stays at its address; the rail's bell now opens a popover.
      await appWindow.evaluate(() => {
        window.location.hash = "#/inbox";
      });
      const inboxHeader = appWindow
        .getByTestId("inbox-conversation-rail")
        .locator('[data-slot="content-header"]');
      await expect(inboxHeader).toBeVisible();
      expect(
        await inboxHeader.evaluate((element) => {
          const title = element.querySelector<HTMLElement>("h1")!;
          const button = element.querySelector<HTMLElement>("button")!;
          return {
            button: getComputedStyle(button).getPropertyValue("-webkit-app-region"),
            dragSurface: getComputedStyle(element, "::before").getPropertyValue(
              "-webkit-app-region"
            ),
            title: getComputedStyle(title).getPropertyValue("-webkit-app-region"),
            windowDragRegion: element.dataset.windowDragRegion,
          };
        })
      ).toEqual({
        button: "no-drag",
        dragSurface: "drag",
        title: "drag",
        windowDragRegion: "true",
      });

      for (const hash of ["#/", "#/inbox", "#/tasks", "#/plugins"]) {
        await appWindow.evaluate((nextHash) => {
          window.location.hash = nextHash;
        }, hash);
        await expect(appWindow).toHaveURL(
          new RegExp(`${hash.replaceAll("/", "\\/")}$`)
        );

        const toggle = appWindow
          .getByTestId("comma-window-bar")
          .getByRole("button", { name: "New tab" });
        await expect(toggle).toBeVisible();
        await expect(toggle).toHaveAttribute("aria-expanded", "false");
        // The toggle is a window-bar control on every route, never a float over
        // the content panel, so no route reserves a strip for it and the panel
        // paints no drag strip of its own.
        expect(
          await toggle.evaluate(
            (button) =>
              new Promise<{
                appRegion: string;
                contentDragStrip: string;
                inContent: boolean;
                inWindowBar: boolean;
                isTopmost: boolean;
              }>((done) => {
                const read = () => {
                  const rect = button.getBoundingClientRect();
                  const topmostButton = document
                    .elementFromPoint(
                      rect.left + rect.width / 2,
                      rect.top + rect.height / 2
                    )
                    ?.closest("button");
                  const content = document.querySelector(".comma-content");
                  if (!content) return undefined;
                  return {
                    appRegion:
                      getComputedStyle(button).getPropertyValue("-webkit-app-region"),
                    contentDragStrip: getComputedStyle(content, "::before").content,
                    inContent: button.closest(".comma-content") !== null,
                    inWindowBar:
                      button.closest('[data-testid="comma-window-bar"]') !== null,
                    isTopmost: topmostButton === button,
                  };
                };
                const check = () => {
                  const value = read();
                  if (
                    value &&
                    value.appRegion === "no-drag" &&
                    value.contentDragStrip === "none" &&
                    !value.inContent &&
                    value.inWindowBar &&
                    value.isTopmost
                  ) {
                    cleanup();
                    done(value);
                  }
                };
                const resizeObserver = new ResizeObserver(check);
                const mutationObserver = new MutationObserver(check);
                const cleanup = () => {
                  resizeObserver.disconnect();
                  mutationObserver.disconnect();
                };
                resizeObserver.observe(button);
                mutationObserver.observe(document.body, {
                  attributes: true,
                  childList: true,
                  subtree: true,
                });
                check();
              })
          )
        ).toEqual({
          appRegion: "no-drag",
          contentDragStrip: "none",
          inContent: false,
          inWindowBar: true,
          isTopmost: true,
        });

        await toggle.click();
        await expect(toggle).toHaveAttribute("aria-expanded", "true");
        const sidebar = appWindow.getByRole("complementary", { name: "Chat" });
        await expect(sidebar.getByRole("tab", { name: "New tab" })).toBeVisible();
        await expect(sidebar.getByRole("textbox", { name: "Address" })).toBeVisible();
        await toggle.click();
        await expect(toggle).toHaveAttribute("aria-expanded", "false");
        await expect(sidebar).toHaveCount(0);
      }

      // The rail collapses as a whole from its border toggle (⌘B does the
      // same): its slot closes to the gutter and its controls leave the page,
      // then the next press brings the full rail back.
      const railToggle = appWindow.locator(".comma-sidebar-edge-toggle");
      const railSlot = appWindow.getByTestId("comma-sidebar-slot");
      const homeLink = appWindow.getByRole("link", { exact: true, name: "Home" });
      const waitForRailSlotWidth = (expected: number) =>
        railSlot.evaluate(
          (slot, target) =>
            new Promise<number>((done) => {
              const read = () => Math.round(slot.getBoundingClientRect().width);
              const check = () => {
                const width = read();
                if (width !== target) return;
                observer.disconnect();
                done(width);
              };
              const observer = new ResizeObserver(check);
              observer.observe(slot);
              check();
            }),
          expected
        );
      await expect(railToggle).toHaveAttribute("aria-expanded", "true");
      await expect(railSlot).toHaveAttribute("data-collapsed", "false");
      expect(await waitForRailSlotWidth(68)).toBe(68);
      await railToggle.click();
      await expect(railToggle).toHaveAttribute("aria-expanded", "false");
      await expect(railSlot).toHaveAttribute("data-collapsed", "true");
      // Collapsed, the slot keeps the window's own gutter; only the rail slides
      // out from under the content panel.
      expect(await waitForRailSlotWidth(4)).toBe(4);
      await expect(homeLink).toBeHidden();
      await railToggle.click();
      await expect(railToggle).toHaveAttribute("aria-expanded", "true");
      await expect(railSlot).toHaveAttribute("data-collapsed", "false");
      expect(await waitForRailSlotWidth(68)).toBe(68);
      await expect(homeLink).toBeVisible();
      // The toggle-left-sidebar shortcut drives the same collapse.
      const railShortcut = process.platform === "darwin" ? "Meta+B" : "Control+B";
      await appWindow.keyboard.press(railShortcut);
      await expect(railToggle).toHaveAttribute("aria-expanded", "false");
      await expect(railSlot).toHaveAttribute("data-collapsed", "true");
      // Collapsed, the slot keeps the window's own gutter; only the rail slides
      // out from under the content panel.
      expect(await waitForRailSlotWidth(4)).toBe(4);
      await appWindow.keyboard.press(railShortcut);
      await expect(railToggle).toHaveAttribute("aria-expanded", "true");
      await expect(railSlot).toHaveAttribute("data-collapsed", "false");
      expect(await waitForRailSlotWidth(68)).toBe(68);
    }
  }
);

test(
  "electron window bar gives the traffic-light slot back in full screen",
  { tag: "@mac" },
  async () => {
    test.skip(process.platform !== "darwin", "Only macOS paints traffic lights.");
    const app = await electron.launch({
      args: [electronMain, `--user-data-dir=${userDataDir}`],
      cwd: electronAppDir,
      env: electronTestEnv(),
    });

    try {
      const appWindow = await findElectronWindowByRole(app, "complementary", {
        name: "App sidebar",
      });
      await appWindow.waitForLoadState("domcontentloaded");
      const bar = appWindow.getByTestId("comma-window-bar");
      const slot = appWindow.getByTestId("comma-native-window-controls");
      const readBackInset = () =>
        bar.evaluate((element) => {
          const back = element.querySelector('button[aria-label="Back"]')!;
          return Math.round(
            back.getBoundingClientRect().left - element.getBoundingClientRect().left
          );
        });
      const setFullScreen = (fullScreen: boolean) =>
        setElectronWindowFullScreen(app, appWindow, fullScreen);

      await expect(slot).toHaveCount(1);
      const windowedInset = await readBackInset();
      expect(windowedInset).toBeGreaterThan(64);

      const waitForBackInset = (expected: number) =>
        bar.evaluate(
          (element, target) =>
            new Promise<number>((done) => {
              const read = () => {
                const back = element.querySelector('button[aria-label="Back"]');
                if (!back) return -1;
                return Math.round(
                  back.getBoundingClientRect().left -
                    element.getBoundingClientRect().left
                );
              };
              const check = () => {
                const inset = read();
                if (inset !== target) return;
                resizeObserver.disconnect();
                mutationObserver.disconnect();
                done(inset);
              };
              const resizeObserver = new ResizeObserver(check);
              resizeObserver.observe(element);
              const mutationObserver = new MutationObserver(check);
              mutationObserver.observe(element, {
                attributes: true,
                childList: true,
                subtree: true,
              });
              check();
            }),
          expected
        );
      // macOS hides the lights in full screen, so history takes their place at
      // the trailing flank's inset; leaving restores the slot.
      await setFullScreen(true);
      await expect(slot).toHaveCount(0);
      expect(await waitForBackInset(12)).toBe(12);

      await setFullScreen(false);
      await expect(slot).toHaveCount(1);
      expect(await waitForBackInset(windowedInset)).toBe(windowedInset);
    } finally {
      await closeElectronTestApp(app);
    }
  }
);

test(
  "electron Settings returns to the canonical Home on its first painted frame",
  { tag: "@shared-app" },
  async ({ sharedElectron: { app, mainWindow: appWindow, signIn, useApi } }) => {
    const chatStub = await startChatSmokeStub({
      sessionEmail: SHELL_E2E_EMAIL,
      workspaceChatDelayMs: 350,
    });

    try {
      useApi(chatStub.server);
      await signIn({ email: SHELL_E2E_EMAIL, userId: chatStub.userId });
      await setElectronWindowContentSize(app, appWindow, { width: 1_600, height: 900 });

      await expect(appWindow.getByTestId("home-first-principles")).toBeVisible();
      await expect(appWindow.getByTestId("home-desk-layout")).toBeVisible();
      await expect(appWindow.getByTestId("fp-greeting-column")).toBeVisible();
      await expect(appWindow.getByTestId("fp-greeting-subtitle")).toBeVisible();
      await expect(appWindow.getByTestId("fp-router-hemisphere")).toBeVisible();
      await expect(appWindow.getByTestId("floating-router-button")).toHaveCount(0);
      expect(
        await appWindow.getByTestId("home-first-principles").evaluate(
          (element) =>
            new Promise<number>((done) => {
              const check = () => {
                const width = element.getBoundingClientRect().width;
                if (width <= 1_100) return;
                observer.disconnect();
                done(width);
              };
              const observer = new ResizeObserver(check);
              observer.observe(element);
              check();
            })
        )
      ).toBeGreaterThan(1_100);

      const routerColumn = appWindow.getByTestId("fp-router-hemisphere");
      const prompt = routerColumn.getByRole("textbox", { name: "AI prompt" });
      await prompt.fill("keep this through settings");
      await routerColumn.getByRole("button", { name: "Send" }).click();
      const assistantMessage = routerColumn.locator(
        '[data-message-id="msg-assistant-smoke"]'
      );
      await expect(assistantMessage).toBeVisible();
      await expect(routerColumn.getByTestId("chat-empty")).toHaveCount(0);

      await openAppSettingsFromRail(appWindow);
      // Settings is a modal over the shell, not a location: the window stays on
      // Home, the window bar and rail stay mounted and marked beneath the card,
      // and the card holds both settings regions inside the window.
      await expect(appWindow).toHaveURL(/^[^#]*(#\/)?$/);
      await expect(
        appWindow.getByRole("heading", { level: 1, name: "General" })
      ).toBeVisible();
      const settingsCard = appWindow.locator(".comma-settings-dialog");
      await expect(settingsCard).toBeVisible();
      await expect(appWindow.getByTestId("comma-settings-layout")).toHaveCount(0);
      await expect(appWindow.getByTestId("comma-window-bar")).toBeVisible();
      await expect(
        appWindow.getByRole("complementary", { name: "App sidebar" })
      ).toBeVisible();
      await expect(
        appWindow.getByRole("button", { exact: true, name: "Account" })
      ).toHaveAttribute("aria-current", "page");
      await expect(
        appWindow
          .getByTestId("comma-window-bar")
          .getByRole("button", { exact: true, name: "New tab" })
      ).toBeVisible();
      await settingsCard.evaluate((card) =>
        Promise.allSettled(
          card.getAnimations({ subtree: true }).map((animation) => animation.finished)
        )
      );
      expect(
        await settingsCard.evaluate(
          (card) =>
            new Promise<{
              hasContent: boolean;
              hasSections: boolean;
              insideWindow: boolean;
              overPanel: boolean;
            }>((done) => {
              const read = () => {
                const panelEl = document.querySelector<HTMLElement>(".comma-content");
                if (!panelEl) return undefined;
                const panel = panelEl.getBoundingClientRect();
                const rect = card.getBoundingClientRect();
                return {
                  hasContent:
                    card.querySelector('[data-slot="settings-content"]') !== null,
                  hasSections: card.querySelector(".comma-settings-sidebar") !== null,
                  insideWindow: rect.top >= 0 && rect.bottom <= window.innerHeight,
                  overPanel: rect.width < panel.width,
                };
              };
              const check = () => {
                const value = read();
                if (
                  value &&
                  value.hasContent &&
                  value.hasSections &&
                  value.insideWindow &&
                  value.overPanel
                ) {
                  cleanup();
                  done(value);
                }
              };
              const resizeObserver = new ResizeObserver(check);
              const mutationObserver = new MutationObserver(check);
              const cleanup = () => {
                resizeObserver.disconnect();
                mutationObserver.disconnect();
              };
              resizeObserver.observe(card);
              mutationObserver.observe(card, {
                attributes: true,
                childList: true,
                subtree: true,
              });
              check();
            })
        )
      ).toEqual({
        hasContent: true,
        hasSections: true,
        insideWindow: true,
        overPanel: true,
      });
      await installHomeReturnFrameProbe(appWindow);

      // Home is behind the card the whole time, so dismissing it is the return.
      await appWindow.keyboard.press("Escape");
      await expect(settingsCard).toHaveCount(0);
      await expect(appWindow.getByTestId("home-desk-layout")).toBeVisible();
      await expect(routerColumn).toBeVisible();
      await expect(assistantMessage).toBeVisible();
      await expect(routerColumn.getByTestId("chat-empty")).toHaveCount(0);
      await waitForPaintFrames(appWindow);

      const probe = await finishHomeReturnFrameProbe(appWindow);
      expect(probe.homeSurfaceSeen).toBe(true);
      expect(probe.frameSamples).toBeGreaterThanOrEqual(2);
      expect(probe.legacyAddedNodes).toBe(0);
      expect(probe.badFrames).toEqual([]);
    } finally {
      await chatStub.close();
    }
  }
);

test(
  "electron CSP permits the authenticated blob avatar to load",
  { tag: "@shared-app" },
  async ({ sharedElectron: { mainWindow: appWindow, signIn, useApi } }) => {
    useApi(shellSessionStub.server);
    await signIn({ email: SHELL_E2E_EMAIL, userId: shellSessionStub.userId });
    {
      // Both Profile and the rail render the authenticated avatar. Scope each
      // consumer so CSP coverage cannot silently inspect only one of them.
      await openAppSettingsFromRail(appWindow);
      await appWindow.getByRole("button", { exact: true, name: "Profile" }).click();
      const profileAvatar = appWindow
        .getByRole("button", { exact: true, name: "Choose image" })
        .locator('img[alt="Shell Avatar"]');
      const sidebarAvatar = appWindow.locator(
        '.comma-sidebar-body .comma-user-avatar img[alt="Shell Avatar"]'
      );
      for (const avatar of [profileAvatar, sidebarAvatar]) {
        await expect(avatar).toHaveAttribute("src", /^blob:/);
        expect((await waitForImageDimensions(avatar)).width).toBe(1);
      }
      await expect(sidebarAvatar).toHaveCSS("width", "32px");
      await expect(sidebarAvatar).toHaveCSS("height", "32px");
    }
  }
);
