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
  mkdirSync(join(dir, "apps/electron/scripts"), { recursive: true });
  writeFileSync(
    join(dir, "apps/electron/scripts/build-vite-bundles.mts"),
    "process.exitCode = Number(process.env.BUILD);"
  );
  writeFileSync(
    join(dir, "pnpm"),
    `#!/usr/bin/env bash
if [[ "$1" == --filter ]]; then
  [[ "$COMMA_SKIP_NATIVE_BUILD" == 1 ]] || exit 90
  touch mesh
  exit "$MESH"
fi
if [[ " $* " == *" --no-deps "* ]]; then
  test -f mesh && test -f warm || exit 91
  echo product
  exit "$PRODUCT"
fi
touch warm
echo widget
exit "$WIDGET"
`,
    { mode: 0o755 }
  );

  for (const [build, mesh, widget, product] of [
    [0, 0, 0, 0],
    [3, 0, 0, 0],
    [0, 4, 0, 0],
    [0, 0, 5, 0],
    [0, 0, 0, 6],
  ]) {
    rmSync(join(dir, "mesh"), { force: true });
    rmSync(join(dir, "warm"), { force: true });
    const run = spawnSync(
      process.execPath,
      [script, "record", "electron-shell", "--", "bash", shell],
      {
        cwd: dir,
        env: {
          PATH: `${dir}:${process.env.PATH}`,
          CI_REPLAY_DIR: dir,
          GITHUB_SHA: "abc123",
          BUILD: String(build),
          MESH: String(mesh),
          WIDGET: String(widget),
          PRODUCT: String(product),
        },
        encoding: "utf8",
      }
    );
    assert.equal(run.status, build || mesh || widget || product, run.stderr);
    assert.equal(
      run.stdout,
      build || mesh || widget ? "widget\n" : "widget\nproduct\n"
    );
    assert.equal(
      readFileSync(join(dir, "electron-shell/output.log"), "utf8"),
      run.stdout
    );
  }
});
