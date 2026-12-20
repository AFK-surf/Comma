import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  appendFileSync,
  cpSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { basename, dirname, isAbsolute, join, relative } from "node:path";

import {
  cableScannerAddonName,
  computerUseDistAppPath,
  computerUseProductName,
  fileApplicationsAddonName,
  fontFamiliesAddonName,
  keychainPasswordAddonName,
  macAppsHostDistPath,
  menuBarAppName,
  menuBarHostDistAppPath,
  micCaptureHostDistPath,
  nativeDistRoot,
  notificationAuthorizationAddonName,
  sleepGuardAddonName,
  notchHostDistPath,
  proactiveFileCardHostDistPath,
  quickChatHostDistPath,
  skydiveHostDistPath,
  skydiveRtcDistPath,
  sleepGuardDistPath,
} from "./native-paths";

function run(tool: string, ...args: string[]) {
  return execFileSync(tool, args, {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  }).trim();
}

const electron = "clients/apps/electron";
const station = "systems/station";
const commonInputs = [
  "package.json",
  "pnpm-lock.yaml",
  "pnpm-workspace.yaml",
  "clients/package.json",
  "clients/packages/config/src",
  "clients/packages/config/package.json",
  "clients/packages/chat-contract/generated/CommaChatWire.generated.swift",
  ...["scripts", "src/release-config.ts", "package.json"].map((p) => join(electron, p)),
  ...[
    "NotchHost",
    "NotchKit",
    "MacAppsHost",
    "MicCaptureHost",
    "QuickChatHost",
    "MenuBarHost",
    "ProactiveFileCardHost",
    "SleepGuard",
  ].map((p) => join(electron, "native/macos", p)),
  ...[
    "vendor/serve-sim",
    "computer-use/native/macos",
    "computer-use/scripts/package-computer-use-helper.sh",
    "computer-use/scripts/duo-hid.entitlements",
  ].map((p) => join(station, p)),
];

const skydiveInputs = [
  join(electron, "native/skydive-rtc"),
  "clients/pion/pion.toml",
  "clients/pion/pion.lock",
  "clients/pion/packages/comma_skydive",
  "clients/pion/packages/comma_skydive_host",
  "clients/pion/packages/comma_tls",
];

export function helperInputs(includeSkydive: boolean) {
  return includeSkydive ? [...commonInputs, ...skydiveInputs] : commonInputs;
}

function toolchain(pionc: string | undefined) {
  return [
    ...(pionc ? [run("rustc", "-vV"), run("cargo", "--version")] : []),
    run("sw_vers", "-buildVersion"),
    run("xcode-select", "-p"),
    run("xcodebuild", "-version"),
    run("swift", "--version"),
    run("swift", "package", "--version"),
    run("xcrun", "clang", "--version"),
    ...["macosx", "iphonesimulator"].flatMap((sdk) =>
      ["path", "version", "build-version"].map((field) =>
        run("xcrun", "--sdk", sdk, "--show-sdk-" + field)
      )
    ),
  ];
}

