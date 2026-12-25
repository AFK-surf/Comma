import { execFile, execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  symlinkSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  assertUnchanged,
  helperInputs,
  helperKey,
  helperDigest,
  stageHelpers,
  installHelpers,
  snapshotFamily,
  snapshotPolicy,
} from "../scripts/helper-snapshot";
import { computerUseAppName } from "../scripts/native-paths";
import { buildNativeAddon } from "../scripts/native-addon-build";
import { NativeInstallCache, snapshotPaths } from "../scripts/native-build-cache";
import { fetchOpenDropKit } from "../scripts/opendropkit-release";
import { fetchSkydiveHost } from "../scripts/skydive-release";
import { describeMenuBarHost } from "./support/menu-bar-host-checks";

const roots: string[] = [];
function fixture() {
  const root = mkdtempSync(join(tmpdir(), "comma-native-build-"));
  roots.push(root);
  return root;
}
afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

it("only stages helpers for opted-in main pushes with the staging debug identity", () => {
  const env = {
    COMMA_HELPER_SNAPSHOT: "true",
    COMMA_BUILD_FLAVOR: "staging",
    GITHUB_EVENT_NAME: "push",
    GITHUB_REF: "refs/heads/main",
  };
  expect(snapshotPolicy(env)).toBe("write");
  expect(snapshotPolicy({ ...env, GITHUB_EVENT_NAME: "pull_request" })).toBe("read");
  // The staging release build keeps its release helpers in a family of its own.
  const release = { ...env, NODE_ENV: "production" };
  expect(snapshotPolicy(release)).toBe("write");
  expect(snapshotFamily(release)).toBe("electron-release-macos-helpers");
  expect(snapshotFamily(env)).toBe("electron-build-macos-helpers");
  for (const change of [
    { COMMA_HELPER_SNAPSHOT: "false" },
    { NODE_ENV: "production", COMMA_BUILD_FLAVOR: "prod" },
    { COMMA_BUILD_FLAVOR: "dev" },
    { COMMA_TARGET_ARCH: "x64" },
    { COMMA_MACOS_DEV_SIGN_IDENTITY: "Developer ID" },
  ]) {
    expect(snapshotPolicy({ ...env, ...change })).toBeUndefined();
  }
});

it("changes the helper key with source bytes and toolchain inputs", () => {
  const repo = fixture();
  const source = join(
    repo,
    "clients/apps/electron/native/macos/NotchKit/Package.swift"
  );
  for (const path of helperInputs(false))
    mkdirSync(join(repo, path), { recursive: true });
  writeFileSync(source, "one");
  const read = () => helperKey(repo, false, ["swift-a"]);
  const swiftPM = join(
    repo,
    "clients/apps/electron/native/macos/MenuBarHost/Comma.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
  );
  mkdirSync(swiftPM, { recursive: true });
  const before = read();
  const config = join(swiftPM, "configuration");
  mkdirSync(config);
  expect(read().key).toBe(before.key);
  writeFileSync(join(config, "mirrors.json"), "{}");
  expect(() => assertUnchanged(before, read())).toThrow(
    join("configuration", "mirrors.json")
  );
  rmSync(config, { recursive: true });
  expect(before.key).toMatch(/^[a-f0-9]{64}$/);
  expect(helperKey(repo, false, ["swift-b"]).key).not.toBe(before.key);
  vi.stubEnv("SWIFTFLAGS", "-DHELPER_TEST");
  try {
    expect(() => assertUnchanged(before, read())).toThrow("env:SWIFTFLAGS");
  } finally {
    vi.unstubAllEnvs();
  }
  writeFileSync(source, "two");
  expect(() => assertUnchanged(before, read())).toThrow(
    join("NotchKit", "Package.swift")
  );
  writeFileSync(source, "one");
  const pkg = join(repo, "clients/apps/electron/native/macos/NotchKit");
  mkdirSync(join(pkg, ".build"));
  expect(read().key).toBe(before.key);
  const nested = join(pkg, "Sources/.build");
  mkdirSync(nested, { recursive: true });
  const withNested = read();
  writeFileSync(join(nested, "code.swift"), "source");
  expect(() => assertUnchanged(withNested, read())).toThrow(
    join("Sources", ".build", "code.swift")
  );
});

