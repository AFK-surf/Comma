import type { VitePlugin } from "@electron-forge/plugin-vite";
import { rm } from "node:fs/promises";
import { createRequire } from "node:module";
import { join } from "node:path";
import { require as tsRequire } from "tsx/cjs/api";

// The app and the Forge plugin can resolve different copies of Vite.
const require = createRequire(import.meta.url);
const forgeRequire = createRequire(require.resolve("@electron-forge/plugin-vite"));
const { default: ViteConfigGenerator } =
  require("@electron-forge/plugin-vite/dist/ViteConfig") as typeof import("@electron-forge/plugin-vite/dist/ViteConfig");
type ForgeViteConfig = Awaited<
  ReturnType<InstanceType<typeof ViteConfigGenerator>["getBuildConfigs"]>
>[number];
const { build } = forgeRequire("vite") as {
  build(config: ForgeViteConfig & { configFile: false }): Promise<unknown>;
};

export function viteTargets() {
  // Scope tsx to the Forge config. Its global loader changes Vite resolution.
  const { default: forge } = tsRequire(
    "../forge.config.ts",
    import.meta.url
  ) as typeof import("../forge.config");
  const plugin = forge.plugins?.find(
    (candidate): candidate is VitePlugin => candidate.name === "vite"
  );
  if (!plugin) throw new Error("Forge has no Vite plugin.");
  return plugin.config;
}

async function buildViteBundles(dir: string) {
  const targets = viteTargets();
  // Use the same production configs as Forge's prePackage hook. Each config
  // already includes the app's Vite config, so Vite must not load it again.
  await rm(join(dir, ".vite"), { recursive: true, force: true });
  const generator = new ViteConfigGenerator(targets, dir, true);
  const [entries, renderers] = await Promise.all([
    generator.getBuildConfigs(),
    generator.getRendererConfig(),
  ]);
  await Promise.all([
    ...entries.map((config) =>
      build({ configFile: false, logLevel: "silent", ...config, clearScreen: false })
    ),
    ...renderers.map((config) =>
      build({ configFile: false, logLevel: "error", ...config })
    ),
  ]);
}

if (import.meta.main) {
  await buildViteBundles(process.cwd());
}
