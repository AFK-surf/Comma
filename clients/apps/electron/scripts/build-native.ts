import { execFile, execFileSync, spawn, spawnSync } from "node:child_process";
import { AsyncLocalStorage } from "node:async_hooks";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  renameSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { promisify } from "node:util";
import { dirname, join, resolve } from "node:path";
import {
  crossCompilingMacOS,
  targetArch as arch,
  targetPlatform as platform,
} from "./build-target";
import { getCommaReleaseConfig } from "../src/release-config";
import {
  computerUseAppName,
  computerUseDistAppPath,
  computerUseProductName,
  macAppsBinaryName,
  macAppsHostDistPath,
  micCaptureBinaryName,
  micCaptureHostDistPath,
  nativeDistRoot,
  cableScannerAddonDistPath,
  fileApplicationsAddonDistPath,
  fontFamiliesAddonDistPath,
  keychainPasswordAddonDistPath,
  notchBinaryName,
  notchHostDistPath,
  notificationAuthorizationAddonDistPath,
  platformNativeDistDir,
  quickChatBinaryName,
  proactiveFileCardBinaryName,
  proactiveFileCardHostDistPath,
  windowsQuickChatFontName,
  windowsQuickChatDistPath,
  quickChatHostDistPath,
  stationDistDir,
  stationLauncherDistPath,
  stationMeshAddonDistPath,
  sharedMacOSNativeDistDir,
  menuBarAppName,
  menuBarHostBundleId,
  menuBarHostDistAppPath,
  sleepGuardAddonDistPath,
  sleepGuardBinaryName,
  sleepGuardDistPath,
  skydiveHostDistPath,
  skydiveRtcDistPath,
  skydiveRtcLibraryName,
  synchBinaryName,
  synchBinaryPath,
} from "./native-paths";
import {
  NativeInstallCache,
  copyNativeFile,
  snapshotPaths,
} from "./native-build-cache";
import { restoreHelpers } from "./helper-snapshot";
import { buildNativeAddon } from "./native-addon-build";
import {
  type NativeBuildOutput,
  type NativeBuildTask,
  nativeBuildJobs,
  runNativeBuildPool,
} from "./native-build-pool";
import {
  buildMenuBarHostWithXcrun,
  buildNativeAddonWithXcrun,
} from "./macos-xcrun-build";
import { fetchOpenDropKit } from "./opendropkit-release";
import {
  cuaCursorTheme,
  cuaDriverExecutables,
  cuaDriverVersion,
  fetchCuaDriver,
} from "./cua-driver-release";
import {
  synchControlProtocol,
  synchReleaseArchive,
  synchReleaseBaseUrl,
  synchReleaseTag,
} from "./synch-release";

const incremental =
  process.argv.includes("--incremental") && !process.argv.includes("--force");
const configuration = process.env.NODE_ENV === "production" ? "release" : "debug";
const appDir = resolve(import.meta.dirname, "..");
const repoRoot = resolve(appDir, "../../..");
const releaseConfig = getCommaReleaseConfig();
const notchPackageDir = resolve(appDir, "native/macos/NotchHost");
const micCapturePackageDir = resolve(appDir, "native/macos/MicCaptureHost");
const quickChatPackageDir = resolve(appDir, "native/macos/QuickChatHost");
const proactiveFileCardPackageDir = resolve(
  appDir,
  "native/macos/ProactiveFileCardHost"
);
const windowsQuickChatCrateDir = resolve(appDir, "native/windows/QuickChatHost");
const skydiveRtcCrateDir = resolve(appDir, "native/skydive-rtc");
const pionWorkspaceDir = resolve(repoRoot, "clients/pion");
const skydiveHostOutput = skydiveHostDistPath(appDir, platform, arch);
const skydiveRtcOutput = skydiveRtcDistPath(appDir, platform, arch);
const skydiveHostOnly = process.argv.includes("--skydive-host-only");
const macAppsPackageDir = resolve(appDir, "native/macos/MacAppsHost");
const sleepGuardDir = resolve(appDir, "native/macos/SleepGuard");
const sleepGuardOutput = sleepGuardDistPath(appDir);
const sleepGuardAddonOutput = sleepGuardAddonDistPath(appDir);
const menuBarProjectDir = resolve(appDir, "native/macos/MenuBarHost");
const notificationAuthorizationAddonDir = resolve(
  appDir,
  "native/macos/NotificationAuthorization"
);
const fileApplicationsAddonDir = resolve(appDir, "native/macos/FileApplications");
const fileApplicationsOutput = fileApplicationsAddonDistPath(appDir);
const fileApplicationsOnly = process.argv.includes("--file-applications-only");
const fontFamiliesAddonDir = resolve(appDir, "native/macos/FontFamilies");
const fontFamiliesOutput = fontFamiliesAddonDistPath(appDir);
const fontFamiliesOnly = process.argv.includes("--font-families-only");
const keychainPasswordAddonDir = resolve(appDir, "native/macos/KeychainPassword");
const keychainPasswordOutput = keychainPasswordAddonDistPath(appDir);
const keychainPasswordOnly = process.argv.includes("--keychain-password-only");
const cableScannerAddonDir = resolve(appDir, "native/macos/CableScanner");
const cableScannerOutput = cableScannerAddonDistPath(appDir);
const cableScannerOnly = process.argv.includes("--cable-scanner-only");
const notificationAuthorizationOnly = process.argv.includes(
  "--notification-authorization-only"
);
const nodeGypPath = resolve(repoRoot, "node_modules/.bin/node-gyp");
/** The Computer Use helper's sources (beside the station). */
const computerUseSourceDir = resolve(repoRoot, "systems/station/computer-use");
const computerUsePackageScript = resolve(
  computerUseSourceDir,
  "scripts/package-computer-use-helper.sh"
);
const platformOutputDir = platformNativeDistDir(appDir);
const stationBundleScript = resolve(repoRoot, "systems/station/scripts/bundle.sh");
const stationNativeScript = resolve(repoRoot, "systems/station/scripts/native.ts");
const stationMeshAddon = stationMeshAddonDistPath(appDir);
const stationOutput = stationDistDir(appDir);
const stationLauncher = stationLauncherDistPath(appDir, platform);
/** The platforms the station is released for (bundle.sh). */
const stationPlatform = (
  {
    "darwin-arm64": "darwin-arm64",
    "linux-x64": "linux-x64",
    "linux-arm64": "linux-arm64",
    "win32-x64": "win32-x64",
  } as Record<string, string>
)[`${platform}-${arch}`];
const computerUseAppPath = computerUseDistAppPath(appDir);
const outputDir = sharedMacOSNativeDistDir(appDir);
const notchHostOutput = notchHostDistPath(appDir);
const micCaptureHostOutput = micCaptureHostDistPath(appDir);
const quickChatHostOutput = quickChatHostDistPath(appDir);
const proactiveFileCardHostOutput = proactiveFileCardHostDistPath(appDir);
const menuBarHostOutput = menuBarHostDistAppPath(appDir);
const macAppsHostOutput = macAppsHostDistPath(appDir);
const notificationAuthorizationOutput = notificationAuthorizationAddonDistPath(appDir);
const menuBarOnly = process.argv.includes("--menu-bar-only");
/** Fetch only the synchronicity daemon: no Go, Swift or Xcode needed. */
const synchOnly = process.argv.includes("--synch-only");
const airDropOnly = process.argv.includes("--airdrop-only");
async function buildAirDrop() {
  await fetchOpenDropKit({
    appDir,
    platform,
    arch,
    binaryOverride: process.env.COMMA_OPENDROPKIT_BINARY,
    token: process.env.OPENDROPKIT_RELEASE_TOKEN,
    incremental,
    // A CI host keeps pinned downloads across jobs (COMMA_TOOL_CACHE).
    downloadCache: process.env.COMMA_TOOL_CACHE
      ? join(process.env.COMMA_TOOL_CACHE, "opendropkit")
      : undefined,
  });
}

