import { expect } from "../../../e2e/helpers/native-expect";
import { closeElectronTestApp } from "./close-electron-test-app";
import { type ElectronApplication, type Page } from "@playwright/test";
import { electron, electronMainOutput, test } from "./electron-test";
import {
  closeElectronWindow,
  destroyElectronWindow,
  hideElectronWindow,
  showElectronWindow,
} from "./electron-operations";
import { build } from "vite";
import {
  createBuiltFixtureServer,
  type BuiltFixtureServer,
} from "../../../e2e/helpers/built-fixture";
import tailwindcss from "@tailwindcss/vite";
import localGroupSelectors from "../../../vite/comma-tailwind";
import { mkdtemp, rm } from "node:fs/promises";
import { builtinModules } from "node:module";
import { tmpdir } from "node:os";
import { resolve, join } from "node:path";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { once } from "node:events";
import {
  MAIN_UNCAUGHT_EXCEPTION_EXIT_CODE,
  MAIN_UNCAUGHT_EXCEPTION_LINE,
} from "../src/main/e2e-shutdown-report";
import type {
  compressionScenario,
  stereoCompressionScenario,
} from "./fixtures/meeting-recorder/compression";
import type { MeetingRecorderValue as MeetingRecorderState } from "@comma/core";
import { findElectronWindowByNativeRole } from "../src/test-support/electron-native-window";

const clients = process.cwd();
const fixture = resolve(clients, "apps/electron/e2e/fixtures/meeting-recorder");
const aliases = Object.fromEntries(
  [
    ["@comma/app/styles.css", "packages/app/src/styles.css"],
    ["@comma/i18n/messages", "packages/i18n/src/paraglide/messages.js"],
    ["@comma/i18n/react", "packages/i18n/src/react.tsx"],
    ["@comma/i18n", "packages/i18n/src/index.ts"],
    ["@comma/native-bridge", "packages/native-bridge/src/index.ts"],
    ["@comma/session-contract", "packages/session-contract/src/index.ts"],
    ["@comma/ui/styles.css", "packages/ui/src/styles.css"],
    ["@comma/ui", "packages/ui/src"],
  ].map(([name, path]) => [name!, resolve(clients, path!)])
);
let output: string;
let server: BuiltFixtureServer;
// Waits for all the work, then fails with the first failure: afterAll then
// closes what started and removes no file that work still writes.
async function settleAll(work: Promise<unknown>[]): Promise<void> {
  const failed = (await Promise.allSettled(work)).find(
    (result): result is PromiseRejectedResult => result.status === "rejected"
  );
  if (failed) throw failed.reason;
}
test.beforeAll(async () => {
  output = await mkdtemp(join(tmpdir(), "comma-recorder-desktop-e2e-"));
  // The two bundles write different files and the fixture server builds into
  // a directory of its own, so all three build at once.
  const bundles = [
    [join(fixture, "main.ts"), "main.cjs"],
    [resolve(clients, "apps/electron/src/preload/index.ts"), "preload.cjs"],
  ].map(([entry, name]) =>
    build({
      configFile: false,
      logLevel: "error",
      resolve: { alias: aliases },
      build: {
        outDir: output,
        emptyOutDir: false,
        minify: false,
        lib: { entry: entry!, formats: ["cjs"], fileName: () => name! },
        rolldownOptions: {
          platform: "node",
          external: (id: string) =>
            id === "electron" ||
            id.startsWith("@recappi/") ||
            id.startsWith("node:") ||
            builtinModules.includes(id),
        },
      },
    })
  );
  // Assigned as soon as it starts, so afterAll closes it even when a bundle fails.
  const fixtureServer = createBuiltFixtureServer({
    configFile: false,
    root: fixture,
    logLevel: "error",
    resolve: { alias: aliases },
    // Match the source fixture’s development React and unoptimized CSS.
    define: { "process.env.NODE_ENV": JSON.stringify("development") },
    plugins: [tailwindcss({ optimize: false }), localGroupSelectors()],
    oxc: { jsx: { runtime: "automatic" } },
    server: { host: "127.0.0.1", port: 0, fs: { allow: [clients] } },
  }).then((started) => (server = started));
  await settleAll([...bundles, fixtureServer]);
});
test.afterAll(async () => {
  await server?.close();
  if (output) await rm(output, { recursive: true, force: true });
});
// beforeAll builds the recorder fixture; the file's tests stay on one worker
// so that happens once.
test.describe.configure({ mode: "default" });

