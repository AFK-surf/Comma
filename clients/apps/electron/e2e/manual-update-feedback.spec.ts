import { expect, test } from "./electron-test";
import { clickElectronMenuItem, focusElectronWindow } from "./electron-operations";
import type { UpdateInfo } from "velopack";
import { startChatSmokeStub } from "../../../e2e/p0/chat-stub";
import { waitForApplicationMenuItem } from "./e2e-wait-helpers";

type UpdateTestState = typeof globalThis & {
  finishManualUpdate?: () => void;
  finishManualDownload?: () => void;
  checkStarted?: Promise<void>;
  downloadStarted?: Promise<void>;
  applyObserved?: Promise<void>;
  appliedUpdates?: UpdateInfo[];
  /** Main's scripted update feed (`COMMA_ELECTRON_E2E_UPDATE_FEED=scripted`). */
  commaE2eUpdateFeed?: {
    script(feed: {
      status(): unknown;
      check(): Promise<UpdateInfo | null>;
      download(update: UpdateInfo): Promise<boolean>;
      apply(update: UpdateInfo): Promise<boolean>;
    }): void;
  };
};

const release: UpdateInfo = {
  TargetFullRelease: {
    PackageId: "comma",
    Version: "0.0.2",
    Type: "Full",
    FileName: "comma.nupkg",
    SHA1: "test",
    SHA256: "test",
    Size: 1,
    NotesMarkdown: "",
    NotesHtml: "",
  },
  DeltasToTarget: [],
  IsDowngrade: false,
};

// Exercise the real native menu -> preload IPC -> renderer -> toast path.
// Only the update service is replaced: no network feed or real installation.
// AutomaticUpdates.test.tsx covers the "current" and "failed" outcomes; one
// download and restart keep the native menu, utility core and renderer connected.
// app-updates.test.ts owns scheduling; AutomaticUpdates.test.tsx owns automatic offers.
test.describe(() => {
  test.use({ sharedElectronEnv: { COMMA_ELECTRON_E2E_UPDATE_FEED: "scripted" } });
  test(
    "manual update check downloads and applies the offered release through Main",
    { tag: "@shared-app" },
    async ({ sharedElectron }) => {
      const apiStub = await startChatSmokeStub();
      const { app, mainWindow: page } = sharedElectron;
      try {
        sharedElectron.useApi(apiStub.server);
        await sharedElectron.signIn({
          email: "update-feedback@comma.local",
          userId: apiStub.userId,
        });
        await expect(
          page.getByRole("complementary", { name: "App sidebar" })
        ).toBeVisible();
        // A desktop that keeps another app in front never gives the focus: the failed test's report names that app.
        await focusElectronWindow(app, page);
        const waitEnabled = (expected: boolean) =>
          waitForApplicationMenuItem(app, "check-updates", { enabled: expected }).then(
            (snapshot) => snapshot.enabled
          );
        expect(await waitEnabled(true)).toBe(true);
        // The check the core makes (at start, or for the menu: the menu's joins one under way) waits for the test.
        await app.evaluate((_, update) => {
          const state = globalThis as UpdateTestState;
          let notifyCheckStarted: (() => void) | undefined;
          let notifyDownloadStarted: (() => void) | undefined;
          let notifyApplyObserved: (() => void) | undefined;
          state.checkStarted = new Promise<void>((done) => {
            notifyCheckStarted = done;
          });
          state.downloadStarted = new Promise<void>((done) => {
            notifyDownloadStarted = done;
          });
          state.applyObserved = new Promise<void>((done) => {
            notifyApplyObserved = done;
          });
          state.appliedUpdates = [];
          state.commaE2eUpdateFeed!.script({
            status: () => ({ configured: true, productName: "Comma" }),
            check: () =>
              new Promise<UpdateInfo | null>((resolveCheck) => {
                state.finishManualUpdate = () => resolveCheck(update);
                notifyCheckStarted?.();
                notifyCheckStarted = undefined;
              }),
            download: () =>
              new Promise<boolean>((resolveDownload) => {
                state.finishManualDownload = () => resolveDownload(true);
                notifyDownloadStarted?.();
                notifyDownloadStarted = undefined;
              }),
            apply: async (downloaded) => {
              state.appliedUpdates!.push(downloaded);
              notifyApplyObserved?.();
              notifyApplyObserved = undefined;
              return true;
            },
          });
        }, release);
        const clickCheck = () => clickElectronMenuItem(app, { id: "check-updates" });
        await clickCheck();
        await expect(
          page.getByText("Checking for updates…", { exact: true })
        ).toBeVisible();
        expect(await waitEnabled(false)).toBe(false);
        await app.evaluate(() => (globalThis as UpdateTestState).checkStarted);
        await app.evaluate(() => (globalThis as UpdateTestState).finishManualUpdate!());
        await expect(
          page.getByText("Downloading update…", { exact: true })
        ).toBeVisible();
        await expect(
          page.getByText("Checking for updates…", { exact: true })
        ).toHaveCount(0);
        expect(await waitEnabled(false)).toBe(false);
        await app.evaluate(() => (globalThis as UpdateTestState).downloadStarted);
        await app.evaluate(() =>
          (globalThis as UpdateTestState).finishManualDownload!()
        );
        await expect(page.getByText("Update ready", { exact: true })).toBeVisible();
        await expect(page.getByRole("button", { name: "Restart now" })).toBeVisible();
        await expect(
          page.getByText("Downloading update…", { exact: true })
        ).toHaveCount(0);
        await expect(
          page.getByText("Checking for updates…", { exact: true })
        ).toHaveCount(0);
        expect(await waitEnabled(true)).toBe(true);
        expect(
          await app.evaluate(() => (globalThis as UpdateTestState).appliedUpdates)
        ).toEqual([]);
        await page.getByRole("button", { name: "Restart now" }).click();
        await app.evaluate(() => (globalThis as UpdateTestState).applyObserved);
        expect(
          await app.evaluate(() => (globalThis as UpdateTestState).appliedUpdates)
        ).toEqual([release]);
      } finally {
        await app.evaluate(() => {
          const state = globalThis as UpdateTestState;
          delete state.appliedUpdates;
          delete state.applyObserved;
          delete state.checkStarted;
          delete state.downloadStarted;
          delete state.finishManualUpdate;
          delete state.finishManualDownload;
        });
        await apiStub.close();
      }
    }
  );
});
