import { describe, expect, it } from "vitest";
import {
  androidCiChanged,
  appleCiChanged,
  clientBuildChanged,
  clientCiChanged,
  clientCiOutputs,
  computerUseCiChanged,
  electronBuildChanged,
  electronCiChanged,
  synchCiChanged,
  validateClientGate,
  websiteChanged,
} from "./client-ci-lib.mjs";

describe("client CI CLI", () => {
  it("selects every check when the pull request file list is incomplete", () => {
    expect(
      clientCiOutputs(["docs/testing.md"], { all: true, pullRequest: true })
    ).toEqual({
      client: true,
      apple: true,
      android: true,
      computer_use: true,
      electron: true,
      synch: true,
      workflows: true,
      website: true,
    });
  });

  it("selects client-owned and build-input changes", () => {
    expect(clientCiChanged(["docs/testing.md", "clients/packages/ui/index.ts"])).toBe(
      true
    );
    expect(clientCiChanged(["pnpm-lock.yaml"])).toBe(true);
    expect(
      clientCiChanged([".github/actions/setup-macos-cache/install-node-modules.sh"])
    ).toBe(true);
    expect(clientBuildChanged([".github/actions/station-native/action.yml"])).toBe(
      true
    );
    expect(
      clientCiChanged(["systems/apps/salix_agent/priv/dynamic_ui/card-contract.json"])
    ).toBe(true);
    expect(clientCiChanged(["systems/apps/salix_agent/priv/model_catalog.json"])).toBe(
      true
    );
    expect(
      clientBuildChanged(["systems/apps/salix_agent/priv/model_catalog.json"])
    ).toBe(false);
    expect(clientCiChanged(["docs/testing.md", "systems/README.md"])).toBe(false);
  });

  it("selects the checks that use the pinned Node action", () => {
    const paths = [".github/actions/setup-pinned-node/action.yml"];
    expect(clientCiChanged(paths)).toBe(true);
    expect(electronCiChanged(paths)).toBe(true);
    expect(computerUseCiChanged(paths)).toBe(true);
    expect(androidCiChanged(paths)).toBe(true);
  });

  it("routes helper changes to native checks without browser or Electron suites", () => {
    const root = "systems/station/computer-use/";
    const inputs = [
      `${root}native/macos/ComputerUseHost/Sources/CommaComputerUseDaemon/PermissionAuthWindow.swift`,
      `${root}native/macos/ComputerUseHost/Tests/CUTests/PermissionAuthorizationTests.swift`,
      `${root}native/macos/patches/permission-flow-display-name.patch`,
      `${root}scripts/package-computer-use-helper.sh`,
      `${root}scripts/test_packaged_computer_use.py`,
      "systems/station/vendor/serve-sim/Sources/SimNative/FrameCapture.swift",
      ".github/actions/host-snapshot/computer-use.sh",
      "clients/apps/electron/e2e/computer-use-permissions.spec.ts",
    ];
    for (const input of inputs) {
      expect(clientCiChanged([input])).toBe(false);
      expect(computerUseCiChanged([input])).toBe(true);
    }
    expect(clientBuildChanged(inputs)).toBe(true);
    expect(computerUseCiChanged(["docs/testing.md"])).toBe(false);
    expect(clientCiChanged([...inputs, "clients/packages/ui/src/button.tsx"])).toBe(
      true
    );
    expect(computerUseCiChanged(["pnpm-lock.yaml"])).toBe(true);
    expect(computerUseCiChanged(["systems/station/src/main.ts"])).toBe(false);
    expect(computerUseCiChanged(["clients/packages/ui/src/button.tsx"])).toBe(false);
    expect(computerUseCiChanged(["clients/apps/electron/src/main/open-wait.ts"])).toBe(
      true
    );
  });

  it("runs the Mac apps server's Swift tests and still builds Electron for it", () => {
    const source =
      "clients/apps/electron/native/macos/MacAppsHost/Sources/MacApps/Tool.swift";
    expect(computerUseCiChanged([source])).toBe(true);
    expect(electronCiChanged([source])).toBe(true);
  });

  it("runs the macOS E2E job only for code Electron bundles", () => {
    for (const input of [
      "clients/apps/web/src/main.tsx",
      "clients/apps/admin/src/App.tsx",
      "clients/apps/bft/src/index.tsx",
      "clients/apps/apple/project.yml",
      "clients/packages/apple-core/Sources/CommaCore/Router.swift",
      "clients/packages/app/README.md",
      "website/src/index.tsx",
      "docs/testing.md",
    ]) {
      expect(electronCiChanged([input])).toBe(false);
    }
    for (const input of [
      "clients/apps/electron/src/main.ts",
      "clients/packages/app/src/App.tsx",
      "clients/packages/ui/src/button.tsx",
      "clients/e2e/p0/electron-smoke.spec.ts",
      "clients/playwright.config.ts",
      "pnpm-lock.yaml",
    ]) {
      expect(electronCiChanged([input])).toBe(true);
    }
    expect(
      electronCiChanged([
        "clients/apps/web/src/main.tsx",
        "clients/packages/ui/src/button.tsx",
      ])
    ).toBe(true);
  });

  it("runs the Synchronicity smoke only for its pinned binary and client", () => {
    for (const input of [
      "clients/apps/electron/scripts/synch-release.ts",
      "clients/apps/electron/src/main/modules/synchronicity/control.proto",
      "clients/apps/electron/src/main/test/synchronicity-control.test.ts",
      "clients/scripts/synch-smoke.mjs",
      "clients/vitest.host-smoke.config.ts",
      "pnpm-lock.yaml",
      ".github/workflows/client-checks.yml",
    ]) {
      expect(synchCiChanged([input])).toBe(true);
    }
    expect(synchCiChanged(["clients/apps/electron/src/main.ts"])).toBe(false);
    expect(synchCiChanged(["clients/packages/ui/src/button.tsx"])).toBe(false);
  });

  it("maps the macOS and cross-platform jobs to their own outputs", () => {
    const jobs = {
      changes: {
        result: "success",
        outputs: { client: "true", electron: "false", synch: "false" },
      },
      "e2e-browser": { result: "success" },
      "e2e-test": { result: "skipped" },
      "synch-binary-smoke": { result: "skipped" },
    };
    expect(validateClientGate(jobs)).toEqual([]);
    jobs.changes.outputs.electron = "true";
    expect(validateClientGate(jobs)).toEqual([
      "Client job e2e-test was skipped; expected success.",
    ]);
  });

  it("expects a pull request's full E2E jobs to skip unless it has the full-e2e label", () => {
    const jobs = {
      changes: {
        result: "success",
        outputs: { client: "true", electron: "true", synch: "true" },
      },
      "unit-test": { result: "success" },
      "e2e-browser": { result: "skipped" },
      "e2e-browser-side": { result: "skipped" },
      "e2e-test": { result: "skipped" },
      "e2e-electron-shell": { result: "skipped" },
      "synch-binary-smoke": { result: "skipped" },
    };
    // A pull request without the label: they skip, and must.
    expect(validateClientGate(jobs, { fullE2e: false })).toEqual([]);
    jobs["unit-test"].result = "skipped";
    expect(validateClientGate(jobs, { fullE2e: false })).toEqual([
      "Client job unit-test was skipped; expected success.",
    ]);
    jobs["unit-test"].result = "success";
    // Main, or a pull request with the label: they run and must pass.
    expect(validateClientGate(jobs, { fullE2e: true })).toEqual([
      "Client job e2e-browser was skipped; expected success.",
      "Client job e2e-browser-side was skipped; expected success.",
      "Client job e2e-test was skipped; expected success.",
      "Client job e2e-electron-shell was skipped; expected success.",
      "Client job synch-binary-smoke was skipped; expected success.",
    ]);
  });

  it("requires native checks while unrelated jobs skip for helper-only changes", () => {
    const jobs = {
      changes: {
        result: "success",
        outputs: {
          client: "false",
          computer_use: "true",
          workflows: "true",
        },
      },
      "e2e-browser": { result: "skipped" },
      "e2e-test": { result: "skipped" },
      "computer-use": { result: "failure" },
    };
    expect(validateClientGate(jobs)).toEqual([
      "Client job computer-use was failure; expected success.",
    ]);
    jobs["computer-use"].result = "success";
    expect(validateClientGate(jobs)).toEqual([]);
    Object.assign(jobs, { "workflow-checks": { result: "skipped" } });
    expect(validateClientGate(jobs)).toEqual([
      "Client job workflow-checks was skipped; expected success.",
    ]);
    Object.assign(jobs, { "workflow-checks": { result: "success" } });
    expect(validateClientGate(jobs)).toEqual([]);
    jobs.changes.outputs.computer_use = "false";
    jobs["computer-use"].result = "skipped";
    expect(validateClientGate(jobs)).toEqual([]);
  });

  it("passes a change outside the clients with every job skipped", () => {
    const jobs = {
      changes: {
        result: "success",
        outputs: { client: "false", workflows: "false" },
      },
      "workflow-checks": { result: "skipped" },
      "unit-test": { result: "skipped" },
    };
    expect(validateClientGate(jobs)).toEqual([]);
    jobs["unit-test"].result = "success";
    expect(validateClientGate(jobs)).toEqual([
      "Client job unit-test was success; expected skipped.",
    ]);
  });

  it("selects Apple source and build configuration changes", () => {
    const inputs = [
      "clients/apps/apple/project.yml",
      "clients/packages/apple-core/Sources/CommaCore/Router.swift",
      "clients/packages/apple-core/Tests/CommaCoreTests/RouterTests.swift",
      ".github/workflows/ios-testflight.yml",
      ".github/workflows/client-checks.yml",
      ".github/actions/setup-apple-build/action.yml",
      ".github/scripts/lanes.sh",
    ];
    for (const input of inputs) {
      expect(appleCiChanged([input])).toBe(true);
    }
    expect(
      appleCiChanged([
        "clients/apps/apple/README.md",
        "clients/packages/apple-core/README.md",
        ".github/actions/setup-apple-build/README.md",
        "clients/apps/electron/src/main.ts",
        "clients/packages/app/src/App.tsx",
        "website/src/index.tsx",
      ])
    ).toBe(false);
    // The app carries the client core: its sources and the lockfile build it.
    for (const input of [
      "clients/packages/core/src/timeline.ts",
      "clients/packages/core-kernel/src/store.ts",
      "pnpm-lock.yaml",
    ])
      expect(appleCiChanged([input])).toBe(true);
  });

  it("requires the Apple build only when Apple inputs changed", () => {
    const jobs = {
      changes: {
        result: "success",
        outputs: { client: "false", electron: "false", apple: "true" },
      },
      "e2e-test": { result: "skipped" },
      "apple-ios-build": { result: "failure" },
    };
    expect(validateClientGate(jobs)).toEqual([
      "Client job apple-ios-build was failure; expected success.",
    ]);
    jobs["apple-ios-build"].result = "skipped";
    expect(validateClientGate(jobs)).toEqual([
      "Client job apple-ios-build was skipped; expected success.",
    ]);
    jobs["apple-ios-build"].result = "success";
    expect(validateClientGate(jobs)).toEqual([]);
    jobs.changes.outputs.client = "true";
    jobs.changes.outputs.electron = "true";
    jobs.changes.outputs.apple = "false";
    jobs["e2e-test"].result = "success";
    jobs["apple-ios-build"].result = "skipped";
    expect(validateClientGate(jobs)).toEqual([]);
  });

  it("runs only the Android checks for Android project changes", () => {
    const inputs = [
      "clients/apps/android/app/src/main/java/surf/comma/android/MainActivity.kt",
      "clients/apps/android/app/build.gradle.kts",
      "clients/apps/android/version.properties",
      ".github/workflows/client-checks.yml",
    ];
    for (const input of inputs) {
      expect(androidCiChanged([input])).toBe(true);
    }
    const android = inputs.slice(0, 3);
    expect(clientCiChanged(android)).toBe(false);
    expect(electronCiChanged(android)).toBe(false);
    expect(clientBuildChanged(android)).toBe(false);
    expect(websiteChanged(android)).toBe(false);
    expect(
      androidCiChanged([
        "clients/apps/android/README.md",
        "clients/apps/apple/project.yml",
        "clients/packages/ui/src/button.tsx",
      ])
    ).toBe(false);
    // The app carries the client core: its sources and the lockfile build it.
    for (const input of [
      "clients/packages/core/src/timeline.ts",
      "clients/packages/core-kernel/src/store.ts",
      "clients/shared/i18n/messages/en.json",
      ".github/workflows/android-release.yml",
      ".github/scripts/android_signing.py",
      ".github/scripts/public_mirror.py",
      ".github/actions/setup-pinned-node/action.yml",
      ".github/actions/setup-android/action.yml",
      ".github/scripts/lanes.sh",
      "package.json",
      "pnpm-lock.yaml",
    ])
      expect(androidCiChanged([input])).toBe(true);

    const jobs = {
      changes: {
        result: "success",
        outputs: { client: "false", electron: "false", android: "true" },
      },
      "e2e-test": { result: "skipped" },
      "android-checks": { result: "failure" },
    };
    expect(validateClientGate(jobs)).toEqual([
      "Client job android-checks was failure; expected success.",
    ]);
    jobs["android-checks"].result = "success";
    expect(validateClientGate(jobs)).toEqual([]);
    jobs.changes.outputs.android = "false";
    jobs["android-checks"].result = "skipped";
    expect(validateClientGate(jobs)).toEqual([]);
  });

  it("skips JS/Electron/mobile checks for standalone Pion workspace changes", () => {
    const pionInputs = [
      "clients/pion/pion.toml",
      "clients/pion/packages/comma_ui/src/button.pion",
      "clients/pion/packages/comma_core/src/core.pion",
      "clients/pion/scripts/gen-tokens.mjs",
    ];
    expect(clientCiChanged(pionInputs)).toBe(false);
    expect(electronCiChanged(pionInputs)).toBe(false);
    expect(clientBuildChanged(pionInputs)).toBe(false);
    expect(websiteChanged(pionInputs)).toBe(false);
    expect(androidCiChanged(pionInputs)).toBe(false);
    expect(appleCiChanged(pionInputs)).toBe(false);
  });

  it("builds the phone apps for message-only changes on main, not on a pull request", () => {
    const messages = ["clients/shared/i18n/messages/en.json"];
    expect(appleCiChanged(messages)).toBe(true);
    expect(androidCiChanged(messages)).toBe(true);
    expect(appleCiChanged(messages, { pullRequest: true })).toBe(false);
    expect(androidCiChanged(messages, { pullRequest: true })).toBe(false);
    // Unit Test starts the bundle in Hermes for every client change.
    expect(clientCiChanged(messages)).toBe(true);
    const runtime = ["clients/packages/i18n/src/runtime.ts"];
    expect(appleCiChanged(runtime, { pullRequest: true })).toBe(true);
    expect(androidCiChanged(runtime, { pullRequest: true })).toBe(true);
  });

  it("builds the Electron deliverable only for what the Electron app bundles", () => {
    for (const path of [
      "clients/apps/admin/src/App.tsx",
      "clients/apps/bft/src/App.tsx",
      "clients/apps/web/src/main.tsx",
    ]) {
      expect(clientBuildChanged([path])).toBe(true);
      expect(electronBuildChanged([path])).toBe(false);
    }
    expect(electronBuildChanged(["clients/packages/ui/src/button.tsx"])).toBe(true);
    expect(electronBuildChanged(["clients/shared/i18n/messages/en.json"])).toBe(true);
    expect(electronBuildChanged([".github/actions/station-native/action.yml"])).toBe(
      true
    );

    const jobs = {
      changes: { result: "success", outputs: { client: "true", electron: "false" } },
      "build-web": { result: "success" },
      "build-electron": { result: "skipped" },
    };
    expect(validateClientGate(jobs)).toEqual([]);
    jobs.changes.outputs.electron = "true";
    expect(validateClientGate(jobs)).toEqual([
      "Client job build-electron was skipped; expected success.",
    ]);
  });

  it("does not rebuild deliverables for test-only or documentation changes", () => {
    expect(clientBuildChanged(["clients/packages/ui/src/button.test.tsx"])).toBe(false);
    expect(clientBuildChanged(["clients/apps/electron/e2e/startup.spec.ts"])).toBe(
      false
    );
    expect(clientBuildChanged(["clients/README.md"])).toBe(false);
    expect(clientBuildChanged(["clients/packages/ui/src/button.tsx"])).toBe(true);
    expect(clientBuildChanged(["pnpm-lock.yaml"])).toBe(true);
    expect(clientBuildChanged([".github/actions/r2-artifact/transfer.sh"])).toBe(true);
  });

  it("runs the browser jobs and the website smoke, not builds, for the Chromium installer", () => {
    const files = [".github/scripts/install-playwright-chromium.sh"];
    expect(clientCiChanged(files)).toBe(true);
    expect(websiteChanged(files)).toBe(true);
    expect(clientBuildChanged(files)).toBe(false);
    expect(electronCiChanged(files)).toBe(false);
  });

  it("runs only the browser jobs, the website smoke and Workflow Checks for the Chromium installer", () => {
    const files = [".github/scripts/install-playwright-chromium.sh"];
    for (const pullRequest of [true, false]) {
      expect(clientCiOutputs(files, { pullRequest })).toMatchObject({
        client: true,
        website: true,
        workflows: true,
        computer_use: false,
        electron: false,
        synch: false,
        apple: false,
        android: false,
      });
    }
    expect(clientCiOutputs(files, { scope: "build" })).toMatchObject({
      client: false,
      electron: false,
      apple: false,
      android: false,
    });
  });

  it("selects Electron checks and Workflow Checks for the native snapshot key", () => {
    const files = [".github/scripts/e2e-native-key.sh"];
    for (const pullRequest of [true, false]) {
      expect(clientCiOutputs(files, { pullRequest })).toEqual({
        client: false,
        website: false,
        workflows: true,
        computer_use: false,
        electron: true,
        synch: false,
        apple: false,
        android: false,
      });
    }
    expect(electronBuildChanged(files)).toBe(false);
  });

  it("runs Workflow Checks for the macOS signing setup and its test", () => {
    for (const file of [
      "clients/apps/electron/scripts/configure-macos-signing.sh",
      "clients/apps/electron/scripts/test_configure_macos_signing.py",
    ]) {
      expect(clientCiOutputs([file], { pullRequest: true })).toMatchObject({
        workflows: true,
      });
    }
  });

  it("runs only Workflow Checks for the Actions cache cleanup", () => {
    const files = [
      ".github/workflows/comma-pion-pr-cache-cleanup.yml",
      ".github/scripts/prune_actions_caches.py",
      ".github/scripts/test_prune_actions_caches.py",
    ];
    for (const pullRequest of [true, false]) {
      expect(clientCiOutputs(files, { pullRequest })).toEqual({
        client: false,
        apple: false,
        android: false,
        computer_use: false,
        electron: false,
        synch: false,
        workflows: true,
        website: false,
      });
    }
  });

  it("routes website edits separately from client E2E and builds", () => {
    const files = ["website/src/copy/zh-CN.json"];
    expect(clientCiChanged(files)).toBe(false);
    expect(clientBuildChanged(files)).toBe(false);
    expect(websiteChanged(files)).toBe(true);
    expect(websiteChanged(["clients/apps/electron/src/main.ts"])).toBe(false);
    // The site reads only the analytics package, the design tokens and the
    // TypeScript settings of the clients.
    expect(
      websiteChanged(["clients/packages/app/src/components/CommaProductMark.tsx"])
    ).toBe(false);
    expect(websiteChanged(["clients/packages/core/src/tasks.ts"])).toBe(false);
    expect(websiteChanged(["clients/packages/ui/src/styles/theme.css"])).toBe(true);
    expect(websiteChanged(["clients/packages/analytics/src/index.ts"])).toBe(true);
    expect(websiteChanged(["clients/shared/i18n/messages/zh-CN.json"])).toBe(true);
    expect(websiteChanged(["clients/packages/i18n/src/index.ts"])).toBe(false);
    expect(websiteChanged(["clients/tsconfig.base.json"])).toBe(true);
    expect(websiteChanged(["pnpm-lock.yaml"])).toBe(true);
    expect(websiteChanged(["systems/apps/salix_agent/priv/model_catalog.json"])).toBe(
      true
    );
  });

  it("requires website checks while unrelated client jobs are skipped", () => {
    const jobs = {
      changes: { result: "success", outputs: { client: "false", website: "true" } },
      "website-smoke": { result: "success" },
      "build-website": { result: "success" },
      e2e: { result: "skipped" },
    };
    expect(validateClientGate(jobs)).toEqual([]);
    jobs["website-smoke"].result = "failure";
    expect(validateClientGate(jobs)).toEqual([
      "Client job website-smoke was failure; expected success.",
    ]);
  });

  it("requires all heavy jobs only for client changes", () => {
    const jobs = {
      changes: { result: "success", outputs: { client: "true" } },
      static: { result: "success" },
      e2e: { result: "failure" },
    };
    expect(validateClientGate(jobs)).toEqual([
      "Client job e2e was failure; expected success.",
    ]);
    jobs.changes.outputs.client = "false";
    jobs.static.result = "skipped";
    jobs.e2e.result = "skipped";
    expect(validateClientGate(jobs)).toEqual([]);
  });

  it("fails closed when change detection fails", () => {
    expect(validateClientGate({ changes: { result: "failure" } })).toEqual([
      "Client change detection did not succeed.",
    ]);
  });

  it("allows allowlisted skips only after queue-reuse succeeds", () => {
    const jobs = {
      changes: {
        result: "success",
        outputs: {
          client: "true",
          workflows: "true",
          apple: "true",
          android: "true",
          computer_use: "true",
          website: "true",
        },
      },
      "queue-reuse": { result: "success" },
      "workflow-checks": { result: "skipped" },
      "typecheck-lint-format": { result: "skipped" },
      "unit-test": { result: "skipped" },
      "unit-node-linux": { result: "skipped" },
      "unit-jsdom": { result: "skipped" },
      "browser-component-test": { result: "skipped" },
      "apple-ios-build": { result: "skipped" },
      "android-unit-test": { result: "skipped" },
      "computer-use": { result: "skipped" },
      "website-smoke": { result: "skipped" },
      "android-checks": { result: "success" },
      "e2e-browser": { result: "success" },
    };
    const reused = [
      "workflow-checks",
      "typecheck-lint-format",
      "unit-test",
      "unit-node-linux",
      "unit-jsdom",
      "browser-component-test",
      "apple-ios-build",
      "android-unit-test",
      "computer-use",
      "website-smoke",
    ];
    expect(validateClientGate(jobs, { reusedJobs: reused })).toEqual([]);
    // Release/variants matrix job and E2E jobs may never be skipped through reusedJobs.
    expect(
      validateClientGate(
        {
          changes: { result: "success", outputs: { client: "true", android: "true" } },
          "queue-reuse": { result: "success" },
          "android-checks": { result: "skipped" },
          "e2e-browser": { result: "skipped" },
        },
        { reusedJobs: ["android-checks", "e2e-browser"] }
      )
    ).toEqual([
      "Client job android-checks was skipped; expected success.",
      "Client job e2e-browser was skipped; expected success.",
    ]);
    // If queue-reuse did not succeed, skipped jobs fail the gate.
    expect(
      validateClientGate(
        { ...jobs, "queue-reuse": { result: "failure" } },
        { reusedJobs: reused }
      )
    ).toEqual([
      "Client job workflow-checks was skipped; expected success.",
      "Client job typecheck-lint-format was skipped; expected success.",
      "Client job unit-test was skipped; expected success.",
      "Client job unit-node-linux was skipped; expected success.",
      "Client job unit-jsdom was skipped; expected success.",
      "Client job browser-component-test was skipped; expected success.",
      "Client job apple-ios-build was skipped; expected success.",
      "Client job android-unit-test was skipped; expected success.",
      "Client job computer-use was skipped; expected success.",
      "Client job website-smoke was skipped; expected success.",
    ]);
    // Partial matrix runs (browser-component-test / android-checks) must still succeed.
    expect(
      validateClientGate(
        {
          changes: { result: "success", outputs: { client: "true", android: "true" } },
          "queue-reuse": { result: "success" },
          "browser-component-test": { result: "success" },
          "android-checks": { result: "success" },
        },
        { reusedJobs: ["unit-test", "android-unit-test"] }
      )
    ).toEqual([]);
  });

  it("allows skipping build-web only with an authorized reuseJob", () => {
    const buildJobs = {
      changes: {
        result: "success",
        outputs: { client: "true", electron: "true", website: "true" },
      },
      "build-web": { result: "skipped" },
      "build-website": { result: "success" },
      "build-electron": { result: "success" },
    };
    expect(
      validateClientGate(buildJobs, {
        reusedJobs: ["build-web"],
        reuseJob: "changes",
      })
    ).toEqual([]);
    // Default reuseJob ("queue-reuse") rejects build-web skips when queue-reuse is absent.
    expect(validateClientGate(buildJobs, { reusedJobs: ["build-web"] })).toEqual([
      "Client job build-web was skipped; expected success.",
    ]);
    // Unknown reuseJob values never authorize skips even if that job succeeded.
    expect(
      validateClientGate(
        { ...buildJobs, custom: { result: "success" } },
        {
          reusedJobs: ["build-web"],
          reuseJob: "custom" as "queue-reuse",
        }
      )
    ).toEqual(["Client job build-web was skipped; expected success."]);
    // build-website and build-electron can never be skipped through reusedJobs.
    expect(
      validateClientGate(
        {
          changes: {
            result: "success",
            outputs: { client: "true", electron: "true", website: "true" },
          },
          "build-web": { result: "skipped" },
          "build-website": { result: "skipped" },
          "build-electron": { result: "skipped" },
        },
        {
          reusedJobs: ["build-web", "build-website", "build-electron"],
          reuseJob: "changes",
        }
      )
    ).toEqual([
      "Client job build-website was skipped; expected success.",
      "Client job build-electron was skipped; expected success.",
    ]);
  });
});