declare global {
  var commaSitePermissionMenuPresentationCallsForE2e:
    | { show: number; showInactive: number }
    | undefined;
  var commaSitePermissionMenuWaitersForE2e:
    | {
        waitForHidden(): Promise<boolean>;
        waitForShowCount(
          expected: number
        ): Promise<{ show: number; showInactive: number }>;
      }
    | undefined;
  var recorderFixture: {
    websitePermissions(): {
      prompt?: { origin: string; media: string[] };
      settings?: { origin: string; choices: { microphone: string; camera: string } };
    };
    /** Runs `change` on Main's next turn, never inside Main code that is running (as the seams that change Main do). */
    onMainTurn<A>(change: () => A): Promise<Awaited<A>>;
    respondWebsitePermission(choice: "ask" | "allow" | "block"): Promise<void>;
    changeWebsitePermission(choice: "ask" | "allow" | "block"): Promise<void>;
    resetWebsitePermissions(): Promise<void>;
    browserMeeting(
      action: "open" | "tick" | "close",
      tab?: string
    ): Promise<import("@comma/native-bridge").MeetingPresenceState>;
    startedSource(): import("@comma/native-bridge").AudioCaptureSource | undefined;
    compressionScenario: typeof compressionScenario;
    stereoCompressionScenario: typeof stereoCompressionScenario;
    visibilityTimeline(): unknown[];
    join(): Promise<void>;
    counts(): { starts: number; stops: number };
    finish(): Promise<void>;
    taskEvents(): string[];
    taskTitles(): string[];
    state(): Promise<MeetingRecorderState>;
    waitForCounts(expected: {
      starts?: number;
      stops?: number;
    }): Promise<{ starts: number; stops: number }>;
    waitForFirstRecorderPaint(): Promise<boolean>;
    waitForRecorderBounds(expected: {
      approxHeight?: number;
      approxWidth?: number;
      maxHeight?: number;
      minHeight?: number;
      withinWorkArea?: boolean;
    }): Promise<{ x: number; y: number; width: number; height: number }>;
    waitForRecorderVisible(expected: boolean): Promise<boolean>;
    waitForState(expected: {
      browserTabId?: string;
      clientVisible?: boolean;
      phase?: string;
    }): Promise<MeetingRecorderState>;
    waitForWebContents(match: {
      prefix?: string;
      requireLoaded?: boolean;
      suffix?: string;
    }): Promise<boolean>;
    waitForWebsitePermissions(match: {
      hasPrompt?: boolean;
      hasSettings?: boolean;
    }): Promise<{
      prompt?: { origin: string; media: string[] };
      settings?: { origin: string; choices: { microphone: string; camera: string } };
    }>;
  };
}
/** Preserve fixture-only evidence before finally closes Electron on a failed assertion. */
async function attachRecorderDiagnostics(app: ElectronApplication) {
  const native = await app
    .evaluate(async ({ BrowserWindow }) => ({
      state: await globalThis.recorderFixture.state(),
      visibilityTimeline: globalThis.recorderFixture.visibilityTimeline(),
      windows: BrowserWindow.getAllWindows().map((window) => ({
        id: window.id,
        visible: window.isVisible(),
        minimized: window.isMinimized(),
        focused: window.isFocused(),
        url: window.webContents.getURL(),
      })),
    }))
    .catch((error: unknown) => String(error));
  const renderers = await Promise.all(
    app.windows().map(async (page) => ({
      url: page.url(),
      snapshot: await page
        .evaluate(() => {
          const diagnostics = (
            window as unknown as {
              recorderDiagnostics?: () => unknown;
            }
          ).recorderDiagnostics;
          return { fixture: diagnostics?.(), body: document.body.innerText };
        })
        .catch((error: unknown) => String(error)),
    }))
  );
  await test.info().attach("recorder-diagnostics", {
    body: JSON.stringify({ native, renderers }, null, 2),
    contentType: "application/json",
  });
}
test("website permissions ask before media access and can be reset from the address bar", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const app = await electron.launch({
    args: [
      join(output, "main.cjs"),
      `--user-data-dir=${join(output, "website-permissions")}`,
    ],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_BASELINE: "0",
    },
  });
  try {
    const client = await findElectronWindowByNativeRole(app, "main-window");
    await client.waitForLoadState("domcontentloaded");
    await app.evaluate(() => globalThis.recorderFixture.browserMeeting("open"));
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForWebContents({
          prefix: "https://meet.google.com/",
          requireLoaded: true,
        })
      )
    ).toBe(true);
    // The camera: an allowed microphone opens the macOS audio stack (CoreAudio's
    // coreaudiod connection) even for Chromium's fake input, which took 17-67 s
    // on a loaded Mac. The fake camera never leaves Chromium. Microphone and
    // camera share the permission path; unit tests cover the media mapping.
    const requestCamera = () =>
      app.evaluate(async ({ webContents }) => {
        const page = webContents
          .getAllWebContents()
          .find((contents) =>
            contents.getURL().startsWith("https://meet.google.com/")
          )!;
        return page.executeJavaScript(
          `navigator.mediaDevices.getUserMedia({ video: true }).then(stream => {
            const tracks = stream.getVideoTracks();
            const live = tracks.length === 1 && tracks[0].readyState === "live";
            stream.getTracks().forEach(track => track.stop());
            return live ? "allowed" : "invalid-video-track";
          }, error => error.name)`
        );
      });
    const first = requestCamera();
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForWebsitePermissions({ hasPrompt: true })
      )
    ).toMatchObject({
      prompt: { origin: "https://meet.google.com", media: ["camera"] },
    });
    await app.evaluate(() =>
      globalThis.recorderFixture.respondWebsitePermission("block")
    );
    expect(await first).toBe("NotAllowedError");
    expect(await requestCamera()).toBe("NotAllowedError");
    await openSitePermissions(client);
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForWebsitePermissions({ hasSettings: true })
      )
    ).toMatchObject({
      settings: {
        origin: "https://meet.google.com",
        choices: { microphone: "ask", camera: "block" },
      },
    });
    await app.evaluate(() => globalThis.recorderFixture.resetWebsitePermissions());
    const second = requestCamera();
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForWebsitePermissions({ hasPrompt: true })
      )
    ).toMatchObject({ prompt: { media: ["camera"] } });
    await app.evaluate(() =>
      globalThis.recorderFixture.respondWebsitePermission("allow")
    );
    expect(await second).toBe("allowed");
    expect(await requestCamera()).toBe("allowed");
    await openSitePermissions(client);
    await app.evaluate(() =>
      globalThis.recorderFixture.changeWebsitePermission("block")
    );
    expect(await requestCamera()).toBe("NotAllowedError");
  } finally {
    await closeElectronTestApp(app);
  }
});

test("in-app Meet starts the recorder only after joining, including with no microphone", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const app = await electron.launch({
    args: [
      join(output, "main.cjs"),
      `--user-data-dir=${join(output, "browser-meeting")}`,
    ],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_BASELINE: "0",
    },
  });
  try {
    const client = await findElectronWindowByNativeRole(app, "main-window");
    await client.waitForLoadState("domcontentloaded");
    expect(
      (await app.evaluate(() => globalThis.recorderFixture.browserMeeting("open")))
        .meetings
    ).toEqual([]);
    expect(await app.evaluate(() => globalThis.recorderFixture.counts())).toEqual({
      starts: 0,
      stops: 0,
    });
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForWebContents({
          prefix: "https://meet.google.com/",
        })
      )
    ).toBe(true);
    // Interact with the actual sandboxed WebContentsView, rather than publishing
    // a fake meeting directly to the recorder owner.
    const joinTab = async (room: string) => {
      expect(
        await app.evaluate(
          (_, targetRoom) =>
            globalThis.recorderFixture.waitForWebContents({ suffix: targetRoom }),
          room
        )
      ).toBe(true);
      await app.evaluate(async ({ webContents }, targetRoom) => {
        const page = webContents
          .getAllWebContents()
          .find((w) => w.getURL().endsWith(targetRoom))!;
        await page.executeJavaScript("document.getElementById('join').click()");
      }, room);
      return app.evaluate(() => globalThis.recorderFixture.browserMeeting("tick"));
    };
    await joinTab("abc-defg-hij");
    expect(
      (await app.evaluate(() => globalThis.recorderFixture.browserMeeting("tick")))
        .meetings
    ).toMatchObject([{ name: "Google Meet", browserTabId: "meet", status: "active" }]);
    await expect(client.locator('[data-slot="meeting-recording-block"]')).toBeVisible();
    // A WebContentsView paints above DOM, regardless of z-index. Dragging the
    // client controls toward it must keep the whole card in the content area.
    const card = client.locator('[data-slot="meeting-recording-block"]');
    const cardBounds = (await card.boundingBox())!;
    const viewport = await client.evaluate(() => ({
      width: innerWidth,
      height: innerHeight,
    }));
    await client.mouse.move(cardBounds.x + 100, cardBounds.y + 20);
    await client.mouse.down();
    await client.mouse.move(viewport.width - 20, viewport.height / 2, { steps: 10 });
    await client.mouse.up();
    const expectContained = async () => {
      await expect
        .poll(async () => {
          const box = (await card.boundingBox())!;
          const area = (await client
            .getByTestId("recorder-content-area")
            .boundingBox())!;
          return box.x >= area.x + 7 && box.x + box.width <= area.x + area.width - 7;
        })
        .toBe(true);
    };
    await expectContained();
    await client.getByTestId("recorder-content-area").evaluate((element) => {
      element.style.width = "45vw";
    });
    await expectContained();
    await card.getByRole("button", { name: "Pause", exact: true }).click();
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForState({ phase: "paused" })
      )
    ).toMatchObject({ phase: "paused" });
    await card.getByRole("button", { name: "Resume", exact: true }).click();

    expect(
      await app.evaluate(() => globalThis.recorderFixture.startedSource())
    ).toEqual({ kind: "system" });
    expect(await app.evaluate(() => globalThis.recorderFixture.counts())).toEqual({
      starts: 1,
      stops: 0,
    });
    await app.evaluate(() =>
      globalThis.recorderFixture.browserMeeting("open", "second")
    );
    expect((await joinTab("klm-nopq-rst")).meetings).toHaveLength(2);
    expect(await app.evaluate(() => globalThis.recorderFixture.state())).toMatchObject({
      phase: "recording",
      meeting: { browserTabId: "meet" },
    });
    expect(await app.evaluate(() => globalThis.recorderFixture.counts())).toEqual({
      starts: 1,
      stops: 0,
    });
    // Closing another meeting cannot stop the current one.
    expect(
      (
        await app.evaluate(() =>
          globalThis.recorderFixture.browserMeeting("close", "second")
        )
      ).meetings
    ).toHaveLength(1);
    expect(await app.evaluate(() => globalThis.recorderFixture.state())).toMatchObject({
      phase: "recording",
      meeting: { browserTabId: "meet" },
    });
    await app.evaluate(() =>
      globalThis.recorderFixture.browserMeeting("open", "second")
    );
    await joinTab("klm-nopq-rst");
    const desktop = await findElectronWindowByNativeRole(
      app,
      "meeting-recorder-window"
    );
    await desktop.getByRole("button", { name: "Stop", exact: true }).click();
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForCounts({ starts: 1, stops: 1 })
      )
    ).toEqual({ starts: 1, stops: 1 });
    await app.evaluate(() => globalThis.recorderFixture.finish());
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForState({
          phase: "detected",
          browserTabId: "second",
        })
      )
    ).toMatchObject({ phase: "detected", meeting: { browserTabId: "second" } });
    expect(await app.evaluate(() => globalThis.recorderFixture.counts())).toEqual({
      starts: 1,
      stops: 1,
    });
    await desktop.getByRole("button", { name: "Start recording", exact: true }).click();
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForCounts({ starts: 2, stops: 1 })
      )
    ).toEqual({ starts: 2, stops: 1 });
    await app.evaluate(() => globalThis.recorderFixture.browserMeeting("close"));
    expect(await app.evaluate(() => globalThis.recorderFixture.state())).toMatchObject({
      phase: "recording",
      meeting: { browserTabId: "second" },
    });
    await app.evaluate(async ({ webContents }) => {
      const page = webContents
        .getAllWebContents()
        .find((w) => w.getURL().endsWith("klm-nopq-rst"))!;
      await page.executeJavaScript("document.getElementById('leave').click()");
    });
    expect(
      (await app.evaluate(() => globalThis.recorderFixture.browserMeeting("tick")))
        .meetings
    ).toEqual([]);
  } finally {
    await closeElectronTestApp(app);
  }
});

