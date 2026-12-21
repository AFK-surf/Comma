import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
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
      [".github/scripts/windows-station-bundle.sh", true],
      ["systems/station/src/main.ts", true],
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