it("keys the pinned Skydive release fetcher and overrides only when bundling Skydive", () => {
  const repo = fixture();
  for (const path of helperInputs(false))
    mkdirSync(join(repo, path), { recursive: true });
  const fetcher = join(repo, "clients/scripts/fetch-skydive-release.mjs");
  mkdirSync(join(repo, "clients/scripts"), { recursive: true });
  writeFileSync(fetcher, "v1");
  const read = (includeSkydive: boolean) => helperKey(repo, includeSkydive, ["swift"]);
  const plain = read(false);
  const full = read(true);
  expect(full.key).not.toBe(plain.key);
  vi.stubEnv("COMMA_SKYDIVE_HOST", "/tmp/SkydiveHost");
  try {
    expect(() => assertUnchanged(full, read(true))).toThrow("env:COMMA_SKYDIVE_HOST");
    expect(read(false).key).toBe(plain.key);
  } finally {
    vi.unstubAllEnvs();
  }
  const before = read(true);
  writeFileSync(fetcher, "v2");
  expect(() => assertUnchanged(before, read(true))).toThrow(
    "fetch-skydive-release.mjs"
  );
  expect(read(false).key).toBe(plain.key);
});

function helperFixture(root: string, binary: string) {
  const cold = join(root, "cold");
  mkdirSync(join(cold, "macos"), { recursive: true });
  for (const name of [
    "NotchHost",
    "MacAppsHost",
    "MicCaptureHost",
    "QuickChatHost",
    "ProactiveFileCardHost",
    "CommaSleepGuard",
  ]) {
    copyFileSync(binary, join(cold, "macos", name));
  }
  mkdirSync(join(cold, "darwin/arm64"), { recursive: true });

  const menu = "macos/CommaMenuBarHost.app";
  const computer = `darwin/arm64/native/macos/${computerUseAppName}.app`;
  const resources = join(cold, computer, "Contents/Resources");
  for (const bundle of [
    "ComputerUseHost_CommaComputerUseDaemon",
    "ComputerUseHost_CUShared",
  ]) {
    const dir = join(resources, bundle + ".bundle");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "data"), "resource");
  }
  writeFileSync(join(resources, "CommaComputerUse.icns"), "icon");
  const duo = join(resources, "comma-duo-hid");
  copyFileSync(binary, duo);
  if (process.platform === "darwin")
    execFileSync("codesign", [
      "-f",
      "-s",
      "-",
      "--entitlements",
      resolve(
        import.meta.dirname,
        "../../../../systems/station/computer-use/scripts/duo-hid.entitlements"
      ),
      duo,
    ]);
  for (const [app, name, id] of [
    [menu, "CommaMenuBarHost", "side-chat"],
    [computer, "CommaComputerUseDaemon", "computer-use"],
  ] as const) {
    const contents = join(cold, app, "Contents");
    mkdirSync(join(contents, "MacOS"), { recursive: true });
    copyFileSync(binary, join(contents, "MacOS", name));
    writeFileSync(
      join(contents, "Info.plist"),
      `<plist version="1.0"><dict><key>CFBundleExecutable</key><string>${name}</string><key>CFBundleIdentifier</key><string>surf.comma.desktop.staging.${id}</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>`
    );
    if (process.platform === "darwin")
      execFileSync("codesign", ["--force", "--deep", "--sign", "-", join(cold, app)]);
  }
  return { cold, menu };
}

const skydive = "darwin/arm64/SkydiveHost";
const skydiveNotices = "darwin/arm64/THIRD_PARTY_NOTICES";

