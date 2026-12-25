// Run on macOS after a change to the artwork:
//   npm --prefix /tmp/comma-dmg-tools install --no-save ds-store macos-alias
//   NODE_PATH=/tmp/comma-dmg-tools/node_modules node clients/apps/electron/native/macos/Installer/generate-assets.mjs
// Writes what build-dmg.sh packs: the window's background (1x and 2x), which artwork/ draws with the app's own
// components, and the .DS_Store that places it and the icons (one for each channel). They are committed, so a release
// needs no browser and no Finder.
import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { chromium } from "@playwright/test";
import { createServer } from "vite";

const here = dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);
const extraPaths = (process.env.NODE_PATH ?? "").split(":").filter(Boolean);
function loadTool(id) {
  try {
    return require(require.resolve(id, { paths: [here, ...extraPaths] }));
  } catch {
    throw new Error(
      `Missing ${id}. Install the macOS-only generator tools first:\n` +
        "  npm --prefix /tmp/comma-dmg-tools install --no-save ds-store macos-alias\n" +
        "  NODE_PATH=/tmp/comma-dmg-tools/node_modules node clients/apps/electron/native/macos/Installer/generate-assets.mjs"
    );
  }
}
const alias = loadTool("macos-alias");
const DSStoreFile = loadTool("ds-store/lib/ds-store");
const Entry = loadTool("ds-store/lib/entry");

const assets = join(here, "assets");
const channels = { prod: "Comma", staging: "Comma Staging" };

const paper = [255, 255, 255];
const content = { width: 680, height: 516 };
const titleBar = 32;
const iconSize = 128;
/** The app, beside the folder to drag it to. */
const app = { x: 232, y: 106 };
const applications = { x: 448, y: 106 };

/** Larger than the window, for a person who enlarges it. Finder draws the icons and their labels. */
const background = { width: 1680, height: 1008 };
const run = (command, args) =>
  execFileSync(command, args, { stdio: ["ignore", "pipe", "inherit"] });
const work = mkdtempSync(join(tmpdir(), "comma-installer-art-"));
try {
  mkdirSync(assets, { recursive: true });
  // (the app's Vite config finds its files from here)
  process.chdir(join(here, "../../.."));
  const server = await createServer({
    configFile: "vite.renderer.config.ts",
    logLevel: "warn",
    root: join(here, "artwork"),
    server: { host: "127.0.0.1", port: 0 },
  });
  const browser = await chromium.launch();
  try {
    await server.listen();
    for (const scale of [1, 2]) {
      const page = await browser.newPage({
        deviceScaleFactor: scale,
        reducedMotion: "reduce",
        viewport: background,
      });
      await page.goto(server.resolvedUrls.local[0]);
      await page.locator("[data-piece]").first().waitFor();
      await page.evaluate(() => document.fonts.ready);
      const path = join(assets, `background-${scale}x.png`);
      await page.screenshot({ animations: "disabled", path });
      const dpi = String(72 * scale);
      run("sips", ["-s", "dpiWidth", dpi, "-s", "dpiHeight", dpi, path]);
      await page.close();
    }
  } finally {
    await Promise.all([browser.close(), server.close()]);
  }

  for (const [channel, volume] of Object.entries(channels)) {
    // Finder finds the background through an alias, which holds the volume's name and mount path: mount at /Volumes/<volume>.
    const mount = `/Volumes/${volume}`;
    if (existsSync(mount)) {
      throw new Error(`Unmount ${mount} before running generate-assets.mjs`);
    }
    const image = join(work, `${channel}.dmg`);
    run("hdiutil", [
      "create",
      "-quiet",
      "-size",
      "40m",
      "-fs",
      "APFS",
      "-volname",
      volume,
      image,
    ]);
    run("hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount, image]);
    try {
      // (only its place matters: build-dmg.sh makes the picture)
      const picture = join(mount, ".background/background.tiff");
      mkdirSync(dirname(picture));
      writeFileSync(picture, "");
      const file = new DSStoreFile();
      file.push(Entry.construct(".", "vSrn", { value: 1 }));
      // Force Icon View even when the user's Finder defaults to List or Column view.
      file.push(new Entry(".", "vstl", "type", Buffer.from("icnv", "ascii")));
      file.push(Entry.construct(`${volume}.app`, "Iloc", app));
      file.push(Entry.construct("Applications", "Iloc", applications));
      file.push(
        Entry.construct(".", "bwsp", {
          x: 240,
          y: 180,
          width: content.width,
          height: content.height + titleBar,
        })
      );
      file.push(
        Entry.construct(".", "icvp", {
          iconSize,
          rawAlias: alias.create(picture),
          // (shown past the picture's edge)
          colorComponents: paper.map((value) => value / 255),
        })
      );
      const store = join(work, `${channel}.DS_Store`);
      await promisify(file.write.bind(file))(store);
      mkdirSync(join(assets, channel), { recursive: true });
      writeFileSync(join(assets, channel, "DS_Store"), readFileSync(store));
    } finally {
      run("hdiutil", ["detach", "-quiet", "-force", mount]);
    }
  }
} finally {
  rmSync(work, { recursive: true, force: true });
}
