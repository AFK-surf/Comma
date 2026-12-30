import { test } from "node:test";
import assert from "node:assert/strict";
import { execFile, spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const script = join(root, "systems/station/scripts/check-bundle.sh");
const keyScript = join(root, "systems/station/scripts/bundle-key.sh");
const nodeVersion = `v${readFileSync(join(root, "systems/station/.node-version"), "utf8").trim()}`;
const COMMIT = "0123456789abcdef0123456789abcdef01234567";

// A bundle as bundle.sh lays it out for `platform`, its Node a script that says `version`.
function bundle(platform, { version = nodeVersion } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "station-bundle-"));
  const win = platform === "win32-x64";
  const x = win ? ".exe" : "";
  const put = (path, body = "x\n", exec = false) => {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), body);
    if (exec) chmodSync(join(dir, path), 0o755);
  };
  const node = win ? "node/node.exe" : "node/bin/node";
  put(node, `#!/bin/sh\necho ${version}\n`, true);
  put(`mesh/target/release/comma-station${x}`, "x\n", true);
  put(`station/comma-runner${x}`, "x\n", true);
  put("bin/comma-station", "#!/bin/sh\n", true);
  if (win) {
    put("mesh/target/release/comma-station-w.exe", "x\n", true);
    put("station/comma-desktop-screen.exe", "x\n", true);
  }
  for (const f of ["station/main.js", "station/read/worker.js", "station/mesh.node", "station/scrcpy-server",
    "station/scrcpy-server.LICENSE", "station/package.json", "station/skills/one.md"]) put(f);
  put("VERSION", `${COMMIT}\n`);
  return { dir, node };
}

const check = (dir, platform, ...rest) => spawnSync("sh", [script, dir, platform, ...rest], { encoding: "utf8" });
const checkEnv = (dir, platform, env, ...rest) =>
  spawnSync("sh", [script, dir, platform, ...rest], { encoding: "utf8", env: { ...process.env, ...env } });