function installCache(name: string, inputs: unknown, outputs: string[]) {
  return new NativeInstallCache(
    resolve(appDir, ".native-cache/installs", `${name}.json`),
    incremental,
    { platform, arch, configuration, inputs },
    outputs
  );
}

/** A pool task's output (native-build-pool.ts); outside the pool, output goes straight to the terminal. */
const taskOutput = new AsyncLocalStorage<NativeBuildOutput>();

function say(message: string) {
  const output = taskOutput.getStore();
  if (output) output.write(`${message}\n`);
  else console.log(message);
}

function run(command: string, args: string[], cwd: string, env?: NodeJS.ProcessEnv) {
  const output = taskOutput.getStore();
  return new Promise<void>((resolveRun, reject) => {
    const child = spawn(command, args, {
      cwd,
      ...(env ? { env } : {}),
      stdio: output ? ["ignore", "pipe", "pipe"] : "inherit",
      shell: false,
    });
    child.stdout?.on("data", (chunk: Buffer) => output?.write(chunk));
    child.stderr?.on("data", (chunk: Buffer) => output?.write(chunk));
    child.on("error", reject);
    child.on("close", (status, signal) => {
      if (status === 0) resolveRun();
      else
        reject(
          new Error(`${command} ${args.join(" ")} exited with ${status ?? signal}`)
        );
    });
  });
}

/**
 * cargo on Windows targets x86_64-pc-windows-msvc: keep a clang CC/CXX (set for pionc) out of cc-rs, and put MSVC
 * link.exe ahead of Git Bash's /usr/bin/link.
 */
function windowsMsvcCargoEnv(): NodeJS.ProcessEnv | undefined {
  if (platform !== "win32") return undefined;
  const env: NodeJS.ProcessEnv = { ...process.env };
  for (const key of ["CC", "CXX"]) {
    if (/clang/i.test(env[key] ?? "")) delete env[key];
  }
  const pathKey =
    Object.keys(env).find((key) => key.toUpperCase() === "PATH") ?? "PATH";
  const pathValue = env[pathKey] ?? "";
  let msvcLink: string | undefined;
  const vcTools = env.VCToolsInstallDir;
  if (vcTools) {
    const candidate = join(vcTools, "bin", "Hostx64", "x64", "link.exe");
    if (existsSync(candidate)) msvcLink = candidate;
  }
  if (!msvcLink) {
    for (const dir of pathValue.split(";")) {
      if (!dir || /[\\/]usr[\\/]bin$/i.test(dir) || /[\\/]Git[\\/]/i.test(dir))
        continue;
      const candidate = join(dir, "link.exe");
      if (existsSync(candidate)) {
        msvcLink = candidate;
        break;
      }
    }
  }
  if (msvcLink) {
    env[pathKey] = `${dirname(msvcLink)};${pathValue}`;
    env.CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER ??= msvcLink;
  }
  return env;
}

