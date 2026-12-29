import { test } from "node:test";
import assert from "node:assert/strict";
import {
  statSync,
  renameSync,
  symlinkSync,
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  readFileSync,
  rmSync,
  existsSync,
  readdirSync,
  utimesSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync } from "node:child_process";

const selector = fileURLToPath(new URL("../.github/actions/setup-macos-cache/select-cache.sh", import.meta.url));
const installer = fileURLToPath(new URL("../.github/actions/setup-macos-cache/install-node-modules.sh", import.meta.url));

test("Mac PRs can read main installs across host slots without publishing or pruning", (t) => {
  const root = mkdtempSync(join(tmpdir(), "comma slots-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const shared = join(root, "shared cache");
  mkdirSync(shared);
  writeFileSync(
    join(root, "pnpm"),
    `#!/bin/sh
set -eu
if [ "$1" = install ]; then
  if [ -f node_modules/source ]; then cat node_modules/source; else echo cold; fi
  mkdir -p node_modules
  echo "\${COMMA_NODE_MODULES_SCOPE:-full}" > node_modules/source
else
  printf 'prepare '
  cat node_modules/source
fi >> calls
`,
    { mode: 0o755 },
  );
  const guest = (runner, event, slot = "") => {
    const home = mkdtempSync(join(root, "home-"));
    const env = {
      ...process.env,
      PATH: `${root}:${process.env.PATH}`,
      HOME: home,
      GITHUB_ENV: join(home, "env"),
      GITHUB_EVENT_NAME: event,
      GITHUB_REF: "refs/heads/main",
      RUNNER_NAME: runner,
      RUNNER_OS: "macOS",
      RUNNER_TOOL_CACHE: join(home, "tools"),
      SYNCH_CACHE_SHARED_DIRECTORY: shared,
      SYNCH_CACHE_SLOT: slot,
      COMMA_ELECTRON_PREFETCH: "0",
      COMMA_NODE_MODULES_SNAPSHOTS: "1",
    };
    writeFileSync(env.GITHUB_ENV, "");
    execFileSync("bash", [selector, shared], { env });
    const cache = readFileSync(env.GITHUB_ENV, "utf8").match(/^COMMA_NODE_MODULES_CACHE=(.+)$/m)?.[1];
    const run = (scope, lock = "a", override = cache) => {
      const repo = mkdtempSync(join(root, "guest-"));
      execFileSync("git", ["init", "-q", repo]);
      writeFileSync(join(repo, "pnpm-lock.yaml"), lock);
      execFileSync("bash", [installer], {
        cwd: repo,
        env: { ...env, COMMA_NODE_MODULES_CACHE: override, COMMA_NODE_MODULES_SCOPE: scope },
      });
      return readFileSync(join(repo, "calls"), "utf8").trim();
    };
    return { cache, run };
  };
  const main = guest("tokyo 1", "push");
  const pr = guest("tokyo 1", "pull_request");
  const peer = guest("tokyo 2", "pull_request_target");
  assert.equal(main.run("e2e"), "cold");
  assert.equal(main.run("core"), "cold\nprepare core");
  assert.equal(main.run(""), "cold");
  const stale = join(main.cache, "stale.tar");
  writeFileSync(stale, "");
  const state = () => readdirSync(main.cache, { recursive: true }).sort().map((path) => {
    const { mtimeMs, size } = statSync(join(main.cache, path));
    return [path, mtimeMs, size];
  });
  for (const [path] of state()) utimesSync(join(main.cache, path), 1, 1);
  const before = state();
  assert.equal(pr.run(""), "prepare full");
  assert.equal(peer.run("e2e"), "prepare e2e");
  assert.equal(peer.run("core"), "prepare core");
  assert.equal(peer.run("core", "b"), "core\nprepare core");
  assert.equal(peer.run("e2e", "b"), "full");
  assert.equal(peer.run("", "b"), "full");
  assert.equal(pr.run("", "b", main.cache), "cold");
  assert.equal(guest("tokyo 2", "pull_request", "tokyo 1-trusted").cache, undefined);
  assert.equal(guest("tokyo 2", "workflow_dispatch").run(""), "cold");
  assert.equal(guest("tokyo 2", "pull_request", "isolated").run(""), "cold");
  assert.equal(guest("other 1", "pull_request").run(""), "cold");
  assert.deepEqual(state(), before);

  // A missing filtered tree falls back to the exact full tree. Links in
  // the borrowed slot must not redirect a lookup into another directory.
  rmSync(join(main.cache, "e2e"), { recursive: true });
  assert.equal(peer.run("e2e"), "prepare full");
  const full = join(main.cache, "main");
  const archive = join(full, readdirSync(full)[0]);
  const saved = join(root, "copy.tar");
  renameSync(archive, saved);
  symlinkSync(saved, archive);
  assert.equal(peer.run(""), "cold");
  rmSync(archive);
  renameSync(saved, archive);
  renameSync(full, join(pr.cache, "main"));
  symlinkSync(join(pr.cache, "main"), full);
  assert.equal(peer.run(""), "cold");

  // A valid archive in the plain slot must not satisfy a trusted guest.
  rmSync(full);
  for (const event of ["workflow_dispatch", "push"]) {
    const trusted = guest("tokyo 1", event);
    assert.equal(trusted.run("", "a", pr.cache), "cold");
    assert.equal(trusted.run(""), "cold");
  }
});

test("a guest restores main's install and installs only what its lockfile changes", () => {
  const root = mkdtempSync(join(tmpdir(), "comma modules-"));
  try {
    const cache = join(root, "shared", "comma-node-modules");
    // pnpm stand-in: an install records "installed", or "updated" over a tree
    // restored from another lockfile; a restored tree of the same lockfile
    // only runs prepare, which records whether the dependencies were there.
    const bin = join(root, "bin");
    mkdirSync(bin);
    writeFileSync(
      join(bin, "pnpm"),
      [
        "#!/usr/bin/env bash",
        'if [[ "$1" == run ]]; then',
        '  if [[ -f node_modules/dep/index.js ]]; then echo reused >> "$INSTALL_LOG"; else echo missing >> "$INSTALL_LOG"; fi',
        "  exit 0",
        "fi",
        'if [[ -f node_modules/dep/index.js ]]; then echo updated >> "$INSTALL_LOG"; else echo installed >> "$INSTALL_LOG"; fi',
        "mkdir -p node_modules/dep packages/app/node_modules",
        "echo dependency > node_modules/dep/index.js",
        "ln -sfn ../../../node_modules/dep packages/app/node_modules/dep",
        "",
      ].join("\n"),
      { mode: 0o755 },
    );
    const install = (guest, lockfile, extraEnv = {}) => {
      const repo = join(root, guest);
      mkdirSync(join(repo, "clients"), { recursive: true });
      writeFileSync(join(repo, "pnpm-lock.yaml"), lockfile);
      execFileSync("git", ["init", "-q", repo]);
      const log = join(root, `${guest}.log`);
      execFileSync("bash", [installer], {
        cwd: repo,
        env: {
          ...process.env,
          PATH: `${bin}:${process.env.PATH}`,
          COMMA_NODE_MODULES_CACHE: cache,
          RUNNER_OS: "macOS",
          SYNCH_CACHE_SHARED_DIRECTORY: join(root, "isolated shared"),
          INSTALL_LOG: log,
          ...extraEnv,
        },
      });
      return { repo, result: readFileSync(log, "utf8").trim() };
    };
    const main = { GITHUB_EVENT_NAME: "push", GITHUB_REF: "refs/heads/main" };
    const branch = {
      GITHUB_EVENT_NAME: "pull_request",
      GITHUB_REF: "refs/pull/1/merge",
    };
    const snapshots = () =>
      readdirSync(join(cache, "main")).filter((name) => name.endsWith(".tar"));
    // Only main keeps its install.
    assert.equal(install("guest1", "lock: 1", main).result, "installed");
    assert.equal(snapshots().length, 1);
    const archive = join(cache, "main", snapshots()[0]);
    const legacy = join(root, "legacy");
    mkdirSync(legacy);
    execFileSync("tar", ["-xf", archive, "-C", legacy]);
    assert.equal(readFileSync(join(legacy, "node_modules/dep/index.js"), "utf8"), "dependency\n");
    execFileSync("tar", ["-cf", archive, "-C", legacy, "node_modules", "packages"]);
    const second = install("guest2", "lock: 1", branch);
    assert.equal(second.result, "reused");
    assert.equal(
      readFileSync(
        join(second.repo, "packages", "app", "node_modules", "dep", "index.js"),
        "utf8",
      ).trim(),
      "dependency",
    );
    // A branch on another lockfile starts from main's install and keeps none.
    assert.equal(install("guest3", "lock: 2", branch).result, "updated");
    assert.equal(snapshots().length, 1);
    // Main keeps its two newest installs.
    const [lock1] = snapshots();
    assert.equal(install("guest4", "lock: 2", main).result, "updated");
    assert.equal(snapshots().length, 2);
    const hourAgo = new Date(statSync(join(cache, "main", lock1)).mtimeMs - 3_600_000);
    utimesSync(join(cache, "main", lock1), hourAgo, hourAgo);
    assert.equal(install("guest5", "lock: 3", main).result, "updated");
    assert.deepEqual(snapshots().includes(lock1), false);
    assert.equal(snapshots().length, 2);
    // Archives of the earlier layout stay while a branch on the earlier
    // script still touches them, and go after three unused days.
    const fresh = join(cache, "fresh.tar");
    const stale = join(cache, "stale.tar");
    writeFileSync(fresh, "");
    writeFileSync(stale, "");
    const longAgo = new Date("2020-01-01T00:00:00Z");
    utimesSync(stale, longAgo, longAgo);
    install("guest6", "lock: 3", branch);
    assert.equal(existsSync(fresh), true);
    assert.equal(existsSync(stale), false);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("Computer Use runs native checks without installing E2E dependencies", (t) => {
  const workflow = fileURLToPath(
    new URL("../.github/workflows/client-checks.yml", import.meta.url),
  );
  const step = execFileSync("ruby", [
    "-ryaml",
    "-e",
    `steps = YAML.safe_load(File.read(ARGV.first), aliases: true).fetch("jobs").fetch("computer-use").fetch("steps")
     print steps.find { |s| s["id"] == "native-checks" }.fetch("run")`,
    workflow,
  ]);
  const runChecks = (extraEnv, seed) => {
    const root = mkdtempSync(join(tmpdir(), "computer-use-"));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    const stub = (path, body = "exit 0") => {
      mkdirSync(join(root, path, ".."), { recursive: true });
      writeFileSync(join(root, path), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
    };
    stub("bin/swift", 'echo "$*" >> "$RUNNER_TEMP/swift.log"');
    stub("bin/python3", 'echo "$*" >> "$RUNNER_TEMP/python.log"');
    stub(".github/actions/host-snapshot/computer-use.sh");
    stub(
      "systems/station/computer-use/scripts/package-computer-use-helper.sh",
      'echo "$*" > "$RUNNER_TEMP/package.log"',
    );
    stub(
      ".github/actions/setup-macos-cache/install-node-modules.sh",
      'echo "$COMMA_NODE_MODULES_SCOPE $*" > "$RUNNER_TEMP/install.log"',
    );
    mkdirSync(join(root, "clients"));
    seed?.(root);
    execFileSync("bash", ["-e", "-o", "pipefail"], {
      cwd: join(root, "clients"),
      input: step,
      env: {
        PATH: join(root, "bin") + ":" + process.env.PATH,
        RUNNER_TEMP: root,
        ...extraEnv,
      },
    });
    return {
      installed: existsSync(join(root, "install.log")),
      packageArgs: readFileSync(join(root, "package.log"), "utf8"),
      swiftCalls: existsSync(join(root, "swift.log"))
        ? readFileSync(join(root, "swift.log"), "utf8")
        : "",
      pythonCalls: existsSync(join(root, "python.log"))
        ? readFileSync(join(root, "python.log"), "utf8")
        : "",
    };
  };

  const miss = runChecks({
    CU_HELPER_CACHE_HIT: "false",
    CU_MAC_APPS_CACHE_HIT: "false",
  });
  assert.equal(miss.installed, false);
  assert.doesNotMatch(miss.packageArgs, /--package-only/);
  assert.match(miss.swiftCalls, /build .*--build-tests/);
  assert.doesNotMatch(miss.swiftCalls, /--skip-build/);

  const hit = runChecks(
    { CU_HELPER_CACHE_HIT: "true", CU_MAC_APPS_CACHE_HIT: "true" },
    (root) => {
      const cuBin = join(
        root,
        "systems/station/computer-use/native/macos/ComputerUseHost/.build/arm64-apple-macosx/debug",
      );
      mkdirSync(join(cuBin, "ComputerUseHost_CommaComputerUseDaemon.bundle"), {
        recursive: true,
      });
      mkdirSync(join(cuBin, "ComputerUseHost_CUShared.bundle"), {
        recursive: true,
      });
      mkdirSync(join(cuBin, "CUTests.xctest/Contents/MacOS"), {
        recursive: true,
      });
      writeFileSync(join(cuBin, "CommaComputerUseDaemon"), "", { mode: 0o755 });
      writeFileSync(join(cuBin, "CUTests.xctest/Contents/MacOS/CUTests"), "", {
        mode: 0o755,
      });
      const maBin = join(
        root,
        "clients/apps/electron/native/macos/MacAppsHost/.build/arm64-apple-macosx/debug",
      );
      mkdirSync(join(maBin, "MacAppsTests.xctest/Contents/MacOS"), {
        recursive: true,
      });
      writeFileSync(
        join(maBin, "MacAppsTests.xctest/Contents/MacOS/MacAppsTests"),
        "",
        { mode: 0o755 },
      );
    },
  );
  assert.equal(hit.installed, false);
  assert.match(hit.packageArgs, /--package-only/);
  assert.match(hit.packageArgs, /--bin-dir/);
  assert.equal(hit.swiftCalls, "");
  assert.doesNotMatch(hit.swiftCalls, /build .*--build-tests/);
  const diagnoseCalls = hit.pythonCalls
    .trim()
    .split("\n")
    .filter((line) => line.includes("diagnose-native-test.py"));
  assert.equal(diagnoseCalls.length, 2);
  assert.equal(
    diagnoseCalls.every((line) => line.includes("--skip-build")),
    true,
  );
});

test("E2E restores only exact filtered trees and updates only full installs", (t) => {
  const root = mkdtempSync(join(tmpdir(), "comma e2e-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const cache = join(root, "cache");
  const rules = join(root, "e2e-node-modules.sh");
  const script = join(root, "install-node-modules.sh");
  writeFileSync(script, readFileSync(installer));
  writeFileSync(
    rules,
    readFileSync(join(installer, "..", "e2e-node-modules.sh")),
  );
  writeFileSync(join(root, "electron-prefetch.sh"), 'echo electron >> "$LOG"');
  writeFileSync(join(root, "synch-snapshot.sh"), 'echo "$1 $2 $3" >> "$LOG"');
  const kept = [
    "node_modules/pkg/index.js",
    "clients/node_modules/local/with space.js",
    "node_modules/@electron-forge/plugin-vite/index.d.ts",
    "node_modules/@recappi/sdk/sdk.map",
    "node_modules/@neon-rs/load/index.d.mts",
    "node_modules/velopack/lib/index.map",
    "clients/apps/admin/node_modules/dep/index.js",
    "systems/station/node_modules/dep/index.d.ts",
  ];
  const omitted = [
    "node_modules/pkg/index.d.ts",
    "node_modules/pkg/index.d.mts",
    "clients/node_modules/local/bundle.map",
    "website/node_modules/dep/index.js",
    "systems/other/node_modules/dep/index.js",
    "observability/grafana/node_modules/dep/index.js",
    "resources/tool/node_modules/dep/index.js",
    "clients/apps/bft/node_modules/dep/index.js",
    ...[
      "@effect/tsgo-darwin-arm64",
      "@typescript",
      "workerd",
      "@cloudflare",
      "wrangler",
      "miniflare",
      "likec4",
      "@likec4",
    ].map((name) => `node_modules/${name}/tool`),
  ];
  writeFileSync(
    join(root, "pnpm"),
    `#!/bin/sh
set -eu
cd "$(git rev-parse --show-toplevel)"
if [ "$1" = install ]; then
  if [ -f node_modules/pkg/index.js ]; then
    test -f node_modules/pkg/index.d.ts
    echo update >> "$LOG"
  else
    echo install >> "$LOG"
  fi
  for path in ${[...kept, ...omitted].map((path) => `"${path}"`).join(" ")}; do
    mkdir -p "$(dirname "$path")"
    echo ok > "$path"
  done
  ln -sfn pkg node_modules/alias
else
  test -f node_modules/alias/index.js
  echo prepare >> "$LOG"
fi
`,
    { mode: 0o755 },
  );
  const run = (lock, scope = "e2e", event = "push") => {
    const repo = mkdtempSync(join(root, "guest-"));
    execFileSync("git", ["init", "-q", repo]);
    writeFileSync(join(repo, "pnpm-lock.yaml"), lock);
    mkdirSync(join(repo, "clients"));
    const log = join(repo, "calls");
    execFileSync("bash", [script, "--ignore-scripts"], {
      cwd: join(repo, "clients"),
      stdio: "pipe",
      env: {
        ...process.env,
        PATH: `${root}:${process.env.PATH}`,
        LOG: log,
        GITHUB_EVENT_NAME: event,
        GITHUB_REF: "refs/heads/main",
        COMMA_NODE_MODULES_CACHE: cache,
        COMMA_NODE_MODULES_SCOPE: scope,
        COMMA_NODE_MODULES_SNAPSHOTS: "1",
      },
    });
    return { repo, calls: readFileSync(log, "utf8").trim().split("\n") };
  };
  const archives = (scope) => readdirSync(join(cache, scope));
  const cold = run("one");
  const [first] = archives("e2e");
  assert.ok(cold.calls.includes("install"));
  assert.ok(cold.calls.includes(`save node-modules-e2e ${first.slice(0, -4)}`));
  assert.deepEqual(archives("main"), []);
  const hit = run("one", "e2e", "pull_request");
  assert.deepEqual(hit.calls, ["prepare", "electron"]);
  for (const path of kept) assert.ok(existsSync(join(hit.repo, path)), path);
  for (const path of omitted)
    assert.ok(!existsSync(join(hit.repo, path)), path);

  // A failed write must leave the previous snapshot usable, even with a limit of one.
  const previous = readFileSync(join(cache, "e2e", first));
  const dd = join(root, "dd");
  writeFileSync(dd, '#!/bin/sh\ncat >/dev/null\nexit 1\n', { mode: 0o755 });
  const failed = run("two");
  assert.ok(!failed.calls.some((call) => call.startsWith("save ")));
  assert.deepEqual(archives("e2e"), [first]);
  assert.deepEqual(readFileSync(join(cache, "e2e", first)), previous);
  rmSync(dd);

  const miss = run("two", "e2e", "pull_request");
  assert.ok(miss.calls.includes("install"));
  assert.ok(!miss.calls.includes("newest node-modules-e2e -"));
  assert.deepEqual(archives("e2e"), [first]);
  run("two", "");
  const full = archives("main");
  const fromFull = run("two");
  assert.ok(fromFull.calls.includes("prepare"));
  assert.ok(!fromFull.calls.includes("install"));
  assert.ok(!archives("e2e").includes(first));
  assert.equal(archives("e2e").length, 1);
  const [second] = archives("e2e");
  writeFileSync(rules, readFileSync(rules, "utf8").replace("*.map", "*.other"));
  run("two");
  assert.ok(!archives("e2e").includes(second));
  assert.ok(
    existsSync(join(run("two").repo, "clients/node_modules/local/bundle.map")),
  );
  assert.ok(run("three").calls.includes("update"));
  assert.deepEqual(archives("main"), full);
});
