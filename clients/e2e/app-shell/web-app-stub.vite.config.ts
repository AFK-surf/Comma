// The build of the web app stub Node realm, on its own: CI shards share it
// alongside the prebuilt pages (COMMA_APP_SHELL_PAGES=prebuilt).
//
//   pnpm exec vite build -c e2e/app-shell/web-app-stub.vite.config.ts
import { webAppStubBuild } from "../../vitest.config";

const { configFile: _none, ...config } = webAppStubBuild();
export default config;