// Hash the files the compiler reads, including generated Swift and file modes.
// Ignore build products only at package roots, never inside a source tree.
export function helperKey(
  repo: string,
  pionc: string | undefined,
  tools = toolchain(pionc)
) {
  const includeSkydive = pionc !== undefined;
  const inputs = helperInputs(includeSkydive);
  const hash = createHash("sha256");
  const entries = new Map<string, string>();
  const environment = [
    "NODE_ENV",
    "COMMA_BUILD_FLAVOR",
    ...(includeSkydive
      ? ["COMMA_REQUIRE_SKYDIVE_HOST", "PION_SHA", "RUSTFLAGS", "RUSTUP_TOOLCHAIN"]
      : []),
    "COMMA_TARGET_ARCH",
    "COMMA_TARGET_PLATFORM",
    "COMMA_MACOS_DEV_SIGN_IDENTITY",
    "SDKROOT",
    "DEVELOPER_DIR",
    "TOOLCHAINS",
    "MACOSX_DEPLOYMENT_TARGET",
    "CC",
    "CXX",
    "AR",
    "CFLAGS",
    "CXXFLAGS",
    "CPPFLAGS",
    "LDFLAGS",
    "SWIFTFLAGS",
    "SWIFT_EXEC",
    "PATH",
    "XCODE_XCCONFIG_FILE",
    "COMMA_NATIVE_BUILD_JOBS",
    "npm_config_user_agent",
  ];
  hash.update(
    JSON.stringify([
      repo,
      process.platform,
      process.arch,
      process.version,
      process.versions.modules,
      tools,
    ])
  );
  entries.set("includeSkydive", String(includeSkydive));
  if (pionc) {
    // An explicit or PATH compiler can change independently of the CI pin.
    entries.set(
      "pionc",
      createHash("sha256").update(readFileSync(pionc)).digest("hex")
    );
  }
  for (const name of environment) {
    entries.set("env:" + name, JSON.stringify(process.env[name] ?? null));
  }
  // Xcode creates this empty directory beside Package.resolved on first build.
  // If it contains configuration, include the directory and all its files.
  const swiftConfig = join(
    electron,
    "native/macos/MenuBarHost/Comma.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/configuration"
  );
  function add(path: string) {
    const file = join(repo, path);
    const stat = lstatSync(file);
    if (path === swiftConfig && stat.isDirectory() && readdirSync(file).length === 0)
      return;
    const digest = stat.isFile()
      ? createHash("sha256").update(readFileSync(file)).digest("hex")
      : "";
    entries.set(path, stat.mode + ":" + digest);
    if (!stat.isFile()) {
      assert(stat.isDirectory(), path);
      for (const name of readdirSync(file).toSorted()) {
        if (name === "node_modules" || name === "xcuserdata") continue;
        if (
          [".build", ".derived", "build", "target"].includes(name) &&
          (inputs.includes(path) ||
            path === "systems/station/computer-use/native/macos/ComputerUseHost")
        )
          continue;
        add(join(path, name));
      }
    }
  }
  for (const path of inputs) add(path);
  hash.update(JSON.stringify([...entries]));
  return { key: hash.digest("hex"), includeSkydive, entries };
}

export function assertUnchanged(
  before: ReturnType<typeof helperKey>,
  after: ReturnType<typeof helperKey>
) {
  if (before.key === after.key) return;
  const names = new Set([...before.entries.keys(), ...after.entries.keys()]);
  const changes = [...names].filter(
    (name) => before.entries.get(name) !== after.entries.get(name)
  );
  throw new Error(
    "Helper inputs changed during compilation: " + changes.slice(0, 10).join(", ")
  );
}

function executable(file: string) {
  const stat = lstatSync(file);
  assert(stat.isFile() && stat.mode & 0o111, file);
  assert.equal(run("lipo", "-archs", file), "arm64");
}

function signed(path: string) {
  run("codesign", "--verify", "--deep", "--strict", path);
  const info = spawnSync("codesign", ["-dv", path], { encoding: "utf8" });
  assert.equal(info.status, 0);
  assert.match(info.stderr, /^Signature=adhoc$/m);
}

function plist(path: string, name: string) {
  return run("plutil", "-extract", name, "raw", "-o", "-", path);
}

function verifyApp(path: string, binary: string, id: string) {
  assert(lstatSync(path).isDirectory());
  const info = join(path, "Contents/Info.plist");
  assert.equal(plist(info, "CFBundleIdentifier"), id);
  assert.equal(plist(info, "CFBundleExecutable"), binary);
  executable(join(path, "Contents/MacOS", binary));
  signed(path);
}

function distPath(path: string) {
  return relative(nativeDistRoot(electron), path);
}
const menu = distPath(menuBarHostDistAppPath(electron));
const computer = distPath(computerUseDistAppPath(electron, "darwin", "arm64"));
const skydiveHost = distPath(skydiveHostDistPath(electron, "darwin", "arm64"));
const skydiveRtc = distPath(skydiveRtcDistPath(electron, "darwin", "arm64"));
const programs = [
  notchHostDistPath,
  macAppsHostDistPath,
  proactiveFileCardHostDistPath,
  quickChatHostDistPath,
  micCaptureHostDistPath,
  sleepGuardDistPath,
].map((path) => distPath(path(electron)));
const macHelpers = [...programs, menu].map((path) => basename(path));
const skydiveFiles = [skydiveHost, skydiveRtc];
type Snapshot = Pick<ReturnType<typeof helperKey>, "key" | "includeSkydive">;

