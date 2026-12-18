import { type ElectronApplication, type Page } from "@playwright/test";
import { electron, expect, test } from "./electron-test";
import { closeElectronWindow } from "./electron-operations";
import type { IncomingMessage, ServerResponse } from "node:http";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { findElectronWindowByNativeRole } from "../src/test-support/electron-native-window";
import { startSessionProjectionStub } from "../../../e2e/helpers/session-fixture";
import { closeElectronTestApp } from "./close-electron-test-app";
import { waitForFileCondition } from "./e2e-wait-helpers";

const electronAppDir = resolve(process.cwd(), "apps/electron");
const electronMain = resolve(electronAppDir, ".vite/build/main.js");
const ONBOARDING_E2E_EMAIL = "onboarding-window-e2e@example.com";
const ONBOARDING_E2E_TOKEN = "comma_sess_onboarding_window_e2e";
const workspace = { group_id: "grp_onboarding", id: "wsp_onboarding", name: "Home" };
const linear = {
  brand: "linear",
  category: "Integrations",
  id: "linear",
  installed: false,
  locked: false,
  mcps: [],
  name: "Linear",
  skills: [],
  summary: "Plan product work",
};
let sessionStub: Awaited<ReturnType<typeof startSessionProjectionStub>>;

test.describe("onboarding window", () => {
  let testDirectory: string;

  test.beforeAll(async () => {
    sessionStub = await startSessionProjectionStub({
      email: ONBOARDING_E2E_EMAIL,
      handleRequest: answerOnboardingRequest,
    });
  });

  test.afterAll(async () => {
    await sessionStub.close();
  });

  test.beforeEach(async () => {
    testDirectory = await mkdtemp(join(tmpdir(), "comma-onboarding-window-e2e-"));
  });

  test.afterEach(async () => {
    await rm(testDirectory, { force: true, recursive: true });
  });

  test(
    "opens on first launch before the main window, holds the product under it, and closes as completed",
    { tag: "@mac" },
    async () => {
      // A fresh profile: this account has not finished the onboarding here.
      const userDataPath = join(testDirectory, "user-data");
      const app = await electron.launch({
        args: [electronMain, "--lang=en-US", `--user-data-dir=${userDataPath}`],
        cwd: electronAppDir,
        env: electronEnv(),
      });

      try {
        const mainWindow = await findElectronWindowByNativeRole(app, "main-window");
        await mainWindow.waitForLoadState("domcontentloaded");

        // The main window presents the onboarding in its own window, by itself,
        // instead of covering its product with the overlay.
        const onboarding = await findElectronWindowByNativeRole(
          app,
          "onboarding-window",
          30_000
        );
        await expect(
          onboarding.getByRole("dialog", { name: "Welcome to Comma" })
        ).toBeVisible();
        // On first launch the onboarding comes before the product: the main
        // window loads hidden and shows only once the onboarding has closed.
        expect(await waitForMainWindowVisible(app, false)).toBe(false);
        // Its intro sound starts as it opens, without waiting for a press: the
        // window's autoplay policy lets it play. Whether it is heard depends on
        // the machine having an output device, which CI runners lack.
        const introAudio = onboarding.locator(".comma-onboarding audio");
        await expect(introAudio).toBeAttached();
        expect(
          await introAudio.evaluate((audio: HTMLAudioElement) => {
            if (!audio.paused) return true;
            return new Promise<boolean>((done) => {
              const onPlay = () => {
                if (audio.paused) return;
                audio.removeEventListener("play", onPlay);
                audio.removeEventListener("playing", onPlay);
                done(true);
              };
              audio.addEventListener("play", onPlay);
              audio.addEventListener("playing", onPlay);
              if (!audio.paused) onPlay();
            });
          })
        ).toBe(true);
        await expect(mainWindow.getByTestId("comma-window-bar-search")).toBeVisible();
        await expect(
          mainWindow.getByRole("dialog", { name: "Welcome to Comma" })
        ).toHaveCount(0);
        // Presenting again brings the open window forward instead of a second one.
        const lease = await signedInLease(mainWindow);
        await expect(presentOnboardingWindow(mainWindow, lease)).resolves.toEqual({
          presented: true,
        });
        expect(await onboardingWindowCount(app)).toBe(1);

        // The product under it stands down: its Search shortcut stays shut, and
        // Home holds its surface back so nothing shows through the onboarding.
        const hero = mainWindow.getByTestId("home-first-principles");
        await expect(hero).toHaveCSS("opacity", "0");
        await pressSearchShortcut(mainWindow);
        await mainWindow.waitForTimeout(300);
        await expect(
          mainWindow.getByRole("dialog", { name: "Search Comma" })
        ).toHaveCount(0);

        // A transparent sheet over the display that holds the main window, from
        // below its menu bar to its bottom edge, so it covers the Dock. It sits
        // above the Dock only while Comma is the active app; otherwise it is at
        // the normal level, so the browser and System Settings come in front.
        const placement = await app.evaluate(({ BrowserWindow, screen }) => {
          const windows = BrowserWindow.getAllWindows();
          const sheet = windows.find((window) =>
            window.webContents.getURL().includes("#/onboarding")
          );
          const main = windows.find(
            (window) => !window.webContents.getURL().includes("#/")
          );
          if (!sheet || !main)
            throw new Error("The onboarding or main window is missing.");
          const display = screen.getDisplayMatching(main.getBounds());
          return {
            active: BrowserWindow.getFocusedWindow() !== null,
            alwaysOnTop: sheet.isAlwaysOnTop(),
            bounds: sheet.getBounds(),
            display: { bounds: display.bounds, workArea: display.workArea },
            movable: sheet.isMovable(),
            resizable: sheet.isResizable(),
          };
        });
        const { bounds: display, workArea } = placement.display;
        expect(placement.bounds).toEqual({
          height: display.y + display.height - workArea.y,
          width: display.width,
          x: display.x,
          y: workArea.y,
        });
        expect(placement).toMatchObject({
          alwaysOnTop: placement.active,
          movable: false,
          resizable: false,
        });
        // The page paints nothing of its own: the desktop shows through.
        await expect(onboarding.locator("html")).toHaveCSS(
          "background-color",
          "rgba(0, 0, 0, 0)"
        );
        await expect(onboarding.locator("body")).toHaveCSS(
          "background-color",
          "rgba(0, 0, 0, 0)"
        );

        // A failed plugin authorization reports through a toast, which stays
        // in the sheet: the sheet covers the Dock, so all of it is usable. Start
        // ends the intro once the screen has dimmed. While Comma talks, the
        // full-window Continue brings the rest of the greeting and the apps
        // card at once, as a person's click does.
        await onboarding.getByRole("button", { name: "Start", exact: true }).click();
        await onboarding.getByRole("button", { name: "Continue", exact: true }).click();
        await onboarding.getByRole("button", { name: "Connect Linear" }).click();
        const toast = onboarding
          .locator("[data-sonner-toast]")
          .filter({ hasText: "Couldn’t connect the app." });
        await expect(toast).toBeVisible();
        // How far the toast reaches past the sheet, once it has slid in.
        expect(
          await toast.evaluate(async (element) => {
            const overflow = () => {
              const box = element.getBoundingClientRect();
              return Math.max(box.bottom - innerHeight, box.right - innerWidth);
            };
            await Promise.allSettled(
              element
                .getAnimations({ subtree: true })
                .map((animation) => animation.finished)
            );
            const initial = overflow();
            if (initial <= 0) return initial;
            return new Promise<number>((done) => {
              const check = () => {
                const value = overflow();
                if (value <= 0) {
                  cleanup();
                  done(value);
                }
              };
              const resizeObserver = new ResizeObserver(check);
              const mutationObserver = new MutationObserver(check);
              const cleanup = () => {
                resizeObserver.disconnect();
                mutationObserver.disconnect();
                element.removeEventListener("transitionend", check);
                element.removeEventListener("animationend", check);
              };
              resizeObserver.observe(element);
              mutationObserver.observe(element, {
                attributes: true,
                attributeFilter: ["style", "class", "data-mounted", "data-expanded"],
              });
              element.addEventListener("transitionend", check);
              element.addEventListener("animationend", check);
              check();
            });
          })
        ).toBeLessThanOrEqual(0);

        // Closing the window by hand (⌘W) closes the onboarding: Main records
        // it as completed for this account, and the product takes its
        // shortcuts back. The hero returns; the composer is not forced focus.
        expect(await closeElectronWindow(app, onboarding)).toBe("closed");
        expect(await onboardingWindowCount(app)).toBe(0);
        expect(await waitForMainWindowVisible(app, true)).toBe(true);
        expect(
          await waitForCompletedUserId(userDataPath, sessionStub.userId)
        ).toContain(sessionStub.userId);
        await expect(hero).toHaveCSS("opacity", "1");
        await expect(homeComposer(mainWindow)).not.toBeFocused();
        await pressSearchShortcut(mainWindow);
        await expect(
          mainWindow.getByRole("dialog", { name: "Search Comma" })
        ).toBeVisible();
        await mainWindow.keyboard.press("Escape");

        // General's Replay onboarding forgets that completion: Settings closes,
        // and the main window presents the onboarding again and steps aside for
        // it, as after a sign-in. Its renderer closes the window after the exit
        // of a Start chatting, and the main window comes back on Home's composer.
        await mainWindow.getByRole("button", { exact: true, name: "Account" }).click();
        await mainWindow
          .getByRole("menuitem", { exact: true, name: "Settings" })
          .click();
        const settings = mainWindow.getByRole("dialog", { name: "Settings sections" });
        await expect(settings).toBeVisible();
        await mainWindow
          .locator('[data-setting-id="app.onboarding.replay"]')
          .getByRole("button", { exact: true, name: "Replay" })
          .click();
        await expect(settings).toBeHidden();
        const replay = await findElectronWindowByNativeRole(
          app,
          "onboarding-window",
          30_000
        );
        await expect(hero).toHaveCSS("opacity", "0");
        expect(await waitForMainWindowVisible(app, false)).toBe(false);
        const replayClosed = replay.waitForEvent("close");
        await replay.evaluate(() => {
          // Main destroys the window as soon as it answers.
          void (
            globalThis as typeof globalThis & {
              commaNative: {
                onboarding: {
                  closeWindow(input: Record<string, never>): Promise<void>;
                };
              };
            }
          ).commaNative.onboarding.closeWindow({});
        });
        await replayClosed;
        expect(await onboardingWindowCount(app)).toBe(0);
        expect(await waitForMainWindowVisible(app, true)).toBe(true);
        // Main records the completion for the user it presented the window to.
        expect(
          await waitForCompletedUserId(userDataPath, sessionStub.userId)
        ).toContain(sessionStub.userId);
        await expect(homeComposer(mainWindow)).toBeFocused();
        await expect(hero).toHaveCSS("opacity", "1");
      } finally {
        await closeElectronTestApp(app);
      }
    }
  );
});

