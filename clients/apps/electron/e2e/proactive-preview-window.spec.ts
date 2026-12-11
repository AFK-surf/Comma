import { electron, expect, test } from "./electron-test";
import { mkdtemp, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, relative, resolve } from "node:path";
import { findElectronWindowByNativeRole } from "../src/test-support/electron-native-window";
import { closeElectronTestApp } from "./close-electron-test-app";

// The memory-only draft preview (lane R): the window Main opens for a draft is that draft
// alone, drawn by the renderer's own page for it, never the app. Main holds the e2e's draft
// (`COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW`) and opens its real preview window on it.

const electronAppDir = resolve(process.cwd(), "apps/electron");
const electronMain = resolve(electronAppDir, ".vite/build/main.js");

const SAMPLE_PNG_B64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";

async function listFilesRecursive(dir: string): Promise<string[]> {
  const entries = await readdir(dir, { withFileTypes: true });
  const files: string[] = [];
  for (const entry of entries) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      files.push(...(await listFilesRecursive(full)));
    } else {
      files.push(full);
    }
  }
  return files;
}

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

test("opens a draft's preview as a window of its own, showing the draft and none of the app", async () => {
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...hostEnv } = process.env;
  const userDataDir = await mkdtemp(join(tmpdir(), "comma-proactive-preview-e2e-"));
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
      NODE_ENV: "test",
    },
  });
  try {
    const window = await findElectronWindowByNativeRole(
      app,
      "proactive-preview-window",
      30_000
    );
    await expect(
      window.locator('[data-slot="proactive-draft-preview"][data-state="open"]')
    ).toBeVisible();
    await expect(window.getByText("Ship one PDF before 15:00.")).toBeVisible();
    // Not the app: no shell, no sidebar.
    await expect(window.locator(".comma-app-shell")).toHaveCount(0);
  } finally {
    try {
      await closeElectronTestApp(app);
    } finally {
      await rm(userDataDir, { force: true, recursive: true });
    }
  }
});

test("draws the preview in the theme, language and motion the app saved, from its first state", async () => {
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...hostEnv } = process.env;
  const userDataDir = await mkdtemp(join(tmpdir(), "comma-proactive-preview-e2e-"));
  // Saved before the app starts: dark, in Chinese, with less motion, on an English system.
  await writeFile(
    join(userDataDir, "app-preferences.json"),
    `${JSON.stringify({
      launchAtLogin: false,
      showInDock: true,
      showInMenuBar: false,
      clientSettings: {
        appShortcutOverrides: {},
        appearance: {
          customChroma: 0.025416203507169444,
          customHue: 263,
          customLightness: 0.5,
          customScheme: "system",
          fontFamily: null,
          fontSize: "default",
          pointerCursors: false,
          reducedMotion: true,
          theme: "dark",
          windowTranslucency: true,
          windowTransparency: 50,
        },
        localePreference: "zh-CN",
      },
    })}\n`,
    "utf8"
  );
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
      NODE_ENV: "test",
    },
  });
  try {
    const window = await findElectronWindowByNativeRole(
      app,
      "proactive-preview-window",
      30_000
    );
    await expect(
      window.locator('[data-slot="proactive-draft-preview"][data-state="open"]')
    ).toBeVisible();
    await expect(window.getByRole("button", { name: "转为任务" })).toBeVisible();
    const page = await window.evaluate(() => {
      // The preview's own ground, as the sRGB the screen shows (whatever space the theme writes it in).
      let element: Element | null = document.querySelector(".comma-draft-preview");
      let rgba = [0, 0, 0, 0];
      const context = document.createElement("canvas").getContext("2d", {
        willReadFrequently: true,
      });
      if (!context) throw new Error("No 2D canvas to read the ground's colour with.");
      while (element && rgba[3] === 0) {
        context.clearRect(0, 0, 1, 1);
        context.fillStyle = getComputedStyle(element).backgroundColor;
        context.fillRect(0, 0, 1, 1);
        rgba = [...context.getImageData(0, 0, 1, 1).data];
        element = element.parentElement;
      }
      const [r = 0, g = 0, b = 0] = rgba.map((value) => {
        const channel = value / 255;
        return channel <= 0.04045
          ? channel / 12.92
          : ((channel + 0.055) / 1.055) ** 2.4;
      });
      const root = document.documentElement;
      return {
        theme: root.dataset.theme,
        lang: root.lang,
        reducedMotion: root.getAttribute("data-comma-reduced-motion"),
        luminance: 0.2126 * r + 0.7152 * g + 0.0722 * b,
      };
    });
    expect(page.theme).toBe("Dark mode");
    expect(page.luminance).toBeLessThan(0.05);
    expect(page.lang).toBe("zh-CN");
    expect(page.reducedMotion).toBe("true");
  } finally {
    try {
      await closeElectronTestApp(app);
    } finally {
      await rm(userDataDir, { force: true, recursive: true });
    }
  }
});