it.skipIf(
  process.platform === "win32" ||
    (process.platform === "darwin" && process.arch !== "arm64")
)(
  "stages and restores only the selected helper set and rejects damaged snapshots",
  () => {
    const root = fixture();
    const binary = join(root, "binary");
    if (process.platform === "darwin") {
      execFileSync("xcrun", ["clang", "-x", "c", "-", "-o", binary], {
        input: "int main(void){return 0;}",
      });
    } else {
      // Exercise the real copy, digest, layout and install paths without Xcode.
      writeFileSync(binary, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
      const tool = (name: string, body: string) =>
        writeFileSync(join(root, name), "#!/bin/sh\n" + body, { mode: 0o755 });
      tool("lipo", "echo arm64");
      tool("codesign", "echo Signature=adhoc >&2");
      tool(
        "plutil",
        `case "$*" in
        -convert*) echo '{"com.apple.security.cs.allow-dyld-environment-variables":true}' ;;
        *CFBundleIdentifier*CommaMenuBarHost*) echo surf.comma.desktop.staging.side-chat ;;
        *CFBundleIdentifier*) echo surf.comma.desktop.staging.computer-use ;;
        *CommaMenuBarHost*) echo CommaMenuBarHost ;;
        *) echo CommaComputerUseDaemon ;;
      esac`
      );
      vi.stubEnv("PATH", root + ":" + process.env.PATH);
    }
    try {
      const { cold, menu } = helperFixture(root, binary);
      for (const path of helperInputs(false))
        mkdirSync(join(root, path), { recursive: true });
      mkdirSync(join(root, "clients/scripts"), { recursive: true });
      writeFileSync(join(root, "clients/scripts/fetch-skydive-release.mjs"), "v1");
      const plain = helperKey(root, false, ["swift"]);
      const full = helperKey(root, true, ["swift"]);
      const output = join(root, "output");
      const stage = join(root, "stage");
      const dist = join(root, "dist");
      const native = join(stage, "native");
      const extra = join(cold, "macos/NewHost");
      copyFileSync(binary, extra);
      expect(() => stageHelpers(cold, stage, plain, output)).toThrow("NewHost");
      rmSync(extra);
      stageHelpers(cold, stage, plain, output);
      expect(readFileSync(output, "utf8")).toBe(
        `helper-root=${stage}\nhelper-key=${plain.key}\n`
      );
      expect(() => installHelpers(stage, dist, full)).toThrow();
      for (const file of [skydive, skydiveNotices, "darwin/arm64/unknown"]) {
        copyFileSync(binary, join(native, file));
        expect(() => helperDigest(native, plain)).toThrow();
        rmSync(join(native, file));
      }
      writeFileSync(join(cold, skydiveNotices), "stale notices\n");
      expect(() =>
        stageHelpers(cold, join(root, "stale-plain"), plain, output)
      ).toThrow("THIRD_PARTY_NOTICES");
      rmSync(join(cold, skydiveNotices));
      const host = join(native, "macos/NotchHost");
      chmodSync(host, 0o644);
      expect(() => installHelpers(stage, dist, plain)).toThrow();
      rmSync(host);
      expect(() => installHelpers(stage, dist, plain)).toThrow();
      symlinkSync("../../digest", host);
      expect(() => helperDigest(native, plain)).toThrow();
      rmSync(host);
      copyFileSync(binary, host);
      expect(existsSync(dist)).toBe(false);
      installHelpers(stage, dist, plain);
      expect(existsSync(join(dist, skydive))).toBe(false);
      expect(existsSync(join(dist, skydiveNotices))).toBe(false);
      expect(existsSync(join(dist, menu))).toBe(true);

      const release = join(root, "release");
      expect(() => stageHelpers(cold, release, full, output)).toThrow("SkydiveHost");
      expect(existsSync(join(release, "digest"))).toBe(false);
      copyFileSync(binary, join(cold, skydive));
      expect(() =>
        stageHelpers(cold, join(root, "release-no-notices"), full, output)
      ).toThrow("THIRD_PARTY_NOTICES");
      writeFileSync(join(cold, skydiveNotices), "");
      expect(() =>
        stageHelpers(cold, join(root, "release-empty-notices"), full, output)
      ).toThrow("THIRD_PARTY_NOTICES");
      writeFileSync(join(cold, skydiveNotices), "skydive notices\n");
      stageHelpers(cold, release, full, output);
      const installed = join(root, "installed");
      expect(() => installHelpers(release, installed, plain)).toThrow();
      installHelpers(release, installed, full);
      expect(statSync(join(installed, skydive)).mode & 0o111).toBeTruthy();
      expect(readFileSync(join(installed, skydiveNotices), "utf8")).toBe(
        "skydive notices\n"
      );
    } finally {
      vi.unstubAllEnvs();
    }
  },
  30000
);

it.skipIf(process.platform !== "darwin" || process.arch !== "arm64")(
  "restores ad-hoc apps from tar and rejects a broken signature even with a fresh digest",
  () => {
    const root = fixture();
    const binary = join(root, "binary");
    execFileSync("xcrun", ["clang", "-x", "c", "-", "-o", binary], {
      input: "int main(void){return 0;}",
    });
    const { cold, menu } = helperFixture(root, binary);
    copyFileSync(binary, join(cold, skydive));
    writeFileSync(join(cold, skydiveNotices), "skydive notices\n");
    const snapshot = { key: "key", includeSkydive: true };
    const output = join(root, "output");
    const stage = join(root, "stage");
    const restore = join(root, "restore");
    const tar = join(root, "bundle.tar");
    const dist = join(root, "dist");
    stageHelpers(cold, stage, snapshot, output);
    execFileSync("tar", ["-cf", tar, "-C", stage, "native", "digest"]);
    mkdirSync(restore);
    execFileSync("tar", ["-xf", tar, "-C", restore]);
    installHelpers(restore, dist, snapshot);
    expect(readFileSync(join(dist, skydiveNotices), "utf8")).toBe("skydive notices\n");
    execFileSync(join(dist, menu, "Contents/MacOS/CommaMenuBarHost"));
    const native = join(stage, "native");
    rmSync(join(native, menu, "Contents/_CodeSignature"), { recursive: true });
    writeFileSync(join(stage, "digest"), helperDigest(native, snapshot));
    const broken = join(root, "broken");
    expect(() => installHelpers(stage, broken, snapshot)).toThrow();
    expect(existsSync(broken)).toBe(false);
    stageHelpers(cold, join(root, "rebuilt"), snapshot, output);
    installHelpers(join(root, "rebuilt"), broken, snapshot);
    execFileSync(join(broken, "macos", "NotchHost"));
  },
  30000
);

it("reinstalls bundles after a resource change, missing output, or failed installation", () => {
  const root = fixture();
  const resource = join(root, "resource");
  const bundle = join(root, "Helper.app");
  mkdirSync(bundle);
  writeFileSync(resource, "first");
  const output = join(bundle, "resource");
  const cache = (identity = "dev") =>
    new NativeInstallCache(
      join(root, "receipt.json"),
      true,
      { source: snapshotPaths([resource]), identity },
      [bundle]
    );
  expect(cache().reuse()).toBe(false);
  writeFileSync(output, "first");
  cache().save();
  expect(cache().reuse()).toBe(true);

  writeFileSync(resource, "second");
  expect(cache().reuse()).toBe(false);
  // An interrupted installer cannot make the old bundle current.
  expect(cache().reuse()).toBe(false);
  writeFileSync(output, "second");
  cache().save();
  expect(cache().reuse()).toBe(true);
  rmSync(output);
  expect(cache().reuse()).toBe(false);
  writeFileSync(output, "second");
  cache().save();
  expect(cache("staging").reuse()).toBe(false);
});

it("caches and restores SkydiveHost THIRD_PARTY_NOTICES across incremental installs and overrides", async () => {
  const root = fixture();
  const appDir = join(root, "app");
  const repoRoot = resolve(import.meta.dirname, "../../../..");
  const fetchScript = resolve(repoRoot, "clients/scripts/fetch-skydive-release.mjs");
  const outDir = join(appDir, "dist/native/linux/x64");
  const outHost = join(outDir, "SkydiveHost");
  const outNotices = join(outDir, "THIRD_PARTY_NOTICES");

  const runReal = vi.fn(async (command: string, args: string[], cwd: string) => {
    execFileSync(command, args, { cwd, stdio: "pipe" });
  });

  // 1. Override with sibling THIRD_PARTY_NOTICES caches and restores both files.
  const overrideDir = join(root, "override-with-notices");
  mkdirSync(overrideDir, { recursive: true });
  const overrideHost = join(overrideDir, "SkydiveHost");
  const overrideNotices = join(overrideDir, "THIRD_PARTY_NOTICES");
  writeFileSync(overrideHost, "host-v1", { mode: 0o755 });
  writeFileSync(overrideNotices, "notices-v1");

  const baseOptions = {
    appDir,
    repoRoot,
    platform: "linux",
    arch: "x64",
    configuration: "release",
    incremental: true,
    required: true,
    fetchScript,
    say: () => {},
  };

  await fetchSkydiveHost({
    ...baseOptions,
    hostOverride: overrideHost,
    runScript: runReal,
  });
  expect(runReal).toHaveBeenCalledTimes(1);
  expect(readFileSync(outHost, "utf8")).toBe("host-v1");
  expect(readFileSync(outNotices, "utf8")).toBe("notices-v1");

  // Cache hit when both files are intact.
  await fetchSkydiveHost({
    ...baseOptions,
    hostOverride: overrideHost,
    runScript: runReal,
  });
  expect(runReal).toHaveBeenCalledTimes(1);

  // Removing THIRD_PARTY_NOTICES invalidates the cache and restores it.
  rmSync(outNotices);
  await fetchSkydiveHost({
    ...baseOptions,
    hostOverride: overrideHost,
    runScript: runReal,
  });
  expect(runReal).toHaveBeenCalledTimes(2);
  expect(readFileSync(outNotices, "utf8")).toBe("notices-v1");

  // Updating sibling THIRD_PARTY_NOTICES invalidates the cache.
  writeFileSync(overrideNotices, "notices-v2");
  await fetchSkydiveHost({
    ...baseOptions,
    hostOverride: overrideHost,
    runScript: runReal,
  });
  expect(runReal).toHaveBeenCalledTimes(3);
  expect(readFileSync(outNotices, "utf8")).toBe("notices-v2");

  // 2. Override without sibling THIRD_PARTY_NOTICES does not fail on missing notices.
  const bareDir = join(root, "override-bare");
  mkdirSync(bareDir, { recursive: true });
  const bareHost = join(bareDir, "SkydiveHost");
  writeFileSync(bareHost, "bare-host", { mode: 0o755 });
  rmSync(outDir, { recursive: true, force: true });
  await fetchSkydiveHost({
    ...baseOptions,
    hostOverride: bareHost,
    runScript: runReal,
  });
  expect(runReal).toHaveBeenCalledTimes(4);
  expect(readFileSync(outHost, "utf8")).toBe("bare-host");
  expect(existsSync(outNotices)).toBe(false);

  // 3. Non-override release path requires THIRD_PARTY_NOTICES and caches it.
  rmSync(outDir, { recursive: true, force: true });
  await expect(
    fetchSkydiveHost({
      ...baseOptions,
      runScript: async () => {
        mkdirSync(outDir, { recursive: true });
        writeFileSync(outHost, "release-host", { mode: 0o755 });
      },
    })
  ).rejects.toThrow("THIRD_PARTY_NOTICES");

  const runRelease = vi.fn(async () => {
    mkdirSync(outDir, { recursive: true });
    writeFileSync(outHost, "release-host", { mode: 0o755 });
    writeFileSync(outNotices, "release-notices");
  });
  await fetchSkydiveHost({
    ...baseOptions,
    runScript: runRelease,
  });
  expect(runRelease).toHaveBeenCalledTimes(1);
  await fetchSkydiveHost({
    ...baseOptions,
    runScript: runRelease,
  });
  expect(runRelease).toHaveBeenCalledTimes(1);
  rmSync(outNotices);
  await fetchSkydiveHost({
    ...baseOptions,
    runScript: runRelease,
  });
  expect(runRelease).toHaveBeenCalledTimes(2);
  expect(readFileSync(outNotices, "utf8")).toBe("release-notices");
});

describe.skipIf(process.platform !== "darwin")("native build integration", () => {
  it("builds Computer Use without touching its installed app, then packages existing outputs", () => {
    const root = fixture();
    const bin = join(root, "bin");
    const tools = join(root, "tools");
    const packageDir = join(root, "package");
    const resources = join(packageDir, "Sources/CommaComputerUseDaemon/Resources");
    const app = join(root, "Helper.app");
    for (const path of [bin, tools, resources, app])
      mkdirSync(path, { recursive: true });
    for (const name of [
      "ComputerUseHost_CommaComputerUseDaemon.bundle",
      "ComputerUseHost_CUShared.bundle",
    ]) {
      mkdirSync(join(bin, name));
      writeFileSync(join(bin, name, "resource.txt"), "fixture resource");
    }
    execFileSync(
      "xcrun",
      ["clang", "-x", "c", "-", "-o", join(bin, "CommaComputerUseDaemon")],
      { input: "int main() { return 0; }" }
    );
    writeFileSync(
      join(resources, "panel-logo.png"),
      Buffer.from(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aV1EAAAAASUVORK5CYII=",
        "base64"
      )
    );
    // Isolate dependency resolution, compilation and icon rendering. Packaging,
    // signing and the packaged executable use macOS tools.
    writeFileSync(join(tools, "git"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(join(tools, "sips"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(
      join(tools, "iconutil"),
      `#!/bin/sh
while [ $# -gt 0 ]; do [ "$1" = -o ] && : > "$2"; shift; done
`,
      { mode: 0o755 }
    );
    writeFileSync(
      join(tools, "swift"),
      `#!/bin/sh
case "$*" in
  *--show-bin-path*) printf '%s\\n' "$FIXTURE_BIN" ;;
  *) printf '%s\\n' "$*" >> "$FIXTURE_BUILD_LOG" ;;
esac
`,
      { mode: 0o755 }
    );
    const log = join(root, "build.log");
    const marker = join(app, "installed");
    writeFileSync(marker, "existing app");
    const script = resolve(
      import.meta.dirname,
      "../../../../systems/station/computer-use/scripts/package-computer-use-helper.sh"
    );
    const run = (mode: string) =>
      execFileSync(
        "bash",
        [
          script,
          "--package-path",
          packageDir,
          "--app-path",
          app,
          "--stop-running",
          mode,
        ],
        {
          env: {
            ...process.env,
            PATH: `${tools}:${process.env.PATH}`,
            FIXTURE_BIN: bin,
            FIXTURE_BUILD_LOG: log,
          },
          stdio: "pipe",
        }
      );
    run("--build-only");
    expect(readFileSync(marker, "utf8")).toBe("existing app");
    const builds = readFileSync(log, "utf8");
    expect(builds).toContain("build");
    run("--package-only");
    expect(readFileSync(log, "utf8")).toBe(builds);
    if (process.platform === "darwin")
      execFileSync("codesign", ["--verify", "--deep", "--strict", app]);
    execFileSync(join(app, "Contents/MacOS/CommaComputerUseDaemon"));
    expect(
      readFileSync(
        join(
          app,
          "Contents/Resources/ComputerUseHost_CommaComputerUseDaemon.bundle/resource.txt"
        ),
        "utf8"
      )
    ).toBe("fixture resource");
  }, 30_000);

  it("builds incrementally while the toolchain is unchanged, restores deleted outputs, and rebuilds a new configuration", () => {
    const root = fixture();
    const output = join(root, "dist/addon.node");
    // node-gyp's own Make files decide which objects to recompile. Under test
    // is the choice between an incremental build and a clean rebuild, and the
    // installed output. The node-gyp file only identifies the toolchain; an
    // in-process node-gyp writes what the real one would.
    const nodeGypPath = join(root, "node-gyp");
    writeFileSync(nodeGypPath, "node-gyp fixture");
    let log: string[] = [];
    const runNodeGyp = (args: string[], cwd: string) => {
      const [command, flag] = args;
      log.push(args.join(" "));
      const build = join(cwd, "build");
      if (command === "rebuild") rmSync(build, { recursive: true, force: true });
      if (command === "configure" || command === "rebuild") {
        mkdirSync(build, { recursive: true });
        writeFileSync(join(build, "config.gypi"), flag!);
      }
      if (command === "build" || command === "rebuild") {
        const configuration = join(build, flag === "--release" ? "Release" : "Debug");
        mkdirSync(configuration, { recursive: true });
        writeFileSync(
          join(configuration, "fixture.node"),
          readFileSync(join(cwd, "value"))
        );
      }
    };
    writeFileSync(join(root, "value"), "1");
    const options = {
      addonDir: root,
      output,
      targetName: "fixture",
      label: "Fixture addon",
      nodeGypPath,
      configuration: "debug" as const,
      incremental: true,
      // Headers from the running Node's install, so node-gyp does not fetch them.
      nodeDir: "/node",
      runNodeGyp,
    };
    const build = (overrides: { configuration?: "debug" | "release" } = {}) => {
      log = [];
      buildNativeAddon({ ...options, ...overrides });
      return log;
    };
    expect(build()).toEqual(["rebuild --debug --nodedir=/node"]);
    expect(readFileSync(output, "utf8")).toBe("1");
    const outputTime = statSync(output).mtimeMs;
    expect(build()).toEqual(["configure --debug --nodedir=/node", "build --debug"]);
    // An unchanged addon keeps its installed file.
    expect(statSync(output).mtimeMs).toBe(outputTime);

    writeFileSync(join(root, "value"), "2");
    expect(build()).toEqual(["configure --debug --nodedir=/node", "build --debug"]);
    expect(readFileSync(output, "utf8")).toBe("2");
    rmSync(output);
    expect(build()).toEqual(["configure --debug --nodedir=/node", "build --debug"]);
    expect(readFileSync(output, "utf8")).toBe("2");
    expect(build({ configuration: "release" })).toEqual([
      "rebuild --release --nodedir=/node",
    ]);
    expect(readFileSync(output, "utf8")).toBe("2");
  });

  it("reuses a signed release offline, repairs missing outputs, and detects local override changes", async () => {
    const root = fixture();
    const source = join(root, "source");
    mkdirSync(source);
    const binary = join(source, "opendropkit");
    const compile = (code: number) =>
      execFileSync("xcrun", ["clang", "-x", "c", "-", "-o", binary], {
        input: `int main() { return ${code}; }`,
      });
    compile(0);
    writeFileSync(join(source, "OpenDropKit-LICENSE"), "fixture license");
    const archive = join(root, "source.tar.gz");
    execFileSync("tar", ["-czf", archive, "-C", root, "source"]);
    const bytes = readFileSync(archive);
    const fetch = vi
      .fn<typeof globalThis.fetch>()
      .mockResolvedValue(new Response(new Uint8Array(bytes)));
    const options = {
      appDir: join(root, "app"),
      platform: "darwin",
      arch: process.arch,
      incremental: true,
      fetch,
      release: {
        tag: "fixture",
        archives: {
          [`darwin/${process.arch}`]: {
            archive: "source.tar.gz",
            sha256: createHash("sha256").update(bytes).digest("hex"),
          },
        },
      },
    };
    const installed = join(
      options.appDir,
      "dist/native/darwin",
      process.arch,
      "opendropkit"
    );
    await fetchOpenDropKit(options);
    const installedTime = statSync(installed).mtimeMs;
    fetch.mockRejectedValue(new Error("offline"));
    await fetchOpenDropKit(options);
    expect(statSync(installed).mtimeMs).toBe(installedTime);
    expect(fetch).toHaveBeenCalledTimes(1);
    rmSync(installed);
    await fetchOpenDropKit(options);
    execFileSync(installed);

    await fetchOpenDropKit({ ...options, binaryOverride: binary });
    const overrideTime = statSync(installed).mtimeMs;
    await fetchOpenDropKit({ ...options, binaryOverride: binary });
    expect(statSync(installed).mtimeMs).toBe(overrideTime);
    compile(7);
    await fetchOpenDropKit({ ...options, binaryOverride: binary });
    expect(() => execFileSync(installed)).toThrow();
    // Removing the override restores the pinned release from the archive cache.
    await fetchOpenDropKit(options);
    execFileSync(installed);
  }, 30_000);

  it("passes MicCaptureHost Swift unit tests", async () => {
    const root = fixture();
    const { code, output } = await new Promise<{ code: number | null; output: string }>(
      (resolveResult) => {
        execFile(
          "swift",
          [
            "test",
            "--manifest-cache",
            "local",
            "--disable-index-store",
            "--scratch-path",
            join(root, "swift-build"),
          ],
          {
            cwd: resolve(import.meta.dirname, "../native/macos/MicCaptureHost"),
            encoding: "utf8",
            maxBuffer: 10 * 1024 * 1024,
          },
          (error, stdout, stderr) => {
            const exitCode =
              error && typeof (error as { code?: unknown }).code === "number"
                ? (error as { code: number }).code
                : error
                  ? 1
                  : 0;
            resolveResult({
              code: exitCode,
              output: `${stdout ?? ""}
${stderr ?? ""}`,
            });
          }
        );
      }
    );
    expect(code, output).toBe(0);
    expect(output).toContain("Test run with");
  }, 180_000);

  it("compiles and passes macOS ScreenPointer hit-bounds regression test", () => {
    const root = fixture();
    const binary = join(root, "screen_pointer_bounds_test");
    const source = resolve(
      import.meta.dirname,
      "../native/macos/ScreenPointer/test/screen_pointer_bounds_test.cc"
    );
    execFileSync("xcrun", [
      "clang++",
      "-std=c++20",
      "-Wall",
      "-Werror",
      "-O2",
      "-DNDEBUG",
      "-framework",
      "CoreGraphics",
      source,
      "-o",
      binary,
    ]);
    expect(execFileSync(binary, { encoding: "utf8" })).toContain(
      "screen_pointer_bounds_test: PASS"
    );
  });
});

describeMenuBarHost();
