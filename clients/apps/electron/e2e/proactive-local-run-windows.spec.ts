import { electron, expect, test } from "./electron-test";
import type { ElectronApplication, Page } from "@playwright/test";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { findElectronWindowByNativeRole } from "../src/test-support/electron-native-window";
import { closeElectronTestApp } from "./close-electron-test-app";
import { waitForFileCondition } from "./e2e-wait-helpers";

// A local run across real windows (REQ-GOV-05): the confirmation dialog lives in the
// window's own React state (Main holds no sheet state), so opening it in the preview never
// draws one in the main window. A remembered choice runs from the preview with no dialog.

const electronAppDir = resolve(process.cwd(), "apps/electron");
const electronMain = resolve(electronAppDir, ".vite/build/main.js");

const preview = {
  status: "open",
  workspaceId: "ws_e2e",
  draftId: "draft_e2e",
  draftRev: 1,
  preview: {
    artifactKind: "prd",
    draftId: "draft_e2e",
    draftRev: 1,
    rowGeneration: 1,
    rootKey: "root_e2e",
    mailKey: "mail:e2e",
    intentEpoch: "e1",
    title: "Q4 Review PRD",
    bodyMarkdown: "## Agreed scope\n\n1. Ship one PDF before 15:00.",
    evidenceRev: "ev_1",
    validUntilMs: 4_102_444_800_000,
    expiresAtMs: 4_102_444_800_000,
    snapshotAtMs: 1_796_900_000_000,
    staleUnverified: false,
    discussionUpdated: false,
    contributingSources: [],
  },
};

const localRun = {
  scope: {
    workspaceId: "ws_e2e",
    deviceId: "dev_e2e",
    userId: "lin@example.com",
    userDisplay: "Lin Chen",
    workspaceName: "Acme",
    deviceName: "Lin’s MacBook Pro",
  },
  preferences: [
    { runtime: "claude", enabled: true, available: true, accountSource: "local_cli" },
    { runtime: "codex", enabled: true, available: true, accountSource: "local_cli" },
    { runtime: "agy", enabled: true, available: true, accountSource: "local_cli" },
  ],
  choice: null,
};

type Snapshot = {
  status?: string | undefined;
};

type LocalRunPage = typeof globalThis & {
  commaNative: {
    proactivity: {
      localRun: { subscribe(listener: (state: Snapshot) => void): () => void };
    };
  };
};

const dialogName = "Run on Lin’s MacBook Pro";

async function launch(
  script: Record<string, unknown>,
  { recordLaunches = false } = {}
) {
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...hostEnv } = process.env;
  const userDataDir = await mkdtemp(join(tmpdir(), "comma-local-run-windows-e2e-"));
  const launchesFile = join(userDataDir, "local-run-launches.jsonl");
  const app = await electron.launch({
    args: [
      electronMain,
      "--lang=en-US",
      `--user-data-dir=${userDataDir}`,
      "--use-mock-keychain",
    ],
    cwd: electronAppDir,
    env: {
      ...hostEnv,
      COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW: JSON.stringify(preview),
      COMMA_ELECTRON_E2E_LOCAL_RUN: JSON.stringify(
        recordLaunches ? { ...script, launchesFile } : script
      ),
      NODE_ENV: "test",
    },
  });
  return { app, userDataDir, launchesFile };
}

async function windowsOf(app: ElectronApplication) {
  const previewWindow = await findElectronWindowByNativeRole(
    app,
    "proactive-preview-window",
    30_000
  );
  const mainWindow = await findElectronWindowByNativeRole(app, "main-window", 30_000);
  await expect(
    previewWindow.locator('[data-slot="proactive-draft-preview"][data-state="open"]')
  ).toBeVisible();
  return { previewWindow, mainWindow };
}

const waitUntilReady = (window: Page) =>
  window.evaluate(
    () =>
      new Promise<Snapshot>((settle) => {
        let done = false;
        let stop: (() => void) | undefined;
        stop = (globalThis as LocalRunPage).commaNative.proactivity.localRun.subscribe(
          (state) => {
            if (done || state.status !== "ready") return;
            done = true;
            stop?.();
            settle(state);
          }
        );
        if (done) stop();
      })
  );

test("opens the local confirmation dialog only in the preview window and cancels cleanly", async () => {
  const { app, userDataDir } = await launch(localRun);
  try {
    const { previewWindow, mainWindow } = await windowsOf(app);
    await waitUntilReady(previewWindow);
    const dialog = previewWindow.getByRole("dialog", { name: dialogName });

    await previewWindow
      .getByRole("button", { name: "Where the Task runs: Cloud sandbox" })
      .click();
    await previewWindow
      .getByRole("menuitem", { name: /Antigravity on this Mac/u })
      .click();
    await previewWindow.getByRole("button", { name: "Convert to Task" }).click();
    await expect(dialog).toBeVisible();
    await expect(mainWindow.getByRole("dialog", { name: /^Run on/u })).toHaveCount(0);

    await dialog.getByRole("button", { name: "Cancel" }).click();
    await expect(dialog).toHaveCount(0);
  } finally {
    try {
      await closeElectronTestApp(app);
    } finally {
      await rm(userDataDir, { force: true, recursive: true });
    }
  }
});

test("runs a draft on the remembered tool and folder from the preview, with no dialog", async () => {
  const remembered = { runtime: "codex", targetDir: "/Users/lin/code/acme-web" };
  const { app, userDataDir, launchesFile } = await launch(
    { ...localRun, choice: remembered },
    { recordLaunches: true }
  );
  try {
    const { previewWindow, mainWindow } = await windowsOf(app);
    await waitUntilReady(previewWindow);
    await expect(
      previewWindow.getByRole("button", {
        name: "Where the Task runs: This Mac · Codex",
      })
    ).toBeVisible();
    await previewWindow.getByRole("button", { name: "Convert to Task" }).click();
    const written = await waitForFileCondition(
      launchesFile,
      () => readFile(launchesFile, "utf8").catch(() => ""),
      (text) => text.trim() !== ""
    );
    expect(
      written
        .trim()
        .split("\n")
        .map((line) => JSON.parse(line) as unknown)
    ).toEqual([
      expect.objectContaining({
        draftId: "draft_e2e",
        draftRev: 1,
        runtime: remembered.runtime,
        targetDir: remembered.targetDir,
      }),
    ]);
    await expect(previewWindow.getByRole("dialog", { name: /^Run on/u })).toHaveCount(
      0
    );
    await expect(mainWindow.getByRole("dialog", { name: /^Run on/u })).toHaveCount(0);
  } finally {
    try {
      await closeElectronTestApp(app);
    } finally {
      await rm(userDataDir, { force: true, recursive: true });
    }
  }
});
