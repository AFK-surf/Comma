import { VitePlugin } from "@electron-forge/plugin-vite";
import { stat } from "node:fs/promises";
import { join, parse } from "node:path";

export function createVitePlugin(appDir: string, config: VitePlugin["config"]) {
  const plugin = new VitePlugin(config);
  if (process.env.COMMA_ELECTRON_REUSE_VITE_BUILD !== "1") return plugin;

  // Shell tests read these bundles while Forge copies them. The default
  // prePackage hook deletes .vite before it starts a new build.
  const getHooks = plugin.getHooks;
  plugin.getHooks = () => ({
    ...getHooks(),
    async prePackage() {
      const files = config.build.map(({ entry }) => {
        if (typeof entry !== "string")
          throw new Error("Expected a single Vite entry per build.");
        return join("build", parse(entry).name + ".js");
      });
      for (const { name } of config.renderer)
        files.push(join("renderer", name, "index.html"));
      for (const file of files) {
        const path = join(appDir, ".vite", file);
        if (!(await stat(path)).isFile())
          throw new Error(`Expected a Vite bundle at ${path}`);
      }
    },
  });
  return plugin;
}
