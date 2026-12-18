// The drill's Electron app data (windows-drill.ps1 step 4b), written by the real Electron: its `safeStorage` (Local
// State's DPAPI-sealed key, AES-GCM) under the Electron app's own SecureSessionStore (clients/apps/electron/src/main/
// secure-store.ts), bundled with esbuild and run as Electron's main process. Made-up account only.
//
//   DRILL_MODE=write|verify DRILL_USER_DATA=<%APPDATA%\@comma-staging or @comma> DRILL_RESULT=<file.json> [DRILL_AUDIENCE=<API>] electron <bundle>.cjs
//
// write: one signed-in account, then reads it back; and the person's own settings, none of them a default (dark theme,
// Chinese, one in-app shortcut turned off, Tasks first in the rail, usage analytics off), written by the Electron app's
// own AppPreferencesService into its app-preferences.json; verify (a second, fresh process): reads the account back
// only. The result file says what matched, never the token.
import { join } from "node:path";
import { readFileSync, writeFileSync } from "node:fs";
import { app, safeStorage } from "electron";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { AppPreferencesService } from "../../../../../apps/electron/src/main/app-preferences";
import { SecureSessionStore } from "../../../../../apps/electron/src/main/secure-store";

// (the settings the drill gives the Electron app: twohop.ps1 checks the inheriting build took these)
export const DRILL_SETTINGS = {
  appearance: { theme: "dark" as const },
  localePreference: "zh-CN" as const,
  appShortcutOverrides: { "go-tasks": null },
  sidebarNavOrder: ["tasks", "home", "inbox", "people", "drive", "apps", "plugins"],
  usageAnalyticsEnabled: false,
};

// (what the service asks of the OS, answered as a Windows machine with nothing granted or set)
async function writeSettings(): Promise<boolean> {
  const filePath = join(userData, "app-preferences.json");
  const prefs = await AppPreferencesService.open({
    filePath,
    platform: {
      authorizeSystemNotifications: () => false,
      getLaunchAtLogin: () => ({ enabled: false }),
      getSystemNotificationsStatus: () => "unknown" as never,
      setLaunchAtLogin: () => ({ enabled: false }),
      setShowInDock: () => undefined,
      setShowInMenuBar: () => undefined,
    },
  });
  await prefs.initializeClientSettings(defaultCommaClientSettings);
  const after = await prefs.update({ clientSettings: DRILL_SETTINGS });
  await prefs.close();
  const c = after.clientSettings;
  const matches = (
    c?.appearance.theme === "dark" &&
    c.localePreference === "zh-CN" &&
    c.usageAnalyticsEnabled === false &&
    c.sidebarNavOrder[0] === "tasks" &&
    c.appShortcutOverrides?.["go-tasks"] === null
  );
  if (!matches) return false;

  // Electron 6271 rejects unknown settings. Keep the full values the service wrote
  // for the drill (including all appearance fields) and let 6271 supply its own defaults.
  const stored = JSON.parse(readFileSync(filePath, "utf8"));
  stored.clientSettings = Object.fromEntries(
    Object.keys(DRILL_SETTINGS).map((key) => [key, stored.clientSettings[key]])
  );
  writeFileSync(filePath, `${JSON.stringify(stored, null, 2)}\n`);
  return true;
}

export const DRILL_ACCOUNT = {
  // (the channel's API, twohop.ps1's DRILL_AUDIENCE; staging when not given)
  audience: process.env.DRILL_AUDIENCE || "https://salix-staging.comma.surf",
  email: "lin@example.com",
  sessionId: "sess-drill-1",
  token: "tok-LEAKCANARY-drill-0001",
  userId: "user-drill-1",
};

const mode = process.env.DRILL_MODE ?? "";
const userData = process.env.DRILL_USER_DATA ?? "";
const resultPath = process.env.DRILL_RESULT ?? "";

function finish(result: Record<string, unknown>) {
  writeFileSync(resultPath, `${JSON.stringify(result, null, 2)}\n`);
  app.exit(result.ok === true ? 0 : 1);
}

if (!["write", "verify"].includes(mode) || !userData || !resultPath) {
  console.error("electron-seed: DRILL_MODE (write|verify), DRILL_USER_DATA and DRILL_RESULT are required");
  process.exit(2);
}
// (the Electron app's runtimeNamespace folder: clients/apps/electron/src/release-config.ts)
app.setPath("userData", userData);

app.whenReady().then(
  async () => {
    try {
      const encryption = safeStorage.isEncryptionAvailable();
      const store = await SecureSessionStore.open();
      let settingsWritten: boolean | null = null;
      if (mode === "write") {
        settingsWritten = await writeSettings();
        await store.setSession({
          ...DRILL_ACCOUNT,
          expiresAtEpochSeconds: Math.floor(Date.now() / 1000) + 30 * 24 * 3600,
        });
      }
      const snap = store.getVaultSnapshot();
      const active = snap.status === "readable" ? snap.active : undefined;
      finish({
        ok:
          settingsWritten !== false &&
          encryption &&
          snap.status === "readable" &&
          snap.storageVersion === 3 &&
          active?.email === DRILL_ACCOUNT.email &&
          active?.token === DRILL_ACCOUNT.token &&
          active?.audience === DRILL_ACCOUNT.audience,
        mode,
        settingsWritten,
        electron: process.versions.electron,
        encryptionAvailable: encryption,
        status: snap.status,
        storageVersion: snap.status === "readable" ? snap.storageVersion : null,
        emailMatches: active?.email === DRILL_ACCOUNT.email,
        tokenMatches: active?.token === DRILL_ACCOUNT.token,
      });
    } catch (error) {
      finish({ ok: false, mode, error: error instanceof Error ? error.message : String(error) });
    }
  },
  (error) => finish({ ok: false, mode, error: String(error) })
);