/** For a synchronous builder in a pool task: its output joins the task's. */
function runSync(command: string, args: string[], cwd: string) {
  const output = taskOutput.getStore();
  if (!output) {
    execFileSync(command, args, { cwd, stdio: "inherit" });
    return;
  }
  const result = spawnSync(command, args, {
    cwd,
    stdio: ["ignore", "pipe", "pipe"],
    // As much output as the terminal would have taken.
    maxBuffer: Infinity,
  });
  output.write(result.stdout ?? "");
  output.write(result.stderr ?? "");
  if (result.error) throw result.error;
  if (result.status !== 0) {
    throw new Error(
      `${command} ${args.join(" ")} exited with ${result.status ?? result.signal}`
    );
  }
}

const execFileAsync = promisify(execFile);

/**
 * `swift build` with the package's own manifest cache: builds running at the
 * same time otherwise share SwiftPM's manifest database and its lock.
 */
function swiftBuild(packageDir: string, args: string[] = []) {
  return run(
    "swift",
    ["build", "--manifest-cache", "local", "-c", configuration, ...args],
    packageDir
  );
}

function assertFile(path: string, label: string) {
  if (!existsSync(path) || !statSync(path).isFile()) {
    throw new Error(`${label} was not created at ${path}`);
  }
}

function assertDirectory(path: string, label: string) {
  if (!existsSync(path) || !statSync(path).isDirectory()) {
    throw new Error(`${label} was not created at ${path}`);
  }
}

async function buildMicCaptureHost() {
  await swiftBuild(micCapturePackageDir);
  mkdirSync(outputDir, { recursive: true });
  copyNativeFile(
    resolve(micCapturePackageDir, ".build", configuration, micCaptureBinaryName),
    micCaptureHostOutput,
    incremental
  );
  assertFile(micCaptureHostOutput, "Native MicCaptureHost");

  say(`Native MicCaptureHost built (${configuration}).`);
}

/** The MCP server for the Mac apps plugins (Calendar, Reminders, Messages, ...). */
async function buildMacAppsHost() {
  await swiftBuild(macAppsPackageDir);
  mkdirSync(outputDir, { recursive: true });
  copyNativeFile(
    resolve(macAppsPackageDir, ".build", configuration, macAppsBinaryName),
    macAppsHostOutput,
    incremental
  );
  assertFile(macAppsHostOutput, "Native MacAppsHost");

  say(`Native MacAppsHost built (${configuration}).`);
}

/** Quick Chat on Windows: a Rust executable (cargo comes with the Windows runners) and the face it sets words in. */
async function buildWindowsQuickChat() {
  await run(
    "cargo",
    ["build", "--locked", ...(configuration === "release" ? ["--release"] : [])],
    windowsQuickChatCrateDir,
    windowsMsvcCargoEnv()
  );
  const output = windowsQuickChatDistPath(appDir, arch);
  mkdirSync(platformOutputDir, { recursive: true });
  copyNativeFile(
    resolve(windowsQuickChatCrateDir, "target", configuration, "quick-chat-host.exe"),
    output,
    incremental
  );
  copyNativeFile(
    resolve(appDir, "../../packages/ui/src/fonts", windowsQuickChatFontName),
    resolve(dirname(output), windowsQuickChatFontName),
    incremental
  );
  assertFile(output, "Native QuickChatHost");

  say(`Native QuickChatHost built (${configuration}).`);
}

function resolvePionCompiler(): string | undefined {
  const explicit = process.env.PIONC?.trim();
  if (explicit && existsSync(explicit)) return explicit;
  // CI prebuilt toolchain location (fetched for PION_SHA via .github/scripts/fetch-prebuilt-pion.sh).
  const ciBundled = resolve(
    repoRoot,
    ".pion/out",
    platform === "win32" ? "pionc2.exe" : "pionc2"
  );
  if (existsSync(ciBundled)) return ciBundled;
  const probe = spawnSync(platform === "win32" ? "where" : "which", ["pionc"], {
    encoding: "utf8",
  });
  if (probe.status === 0) {
    const found = probe.stdout.trim().split(/\r?\n/)[0]?.trim();
    if (found) return found;
  }
  return undefined;
}

/**
 * Shared SkydiveHost (Pion + thin C/ObjC) and its minimal Rust WebRTC/OpenH264/Opus library (`skydive-rtc`).
 * Skips gracefully in local Electron dev when `pionc` is not installed unless `--skydive-host-only`
 * or `COMMA_REQUIRE_SKYDIVE_HOST=1` is set.
 */
function skydiveCompiler() {
  const pionc = resolvePionCompiler();
  if (!pionc) {
    const msg =
      "pionc not found (checked PIONC, .pion/out/pionc2 for PION_SHA, and PATH). " +
      "Run .github/scripts/fetch-prebuilt-pion.sh or set PIONC to build SkydiveHost.";
    if (
      skydiveHostOnly ||
      process.env.NODE_ENV === "production" ||
      process.env.COMMA_REQUIRE_SKYDIVE_HOST === "1"
    ) {
      throw new Error(msg);
    }
    say(`Skipping SkydiveHost build: ${msg}`);
  }
  return pionc;
}