for (const dockVisible of [true, false]) {
  test(
    `desktop recorder preserves Dock visibility: ${dockVisible}`,
    { tag: "@mac" },
    async () => {
      test.skip(process.platform !== "darwin", "Dock visibility is macOS-only.");
      const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
      const app = await electron.launch({
        ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
          ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
          : {}),
        args: [
          join(output, "main.cjs"),
          `--user-data-dir=${join(output, `dock-${dockVisible}`)}`,
        ],
        env: {
          ...env,
          NODE_ENV: "test",
          COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
          COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
          COMMA_RECORDER_FIXTURE_BASELINE: "0",
        },
        // A regular app starts with its Dock icon; the hidden case starts
        // without it. Given at launch: macOS reports no end of the transform
        // of a running app, and dock.show() on a visible, active app can
        // block Electron's main thread on a CI desktop.
        main: dockVisible
          ? undefined
          : { beforeApp: ({ app: nativeApp }) => nativeApp.dock!.hide() },
      });
      try {
        await findElectronWindowByNativeRole(app, "main-window");
        expect(
          await app.evaluate(({ app: nativeApp }) => nativeApp.dock!.isVisible())
        ).toBe(dockVisible);
        await app.evaluate(() => globalThis.recorderFixture.join());
        const desktop = await findElectronWindowByNativeRole(
          app,
          "meeting-recorder-window"
        );
        await expect(desktop.getByTestId("desktop-meeting-recorder")).toHaveAttribute(
          "data-phase",
          "recording"
        );
        const recorderWindow = await app.browserWindow(desktop);
        expect(
          await app.evaluate(() =>
            globalThis.recorderFixture.waitForRecorderVisible(true)
          )
        ).toBe(true);
        expect(
          await app.evaluate(({ app: nativeApp }) => nativeApp.dock!.isVisible())
        ).toBe(dockVisible);
        // As the app destroys it: hidden, then destroyed deaf to the window server's late report of the hide.
        await hideElectronWindow(app, recorderWindow);
        await destroyElectronWindow(app, recorderWindow);
        expect(
          await app.evaluate(({ app: nativeApp }) => nativeApp.dock!.isVisible())
        ).toBe(dockVisible);
      } catch (error) {
        await attachRecorderDiagnostics(app);
        throw error;
      } finally {
        await closeElectronTestApp(app);
      }
    }
  );
}

// Electron's own handler shows a modal alert for an uncaught exception, which
// blocks Main: the test would hang on its next call into Main, with no stack.
test("an uncaught exception in the recorder's Main ends it with its stack in the output", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const app = await electron.launch({
    ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
      ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
      : {}),
    args: [join(output, "main.cjs"), `--user-data-dir=${join(output, "uncaught")}`],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_BASELINE: "0",
    },
  });
  // Read now: once Main exits, Playwright disposes the app and `app.process()` throws.
  const child = app.process();
  try {
    await findElectronWindowByNativeRole(app, "main-window");
    const exited =
      child.exitCode === null && child.signalCode === null
        ? once(child, "exit")
        : Promise.resolve();
    await app.evaluate(() => {
      setImmediate(() => {
        throw new Error("recorder fixture: thrown on Main's turn");
      });
    });
    await exited;
    expect(child.exitCode).toBe(MAIN_UNCAUGHT_EXCEPTION_EXIT_CODE);
    expect(electronMainOutput(app)).toContain(
      `${MAIN_UNCAUGHT_EXCEPTION_LINE}\nError: recorder fixture: thrown on Main's turn\n    at `
    );
  } finally {
    if (child.exitCode === null && child.signalCode === null)
      await closeElectronTestApp(app);
  }
});

test("desktop recorder expands on the first forwarded mouse move without pointer-enter", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const app = await electron.launch({
    ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
      ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
      : {}),
    args: [
      join(output, "main.cjs"),
      `--user-data-dir=${join(output, "forwarded-hover")}`,
    ],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_BASELINE: "0",
    },
  });
  try {
    await findElectronWindowByNativeRole(app, "main-window");
    await app.evaluate(() => globalThis.recorderFixture.join());
    const desktop = await findElectronWindowByNativeRole(
      app,
      "meeting-recorder-window"
    );
    const card = desktop.getByTestId("desktop-meeting-recorder");
    await desktop.mouse.move(0, 0);
    await expect(card).toHaveAttribute("data-phase", "recording");
    await expect(card).toHaveAttribute("data-compact", "true");
    // Electron forwards mouse motion while the transparent window ignores
    // clicks. No pointer-enter or second move is required to reveal controls.
    await card.dispatchEvent("mousemove", { bubbles: true, movementX: 1 });
    await expect(card).not.toHaveAttribute("data-compact");
    await expect(card.getByRole("button", { name: "Choose microphone" })).toBeVisible();
    await card.dispatchEvent("mouseout", {
      relatedTarget: await desktop.locator("body").elementHandle(),
    });
    await expect(card).toHaveAttribute("data-compact", "true");
    await card.dispatchEvent("mousemove", { bubbles: true, movementX: 1 });
    await expect(card).not.toHaveAttribute("data-compact");
  } catch (error) {
    await attachRecorderDiagnostics(app);
    throw error;
  } finally {
    await closeElectronTestApp(app);
  }
});