function verifyLayout(native: string, includeSkydive: boolean) {
  // Only these roots may enter the package. Check intermediate
  // directories too so the archive cannot add a station or an addon.
  function checkDirectory(path: string, names: string[]) {
    const dir = join(native, path);
    assert(lstatSync(dir).isDirectory());
    assert.deepEqual(readdirSync(dir).toSorted(), names.toSorted());
  }
  checkDirectory("", ["darwin", "macos"]);
  checkDirectory("macos", macHelpers);
  checkDirectory("darwin", ["arm64"]);
  checkDirectory("darwin/arm64", [
    "native",
    ...(includeSkydive ? skydiveFiles.map((path) => basename(path)) : []),
  ]);
  checkDirectory("darwin/arm64/native", ["macos"]);
  checkDirectory("darwin/arm64/native/macos", [basename(computer)]);
}

function verifyHelpers(native: string, { includeSkydive }: Snapshot) {
  for (const file of programs) executable(join(native, file));
  if (includeSkydive) {
    executable(join(native, skydiveHost));
    assert(lstatSync(join(native, skydiveRtc)).isFile(), skydiveRtc);
  }
  verifyApp(join(native, menu), menuBarAppName, "surf.comma.desktop.staging.side-chat");
  verifyApp(
    join(native, computer),
    computerUseProductName,
    "surf.comma.desktop.staging.computer-use"
  );
  const resources = join(native, computer, "Contents/Resources");
  for (const name of [
    "ComputerUseHost_CommaComputerUseDaemon.bundle",
    "ComputerUseHost_CUShared.bundle",
  ]) {
    assert(readdirSync(join(resources, name)).length, name);
  }
  assert(lstatSync(join(resources, "CommaComputerUse.icns")).size);
  const duo = join(resources, "comma-duo-hid");
  executable(duo);
  signed(duo);
  const entitlements = run("codesign", "-d", "--entitlements", ":-", duo);
  assert.deepEqual(
    JSON.parse(
      execFileSync("plutil", ["-convert", "json", "-o", "-", "-"], {
        input: entitlements,
        encoding: "utf8",
      })
    ),
    {
      "com.apple.security.cs.allow-dyld-environment-variables": true,
    }
  );
}

// Detect storage damage within the host's existing trust boundary. Include all
// descendants, not just the executable that launches each app.
export function helperDigest(native: string, { key, includeSkydive }: Snapshot) {
  verifyLayout(native, includeSkydive);
  const hash = createHash("sha256").update(key);
  const root = realpathSync(native);
  function visit(path: string) {
    const file = join(native, path);
    const stat = lstatSync(file);
    assert(!(stat.mode & 0o6000));
    hash.update(JSON.stringify([path, stat.mode]));
    if (stat.isDirectory()) {
      for (const name of readdirSync(file).toSorted()) visit(join(path, name));
    } else if (stat.isSymbolicLink()) {
      const target = readlinkSync(file);
      assert(!isAbsolute(target) && realpathSync(file).startsWith(root + "/"));
      hash.update(JSON.stringify(target));
    } else {
      assert(stat.isFile() && stat.nlink === 1);
      hash.update(createHash("sha256").update(readFileSync(file)).digest());
    }
  }
  visit("");
  return hash.digest("hex");
}

export function stageHelpers(
  dist: string,
  root: string,
  snapshot: Snapshot,
  output: string
) {
  const native = join(root, "native");
  // Node addons and their Bluetooth library are rebuilt on every hit.
  const addons = [
    cableScannerAddonName,
    fileApplicationsAddonName,
    fontFamiliesAddonName,
    keychainPasswordAddonName,
    notificationAuthorizationAddonName,
    sleepGuardAddonName,
    "comma-screen-pointer.node",
    "comma-device-bluetooth.node",
    "libCommaDeviceBluetooth.dylib",
  ];
  for (const entry of readdirSync(join(dist, "macos"), { withFileTypes: true })) {
    if (entry.isFile() && addons.includes(entry.name)) continue;
    assert(macHelpers.includes(entry.name), "Unknown macOS helper: " + entry.name);
  }
  const paths = [...programs, menu, computer];
  if (snapshot.includeSkydive) paths.push(...skydiveFiles);
  else {
    const files = readdirSync(join(dist, "darwin/arm64"));
    for (const path of skydiveFiles) assert(!files.includes(basename(path)), path);
  }
  for (const path of paths) {
    const dest = join(native, path);
    mkdirSync(dirname(dest), { recursive: true });
    cpSync(join(dist, path), dest, { recursive: true, verbatimSymlinks: true });
  }
  const digest = helperDigest(native, snapshot);
  verifyHelpers(native, snapshot);
  writeFileSync(join(root, "digest"), digest);
  appendFileSync(output, `helper-root=${root}\nhelper-key=${snapshot.key}\n`);
}

