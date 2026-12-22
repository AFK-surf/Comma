import { test } from "node:test";
import assert from "node:assert/strict";
import {
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  readFileSync,
  rmSync,
  existsSync,
  realpathSync,
  readdirSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { execFileSync, spawn } from "node:child_process";

const selector = fileURLToPath(new URL("../.github/actions/setup-macos-cache/select-cache.sh", import.meta.url));
const installer = fileURLToPath(new URL("../.github/actions/setup-macos-cache/install-node-modules.sh", import.meta.url));

test("runner-native Go paths and Playwright downloads survive guest replacement", () => {
  const root = mkdtempSync(join(tmpdir(), "comma tools-"));
  try {
    const shared = join(root, "My Shared Files", "cache");
    mkdirSync(shared, { recursive: true });
    const select = (
      guest,
      slot = "tokyo / 1",
      os = "macOS",
      mount = shared,
      extra = {},
    ) => {
      const tools = join(root, guest, "_tool");
      // Each guest is a fresh VM with its own home.
      const home = join(root, guest, "home");
      mkdirSync(home, { recursive: true });
      const env = join(root, `${guest}.env`);
      writeFileSync(env, "");
      execFileSync("bash", [selector, mount], {
        env: {
          ...process.env,
          // An untrusted guest selects: no ambient event decides the slot.
          GITHUB_EVENT_NAME: "pull_request",
          HOME: home,
          RUNNER_OS: os,
          RUNNER_NAME: slot,
          RUNNER_TOOL_CACHE: tools,
          GITHUB_ENV: env,
          GITHUB_OUTPUT: join(root, `${guest}.output`),
          ...extra,
        },
      });
      const values = Object.fromEntries(
        readFileSync(env, "utf8")
          .trim()
          .split("\n")
          .filter(Boolean)
          .map((line) => {
            const index = line.indexOf("=");
            return [line.slice(0, index), line.slice(index + 1)];
          }),
      );
      return {
        tools,
        browsers: values.PLAYWRIGHT_BROWSERS_PATH,
        // The store path is the same on every runner; where it leads is the slot's.
        pnpmStore:
          values.npm_config_store_dir &&
          realpathSync(values.npm_config_store_dir),
      };
    };
    // Image tools must survive migration; unrelated tool families remain local.
    const original = join(root, "guest1", "_tool");
    mkdirSync(join(original, "go", "1.26.6", "arm64"), { recursive: true });
    writeFileSync(join(original, "go", "1.26.6", "arm64.complete"), "");
    writeFileSync(
      join(original, "go", "1.26.6", "arm64", "installed"),
      "image Go",
    );
    mkdirSync(join(original, "node"));
    writeFileSync(join(original, "node", "installed"), "image Node");
    const first = select("guest1");
    assert.equal(
      readFileSync(join(first.tools, "node", "installed"), "utf8"),
      "image Node",
    );
    assert.ok(
      realpathSync(join(first.tools, "go")).startsWith(realpathSync(shared)),
      "setup-go must reach shared storage through the runner-provided root",
    );
    const backup = readdirSync(first.tools).find((name) =>
      name.startsWith("comma-go-backup."),
    );
    assert.equal(
      readFileSync(
        join(first.tools, backup, "go", "1.26.6", "arm64", "installed"),
        "utf8",
      ),
      "image Go",
    );
    writeFileSync(join(first.browsers, "chromium-fixture"), "browser download");
    // setup-go's actual tool-cache root is supplied by the runner, not an output.
    mkdirSync(join(first.tools, "go", "1.27.0", "arm64"), { recursive: true });
    writeFileSync(join(first.tools, "go", "1.27.0", "arm64.complete"), "");
    const second = select("guest2");
    assert.ok(existsSync(join(second.tools, "go", "1.27.0", "arm64.complete")));
    assert.equal(
      readFileSync(
        join(second.tools, "go", "1.26.6", "arm64", "installed"),
        "utf8",
      ),
      "image Go",
    );
    assert.equal(
      readFileSync(join(second.browsers, "chromium-fixture"), "utf8"),
      "browser download",
    );
    assert.equal(
      realpathSync(join(second.tools, "go")),
      realpathSync(join(first.tools, "go")),
    );
    assert.ok(existsSync(first.pnpmStore));
    assert.equal(second.pnpmStore, first.pnpmStore);
    assert.deepEqual(select("guest2"), second); // repeated setup is safe
    const other = select("guest3", "tokyo / 2");
    assert.equal(
      existsSync(join(other.tools, "go", "1.27.0", "arm64.complete")),
      false,
    );
    assert.equal(existsSync(join(other.browsers, "chromium-fixture")), false);
    assert.notEqual(other.pnpmStore, first.pnpmStore);
    const linux = select("linux", "tokyo", "Linux");
    assert.equal(existsSync(linux.tools), false);
    assert.equal(linux.browsers, undefined);
    assert.equal(linux.pnpmStore, undefined);
    // ARC pods on one node share the slot their runner image names, whatever
    // their single-use runner names.
    const pod = (guest, name) =>
      select(guest, name, "Linux", shared, { SYNCH_CACHE_SLOT: "ci-linux09" });
    const pod1 = pod("pod1", "pvg-linux-arm64-a");
    writeFileSync(join(pod1.browsers, "chromium-linux"), "browser download");
    const pod2 = pod("pod2", "pvg-linux-arm64-b");
    assert.equal(pod2.pnpmStore, pod1.pnpmStore);
    assert.equal(
      readFileSync(join(pod2.browsers, "chromium-linux"), "utf8"),
      "browser download",
    );
    assert.notEqual(pod1.pnpmStore, first.pnpmStore);
    const absent = select(
      "absent",
      "tokyo",
      "macOS",
      join(root, "absent-mount"),
    );
    assert.equal(existsSync(absent.tools), false);
    assert.equal(absent.browsers, undefined);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a trusted run keeps its own slot apart from pull_request guests", () => {
  const root = mkdtempSync(join(tmpdir(), "comma slot-"));
  try {
    const shared = join(root, "My Shared Files", "cache");
    mkdirSync(shared, { recursive: true });
    const select = (guest, event) => {
      const tools = join(root, guest, "_tool");
      const home = join(root, guest, "home");
      mkdirSync(home, { recursive: true });
      const env = join(root, `${guest}.env`);
      writeFileSync(env, "");
      execFileSync("bash", [selector, shared], {
        env: {
          ...process.env,
          HOME: home,
          RUNNER_OS: "macOS",
          RUNNER_NAME: "tokyo 1",
          RUNNER_TOOL_CACHE: tools,
          GITHUB_ENV: env,
          GITHUB_OUTPUT: join(root, `${guest}.output`),
          // The empty event stands for unset: an ambient pull_request (the
          // CI job's own event) never decides the slot for a local script.
          GITHUB_EVENT_NAME: event || "",
        },
      });
      const values = Object.fromEntries(
        readFileSync(env, "utf8")
          .trim()
          .split("\n")
          .filter(Boolean)
          .map((line) => {
            const index = line.indexOf("=");
            return [line.slice(0, index), line.slice(index + 1)];
          }),
      );
      const store = realpathSync(values.npm_config_store_dir);
      assert.equal(
        realpathSync(values.COREPACK_HOME),
        join(store, "..", "corepack"),
      );
      return store;
    };
    // The untrusted pull_request guests of one host share the plain slot;
    // a trusted run restores nothing they wrote there.
    const untrusted = select("guest-pr", "pull_request");
    assert.equal(select("guest-pr2", "pull_request_target"), untrusted);
    // A run with no event (a test, a local script) keeps the plain slot too.
    assert.equal(select("guest-none", ""), untrusted);
    const trusted = select("guest-push", "push");
    assert.notEqual(trusted, untrusted);
    assert.ok(trusted.startsWith(realpathSync(shared)));
    assert.ok(
      Buffer.from("tokyo 1-trusted").toString("hex").length > 0 &&
        trusted.includes(Buffer.from("tokyo 1-trusted").toString("hex")),
      "the trusted slot names the run's trust",
    );
    // An explicit slot (a signing job) is its own, whatever the event.
    mkdirSync(join(root, "guest-sign", "home"), { recursive: true });
    execFileSync("bash", [selector, shared], {
      env: {
        ...process.env,
        HOME: join(root, "guest-sign", "home"),
        RUNNER_OS: "macOS",
        RUNNER_NAME: "tokyo 1",
        SYNCH_CACHE_SLOT: "tokyo 1-signing",
        RUNNER_TOOL_CACHE: join(root, "guest-sign", "_tool"),
        GITHUB_ENV: join(root, "guest-sign.env"),
        GITHUB_OUTPUT: join(root, "guest-sign.output"),
      },
    });
    const signingEnv = readFileSync(join(root, "guest-sign.env"), "utf8");
    assert.ok(
      signingEnv.includes(Buffer.from("tokyo 1-signing").toString("hex")),
      "an explicit slot wins over the derived one",
    );
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a fresh guest copies only the image Go versions shared storage lacks", () => {
  const root = mkdtempSync(join(tmpdir(), "comma go-"));
  try {
    const shared = join(root, "cache");
    mkdirSync(shared, { recursive: true });
    const guest = (name, versions) => {
      const tools = join(root, name, "_tool");
      for (const [version, content, complete] of versions) {
        mkdirSync(join(tools, "go", version, "arm64"), { recursive: true });
        writeFileSync(
          join(tools, "go", version, "arm64", "installed"),
          content,
        );
        if (complete) {
          writeFileSync(join(tools, "go", version, "arm64.complete"), "");
        }
      }
      const env = join(root, `${name}.env`);
      writeFileSync(env, "");
      mkdirSync(join(root, name, "home"), { recursive: true });
      execFileSync("bash", [selector, shared], {
        env: {
          ...process.env,
          // A fresh guest selects: no ambient event decides the slot.
          GITHUB_EVENT_NAME: "pull_request",
          // A fresh home: the selector links caches under $HOME.
          HOME: join(root, name, "home"),
          RUNNER_OS: "macOS",
          RUNNER_NAME: "pvg 1",
          RUNNER_TOOL_CACHE: tools,
          GITHUB_ENV: env,
        },
      });
      return (version) =>
        readFileSync(join(tools, "go", version, "arm64", "installed"), "utf8");
    };
    guest("guest1", [
      ["1.26.6", "first image", true],
      ["1.25.3", "unfinished", false],
    ]);
    // The next guest's image carries the same versions. One shared storage
    // already holds whole is left alone; one without its completion marker
    // there is copied again.
    const second = guest("guest2", [
      ["1.26.6", "second image", true],
      ["1.25.3", "second image", true],
    ]);
    assert.equal(second("1.26.6"), "first image");
    assert.equal(second("1.25.3"), "second image");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("mobile guests share only core installs and compile catalogs at the repository root", (t) => {
  const root = mkdtempSync(join(tmpdir(), "comma core-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const cache = join(root, "cache");
  const script = join(root, "install-node-modules.sh");
  writeFileSync(script, readFileSync(installer));
  writeFileSync(join(root, "electron-prefetch.sh"), 'echo electron >> "$LOG"');
  writeFileSync(join(root, "synch-snapshot.sh"), 'echo "$1 $2 $3" >> "$LOG"');
  writeFileSync(
    join(root, "pnpm"),
    `#!/bin/sh
set -eu
test -f pnpm-lock.yaml
echo "$*" >> "$LOG"
if [ -n "$COMMA_I18N_CACHE" ]; then echo "$COMMA_I18N_CACHE" >> "$LOG"; fi
if [ "$1" = install ]; then
  if [ -f node_modules/scope ]; then cat node_modules/scope >> "$LOG"; fi
  mkdir -p node_modules
  echo "$COMMA_NODE_MODULES_SCOPE" > node_modules/scope
else
  test "$(cat node_modules/scope)" = core
fi
`,
    { mode: 0o755 },
  );
  const run = (guest, lock, extra = {}) => {
    const repo = join(root, guest);
    mkdirSync(join(repo, "clients"), { recursive: true });
    execFileSync("git", ["init", "-q", repo]);
    writeFileSync(join(repo, "pnpm-lock.yaml"), lock);
    const log = join(repo, "calls");
    execFileSync("bash", [script], {
      cwd: extra.COMMA_NODE_MODULES_SCOPE === "" ? repo : join(repo, "clients"),
      stdio: "pipe",
      env: {
        ...process.env,
        PATH: `${root}:${process.env.PATH}`,
        LOG: log,
        GITHUB_EVENT_NAME: "push",
        GITHUB_REF: "refs/heads/main",
        COMMA_NODE_MODULES_CACHE: cache,
        COMMA_NODE_MODULES_SCOPE: "core",
        COMMA_I18N_CACHE: "",
        ...extra,
      },
    });
    return readFileSync(log, "utf8").trim().split("\n");
  };
  const install =
    "install --frozen-lockfile --prefer-offline --ignore-scripts --filter @comma/core... --config.node-linker=isolated --config.public-hoist-pattern=@inlang/plugin-*";
  const compile = "--filter @comma/i18n compile";
  const catalogs = join(root, "comma-i18n-core");
  const archives = (scope) => readdirSync(join(cache, scope)).sort();
  const full = run("full", "a", { COMMA_NODE_MODULES_SCOPE: "" });
  const [main] = archives("main");
  assert.ok(full.includes("install --frozen-lockfile --prefer-offline"));
  assert.ok(!full.includes(catalogs));
  assert.ok(full.includes(`save node-modules-main ${main.slice(0, -4)}`));

  const cold = run("mobile", "a");
  const [first] = archives("core");
  assert.notEqual(first, main);
  const key = first.slice(0, -4);
  assert.deepEqual(cold, [
    `restore node-modules-core ${key}`,
    "newest node-modules-core -",
    install,
    compile,
    catalogs,
    `save node-modules-core ${key}`,
  ]);
  const branch = { GITHUB_EVENT_NAME: "pull_request" };
  assert.deepEqual(run("hit", "a", branch), [compile, catalogs]);
  const custom = join(root, "custom");
  assert.deepEqual(run("override", "a", { ...branch, COMMA_I18N_CACHE: custom }), [
    compile,
    custom,
  ]);
  const delta = run("delta", "b");
  const second = archives("core").find((name) => name !== first);
  const next = second.slice(0, -4);
  assert.deepEqual(delta, [
    `restore node-modules-core ${next}`,
    install,
    "core",
    compile,
    catalogs,
    `save node-modules-core ${next}`,
  ]);
  assert.deepEqual(archives("main"), [main]);
  assert.deepEqual(run("hosted", "b", { COMMA_NODE_MODULES_CACHE: "" }), [install, compile]);
  assert.throws(
    () => run("unknown", "b", { COMMA_NODE_MODULES_SCOPE: "bogus" }),
    /Unknown COMMA_NODE_MODULES_SCOPE: bogus/,
  );
});

test("a runner without the host-shared cache installs from the store and prefetches Electron", () => {
  const root = mkdtempSync(join(tmpdir(), "comma cold modules-"));
  try {
    const repo = join(root, "repo");
    mkdirSync(join(repo, "clients"), { recursive: true });
    writeFileSync(join(repo, "pnpm-lock.yaml"), "lock: 1");
    // The installed Electron, whose zip the prefetch asks the release for.
    const electron = join(repo, "clients/apps/electron/node_modules/electron");
    mkdirSync(electron, { recursive: true });
    writeFileSync(
      join(electron, "package.json"),
      JSON.stringify({ version: "45.0.0" }),
    );
    writeFileSync(
      join(electron, "checksums.json"),
      JSON.stringify({ "electron-v45.0.0-darwin-arm64.zip": "0".repeat(64) }),
    );
    execFileSync("git", ["init", "-q", repo]);
    // pnpm records each call; the release request records the prefetch and
    // fails, so nothing is downloaded. A Mac runner without free sudo.
    const bin = join(root, "bin");
    mkdirSync(bin);
    const log = join(root, "calls.log");
    writeFileSync(join(bin, "pnpm"), '#!/bin/sh\necho "pnpm $*" >> "$CALLS"\n', {
      mode: 0o755,
    });
    writeFileSync(
      join(bin, "curl"),
      '#!/bin/sh\necho electron-prefetch >> "$CALLS"\nexit 1\n',
      { mode: 0o755 },
    );
    writeFileSync(
      join(bin, "uname"),
      '#!/bin/sh\ncase "$1" in -m) echo arm64;; *) echo Darwin;; esac\n',
      { mode: 0o755 },
    );
    writeFileSync(join(bin, "sudo"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
    const install = (restored, ...args) => {
      writeFileSync(log, "");
      execFileSync("bash", [installer, ...args], {
        cwd: join(repo, "clients"),
        env: {
          ...process.env,
          PATH: `${bin}:${process.env.PATH}`,
          COMMA_NODE_MODULES_CACHE: "",
          CI: "true",
          COMMA_NODE_MODULES_RESTORED: restored,
          COMMA_ELECTRON_PREFETCH: "1",
          electron_config_cache: join(root, "electron-cache"),
          CALLS: log,
        },
      });
      return readFileSync(log, "utf8").trim().split("\n");
    };
    // Without dependency build scripts, the workspace's prepare runs once.
    const fromStore = [
      "pnpm install --frozen-lockfile --prefer-offline --ignore-scripts",
      "pnpm run --if-present prepare",
      "electron-prefetch",
    ];
    assert.deepEqual(install("", "--ignore-scripts"), fromStore);
    // A restore without pnpm metadata still needs an install.
    assert.deepEqual(install("true", "--ignore-scripts"), fromStore);
    mkdirSync(join(repo, "node_modules"));
    writeFileSync(join(repo, "node_modules/.modules.yaml"), "layoutVersion: 5");
    assert.deepEqual(install("true", "--ignore-scripts"), [
      "pnpm run --if-present prepare",
      "electron-prefetch",
    ]);
    assert.deepEqual(install("false", "--ignore-scripts"), fromStore);
    // With dependency scripts, pnpm install runs prepare itself.
    assert.deepEqual(install("true"), [
      "pnpm install --frozen-lockfile --prefer-offline",
      "electron-prefetch",
    ]);

    const manifest = join(repo, "clients/package.json");
    mkdirSync(join(repo, "clients/scripts"));
    writeFileSync(
      join(repo, "clients/scripts/prepare.mjs"),
      'import { appendFileSync } from "node:fs"; appendFileSync(process.env.CALLS, "generated\\n");',
    );
    const prepare =
      "node scripts/prepare.mjs && (sh ../scripts/git-hooks/install.sh 2>/dev/null || true)";
    writeFileSync(manifest, JSON.stringify({ scripts: { prepare } }));
    assert.deepEqual(install("true", "--ignore-scripts"), [
      "generated",
      "electron-prefetch",
    ]);
    writeFileSync(manifest, JSON.stringify({ scripts: { prepare: prepare + " && echo extra" } }));
    assert.deepEqual(install("true", "--ignore-scripts"), [
      "pnpm run --if-present prepare",
      "electron-prefetch",
    ]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a guest takes the npm mirror its LAN names, or its synch gateway's host, when it answers", async () => {
  const root = mkdtempSync(join(tmpdir(), "comma mirror-"));
  // The mirror runs in its own process: the selector below blocks this one.
  const server = spawn(
    process.execPath,
    [
      "-e",
      'const s = require("http").createServer((q, r) => r.end(q.url === "/-/ping" ? "{}" : "")); s.listen(0, "127.0.0.1", () => console.log(s.address().port));',
    ],
    { stdio: ["ignore", "pipe", "inherit"] },
  );
  try {
    const port = await new Promise((resolve) =>
      server.stdout.once("data", (data) => resolve(String(data).trim())),
    );
    const registry = (setup) => {
      const shared = join(root, setup, "cache");
      mkdirSync(shared, { recursive: true });
      const home = join(root, setup, "home");
      mkdirSync(home, { recursive: true });
      const env = join(root, `${setup}.env`);
      writeFileSync(env, "");
      return {
        shared,
        home,
        env,
        read: () =>
          readFileSync(env, "utf8").match(/^npm_config_registry=(.*)$/m)?.[1],
      };
    };
    const run = ({ shared, home, env }) =>
      execFileSync("bash", [selector, shared], {
        env: {
          ...process.env,
          HOME: home,
          RUNNER_OS: "macOS",
          RUNNER_NAME: "tokyo 1",
          RUNNER_TOOL_CACHE: join(home, "_tool"),
          GITHUB_ENV: env,
          GITHUB_OUTPUT: `${env}.output`,
        },
        stdio: "pipe",
      });
    // A host outside the synch cluster names its mirror beside its caches.
    const named = registry("named");
    writeFileSync(
      join(named.shared, "npm-mirror"),
      `http://127.0.0.1:${port}/\n`,
    );
    run(named);
    assert.equal(named.read(), `http://127.0.0.1:${port}/`);
    // Otherwise the mirror is on the host of the synch gateway; it does not answer here.
    const gateway = registry("gateway");
    mkdirSync(join(gateway.shared, "synch"));
    writeFileSync(
      join(gateway.shared, "synch", "s3.env"),
      "SYNCH_S3_ENDPOINT=http://127.0.0.2:9000\n",
    );
    run(gateway);
    assert.equal(gateway.read(), undefined);
  } finally {
    server.kill();
    rmSync(root, { recursive: true, force: true });
  }
});

test("the E2E snapshot key tracks native inputs and the installed toolchain", (t) => {
  const cwd = mkdtempSync(join(tmpdir(), "native key-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const script = fileURLToPath(
    new URL("../.github/scripts/e2e-native-key.sh", import.meta.url),
  );
  const bin = join(cwd, "node_modules/.bin");
  mkdirSync(bin, { recursive: true });
  for (const tool of ["sw_vers", "xcodebuild", "xcrun", "node-gyp"]) {
    writeFileSync(join(bin, tool), '#!/bin/sh\necho "$0 $* v1"\n', {
      mode: 0o755,
    });
  }
  const key = (env = {}) =>
    execFileSync("bash", [script], {
      cwd,
      stdio: "pipe",
      encoding: "utf8",
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, ...env },
    }).trim();
  const stage = (path, value) => {
    mkdirSync(join(cwd, path, ".."), { recursive: true });
    writeFileSync(join(cwd, path), value);
    execFileSync("git", ["add", "--", path], { cwd });
  };
  execFileSync("git", ["init", "-q"], { cwd });
  stage("README.md", "first");
  assert.throws(() => key(), /No tracked macOS native inputs/);
  const inputs = [
    "clients/apps/electron/native/macos/MenuBarHost/main.swift",
    "clients/apps/electron/native/macos/FileApplications/binding.gyp",
    "clients/apps/electron/native/macos/FontFamilies/src/font_families.mm",
    "clients/packages/chat-contract/generated/CommaChatWire.generated.swift",
  ];
  for (const path of inputs) stage(path, "original");
  const original = key();
  assert.match(original, /^e2e-macos-native-v1-[a-f0-9]{16}$/);
  assert.equal(key(), original);
  stage("README.md", "second");
  assert.equal(key(), original);
  for (const path of inputs) {
    stage(path, "changed");
    assert.notEqual(key(), original, path);
    stage(path, "original");
  }
  assert.notEqual(key({ COMMA_BUILD_FLAVOR: "staging-fixture" }), original);
  writeFileSync(join(bin, "xcodebuild"), "#!/bin/sh\necho Xcode-2\n");
  const upgraded = key();
  assert.notEqual(upgraded, original);
  writeFileSync(join(bin, "node-gyp"), "#!/bin/sh\necho v2\n");
  assert.notEqual(key(), upgraded);
});