for (const mode of ["reminder", "hidden-auto"] as const) {
  test(`Meeting preferences control both native windows: ${mode}`, async () => {
    const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
    const app = await electron.launch({
      ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
        ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
        : {}),
      args: [join(output, "main.cjs"), `--user-data-dir=${join(output, mode)}`],
      env: {
        ...env,
        NODE_ENV: "test",
        COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
        COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
        COMMA_RECORDER_FIXTURE_BASELINE: "0",
        COMMA_RECORDER_FIXTURE_REMINDER: mode === "reminder" ? "1" : "0",
        COMMA_RECORDER_FIXTURE_HIDE: mode === "hidden-auto" ? "1" : "0",
      },
    });
    try {
      const client = await findElectronWindowByNativeRole(app, "main-window");
      await app.evaluate(() => globalThis.recorderFixture.join());
      const desktop = await findElectronWindowByNativeRole(
        app,
        "meeting-recorder-window"
      );
      const card = desktop.getByTestId("desktop-meeting-recorder");
      const block = client.locator('[data-slot="meeting-recording-block"]');
      if (mode === "reminder") {
        await expect(card).toHaveAttribute("data-phase", "detected");
        await expect(block).toHaveCount(0);
        expect(
          (await app.evaluate(() => globalThis.recorderFixture.counts())).starts
        ).toBe(0);
        await card.getByRole("button", { name: "Start recording" }).click();
      }
      await expect(block).toBeVisible();
      expect(
        await app.evaluate(
          (_, expectedVisible) =>
            globalThis.recorderFixture.waitForRecorderVisible(expectedVisible),
          mode !== "hidden-auto"
        )
      ).toBe(mode !== "hidden-auto");
      await block.getByRole("button", { name: "Pause", exact: true }).click();
      expect(
        (
          await app.evaluate(() =>
            globalThis.recorderFixture.waitForState({ phase: "paused" })
          )
        ).phase
      ).toBe("paused");
      expect(
        (await app.evaluate(() => globalThis.recorderFixture.counts())).stops
      ).toBe(0);
    } finally {
      await closeElectronTestApp(app);
    }
  });
}

