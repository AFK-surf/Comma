import { build } from "vite";
import tailwindcss from "@tailwindcss/vite";
import localGroupSelectors from "../../../vite/comma-tailwind.ts";
import { builtinModules } from "node:module";
import { resolve, join } from "node:path";
import { buildBuiltFixture } from "../../../e2e/helpers/built-fixture.ts";
const clients = process.cwd();
const fixture = resolve(clients, "apps/electron/e2e/fixtures/meeting-recorder");
const aliases = Object.fromEntries(
  [
    ["@comma/app/styles.css", "packages/app/src/styles.css"],
    ["@comma/i18n/messages", "packages/i18n/src/paraglide/messages.js"],
    ["@comma/i18n/react", "packages/i18n/src/react.tsx"],
    ["@comma/i18n", "packages/i18n/src/index.ts"],
    ["@comma/native-bridge", "packages/native-bridge/src/index.ts"],
    ["@comma/session-contract", "packages/session-contract/src/index.ts"],
    ["@comma/ui/styles.css", "packages/ui/src/styles.css"],
    ["@comma/ui", "packages/ui/src"],
  ].map(([name, path]) => [name!, resolve(clients, path!)])
);

export function recorderConfig(): Parameters<typeof buildBuiltFixture>[0] {
  return {
    configFile: false,
    root: fixture,
    logLevel: "error",
    resolve: { alias: aliases },
    // Match the source fixture’s development React and unoptimized CSS.
    define: { "process.env.NODE_ENV": JSON.stringify("development") },
    plugins: [tailwindcss({ optimize: false }), localGroupSelectors()],
    oxc: { jsx: { runtime: "automatic" } },
    server: { host: "127.0.0.1", port: 0, fs: { allow: [clients] } },
  };
}
export async function buildRecorder(output: string) {
  const bundles = [
    [join(fixture, "main.ts"), "main.cjs"],
    [resolve(clients, "apps/electron/src/preload/index.ts"), "preload.cjs"],
  ].map(([entry, name]) =>
    build({
      configFile: false,
      logLevel: "error",
      resolve: { alias: aliases },
      build: {
        outDir: output,
        emptyOutDir: false,
        minify: false,
        lib: { entry: entry!, formats: ["cjs"], fileName: () => name! },
        rolldownOptions: {
          platform: "node",
          external: (id: string) =>
            id === "electron" ||
            id.startsWith("@recappi/") ||
            id.startsWith("node:") ||
            builtinModules.includes(id),
        },
      },
    })
  );

  const results = await Promise.allSettled([
    ...bundles,
    buildBuiltFixture(recorderConfig(), join(output, "dist")),
  ]);
  for (const result of results) if (result.status === "rejected") throw result.reason;
}