async function buildSkydiveHost(pionc: string | undefined) {
  if (!pionc) return;

  const cache = installCache(
    "skydive-host",
    {
      pionc,
      rtc: snapshotPaths([
        resolve(skydiveRtcCrateDir, "Cargo.toml"),
        resolve(skydiveRtcCrateDir, "src/lib.rs"),
      ]),
      pion: snapshotPaths([
        resolve(pionWorkspaceDir, "pion.toml"),
        resolve(pionWorkspaceDir, "packages/comma_skydive"),
        resolve(pionWorkspaceDir, "packages/comma_skydive_host"),
      ]),
    },
    [skydiveHostOutput, skydiveRtcOutput]
  );
  if (cache.reuse()) {
    say("Native SkydiveHost unchanged.");
    return;
  }

  await run(
    "cargo",
    [
      "build",
      "--locked",
      ...(configuration === "release" ? ["--release"] : []),
      // The library is read from here below: an inherited CARGO_TARGET_DIR (station-native's) would put it elsewhere.
      "--target-dir",
      resolve(skydiveRtcCrateDir, "target"),
    ],
    skydiveRtcCrateDir,
    windowsMsvcCargoEnv()
  );
  mkdirSync(platformOutputDir, { recursive: true });
  copyNativeFile(
    resolve(
      skydiveRtcCrateDir,
      "target",
      configuration,
      skydiveRtcLibraryName(platform)
    ),
    skydiveRtcOutput,
    incremental
  );
  assertFile(skydiveRtcOutput, "Native skydive_rtc library");

  await run(
    pionc,
    [
      "build",
      ...(configuration === "release" ? ["--release"] : []),
      "packages/comma_skydive_host",
      "-o",
      skydiveHostOutput,
    ],
    pionWorkspaceDir
  );
  assertFile(skydiveHostOutput, "Native SkydiveHost");
  cache.save();
  say(`Native SkydiveHost built (${configuration}).`);
}

/** The privileged lid-sleep daemon and the addon Main talks to it through. */
async function buildSleepGuard() {
  await swiftBuild(sleepGuardDir);
  mkdirSync(outputDir, { recursive: true });
  copyNativeFile(
    resolve(sleepGuardDir, ".build", configuration, sleepGuardBinaryName),
    sleepGuardOutput,
    incremental
  );
  assertFile(sleepGuardOutput, "Native CommaSleepGuard");
}

function buildSleepGuardAddon() {
  buildNodeAddon({
    addonDir: sleepGuardDir,
    label: "Native sleep guard addon",
    output: sleepGuardAddonOutput,
    targetName: "comma_sleep_guard",
  });
}

/**
 * Quick Chat. It targets macOS 26 (SpeechAnalyzer), so it needs the macOS 26
 * SDK (Xcode 26, as NotchKit's Liquid Glass already does); Main starts it only
 * on macOS 26 and later.
 */
async function buildQuickChatHost() {
  await swiftBuild(quickChatPackageDir);
  mkdirSync(outputDir, { recursive: true });
  copyNativeFile(
    resolve(quickChatPackageDir, ".build", configuration, quickChatBinaryName),
    quickChatHostOutput,
    incremental
  );
  assertFile(quickChatHostOutput, "Native QuickChatHost");

  say(`Native QuickChatHost built (${configuration}).`);
}

async function buildProactiveFileCardHost() {
  await swiftBuild(proactiveFileCardPackageDir, [
    "--product",
    proactiveFileCardBinaryName,
  ]);
  mkdirSync(outputDir, { recursive: true });
  copyNativeFile(
    resolve(
      proactiveFileCardPackageDir,
      ".build",
      configuration,
      proactiveFileCardBinaryName
    ),
    proactiveFileCardHostOutput,
    incremental
  );
  assertFile(proactiveFileCardHostOutput, "Native ProactiveFileCardHost");

  say(`Native ProactiveFileCardHost built (${configuration}).`);
}

async function buildNotchHost() {
  await swiftBuild(notchPackageDir);
  mkdirSync(outputDir, { recursive: true });
  copyNativeFile(
    resolve(notchPackageDir, ".build", configuration, notchBinaryName),
    notchHostOutput,
    incremental
  );
  assertFile(notchHostOutput, "Native NotchHost");

  say(`Native NotchHost built (${configuration}).`);
}

async function buildMenuBarHost() {
  // Builds with Side Chat left these here; an incremental build would package
  // them unsigned.
  for (const retired of ["CommaSideChatHost.app", "comma-side-chat-backdrop.node"]) {
    rmSync(resolve(outputDir, retired), { force: true, recursive: true });
  }
  const xcodeConfiguration = configuration === "release" ? "Release" : "Debug";
  const derivedDataPath = resolve(menuBarProjectDir, ".derived");
  const builtApp = resolve(
    derivedDataPath,
    "Build/Products",
    xcodeConfiguration,
    `${menuBarAppName}.app`
  );
  if (crossCompilingMacOS) {
    buildMenuBarHostWithXcrun({
      projectDir: menuBarProjectDir,
      appPath: builtApp,
      executableName: menuBarAppName,
      bundleId: menuBarHostBundleId(releaseConfig.appBundleId),
      configuration,
    });
  } else {
    await run(
      "xcodebuild",
      [
        "-project",
        "Comma.xcodeproj",
        "-scheme",
        "Comma",
        "-configuration",
        xcodeConfiguration,
        "-derivedDataPath",
        derivedDataPath,
        "CODE_SIGNING_ALLOWED=NO",
        `PRODUCT_BUNDLE_IDENTIFIER=${menuBarHostBundleId(releaseConfig.appBundleId)}`,
        "build",
      ],
      menuBarProjectDir
    );
  }
  const cache = installCache(
    "menu-bar",
    {
      source: snapshotPaths([builtApp]),
      signingIdentity: process.env.COMMA_MACOS_DEV_SIGN_IDENTITY ?? "-",
    },
    [menuBarHostOutput]
  );
  if (cache.reuse()) {
    say("Native menu-bar helper unchanged.");
    return;
  }
  rmSync(menuBarHostOutput, { force: true, recursive: true });
  cpSync(builtApp, menuBarHostOutput, { dereference: true, recursive: true });
  assertDirectory(menuBarHostOutput, `Native ${menuBarAppName}.app`);
  assertFile(
    resolve(menuBarHostOutput, "Contents/MacOS", menuBarAppName),
    `Native ${menuBarAppName}`
  );

  // xcodebuild intentionally skips signing so CI does not require an Apple
  // identity, but a copied .app with only the linker's executable signature is
  // not a valid nested bundle (`codesign --verify --deep --strict` rejects it).
  // Seal the complete helper bundle now. Release packaging replaces this
  // development signature with the configured hardened-runtime identity.
  await run(
    "codesign",
    [
      "--force",
      "--deep",
      "--sign",
      process.env.COMMA_MACOS_DEV_SIGN_IDENTITY ?? "-",
      menuBarHostOutput,
    ],
    appDir
  );
  await run(
    "codesign",
    ["--verify", "--deep", "--strict", "--verbose=2", menuBarHostOutput],
    appDir
  );

  cache.save();
  say(`Native ${menuBarAppName}.app built (${xcodeConfiguration}).`);
}