for (const platform of ["linux-x64", "darwin-arm64", "win32-x64"]) {
  test(`${platform}: a complete bundle passes, with and without the commit`, () => {
    const { dir } = bundle(platform);
    try {
      assert.equal(check(dir, platform).status, 0);
      const r = check(dir, platform, COMMIT);
      assert.equal(r.status, 0, r.stderr);
      assert.match(r.stdout, /complete/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
}

test("each file bundle.sh lays out is required", () => {
  for (const platform of ["linux-x64", "win32-x64"]) {
    const { dir, node } = bundle(platform);
    const x = platform === "win32-x64" ? ".exe" : "";
    const required = [node, `mesh/target/release/comma-station${x}`, `station/comma-runner${x}`, "bin/comma-station",
      "station/main.js", "station/read/worker.js", "station/mesh.node", "station/scrcpy-server",
      "station/scrcpy-server.LICENSE", "station/package.json", "VERSION",
      ...(x ? ["mesh/target/release/comma-station-w.exe", "station/comma-desktop-screen.exe"] : [])];
    try {
      for (const f of required) {
        const saved = readFileSync(join(dir, f));
        rmSync(join(dir, f));
        const r = check(dir, platform);
        assert.notEqual(r.status, 0, `${platform} passed without ${f}`);
        assert.match(r.stderr, new RegExp(`no ${f.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}`));
        writeFileSync(join(dir, f), saved);
        chmodSync(join(dir, f), 0o755);
        assert.equal(check(dir, platform).status, 0, `${platform} after restoring ${f}`);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
});

test("an empty file, empty skills, a program without its execute bit and a stale VERSION fail", () => {
  const { dir } = bundle("linux-x64");
  try {
    writeFileSync(join(dir, "station/main.js"), "");
    assert.match(check(dir, "linux-x64").stderr, /no station\/main\.js/);
    writeFileSync(join(dir, "station/main.js"), "x\n");

    rmSync(join(dir, "station/skills/one.md"));
    assert.match(check(dir, "linux-x64").stderr, /station\/skills is empty/);
    writeFileSync(join(dir, "station/skills/one.md"), "x\n");

    chmodSync(join(dir, "station/comma-runner"), 0o644);
    assert.match(check(dir, "linux-x64").stderr, /comma-runner is not executable/);
    chmodSync(join(dir, "station/comma-runner"), 0o755);

    const r = check(dir, "linux-x64", "fedcba9876543210fedcba9876543210fedcba98");
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /VERSION is 0123456789abcdef/);

    // As the workflow does on a cache hit: VERSION written as this commit's passes for it.
    writeFileSync(join(dir, "VERSION"), "fedcba9876543210fedcba9876543210fedcba98\n");
    assert.equal(check(dir, "linux-x64", "fedcba9876543210fedcba9876543210fedcba98").status, 0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("a Node that is not .node-version's fails", () => {
  const { dir } = bundle("darwin-arm64", { version: "v22.23.5" });
  try {
    const r = check(dir, "darwin-arm64");
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /node\/bin\/node --version is 'v22\.23\.5'/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("an unknown platform fails", () => {
  const { dir } = bundle("linux-x64");
  try {
    assert.notEqual(check(dir, "linux-riscv64").status, 0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("a Node that says the version but fails does not pass", () => {
  const { dir, node } = bundle("linux-x64");
  try {
    writeFileSync(join(dir, node), `#!/bin/sh\nprintf '%s\\r\\n' ${nodeVersion}\nexit 3\n`);
    const r = check(dir, "linux-x64");
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /--version is ''/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("a required file that is a link does not pass", () => {
  const { dir } = bundle("linux-x64");
  try {
    renameSync(join(dir, "station/main.js"), join(dir, "elsewhere.js"));
    symlinkSync(join(dir, "elsewhere.js"), join(dir, "station/main.js"));
    assert.match(check(dir, "linux-x64").stderr, /no station\/main\.js/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("win32-x64 optional QCC driver and Pion station checks enforce presence, non-emptiness, and version when required", () => {
  const { dir } = bundle("win32-x64");
  try {
    // Shared cache bundle without staging-only binaries still passes by default.
    assert.equal(check(dir, "win32-x64").status, 0);

    // Required QCC driver fails when absent, fails when empty, passes when non-empty.
    const missQcc = checkEnv(dir, "win32-x64", { COMMA_QCC_DRIVER_REQUIRED: "1" });
    assert.notEqual(missQcc.status, 0);
    assert.match(missQcc.stderr, /no station\/comma-qcc-driver\.exe/);
    writeFileSync(join(dir, "station/comma-qcc-driver.exe"), "");
    assert.notEqual(check(dir, "win32-x64").status, 0);
    writeFileSync(join(dir, "station/comma-qcc-driver.exe"), "MZ");
    assert.equal(checkEnv(dir, "win32-x64", { COMMA_QCC_DRIVER_REQUIRED: "1" }).status, 0);

    // Required Pion station fails when absent, fails when empty, passes when valid.
    const missPion = checkEnv(dir, "win32-x64", { COMMA_STATION_PION_REQUIRED: "1" });
    assert.notEqual(missPion.status, 0);
    assert.match(missPion.stderr, /no station\/comma-station-pion\.exe/);
    writeFileSync(join(dir, "station/comma-station-pion.exe"), "");
    assert.notEqual(check(dir, "win32-x64").status, 0);
    writeFileSync(join(dir, "station/comma-station-pion.exe"), "#!/bin/sh\necho bad-version\n");
    chmodSync(join(dir, "station/comma-station-pion.exe"), 0o755);
    assert.equal(checkEnv(dir, "win32-x64", { COMMA_STATION_PION_REQUIRED: "1", COMMA_STATION_PION_CHECK_VERSION: "0" }).status, 0);
    const badVer = checkEnv(dir, "win32-x64", { COMMA_STATION_PION_REQUIRED: "1", COMMA_STATION_PION_CHECK_VERSION: "1" });
    assert.notEqual(badVer.status, 0);
    assert.match(badVer.stderr, /comma-station-pion\.exe --version/);
    writeFileSync(join(dir, "station/comma-station-pion.exe"), "#!/bin/sh\necho 'comma-station-pion 0.1.0 roles:full commands:run'\n");
    chmodSync(join(dir, "station/comma-station-pion.exe"), 0o755);
    assert.equal(
      checkEnv(dir, "win32-x64", {
        COMMA_QCC_DRIVER_REQUIRED: "1",
        COMMA_STATION_PION_REQUIRED: "1",
        COMMA_STATION_PION_CHECK_VERSION: "1",
      }).status,
      0
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// ── bundle-key.sh ──

const git = (repo, ...args) => {
  const r = spawnSync("git", ["-C", repo, ...args], { encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  return r.stdout;
};
const key = (repo, platform = "linux-x64") => spawnSync("sh", [keyScript, platform, repo], { encoding: "utf8" });

// A repository with the inputs' shape: station sources and tests, Profiles, @comma/mesh, the lockfile.
function repo() {
  const dir = mkdtempSync(join(tmpdir(), "station-key-"));
  git(dir, "init", "-q");
  const files = {
    "systems/station/src/main.ts": "main\n",
    "systems/station/src/skills/a.md": "skill\n",
    "systems/station/src/skills/b.md": "skill b\n",
    "systems/station/src/x.test.ts": "t\n",
    "systems/station/src/x.spec.ts": "s\n",
    "systems/station/test/one.test.ts": "t\n",
    "systems/station/tests/two.ts": "t\n",
    "systems/profiles/src/lib.rs": "p\n",
    "clients/packages/mesh/src/index.ts": "m\n",
    "clients/packages/mesh/test/mesh.test.ts": "t\n",
    "pnpm-lock.yaml": "lock\n",
    ".gitattributes": "* text=auto\n",
    "README.md": "unrelated\n",
  };
  for (const [path, body] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), body);
  }
  mkdirSync(join(dir, "systems/station/bin"), { recursive: true });
  writeFileSync(join(dir, "systems/station/bin/comma-station"), "#!/bin/sh\n");
  chmodSync(join(dir, "systems/station/bin/comma-station"), 0o755);
  git(dir, "add", "-A");
  return dir;
}
const keyOf = (dir) => {
  const r = key(dir);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /^comma-station-bundle-v1-linux-x64-[0-9a-f]{64}\n$/);
  return r.stdout;
};

test("bundle-key.sh: the same tree, the same key; per platform", () => {
  const dir = repo();
  try {
    assert.equal(keyOf(dir), keyOf(dir));
    assert.match(key(dir, "win32-x64").stdout, /^comma-station-bundle-v1-win32-x64-/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("bundle-key.sh: a rename or an execute bit alone is another key", () => {
  const dir = repo();
  try {
    const before = keyOf(dir);
    git(dir, "mv", "systems/station/src/skills/a.md", "systems/station/src/skills/aa.md");
    const renamed = keyOf(dir);
    assert.notEqual(renamed, before);
    git(dir, "update-index", "--chmod=-x", "systems/station/bin/comma-station");
    assert.notEqual(keyOf(dir), renamed);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("bundle-key.sh: each input's content is in the key, tests and other files are not", () => {
  const dir = repo();
  try {
    let last = keyOf(dir);
    for (const path of ["systems/station/src/main.ts", "systems/profiles/src/lib.rs", "clients/packages/mesh/src/index.ts", "pnpm-lock.yaml", ".gitattributes"]) {
      writeFileSync(join(dir, path), `changed ${path}\n`);
      git(dir, "add", path);
      const now = keyOf(dir);
      assert.notEqual(now, last, path);
      last = now;
    }
    for (const path of ["systems/station/test/one.test.ts", "systems/station/tests/two.ts", "systems/station/src/x.test.ts",
      "systems/station/src/x.spec.ts", "clients/packages/mesh/test/mesh.test.ts", "README.md"]) {
      writeFileSync(join(dir, path), `changed ${path}\n`);
      git(dir, "add", path);
      assert.equal(keyOf(dir), last, path);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Windows reuses the station for Pion and macOS edits but tracks its build recipe and dependencies", () => {
  const dir = repo();
  const windowsKey = () => {
    const result = key(dir, "win32-x64");
    assert.equal(result.status, 0, result.stderr);
    return result.stdout;
  };
  try {
    let last = windowsKey();
    for (const [path, changesBundle] of [
      [".github/workflows/comma-pion-desktop-staging.yml", false],
      ["systems/station/computer-use/native/macos/ComputerUseHost/Sources/Helper.swift", false],
      ["systems/station/pion/host.pion", false],
      ["systems/station/pion/sub/wire.pion", false],
      ["systems/station/native/qcc-driver/src/qcc_driver_win.cpp", false],
      [".github/scripts/windows-station-bundle.sh", true],
      ["systems/station/src/main.ts", true],
      ["systems/station/src/pion-helper.ts", true],
      ["systems/station/native/launcher/src/main.rs", true],
      ["systems/station/package.json", true],
      ["clients/packages/mesh/src/index.ts", true],
      ["pnpm-lock.yaml", true],
      ["patches/fix.patch", true],
      ["systems/station/.node-version", true],
    ]) {
      mkdirSync(dirname(join(dir, path)), { recursive: true });
      writeFileSync(join(dir, path), "changed\n");
      git(dir, "add", path);
      const next = windowsKey();
      assert.equal(next !== last, changesBundle, path);
      last = next;
    }
    // macOS and Linux also exclude systems/station/pion and systems/station/native/qcc-driver (never built by bundle.sh).
    for (const platform of ["darwin-arm64", "linux-x64"]) {
      const base = key(dir, platform).stdout;
      for (const path of ["systems/station/pion/host.pion", "systems/station/native/qcc-driver/src/qcc_driver_win.cpp"]) {
        writeFileSync(join(dir, path), `changed ${platform}\n`);
        git(dir, "add", path);
        assert.equal(key(dir, platform).stdout, base, `${platform}: ${path}`);
      }
      writeFileSync(join(dir, "systems/station/src/pion-helper.ts"), `changed ${platform}\n`);
      git(dir, "add", "systems/station/src/pion-helper.ts");
      assert.notEqual(key(dir, platform).stdout, base, `${platform}: src/pion-helper.ts`);
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("bundle-key.sh: no inputs, no repository or an unknown platform fails", () => {
  const empty = mkdtempSync(join(tmpdir(), "station-key-"));
  const plain = mkdtempSync(join(tmpdir(), "station-key-"));
  try {
    git(empty, "init", "-q");
    assert.notEqual(key(empty).status, 0);
    assert.equal(key(empty).stdout, "");
    assert.notEqual(key(plain).status, 0);
    assert.equal(key(plain).stdout, "");
    const dir = repo();
    try {
      assert.notEqual(key(dir, "linux-riscv64").status, 0);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  } finally {
    rmSync(empty, { recursive: true, force: true });
    rmSync(plain, { recursive: true, force: true });
  }
});

test("bundle-key.sh: this repository has a key", () => {
  const r = spawnSync("sh", [keyScript, "linux-x64"], { encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /^comma-station-bundle-v1-linux-x64-[0-9a-f]{64}\n$/);
});

// ── release-inputs.sh ──

const releaseInputsScript = join(root, "systems/station/scripts/release-inputs.sh");

const releaseInputs = (dir, ...args) =>
  spawnSync("sh", [releaseInputsScript, ...(args.length ? args : ["HEAD"])], { cwd: dir, encoding: "utf8" });

const commitAll = (dir, message) => {
  git(dir, "add", "-A");
  const r = spawnSync("git", ["-C", dir, "commit", "-q", "-m", message], {
    encoding: "utf8",
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "Test",
      GIT_AUTHOR_EMAIL: "test@example.com",
      GIT_COMMITTER_NAME: "Test",
      GIT_COMMITTER_EMAIL: "test@example.com",
      GIT_AUTHOR_DATE: "2026-01-01T00:00:00Z",
      GIT_COMMITTER_DATE: "2026-01-01T00:00:00Z",
    },
  });
  assert.equal(r.status, 0, r.stderr);
};

function releaseInputsRepo() {
  const dir = mkdtempSync(join(tmpdir(), "station-release-inputs-"));
  git(dir, "init", "-b", "main", "-q");
  const files = {
    "systems/station/src/main.ts": "export const main = 1;\n",
    "systems/station/src/test-helper.ts": "export const helper = 1;\n",
    "systems/station/src/pion-helper.ts": "export const pionHelper = 1;\n",
    "systems/station/scripts/bundle.sh": "#!/bin/sh\necho bundle\n",
    "systems/station/scripts/release-inputs.sh": "#!/bin/sh\necho inputs\n",
    "systems/station/native/launcher/src/main.rs": "fn main() {}\n",
    "systems/station/native/qcc-driver/src/qcc_driver_win.cpp": "int main() { return 0; }\n",
    "systems/station/native/qcc-driver/tests/qcc_protocol_test.cpp": "int test() { return 0; }\n",
    "systems/station/pion/host.pion": "fn main() {}\n",
    "systems/station/pion/sub/wire.pion": "fn wire() {}\n",
    "systems/station/test/one.test.ts": "test('one', () => {});\n",
    "systems/station/test/parity/connector_wire.py": "print('wire')\n",
    "clients/packages/mesh/src/index.ts": "export const mesh = 1;\n",
    ".github/actions/station-zig/action.yml": "name: zig\n",
    ".github/workflows/station-release.yml": "name: Station release\n",
  };
  for (const [path, body] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), body);
  }
  commitAll(dir, "initial");
  return dir;
}

const releaseHashOf = (dir, ...args) => {
  const r = releaseInputs(dir, ...args);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /^[0-9a-f]{64}\n$/);
  return r.stdout.trim();
};

test("release-inputs.sh: excludes systems/station/pion/, systems/station/test/, and systems/station/native/qcc-driver/ (including UTF-8 and quoted paths) while tracking real inputs", () => {
  const dir = releaseInputsRepo();
  try {
    const baseline = releaseHashOf(dir);

    // (a) Edits and additions under systems/station/pion/ and systems/station/test/
    // (including non-ASCII UTF-8 and git-quoted special-character paths) must not change the hash.
    for (const path of [
      "systems/station/pion/host.pion",
      "systems/station/pion/sub/wire.pion",
      "systems/station/pion/new.pion",
      "systems/station/pion/中文目录/用例.pion",
      "systems/station/pion/quote\"name.pion",
      "systems/station/test/one.test.ts",
      "systems/station/test/parity/connector_wire.py",
      "systems/station/test/new.test.ts",
      "systems/station/test/测试-用例.test.ts",
      "systems/station/test/tab\tname.test.ts",
      "systems/station/native/qcc-driver/src/qcc_win_hooks.hpp",
      "systems/station/native/qcc-driver/tests/qcc_protocol_test.cpp",
      "systems/station/native/qcc-driver/中文目录/hooks.hpp",
      "systems/station/native/qcc-driver/quote\"name.hpp",
    ]) {
      mkdirSync(dirname(join(dir, path)), { recursive: true });
      writeFileSync(join(dir, path), `changed ${path}\n`);
      commitAll(dir, `touch ${path}`);
      assert.equal(releaseHashOf(dir), baseline, `expected excluded path ${path} to keep hash unchanged`);
    }

    // (b) Edits to real release inputs (including paths under src/ containing test or pion) must change the hash.
    let last = baseline;
    for (const path of [
      "systems/station/src/main.ts",
      "systems/station/scripts/bundle.sh",
      "systems/station/native/launcher/src/main.rs",
      "systems/station/src/test-helper.ts",
      "systems/station/src/pion-helper.ts",
      "clients/packages/mesh/src/index.ts",
      ".github/actions/station-zig/action.yml",
      ".github/workflows/station-release.yml",
    ]) {
      writeFileSync(join(dir, path), `changed ${path}\n`);
      commitAll(dir, `touch ${path}`);
      const next = releaseHashOf(dir);
      assert.notEqual(next, last, `expected release input ${path} to change hash`);
      last = next;
    }

    // (c) Modifying release-inputs.sh itself must change the hash so merging updates inputs/<hash>.json.
    writeFileSync(join(dir, "systems/station/scripts/release-inputs.sh"), "#!/bin/sh\necho inputs v2\n");
    commitAll(dir, "touch release-inputs.sh");
    const afterSelf = releaseHashOf(dir);
    assert.notEqual(afterSelf, last, "expected release-inputs.sh edit to change hash");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("release-inputs.sh: fails when only excluded paths exist", () => {
  const dir = mkdtempSync(join(tmpdir(), "station-release-inputs-empty-"));
  try {
    git(dir, "init", "-b", "main", "-q");
    mkdirSync(join(dir, "systems/station/pion"), { recursive: true });
    mkdirSync(join(dir, "systems/station/test"), { recursive: true });
    mkdirSync(join(dir, "systems/station/native/qcc-driver/src"), { recursive: true });
    writeFileSync(join(dir, "systems/station/pion/only.pion"), "fn main() {}\n");
    writeFileSync(join(dir, "systems/station/test/only.test.ts"), "test();\n");
    writeFileSync(join(dir, "systems/station/native/qcc-driver/src/qcc_win_hooks.hpp"), "// qcc\n");
    commitAll(dir, "only excluded");
    const r = releaseInputs(dir, "HEAD");
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /no inputs/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("release-inputs.sh: this repository outputs a valid 64-hex sha256 at HEAD", () => {
  const hash = releaseHashOf(root, "HEAD");
  assert.equal(hash.length, 64);
});

test("release-inputs.sh --rev-script: uses revision's own script in a partial clone, handles ancient commits, and fails closed on git errors", () => {
  const work = mkdtempSync(join(tmpdir(), "station-rev-script-"));
  const originBare = join(work, "origin.git");
  const seed = join(work, "seed");
  const checkout = join(work, "checkout");
  const checkoutOffline = join(work, "checkout-offline");
  const checkoutBroken = join(work, "checkout-broken");
  const fakeBin = join(work, "fake-bin");
  try {
    git(work, "init", "--bare", "-b", "main", "-q", originBare);
    git(originBare, "config", "uploadpack.allowFilter", "true");
    git(originBare, "config", "uploadpack.allowAnySHA1InWant", "true");

    git(work, "init", "-b", "main", "-q", seed);
    const oldScript = [
      "#!/bin/sh",
      "set -eu",
      "rev=${1:-HEAD}",
      'entries=$(git ls-tree -r --full-tree "$rev" -- systems/station clients/packages/mesh .github/actions/station-zig .github/workflows/station-release.yml)',
      '[ -n "$entries" ] || { echo "release-inputs.sh: no inputs at $rev" >&2; exit 1; }',
      "printf '%s\\n' \"$entries\" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64",
      "",
    ].join("\n");
    const newScript = readFileSync(releaseInputsScript, "utf8");

    // 1. Ancient commit without systems/station/scripts/release-inputs.sh.
    const ancientFiles = {
      "systems/station/src/main.ts": "export const main = 1;\n",
      "systems/station/pion/host.pion": "fn main() {}\n",
      "systems/station/test/one.test.ts": "test('one', () => {});\n",
      "clients/packages/mesh/src/index.ts": "export const mesh = 1;\n",
      ".github/actions/station-zig/action.yml": "name: zig\n",
      ".github/workflows/station-release.yml": "name: Station release\n",
    };
    for (const [path, body] of Object.entries(ancientFiles)) {
      mkdirSync(dirname(join(seed, path)), { recursive: true });
      writeFileSync(join(seed, path), body);
    }
    commitAll(seed, "ancient revision without release-inputs.sh");
    const ancientRev = git(seed, "rev-parse", "HEAD").trim();
    const expectedAncientHash = releaseHashOf(seed, ancientRev);

    // 2. Old commit with historical (unexcluded) release-inputs.sh.
    mkdirSync(join(seed, "systems/station/scripts"), { recursive: true });
    writeFileSync(join(seed, "systems/station/scripts/release-inputs.sh"), oldScript);
    commitAll(seed, "old revision with unexcluded release-inputs.sh");
    const oldRev = git(seed, "rev-parse", "HEAD").trim();
    const oldRun = spawnSync("sh", [join(seed, "systems/station/scripts/release-inputs.sh"), oldRev], {
      cwd: seed,
      encoding: "utf8",
    });
    assert.equal(oldRun.status, 0, oldRun.stderr);
    const oldHash = oldRun.stdout.trim();
    assert.match(oldHash, /^[0-9a-f]{64}$/);

    // 3. New commit with updated release-inputs.sh.
    writeFileSync(join(seed, "systems/station/scripts/release-inputs.sh"), newScript);
    commitAll(seed, "new revision with excluded pion/test release-inputs.sh");
    const newRev = git(seed, "rev-parse", "HEAD").trim();
    const newHash = releaseHashOf(seed, newRev);
    assert.notEqual(oldHash, newHash);

    // 4. Subsequent pion/test/qcc-driver-only commit.
    mkdirSync(join(seed, "systems/station/native/qcc-driver/src"), { recursive: true });
    writeFileSync(join(seed, "systems/station/pion/host.pion"), "fn main() { 2 }\n");
    writeFileSync(join(seed, "systems/station/test/one.test.ts"), "test('two', () => {});\n");
    writeFileSync(join(seed, "systems/station/native/qcc-driver/src/qcc_win_hooks.hpp"), "// updated qcc\n");
    commitAll(seed, "pion, test, and qcc-driver only change");
    const pionOnlyRev = git(seed, "rev-parse", "HEAD").trim();

    git(seed, "remote", "add", "origin", `file://${originBare}`);
    git(seed, "push", "-q", "origin", "HEAD:refs/heads/main");

    // Shallow checkout at latest main, fetching targets with --depth=1 --filter=blob:none.
    git(work, "clone", "-q", "--depth=1", `file://${originBare}`, checkout);
    const runCheckout = (repoDir, rev, env = process.env) =>
      spawnSync("sh", ["systems/station/scripts/release-inputs.sh", "--rev-script", rev], {
        cwd: repoDir,
        encoding: "utf8",
        env,
      });

    for (const [rev, expectedHash, label] of [
      [ancientRev, expectedAncientHash, "ancient revision without release-inputs.sh falls through to current script"],
      [oldRev, oldHash, "old revision runs its historical release-inputs.sh from partial clone"],
      [newRev, newHash, "new revision resolves new hash"],
      [pionOnlyRev, newHash, "subsequent pion/test-only revision reuses new hash"],
    ]) {
      git(checkout, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", rev);
      const r = runCheckout(checkout, rev);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(r.stdout.trim(), expectedHash, label);
    }

    // Matching blob optimization: when rev_blob == self_blob, newRev/pionOnlyRev succeed with zero blob fetch
    // even after origin becomes unreachable.
    git(work, "clone", "-q", "--depth=1", `file://${originBare}`, checkoutOffline);
    git(checkoutOffline, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", newRev);
    git(checkoutOffline, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", pionOnlyRev);
    git(checkoutOffline, "remote", "set-url", "origin", `file://${join(work, "nonexistent-origin.git")}`);
    for (const rev of [newRev, pionOnlyRev]) {
      const r = runCheckout(checkoutOffline, rev);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(r.stdout.trim(), newHash, `matching blob rev ${rev} should not need blob fetch`);
    }

    // Fail-closed on git show blob fetch failure: oldRev's script differs from HEAD's, so breaking origin
    // before fetching its blob must exit non-zero with empty stdout.
    git(work, "clone", "-q", "--depth=1", `file://${originBare}`, checkoutBroken);
    git(checkoutBroken, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", oldRev);
    git(checkoutBroken, "remote", "set-url", "origin", `file://${join(work, "nonexistent-origin.git")}`);
    const brokenShow = runCheckout(checkoutBroken, oldRev);
    assert.notEqual(brokenShow.status, 0, "must fail closed when git show blob fetch fails");
    assert.equal(brokenShow.stdout, "", "stdout must be empty when git show blob fetch fails");

    // Fail-closed on first git ls-tree failure: one-shot git wrapper fails only the first ls-tree call.
    // A script that swallows ls-tree inside `if` would fall through and succeed on the second ls-tree.
    const realGit = spawnSync("which", ["git"], { encoding: "utf8" }).stdout.trim();
    assert.ok(realGit, "real git binary path not found");
    mkdirSync(fakeBin, { recursive: true });
    const marker = join(work, "ls-tree-failed-once");
    const wrapper = join(fakeBin, "git");
    writeFileSync(
      wrapper,
      [
        "#!/bin/sh",
        'if [ "${1:-}" = "ls-tree" ] && [ ! -e "' + marker + '" ]; then',
        '  : > "' + marker + '"',
        '  echo "injected ls-tree failure" >&2',
        "  exit 128",
        "fi",
        'exec "' + realGit + '" "$@"',
        "",
      ].join("\n"),
    );
    chmodSync(wrapper, 0o755);
    const brokenLsTree = runCheckout(checkout, oldRev, {
      ...process.env,
      PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
    });
    assert.notEqual(brokenLsTree.status, 0, "must fail closed when initial git ls-tree fails");
    assert.equal(brokenLsTree.stdout, "", "stdout must be empty when initial git ls-tree fails");
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

// ── coding-sandbox/inputs.sh ──

const sandboxInputsScript = join(root, "systems/runtime-images/coding-sandbox/inputs.sh");

const sandboxInputs = (dir, ...args) =>
  spawnSync("sh", [sandboxInputsScript, ...(args.length ? args : ["HEAD"])], { cwd: dir, encoding: "utf8" });

const sandboxHashOf = (dir, ...args) => {
  const r = sandboxInputs(dir, ...args);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /^[0-9a-f]{64}\n$/);
  return r.stdout.trim();
};

function sandboxInputsRepo() {
  const dir = mkdtempSync(join(tmpdir(), "sandbox-inputs-"));
  git(dir, "init", "-b", "main", "-q");
  const files = {
    "systems/runtime-images/coding-sandbox/build.sh": "#!/bin/sh\necho build\n",
    "systems/runtime-images/coding-sandbox/inputs.sh": "#!/bin/sh\necho inputs\n",
    "systems/runtime-images/export-sandbox-image.sh": "#!/bin/sh\necho export\n",
    "systems/runtime-images/station/setup.sh": "#!/bin/sh\necho setup\n",
    "systems/runtime-images/runtime-dependencies.lock.json": "{}\n",
    "systems/station/src/main.ts": "export const main = 1;\n",
    "systems/station/src/test-helper.ts": "export const helper = 1;\n",
    "systems/station/src/pion-helper.ts": "export const pionHelper = 1;\n",
    "systems/station/scripts/bundle.sh": "#!/bin/sh\necho bundle\n",
    "systems/station/pion/host.pion": "fn main() {}\n",
    "systems/station/pion/sub/wire.pion": "fn wire() {}\n",
    "systems/station/test/one.test.ts": "test('one', () => {});\n",
    "systems/station/test/fake/index.ts": "export const fake = 1;\n",
    "systems/station/test/parity/connector_wire.py": "print('wire')\n",
    "systems/station/test/blackbox/run.ts": "console.log('bb')\n",
    ".github/actions/station-zig/action.yml": "name: zig\n",
    ".github/workflows/coding-sandbox-image.yml": "name: Coding sandbox image\n",
  };
  for (const [path, body] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), body);
  }
  commitAll(dir, "initial");
  return dir;
}

test("coding-sandbox/inputs.sh: excludes systems/station/pion/ and systems/station/test/ (including UTF-8 and quoted paths) while tracking real inputs", () => {
  const dir = sandboxInputsRepo();
  try {
    const baseline = sandboxHashOf(dir);

    for (const path of [
      "systems/station/pion/host.pion",
      "systems/station/pion/sub/wire.pion",
      "systems/station/pion/new.pion",
      "systems/station/pion/中文目录/用例.pion",
      "systems/station/pion/quote\"name.pion",
      "systems/station/test/one.test.ts",
      "systems/station/test/fake/index.ts",
      "systems/station/test/parity/connector_wire.py",
      "systems/station/test/blackbox/run.ts",
      "systems/station/test/new.test.ts",
      "systems/station/test/测试-用例.test.ts",
      "systems/station/test/tab\tname.test.ts",
    ]) {
      mkdirSync(dirname(join(dir, path)), { recursive: true });
      writeFileSync(join(dir, path), `changed ${path}\n`);
      commitAll(dir, `touch ${path}`);
      assert.equal(sandboxHashOf(dir), baseline, `expected excluded path ${path} to keep hash unchanged`);
    }

    let last = baseline;
    for (const path of [
      "systems/runtime-images/coding-sandbox/build.sh",
      "systems/runtime-images/export-sandbox-image.sh",
      "systems/runtime-images/station/setup.sh",
      "systems/runtime-images/runtime-dependencies.lock.json",
      "systems/station/src/main.ts",
      "systems/station/src/test-helper.ts",
      "systems/station/src/pion-helper.ts",
      "systems/station/scripts/bundle.sh",
      ".github/actions/station-zig/action.yml",
      ".github/workflows/coding-sandbox-image.yml",
    ]) {
      writeFileSync(join(dir, path), `changed ${path}\n`);
      commitAll(dir, `touch ${path}`);
      const next = sandboxHashOf(dir);
      assert.notEqual(next, last, `expected sandbox input ${path} to change hash`);
      last = next;
    }

    writeFileSync(join(dir, "systems/runtime-images/coding-sandbox/inputs.sh"), "#!/bin/sh\necho inputs v2\n");
    commitAll(dir, "touch coding-sandbox/inputs.sh");
    const afterSelf = sandboxHashOf(dir);
    assert.notEqual(afterSelf, last, "expected coding-sandbox/inputs.sh edit to change hash");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("coding-sandbox/inputs.sh: fails when only excluded paths exist", () => {
  const dir = mkdtempSync(join(tmpdir(), "sandbox-inputs-empty-"));
  try {
    git(dir, "init", "-b", "main", "-q");
    mkdirSync(join(dir, "systems/station/pion"), { recursive: true });
    mkdirSync(join(dir, "systems/station/test"), { recursive: true });
    writeFileSync(join(dir, "systems/station/pion/only.pion"), "fn main() {}\n");
    writeFileSync(join(dir, "systems/station/test/only.test.ts"), "test();\n");
    commitAll(dir, "only excluded");
    const r = sandboxInputs(dir, "HEAD");
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /no image inputs/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("coding-sandbox/inputs.sh: this repository outputs a valid 64-hex sha256 at HEAD", () => {
  const hash = sandboxHashOf(root, "HEAD");
  assert.equal(hash.length, 64);
});

test("coding-sandbox/inputs.sh --rev-script: uses revision's own script in a partial clone, handles ancient commits, and fails closed on git errors", () => {
  const work = mkdtempSync(join(tmpdir(), "sandbox-rev-script-"));
  const originBare = join(work, "origin.git");
  const seed = join(work, "seed");
  const checkout = join(work, "checkout");
  const checkoutOffline = join(work, "checkout-offline");
  const checkoutBroken = join(work, "checkout-broken");
  const fakeBin = join(work, "fake-bin");
  try {
    git(work, "init", "--bare", "-b", "main", "-q", originBare);
    git(originBare, "config", "uploadpack.allowFilter", "true");
    git(originBare, "config", "uploadpack.allowAnySHA1InWant", "true");

    git(work, "init", "-b", "main", "-q", seed);
    const oldScript = [
      "#!/bin/sh",
      "set -eu",
      "rev=${1:-HEAD}",
      "entries=$(git ls-tree -r --full-tree \"$rev\" -- \\",
      "  systems/runtime-images/coding-sandbox \\",
      "  systems/runtime-images/export-sandbox-image.sh \\",
      "  systems/runtime-images/station \\",
      "  systems/runtime-images/runtime-dependencies.lock.json \\",
      "  systems/station \\",
      "  .github/actions/station-zig \\",
      "  .github/workflows/coding-sandbox-image.yml)",
      '[ -n "$entries" ] || { echo "inputs.sh: no image inputs at $rev" >&2; exit 1; }',
      "printf '%s\\n' \"$entries\" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-64",
      "",
    ].join("\n");
    const newScript = readFileSync(sandboxInputsScript, "utf8");

    const ancientFiles = {
      "systems/runtime-images/export-sandbox-image.sh": "#!/bin/sh\necho export\n",
      "systems/runtime-images/station/setup.sh": "#!/bin/sh\necho setup\n",
      "systems/runtime-images/runtime-dependencies.lock.json": "{}\n",
      "systems/station/src/main.ts": "export const main = 1;\n",
      "systems/station/pion/host.pion": "fn main() {}\n",
      "systems/station/test/one.test.ts": "test('one', () => {});\n",
      ".github/actions/station-zig/action.yml": "name: zig\n",
      ".github/workflows/coding-sandbox-image.yml": "name: Coding sandbox image\n",
    };
    for (const [path, body] of Object.entries(ancientFiles)) {
      mkdirSync(dirname(join(seed, path)), { recursive: true });
      writeFileSync(join(seed, path), body);
    }
    commitAll(seed, "ancient revision without coding-sandbox/inputs.sh");
    const ancientRev = git(seed, "rev-parse", "HEAD").trim();
    const expectedAncientHash = sandboxHashOf(seed, ancientRev);

    mkdirSync(join(seed, "systems/runtime-images/coding-sandbox"), { recursive: true });
    writeFileSync(join(seed, "systems/runtime-images/coding-sandbox/inputs.sh"), oldScript);
    commitAll(seed, "old revision with unexcluded coding-sandbox/inputs.sh");
    const oldRev = git(seed, "rev-parse", "HEAD").trim();
    const oldRun = spawnSync("sh", [join(seed, "systems/runtime-images/coding-sandbox/inputs.sh"), oldRev], {
      cwd: seed,
      encoding: "utf8",
    });
    assert.equal(oldRun.status, 0, oldRun.stderr);
    const oldHash = oldRun.stdout.trim();
    assert.match(oldHash, /^[0-9a-f]{64}$/);

    writeFileSync(join(seed, "systems/runtime-images/coding-sandbox/inputs.sh"), newScript);
    commitAll(seed, "new revision with excluded pion/test coding-sandbox/inputs.sh");
    const newRev = git(seed, "rev-parse", "HEAD").trim();
    const newHash = sandboxHashOf(seed, newRev);
    assert.notEqual(oldHash, newHash);

    writeFileSync(join(seed, "systems/station/pion/host.pion"), "fn main() { 2 }\n");
    writeFileSync(join(seed, "systems/station/test/one.test.ts"), "test('two', () => {});\n");
    commitAll(seed, "pion and test only change");
    const pionOnlyRev = git(seed, "rev-parse", "HEAD").trim();

    git(seed, "remote", "add", "origin", `file://${originBare}`);
    git(seed, "push", "-q", "origin", "HEAD:refs/heads/main");

    git(work, "clone", "-q", "--depth=1", `file://${originBare}`, checkout);
    const runCheckout = (repoDir, rev, env = process.env) =>
      spawnSync("sh", ["systems/runtime-images/coding-sandbox/inputs.sh", "--rev-script", rev], {
        cwd: repoDir,
        encoding: "utf8",
        env,
      });

    for (const [rev, expectedHash, label] of [
      [ancientRev, expectedAncientHash, "ancient revision without inputs.sh falls through to current script"],
      [oldRev, oldHash, "old revision runs its historical inputs.sh from partial clone"],
      [newRev, newHash, "new revision resolves new hash"],
      [pionOnlyRev, newHash, "subsequent pion/test-only revision reuses new hash"],
    ]) {
      git(checkout, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", rev);
      const r = runCheckout(checkout, rev);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(r.stdout.trim(), expectedHash, label);
    }

    git(work, "clone", "-q", "--depth=1", `file://${originBare}`, checkoutOffline);
    git(checkoutOffline, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", newRev);
    git(checkoutOffline, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", pionOnlyRev);
    git(checkoutOffline, "remote", "set-url", "origin", `file://${join(work, "nonexistent-origin.git")}`);
    for (const rev of [newRev, pionOnlyRev]) {
      const r = runCheckout(checkoutOffline, rev);
      assert.equal(r.status, 0, r.stderr);
      assert.equal(r.stdout.trim(), newHash, `matching blob rev ${rev} should not need blob fetch`);
    }

    git(work, "clone", "-q", "--depth=1", `file://${originBare}`, checkoutBroken);
    git(checkoutBroken, "fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", oldRev);
    git(checkoutBroken, "remote", "set-url", "origin", `file://${join(work, "nonexistent-origin.git")}`);
    const brokenShow = runCheckout(checkoutBroken, oldRev);
    assert.notEqual(brokenShow.status, 0, "must fail closed when git show blob fetch fails");
    assert.equal(brokenShow.stdout, "", "stdout must be empty when git show blob fetch fails");

    const realGit = spawnSync("which", ["git"], { encoding: "utf8" }).stdout.trim();
    assert.ok(realGit, "real git binary path not found");
    mkdirSync(fakeBin, { recursive: true });
    const marker = join(work, "ls-tree-failed-once");
    const wrapper = join(fakeBin, "git");
    writeFileSync(
      wrapper,
      [
        "#!/bin/sh",
        'if [ "${1:-}" = "ls-tree" ] && [ ! -e "' + marker + '" ]; then',
        '  : > "' + marker + '"',
        '  echo "injected ls-tree failure" >&2',
        "  exit 128",
        "fi",
        'exec "' + realGit + '" "$@"',
        "",
      ].join("\n"),
    );
    chmodSync(wrapper, 0o755);
    const brokenLsTree = runCheckout(checkout, oldRev, {
      ...process.env,
      PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
    });
    assert.notEqual(brokenLsTree.status, 0, "must fail closed when initial git ls-tree fails");
    assert.equal(brokenLsTree.stdout, "", "stdout must be empty when initial git ls-tree fails");
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

// ── native.ts R2 download (HEAD-first & stale cached 404 bypass) ──

const nativeScript = join(root, "systems/station/scripts/native.ts");

function runNative(args, env) {
  const childEnv = { ...process.env };
  delete childEnv.COMMA_STATION_NATIVE;
  delete childEnv.COMMA_STATION_NATIVE_INBOX;
  delete childEnv.COMMA_TOOL_CACHE;
  Object.assign(childEnv, env);
  return new Promise((resolve) => {
    execFile(
      process.execPath,
      [nativeScript, ...args],
      {
        cwd: root,
        encoding: "utf8",
        env: childEnv,
      },
      (err, stdout, stderr) => {
        resolve({ status: err ? (typeof err.code === "number" ? err.code : 1) : 0, stdout, stderr });
      },
    );
  });
}

async function withLocalServer(handler, fn) {
  const server = createServer(handler);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  try {
    return await fn(`http://127.0.0.1:${port}`);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
}

test("native.ts fetch: probes HEAD before GET so missing artifacts never issue a GET that poisons CDN 404 cache", async () => {
  const cacheDir = mkdtempSync(join(tmpdir(), "station-native-404-"));
  const requests = [];
  try {
    await withLocalServer(
      (req, res) => {
        requests.push(`${req.method} ${req.url}`);
        res.statusCode = 404;
        res.end("Not Found");
      },
      async (baseUrl) => {
        const r = await runNative(["fetch", "qcc-driver", "win32-x64"], {
          COMMA_STATION_NATIVE_CACHE: cacheDir,
          COMMA_STATION_NATIVE_URL: baseUrl,
        });
        assert.notEqual(r.status, 0, "expected fetch of missing artifact to fail");
        assert.ok(requests.length > 0, "expected at least one HEAD probe");
        assert.ok(
          requests.every((entry) => entry.startsWith("HEAD ")),
          `expected only HEAD requests on missing artifact, got: ${JSON.stringify(requests)}`,
        );
      },
    );
  } finally {
    rmSync(cacheDir, { recursive: true, force: true });
  }
});

test("native.ts fetch: recovers from a stale cached GET 404 after HEAD 200 via ETag cache-bust", async () => {
  const work = mkdtempSync(join(tmpdir(), "station-native-stale404-"));
  const cacheDir = join(work, "cache");
  const payloadDir = join(work, "payload");
  const archivePath = join(work, "asset.tar.gz");
  mkdirSync(payloadDir, { recursive: true });
  writeFileSync(join(payloadDir, "comma-qcc-driver.exe"), "MZ-qcc-test-binary");
  const tarRes = spawnSync("tar", ["-czf", archivePath, "-C", payloadDir, "comma-qcc-driver.exe"], { encoding: "utf8" });
  assert.equal(tarRes.status, 0, tarRes.stderr);
  const archiveBytes = readFileSync(archivePath);

  const keyRes = await runNative(["key", "qcc-driver", "win32-x64"], { COMMA_STATION_NATIVE_CACHE: cacheDir });
  assert.equal(keyRes.status, 0, keyRes.stderr);
  const k = keyRes.stdout.trim();
  const expectedPath = `/qcc-driver-win32-x64-${k}.tar.gz`;
  const requests = [];
  try {
    await withLocalServer(
      (req, res) => {
        requests.push(`${req.method} ${req.url}`);
        if (req.method === "HEAD" && req.url === expectedPath) {
          res.statusCode = 200;
          res.setHeader("ETag", '"etag929e8ca2"');
          res.setHeader("Content-Length", String(archiveBytes.length));
          res.end();
          return;
        }
        if (req.method === "GET" && req.url === expectedPath) {
          // Simulate Cloudflare serving a stale cached 404 on plain GET.
          res.statusCode = 404;
          res.end("Stale cached 404");
          return;
        }
        if (req.method === "GET" && req.url === `${expectedPath}?cb=etag929e8ca2`) {
          res.statusCode = 200;
          res.setHeader("Content-Type", "application/x-tar");
          res.end(archiveBytes);
          return;
        }
        res.statusCode = 404;
        res.end("Unexpected");
      },
      async (baseUrl) => {
        const r = await runNative(["fetch", "qcc-driver", "win32-x64"], {
          COMMA_STATION_NATIVE_CACHE: cacheDir,
          COMMA_STATION_NATIVE_URL: baseUrl,
        });
        assert.equal(r.status, 0, `expected cache-bust retry to succeed: ${r.stderr}`);
        const unpackedDir = r.stdout.trim();
        assert.equal(readFileSync(join(unpackedDir, "comma-qcc-driver.exe"), "utf8"), "MZ-qcc-test-binary");
        assert.deepEqual(requests, [
          `HEAD ${expectedPath}`,
          `GET ${expectedPath}`,
          `GET ${expectedPath}?cb=etag929e8ca2`,
        ]);
      },
    );
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

test("native.ts fetch: falls back to GET when HEAD fails with 501 (without retry) or persistent 503 while GET returns 200", async () => {
  const work = mkdtempSync(join(tmpdir(), "station-native-head-fallback-"));
  const payloadDir = join(work, "payload");
  const archivePath = join(work, "asset.tar.gz");
  mkdirSync(payloadDir, { recursive: true });
  writeFileSync(join(payloadDir, "comma-qcc-driver.exe"), "MZ-qcc-fallback-ok");
  const tarRes = spawnSync("tar", ["-czf", archivePath, "-C", payloadDir, "comma-qcc-driver.exe"], { encoding: "utf8" });
  assert.equal(tarRes.status, 0, tarRes.stderr);
  const archiveBytes = readFileSync(archivePath);

  const keyRes = await runNative(["key", "qcc-driver", "win32-x64"], { COMMA_STATION_NATIVE_CACHE: join(work, "key-cache") });
  assert.equal(keyRes.status, 0, keyRes.stderr);
  const expectedPath = `/qcc-driver-win32-x64-${keyRes.stdout.trim()}.tar.gz`;

  try {
    for (const { status, expectedHeads } of [
      { status: 501, expectedHeads: 1 },
      { status: 503, expectedHeads: 3 },
    ]) {
      const cacheDir = join(work, `cache-${status}`);
      const requests = [];
      await withLocalServer(
        (req, res) => {
          requests.push(`${req.method} ${req.url}`);
          if (req.method === "HEAD" && req.url === expectedPath) {
            res.statusCode = status;
            res.end();
            return;
          }
          if (req.method === "GET" && req.url === expectedPath) {
            res.statusCode = 200;
            res.setHeader("Content-Type", "application/x-tar");
            res.end(archiveBytes);
            return;
          }
          res.statusCode = 404;
          res.end("Unexpected");
        },
        async (baseUrl) => {
          const r = await runNative(["fetch", "qcc-driver", "win32-x64"], {
            COMMA_STATION_NATIVE_CACHE: cacheDir,
            COMMA_STATION_NATIVE_URL: baseUrl,
          });
          assert.equal(r.status, 0, `expected HEAD ${status} -> GET 200 fallback to succeed: ${r.stderr}`);
          assert.equal(readFileSync(join(r.stdout.trim(), "comma-qcc-driver.exe"), "utf8"), "MZ-qcc-fallback-ok");
          const heads = requests.filter((x) => x === `HEAD ${expectedPath}`);
          const gets = requests.filter((x) => x === `GET ${expectedPath}`);
          assert.equal(heads.length, expectedHeads, `HEAD ${status} attempt count`);
          assert.equal(gets.length, 1, `GET fallback count after HEAD ${status}`);
        },
      );
    }
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});

test("native.ts fetch: appends ?cb= cache-buster to the final redirected URL when a fixed redirect strips query params", async () => {
  const work = mkdtempSync(join(tmpdir(), "station-native-redirect-"));
  const cacheDir = join(work, "cache");
  const payloadDir = join(work, "payload");
  const archivePath = join(work, "asset.tar.gz");
  mkdirSync(payloadDir, { recursive: true });
  writeFileSync(join(payloadDir, "comma-qcc-driver.exe"), "MZ-qcc-redirect-ok");
  const tarRes = spawnSync("tar", ["-czf", archivePath, "-C", payloadDir, "comma-qcc-driver.exe"], { encoding: "utf8" });
  assert.equal(tarRes.status, 0, tarRes.stderr);
  const archiveBytes = readFileSync(archivePath);

  const keyRes = await runNative(["key", "qcc-driver", "win32-x64"], { COMMA_STATION_NATIVE_CACHE: cacheDir });
  assert.equal(keyRes.status, 0, keyRes.stderr);
  const k = keyRes.stdout.trim();
  const initialPath = `/qcc-driver-win32-x64-${k}.tar.gz`;
  const finalPath = `/cdn/qcc-driver-win32-x64-${k}.tar.gz`;
  const requests = [];
  try {
    await withLocalServer(
      (req, res) => {
        requests.push(`${req.method} ${req.url}`);
        // Fixed redirect strips any query string on initialPath, always pointing to finalPath without query.
        if (req.url === initialPath || req.url.startsWith(`${initialPath}?`)) {
          res.statusCode = 302;
          res.setHeader("Location", finalPath);
          res.end();
          return;
        }
        if (req.method === "HEAD" && req.url === finalPath) {
          res.statusCode = 200;
          res.setHeader("ETag", '"redir777"');
          res.setHeader("Content-Length", String(archiveBytes.length));
          res.end();
          return;
        }
        if (req.method === "GET" && req.url === finalPath) {
          res.statusCode = 404;
          res.end("Stale cached 404 at CDN");
          return;
        }
        if (req.method === "GET" && req.url === `${finalPath}?cb=redir777`) {
          res.statusCode = 200;
          res.setHeader("Content-Type", "application/x-tar");
          res.end(archiveBytes);
          return;
        }
        res.statusCode = 404;
        res.end("Unexpected");
      },
      async (baseUrl) => {
        const r = await runNative(["fetch", "qcc-driver", "win32-x64"], {
          COMMA_STATION_NATIVE_CACHE: cacheDir,
          COMMA_STATION_NATIVE_URL: baseUrl,
        });
        assert.equal(r.status, 0, `expected redirected cache-bust retry to succeed: ${r.stderr}`);
        assert.equal(readFileSync(join(r.stdout.trim(), "comma-qcc-driver.exe"), "utf8"), "MZ-qcc-redirect-ok");
        assert.deepEqual(requests, [
          `HEAD ${initialPath}`,
          `HEAD ${finalPath}`,
          `GET ${initialPath}`,
          `GET ${finalPath}`,
          `GET ${finalPath}?cb=redir777`,
        ]);
      },
    );
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});
