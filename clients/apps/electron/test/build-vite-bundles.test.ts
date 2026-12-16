import { expect, it } from "vitest";
import { viteTargets } from "../scripts/build-vite-bundles.mts";

it("includes the shell, both preloads, the core process and the main window", () => {
  const { build, renderer } = viteTargets();
  // Forge skips entries without a config.
  expect(build.filter((target) => target.config).map((target) => target.entry)).toEqual(
    expect.arrayContaining([
      "src/main.ts",
      "src/preload.ts",
      "src/browser-page-preload.ts",
      "src/core.ts",
    ])
  );
  expect(renderer).toContainEqual({
    name: "main_window",
    config: "vite.renderer.config.ts",
  });
});
