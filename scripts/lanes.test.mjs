import { test } from "node:test";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const run = promisify(execFile);
const lanes = fileURLToPath(new URL("../.github/scripts/lanes.sh", import.meta.url));

// Runs STEP as a composite action's bash step does, with lanes.sh sourced.
async function step(script) {
  const temp = mkdtempSync(join(tmpdir(), "lanes-"));
  const files = {
    GITHUB_ENV: join(temp, "env"),
    GITHUB_OUTPUT: join(temp, "output"),
    GITHUB_PATH: join(temp, "path"),
  };
  for (const file of Object.values(files)) writeFileSync(file, "");
  const read = () =>
    Object.fromEntries(Object.entries(files).map(([name, file]) => [name, readFileSync(file, "utf8")]));
  try {
    const { stdout } = await run(
      "bash",
      ["--noprofile", "--norc", "-eo", "pipefail", "-c", `source "${lanes}"\n${script}`],
      { env: { PATH: process.env.PATH, RUNNER_TEMP: temp, ...files } },
    );
    return { code: 0, stdout, ...read(), left: readdirSync(temp).sort() };
  } catch (error) {
    if (typeof error.code !== "number") throw error;
    return { code: error.code, stdout: error.stdout, ...read(), left: readdirSync(temp).sort() };
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
}

test("lanes run at the same time and their files are merged in start order", async () => {
  // Each lane waits for the other's mark: run one after the other, both time out.
  const result = await step(`
    meet() {
      touch "$RUNNER_TEMP/$1"
      for _ in $(seq 100); do [[ -e "$RUNNER_TEMP/$2" ]] && break; sleep 0.05; done
      [[ -e "$RUNNER_TEMP/$2" ]]
      echo "$1 met $2"
      echo "cache-hit=true" >> "$GITHUB_OUTPUT"
      echo "LANE_$1=done" >> "$GITHUB_ENV"
      echo "/opt/$1/bin" >> "$GITHUB_PATH"
    }
    lane first meet first second
    lane second meet second first
    lanes_wait
  `);
  assert.equal(result.code, 0, result.stdout);
  assert.equal(
    result.stdout,
    "::group::first\nfirst met second\n::endgroup::\n::group::second\nsecond met first\n::endgroup::\n",
  );
  assert.equal(result.GITHUB_OUTPUT, "first-cache-hit=true\nsecond-cache-hit=true\n");
  assert.equal(result.GITHUB_ENV, "LANE_first=done\nLANE_second=done\n");
  assert.equal(result.GITHUB_PATH, "/opt/first/bin\n/opt/second/bin\n");
  assert.deepEqual(result.left, ["env", "first", "output", "path", "second"]);
});

test("a failed lane fails the step after every lane has finished", async () => {
  const result = await step(`
    fails() { echo "could not install" >&2; return 3; }
    slow() { sleep 0.3; echo "cache-hit=false" >> "$GITHUB_OUTPUT"; echo slow done; }
    lane install fails
    lane restore slow
    lanes_wait
    echo "not reached"
  `);
  assert.equal(result.code, 1);
  assert.match(result.stdout, /::group::install\ncould not install\n::endgroup::\n::error::install failed with exit status 3\n/);
  assert.match(result.stdout, /::group::restore\nslow done\n::endgroup::\n$/);
  assert.equal(result.GITHUB_OUTPUT, "restore-cache-hit=false\n");
});

test("Electron Shell waits for the install and reports the mesh probe independently", async () => {
  const root = mkdtempSync(join(tmpdir(), "shell-setup-"));
  const files = {
    GITHUB_ENV: join(root, "env"),
    GITHUB_PATH: join(root, "path"),
    GITHUB_OUTPUT: join(root, "output"),
  };
  try {
    mkdirSync(join(root, "clients"));
    mkdirSync(join(root, ".github/scripts"), { recursive: true });
    mkdirSync(join(root, ".github/actions/setup-macos-cache"), { recursive: true });
    copyFileSync(lanes, join(root, ".github/scripts/lanes.sh"));
    writeFileSync(
      join(root, ".github/actions/setup-macos-cache/install-node-modules.sh"),
      'test "$COMMA_NODE_MODULES_SCOPE:$1" = e2e:--ignore-scripts || exit 2\necho installed\nexit "$INSTALL_RC"\n',
    );
    writeFileSync(join(root, "node"), '#!/bin/sh\necho "$MISSING"\nexit "$PROBE_RC"\n', { mode: 0o755 });
    writeFileSync(join(root, "xcrun"), "#!/bin/sh\necho sdk\n", { mode: 0o755 });
    const setup = async (overrides) => {
      writeFileSync(files.GITHUB_OUTPUT, "");
      return run("bash", [join(lanes, "../../actions/setup-macos-cache/electron-shell-setup.sh")], {
        cwd: root,
        env: {
          ...files, RUNNER_TEMP: root, PATH: root + ":" + process.env.PATH,
          CACHE_INPUTS: "fixture", INSTALL_RC: "0", PROBE_RC: "0", ...overrides,
        },
      });
    };
    for (const missing of ["", "mesh:darwin-arm64"]) {
      const result = await setup({ MISSING: missing });
      assert.match(result.stdout, /installed/);
      assert.equal(readFileSync(files.GITHUB_OUTPUT, "utf8"),
        `mesh-key=station-rust-v1-fixture-sdk\nmesh-missing=${Boolean(missing)}\n`);
    }
    await assert.rejects(setup({ INSTALL_RC: "1" }), { code: 1 });
    await assert.rejects(setup({ PROBE_RC: "1" }), { code: 1, stdout: /installed/ });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
