import { execFileSync } from "node:child_process";
import { appendFile } from "node:fs/promises";

const exactClientFiles = new Set([
  ".npmrc",
  "package.json",
  "pnpm-lock.yaml",
  "pnpm-workspace.yaml",
  ".github/workflows/client-build.yml",
  ".github/workflows/client-checks.yml",
  // Generated from the card templates; a client test checks that it is current.
  "systems/apps/salix_agent/priv/dynamic_ui/card-contract.json",
  // Read by ModelSettings.test.tsx and website/models-catalog.ts.
  "systems/apps/salix_agent/priv/model_catalog.json",
]);

// A standalone Gradle project: no JS package, Electron build or other client uses it.
const androidRoot = "clients/apps/android/";
// A standalone Pion + Invar workspace: no JS package, Electron build or other client uses it;
// checked by .github/workflows/comma-pion-ci.yml.
const pionRoot = "clients/pion/";
// Both phone apps carry the client core as Hermes bytecode, bundled from these packages' sources.
const mobileCoreSources = [
  "clients/packages/core/",
  "clients/packages/core-kernel/",
  "clients/packages/chat-contract/",
  "clients/packages/session-contract/",
  "clients/packages/recommendation-contract/",
  "clients/packages/mesh/",
  "clients/packages/i18n/",
  "clients/shared/i18n/",
];
// The messages change only the text in that bundle. Unit Test starts the bundle in
// Hermes (packages/core/scripts/mobile-check.ts), so a pull request that changes only
// messages does not build the phone apps. On main they still build and publish.
const mobileMessages = "clients/shared/i18n/messages/";

function mobileCoreChanged(path, { pullRequest }) {
  return (
    mobileCoreSources.some((root) => path.startsWith(root)) &&
    !(pullRequest && path.startsWith(mobileMessages))
  );
}

export function isClientCiPath(path) {
  return (
    exactClientFiles.has(path) ||
    (path.startsWith("clients/") &&
      !path.startsWith(androidRoot) &&
      !path.startsWith(pionRoot)) ||
    path.startsWith("systems/station/computer-use/") ||
    path.startsWith(".github/actions/cache-i18n-catalogs/") ||
    // How every macOS client job installs its dependencies and caches.
    path.startsWith(".github/actions/setup-pinned-node/") ||
    path.startsWith(".github/actions/setup-macos-cache/")
  );
}

const helperRoot = "systems/station/computer-use/";

export function isComputerUseCiPath(path) {
  return (
    path.startsWith(`${helperRoot}native/macos/ComputerUseHost/`) ||
    path.startsWith(`${helperRoot}native/macos/patches/permission-flow-`) ||
    path === `${helperRoot}scripts/package-computer-use-helper.sh` ||
    path === `${helperRoot}scripts/test_packaged_computer_use.py` ||
    path === `${helperRoot}scripts/fixtures/permission_flow_panel.swift` ||
    path === "clients/apps/electron/e2e/computer-use-permissions.test.ts"
  );
}

// Installs Chromium for the Linux browser jobs and the website smoke; no build or app uses it.
const chromiumInstaller = ".github/scripts/install-playwright-chromium.sh";

export function clientCiChanged(paths) {
  return paths.some(
    (path) =>
      path === chromiumInstaller || (isClientCiPath(path) && !isComputerUseCiPath(path))
  );
}

// Inputs every client job shares: the toolchain, the lockfile and the workflow.
const sharedClientInputs = new Set([
  ".npmrc",
  "package.json",
  "pnpm-lock.yaml",
  "pnpm-workspace.yaml",
  ".github/workflows/client-checks.yml",
  "clients/package.json",
  "clients/playwright.config.ts",
  "clients/vitest.config.ts",
]);

const macAppsHostRoot = "clients/apps/electron/native/macos/MacAppsHost/";

export function computerUseCiChanged(paths) {
  // The helper checks build the Swift helper and run its own tests; client code
  // reaches them only through the one Electron module the probe spec imports.
  // The same macOS job runs the Mac apps MCP server's Swift tests.
  return paths.some(
    (path) =>
      isComputerUseCiPath(path) ||
      path.startsWith("systems/station/vendor/serve-sim/") ||
      path.startsWith(".github/actions/host-snapshot/") ||
      path.startsWith(macAppsHostRoot) ||
      sharedClientInputs.has(path) ||
      path === "clients/apps/electron/src/main/open-wait.ts" ||
      path.startsWith(".github/actions/setup-pinned-node/") ||
      path.startsWith(".github/actions/setup-macos-cache/")
  );
}

// Client apps the Electron app does not bundle; no package depends on them.
const outsideElectron = [
  "clients/apps/admin/",
  "clients/apps/apple/",
  "clients/apps/bft/",
  "clients/apps/web/",
  "clients/packages/apple-core/",
];

