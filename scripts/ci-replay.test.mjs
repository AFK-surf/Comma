import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const script = join(import.meta.dirname, "ci-replay.mjs");

const record = (dir, env, ...argv) =>
  spawnSync(process.execPath, [script, "record", "unit", "--", ...argv], {
    cwd: join(import.meta.dirname, "..", "clients"),
    env: { PATH: process.env.PATH, CI_REPLAY_DIR: dir, ...env },
    encoding: "utf8",
  });

test("a recorded command keeps its status, output and the inputs that decide its result", () => {
  const dir = mkdtempSync(join(tmpdir(), "ci-replay-test-"));
  const run = record(
    dir,
    { GITHUB_SHA: "abc123", TZ: "UTC", MIX_ENV: "test", API_TOKEN: "secret" },
    process.execPath,
    "-e",
    "console.log('ran'); process.exit(3)"
  );

  assert.equal(run.status, 3);
  assert.equal(run.stdout, "ran\n");
  assert.equal(readFileSync(join(dir, "unit", "output.log"), "utf8"), "ran\n");
  const entry = JSON.parse(readFileSync(join(dir, "unit", "replay.json"), "utf8"));
  assert.equal(entry.sha, "abc123");
  assert.equal(entry.cwd, "clients");
  assert.deepEqual(entry.argv.slice(1), ["-e", "console.log('ran'); process.exit(3)"]);
  assert.deepEqual(entry.env, { MIX_ENV: "test", TZ: "UTC" });
});

test("Electron shell replay gates the product tests on the build and warmup", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "shell-replay-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const shell = join(import.meta.dirname, "../clients/scripts/electron-shell-e2e.sh");
  const clients = join(dir, "clients");
  const bin = join(dir, "node_modules/.bin");
  mkdirSync(bin, { recursive: true });
  mkdirSync(join(clients, "apps/electron/scripts"), { recursive: true });
  writeFileSync(
    join(clients, "apps/electron/scripts/build-vite-bundles.mts"),
    "process.exitCode = Number(process.env.BUILD);"
  );
  mkdirSync(join(clients, "apps/electron/e2e"), { recursive: true });
  writeFileSync(
    join(clients, "apps/electron/e2e/prebuild-shell-fixtures.mts"),
    `import { writeFileSync } from "node:fs";
process.exitCode = Number(process.env.FIXTURES);
if (!process.exitCode) writeFileSync(process.env.COMMA_RECORDER_FIXTURE_DIR + "/.done", "");`
  );
  writeFileSync(
    join(bin, "tsx"),
    `#!/usr/bin/env bash
[[ "$COMMA_SKIP_NATIVE_BUILD" == 1 && "$1" == apps/electron/scripts/build-native.ts ]] || exit 90
touch mesh
exit "$MESH"
`,
    { mode: 0o755 }
  );
  writeFileSync(
    join(bin, "playwright"),
    `#!/usr/bin/env bash
[[ "$1" == test ]] || exit 92
if [[ " $* " == *" --no-deps "* ]]; then
  test -f mesh && test -f warm && test -f "$COMMA_RECORDER_FIXTURE_DIR/.done" || exit 91
  echo product
  exit "$PRODUCT"
fi
touch warm
echo widget
exit "$WIDGET"
`,
    { mode: 0o755 }
  );

  for (const [build, mesh, widget, product, fixtures] of [
    [0, 0, 0, 0, 0],
    [3, 0, 0, 0, 0],
    [0, 4, 0, 0, 0],
    [0, 0, 5, 0, 0],
    [0, 0, 0, 6, 0],
    [0, 0, 0, 0, 7],
  ]) {
    rmSync(join(clients, "mesh"), { force: true });
    rmSync(join(clients, "warm"), { force: true });
    const run = spawnSync(
      process.execPath,
      [script, "record", "electron-shell", "--", "bash", shell],
      {
        cwd: clients,
        env: {
          PATH: process.env.PATH,
          CI_REPLAY_DIR: dir,
          GITHUB_SHA: "abc123",
          BUILD: String(build),
          MESH: String(mesh),
          WIDGET: String(widget),
          PRODUCT: String(product),
          FIXTURES: String(fixtures),
        },
        encoding: "utf8",
      }
    );
    assert.equal(run.status, build || mesh || fixtures || widget || product, run.stderr);
    assert.equal(
      run.stdout,
      build || mesh || fixtures || widget ? "widget\n" : "widget\nproduct\n"
    );
    assert.equal(
      readFileSync(join(dir, "electron-shell/output.log"), "utf8"),
      run.stdout
    );
  }
});