function answerOnboardingRequest(
  request: IncomingMessage,
  response: ServerResponse,
  path: string
) {
  const answer = (body: unknown, status = 200) => {
    response.writeHead(status, { "content-type": "application/json" });
    response.end(JSON.stringify(body));
    return true;
  };
  if (request.method === "POST" && path === "/v1/comma/me/bootstrap") {
    return answer({ status: "ready", workspace });
  }
  if (
    request.method === "GET" &&
    path === `/v1/comma/workspaces/${workspace.id}/plugins`
  ) {
    return answer({ data: [linear], next_cursor: null });
  }
  if (
    request.method === "POST" &&
    path === `/v1/comma/workspaces/${workspace.id}/plugins/linear/install`
  ) {
    return answer({ error: "install_failed" }, 500);
  }
  return false;
}

function electronEnv() {
  const {
    COMMA_ELECTRON_STARTUP_SESSION_TOKEN: _sessionToken,
    ELECTRON_RUN_AS_NODE: _electronRunAsNode,
    ...env
  } = process.env;
  return {
    ...env,
    COMMA_API_BASE_URL: sessionStub.baseUrl,
    COMMA_ELECTRON_STARTUP_SESSION_EMAIL: ONBOARDING_E2E_EMAIL,
    COMMA_ELECTRON_STARTUP_SESSION_TOKEN: ONBOARDING_E2E_TOKEN,
    NODE_ENV: "test",
  };
}