test("renders an in-memory image draft preview with save/discard controls and zero disk persistence", async () => {
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...hostEnv } = process.env;
  const userDataDir = await mkdtemp(join(tmpdir(), "comma-proactive-preview-img-e2e-"));
  const imagePreview = {
    status: "open",
    workspaceId: "ws_e2e",
    draftId: "draft_img_e2e",
    draftRev: 1,
    preview: {
      artifactKind: "image",
      artifactMime: "image/png",
      imageBase64: SAMPLE_PNG_B64,
      draftId: "draft_img_e2e",
      draftRev: 1,
      rowGeneration: 1,
      rootKey: "root_img_e2e",
      mailKey: "mail:img_e2e",
      intentEpoch: "e2",
      title: "Launch Hero Banner",
      bodyMarkdown: "In-memory PNG draft for the launch announcement.",
      evidenceRev: "ev_img_1",
      validUntilMs: 4_102_444_800_000,
      expiresAtMs: 4_102_444_800_000,
      snapshotAtMs: 1_796_900_000_000,
      staleUnverified: false,
      discussionUpdated: false,
      contributingSources: [],
    },
  };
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
      COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW: JSON.stringify(imagePreview),
      NODE_ENV: "test",
    },
  });
  try {
    const window = await findElectronWindowByNativeRole(
      app,
      "proactive-preview-window",
      30_000
    );
    await expect(
      window.locator('[data-slot="proactive-draft-preview"][data-state="open"]')
    ).toBeVisible();
    await expect(window.locator(".comma-app-shell")).toHaveCount(0);

    const img = window.getByRole("img", { name: "Launch Hero Banner" });
    await expect(img).toBeVisible();
    const imageState = await img.evaluate(async (el: HTMLImageElement) => {
      await el.decode();
      return {
        complete: el.complete,
        naturalWidth: el.naturalWidth,
        naturalHeight: el.naturalHeight,
        isDataUrl: el.src.startsWith("data:image/png;base64,"),
      };
    });
    expect(imageState).toEqual({
      complete: true,
      naturalWidth: 1,
      naturalHeight: 1,
      isDataUrl: true,
    });

    await expect(window.getByRole("button", { name: "Save" })).toBeVisible();
    await expect(window.getByRole("button", { name: "Discard" })).toBeVisible();

    // The preview window uses an in-memory partition and never writes the draft image to disk.
    const writtenFiles = (await listFilesRecursive(userDataDir)).map((filePath) =>
      relative(userDataDir, filePath)
    );
    const leakedFiles = writtenFiles.filter(
      (relPath) =>
        relPath.endsWith(".png") ||
        relPath.includes("draft_img_e2e") ||
        relPath.includes("proactive-preview-")
    );
    expect(leakedFiles).toEqual([]);
  } finally {
    try {
      await closeElectronTestApp(app);
    } finally {
      await rm(userDataDir, { force: true, recursive: true });
    }
  }
});

test("renders an interactive HTML demo inside comma-preview://runtime/ with local JS enabled and egress blocked", async () => {
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...hostEnv } = process.env;
  const userDataDir = await mkdtemp(
    join(tmpdir(), "comma-proactive-preview-demo-e2e-")
  );
  const demoHtml = `<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>Demo</title></head>
<body>
  <button id="inc" type="button">Count: 0</button>
  <p id="fetch-status">pending</p>
  <p id="img-status">pending</p>
  <script>
    let count = 0;
    const btn = document.getElementById("inc");
    btn.addEventListener("click", () => {
      count += 1;
      btn.textContent = "Count: " + count;
    });
    fetch("https://example.invalid/ping")
      .then(() => {
        document.getElementById("fetch-status").textContent = "allowed";
      })
      .catch(() => {
        document.getElementById("fetch-status").textContent = "blocked";
      });
    const probeImg = document.createElement("img");
    probeImg.addEventListener("load", () => {
      document.getElementById("img-status").textContent = "allowed";
    });
    probeImg.addEventListener("error", () => {
      document.getElementById("img-status").textContent = "blocked";
    });
    probeImg.src = "https://example.invalid/x.png";
    document.body.append(probeImg);
  </script>
</body>
</html>`;
  const demoPreview = {
    status: "open",
    workspaceId: "ws_e2e",
    draftId: "draft_demo_e2e",
    draftRev: 1,
    preview: {
      artifactKind: "demo",
      artifactMime: "text/html",
      demoHtml,
      draftId: "draft_demo_e2e",
      draftRev: 1,
      rowGeneration: 1,
      rootKey: "root_demo_e2e",
      mailKey: "mail:demo_e2e",
      intentEpoch: "e3",
      title: "Interactive Counter Demo",
      bodyMarkdown: "Offline interactive HTML demo preview.",
      evidenceRev: "ev_demo_1",
      validUntilMs: 4_102_444_800_000,
      expiresAtMs: 4_102_444_800_000,
      snapshotAtMs: 1_796_900_000_000,
      staleUnverified: false,
      discussionUpdated: false,
      contributingSources: [],
    },
  };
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
      COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW: JSON.stringify(demoPreview),
      NODE_ENV: "test",
    },
  });
  try {
    const window = await findElectronWindowByNativeRole(
      app,
      "proactive-preview-window",
      30_000
    );
    await expect(
      window.locator('[data-slot="proactive-draft-preview"][data-state="open"]')
    ).toBeVisible();
    await expect(window.locator(".comma-app-shell")).toHaveCount(0);

    const outerFrame = window.locator('iframe[data-testid="file-preview-html"]');
    await expect(outerFrame).toBeVisible();
    await expect(outerFrame).toHaveAttribute("src", "comma-preview://runtime/");

    const demoFrame = window
      .frameLocator('[data-testid="file-preview-html"]')
      .frameLocator('[data-testid="file-preview-html-document"]');

    const incButton = demoFrame.locator("#inc");
    await expect(incButton).toHaveText("Count: 0");
    expect(
      window
        .frames()
        .some((candidate) => candidate.url() === "comma-preview://runtime/")
    ).toBe(true);
    await incButton.click();
    await expect(incButton).toHaveText("Count: 1");

    await expect(demoFrame.locator("#fetch-status")).toHaveText("blocked");
    await expect(demoFrame.locator("#img-status")).toHaveText("blocked");
  } finally {
    try {
      await closeElectronTestApp(app);
    } finally {
      await rm(userDataDir, { force: true, recursive: true });
    }
  }
});
