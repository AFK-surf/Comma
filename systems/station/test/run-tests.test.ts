// The station's test runner (test/support/run-tests.ts): the order it starts files in, and that a run fails on a
// failed test, on no files, and on no passing test.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { RUN_FIRST, orderTestFiles } from "./support/run-tests.ts";

const RUNNER = fileURLToPath(new URL("./support/run-tests.ts", import.meta.url));

test("the slowest files go first, the rest by name, each once", () => {
  const files = ["test/b.test.ts", "test/mini-apps.test.ts", "./test/a.test.ts", "test/connector/archive.test.ts", "test/a.test.ts"];
  assert.deepEqual(orderTestFiles(files), ["test/connector/archive.test.ts", "test/mini-apps.test.ts", "./test/a.test.ts", "test/b.test.ts"]);
});

test("a slow file not given is not added", () => {
  assert.deepEqual(orderTestFiles(["test/b.test.ts"]), ["test/b.test.ts"]);
  assert.deepEqual(orderTestFiles(RUN_FIRST.toReversed()), RUN_FIRST);
});

/// Runs the runner on `files` (written to a directory of their own) and returns its status, output, and the order
/// the files started in.
function runner(files: Record<string, string>, args: string[]) {
  const dir = mkdtempSync(join(tmpdir(), "run-tests-"));
  const log = join(dir, "started");
  writeFileSync(log, "");
  for (const [name, body] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, name)), { recursive: true });
    writeFileSync(join(dir, name), `import { appendFileSync } from "node:fs";\nimport { test } from "node:test";\n` +
      `appendFileSync(${JSON.stringify(log)}, ${JSON.stringify(`${name}\n`)});\n${body}\n`);
  }
  // NODE_TEST_CONTEXT is this test file's: the runner's own run would otherwise report to it.
  const env = { ...process.env, NODE_TEST_CONTEXT: undefined };
  const done = spawnSync(process.execPath, [RUNNER, ...args], { cwd: dir, env, encoding: "utf8" });
  return { status: done.status, output: done.stdout + done.stderr, started: readFileSync(log, "utf8").split("\n").filter(Boolean) };
}

test("the slowest files start first, each in a test process", () => {
  const body = `test("context", () => { if (!process.env.NODE_TEST_CONTEXT) throw new Error("no NODE_TEST_CONTEXT"); });`;
  const run = runner({ "test/a.test.ts": body, "test/connector/archive.test.ts": body },
    ["--test-concurrency=1", "test/a.test.ts", "test/connector/archive.test.ts"]);
  assert.equal(run.status, 0, run.output);
  assert.deepEqual(run.started, ["test/connector/archive.test.ts", "test/a.test.ts"]);
  assert.match(run.output, /ℹ pass 2/);
});

test("a failed test, no files, or no passing test fails the run", () => {
  const fails = runner({ "a.test.mjs": `test("ok", () => {});`, "b.test.mjs": `test("fails", () => { throw new Error("no"); });` },
    ["a.test.mjs", "b.test.mjs"]);
  assert.equal(fails.status, 1, fails.output);
  assert.equal(runner({}, []).status, 1);
  const none = runner({ "a.test.mjs": `test.skip("skipped", () => {});` }, ["a.test.mjs"]);
  assert.equal(none.status, 1, none.output);
});