type RendererNative = typeof globalThis & {
  commaNative: {
    appPreferences: {
      update(input: {
        clientSettings: { onboardingCompletedUserIds: string[] };
      }): Promise<unknown>;
    };
    onboarding: {
      presentWindow(input: { session: unknown }): Promise<{ presented: boolean }>;
    };
    session: {
      state: {
        get(): Promise<{
          authority: { authorityInstanceId: string };
          generation: number;
          phase: string;
          session: { audience: string; sessionId: string } | null;
        }>;
        subscribe(
          listener: (snapshot: {
            authority: { authorityInstanceId: string };
            generation: number;
            phase: string;
            session: { audience: string; sessionId: string } | null;
          }) => void
        ): () => void;
      };
    };
  };
};

async function signedInLease(page: Page) {
  return page.evaluate(
    () =>
      new Promise<unknown>((done) => {
        const bridge = (globalThis as RendererNative).commaNative.session.state;
        let settled = false;
        const stop = bridge.subscribe((snapshot) => {
          if (settled || snapshot.phase !== "signed_in" || !snapshot.session) return;
          settled = true;
          queueMicrotask(() => stop());
          done({
            audience: snapshot.session.audience,
            authorityInstanceId: snapshot.authority.authorityInstanceId,
            generation: snapshot.generation,
            sessionId: snapshot.session.sessionId,
          });
        });
      })
  );
}

