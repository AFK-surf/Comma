import { describe, expect, it } from "vitest";
import { resolveElectronE2eHooks } from "../e2e-hooks";

describe("Electron e2e hooks", () => {
  it("stays disabled outside Playwright test launches", () => {
    expect(
      resolveElectronE2eHooks({
        env: {
          COMMA_API_BASE_URL: "https://api.comma.test",
          COMMA_ELECTRON_E2E_ACTIVATE_STATUS_TRAY_SETTINGS: "1",
          COMMA_ELECTRON_E2E_DOCK_UPDATE_BLOCKED_MARKER_FILE_PATH:
            "/tmp/evil-dock-blocked",
          COMMA_ELECTRON_E2E_DOCK_UPDATE_RELEASE_FILE_PATH: "/tmp/evil-dock-release",
          COMMA_ELECTRON_E2E_DEV_RENDERER_URL: "https://evil-dev.example",
          COMMA_ELECTRON_E2E_GOOGLE_ID_TOKEN: "provider-id-token",
          COMMA_ELECTRON_E2E_LAUNCH_AT_LOGIN_DISABLED_MARKER_FILE_PATH:
            "/tmp/evil-login-disabled",
          COMMA_ELECTRON_E2E_LAUNCH_AT_LOGIN_STATUS: "requires-approval",
          COMMA_ELECTRON_E2E_MAIN_READY_BLOCKED_MARKER_FILE_PATH:
            "/tmp/evil-main-ready-blocked",
          COMMA_ELECTRON_E2E_MAIN_READY_RELEASE_FILE_PATH:
            "/tmp/evil-main-ready-release",
          COMMA_ELECTRON_E2E_OPERATING_SYSTEM: "macos",
          COMMA_ELECTRON_E2E_MENU_BAR_HIDDEN_MARKER_FILE_PATH: "/tmp/evil-menu-hidden",
          COMMA_ELECTRON_E2E_STATUS_TRAY_OPEN_MAIN_BLOCKED_MARKER_FILE_PATH:
            "/tmp/evil-tray-open-blocked",
          COMMA_ELECTRON_E2E_STATUS_TRAY_OPEN_MAIN_RELEASE_FILE_PATH:
            "/tmp/evil-tray-open-release",
          COMMA_ELECTRON_RENDERER_URL: "https://evil.example",
          COMMA_ELECTRON_E2E_CONNECTOR_MODE: "static",
          NODE_ENV: "development",
        },
        isPackaged: false,
      })
    ).toEqual({});
    expect(
      resolveElectronE2eHooks({
        env: {
          COMMA_API_BASE_URL: "https://api.comma.test",
          COMMA_ELECTRON_E2E_ACTIVATE_STATUS_TRAY_SETTINGS: "1",
          COMMA_ELECTRON_E2E_DOCK_UPDATE_BLOCKED_MARKER_FILE_PATH:
            "/tmp/evil-dock-blocked",
          COMMA_ELECTRON_E2E_DOCK_UPDATE_RELEASE_FILE_PATH: "/tmp/evil-dock-release",
          COMMA_ELECTRON_E2E_DEV_RENDERER_URL: "https://evil-dev.example",
          COMMA_ELECTRON_E2E_GOOGLE_ID_TOKEN: "provider-id-token",
          COMMA_ELECTRON_E2E_LAUNCH_AT_LOGIN_DISABLED_MARKER_FILE_PATH:
            "/tmp/evil-login-disabled",
          COMMA_ELECTRON_E2E_LAUNCH_AT_LOGIN_STATUS: "requires-approval",
          COMMA_ELECTRON_E2E_MAIN_READY_BLOCKED_MARKER_FILE_PATH:
            "/tmp/evil-main-ready-blocked",
          COMMA_ELECTRON_E2E_MAIN_READY_RELEASE_FILE_PATH:
            "/tmp/evil-main-ready-release",
          COMMA_ELECTRON_E2E_OPERATING_SYSTEM: "macos",
          COMMA_ELECTRON_E2E_MENU_BAR_HIDDEN_MARKER_FILE_PATH: "/tmp/evil-menu-hidden",
          COMMA_ELECTRON_E2E_STATUS_TRAY_OPEN_MAIN_BLOCKED_MARKER_FILE_PATH:
            "/tmp/evil-tray-open-blocked",
          COMMA_ELECTRON_E2E_STATUS_TRAY_OPEN_MAIN_RELEASE_FILE_PATH:
            "/tmp/evil-tray-open-release",
          COMMA_ELECTRON_RENDERER_URL: "https://evil.example",
          COMMA_ELECTRON_E2E_CONNECTOR_MODE: "static",
          NODE_ENV: "test",
        },
        isPackaged: true,
      })
    ).toEqual({});
  });
});
