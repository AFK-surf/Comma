import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { awaitResult, changes, exported } from "../.github/scripts/msvc-env.mjs";

const M = "==msvc-env==";
const before = "Path=C:\\old;C:\\git\r\nKEEP=1\r\nSAME=a=b\r\n";
const after = [
  "Path=C:\\vc\\bin;C:\\sdk\\bin;C:\\vc\\bin;C:\\old;C:\\git", "KEEP=1", "SAME=a=b",
  "INCLUDE=C:\\vc\\include;C:\\sdk\\include;C:\\vc\\include", "LIB=C:\\vc\\lib", "VCToolsVersion=14.50", "OPTS=/x=1",
].join("\r\n");
const output = (middle = "** Visual Studio **\r\n") => `${before}${M}\r\n${middle}${M}\r\n${after}\r\n`;

test("only what vcvarsall.bat changed is taken, each directory once, a value whole past its first =", () => {
  assert.deepEqual(changes(output()), {
    env: { INCLUDE: "C:\\vc\\include;C:\\sdk\\include", LIB: "C:\\vc\\lib", VCToolsVersion: "14.50", OPTS: "/x=1" },
    path: ["C:\\vc\\bin", "C:\\sdk\\bin"],
  });
});

test("what vcvarsall.bat adds after the machine's PATH does not come before it", () => {
  const added = output().replace("C:\\old;C:\\git\r\nKEEP=1\r\nSAME=a=b\r\nINCLUDE", "C:\\old;C:\\git;C:\\vs\\Llvm\\bin\r\nKEEP=1\r\nSAME=a=b\r\nINCLUDE");
  assert.notEqual(added, output());
  assert.deepEqual(changes(added).path, ["C:\\vc\\bin", "C:\\sdk\\bin"]);
});

test("a run that failed is no environment", () => {
  assert.throws(() => changes(`${before}${M}\r\n`), /did not run to its end/);
  assert.throws(() => changes(output("[ERROR:vcvarsall.bat] Invalid argument found : x65\r\n")), /Invalid argument/);
  assert.throws(() => changes(`${before}${M}\r\n${M}\r\n${before}`), /no INCLUDE/);
});

test("PATH keeps its order once the runner has put each line before the ones above it", () => {
  const lines = exported(changes(output()));
  assert.deepEqual(lines.path.trimEnd().split("\n").reverse(), ["C:\\vc\\bin", "C:\\sdk\\bin"]);
  assert.ok(lines.env.includes("LIB=C:\\vc\\lib\n") && !/^path=/im.test(lines.env));
});

function background(t, { pid = true } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "msvc-env-"));
  t.after(() => rmSync(dir, { recursive: true }));
  if (pid) writeFileSync(join(dir, "msvc-env.winpid"), "7\n");
  let time = 0;
  let on = true;
  return {
    finish: () => writeFileSync(join(dir, "msvc-env.json"), '{"env":{},"path":["C:\\\\vc"]}'),
    die: () => { on = false; },
    time: () => time,
    wait: (at = () => {}) => awaitResult(dir, {
      waitMs: 1000, now: () => time, pause: (ms) => { time += ms; at(time); }, running: () => on,
    }),
  };
}

test("the background run's result is waited for", (t) => {
  const run = background(t);
  assert.deepEqual(run.wait((time) => time === 300 && run.finish()), { env: {}, path: ["C:\\vc"] });
  assert.equal(run.time(), 300);
});

test("a background run that never started, ended without a result or hangs leaves the work to the caller", (t) => {
  assert.equal(background(t, { pid: false }).wait(), null);
  const dead = background(t);
  assert.equal(dead.wait((time) => time === 200 && dead.die()), null);
  assert.equal(dead.time(), 200);
  const hung = background(t);
  assert.equal(hung.wait(), null);
  assert.equal(hung.time(), 1000);
});
