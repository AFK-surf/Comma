import type { ResolvedForgeConfig } from "@electron-forge/shared-types";
import { mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { expect, test, vi } from "vitest";
import { createVitePlugin } from "../scripts/reuse-vite-plugin";

test("Forge packages only complete builds without changing the shell's files", async ({
  onTestFinished,
}) => {
  const root = await mkdtemp(join(tmpdir(), "forge-reuse-"));
  onTestFinished(() => rm(root, { recursive: true }));
  vi.stubEnv("COMMA_ELECTRON_REUSE_VITE_BUILD", "1");
  onTestFinished(() => {
    vi.unstubAllEnvs();
  });
  const plugin = createVitePlugin(root, {
    build: [
      { entry: "src/main.ts", config: "vite.main.ts" },
      { entry: "src/preload.ts", config: "vite.preload.ts" },
    ],
    renderer: [{ name: "window", config: "vite.renderer.ts" }],
  });
  plugin.init(root);
  const { resolveForgeConfig, prePackage, packageAfterCopy } = plugin.getHooks();
  if (
    typeof resolveForgeConfig !== "function" ||
    typeof prePackage !== "function" ||
    typeof packageAfterCopy !== "function"
  )
    throw new Error("Missing Forge hooks");
  const config = { packagerConfig: {} } as ResolvedForgeConfig;
  await resolveForgeConfig(config, config);
  const ignore = config.packagerConfig.ignore;
  if (typeof ignore !== "function") throw new Error("Expected the Vite package filter");
  expect(ignore("/.vite/build/main.js")).toBe(false);
  expect(ignore("/src/main.ts")).toBe(true);

  const files = ["build/main.js", "build/preload.js", "renderer/window/index.html"].map(
    (file) => join(root, ".vite", file)
  );
  const prepare = () => prePackage(config, "darwin", "arm64");
  for (const file of files) {
    await mkdir(dirname(file), { recursive: true });
    await writeFile(file, file);
  }
  const snapshot = () =>
    Promise.all(
      files.map(async (file) => [
        (await stat(file)).mtimeMs,
        await readFile(file, "utf8"),
      ])
    );
  const before = await snapshot();
  await prepare();
  expect(await snapshot()).toEqual(before);
  for (const file of files) {
    await rm(file);
    await expect(prepare()).rejects.toThrow(file);
    await writeFile(file, file);
  }
});
