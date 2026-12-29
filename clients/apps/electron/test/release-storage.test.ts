import { createHash } from "node:crypto";
import {
  appendFileSync,
  chmodSync,
  copyFileSync,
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
import { delimiter, dirname, resolve } from "node:path";
import { EventEmitter } from "node:events";
import { Readable } from "node:stream";
import {
  spawnSync,
  type ChildProcess,
  type SpawnSyncReturns,
} from "node:child_process";
import { afterEach, describe, expect, it } from "vitest";
import {
  runReleaseStorageCommand,
  type ReleaseStorageAwsAdapter,
} from "../scripts/release-storage.mjs";

const releaseStorageScript = resolve(
  import.meta.dirname,
  "../scripts/release-storage.mjs"
);
const testDirectories: string[] = [];

type ReleaseStorageCommand =
  | "promote-production"
  | "publish-production-pending"
  | "publish-prod"
  | "publish-staging";

const fakeAwsScript = resolve(import.meta.dirname, "fixtures/fake-aws.sh");

interface ReleaseHarness {
  bucket: string;
  fakeBin: string;
  logPath: string;
  prefix: string;
  releaseDir: string;
  remoteRoot: string;
  root: string;
}

function createHarness(prefix: string): ReleaseHarness {
  const root = mkdtempSync(resolve(tmpdir(), "comma-release-storage-"));
  const fakeBin = resolve(root, "bin");
  const releaseDir = resolve(root, "release");
  const remoteRoot = resolve(root, "r2");
  const logPath = resolve(root, "aws.log");

  testDirectories.push(root);
  mkdirSync(fakeBin, { recursive: true });
  mkdirSync(releaseDir, { recursive: true });
  mkdirSync(remoteRoot, { recursive: true });
  writeFileSync(logPath, "");

  const fakeAwsPath = resolve(fakeBin, "aws");
  copyFileSync(fakeAwsScript, fakeAwsPath);
  chmodSync(fakeAwsPath, 0o755);

  return {
    bucket: "example-release-bucket",
    fakeBin,
    logPath,
    prefix,
    releaseDir,
    remoteRoot,
    root,
  };
}

function getRemotePath(harness: ReleaseHarness, fileName: string) {
  return resolve(harness.remoteRoot, harness.bucket, harness.prefix, fileName);
}

function writeRemote(harness: ReleaseHarness, fileName: string, content: string) {
  const path = getRemotePath(harness, fileName);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

function getReleaseAsset(fileName: string, content: string) {
  return {
    PackageId: "surf.comma.desktop",
    Version: "1.2.3",
    Type: "Full",
    FileName: fileName,
    SHA1: createHash("sha1").update(content).digest("hex").toUpperCase(),
    SHA256: createHash("sha256").update(content).digest("hex").toUpperCase(),
    Size: Buffer.byteLength(content),
  };
}

function buildCliArguments(
  harness: ReleaseHarness,
  command: ReleaseStorageCommand,
  extraArguments: string[] = []
) {
  const cliArguments = [
    command,
    "--endpoint",
    "https://example.r2.cloudflarestorage.com",
    "--bucket",
    harness.bucket,
    "--prefix",
    harness.prefix,
  ];

  if (command !== "promote-production") {
    cliArguments.push("--release-dir", harness.releaseDir);
  }
  cliArguments.push(...extraArguments);
  return cliArguments;
}

function runReleaseStorage(
  harness: ReleaseHarness,
  command: ReleaseStorageCommand,
  extraEnvironment: NodeJS.ProcessEnv = {},
  extraArguments: string[] = []
) {
  const cliArguments = [
    releaseStorageScript,
    ...buildCliArguments(harness, command, extraArguments),
  ];

  return spawnSync(process.execPath, cliArguments, {
    encoding: "utf8",
    env: {
      ...process.env,
      ...extraEnvironment,
      FAKE_AWS_LOG: harness.logPath,
      FAKE_R2_ROOT: harness.remoteRoot,
      PATH: `${harness.fakeBin}${delimiter}${process.env.PATH}`,
    },
  });
}

function copyInto(from: string, to: string) {
  mkdirSync(dirname(to), { recursive: true });
  copyFileSync(from, to);
}

function createInProcessAws(
  harness: ReleaseHarness,
  extraEnvironment: NodeJS.ProcessEnv = {}
): ReleaseStorageAwsAdapter {
  const skipUploadKey = extraEnvironment.FAKE_AWS_SKIP_UPLOAD_KEY;

  const parseRemote = (uri: string) => {
    if (!uri.startsWith("s3://")) return null;
    const rest = uri.slice("s3://".length);
    const slash = rest.indexOf("/");
    const bucket = slash === -1 ? rest : rest.slice(0, slash);
    if (!bucket) return null;
    const key = slash === -1 ? "" : rest.slice(slash + 1);
    return { bucket, key, path: resolve(harness.remoteRoot, bucket, key) };
  };

  const execute = (rawArguments: readonly string[], wantBytes: boolean) => {
    const args =
      rawArguments[0] === "--endpoint-url" ? rawArguments.slice(2) : [...rawArguments];
    appendFileSync(harness.logPath, `${JSON.stringify({ arguments: args })}\n`);

    if (args[0] === "s3api" && args[1] === "head-object") {
      const bucket = args[args.indexOf("--bucket") + 1]!;
      const key = args[args.indexOf("--key") + 1]!;
      const target = resolve(harness.remoteRoot, bucket, key);
      if (!existsSync(target)) {
        return { status: 1, stdout: "", stderr: `not found: ${key}` };
      }
      return {
        status: 0,
        stdout: JSON.stringify({ ContentLength: statSync(target).size }),
        stderr: "",
      };
    }

    if (args[0] === "s3api" && args[1] === "list-objects-v2") {
      const bucket = args[args.indexOf("--bucket") + 1]!;
      const prefix = args[args.indexOf("--prefix") + 1]!;
      const bucketRoot = resolve(harness.remoteRoot, bucket);
      const searchDir = dirname(resolve(bucketRoot, prefix));
      const basePrefix = prefix.slice(prefix.lastIndexOf("/") + 1);
      const dirPrefix = prefix.slice(0, prefix.lastIndexOf("/") + 1);
      const contents: { Key: string; Size: number }[] = [];
      if (existsSync(searchDir)) {
        for (const entry of readdirSync(searchDir).toSorted()) {
          if (!entry.startsWith(basePrefix)) continue;
          const full = resolve(searchDir, entry);
          const stat = statSync(full);
          if (!stat.isFile()) continue;
          contents.push({ Key: `${dirPrefix}${entry}`, Size: stat.size });
        }
      }
      return {
        status: 0,
        stdout: JSON.stringify({ Contents: contents }),
        stderr: "",
      };
    }

    if (args[0] === "s3" && args[1] === "sync") {
      const source = args[2]!;
      const destination = parseRemote(args[3]!);
      if (!destination) {
        return { status: 1, stdout: "", stderr: `unsupported fake aws arguments` };
      }
      if (!existsSync(source)) {
        return { status: 0, stdout: "", stderr: "" };
      }
      const excluded = new Set<string>();
      for (let i = 4; i < args.length; i += 1) {
        if (args[i] === "--exclude" && args[i + 1]) {
          excluded.add(args[i + 1]!);
          i += 1;
        }
      }
      for (const name of readdirSync(source)) {
        const full = resolve(source, name);
        if (!statSync(full).isFile()) continue;
        if (excluded.has(name)) continue;
        if (skipUploadKey === `${destination.key}/${name}`) continue;
        copyInto(full, resolve(destination.path, name));
      }
      return { status: 0, stdout: "", stderr: "" };
    }

    if (args[0] === "s3" && args[1] === "cp") {
      const source = args[2]!;
      const destination = args[3]!;
      const remoteSource = parseRemote(source);
      if (remoteSource) {
        if (!existsSync(remoteSource.path)) {
          return { status: 1, stdout: "", stderr: `not found: ${remoteSource.key}` };
        }
        if (destination === "-") {
          return {
            status: 0,
            stdout: wantBytes
              ? readFileSync(remoteSource.path)
              : readFileSync(remoteSource.path, "utf8"),
            stderr: "",
          };
        }
        const remoteDestination = parseRemote(destination);
        copyInto(
          remoteSource.path,
          remoteDestination ? remoteDestination.path : destination
        );
        return { status: 0, stdout: "", stderr: "" };
      }
      const remoteDestination = parseRemote(destination);
      if (remoteDestination) {
        if (skipUploadKey !== remoteDestination.key) {
          copyInto(source, remoteDestination.path);
        }
        return { status: 0, stdout: "", stderr: "" };
      }
    }

    return {
      status: 1,
      stdout: "",
      stderr: `unsupported fake aws command: ${args.join(" ")}`,
    };
  };

  return {
    spawnSync: ((
      _command: string,
      rawArguments: readonly string[] = [],
      options?: { stdio?: unknown }
    ) => {
      const result = execute(rawArguments, false);
      const capture = options?.stdio === "pipe";
      return {
        pid: 0,
        output: [null, capture ? result.stdout : null, capture ? result.stderr : null],
        stdout: capture ? result.stdout : null,
        stderr: capture ? result.stderr : null,
        status: result.status,
        signal: null,
      } as SpawnSyncReturns<string>;
    }) as NonNullable<ReleaseStorageAwsAdapter["spawnSync"]>,
    spawn: ((_command: string, rawArguments: readonly string[] = []) => {
      const result = execute(rawArguments, true);
      const child = new EventEmitter() as ChildProcess;
      const stdoutChunks =
        typeof result.stdout === "string"
          ? result.stdout.length > 0
            ? [Buffer.from(result.stdout)]
            : []
          : [result.stdout];
      const stderrChunks = result.stderr.length > 0 ? [Buffer.from(result.stderr)] : [];
      const stdout = Readable.from(stdoutChunks);
      const stderr = Readable.from(stderrChunks);
      (child as unknown as { stdout: Readable; stderr: Readable }).stdout = stdout;
      (child as unknown as { stdout: Readable; stderr: Readable }).stderr = stderr;
      let stdoutEnded = false;
      let stderrEnded = false;
      const maybeClose = () => {
        if (stdoutEnded && stderrEnded) {
          child.emit("close", result.status, null);
        }
      };
      stdout.once("end", () => {
        stdoutEnded = true;
        maybeClose();
      });
      stderr.once("end", () => {
        stderrEnded = true;
        maybeClose();
      });
      return child;
    }) as NonNullable<ReleaseStorageAwsAdapter["spawn"]>,
  };
}

async function runReleaseStorageInProcess(
  harness: ReleaseHarness,
  command: ReleaseStorageCommand,
  extraEnvironment: NodeJS.ProcessEnv = {},
  extraArguments: string[] = []
) {
  try {
    await runReleaseStorageCommand(
      buildCliArguments(harness, command, extraArguments),
      { aws: createInProcessAws(harness, extraEnvironment) }
    );
    return { status: 0, stderr: "" };
  } catch (error) {
    return {
      status: 1,
      stderr: error instanceof Error ? error.message : String(error),
    };
  }
}

function readAwsOperations(harness: ReleaseHarness) {
  return readFileSync(harness.logPath, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => (JSON.parse(line) as { arguments: string[] }).arguments);
}

/** A feed entry of the given version and type, as `vpk pack` writes it, for a package of `content`. */
function getFeedAsset(
  packageId: string,
  version: string,
  type: "Delta" | "Full",
  content: string
) {
  return {
    ...getReleaseAsset(`Comma-${version}-${type.toLowerCase()}.nupkg`, content),
    PackageId: packageId,
    Version: version,
    Type: type,
  };
}

/** Writes each asset's package beside the feed, with `packageBytes(asset)` as its bytes. */
function writeLocalPackages(
  harness: ReleaseHarness,
  assets: ReturnType<typeof getFeedAsset>[]
) {
  for (const asset of assets) {
    writeFileSync(resolve(harness.releaseDir, asset.FileName), packageBytes(asset));
  }
}

function packageBytes(asset: { Type: string; Version: string }) {
  return `${asset.Type} ${asset.Version}`;
}

function stagingVersion(build: number) {
  return `1.0.14-staging.${build}`;
}

function feedDeltaVersions(feed: { Assets: { Type: string; Version: string }[] }) {
  return feed.Assets.filter((asset) => asset.Type === "Delta").map(
    (asset) => asset.Version
  );
}

afterEach(() => {
  for (const directory of testDirectories.splice(0)) {
    rmSync(directory, { recursive: true, force: true });
  }
});

describe("release storage publication", () => {
  it("keeps the old staging feed active until every referenced asset exists", () => {
    const harness = createHarness("comma/electron/staging");
    const packageName = "Comma-1.2.3-staging.456-full.nupkg";
    const portableName = "Comma-1.2.3-staging.456.zip";
    const dmgName = "Comma-1.2.3-staging.456.dmg";
    const packageContent = "full package";
    const oldFeed = '{"release":"old"}\n';
    const newFeed = `${JSON.stringify({
      Assets: [getReleaseAsset(packageName, packageContent)],
    })}\n`;

    writeRemote(harness, "releases.staging.json", oldFeed);
    writeRemote(harness, "unreferenced-old-package.nupkg", "retained");
    writeFileSync(resolve(harness.releaseDir, packageName), packageContent);
    writeFileSync(resolve(harness.releaseDir, portableName), "portable");
    writeFileSync(resolve(harness.releaseDir, dmgName), "dmg");
    writeFileSync(resolve(harness.releaseDir, "releases.staging.json"), newFeed);
    writeFileSync(
      resolve(harness.releaseDir, "assets.staging.json"),
      JSON.stringify([
        { RelativeFileName: packageName, Type: "Full" },
        { RelativeFileName: portableName, Type: "Portable" },
      ])
    );
    writeFileSync(resolve(harness.releaseDir, "RELEASES-staging"), `${packageName}\n`);
    writeFileSync(resolve(harness.releaseDir, "dmg.staging.txt"), `${dmgName}\n`);

    const failed = runReleaseStorage(harness, "publish-staging", {
      FAKE_AWS_SKIP_UPLOAD_KEY: `${harness.prefix}/${packageName}`,
    });

    expect(failed.status).not.toBe(0);
    // The failure says what the bucket holds of this release: the sync sent the
    // portable zip, not the package.
    const listing = failed.stderr.slice(failed.stderr.indexOf("The bucket holds"));
    expect(listing).toContain(
      `The bucket holds under ${harness.prefix}/Comma-1.2.3-staging.456*:`
    );
    expect(listing).toContain(`${harness.prefix}/${portableName} 8 bytes`);
    expect(listing).not.toContain(packageName);
    expect(readFileSync(getRemotePath(harness, "releases.staging.json"), "utf8")).toBe(
      oldFeed
    );

    writeFileSync(harness.logPath, "");
    const published = runReleaseStorage(harness, "publish-staging");

    expect(published.status, published.stderr).toBe(0);
    expect(readFileSync(getRemotePath(harness, "releases.staging.json"), "utf8")).toBe(
      newFeed
    );
    expect(existsSync(getRemotePath(harness, "unreferenced-old-package.nupkg"))).toBe(
      true
    );

    const operations = readAwsOperations(harness);
    const syncIndex = operations.findIndex(
      (arguments_) => arguments_[0] === "s3" && arguments_[1] === "sync"
    );
    const packageHeadIndex = operations.findIndex(
      (arguments_) =>
        arguments_[0] === "s3api" &&
        arguments_[arguments_.indexOf("--key") + 1] ===
          `${harness.prefix}/${packageName}`
    );
    const activeFeedIndex = operations.findIndex(
      (arguments_) =>
        arguments_[0] === "s3" &&
        arguments_[1] === "cp" &&
        arguments_[3] ===
          `s3://${harness.bucket}/${harness.prefix}/releases.staging.json`
    );

    expect(syncIndex).toBeGreaterThanOrEqual(0);
    expect(packageHeadIndex).toBeGreaterThan(syncIndex);
    expect(activeFeedIndex).toBe(operations.length - 1);
    expect(operations.flat()).not.toContain("--delete");
  });

  it("keeps the remote feed's newest deltas, so a client several versions behind gets each step", async () => {
    const harness = createHarness("comma/electron/staging");
    const packageId = "surf.comma.desktop.staging";
    const asset = (build: number, type: "Delta" | "Full") =>
      getFeedAsset(
        packageId,
        stagingVersion(build),
        type,
        packageBytes({ Type: type, Version: stagingVersion(build) })
      );

    // The live feed after a run of releases from build 5 to build 40 that merged their feeds.
    const remoteAssets = [asset(40, "Full")];
    for (let build = 40; build >= 5; build -= 1)
      remoteAssets.push(asset(build, "Delta"));
    remoteAssets.push(asset(39, "Full"));
    // An older upload under the new delta's name: the packed entry must win.
    remoteAssets.push({ ...asset(41, "Delta"), Size: 1 });
    const remoteFeed = JSON.stringify({ Assets: remoteAssets });
    writeRemote(harness, "releases.staging.json", remoteFeed);
    for (const remote of remoteAssets.slice(0, -1)) {
      writeRemote(harness, remote.FileName, packageBytes(remote));
    }

    // What `vpk pack` writes for build 41: its full package and delta, and the previous full package it downloaded.
    const packed = [asset(41, "Full"), asset(41, "Delta"), asset(40, "Full")];
    writeLocalPackages(harness, packed);
    writeFileSync(
      resolve(harness.releaseDir, "releases.staging.json"),
      JSON.stringify({ Assets: packed })
    );

    // Each listed package must be in the bucket before the feed changes.
    rmSync(getRemotePath(harness, asset(20, "Delta").FileName));
    const missing = await runReleaseStorageInProcess(harness, "publish-staging", {}, [
      "--dmg",
      "none",
    ]);
    expect(missing.status).not.toBe(0);
    expect(missing.stderr).toContain(asset(20, "Delta").FileName);
    expect(readFileSync(getRemotePath(harness, "releases.staging.json"), "utf8")).toBe(
      remoteFeed
    );

    writeRemote(harness, asset(20, "Delta").FileName, packageBytes(asset(20, "Delta")));
    writeFileSync(
      resolve(harness.releaseDir, "releases.staging.json"),
      JSON.stringify({ Assets: packed })
    );
    const published = await runReleaseStorageInProcess(harness, "publish-staging", {}, [
      "--dmg",
      "none",
    ]);
    expect(published.status, published.stderr).toBe(0);

    const feed = JSON.parse(
      readFileSync(getRemotePath(harness, "releases.staging.json"), "utf8")
    ) as { Assets: ReturnType<typeof getFeedAsset>[] };
    // The packed entries first and unchanged, then the 29 newest remote deltas: 30 deltas from build 41 to 12.
    expect(feed.Assets.slice(0, 3)).toEqual(packed);
    expect(feedDeltaVersions(feed)).toEqual(
      Array.from({ length: 30 }, (_, index) => stagingVersion(41 - index))
    );
    expect(
      feed.Assets.filter((entry) => entry.Type === "Full").map((entry) => entry.Version)
    ).toEqual([stagingVersion(41), stagingVersion(40)]);
    // Deltas out of the window leave the feed, not the bucket.
    expect(existsSync(getRemotePath(harness, asset(5, "Delta").FileName))).toBe(true);
  });

  it("merges the active production feed into the pending one, which sign-off promotes", async () => {
    const harness = createHarness("comma/electron/prod");
    const packageId = "surf.comma.desktop";
    const asset = (version: string, type: "Delta" | "Full") =>
      getFeedAsset(
        packageId,
        version,
        type,
        packageBytes({ Type: type, Version: version })
      );

    const activeAssets = [
      asset("1.0.1", "Full"),
      asset("1.0.1", "Delta"),
      asset("1.0.0", "Full"),
    ];
    const activeFeed = JSON.stringify({ Assets: activeAssets });
    writeRemote(harness, "releases.prod.json", activeFeed);
    // A pending release that was never promoted: no client has 1.0.2, and 1.0.3 is made from 1.0.1.
    const stalePending = [
      asset("1.0.2", "Full"),
      asset("1.0.2", "Delta"),
      asset("1.0.1", "Full"),
    ];
    writeRemote(
      harness,
      "releases.prod.pending.json",
      JSON.stringify({ Assets: stalePending })
    );
    for (const remote of [...activeAssets, ...stalePending]) {
      writeRemote(harness, remote.FileName, packageBytes(remote));
    }

    const packed = [
      asset("1.0.3", "Full"),
      asset("1.0.3", "Delta"),
      asset("1.0.1", "Full"),
    ];
    writeLocalPackages(harness, packed);
    // The release job's "Prepare pending production feed" copy of the packed feed.
    for (const name of ["releases.prod.json", "releases.prod.pending.json"]) {
      writeFileSync(
        resolve(harness.releaseDir, name),
        JSON.stringify({ Assets: packed })
      );
    }

    const published = await runReleaseStorageInProcess(
      harness,
      "publish-production-pending",
      {},
      ["--dmg", "none"]
    );
    expect(published.status, published.stderr).toBe(0);
    expect(readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8")).toBe(
      activeFeed
    );
    const pending = JSON.parse(
      readFileSync(getRemotePath(harness, "releases.prod.pending.json"), "utf8")
    ) as { Assets: ReturnType<typeof getFeedAsset>[] };
    expect(feedDeltaVersions(pending)).toEqual(["1.0.3", "1.0.1"]);

    const promoted = await runReleaseStorageInProcess(
      harness,
      "promote-production",
      {},
      ["--dmg", "none"]
    );
    expect(promoted.status, promoted.stderr).toBe(0);
    expect(
      JSON.parse(readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8"))
    ).toEqual(pending);
  });

  it("does not promote production when a feed asset is missing or corrupted", () => {
    const harness = createHarness("comma/electron/prod");
    const packageName = "Comma-1.2.3-full.nupkg";
    const packageContent = "verified full package";
    const dmgName = "Comma-1.2.3.dmg";
    const oldFeed = '{"release":"old"}\n';
    const pendingFeed = `${JSON.stringify({
      Assets: [getReleaseAsset(packageName, packageContent)],
    })}\n`;

    writeRemote(harness, "releases.prod.json", oldFeed);
    writeRemote(harness, "releases.prod.pending.json", pendingFeed);
    writeRemote(harness, "dmg.prod.pending.txt", `${dmgName}\n`);
    writeRemote(harness, dmgName, "signed dmg");

    const missingAsset = runReleaseStorage(harness, "promote-production");
    expect(missingAsset.status).not.toBe(0);
    expect(readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8")).toBe(
      oldFeed
    );

    writeRemote(harness, packageName, "tampered full package");
    const corruptedAsset = runReleaseStorage(harness, "promote-production");
    expect(corruptedAsset.status).not.toBe(0);
    expect(corruptedAsset.stderr).toContain("SHA1 mismatch");
    expect(readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8")).toBe(
      oldFeed
    );

    writeRemote(harness, packageName, packageContent);
    writeRemote(
      harness,
      "assets.prod.pending.json",
      JSON.stringify([{ RelativeFileName: packageName, Type: "Full" }])
    );
    writeRemote(harness, "RELEASES-prod.pending", `${packageName}\n`);
    writeFileSync(harness.logPath, "");

    const promoted = runReleaseStorage(harness, "promote-production");
    expect(promoted.status, promoted.stderr).toBe(0);
    expect(readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8")).toBe(
      pendingFeed
    );
    expect(readFileSync(getRemotePath(harness, "dmg.prod.txt"), "utf8")).toBe(
      `${dmgName}\n`
    );

    const operations = readAwsOperations(harness);
    const finalOperation = operations.at(-1);
    expect(finalOperation?.[0]).toBe("s3");
    expect(finalOperation?.[1]).toBe("cp");
    expect(finalOperation?.[2]).toContain("releases.prod.pending.json");
    expect(finalOperation?.[3]).toContain("releases.prod.json");
  });

  it("promotes a Windows production feed, which has an installer and no DMG", async () => {
    const harness = createHarness("comma/electron/prod/win32");
    const packageName = "Comma-1.2.3-full.nupkg";
    const packageContent = "windows full package";
    const installer = "Comma-1.2.3-Setup.exe";
    const pendingFeed = `${JSON.stringify({
      Assets: [getReleaseAsset(packageName, packageContent)],
    })}\n`;
    writeRemote(harness, "releases.prod.pending.json", pendingFeed);
    writeRemote(harness, packageName, packageContent);
    writeRemote(harness, "setup.prod.pending.txt", `${installer}\n`);

    // The installer the pointer names must be there before anything is promoted.
    const missing = await runReleaseStorageInProcess(
      harness,
      "promote-production",
      {},
      ["--dmg", "none"]
    );
    expect(missing.status).not.toBe(0);
    expect(existsSync(getRemotePath(harness, "releases.prod.json"))).toBe(false);

    writeRemote(harness, installer, "windows installer");
    const promoted = await runReleaseStorageInProcess(
      harness,
      "promote-production",
      {},
      ["--dmg", "none"]
    );
    expect(promoted.status, promoted.stderr).toBe(0);
    expect(readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8")).toBe(
      pendingFeed
    );
    expect(readFileSync(getRemotePath(harness, "setup.prod.txt"), "utf8")).toBe(
      `${installer}\n`
    );
    expect(existsSync(getRemotePath(harness, "dmg.prod.txt"))).toBe(false);
  });
  it("refuses to promote an Electron pending feed over the active Pion Windows feed", async () => {
    const harness = createHarness("comma/electron/prod/win32");
    const pionPackage = "surf.comma.desktop-2.0.0-pion.1-prod-full.nupkg";
    const activeFeed = `${JSON.stringify({
      Assets: [
        {
          ...getReleaseAsset(pionPackage, "pion full"),
          Version: "2.0.0-pion.1",
        },
      ],
    })}\n`;
    const activeSetup = "Comma-2.0.0-pion.1-Setup.exe\n";
    const activeManifest = JSON.stringify([
      { RelativeFileName: pionPackage, Type: "Full" },
    ]);
    writeRemote(harness, "releases.prod.json", activeFeed);
    writeRemote(harness, "setup.prod.txt", activeSetup);
    writeRemote(harness, "assets.prod.json", activeManifest);

    const electronPackage = "Comma-1.0.24-full.nupkg";
    const installer = "Comma-1.0.24-Setup.exe";
    writeRemote(
      harness,
      "releases.prod.pending.json",
      `${JSON.stringify({
        Assets: [
          { ...getReleaseAsset(electronPackage, "electron full"), Version: "1.0.24" },
        ],
      })}\n`
    );
    writeRemote(harness, electronPackage, "electron full");
    writeRemote(harness, "setup.prod.pending.txt", `${installer}\n`);
    writeRemote(harness, installer, "electron installer");
    writeRemote(
      harness,
      "assets.prod.pending.json",
      JSON.stringify([{ RelativeFileName: electronPackage, Type: "Full" }])
    );

    const promoted = await runReleaseStorageInProcess(
      harness,
      "promote-production",
      {},
      ["--dmg", "none"]
    );
    expect(promoted.status).not.toBe(0);
    expect(promoted.stderr).toContain(
      "Refusing to overwrite active Pion production feed (2.0.0-pion.1) with Electron pending feed (1.0.24)"
    );
    expect(readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8")).toBe(
      activeFeed
    );
    expect(readFileSync(getRemotePath(harness, "setup.prod.txt"), "utf8")).toBe(
      activeSetup
    );
    expect(readFileSync(getRemotePath(harness, "assets.prod.json"), "utf8")).toBe(
      activeManifest
    );
  });
  it("refuses to publish an Electron staging feed over an active Pion staging feed, while allowing newer Pion releases", async () => {
    const harness = createHarness("comma/electron/staging");
    const pionPackage = "surf.comma.desktop.staging-2.0.0-pion.11-staging-full.nupkg";
    const activeFeed = `${JSON.stringify({
      Assets: [
        {
          ...getReleaseAsset(pionPackage, "pion staging full"),
          Version: "2.0.0-pion.11",
        },
      ],
    })}\n`;
    const activeManifest = JSON.stringify([
      { RelativeFileName: pionPackage, Type: "Full" },
    ]);
    writeRemote(harness, "releases.staging.json", activeFeed);
    writeRemote(harness, pionPackage, "pion staging full");
    writeRemote(harness, "assets.staging.json", activeManifest);
    writeRemote(harness, "dmg.staging.txt", "Comma-1.0.26-staging.7603.dmg\n");

    const electronPackage = "Comma-1.0.26-staging.7604-full.nupkg";
    writeFileSync(resolve(harness.releaseDir, electronPackage), "electron full");
    writeFileSync(
      resolve(harness.releaseDir, "releases.staging.json"),
      JSON.stringify({
        Assets: [
          {
            ...getReleaseAsset(electronPackage, "electron full"),
            Version: "1.0.26-staging.7604",
          },
        ],
      })
    );
    writeFileSync(
      resolve(harness.releaseDir, "assets.staging.json"),
      JSON.stringify([{ RelativeFileName: electronPackage, Type: "Full" }])
    );
    writeFileSync(
      resolve(harness.releaseDir, "RELEASES-staging"),
      `${electronPackage}\n`
    );

    const refused = await runReleaseStorageInProcess(harness, "publish-staging", {}, [
      "--dmg",
      "none",
    ]);
    expect(refused.status).not.toBe(0);
    expect(refused.stderr).toContain(
      "Refusing to overwrite active Pion releases.staging.json feed (2.0.0-pion.11) with Electron feed (1.0.26-staging.7604)"
    );
    expect(readFileSync(getRemotePath(harness, "releases.staging.json"), "utf8")).toBe(
      activeFeed
    );
    expect(readFileSync(getRemotePath(harness, "assets.staging.json"), "utf8")).toBe(
      activeManifest
    );
    expect(existsSync(getRemotePath(harness, electronPackage))).toBe(false);

    writeFileSync(
      resolve(harness.releaseDir, "releases.staging.json"),
      JSON.stringify({
        Assets: [
          {
            ...getReleaseAsset(electronPackage, "electron full"),
            Type: "full",
            Version: "1.0.26-staging.7604",
          },
        ],
      })
    );
    const refusedLower = await runReleaseStorageInProcess(
      harness,
      "publish-staging",
      {},
      ["--dmg", "none"]
    );
    expect(refusedLower.status).not.toBe(0);
    expect(refusedLower.stderr).toContain(
      "Refusing to overwrite active Pion releases.staging.json feed (2.0.0-pion.11) with Electron feed (1.0.26-staging.7604)"
    );
    expect(existsSync(getRemotePath(harness, electronPackage))).toBe(false);

    const nextPion = "surf.comma.desktop.staging-2.0.0-pion.12-staging-full.nupkg";
    writeFileSync(resolve(harness.releaseDir, nextPion), "pion staging next");
    writeFileSync(
      resolve(harness.releaseDir, "releases.staging.json"),
      JSON.stringify({
        Assets: [
          {
            ...getReleaseAsset(nextPion, "pion staging next"),
            Version: "2.0.0-pion.12",
          },
        ],
      })
    );
    writeFileSync(
      resolve(harness.releaseDir, "assets.staging.json"),
      JSON.stringify([{ RelativeFileName: nextPion, Type: "Full" }])
    );
    writeFileSync(resolve(harness.releaseDir, "RELEASES-staging"), `${nextPion}\n`);

    const allowed = await runReleaseStorageInProcess(harness, "publish-staging", {}, [
      "--dmg",
      "none",
    ]);
    expect(allowed.status, allowed.stderr).toBe(0);
    const updated = JSON.parse(
      readFileSync(getRemotePath(harness, "releases.staging.json"), "utf8")
    ) as { Assets: { Version: string }[] };
    expect(updated.Assets.find((a) => a.Version === "2.0.0-pion.12")).toBeTruthy();
  });
  it("publishes a Windows release straight to the active production feed, feed last and without a DMG", async () => {
    const harness = createHarness("comma/electron/prod/win32");
    const packageName = "surf.comma.desktop-2.0.0-pion.1-prod-full.nupkg";
    const packageContent = "inheriting full package";
    const oldFeed = `${JSON.stringify({
      Assets: [getReleaseAsset("Comma-1.0.24-full.nupkg", "electron full")],
    })}\n`;
    writeRemote(harness, "releases.prod.json", oldFeed);
    writeRemote(harness, "Comma-1.0.24-full.nupkg", "electron full");
    writeRemote(harness, "setup.prod.txt", "Comma-1.0.24-Setup.exe\n");
    writeRemote(harness, "Comma-1.0.24-Setup.exe", "electron installer");

    writeFileSync(resolve(harness.releaseDir, packageName), packageContent);
    writeFileSync(
      resolve(harness.releaseDir, "releases.prod.json"),
      JSON.stringify({ Assets: [getReleaseAsset(packageName, packageContent)] })
    );
    writeFileSync(
      resolve(harness.releaseDir, "assets.prod.json"),
      JSON.stringify([{ RelativeFileName: packageName, Type: "Full" }])
    );
    writeFileSync(resolve(harness.releaseDir, "RELEASES-prod"), `${packageName}\n`);

    const published = await runReleaseStorageInProcess(harness, "publish-prod", {}, [
      "--dmg",
      "none",
    ]);
    expect(published.status, published.stderr).toBe(0);

    const feed = JSON.parse(
      readFileSync(getRemotePath(harness, "releases.prod.json"), "utf8")
    ) as { Assets: { FileName: string }[] };
    expect(feed.Assets[0]?.FileName).toBe(packageName);
    expect(readFileSync(getRemotePath(harness, "RELEASES-prod"), "utf8")).toBe(
      `${packageName}\n`
    );
    // The Electron installer pointer the release does not carry stays as it was.
    expect(readFileSync(getRemotePath(harness, "setup.prod.txt"), "utf8")).toBe(
      "Comma-1.0.24-Setup.exe\n"
    );
    expect(existsSync(getRemotePath(harness, "dmg.prod.txt"))).toBe(false);
    expect(existsSync(getRemotePath(harness, "releases.prod.pending.json"))).toBe(
      false
    );

    const operations = readAwsOperations(harness);
    const syncIndex = operations.findIndex(
      (arguments_) => arguments_[0] === "s3" && arguments_[1] === "sync"
    );
    const feedUploads = operations
      .map((arguments_, index) => ({ arguments_, index }))
      .filter(
        ({ arguments_ }) =>
          arguments_[0] === "s3" &&
          arguments_[1] === "cp" &&
          arguments_[3] ===
            `s3://${harness.bucket}/${harness.prefix}/releases.prod.json`
      );
    expect(syncIndex).toBeGreaterThanOrEqual(0);
    expect(feedUploads.map(({ index }) => index)).toEqual([operations.length - 1]);
    expect(operations[syncIndex]).toEqual(
      expect.arrayContaining(["--exclude", "releases.prod.json"])
    );
  });
});
