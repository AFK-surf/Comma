import { defineConfig } from "vitest/config";
import { nodeProject } from "./vitest.config";

// These checks run native helpers directly. Keep the list closed so a file
// that loads Electron always runs under the regular Node project's installer.
export default defineConfig({
  ...nodeProject,
  ...(process.env.COMMA_VITEST_CACHE_DIR
    ? { cacheDir: process.env.COMMA_VITEST_CACHE_DIR }
    : {}),
  test: {
    ...nodeProject.test,
    include: [
      "apps/electron/src/main/test/synchronicity-control.test.ts",
      "apps/electron/src/main/test/airdrop.test.ts",
      "apps/electron/test/opendropkit-release.test.ts",
      "apps/electron/test/native-build.test.ts",
    ],
  },
});
