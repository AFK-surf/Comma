import { build } from "vite";
import { resolve } from "node:path";
import { existsSync } from "node:fs";
const clientsRoot = resolve(process.cwd());
const electronAppDir = resolve(clientsRoot, "apps/electron");
const rendererOutDir = resolve(electronAppDir, ".vite/renderer/main_window");
const fixtureRoot = resolve(electronAppDir, "e2e/fixtures/chat-runtime");
let chatRuntimeFixtureBuild: Promise<void> | undefined;

export function ensureChatRuntimeFixtureBuilt() {
  const dir = process.env.COMMA_RECORDER_FIXTURE_DIR;
  if (
    dir &&
    existsSync(resolve(dir, ".done")) &&
    existsSync(resolve(rendererOutDir, "chat-runtime-fixture.html"))
  )
    return Promise.resolve();
  chatRuntimeFixtureBuild ??= build({
    base: "./",
    build: {
      emptyOutDir: false,
      outDir: rendererOutDir,
      rolldownOptions: {
        input: resolve(fixtureRoot, "chat-runtime-fixture.html"),
      },
    },
    configFile: false,
    define: {
      "process.env.NODE_ENV": JSON.stringify("test"),
    },
    logLevel: "error",
    resolve: {
      alias: {
        "@comma/chat-contract": resolve(
          clientsRoot,
          "packages/chat-contract/src/index.ts"
        ),
        "@comma/native-bridge": resolve(
          clientsRoot,
          "packages/native-bridge/src/index.ts"
        ),
      },
    },
    root: fixtureRoot,
  }).then(() => undefined);
  return chatRuntimeFixtureBuild;
}
