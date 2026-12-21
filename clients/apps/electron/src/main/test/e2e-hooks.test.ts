import { describe, expect, it } from "vitest";
import { applyElectronE2eStartHooks, resolveElectronE2eHooks } from "../e2e-hooks";

const createUserDataPath = () => "/tmp/comma-e2e-user-data";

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

  it("runs an e2e's local run only in an unpackaged test launch, and only a valid one", () => {
    const localRun = {
      scope: {
        workspaceId: "ws-1",
        deviceId: "dev-1",
        userId: "user-1",
        userDisplay: "Lin",
        workspaceName: "Acme",
        deviceName: "Lin's Mac",
      },
      // As the window e2e writes it: no times, no folder.
      preferences: [
        {
          runtime: "claude",
          enabled: true,
          available: true,
          accountSource: "local_cli",
        },
      ],
      choice: null,
    };
    const env = {
      COMMA_ELECTRON_E2E_LOCAL_RUN: JSON.stringify(localRun),
      NODE_ENV: "test",
    };
    expect(
      resolveElectronE2eHooks({ env, isPackaged: false, createUserDataPath }).localRun
    ).toEqual(localRun);
    const hooks = resolveElectronE2eHooks({
      env: { NODE_ENV: "test" },
      isPackaged: false,
      createUserDataPath,
    });
    applyElectronE2eStartHooks(hooks, {
      COMMA_ELECTRON_E2E_LOCAL_RUN: env.COMMA_ELECTRON_E2E_LOCAL_RUN,
      COMMA_ELECTRON_E2E_COMPUTE_NODE_HOME: "/fixture/home",
      COMMA_ELECTRON_E2E_GOOGLE_ID_TOKEN: "fixture-id-token",
    });
    expect(hooks.computeNodeHome).toBe("/fixture/home");
    expect(hooks.localRun).toEqual(localRun);
    expect(hooks.googleIdToken).toBe("fixture-id-token");
    applyElectronE2eStartHooks(hooks, {});
    expect(hooks.computeNodeHome).toBeUndefined();
    expect(hooks.localRun).toBeUndefined();
    expect(hooks.googleIdToken).toBeUndefined();
    // Not set, a release, or a launch that is no test: none of it.
    expect(
      resolveElectronE2eHooks({
        env: { NODE_ENV: "test" },
        isPackaged: false,
        createUserDataPath,
      }).localRun
    ).toBeUndefined();
    expect(
      resolveElectronE2eHooks({ env, isPackaged: true, createUserDataPath }).localRun
    ).toBeUndefined();
    expect(
      resolveElectronE2eHooks({
        env: { ...env, NODE_ENV: "production" },
        isPackaged: false,
        createUserDataPath,
      }).localRun
    ).toBeUndefined();
    // A script the snapshot would refuse refuses the launch.
    expect(() =>
      resolveElectronE2eHooks({
        env: {
          ...env,
          COMMA_ELECTRON_E2E_LOCAL_RUN: JSON.stringify({ ...localRun, sheet: {} }),
        },
        isPackaged: false,
        createUserDataPath,
      })
    ).toThrow();
  });

  it("shows an e2e's draft preview only in an unpackaged test launch, and only a valid one", () => {
    const preview = {
      status: "error",
      workspaceId: "ws-1",
      draftId: "draft-1",
      errorCode: "permission_unverifiable",
      retryable: true,
    };
    const env = {
      COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW: JSON.stringify(preview),
      NODE_ENV: "test",
    };
    expect(
      resolveElectronE2eHooks({ env, isPackaged: false, createUserDataPath })
        .proactivePreview
    ).toEqual(preview);
    // A release, or a launch that is no test, has none of it.
    expect(
      resolveElectronE2eHooks({ env, isPackaged: true, createUserDataPath })
        .proactivePreview
    ).toBeUndefined();
    expect(
      resolveElectronE2eHooks({
        env: { ...env, NODE_ENV: "production" },
        isPackaged: false,
        createUserDataPath,
      }).proactivePreview
    ).toBeUndefined();
    // A state the bridge would refuse (text where none may be) refuses the launch.
    expect(() =>
      resolveElectronE2eHooks({
        env: {
          ...env,
          COMMA_ELECTRON_E2E_PROACTIVE_PREVIEW: JSON.stringify({
            ...preview,
            undoBanner: {},
          }),
        },
        isPackaged: false,
        createUserDataPath,
      })
    ).toThrow();
  });
});
