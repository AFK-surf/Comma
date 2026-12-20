import type { ForgeConfig } from "@electron-forge/shared-types";
import { MakerDeb } from "@electron-forge/maker-deb";
import { MakerDMG } from "@electron-forge/maker-dmg";
import { MakerRpm } from "@electron-forge/maker-rpm";
import { MakerZIP } from "@electron-forge/maker-zip";
import { AutoUnpackNativesPlugin } from "@electron-forge/plugin-auto-unpack-natives";
import { FusesPlugin } from "@electron-forge/plugin-fuses";
import { FuseV1Options, FuseVersion } from "@electron/fuses";
import { cpSync, existsSync, mkdirSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join, resolve } from "node:path";
import {
  locationUsageDescription,
  microphoneUsageDescription,
  notificationSoundPath,
  requestSoundPath,
  prepareDevElectronBundle,
} from "./scripts/dev-electron-bundle";
import { appLocalizationsHook } from "./scripts/app-localizations";
import { ensureDevNativeAddons } from "./scripts/dev-native-addons";
import { electronDownloadCache } from "./scripts/electron-download-cache";
import { macosDisplayNameHook } from "./scripts/macos-display-name";
import { chromiumLocalesHook, trimVelopackNatives } from "./scripts/package-trim";
import { createVitePlugin } from "./scripts/reuse-vite-plugin";
import { sleepGuardLaunchdHook } from "./scripts/sleep-guard-launchd";
import { resolveElectronPackagerVersion } from "./src/app-version";
import { getCommaReleaseConfig } from "./src/release-config";

const require = createRequire(import.meta.url);
const releaseConfig = getCommaReleaseConfig();
const packageJson = JSON.parse(
  readFileSync(resolve(import.meta.dirname, "package.json"), "utf8")
) as { version: string };
const appVersion = resolveElectronPackagerVersion({
  flavor: releaseConfig.flavor,
  packageVersion: packageJson.version,
  releaseVersion: process.env.COMMA_PACK_VERSION,
});
const electronCacheRoot = electronDownloadCache();
if (electronCacheRoot) {
  console.info(`Electron persistent download cache: ${electronCacheRoot}`);
}
const forgeOutDir =
  process.env.COMMA_FORGE_OUT_DIR ?? resolve(import.meta.dirname, "out");
const packagedRuntimeDependencies = ["velopack", "@neon-rs/load"];
/**
 * `@recappi/sdk` resolves its prebuilt binary from a per-triple sibling
 * package, so the packaged app needs both the loader and the one binary that
 * matches the target. Platforms the SDK does not publish for ship without it
 * and degrade to an unavailable capability at runtime.
 */
const recappiPlatformPackages: Record<string, string> = {
  "darwin/arm64": "@recappi/sdk-darwin-arm64",
  "darwin/x64": "@recappi/sdk-darwin-x64",
  "linux/x64": "@recappi/sdk-linux-x64-gnu",
  "win32/arm64": "@recappi/sdk-win32-arm64-msvc",
  "win32/ia32": "@recappi/sdk-win32-ia32-msvc",
  "win32/x64": "@recappi/sdk-win32-x64-msvc",
};

function audioCaptureRuntimeDependencies(platform: string, arch: string) {
  const platformPackage = recappiPlatformPackages[`${platform}/${arch}`];
  return platformPackage ? ["@recappi/sdk", platformPackage] : [];
}

/**
 * Locates an installed package's root directory. A package with an `exports`
 * map need not expose its own package.json, so the direct lookup is only the
 * fast path; otherwise the resolved entry point is walked up to the manifest
 * that actually names the package.
 */