export function installHelpers(root: string, dist: string, snapshot: Snapshot) {
  const native = join(root, "native");
  const receipt = join(root, "digest");
  assert(lstatSync(receipt).isFile() && lstatSync(receipt).size === 64);
  assert.equal(helperDigest(native, snapshot), readFileSync(receipt, "utf8"));
  verifyHelpers(native, snapshot);
  renameSync(native, dist);
}

// The staging release (NODE_ENV=production) builds release helpers; they are kept apart from the debug build's.
export function snapshotFamily(env: NodeJS.ProcessEnv) {
  return env.NODE_ENV === "production"
    ? "electron-release-macos-helpers"
    : "electron-build-macos-helpers";
}

export function snapshotPolicy(env: NodeJS.ProcessEnv) {
  if (
    env.COMMA_HELPER_SNAPSHOT !== "true" ||
    env.COMMA_BUILD_FLAVOR !== "staging" ||
    (env.COMMA_MACOS_DEV_SIGN_IDENTITY ?? "-") !== "-" ||
    (env.COMMA_TARGET_PLATFORM ?? "darwin") !== "darwin" ||
    (env.COMMA_TARGET_ARCH ?? "arm64") !== "arm64" ||
    env.XCODE_XCCONFIG_FILE ||
    env.SWIFT_EXEC
  )
    return;
  return env.GITHUB_EVENT_NAME === "push" && env.GITHUB_REF === "refs/heads/main"
    ? "write"
    : "read";
}

export function restoreHelpers(repo: string, dist: string, pionc: string | undefined) {
  const policy = snapshotPolicy(process.env);
  if (!policy || process.platform !== "darwin" || process.arch !== "arm64") return;
  let root: string | undefined;
  try {
    const tools = toolchain(pionc);
    const before = helperKey(repo, pionc, tools);
    const { key } = before;
    mkdirSync(dirname(dist), { recursive: true });
    root = mkdtempSync(join(dirname(dist), "electron-helpers-"));
    const output = join(root, "output");
    execFileSync(
      "bash",
      [join(repo, ".github/actions/host-snapshot/host-snapshot.sh")],
      {
        stdio: "inherit",
        timeout: 120_000,
        env: {
          ...process.env,
          MODE: "restore",
          FAMILY: snapshotFamily(process.env),
          KEY: key,
          RESTORE_KEYS: "",
          PATHS: "native\ndigest",
          SNAPSHOT_ROOT: root,
          GITHUB_OUTPUT: output,
        },
      }
    );
    if (readFileSync(output, "utf8").includes("cache-hit=true")) {
      try {
        installHelpers(root, dist, before);
        console.log("Restored the macOS helpers.");
        return { hit: true };
      } catch (error) {
        console.warn("Rebuilding invalid macOS helpers", error);
      }
    }
    if (policy === "write")
      return {
        hit: false,
        stage() {
          try {
            assertUnchanged(before, helperKey(repo, pionc, tools));
            const dir = mkdtempSync(
              join(process.env.RUNNER_TEMP!, "electron-helpers-")
            );
            stageHelpers(dist, dir, before, process.env.GITHUB_OUTPUT!);
          } catch (error) {
            console.warn("Could not stage macOS helpers", error);
          }
        },
      };
  } catch (error) {
    console.warn("Could not restore macOS helpers", error);
  } finally {
    if (root) {
      try {
        rmSync(root, { recursive: true, force: true });
      } catch {
        console.warn("Could not remove helper staging directory");
      }
    }
  }
}