for (const resizeDuration of [180, 480] as const) {
  test(`desktop recorder shares capture with client (new meeting${resizeDuration === 180 ? "" : ", slow resize"})`, async () => {
    const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
    const app = await electron.launch({
      // The test is of the recorder's motion: its transitions run.
      motion: "full",
      ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
        ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
        : {}),
      args: [
        join(output, "main.cjs"),
        `--user-data-dir=${join(output, "new")}`,
        // Exercise classic scrollbars even when the host prefers overlay bars.
        // This macOS preference applies only to the fixture process.
        ...(process.platform === "darwin" ? ["-AppleShowScrollBars", "Always"] : []),
      ],
      env: {
        ...env,
        NODE_ENV: "test",
        COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
        COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
        COMMA_RECORDER_FIXTURE_BASELINE: "0",
        COMMA_RECORDER_FIXTURE_DELAY_STATE: "1",
      },
    });
    try {
      const client = await findElectronWindowByNativeRole(app, "main-window");
      await client.waitForLoadState("domcontentloaded");
      await app.evaluate(() => globalThis.recorderFixture.join());
      const desktop = await findElectronWindowByNativeRole(
        app,
        "meeting-recorder-window"
      );
      const rendererErrors: string[] = [];
      desktop.on("pageerror", (error) => rendererErrors.push(error.message));
      const card = desktop.getByTestId("desktop-meeting-recorder");
      await expect(card).toHaveAttribute("data-phase", "recording");
      // A longer CSS lane makes an early native settle reproducible without
      // relying on a busy runner. Keep all geometry tolerances unchanged.
      await card.evaluate((element, duration) => {
        element
          .closest<HTMLElement>(".comma-recorder-motion")!
          .style.setProperty("--resize-dur", `${duration}ms`);
      }, resizeDuration);
      const block = client.locator('[data-slot="meeting-recording-block"]');
      await expect(block).toBeVisible();
      expect(
        await app.evaluate(() => globalThis.recorderFixture.waitForFirstRecorderPaint())
      ).toBe(true);
      const waitForCardWidth = (expected: number) =>
        card.evaluate(
          (element, target) =>
            new Promise<number>((done) => {
              const check = () => {
                const width = element.getBoundingClientRect().width;
                if (width !== target) return;
                observer.disconnect();
                done(width);
              };
              const observer = new ResizeObserver(check);
              observer.observe(element);
              check();
            }),
          expected
        );
      await card.locator(".comma-recorder-copy").hover();
      expect(await waitForCardWidth(370)).toBe(370);
      const nativeBounds = () =>
        app.evaluate(({ BrowserWindow }) =>
          BrowserWindow.getAllWindows()
            .find((w) => w.isAlwaysOnTop())!
            .getBounds()
        );
      expect(
        Math.abs(
          (
            await app.evaluate(() =>
              globalThis.recorderFixture.waitForRecorderBounds({ approxWidth: 418 })
            )
          ).width - 418
        )
      ).toBeLessThanOrEqual(1);
      const initialCardHeight = (await card.boundingBox())!.height;
      expect(
        Math.abs(
          (
            await app.evaluate(
              (_, expectedHeight) =>
                globalThis.recorderFixture.waitForRecorderBounds({
                  approxHeight: expectedHeight,
                }),
              Math.round(initialCardHeight + 48)
            )
          ).height -
            initialCardHeight -
            48
        )
      ).toBeLessThanOrEqual(1);
      // The hover envelope is settled when the OS window has its final width,
      // the renderer has received that viewport and no CSS transition still
      // moves the card. Native resize and the renderer's viewport update are
      // separate steps, so either can trail the other by several frames.
      const expectEnvelopeSettled = async (width: number) => {
        for (;;) {
          const native = await app.evaluate(
            (_, targetWidth) =>
              globalThis.recorderFixture.waitForRecorderBounds({
                approxWidth: targetWidth,
              }),
            width
          );
          const rendererWidth = await desktop.evaluate(
            (targetWidth) =>
              new Promise<number>((done) => {
                const check = () => {
                  if (window.innerWidth !== targetWidth) return;
                  const moving = document
                    .getAnimations()
                    .some(
                      (animation) =>
                        animation instanceof CSSTransition &&
                        animation.playState === "running"
                    );
                  if (moving) {
                    void Promise.allSettled(
                      document
                        .getAnimations()
                        .filter((animation) => animation instanceof CSSTransition)
                        .map((animation) => animation.finished)
                    ).then(check);
                    return;
                  }
                  window.removeEventListener("resize", check);
                  done(window.innerWidth);
                };
                window.addEventListener("resize", check);
                check();
              }),
            native.width
          );
          const after = await nativeBounds();
          if (Math.abs(after.width - width) <= 1 && rendererWidth === after.width) {
            return;
          }
        }
      };
      // Sample the actual card's screen center every paint through both hover
      // directions. Hover never resizes the OS envelope.
      const captureMotion = async (expand: boolean) => {
        // Start from a settled card, so every sampled frame belongs to this
        // transition and maps to the bounds read here.
        await expectEnvelopeSettled(418);
        const before = await nativeBounds();
        await desktop.evaluate(() => {
          const samples: { x: number; y: number; width: number; height: number }[] = [];
          const sampler = { samples, stop: false };
          (window as unknown as { recorderFrames: typeof sampler }).recorderFrames =
            sampler;
          const frame = () => {
            const b = document
              .querySelector('[data-slot="meeting-recorder"]')!
              .getBoundingClientRect();
            samples.push({
              x: b.x + b.width / 2,
              y: b.y + b.height / 2,
              width: window.innerWidth,
              height: window.innerHeight,
            });
            if (!sampler.stop) requestAnimationFrame(frame);
          };
          requestAnimationFrame(frame);
        });
        if (expand) await card.locator(".comma-recorder-copy").hover();
        else await desktop.mouse.move(0, 0);
        // Sample until the transition has finished in both the OS window and
        // the renderer, rather than for a fixed time.
        await expectEnvelopeSettled(418);
        const frames = await desktop.evaluate(
          () =>
            new Promise<{ x: number; y: number; width: number; height: number }[]>(
              (finishFrames) => {
                const sampler = (
                  window as unknown as {
                    recorderFrames: {
                      samples: {
                        x: number;
                        y: number;
                        width: number;
                        height: number;
                      }[];
                      stop: boolean;
                    };
                  }
                ).recorderFrames;
                // Include one more paint of the settled envelope.
                requestAnimationFrame(() => {
                  sampler.stop = true;
                  finishFrames(sampler.samples);
                });
              }
            )
        );
        // Chromium reports screenX/screenY one frame after its viewport resize.
        // Use the OS bounds for each envelope instead of those stale properties.
        const after = await nativeBounds();
        for (const frame of frames) {
          const bounds = frame.width === before.width ? before : after;
          frame.x += bounds.x;
          frame.y += bounds.y;
        }
        expect(
          Math.max(...frames.map((f) => f.x)) - Math.min(...frames.map((f) => f.x)),
          JSON.stringify({ expand, frames })
        ).toBeLessThanOrEqual(1);
        expect(
          Math.max(...frames.map((f) => f.y)) - Math.min(...frames.map((f) => f.y))
        ).toBeLessThanOrEqual(1);
        expect(new Set(frames.map((f) => `${f.width}:${f.height}`)).size).toBe(1);
      };
      await captureMotion(false);
      await captureMotion(true);
      const expandedNative = await nativeBounds();
      await card.getByRole("button", { name: "Choose microphone" }).click();
      await expect(
        desktop.getByRole("menu", { name: "Choose microphone" })
      ).toBeVisible();
      await expect(
        desktop.getByRole("menuitemradio", { name: "Microphone off" })
      ).toBeVisible();
      const menuOpenBounds = await app.evaluate(() =>
        globalThis.recorderFixture.waitForRecorderBounds({
          minHeight: 100,
          maxHeight: 365,
        })
      );
      expect(menuOpenBounds.height).toBeGreaterThan(100);
      expect(menuOpenBounds.height).toBeLessThan(365);
      // Opening a portal reserves only a menu strip, without moving the card on screen.
      const expectedCenterY = expandedNative.y + expandedNative.height / 2;
      expect(
        await card.evaluate(
          (element, target) =>
            new Promise<number>((done) => {
              const check = () => {
                const rect = element.getBoundingClientRect();
                const delta = Math.abs(
                  target.nativeY + rect.y + rect.height / 2 - target.expectedCenterY
                );
                if (delta <= 1) {
                  cleanup();
                  done(delta);
                }
              };
              const resizeObserver = new ResizeObserver(check);
              const mutationObserver = new MutationObserver(check);
              const cleanup = () => {
                resizeObserver.disconnect();
                mutationObserver.disconnect();
                window.removeEventListener("resize", check);
              };
              resizeObserver.observe(element);
              mutationObserver.observe(document.body, {
                attributes: true,
                attributeFilter: ["style", "class"],
                subtree: true,
              });
              window.addEventListener("resize", check);
              check();
            }),
          { expectedCenterY, nativeY: menuOpenBounds.y }
        )
      ).toBeLessThanOrEqual(1);
      await desktop.getByRole("menuitemradio", { name: "Microphone off" }).click();
      await expect(desktop.getByRole("menu")).toHaveCount(0);
      const collapsedAfterMic = await app.evaluate(() =>
        globalThis.recorderFixture.waitForRecorderBounds({
          approxWidth: 418,
          approxHeight: 104,
        })
      );
      expect(Math.abs(collapsedAfterMic.width - 418)).toBeLessThanOrEqual(1);
      expect(Math.abs(collapsedAfterMic.height - 104)).toBeLessThanOrEqual(1);
      await card.locator(".comma-recorder-copy").hover();
      expect(
        Math.abs(
          (
            await app.evaluate(() =>
              globalThis.recorderFixture.waitForRecorderBounds({ approxWidth: 418 })
            )
          ).width - 418
        )
      ).toBeLessThanOrEqual(1);
      await card.getByRole("button", { name: "Stop options" }).click();
      await expect(desktop.getByRole("menu", { name: "Stop options" })).toBeVisible();
      expect(
        (
          await app.evaluate(() =>
            globalThis.recorderFixture.waitForRecorderBounds({ maxHeight: 182 })
          )
        ).height
      ).toBeLessThan(182);
      await desktop.keyboard.press("Escape");
      expect(
        Math.abs(
          (
            await app.evaluate(() =>
              globalThis.recorderFixture.waitForRecorderBounds({ approxHeight: 104 })
            )
          ).height - 104
        )
      ).toBeLessThanOrEqual(1);
      await card.locator(".comma-recorder-copy").hover();
      expect(await waitForCardWidth(370)).toBe(370);
      const expandedBounds = (await card.boundingBox())!;
      await desktop.mouse.down();
      await desktop.mouse.move(1, 1, { steps: 10 });
      await desktop.mouse.up();
      // Edge clamping moves the center just far enough to fit the expanded
      // card. Its later compact shape keeps that center rather than pinning
      // its top-left corner back to 8px as the old anchoring did.
      const clampedBounds = await card.evaluate(
        (element, target) =>
          new Promise<{ height: number; width: number; x: number; y: number }>(
            (done) => {
              const check = () => {
                const rect = element.getBoundingClientRect();
                if (
                  rect.x + rect.width / 2 <= target.maxCenterX &&
                  rect.y + rect.height / 2 <= target.maxCenterY &&
                  rect.x >= 23 &&
                  rect.y >= 23
                ) {
                  cleanup();
                  done({
                    height: rect.height,
                    width: rect.width,
                    x: rect.x,
                    y: rect.y,
                  });
                }
              };
              const resizeObserver = new ResizeObserver(check);
              const mutationObserver = new MutationObserver(check);
              const cleanup = () => {
                resizeObserver.disconnect();
                mutationObserver.disconnect();
                window.removeEventListener("resize", check);
                element.removeEventListener("transitionend", check);
              };
              resizeObserver.observe(element);
              if (element.parentElement) resizeObserver.observe(element.parentElement);
              mutationObserver.observe(document.body, {
                attributes: true,
                attributeFilter: ["style", "class"],
                subtree: true,
              });
              window.addEventListener("resize", check);
              element.addEventListener("transitionend", check);
              check();
            }
          ),
        {
          maxCenterX: expandedBounds.width / 2 + 25,
          maxCenterY: expandedBounds.height / 2 + 25,
        }
      );
      expect(clampedBounds.x + clampedBounds.width / 2).toBeLessThanOrEqual(
        expandedBounds.width / 2 + 25
      );
      expect(clampedBounds.y + clampedBounds.height / 2).toBeLessThanOrEqual(
        expandedBounds.height / 2 + 25
      );
      expect(clampedBounds.x).toBeGreaterThanOrEqual(23);
      expect(clampedBounds.y).toBeGreaterThanOrEqual(23);
      expect(await nativeBounds()).not.toMatchObject({
        x: expandedNative.x,
        y: expandedNative.y,
      });
      // Drive a release beyond the display through the generated renderer capability.
      // Old DOM-only drag left the native window covering the entire work area.
      await desktop.evaluate(async () => {
        const recorder = (
          window as unknown as {
            commaNative: {
              meetingRecorder: {
                dragWindow(input: {
                  phase: "start" | "end";
                  screenX: number;
                  screenY: number;
                }): Promise<void>;
              };
            };
          }
        ).commaNative.meetingRecorder;
        await recorder.dragWindow({ phase: "start", screenX: 0, screenY: 0 });
        await recorder.dragWindow({ phase: "end", screenX: -5000, screenY: 5000 });
      });
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForRecorderBounds({ withinWorkArea: true })
      );
      expect(
        await app.evaluate(({ BrowserWindow, screen }) => {
          const bounds = BrowserWindow.getAllWindows()
            .find((w) => w.isAlwaysOnTop())!
            .getBounds();
          const area = screen.getDisplayMatching(bounds).workArea;
          return (
            bounds.x >= area.x &&
            bounds.y >= area.y &&
            bounds.x + bounds.width <= area.x + area.width &&
            bounds.y + bounds.height <= area.y + area.height
          );
        })
      ).toBe(true);
      await card.locator(".comma-recorder-copy").hover();
      await card.getByRole("button", { name: "Choose microphone" }).click();
      const edgeMenu = desktop.getByRole("menu", { name: "Choose microphone" });
      await expect(edgeMenu).toBeVisible();
      await expect
        .poll(async () => {
          const menu = (await edgeMenu.boundingBox())!;
          const trigger = (await card
            .getByRole("button", { name: "Choose microphone" })
            .boundingBox())!;
          return menu.y >= 0 && menu.y + menu.height <= trigger.y;
        })
        .toBe(true);
      await test.info().attach("recorder-menu-at-screen-edge", {
        body: await desktop.screenshot(),
        contentType: "image/png",
      });
      await desktop.keyboard.press("Escape");
      const denied = await desktop.evaluate(async () => {
        const bridge = (
          window as unknown as {
            commaNative: { audioCapture: { cancel(): Promise<unknown> } };
          }
        ).commaNative;
        try {
          await bridge.audioCapture.cancel();
          return false;
        } catch {
          return true;
        }
      });
      expect(denied).toBe(true);
      const native = await app.evaluate(({ BrowserWindow }) => {
        const window = BrowserWindow.getAllWindows().find((w) => w.isAlwaysOnTop())!;
        return {
          topmost: window.isAlwaysOnTop(),
          transparent: window.getBackgroundColor(),
        };
      });
      expect(native.topmost).toBe(true);
      expect(
        await desktop.evaluate(() => getComputedStyle(document.body).backgroundColor)
      ).toBe("rgba(0, 0, 0, 0)");
      expect(
        await desktop.evaluate(
          () => typeof (window as unknown as { require?: unknown }).require
        )
      ).toBe("undefined");
      await block.getByRole("button", { name: "Pause", exact: true }).click();
      await expect(card).toHaveAttribute("data-phase", "paused");
      await card.getByRole("button", { name: "Resume recording" }).click();
      await expect(block).not.toHaveAttribute("data-paused");
      // The desktop stays visible above other apps while the client is hidden.
      await hideElectronWindow(app, client);
      expect(
        (
          await app.evaluate(() =>
            globalThis.recorderFixture.waitForState({ clientVisible: false })
          )
        ).clientVisible
      ).toBe(false);
      await card.hover();
      await card.getByRole("button", { name: "Stop", exact: true }).click();
      await expect(card).toHaveAttribute("data-phase", "saving");
      await app.evaluate(() => globalThis.recorderFixture.finish());
      expect(
        (
          await app.evaluate(() =>
            globalThis.recorderFixture.waitForState({ phase: "idle" })
          )
        ).phase
      ).toBe("idle");
      expect(
        await app.evaluate(() =>
          globalThis.recorderFixture.state().then((s) => !!s.saved)
        )
      ).toBe(true);
      await showElectronWindow(app, client);
      await expect(client.getByTestId("meeting-recording-saved")).toBeVisible();
      expect(await app.evaluate(() => globalThis.recorderFixture.counts())).toEqual({
        starts: 1,
        stops: 1,
      });
      expect(
        await app.evaluate(() =>
          globalThis.recorderFixture.waitForRecorderVisible(false)
        )
      ).toBe(false);
      expect(rendererErrors).toEqual([]);
    } catch (error) {
      await attachRecorderDiagnostics(app);
      throw error;
    } finally {
      await closeElectronTestApp(app);
    }
  });
}

