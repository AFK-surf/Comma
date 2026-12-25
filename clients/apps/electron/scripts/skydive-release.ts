import { existsSync, statSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { NativeInstallCache, snapshotPaths } from "./native-build-cache";
import {
  platformNativeDistDir,
  skydiveHostDistPath,
  skydiveNoticesDistPath,
  skydiveNoticesFileName,
} from "./native-paths";

function assertFile(path: string, label: string) {
  if (!existsSync(path) || !statSync(path).isFile()) {
    throw new Error(`${label} was not created at ${path}`);
  }
}

export interface FetchSkydiveHostOptions {
  appDir: string;
  repoRoot: string;
  platform: string;
  arch: string;
  configuration: string;
  incremental: boolean;
  required: boolean;
  hostOverride?: string | undefined;
  fetchScript?: string;
  runScript: (command: string, args: string[], cwd: string) => Promise<void>;
  say?: (message: string) => void;
}

/**
 * Fetches the pinned prebuilt standalone SkydiveHost release binary (or copies
 * `COMMA_SKYDIVE_HOST` override) via the unified fail-closed script, keeping
 * `THIRD_PARTY_NOTICES` cached and verified alongside the binary.
 */
export async function fetchSkydiveHost({
  appDir,
  repoRoot,
  platform,
  arch,
  configuration,
  incremental,
  required,
  hostOverride: rawHostOverride,
  fetchScript = resolve(repoRoot, "clients/scripts/fetch-skydive-release.mjs"),
  runScript,
  say = console.log,
}: FetchSkydiveHostOptions) {
  const hostOverride = rawHostOverride?.trim() ?? "";
  const platformOutputDir = platformNativeDistDir(appDir, platform, arch);
  const skydiveHostOutput = skydiveHostDistPath(appDir, platform, arch);
  const skydiveNoticesOutput = skydiveNoticesDistPath(appDir, platform, arch);
  const overrideNotices = hostOverride
    ? resolve(dirname(hostOverride), skydiveNoticesFileName)
    : "";
  const hasOverrideNotices =
    Boolean(overrideNotices) &&
    existsSync(overrideNotices) &&
    statSync(overrideNotices).isFile() &&
    statSync(overrideNotices).size > 0;
  const expectNotices = !hostOverride || hasOverrideNotices;
  const outputs = expectNotices
    ? [skydiveHostOutput, skydiveNoticesOutput]
    : [skydiveHostOutput];

  const cache = new NativeInstallCache(
    resolve(appDir, ".native-cache/installs/skydive-host.json"),
    incremental,
    {
      platform,
      arch,
      configuration,
      inputs: {
        fetcher: snapshotPaths([fetchScript]),
        ...(hostOverride
          ? {
              override: snapshotPaths(
                hasOverrideNotices ? [hostOverride, overrideNotices] : [hostOverride]
              ),
            }
          : { platform, arch }),
      },
    },
    outputs
  );
  if (cache.reuse()) {
    say("Native SkydiveHost unchanged.");
    return;
  }

  const args = [
    fetchScript,
    "--platform",
    platform,
    "--arch",
    arch,
    "--out-dir",
    platformOutputDir,
  ];
  if (hostOverride) args.push("--host", hostOverride);
  try {
    await runScript(process.execPath, args, repoRoot);
  } catch (error) {
    if (required) throw error;
    say(
      `Skipping SkydiveHost fetch: ${error instanceof Error ? error.message : String(error)}`
    );
    return;
  }
  assertFile(skydiveHostOutput, "Native SkydiveHost");
  if (expectNotices) {
    assertFile(skydiveNoticesOutput, "Native SkydiveHost THIRD_PARTY_NOTICES");
  }
  cache.save();
  say(`Native SkydiveHost ready for ${platform}/${arch}.`);
}
