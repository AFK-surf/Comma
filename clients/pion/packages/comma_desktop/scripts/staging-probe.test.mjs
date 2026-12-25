import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { probe } from "./staging-probe.mjs";

const answer = (first, ok = false) => ({
  code: ok ? 0 : 1,
  stdout: `${JSON.stringify({ ok, exchanges: [{ path: "/v1/comma/auth/session", ...first }, { path: "/healthz", status: 401 }] })}\n`,
});
const good = answer({ status: 401 }, true);

/** The runs' answers in order, each taking `takes` ms. */
function scenario(answers, { limitMs = 30_000, takes = 100 } = {}) {
  let time = 0;
  const seen = { runs: 0, lines: [] };
  seen.code = probe({
    limitMs,
    now: () => time,
    pause: (ms) => { time += ms; },
    log: (line) => seen.lines.push(line),
    run(ms) {
      assert.ok(answers[seen.runs], "one run too many");
      time += Math.min(ms, takes);
      return answers[seen.runs++];
    },
  });
  seen.time = time;
  return seen;
}

test("a good answer is asked for once", () => {
  const seen = scenario([good]);
  assert.deepEqual([seen.code, seen.runs], [0, 1]);
});

test("a passing 5xx or a connection not made or dropped gets one more try, and both answers are shown", () => {
  for (const first of [
    { status: 502 }, { status: 503 }, { error: "cannot resolve salix-staging.comma.surf" },
    { error: "cannot connect to salix-staging.comma.surf:443" }, { error: "the connection closed before the response ended" },
  ]) {
    const seen = scenario([answer(first), good]);
    assert.deepEqual([seen.code, seen.runs], [0, 2], JSON.stringify(first));
    assert.ok(seen.lines[0].includes(JSON.stringify(first).slice(1, -1)) && seen.lines.at(-1).includes('"ok":true'));
  }
});

test("what fails twice fails, with no third try", () => {
  const seen = scenario([answer({ status: 502 }), answer({ status: 502 }), good]);
  assert.deepEqual([seen.code, seen.runs], [1, 2]);
});

test("a TLS failure, another status, an unknown error and a crash fail at once", () => {
  for (const first of [
    { error: "TLS handshake with salix-staging.comma.surf failed" }, { error: "certificate verify error" },
    { error: "tls handshake timed out" }, { error: "tls_wrap_failed" }, { status: 200 }, { status: 404 }, { error: "something else" },
  ]) {
    const seen = scenario([answer(first), good]);
    assert.deepEqual([seen.code, seen.runs], [1, 1], JSON.stringify(first));
  }
  assert.deepEqual([scenario([{ code: 134, stdout: "" }, good]).code, scenario([{ code: 2, stdout: '{"ok":false,"error":"bad"}' }, good]).code], [134, 2]);
});

test("both tries share the time given: a stopped run is 124, and no try starts without time for it", () => {
  assert.equal(scenario([{ code: null, stdout: "" }]).code, 124);
  const late = scenario([answer({ status: 502 }), good], { limitMs: 2050 });
  assert.deepEqual([late.code, late.runs, late.time], [1, 1, 100]);
});

test("as CI runs it: a 502, then the real answer", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "staging-probe-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const app = join(dir, "app.mjs");
  const been = join(dir, "been");
  writeFileSync(app, `import { existsSync, writeFileSync } from "node:fs";
    const again = existsSync(${JSON.stringify(been)});
    writeFileSync(${JSON.stringify(been)}, process.argv.slice(2).join(" "));
    process.stdout.write(again ? ${JSON.stringify(good.stdout)} : ${JSON.stringify(answer({ status: 502 }).stdout)});
    process.exitCode = again ? 0 : 1;`);
  const script = fileURLToPath(new URL("./staging-probe.mjs", import.meta.url));
  const done = spawnSync(process.execPath, [script, "60", process.execPath, app, "--probe", "https://example.com"], { encoding: "utf8" });
  assert.equal(done.status, 0, done.stderr);
  assert.match(done.stdout, /"status":502[\s\S]*HTTP 502; trying once more[\s\S]*"status":401/);
  assert.ok(existsSync(been));
});