function buildNodeAddon(options: {
  addonDir: string;
  label: string;
  output: string;
  targetName: string;
}) {
  if (crossCompilingMacOS) {
    buildNativeAddonWithXcrun({ ...options, configuration, incremental });
    return;
  }
  buildNativeAddon({
    ...options,
    nodeGypPath,
    configuration,
    incremental,
    // native-addon-build.ts's own runner, with the output kept for the pool task.
    runNodeGyp: (args, cwd) => runSync(nodeGypPath, [...args, "--loglevel=warn"], cwd),
  });
}

function buildFileApplicationsAddon() {
  buildNodeAddon({
    addonDir: fileApplicationsAddonDir,
    label: "Native file applications addon",
    output: fileApplicationsOutput,
    targetName: "comma_file_applications",
  });
}

function buildScreenPointerAddon() {
  buildNodeAddon({
    addonDir: resolve(appDir, "native/macos/ScreenPointer"),
    label: "Native screen pointer addon",
    output: resolve(appDir, "dist/native/macos/comma-screen-pointer.node"),
    targetName: "comma_screen_pointer",
  });
}

function buildFontFamiliesAddon() {
  buildNodeAddon({
    addonDir: fontFamiliesAddonDir,
    label: "Native font families addon",
    output: fontFamiliesOutput,
    targetName: "comma_font_families",
  });
}

function buildKeychainPasswordAddon() {
  buildNodeAddon({
    addonDir: keychainPasswordAddonDir,
    label: "Native keychain password addon",
    output: keychainPasswordOutput,
    targetName: "comma_keychain_password",
  });
}

function buildCableScannerAddon() {
  buildNodeAddon({
    addonDir: cableScannerAddonDir,
    label: "Native caBLE scanner addon",
    output: cableScannerOutput,
    targetName: "comma_cable_scanner",
  });
}

function buildNotificationAuthorizationAddon() {
  buildNodeAddon({
    addonDir: notificationAuthorizationAddonDir,
    label: "Native notification authorization addon",
    output: notificationAuthorizationOutput,
    targetName: "comma_notification_authorization",
  });
}

async function buildComputerUseHelper() {
  let cache: NativeInstallCache | undefined;
  if (incremental) {
    await run(
      "bash",
      [
        computerUsePackageScript,
        "--configuration",
        configuration,
        "--app-path",
        computerUseAppPath,
        "--build-only",
      ],
      repoRoot
    );
    const packageDir = resolve(computerUseSourceDir, "native/macos/ComputerUseHost");
    const binDir = (
      await execFileAsync(
        "swift",
        [
          "build",
          "--manifest-cache",
          "local",
          "--package-path",
          packageDir,
          "-c",
          configuration,
          "--product",
          computerUseProductName,
          "--show-bin-path",
        ],
        { encoding: "utf8", maxBuffer: Infinity }
      )
    ).stdout.trim();
    cache = installCache(
      "computer-use",
      {
        source: snapshotPaths([
          computerUsePackageScript,
          resolve(binDir, computerUseProductName),
          ...[
            "ComputerUseHost_CommaComputerUseDaemon.bundle",
            "ComputerUseHost_CUShared.bundle",
          ].map((name) => resolve(binDir, name)),
          resolve(
            packageDir,
            "Sources/CommaComputerUseDaemon/Resources/panel-logo.png"
          ),
          // Built into the app's Resources by the package script.
          resolve(computerUseSourceDir, "../vendor/serve-sim/Sources/SimDuoHID/main.m"),
        ]),
        bundleId: releaseConfig.appBundleId,
        displayName: releaseConfig.productName,
        signingIdentity: process.env.COMMA_MACOS_DEV_SIGN_IDENTITY ?? "-",
      },
      [computerUseAppPath]
    );
    if (cache.reuse()) {
      say("Native Computer Use host unchanged.");
      return;
    }
  }
  await run(
    "bash",
    [
      computerUsePackageScript,
      "--configuration",
      configuration,
      "--app-path",
      computerUseAppPath,
      "--bundle-id",
      `${releaseConfig.appBundleId}.computer-use`,
      "--display-name",
      `${releaseConfig.productName} Computer Use`,
      "--sign-identity",
      process.env.COMMA_MACOS_DEV_SIGN_IDENTITY ?? "-",
      "--stop-running",
      ...(incremental ? ["--package-only"] : []),
    ],
    repoRoot
  );
  assertDirectory(computerUseAppPath, `Native ${computerUseAppName}.app`);
  assertFile(
    resolve(computerUseAppPath, "Contents/MacOS", computerUseProductName),
    `Native ${computerUseProductName}`
  );

  cache?.save();
  say(`Native ${computerUseAppName}.app built (${configuration}).`);
}