export function electronCiChanged(paths) {
  return paths.some(
    (path) =>
      path === ".github/scripts/e2e-native-key.sh" ||
      (isClientCiPath(path) &&
        !isComputerUseCiPath(path) &&
        !path.endsWith(".md") &&
        !outsideElectron.some((prefix) => path.startsWith(prefix)))
  );
}

const synchInputs = [
  "clients/scripts/synch-smoke.mjs",
  "clients/apps/electron/package.json",
  "clients/apps/electron/scripts/build-native.ts",
  "clients/apps/electron/scripts/synch-release.ts",
  "clients/apps/electron/src/main/modules/synchronicity/",
  "clients/apps/electron/src/main/test/synchronicity-control.test.ts",
  // The unit test harness the smoke's synchronicity-control test runs under.
  "clients/packages/test-utils/src/",
  "clients/scripts/install-electron.ts",
  "clients/vitest.host-smoke.config.ts",
  "clients/scripts/test/host-smoke.test.mjs",
  "clients/vitest.config.ts",
];

export function synchCiChanged(paths) {
  return paths.some(
    (path) =>
      sharedClientInputs.has(path) ||
      synchInputs.some(
        (input) => path === input || (input.endsWith("/") && path.startsWith(input))
      )
  );
}

export function appleCiChanged(paths, { pullRequest = false } = {}) {
  return paths.some(
    (path) =>
      path === ".github/workflows/ios-testflight.yml" ||
      path === ".github/workflows/client-checks.yml" ||
      path === "pnpm-lock.yaml" ||
      ((path.startsWith("clients/apps/apple/") ||
        path.startsWith("clients/packages/apple-core/") ||
        mobileCoreChanged(path, { pullRequest }) ||
        path.startsWith(".github/actions/setup-apple-build/") ||
        path === ".github/scripts/lanes.sh") &&
        !path.endsWith(".md"))
  );
}

export function androidCiChanged(paths, { pullRequest = false } = {}) {
  return paths.some(
    (path) =>
      path === ".github/workflows/client-checks.yml" ||
      path.startsWith(".github/actions/setup-android/") ||
      path === ".github/scripts/lanes.sh" ||
      path === ".github/workflows/android-release.yml" ||
      path.startsWith(".github/scripts/android") ||
      path === ".github/scripts/public_mirror.py" ||
      path === "clients/scripts/client-ci.mjs" ||
      path === "clients/scripts/client-ci-lib.mjs" ||
      path.startsWith(".github/actions/setup-pinned-node/") ||
      path.startsWith(".github/actions/setup-macos-cache/") ||
      path.startsWith(".github/actions/host-snapshot/") ||
      path.startsWith(".github/actions/synch-cache/") ||
      [
        ".npmrc",
        "package.json",
        "pnpm-workspace.yaml",
        "clients/package.json",
      ].includes(path) ||
      path === "pnpm-lock.yaml" ||
      ((path.startsWith(androidRoot) || mobileCoreChanged(path, { pullRequest })) &&
        !path.endsWith(".md"))
  );
}

// The macOS Electron deliverable: a client build change in what the Electron app bundles.
export function electronBuildChanged(paths) {
  return clientBuildChanged(
    paths.filter((path) => !outsideElectron.some((prefix) => path.startsWith(prefix)))
  );
}

export function clientBuildChanged(paths) {
  return paths.some((path) => {
    if (path.startsWith(".github/actions/r2-artifact/")) return true;
    // How the Electron build gets the station's native parts.
    if (path.startsWith(".github/actions/station-native/")) return true;
    if (path === "systems/apps/salix_agent/priv/model_catalog.json") return false;
    if (!isClientCiPath(path)) return false;
    if (!path.startsWith("clients/")) return true;
    return !(
      /\/(?:e2e|test|tests)\//.test(path) ||
      /\.(?:test|spec|stories)\.[^/]+$/.test(path) ||
      path.endsWith(".md")
    );
  });
}

// The marketing site reads only these outside website/: the analytics package,
// the app's messages (the documentation's pictures of the app, in
// website/docs-pages.ts), the design tokens (website/css-variables.ts and its
// stylesheets), the TypeScript settings its own tsconfigs extend, and the
// released model catalog (website/models-catalog.ts).
const websiteClientInputs = [
  "clients/packages/analytics/",
  "clients/shared/i18n/messages/",
  "clients/packages/ui/src/styles/theme.css",
  "clients/tsconfig.base.json",
  "clients/tsconfig.node.json",
  "systems/apps/salix_agent/priv/model_catalog.json",
];

export function websiteChanged(paths) {
  return paths.some(
    (path) =>
      path.startsWith("website/") ||
      websiteClientInputs.some((input) => path.startsWith(input)) ||
      path === "clients/package.json" ||
      path === "clients/.oxlintrc.json" ||
      path === "clients/.prettierrc.json" ||
      path === "clients/.prettierignore" ||
      path === "clients/scripts/client-ci.mjs" ||
      path === "clients/scripts/client-ci-lib.mjs" ||
      path === chromiumInstaller ||
      (exactClientFiles.has(path) && !path.startsWith("systems/"))
  );
}