function packageDirectory(dependency: string) {
  try {
    return dirname(require.resolve(`${dependency}/package.json`));
  } catch {
    let current = dirname(require.resolve(dependency));
    while (true) {
      const manifest = join(current, "package.json");
      if (
        existsSync(manifest) &&
        JSON.parse(readFileSync(manifest, "utf8")).name === dependency
      ) {
        return current;
      }
      const parent = dirname(current);
      if (parent === current) {
        throw new Error(`Could not locate the ${dependency} package root.`);
      }
      current = parent;
    }
  }
}
const channelIconBasePath = resolve(
  import.meta.dirname,
  "build",
  "icons",
  releaseConfig.flavor,
  "icon"
);
const channelIconPngPath = `${channelIconBasePath}.png`;
const statusTrayIconPaths = [
  resolve(import.meta.dirname, "build/icons/tray/CommaTemplate.png"),
  resolve(import.meta.dirname, "build/icons/tray/CommaTemplate@2x.png"),
];

function toError(error: unknown) {
  return error instanceof Error ? error : new Error(String(error));
}

const config: ForgeConfig = {
  outDir: forgeOutDir,
  hooks: {
    // A from-source run must not execute as node_modules' `com.github.Electron`
    // (see scripts/dev-electron-bundle.ts). Forge reads the override when it
    // locates the executable, which comes after this hook.
    preStart: async () => {
      if (process.platform !== "darwin") return;
      process.env.ELECTRON_OVERRIDE_DIST_PATH = (
        await prepareDevElectronBundle()
      ).distDir;
      // A checkout that never ran build:native would otherwise start without
      // the Node-API addons and degrade "Open in" to "Could not load apps".
      ensureDevNativeAddons();
    },
  },
  packagerConfig: {
    download: {
      ...(electronCacheRoot ? { cacheRoot: electronCacheRoot } : {}),
      // Without checksums, @electron/get fetches SHASUMS256.txt from GitHub on
      // every package, cache hit or not; GitHub's 504s then fail the build.
      // The electron package ships the same sums its own install checks.
      checksums: JSON.parse(
        readFileSync(join(packageDirectory("electron"), "checksums.json"), "utf8")
      ),
    },
    name: releaseConfig.productName,
    executableName: releaseConfig.executableName,
    ...(process.env.COMMA_ELECTRON_ZIP_DIR
      ? { electronZipDir: process.env.COMMA_ELECTRON_ZIP_DIR }
      : {}),
    appBundleId: releaseConfig.appBundleId,
    appVersion,
    // Setting appVersion leaves `author` as the sole property @electron/packager
    // looks up on Windows; without CompanyName or package.json#author, win32
    // packaging fails before running resedit.
    win32metadata: {
      CompanyName: "Comma",
    },
    extendInfo: {
      // macOS 14.4+ gates Core Audio process taps on this usage string; without
      // it the tap fails closed instead of prompting.
      NSCameraUsageDescription:
        "Websites you allow can use your camera for video meetings.",
      NSMicrophoneUsageDescription: microphoneUsageDescription,
      NSLocationUsageDescription: locationUsageDescription,
      NSLocationWhenInUseUsageDescription: locationUsageDescription,
      NSAudioCaptureUsageDescription:
        "Comma records meeting audio playing on this Mac so it can transcribe and summarize it.",
      NSScreenCaptureUsageDescription:
        "Comma lists the apps playing audio so a recording can be scoped to one of them.",
      // Settings › Task requests › Add someone nearby finds Comma on the same Wi-Fi
      // (`_comma-nearby._tcp`) and sends invites over it; macOS asks first.
      NSLocalNetworkUsageDescription:
        "Comma finds people with Comma open on the same Wi-Fi when you add someone nearby, and receives their invites.",
      NSBonjourServices: ["_comma-nearby._tcp"],
      // Mini-app devices, Comma device setup, and nearby phone passkeys use Bluetooth.
      NSBluetoothAlwaysUsageDescription:
        "Comma uses Bluetooth to connect devices you choose in mini-apps, set up Comma devices, and sign in with a passkey from your phone.",
      // The Mac apps plugins. MacAppsHost runs as Comma's child, so macOS
      // attributes these permissions to Comma; it embeds the same strings.
      NSCalendarsFullAccessUsageDescription:
        "When you turn on Calendar in Plugins, Comma's Agent can read and create events for you.",
      NSRemindersFullAccessUsageDescription:
        "When you turn on Reminders in Plugins, Comma's Agent can read and create reminders for you.",
      NSContactsUsageDescription:
        "When you turn on Contacts in Plugins, Comma's Agent can look up people's phone numbers and email addresses for you.",
      NSAppleEventsUsageDescription:
        "When you turn on Messages, Mail, Notes, Music or System Control in Plugins, Comma's Agent can use that app for you.",
      // The station runs as Comma's child, so macOS asks for Comma when the Agent first opens one of these folders.
      NSDocumentsFolderUsageDescription:
        "Comma's Agent reads and edits files in your Documents folder when you ask it to work on them.",
      NSDesktopFolderUsageDescription:
        "Comma's Agent reads and edits files on your Desktop when you ask it to work on them.",
      NSDownloadsFolderUsageDescription:
        "Comma's Agent reads and edits files in your Downloads folder when you ask it to work on them.",
    },
    // Production includes a layered .icon; Dev and Staging use their detailed ICNS.
    icon: channelIconBasePath,
    protocols: [
      {
        name: releaseConfig.productName,
        schemes: [releaseConfig.urlScheme],
      },
    ],
    asar: {
      unpack:
        "{dist/native/**,node_modules/velopack/lib/native/**,node_modules/@recappi/**}",
    },
    extraResource: [
      "dist/native",
      channelIconPngPath,
      notificationSoundPath,
      requestSoundPath,
      ...statusTrayIconPaths,
    ],
    afterCopyExtraResources: [
      macosDisplayNameHook(releaseConfig.productName),
      chromiumLocalesHook(releaseConfig.productName),
      appLocalizationsHook(releaseConfig.productName),
      sleepGuardLaunchdHook(releaseConfig.productName, releaseConfig.appBundleId),
    ],
    afterCopy: [
      (buildPath, _electronVersion, platform, arch, callback) => {
        try {
          const nodeModulesDir = join(buildPath, "node_modules");
          mkdirSync(nodeModulesDir, { recursive: true });

          for (const dependency of [
            ...packagedRuntimeDependencies,
            ...audioCaptureRuntimeDependencies(platform, arch),
          ]) {
            const source = packageDirectory(dependency);
            const destination = join(nodeModulesDir, ...dependency.split("/"));

            cpSync(source, destination, {
              dereference: true,
              force: true,
              recursive: true,
            });
            if (dependency === "velopack") {
              trimVelopackNatives(destination, platform, arch);
            }
          }

          callback();
        } catch (error) {
          callback(toError(error));
        }
      },
    ],
  },
  rebuildConfig: {},
  makers: [
    new MakerZIP({}, ["darwin"]),
    new MakerDMG({}),
    new MakerRpm({}),
    new MakerDeb({}),
  ],
  plugins: [
    new AutoUnpackNativesPlugin({}),
    createVitePlugin(import.meta.dirname, {
      build: [
        {
          entry: "src/main.ts",
          config: "vite.main.config.ts",
          target: "main",
        },
        {
          entry: "src/preload.ts",
          config: "vite.preload.config.ts",
          target: "main",
        },
        {
          entry: "src/browser-page-preload.ts",
          config: "vite.preload.config.ts",
          target: "main",
        },
        {
          entry: "src/core.ts",
          config: "vite.core.config.ts",
          target: "main",
        },
      ],
      renderer: [
        {
          name: "main_window",
          config: "vite.renderer.config.ts",
        },
      ],
    }),
    // Harden the packaged app by flipping Electron fuses at package time.
    new FusesPlugin({
      version: FuseVersion.V1,
      [FuseV1Options.RunAsNode]: false,
      [FuseV1Options.EnableCookieEncryption]: true,
      [FuseV1Options.EnableNodeOptionsEnvironmentVariable]: false,
      [FuseV1Options.EnableNodeCliInspectArguments]: false,
      [FuseV1Options.EnableEmbeddedAsarIntegrityValidation]: true,
      [FuseV1Options.OnlyLoadAppFromAsar]: true,
      // Packaged renderer is served from the privileged assets:// scheme, not file://.
      [FuseV1Options.GrantFileProtocolExtraPrivileges]: false,
    }),
  ],
};

export default config;