const synchBinary = synchBinaryPath(appDir);
// A CI host keeps pinned downloads across jobs (COMMA_TOOL_CACHE); the pinned
// SHA-256 checks the archive either way.
const synchArchiveCacheDir = process.env.COMMA_TOOL_CACHE
  ? join(process.env.COMMA_TOOL_CACHE, "synchronicity")
  : resolve(appDir, ".native-cache", "synchronicity");
const synchControlProto = resolve(
  appDir,
  "src/main/modules/synchronicity/control.proto"
);

function sha256Of(path: string) {
  return createHash("sha256").update(readFileSync(path)).digest("hex");
}

/**
 * The schema's hash is of its text, not of the checkout: git on Windows
 * checks text files out with CRLF, and the pin must name the same schema on
 * every platform.
 */
function sha256OfText(path: string) {
  return createHash("sha256")
    .update(readFileSync(path, "utf8").replaceAll("\r\n", "\n"))
    .digest("hex");
}

function verifySynchControlProtocol() {
  if (synchControlProtocol.releaseTag !== synchReleaseTag) {
    throw new Error(
      `Synch control schema targets ${synchControlProtocol.releaseTag}, but the bundled binary targets ${synchReleaseTag}.`
    );
  }
  const actual = sha256OfText(synchControlProto);
  if (actual !== synchControlProtocol.sha256) {
    throw new Error(
      `Vendored Synch control.proto does not match the pinned schema (expected ${synchControlProtocol.sha256}, got ${actual}).`
    );
  }
}

/**
 * Puts a binary at the bundled path by replacing the file, never by writing
 * into it: macOS remembers a signed Mach-O by its inode, and one overwritten
 * in place is killed at exec until it is replaced.
 */
function placeSynchBinary(source: string) {
  const staged = `${synchBinary}.tmp`;
  copyFileSync(source, staged);
  chmodSync(staged, 0o755);
  renameSync(staged, synchBinary);
}

/** The first `synch` binary anywhere under an extracted release archive. */
function findExtractedSynch(root: string): string | undefined {
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const path = join(root, entry.name);
    if (entry.isDirectory()) {
      const found = findExtractedSynch(path);
      if (found) return found;
    } else if (entry.name === synchBinaryName(platform)) {
      return path;
    }
  }
  return undefined;
}

/**
 * Ships the synchronicity node daemon. It is fetched, not built: the source
 * tree is not expected to be present, and a release archive is checked
 * against the SHA-256 pinned in `synch-release.ts` before anything in it is
 * trusted. The archive is cached beside the app so a rebuild is offline.
 *
 * `COMMA_SYNCH_BINARY` points at a locally built `synch` instead, for working
 * against an unreleased daemon.
 */
async function fetchSynch() {
  mkdirSync(platformOutputDir, { recursive: true });

  const override = process.env.COMMA_SYNCH_BINARY?.trim();
  const cache = installCache(
    "synch",
    override
      ? { override: snapshotPaths([override]) }
      : { tag: synchReleaseTag, ...synchReleaseArchive(platform, arch) },
    [synchBinary]
  );
  if (cache.reuse()) return;
  if (override) {
    assertFile(override, "COMMA_SYNCH_BINARY");
    placeSynchBinary(override);
    cache.save();
    say(`synch copied from COMMA_SYNCH_BINARY (${override}).`);
    return;
  }

  const { archive, sha256 } = synchReleaseArchive(platform, arch);
  mkdirSync(synchArchiveCacheDir, { recursive: true });
  const cachedArchive = join(synchArchiveCacheDir, archive);

  if (!existsSync(cachedArchive) || sha256Of(cachedArchive) !== sha256) {
    const url = `${synchReleaseBaseUrl}/${archive}`;
    say(`Fetching ${url}`);
    const response = await fetch(url, { redirect: "follow" });
    if (!response.ok) {
      throw new Error(`Fetching ${url} failed: HTTP ${response.status}`);
    }
    // Another build may read the same cache: the archive appears whole or not at all.
    const staged = `${cachedArchive}.${process.pid}.tmp`;
    writeFileSync(staged, Buffer.from(await response.arrayBuffer()));
    renameSync(staged, cachedArchive);
  }

  const actual = sha256Of(cachedArchive);
  if (actual !== sha256) {
    rmSync(cachedArchive, { force: true });
    throw new Error(
      `${archive} does not match its pinned SHA-256 (expected ${sha256}, got ${actual}).`
    );
  }

  const extractDir = mkdtempSync(join(tmpdir(), "comma-synch-"));
  try {
    // bsdtar reads both the .tar.gz and the Windows .zip. On Windows that is System32's: the tar a Git Bash puts first
    // on PATH is GNU's, which reads `C:` as a host to connect to.
    const tar =
      platform === "win32"
        ? join(process.env.SystemRoot ?? "C:\\Windows", "System32", "tar.exe")
        : "tar";
    await run(tar, ["-xf", cachedArchive, "-C", extractDir], appDir);
    const extracted = findExtractedSynch(extractDir);
    if (!extracted) {
      throw new Error(`${archive} does not contain ${synchBinaryName(platform)}.`);
    }
    placeSynchBinary(extracted);
  } finally {
    rmSync(extractDir, { force: true, recursive: true });
  }

  assertFile(synchBinary, `synch ${platform}/${arch} binary`);
  cache.save();
  say(`synch ${synchReleaseTag} ready for ${platform}/${arch}.`);
}

