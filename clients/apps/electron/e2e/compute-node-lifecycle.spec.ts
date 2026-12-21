import { expect, test } from "./electron-test";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { defaultAgentVMMHostLifecyclePath } from "../src/main/modules/compute-node";

interface MaintenancePrompt {
  buttons: string[] | undefined;
  cancelId: number | undefined;
  defaultId: number | undefined;
  message: string | undefined;
  type: string | undefined;
}

type MaintenancePromptGlobal = typeof globalThis & {
  restoreMaintenancePrompt?: () => void;
  commaMaintenancePrompt?: Promise<MaintenancePrompt> | undefined;
};

const collectedAt = "2026-01-01T12:00:00.000Z";

test.use({
  // eslint-disable-next-line no-empty-pattern
  sharedElectronEnv: async ({}, use) => {
    const directory = await mkdtemp(join(tmpdir(), "comma-local-resources-e2e-"));
    try {
      const lifecycle = defaultAgentVMMHostLifecyclePath(directory);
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
      await use({
        COMMA_ELECTRON_E2E_COMPUTE_NODE_HOME: directory,
        COMMA_ELECTRON_E2E_COMPUTE_NODE_LIFECYCLE_PATH: lifecycle,
      });
    } finally {
      await rm(directory, { force: true, recursive: true });
    }
  },
});

test(
  "signed-out desktop can inspect local resources without cloud authority",
  { tag: "@shared-app" },
  async ({ sharedElectron }) => {
    // No API route: the shared server rejects every request.
    const { app, mainWindow: page } = sharedElectron;
    try {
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
      await expect(page.getByText("Workspace workloads", { exact: true })).toHaveCount(
        0
      );
      await app.evaluate(({ dialog }) => {
        const scope = globalThis as MaintenancePromptGlobal;
        const original = Object.getOwnPropertyDescriptor(dialog, "showMessageBox");
        scope.restoreMaintenancePrompt = () => {
          if (original) Object.defineProperty(dialog, "showMessageBox", original);
          else Reflect.deleteProperty(dialog, "showMessageBox");
          delete scope.commaMaintenancePrompt;
          delete scope.restoreMaintenancePrompt;
        };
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
      await app.evaluate(() =>
        (globalThis as MaintenancePromptGlobal).restoreMaintenancePrompt?.()
      );
    }
  }
);