test("a failed desktop window load prevents automatic capture and reports it in the client", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const app = await electron.launch({
    ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
      ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
      : {}),
    args: [
      join(output, "main.cjs"),
      `--user-data-dir=${join(output, "failed-window")}`,
    ],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_FAIL_WINDOW: "1",
    },
  });
  try {
    const client = await findElectronWindowByNativeRole(app, "main-window");
    await app.evaluate(() => globalThis.recorderFixture.join());
    expect(
      (
        await app.evaluate(() =>
          globalThis.recorderFixture.waitForState({ phase: "error" })
        )
      ).phase
    ).toBe("error");
    await expect(client.locator('[data-slot="meeting-recording-error"]')).toHaveText(
      "Could not open the recording controls. Restart Comma and try again."
    );
    expect(await app.evaluate(() => globalThis.recorderFixture.counts())).toEqual({
      starts: 0,
      stops: 0,
    });
    expect(
      await app.evaluate(({ BrowserWindow }) => BrowserWindow.getAllWindows().length)
    ).toBe(1);
  } catch (error) {
    await attachRecorderDiagnostics(app);
    throw error;
  } finally {
    await closeElectronTestApp(app);
  }
});

test("Comma permission menu stays above the browser and closes on Escape, outside click and navigation", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const app = await electron.launch({
    args: [
      join(output, "main.cjs"),
      `--user-data-dir=${join(output, "comma-permission-menu")}`,
    ],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_BASELINE: "0",
      COMMA_RECORDER_FIXTURE_COMMA_MENU: "1",
    },
  });
  try {
    const client = await findElectronWindowByNativeRole(app, "main-window");
    await app.evaluate(() => globalThis.recorderFixture.browserMeeting("open"));
    expect(
      await app.evaluate(() =>
        globalThis.recorderFixture.waitForWebContents({
          prefix: "https://meet.google.com/",
          requireLoaded: true,
        })
      )
    ).toBe(true);
    const warmedMenu = await findElectronWindowByNativeRole(
      app,
      "site-permission-menu"
    );
    await warmedMenu
      .locator('[data-site-permission-menu-ready="true"]')
      .waitFor({ state: "attached" });
    const windowIdentity = await warmedMenu.evaluate(() => performance.timeOrigin);
    await app.evaluate(({ BrowserWindow }) => {
      const menuWindow = BrowserWindow.getAllWindows().find((window) =>
        window.getParentWindow()
      );
      if (!menuWindow) throw new Error("Missing site permission menu window");
      const calls = { show: 0, showInactive: 0 };
      const observers = new Set<() => void>();
      const notify = () => {
        for (const observe of observers) observe();
      };
      globalThis.commaSitePermissionMenuPresentationCallsForE2e = calls;
      globalThis.commaSitePermissionMenuWaitersForE2e = {
        waitForHidden() {
          if (menuWindow.isDestroyed() || !menuWindow.isVisible()) {
            return Promise.resolve(true);
          }
          return new Promise<boolean>((done) => {
            const observe = () => {
              if (!menuWindow.isDestroyed() && menuWindow.isVisible()) return;
              observers.delete(observe);
              done(true);
            };
            observers.add(observe);
            observe();
          });
        },
        waitForShowCount(expected: number) {
          if (calls.show >= expected) return Promise.resolve({ ...calls });
          return new Promise<{ show: number; showInactive: number }>((done) => {
            const observe = () => {
              if (calls.show < expected) return;
              observers.delete(observe);
              done({ ...calls });
            };
            observers.add(observe);
            observe();
          });
        },
      };
      const show = menuWindow.show.bind(menuWindow);
      const showInactive = menuWindow.showInactive.bind(menuWindow);
      const hide = menuWindow.hide.bind(menuWindow);
      menuWindow.show = () => {
        calls.show++;
        show();
        notify();
      };
      menuWindow.showInactive = () => {
        calls.showInactive++;
        showInactive();
        notify();
      };
      menuWindow.hide = () => {
        hide();
        notify();
      };
      menuWindow.on("hide", notify);
      menuWindow.on("closed", notify);
    });
    const waitForMenuHidden = () =>
      app.evaluate(() =>
        globalThis.commaSitePermissionMenuWaitersForE2e!.waitForHidden()
      );
    let expectedShowCalls = 0;
    let previousGeneration = 0;
    const open = async () => {
      const parentBounds = await app.evaluate(({ BrowserWindow }) =>
        BrowserWindow.getAllWindows()
          .find((window) => !window.getParentWindow() && window.isVisible())!
          .getBounds()
      );
      await openSitePermissions(client);
      const menu = await findElectronWindowByNativeRole(app, "site-permission-menu");
      await expect(
        menu.getByRole("menu", { name: "Site permissions", exact: true })
      ).toBeVisible();
      expectedShowCalls++;
      expect(
        await app.evaluate(
          (_, expected) =>
            globalThis.commaSitePermissionMenuWaitersForE2e!.waitForShowCount(expected),
          expectedShowCalls
        )
      ).toEqual({
        show: expectedShowCalls,
        showInactive: 0,
      });
      expect(
        await menu.evaluate(() =>
          !document.hidden
            ? false
            : new Promise<boolean>((done) => {
                const onChange = () => {
                  if (document.hidden) return;
                  document.removeEventListener("visibilitychange", onChange);
                  done(false);
                };
                document.addEventListener("visibilitychange", onChange);
                if (!document.hidden) onChange();
              })
        )
      ).toBe(false);
      expect(await menu.evaluate(() => performance.timeOrigin)).toBe(windowIdentity);
      await expect(
        menu.locator('[data-slot="scroll-area-viewport"]')
      ).not.toBeFocused();
      expect(
        await app.evaluate(({ BrowserWindow }) =>
          BrowserWindow.getAllWindows()
            .find((window) => !window.getParentWindow() && window.isVisible())!
            .getBounds()
        )
      ).toEqual(parentBounds);
      await menu.keyboard.press("ArrowDown");
      await expect(menu.locator('[role="menuitem"]:focus')).toHaveCount(1);
      const generation = await menu.evaluate(
        async () =>
          (await window.commaNative!.sitePermissionMenu.state.get()).generation
      );
      expect(generation).toBeGreaterThan(previousGeneration);
      if (previousGeneration) {
        expect(
          await menu.evaluate(async (old) => {
            try {
              await window.commaNative!.sitePermissionMenu.act({
                action: "change",
                media: "microphone",
                value: "allow",
                generation: old,
              });
              return "allowed";
            } catch {
              return "rejected";
            }
          }, previousGeneration)
        ).toBe("rejected");
      }
      previousGeneration = generation;
      return menu;
    };
    let menu = await open();
    await expect(menu.getByRole("heading", { name: "This site" })).toHaveAttribute(
      "title",
      "https://meet.google.com"
    );
    // Native child ownership is what keeps the Comma menu above WebContentsView;
    // the remote view stays attached and visible underneath it.
    expect(
      await app.evaluate(({ BrowserWindow, WebContentsView }) => {
        const popup = BrowserWindow.getAllWindows().find((window) =>
          window.getParentWindow()
        );
        const parent = popup?.getParentWindow();
        if (!popup || !parent) return null;
        const bounds = popup.getBounds();
        const content = parent.getContentBounds();
        // The page sits in a clip View that rounds its corners.
        // oxlint-disable-next-line unicorn/consistent-function-scoping -- Playwright serializes this Main callback without outer functions.
        const views = (view: Electron.View): Electron.View[] => [
          view,
          ...view.children.flatMap(views),
        ];
        return {
          visible: popup.isVisible(),
          focusable: popup.isFocusable(),
          browserAttached: views(parent.contentView).some(
            (view) =>
              view instanceof WebContentsView &&
              view.webContents.getURL().startsWith("https://meet.google.com/")
          ),
          overlapsBrowser: bounds.x + bounds.width > content.x + content.width * 0.6,
        };
      })
    ).toEqual({
      visible: true,
      focusable: true,
      browserAttached: true,
      overlapsBrowser: true,
    });
    await menu.getByRole("menuitem", { name: /^Microphone/ }).click();
    await menu.getByRole("menuitemradio", { name: "Block", exact: true }).click();
    await expect(
      menu.getByRole("menuitem", { name: "Microphone", exact: true })
    ).toContainText("Block");
    await menu.keyboard.press("Escape").catch((error) => {
      if (!menu.isClosed()) throw error;
    });
    expect(await waitForMenuHidden()).toBe(true);
    expect(
      await app.evaluate(async ({ webContents }) => {
        const page = webContents
          .getAllWebContents()
          .find((contents) =>
            contents.getURL().startsWith("https://meet.google.com/")
          )!;
        return page.executeJavaScript(
          'navigator.mediaDevices.getUserMedia({audio:true}).then(s=>{s.getTracks().forEach(t=>t.stop());return "allowed"},e=>e.name)'
        );
      })
    ).toBe("NotAllowedError");
    menu = await open();
    await expect(
      menu.getByRole("menuitem", { name: "Microphone", exact: true })
    ).toContainText("Block");
    await menu
      .getByRole("menuitem", { name: "Reset permissions", exact: true })
      .click();
    await expect(
      menu.getByRole("menuitem", { name: "Microphone", exact: true })
    ).toContainText("Ask");
    // A click in the owner moves native focus out of the child menu.
    await client.click('[data-testid="recorder-content-area"]', {
      position: { x: 20, y: 200 },
    });
    // A background macOS runner cannot activate either native window. Deliver
    // the blur event that macOS sends after this owner click.
    await app.evaluate(({ BrowserWindow }) => {
      const menuWindow = BrowserWindow.getAllWindows().find((window) =>
        window.getParentWindow()
      );
      if (!menuWindow) throw new Error("Missing site permission menu window");
      menuWindow.emit("blur");
    });
    expect(await waitForMenuHidden()).toBe(true);
    menu = await open();
    await app.evaluate(({ webContents }) => {
      const page = webContents
        .getAllWebContents()
        .find((contents) => contents.getURL().startsWith("https://meet.google.com/"))!;
      page.reload();
    });
    expect(await waitForMenuHidden()).toBe(true);
    // Normal application renderers never receive the menu's grant capability.
    expect(
      await client.evaluate(async () => {
        try {
          await window.commaNative!.sitePermissionMenu.act({
            action: "change",
            media: "microphone",
            value: "allow",
            generation: 1,
          });
          return "allowed";
        } catch {
          return "rejected";
        }
      })
    ).toBe("rejected");
    const menuClosed = menu.waitForEvent("close");
    expect(await closeElectronWindow(app, client)).toBe("closed");
    await menuClosed;
    expect(menu.isClosed()).toBe(true);
  } catch (error) {
    await attachRecorderDiagnostics(app);
    throw error;
  } finally {
    // This test already closes the application through its last window.
    await closeElectronTestApp(app);
  }
});