// What Workflow Checks validates: the workflows, their actions and the CI scripts.
export function workflowCiChanged(paths) {
  return paths.some(
    (path) =>
      path.startsWith(".github/") ||
      path.startsWith("scripts/") ||
      path.startsWith("clients/scripts/") ||
      path === "clients/apps/electron/scripts/configure-macos-signing.sh" ||
      path === "clients/apps/electron/scripts/test_configure_macos_signing.py" ||
      path === "resources/salix-system-files/skills/docs/render_docx.py"
  );
}

export function clientCiOutputs(
  files,
  {
    all = false,
    scope,
    pullRequest = false,
    androidFiles = files,
    androidAll = false,
  } = {}
) {
  const changed =
    all || (scope === "build" ? clientBuildChanged(files) : clientCiChanged(files));
  const outputs = {
    client: changed,
    apple: all || appleCiChanged(files, { pullRequest }),
    android: all || androidAll || androidCiChanged(androidFiles, { pullRequest }),
  };
  if (scope === "build") {
    outputs.electron = all || electronBuildChanged(files);
  } else {
    // Pull requests run the mac and cross-platform jobs only for their inputs;
    // main runs them for every client change.
    // The Chromium installer alone changes only the Linux browser jobs.
    const full =
      !pullRequest &&
      (all || clientCiChanged(files.filter((path) => path !== chromiumInstaller)));
    outputs.computer_use = all || full || computerUseCiChanged(files);
    outputs.electron = all || full || electronCiChanged(files);
    outputs.synch = all || full || synchCiChanged(files);
    outputs.workflows = all || workflowCiChanged(files);
  }
  outputs.website = all || websiteChanged(files);
  return outputs;
}

export function gitChangedFiles(base, head, cwd) {
  const output = execFileSync("git", ["diff", "--name-only", `${base}...${head}`], {
    cwd,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
  return output.split(/\r?\n/).filter(Boolean);
}

export async function writeGitHubOutput(path, key, value) {
  await appendFile(path, `${key}=${value}\n`);
}

const gateOutputs = {
  "android-checks": "android",
  "android-unit-test": "android",
  "apple-ios-build": "apple",
  "computer-use": "computer_use",
  "e2e-test": "electron",
  "e2e-electron-shell": "electron",
  "synch-binary-smoke": "synch",
  "website-smoke": "website",
  "build-website": "website",
  "build-electron": "electron",
  "workflow-checks": "workflows",
};

// Jobs a pull request runs only with the `full-e2e` label; main runs them for their inputs.
const fullE2eOnly = new Set([
  "e2e-browser",
  "e2e-browser-side",
  "e2e-electron-shell",
  "e2e-test",
  "synch-binary-smoke",
]);

// Jobs that `push: main` may skip when `queue-reuse` confirms green same-SHA
// Queue CI results and warm `refs/heads/main` caches. Release builds
// (`android-checks` release/variants shards, `build-electron`, `build-website`,
// `android-staging-release`) and E2E jobs are never reusable through this path.
const queueReusableJobs = new Set([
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
  "build-web",
]);

const validReuseJobs = new Set(["queue-reuse", "changes"]);

/**
 * Checks each client job's result against what the run asked of it. `fullE2e` is false for a pull request without
 * the `full-e2e` label: its full E2E and binary smoke jobs are expected to skip. `reusedJobs` names allowlisted
 * jobs skipped on `push: main` after the authorized `reuseJob` (`"queue-reuse"` or `"changes"`) succeeded and
 * verified identical green Queue CI coverage.
 */
export function validateClientGate(
  needs,
  { fullE2e = true, reusedJobs = [], reuseJob = "queue-reuse" } = {}
) {
  const changes = needs.changes;
  if (!changes || changes.result !== "success") {
    return ["Client change detection did not succeed."];
  }

  const reused =
    validReuseJobs.has(reuseJob) && needs[reuseJob]?.result === "success"
      ? new Set([...reusedJobs].filter((name) => queueReusableJobs.has(name)))
      : new Set();

  const jobResults = Object.entries(needs)
    .filter(([name]) => name !== "changes" && name !== "queue-reuse")
    .map(([name, job]) => [name, job.result]);
  return jobResults.flatMap(([name, result]) => {
    const output = gateOutputs[name] ?? "client";
    const expected =
      changes.outputs?.[output] === "true" &&
      (fullE2e || !fullE2eOnly.has(name)) &&
      !reused.has(name)
        ? "success"
        : "skipped";
    return result === expected
      ? []
      : [`Client job ${name} was ${result}; expected ${expected}.`];
  });
}
