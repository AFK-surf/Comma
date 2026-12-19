import { spawnSync } from "node:child_process";
import {
  existsSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { basename, join, resolve } from "node:path";
import { arch as hostArch, platform as hostPlatform } from "node:process";
import { tmpdir } from "node:os";
import { notarize } from "@electron/notarize";
import { getPackableReleaseConfig } from "../src/release-config";
import { macReleaseSigning } from "./macos-release-signing";
import {
  getDmgArtifactName,
  getDmgFormat,
  normalizeReleaseArtifactNames,
  validateReleaseArtifacts,
  writeWindowsInstallerPointer,
} from "./release-artifacts";

interface PackageJson {
  version?: string;
}

const appDir = resolve(import.meta.dirname, "..");
const packageJson = JSON.parse(
  readFileSync(resolve(appDir, "package.json"), "utf-8")
) as PackageJson;
const releaseConfig = getPackableReleaseConfig();
const forgePlatform = process.env.COMMA_FORGE_PLATFORM ?? hostPlatform;
const forgeArch = process.env.COMMA_FORGE_ARCH ?? hostArch;
const outDir = process.env.COMMA_FORGE_OUT_DIR ?? resolve(appDir, "out");
const packVersion = process.env.COMMA_PACK_VERSION ?? packageJson.version ?? "0.0.0";
const releaseOutputDir = resolve(
  appDir,
  process.env.COMMA_RELEASES_DIR ?? "Releases",
  releaseConfig.releaseChannel
);

function listDirectory(path: string) {
  if (!existsSync(path)) {
    return "<missing>";
  }

  return readdirSync(path).join(", ") || "<empty>";
}

function run(command: string, args: string[]) {
  const result = spawnSync(command, args, { stdio: "inherit" });

  if (result.error) {
    throw result.error;
  }

  if (result.status !== 0) {
    throw new Error(`${command} exited with status ${result.status ?? "unknown"}`);
  }
}

function findAppBundle(root: string, bundleName: string): string | undefined {
  if (!existsSync(root)) {
    return undefined;
  }

  for (const entry of readdirSync(root)) {
    if (entry === "node_modules" || entry === ".git" || entry === "Releases") {
      continue;
    }

    const path = join(root, entry);
    const stats = statSync(path);

    if (stats.isDirectory() && entry === bundleName) {
      return path;
    }

    if (stats.isDirectory()) {
      const nested = findAppBundle(path, bundleName);
      if (nested) {
        return nested;
      }
    }
  }

  return undefined;
}

function resolvePackDir() {
  if (forgePlatform !== "darwin") {
    return resolve(
      outDir,
      `${releaseConfig.productName}-${forgePlatform}-${forgeArch}`
    );
  }

  const bundleName = `${releaseConfig.productName}.app`;
  const searchRoots = [outDir, appDir, resolve(appDir, "..", "..", "..")];

  for (const root of searchRoots) {
    const discovered = findAppBundle(root, bundleName);
    if (discovered) {
      return discovered;
    }
  }

  throw new Error(
    `Electron Forge package output does not contain ${bundleName}. ` +
      `out entries: ${listDirectory(outDir)}`
  );
}

function findPortableZip() {
  const portableZip = readdirSync(releaseOutputDir).find((entry) =>
    entry.endsWith("-Portable.zip")
  );

  if (!portableZip) {
    throw new Error(`Velopack portable zip not found in ${releaseOutputDir}`);
  }

  return resolve(releaseOutputDir, portableZip);
}

function findExtractedApp(root: string) {
  const appBundle = readdirSync(root).find(
    (entry) => entry.endsWith(".app") && statSync(resolve(root, entry)).isDirectory()
  );

  if (!appBundle) {
    throw new Error(`Portable zip did not contain an app bundle: ${root}`);
  }

  return resolve(root, appBundle);
}

function releaseDmgPath() {
  run("mkdir", ["-p", releaseOutputDir]);
  return resolve(releaseOutputDir, getDmgArtifactName({ packVersion }));
}

function writeDmgPointer(dmgPath: string) {
  writeFileSync(
    resolve(releaseOutputDir, `dmg.${releaseConfig.releaseChannel}.txt`),
    `${basename(dmgPath)}\n`
  );
  console.log(`DMG created: ${dmgPath}`);
}

function tryRun(command: string, args: string[]) {
  return spawnSync(command, args, { stdio: "inherit" }).status === 0;
}

/**
 * The DMG's notarization also gives the ticket of the app inside it. Staple it to the extracted app to confirm that
 * Apple serves it before the release is published. If Apple does not serve it yet, notarize the app itself
 * (notarize zips and staples it).
 */
async function confirmAppNotarized(
  app: string,
  notary: { keychain: string; keychainProfile: string }
) {
  if (!tryRun("xcrun", ["stapler", "staple", app])) {
    console.warn(
      `No ticket for ${app} from the DMG's notarization; notarizing the app.`
    );
    await notarize({ appPath: app, ...notary });
  }
  run("xcrun", ["stapler", "validate", app]);
}

async function createDmg() {
  if (forgePlatform !== "darwin") {
    return;
  }

  if (hostPlatform !== "darwin") {
    const tempDir = mkdtempSync(join(tmpdir(), "comma-dmg-"));
    try {
      run("unzip", ["-q", findPortableZip(), "-d", tempDir]);
      const dmgPath = releaseDmgPath();
      run("/opt/macos-cross/make-dmg.sh", [
        findExtractedApp(tempDir),
        dmgPath,
        releaseConfig.productName,
      ]);
      writeDmgPointer(dmgPath);
    } finally {
      rmSync(tempDir, { recursive: true, force: true });
    }
    return;
  }

  if (process.env.COMMA_MACOS_SIGN !== "1") {
    return;
  }

  const signing = macReleaseSigning(process.env, "dmg");
  const { identity, keychain, singleNotarize } = signing;
  const keychainProfile = signing.notaryProfile!;

  const tempDir = mkdtempSync(join(tmpdir(), "comma-dmg-"));
  const stagingDir = resolve(tempDir, "staging");
  const portableDir = resolve(tempDir, "portable");
  const tempDmgPath = resolve(tempDir, `${releaseConfig.productName}.dmg`);

  try {
    const portableZip = findPortableZip();

    run("mkdir", ["-p", portableDir, stagingDir]);
    run("unzip", ["-q", portableZip, "-d", portableDir]);

    const portableApp = findExtractedApp(portableDir);
    // vpk stapled the app unless the DMG's notarization is the only one.
    if (!singleNotarize) run("xcrun", ["stapler", "validate", portableApp]);
    run("codesign", ["--verify", "--deep", "--strict", "--verbose=2", portableApp]);

    const appCopyPath = resolve(stagingDir, basename(portableApp));
    run("ditto", [portableApp, appCopyPath]);
    symlinkSync("/Applications", resolve(stagingDir, "Applications"));

    console.log(`Creating DMG ${tempDmgPath}`);
    run("hdiutil", [
      "create",
      "-volname",
      releaseConfig.productName,
      "-srcfolder",
      stagingDir,
      "-ov",
      "-format",
      getDmgFormat(releaseConfig.releaseChannel),
      tempDmgPath,
    ]);

    console.log(`Signing DMG ${tempDmgPath}`);
    run("codesign", ["--sign", identity, "--timestamp", tempDmgPath]);

    console.log(`Notarizing DMG ${tempDmgPath}`);
    await notarize({
      appPath: tempDmgPath,
      keychain,
      keychainProfile,
    });

    console.log(`Stapling DMG ${tempDmgPath}`);
    run("xcrun", ["stapler", "staple", tempDmgPath]);
    run("xcrun", ["stapler", "validate", tempDmgPath]);
    if (singleNotarize) {
      await confirmAppNotarized(portableApp, { keychain, keychainProfile });
    }
    const dmgPath = releaseDmgPath();
    renameSync(tempDmgPath, dmgPath);
    writeDmgPointer(dmgPath);
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
}

async function main() {
  console.log(`Forge appDir: ${appDir}`);
  console.log(`Forge outDir: ${outDir}`);
  console.log(`Forge out entries: ${listDirectory(outDir)}`);

  const packDir = resolvePackDir();

  if (!existsSync(packDir)) {
    throw new Error(`Resolved Velopack packDir does not exist: ${packDir}`);
  }

  const packResult = spawnSync("pnpm", ["pack:velopack"], {
    cwd: appDir,
    env: {
      ...process.env,
      COMMA_PACK_DIR: packDir,
    },
    // pnpm is pnpm.cmd on Windows, which only a shell runs.
    shell: hostPlatform === "win32",
    stdio: "inherit",
  });

  if (packResult.error) {
    throw packResult.error;
  }

  if (packResult.status !== 0) {
    throw new Error(`pnpm pack:velopack exited with status ${packResult.status}`);
  }

  await createDmg();
  normalizeReleaseArtifactNames({
    releaseOutputDir,
    packVersion,
    releaseChannel: releaseConfig.releaseChannel,
  });
  if (forgePlatform === "win32") {
    writeWindowsInstallerPointer({
      releaseOutputDir,
      packVersion,
      releaseChannel: releaseConfig.releaseChannel,
    });
  }
  await validateReleaseArtifacts({
    releaseOutputDir,
    releaseChannel: releaseConfig.releaseChannel,
    packVersion,
  });
}

main().catch((error: unknown) => {
  console.error(error);
  process.exit(1);
});
