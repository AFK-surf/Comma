import { nativeCapabilityArtifacts } from "../../vite/native-capability-artifacts.ts";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import localGroupSelectors from "../../vite/comma-tailwind.ts";
import { resolve } from "node:path";
import type { InlineConfig } from "vite";

export function createMarkdownStreamFixtureConfig(clientsRoot: string) {
  return {
    cacheDir: resolve(clientsRoot, "node_modules/.vite/markdown-stream-e2e-test"),
    configFile: false,
    define: {
      "process.env.NODE_ENV": JSON.stringify("test"),
    },
    plugins: [
      nativeCapabilityArtifacts(),
      react(),
      tailwindcss({ optimize: false }),
      localGroupSelectors(),
    ],
    optimizeDeps: {
      include: ["shiki"],
    },
    resolve: {
      alias: {
        "@comma/ui/styles.css": resolve(clientsRoot, "packages/ui/src/styles.css"),
        "@comma/ui": resolve(clientsRoot, "packages/ui/src"),
      },
    },
    root: resolve(clientsRoot, "e2e/app-shell/fixtures/markdown-stream"),
    server: {
      hmr: false,
      host: "127.0.0.1",
      port: 0,
    },
  } satisfies InlineConfig;
}
