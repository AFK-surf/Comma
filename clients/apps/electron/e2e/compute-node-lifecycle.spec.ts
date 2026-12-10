import { electron, expect, test } from "./electron-test";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { findElectronWindowByNativeRole } from "../src/test-support/electron-native-window";
import { closeElectronTestApp } from "./close-electron-test-app";
import { defaultAgentVMMHostLifecyclePath } from "../src/main/modules/compute-node";

const electronAppDir = resolve(process.cwd(), "apps/electron");
const electronMain = resolve(electronAppDir, ".vite/build/main.js");
// These launches point HOME at a temporary directory, which has no login
// keychain. On macOS the first Safe Storage read then raises the system
// "Keychain Not Found" alert: UserNotificationCenter becomes the active app and
// keeps window focus from every later Electron test in the serial job. The
// mock keychain keeps Safe Storage in the process.
const TEMPORARY_HOME_KEYCHAIN_ARGS = ["--use-mock-keychain"];

interface MaintenancePrompt {
  buttons: string[] | undefined;
  cancelId: number | undefined;
  defaultId: number | undefined;
  message: string | undefined;
  type: string | undefined;
}

type MaintenancePromptGlobal = typeof globalThis & {
  commaMaintenancePrompt?: Promise<MaintenancePrompt> | undefined;
};

test("signed-out desktop can inspect local resources without cloud authority", async () => {
  const directory = await mkdtemp(join(tmpdir(), "comma-local-resources-e2e-"));
  const lifecycle = defaultAgentVMMHostLifecyclePath(directory);
  const collectedAt = "2026-01-01T12:00:00.000Z";
  await mkdir(resolve(lifecycle, ".."), { recursive: true });
  await writeFile(
    lifecycle,
    `#!/bin/sh
set -eu
cat >/dev/null
case "$1" in
local-environments) printf '%s' '${JSON.stringify({ collectedAt, bootId: "fixture-boot", environments: [{ id: "fixture-local-env", origin: "local", state: "observed_active", revision: "1", privateDiskBytes: "1", sampledAt: collectedAt }] })}' ;;
local-disk) printf '%s' '${JSON.stringify({ collectedAt, bootId: "fixture-boot", guestStateFs: { usedBytes: "1024", capacityBytes: "4096", importReservationBytes: "512", imageRuntimeBytes: "700", buildCacheBytes: "300", privateBytes: "1", otherBytes: "23", breakdownSampledAt: collectedAt } })}' ;;
*) exit 2 ;;
esac
`,
    { mode: 0o700 }
  );
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...hostEnv } = process.env;
  const app = await electron.launch({
    args: [
      electronMain,
      "--lang=en-US",
      `--user-data-dir=${join(directory, "user-data")}`,
      ...TEMPORARY_HOME_KEYCHAIN_ARGS,
    ],
    cwd: electronAppDir,
    env: {
      ...hostEnv,
      HOME: directory,
      COMMA_API_BASE_URL: "http://127.0.0.1:65535",
      COMMA_ELECTRON_E2E_COMPUTE_NODE_LIFECYCLE_PATH: lifecycle,
      NODE_ENV: "test",
    },
  });
  try {
    const page = await findElectronWindowByNativeRole(app, "main-window");
    await expect(
      page.getByRole("button", { name: "Manage local resources", exact: true })
    ).toBeVisible();
    expect(
      await page.evaluate(() => window.commaNative!.session.state.get())
    ).toMatchObject({ phase: "signed_out" });
    await page
      .getByRole("button", { name: "Manage local resources", exact: true })
      .click();
    await expect(
      page.getByRole("group", {
        name: "1 KiB used of 4 KiB",
        exact: true,
      })
    ).toBeVisible();
    expect(
      await page.evaluate(() => window.commaNative!.computeNode.localOverview({}))
    ).toMatchObject({
      availability: "available",
      environments: [
        {
          origin: "local",
          state: "observed_active",
          privateDiskBytes: "1",
          sampledAt: collectedAt,
          canDisposeLocal: true,
          canReadWorkloads: false,
          canOperate: false,
        },
      ],
      disk: {
        usedBytes: "1024",
        imageRuntimeBytes: "700",
        buildCacheBytes: "300",
        privateBytes: "1",
        otherBytes: "23",
        breakdownSampledAt: collectedAt,
      },
    });
    await expect(
      page.getByRole("button", { name: "Restart & repair…", exact: true })
    ).toHaveCount(0);
    await expect(
      page.getByRole("button", { name: "Reset environment…", exact: true })
    ).toHaveCount(0);
    await expect(
      page.getByRole("button", { name: "Uninstall…", exact: true })
    ).toBeEnabled();
    await expect(page.getByText("Workspace workloads", { exact: true })).toHaveCount(0);
    await app.evaluate(({ dialog }) => {
      let resolvePrompt: ((prompt: MaintenancePrompt) => void) | undefined;
      const nextPrompt = new Promise<MaintenancePrompt>((done) => {
        resolvePrompt = done;
      });
      (globalThis as MaintenancePromptGlobal).commaMaintenancePrompt = nextPrompt;
      dialog.showMessageBox = ((first: unknown, second?: unknown) => {
        const options = (second ?? first) as Partial<MaintenancePrompt>;
        resolvePrompt?.({
          buttons: options.buttons,
          cancelId: options.cancelId,
          defaultId: options.defaultId,
          message: options.message,
          type: options.type,
        });
        return Promise.resolve({ checkboxChecked: false, response: 0 });
      }) as typeof dialog.showMessageBox;
    });
    const promptPromise = app.evaluate(
      () => (globalThis as MaintenancePromptGlobal).commaMaintenancePrompt
    );
    await page.getByRole("button", { name: "Uninstall…", exact: true }).click();
    expect(await promptPromise).toEqual({
      buttons: ["Cancel", "Uninstall and delete data"],
      cancelId: 0,
      defaultId: 0,
      message: "Uninstall Host software and delete shared local data?",
      type: "warning",
    });
    await expect(
      page.getByRole("dialog", { name: "Uninstall sandbox components", exact: true })
    ).toHaveCount(0);
  } finally {
    await closeElectronTestApp(app).catch(() => {});
    await rm(directory, { force: true, recursive: true });
  }
});