// Each encoder scenario builds its own capture service, encoder and Drive in a
// directory of its own, and removes them, from Main's modules only: it reads
// nothing the app's profile or windows hold. One fixture app runs them all.
test.describe("native AAC encoder", () => {
  let app: ElectronApplication | undefined;
  let audioHelper: string;
  // Only these tests use the audio helper. Its build and the fixture app's
  // start run at once.
  test.beforeAll(async () => {
    if (process.platform !== "darwin") return;
    const scratch = process.env.COMMA_E2E_MIC_CAPTURE_SCRATCH ?? join(output, "swift");
    const helper = promisify(execFile)(
      "swift",
      ["build", "-c", "release", "--scratch-path", scratch],
      { cwd: resolve(clients, "apps/electron/native/macos/MicCaptureHost") }
    );
    const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
    const launched = electron
      .launch({
        ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
          ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
          : {}),
        args: [join(output, "main.cjs"), `--user-data-dir=${join(output, "aac")}`],
        env: {
          ...env,
          NODE_ENV: "test",
          COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
          COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
        },
      })
      .then((started) => (app = started));
    await settleAll([helper, launched]);
    audioHelper = join(scratch, "release", "MicCaptureHost");
    await findElectronWindowByNativeRole(app!, "main-window");
  });
  test.afterAll(async () => {
    if (app) await closeElectronTestApp(app);
  });
  test.beforeEach(() => {
    test.skip(
      process.platform !== "darwin",
      "The production AAC encoder uses macOS AVFoundation."
    );
  });

  test(
    "native AAC encoder downmixes a stereo source to mono",
    { tag: "@mac" },
    async () => {
      await expect(
        app!.evaluate(
          (_electron, helper) =>
            globalThis.recorderFixture.stereoCompressionScenario(helper),
          audioHelper
        )
      ).resolves.toEqual({ channels: 1 });
    }
  );

  for (const sampleRate of [48000, 44100, 8000, 88200]) {
    test(
      `real AAC save and transcription artifacts preserve both tracks at ${sampleRate} Hz`,
      { tag: "@mac" },
      async () => {
        const result = await app!.evaluate(
          (_electron, input) =>
            globalThis.recorderFixture.compressionScenario(
              input.sampleRate,
              input.audioHelper
            ),
          { sampleRate, audioHelper }
        );
        expect(result.recording.driveFile.path).toMatch(
          /^recording\/2026-09-09\/comma-recording-.*\.m4a$/
        );
        expect(result.recording.file.mediaType).toBe("audio/mp4");
        expect(result.recording.file.size).toBeLessThan(
          (result.recording.sampleRate * 5 * 2) / 2
        );
        expect(result.recording.durationMs).toBe(5000);
        expect(result.decodedDurationMs).toBeCloseTo(5000, 0);
        expect(result.channels).toBe(1);
        expect(result.systemAmplitude).toBeGreaterThan(0.25);
        expect(result.microphoneAmplitude).toBeGreaterThan(0.25);
        expect(result.pausedAmplitude).toBeLessThan(0.01);
        expect(result.uploadIsM4A).toBe(true);
        expect(result.openedCorrectFile).toBe(true);
        expect(result.artifacts).toHaveLength(3);
        expect(result.transcript).toContain("Meeting fixture");
        expect(result.staging).toEqual([]);
      }
    );
  }
});