/** Computer Use on Windows: Cua Driver, beside the native parts the station finds under native/windows. */
async function fetchWindowsComputerUse() {
  const driverDir = resolve(platformOutputDir, "native", "windows");
  // The agent cursor's theme, in the directory the station gives the driver.
  const themes = join(driverDir, "cursor-themes");
  mkdirSync(themes, { recursive: true });
  copyFileSync(
    resolve(appDir, "native", "windows", "cua-driver", cuaCursorTheme),
    join(themes, cuaCursorTheme)
  );
  const outputs = cuaDriverExecutables.map((name) => join(driverDir, name));
  const cache = installCache("cua-driver", { version: cuaDriverVersion }, outputs);
  if (cache.reuse()) return;
  await fetchCuaDriver({
    platform,
    arch,
    outputDir: driverDir,
    cacheDir: process.env.COMMA_TOOL_CACHE
      ? join(process.env.COMMA_TOOL_CACHE, "cua-driver")
      : resolve(appDir, ".native-cache", "cua-driver"),
  });
  cache.save();
}

function verifyNativeOutputs() {
  if (stationPlatform)
    assertFile(stationLauncher, `station ${platform}/${arch} launcher`);
  assertFile(synchBinary, `synch ${platform}/${arch} binary`);
  if (platform !== "darwin") {
    return;
  }

  assertFile(notchHostOutput, "Native NotchHost");
  assertFile(micCaptureHostOutput, "Native MicCaptureHost");
  assertFile(quickChatHostOutput, "Native QuickChatHost");
  assertFile(proactiveFileCardHostOutput, "Native ProactiveFileCardHost");
  assertFile(macAppsHostOutput, "Native MacAppsHost");
  assertFile(sleepGuardOutput, "Native CommaSleepGuard");
  assertFile(sleepGuardAddonOutput, "Native sleep guard addon");
  assertFile(
    notificationAuthorizationOutput,
    "Native notification authorization addon"
  );
  assertFile(fontFamiliesOutput, "Native font families addon");
  assertFile(keychainPasswordOutput, "Native keychain password addon");
  assertFile(cableScannerOutput, "Native caBLE scanner addon");
  assertDirectory(menuBarHostOutput, `Native ${menuBarAppName}.app`);
  assertDirectory(computerUseAppPath, `Native ${computerUseAppName}.app`);
  assertFile(
    resolve(computerUseAppPath, "Contents/MacOS", computerUseProductName),
    `Native ${computerUseProductName}`
  );
}

/** The Comma station: prebuilt native parts and the TypeScript bundle (systems/station/scripts/bundle.sh). */
async function bundleStation() {
  if (!stationPlatform) {
    say(`No station is released for ${platform}/${arch}; the app carries none.`);
    return;
  }
  await run("sh", [stationBundleScript, stationOutput, stationPlatform], repoRoot);
  assertFile(stationLauncher, `station ${platform}/${arch} launcher`);
  say(`station bundled for ${platform}/${arch}.`);
}

/**
 * The station's mesh addon alone, where the station has it, for a build without the native parts: the core's endpoint
 * to stations is on it. Only a prebuilt one (native.ts `fetch` compiles nothing); without one the build reaches no
 * station.
 */
function fetchStationMeshAddon() {
  if (!stationPlatform) return;
  let dir: string;
  try {
    dir = execFileSync(
      process.execPath,
      [stationNativeScript, "fetch", "mesh", stationPlatform],
      { cwd: repoRoot, encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] }
    ).trim();
  } catch {
    console.warn(
      `The station's mesh addon for ${stationPlatform} is not prebuilt; this build reaches no station.`
    );
    return;
  }
  mkdirSync(resolve(stationMeshAddon, ".."), { recursive: true });
  copyFileSync(join(dir, "mesh.node"), stationMeshAddon);
  say(`station mesh addon fetched for ${stationPlatform}.`);
}