// The call the main window's onboarding host makes for an account that has
// not finished the onboarding on this device.
function presentOnboardingWindow(page: Page, session: unknown) {
  return page.evaluate(
    (lease) =>
      (globalThis as RendererNative).commaNative.onboarding.presentWindow({
        session: lease,
      }),
    session
  );
}

function homeComposer(page: Page) {
  return page
    .getByRole("region", { name: "Content" })
    .getByRole("textbox", { name: "AI prompt" });
}

function pressSearchShortcut(page: Page) {
  return page.keyboard.press(
    process.platform === "darwin" ? "Meta+KeyK" : "Control+KeyK"
  );
}

/** Waits for the main window (the one with no hash route) to reach `expected` visibility. */
function waitForMainWindowVisible(app: ElectronApplication, expected: boolean) {
  return app.evaluate(({ BrowserWindow }, wantVisible) => {
    const main = BrowserWindow.getAllWindows().find(
      (window) => !window.webContents.getURL().includes("#/")
    );
    if (!main) return false;
    if (main.isVisible() === wantVisible) return main.isVisible();
    return new Promise<boolean>((done) => {
      const cleanup = () => {
        if (wantVisible) main.off("show", onChange);
        else main.off("hide", onChange);
        main.off("closed", onClosed);
      };
      const onChange = () => {
        if (main.isVisible() !== wantVisible) return;
        cleanup();
        done(main.isVisible());
      };
      const onClosed = () => {
        cleanup();
        done(false);
      };
      if (wantVisible) main.on("show", onChange);
      else main.on("hide", onChange);
      main.on("closed", onClosed);
      if (main.isVisible() === wantVisible) {
        cleanup();
        done(main.isVisible());
      }
    });
  }, expected);
}

function onboardingWindowCount(app: ElectronApplication) {
  return app.evaluate(
    ({ BrowserWindow }) =>
      BrowserWindow.getAllWindows().filter((window) =>
        window.webContents.getURL().includes("#/onboarding")
      ).length
  );
}

function waitForCompletedUserId(userDataPath: string, userId: string) {
  const preferencesPath = join(userDataPath, "app-preferences.json");
  return waitForFileCondition(
    preferencesPath,
    () => readCompletedUserIds(userDataPath),
    (ids) => ids.includes(userId)
  );
}

async function readCompletedUserIds(userDataPath: string): Promise<string[]> {
  return readFile(join(userDataPath, "app-preferences.json"), "utf8")
    .then(
      (text) =>
        (
          JSON.parse(text) as {
            clientSettings?: { onboardingCompletedUserIds?: string[] };
          }
        ).clientSettings?.onboardingCompletedUserIds ?? []
    )
    .catch(() => []);
}