test("meeting Task persists through saved summary Toast after a failed submission", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const application = await electron.launch({
    args: [join(output, "main.cjs"), `--user-data-dir=${join(output, "meeting-task")}`],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_REMINDER: "1",
      COMMA_RECORDER_FIXTURE_TASKS: "1",
      COMMA_RECORDER_FIXTURE_TASK_FAILURE: "1",
    },
  });
  try {
    const client = await findElectronWindowByNativeRole(application, "main-window");
    await application.evaluate(() => globalThis.recorderFixture.join());
    const desktop = await findElectronWindowByNativeRole(
      application,
      "meeting-recorder-window"
    );
    const card = desktop.getByTestId("desktop-meeting-recorder");
    await expect(card).toHaveAttribute("data-phase", "detected");
    expect(
      await application.evaluate(() => globalThis.recorderFixture.taskEvents())
    ).toEqual(["entry"]);
    // The Task says when the call started, not just which app holds it.
    expect(
      await application.evaluate(() => globalThis.recorderFixture.taskTitles())
    ).toEqual([expect.stringMatching(/^Zoom meeting · .*\d:\d\d/)]);
    await card.getByRole("button", { name: "Start recording" }).click();
    const block = client.locator('[data-slot="meeting-recording-block"]');
    await expect(block).toBeVisible();
    await block.getByRole("button", { name: "Pause", exact: true }).click();
    await expect(card).toHaveAttribute("data-phase", "paused");
    expect(
      await application.evaluate(() => globalThis.recorderFixture.taskEvents())
    ).toEqual(["entry", "recording", "paused"]);
    await block.getByRole("button", { name: "Resume", exact: true }).click();
    await block.getByRole("button", { name: "Stop recording", exact: true }).click();
    await expect(card).toHaveAttribute("data-phase", "saving");
    await application.evaluate(() => globalThis.recorderFixture.finish());
    const savedToast = client.getByTestId("meeting-recording-saved");
    await expect(
      savedToast.getByRole("button", { name: "Check the summary" })
    ).toBeVisible();
    await expect(
      savedToast.getByRole("button", { name: "Show in Drive" })
    ).toBeVisible();
    await expect(
      savedToast.getByText(/Meeting submission \(submit\): HTTP 403\./)
    ).toBeVisible();
    await savedToast.getByRole("button", { name: "Retry", exact: true }).click();
    await expect(
      client.getByText(/Meeting submission \(submit\): HTTP 403\./)
    ).toHaveCount(0);
    // The Retry sent the same saved finalize again.
    expect(
      await application.evaluate(() => globalThis.recorderFixture.taskEvents())
    ).toEqual(["entry", "recording", "paused", "recording", "finalize", "finalize"]);
  } finally {
    await closeElectronTestApp(application);
  }
});

test("desktop recorder keeps hover when the pointer rests at the compact card's edge", async () => {
  const { ELECTRON_RUN_AS_NODE: _node, ...env } = process.env;
  const app = await electron.launch({
    // The test is of the recorder's motion: its transitions run.
    motion: "full",
    ...(process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE
      ? { executablePath: process.env.COMMA_RECORDER_ELECTRON_EXECUTABLE }
      : {}),
    args: [join(output, "main.cjs"), `--user-data-dir=${join(output, "edge-hover")}`],
    env: {
      ...env,
      NODE_ENV: "test",
      COMMA_RECORDER_FIXTURE_PRELOAD: join(output, "preload.cjs"),
      COMMA_RECORDER_FIXTURE_URL: server.resolvedUrls!.local[0]!,
      COMMA_RECORDER_FIXTURE_BASELINE: "0",
    },
  });
  try {
    await findElectronWindowByNativeRole(app, "main-window");
    await app.evaluate(() => globalThis.recorderFixture.join());
    const desktop = await findElectronWindowByNativeRole(
      app,
      "meeting-recorder-window"
    );
    const card = desktop.getByTestId("desktop-meeting-recorder");
    await desktop.mouse.move(0, 0);
    await expect(card).toHaveAttribute("data-compact", "true");
    // Resolves when no CSS transition is left running, through a bounded number
    // of restarted transitions.
    const transitionsSettled = () =>
      desktop.evaluate(async () => {
        for (let round = 0; round < 20; round += 1) {
          const running = document
            .getAnimations()
            .filter(
              (animation) =>
                animation instanceof CSSTransition && animation.playState === "running"
            );
          if (!running.length) break;
          await Promise.allSettled(running.map((animation) => animation.finished));
        }
      });
    await transitionsSettled();
    await card.evaluate((element) => {
      const changes: boolean[] = [];
      (window as unknown as { compactChanges: boolean[] }).compactChanges = changes;
      new MutationObserver(() =>
        changes.push(element.hasAttribute("data-compact"))
      ).observe(element, { attributes: true, attributeFilter: ["data-compact"] });
    });
    // A real pointer stays at one screen point after it enters. Chromium hit-tests
    // that last point again after layout, so the card must not move under it.
    const compact = (await card.boundingBox())!;
    await desktop.mouse.move(compact.x + 3, compact.y + compact.height / 2);
    await expect(card).not.toHaveAttribute("data-compact");
    await transitionsSettled();
    await expect(card).not.toHaveAttribute("data-compact");
    expect(
      await desktop.evaluate(
        () => (window as unknown as { compactChanges: boolean[] }).compactChanges
      )
    ).toEqual([false]);
  } catch (error) {
    await attachRecorderDiagnostics(app);
    throw error;
  } finally {
    await closeElectronTestApp(app);
  }
});

/** Site permissions sit in the page menu behind the toolbar's "More actions". */
async function openSitePermissions(client: Page) {
  await client.getByRole("button", { name: "More actions", exact: true }).click();
}