async function buildNative() {
  if (airDropOnly) {
    await buildAirDrop();
    return;
  }
  verifySynchControlProtocol();
  if (synchOnly) {
    await fetchSynch();
    return;
  }

  if (process.env.COMMA_SKIP_NATIVE_BUILD === "1") {
    mkdirSync(nativeDistRoot(appDir), { recursive: true });
    fetchStationMeshAddon();
    say("Skipping native build because COMMA_SKIP_NATIVE_BUILD=1.");
    return;
  }

  if (fileApplicationsOnly) {
    if (platform !== "darwin") {
      throw new Error("The file applications addon can only be built on macOS.");
    }
    buildFileApplicationsAddon();
    return;
  }

  if (process.argv.includes("--screen-pointer-only")) {
    if (platform !== "darwin") throw new Error("macOS only.");
    buildScreenPointerAddon();
    return;
  }

  if (fontFamiliesOnly) {
    if (platform !== "darwin") {
      throw new Error("The font families addon can only be built on macOS.");
    }
    buildFontFamiliesAddon();
    return;
  }

  if (keychainPasswordOnly) {
    if (platform !== "darwin") {
      throw new Error("The keychain password addon can only be built on macOS.");
    }
    buildKeychainPasswordAddon();
    return;
  }

  if (process.argv.includes("--device-bluetooth-only")) {
    if (platform !== "darwin")
      throw new Error("Device Bluetooth is only available on macOS.");
    execFileSync(
      process.execPath,
      [
        "--experimental-strip-types",
        resolve(appDir, "scripts/build-device-bluetooth.ts"),
      ],
      { stdio: "inherit" }
    );
    return;
  }

  if (cableScannerOnly) {
    if (platform !== "darwin") {
      throw new Error("The caBLE scanner addon can only be built on macOS.");
    }
    buildCableScannerAddon();
    return;
  }

  if (notificationAuthorizationOnly) {
    if (platform !== "darwin") {
      throw new Error(
        "The notification authorization addon can only be built on macOS."
      );
    }
    buildNotificationAuthorizationAddon();
    return;
  }

  if (menuBarOnly) {
    if (platform !== "darwin") {
      throw new Error("The menu-bar helper can only be built on macOS.");
    }
    mkdirSync(outputDir, { recursive: true });
    await buildMenuBarHost();
    return;
  }

  if (skydiveHostOnly) {
    mkdirSync(platformOutputDir, { recursive: true });
    await buildSkydiveHost(skydiveCompiler());
    return;
  }

  if (!incremental) rmSync(nativeDistRoot(appDir), { force: true, recursive: true });
  // Resolve once before a cache hit can bypass a required Skydive build.
  const pionc = platform === "darwin" ? skydiveCompiler() : undefined;
  const snapshot =
    platform === "darwin" && !incremental && !process.argv.includes("--force")
      ? restoreHelpers(repoRoot, nativeDistRoot(appDir), pionc)
      : undefined;
  mkdirSync(platformOutputDir, { recursive: true });
  if (platform !== "darwin") {
    await bundleStation();
    await fetchSynch();
    if (platform === "win32") await fetchWindowsComputerUse();

    if (platform === "win32") await buildWindowsQuickChat();
    if (platform === "win32") await buildSkydiveHost(skydiveCompiler());

    say("Skipping macOS native build on non-macOS host.");
    return;
  }

  mkdirSync(outputDir, { recursive: true });
  await buildMacOSNative(snapshot?.hit === true, pionc);
  verifyNativeOutputs();
  snapshot?.stage?.();
}

/**
 * The node-gyp addons, then Device Bluetooth, one after another: the first to
 * need Node's headers may fetch them into node-gyp's shared cache.
 */
async function buildMacOSNodeAddons() {
  for (const build of [
    buildSleepGuardAddon,
    buildNotificationAuthorizationAddon,
    buildFileApplicationsAddon,
    buildScreenPointerAddon,
    buildFontFamiliesAddon,
    buildKeychainPasswordAddon,
    buildCableScannerAddon,
  ]) {
    // node-gyp runs synchronously: let the pool start other builds in between.
    await new Promise((next) => setImmediate(next));
    build();
  }
  await run(
    process.execPath,
    [
      "--experimental-strip-types",
      resolve(appDir, "scripts/build-device-bluetooth.ts"),
    ],
    process.cwd()
  );
}

/**
 * The macOS native parts share no build directory or output file, so they
 * build at the same time (native-build-pool.ts). The expected times are from
 * a 4-core CI Mac and only set the order.
 */
async function buildMacOSNative(restored: boolean, pionc: string | undefined) {
  const jobs = nativeBuildJobs();
  const task = (
    name: string,
    expectedSeconds: number,
    build: () => Promise<void> | void
  ): NativeBuildTask => ({
    name,
    expectedSeconds,
    run: (output) => taskOutput.run(output, build),
  });
  const started = performance.now();
  const helpers = restored
    ? []
    : [
        task("NotchHost", 35, buildNotchHost),
        task("ComputerUseHost", 30, buildComputerUseHelper),
        task("MenuBarHost", 22, buildMenuBarHost),
        task("MacAppsHost", 22, buildMacAppsHost),
        task("ProactiveFileCardHost", 20, buildProactiveFileCardHost),
        task("QuickChatHost", 13, buildQuickChatHost),
        task("MicCaptureHost", 11, buildMicCaptureHost),
        task("SleepGuard", 6, buildSleepGuard),
        task("SkydiveHost", 15, () => buildSkydiveHost(pionc)),
      ];
  const finished = await runNativeBuildPool(
    [
      ...helpers,
      task("Node addons", 10, buildMacOSNodeAddons),
      task("station", 8, bundleStation),
      task("synch", 2, fetchSynch),
      task("AirDrop", 2, buildAirDrop),
    ],
    { jobs }
  );
  const slowest = finished.reduce((a, b) => (b.seconds > a.seconds ? b : a));
  say(
    `[build-native] darwin: jobs=${jobs} total=${((performance.now() - started) / 1000).toFixed(1)}s slowest=${slowest.name} ${slowest.seconds.toFixed(1)}s`
  );
}

// No top-level await: tsx runs this script as CommonJS.
buildNative().catch((error: unknown) => {
  console.error(error);
  // Not process.exit: on macOS a piped stdout is written asynchronously, and
  // exiting at once can cut off the failed task's log.
  process.exitCode = 1;
});
