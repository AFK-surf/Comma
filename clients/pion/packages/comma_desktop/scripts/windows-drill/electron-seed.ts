// The drill's Electron app data (windows-drill.ps1 step 4b), written by the real Electron: its `safeStorage` (Local
// State's DPAPI-sealed key, AES-GCM) under the Electron app's own SecureSessionStore (clients/apps/electron/src/main/
// secure-store.ts), bundled with esbuild and run as Electron's main process. Made-up account only.
//
//   DRILL_MODE=write|verify DRILL_USER_DATA=<%APPDATA%\@comma-staging> DRILL_RESULT=<file.json> electron <bundle>.cjs
//
// write: one signed-in account, then reads it back; verify (a second, fresh process): reads it back only. The result
// file says what matched, never the token.
import { writeFileSync } from "node:fs";
import { app, safeStorage } from "electron";
import { SecureSessionStore } from "../../../../../apps/electron/src/main/secure-store";

export const DRILL_ACCOUNT = {
  audience: "https://salix-staging.comma.surf",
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
      if (mode === "write") {
        await store.setSession({
          ...DRILL_ACCOUNT,
          expiresAtEpochSeconds: Math.floor(Date.now() / 1000) + 30 * 24 * 3600,
        });
      }
      const snap = store.getVaultSnapshot();
      const active = snap.status === "readable" ? snap.active : undefined;
      finish({
        ok:
          encryption &&
          snap.status === "readable" &&
          snap.storageVersion === 3 &&
          active?.email === DRILL_ACCOUNT.email &&
          active?.token === DRILL_ACCOUNT.token &&
          active?.audience === DRILL_ACCOUNT.audience,
        mode,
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
