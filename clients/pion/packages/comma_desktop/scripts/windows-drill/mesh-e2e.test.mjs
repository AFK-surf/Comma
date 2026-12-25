import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { run } from "./mesh-e2e.mjs";

// Stand-ins for the Rust peers and the program: each a line of JavaScript, run by this Node.
const SERVE = `process.stdin.resume().on("end", () => { require("fs").writeFileSync(process.env.DIR + "/gone-" + name, ""); });`;
const RELAY = `const name = "relay"; console.log('{"url":"ws://127.0.0.1:1/relay"}'); ${SERVE}`;
const STATION = `const env = process.env; const name = env.MESH_STATION_KEY ?? "42";
  process.stdout.write('{"id":"id' + name + (env.MESH_STATION_SALIX ? "-by-" + env.MESH_STATION_SALIX : ""));
  setImmediate(() => console.log('","addr":"addr-' + name + '"}')); ${SERVE}`;
const HANG = "setInterval(() => {}, 1000);";
// Says nothing and goes when let go.
const WAIT = "process.stdin.resume();";

async function drill(t, { relay = RELAY, station = STATION, client = "", program, ...more } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "mesh-e2e-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const script = (name, text) => {
    writeFileSync(join(dir, `${name}.cjs`), text.replaceAll("process.env.DIR", JSON.stringify(dir)));
    return [process.execPath, join(dir, `${name}.cjs`)];
  };
  const said = [];
  const code = await run({
    relay: script("relay", relay), station: script("station", station), client: program ?? script("client", client),
    logs: join(dir, "logs"), limitMs: 60_000, log: (line) => said.push(line), heard: () => {}, ...more,
  });
  return {
    code,
    errors: said.filter((line) => line.startsWith("::error::")).join("\n"),
    log: (name) => readFileSync(join(dir, "logs", `${name}.log`), "utf8"),
    gone: ["relay", "42", "43"].filter((name) => existsSync(join(dir, `gone-${name}`))),
  };
}

test("the program is told each peer's address, and the peers go once it held", async (t) => {
  const seen = await drill(t, {
    client: `const e = process.env; console.log([e.COMMA_SALIX_URL, e.COMMA_MESH_STATION_ID, e.COMMA_MESH_STATION_ADDR, e.COMMA_CARRIED_ID].join(" "));`,
  });
  assert.deepEqual([seen.code, seen.errors], [0, ""]);
  assert.equal(seen.log("mesh-e2e").trim(), "ws://127.0.0.1:1/relay id42 addr-42 id43-by-ws://127.0.0.1:1/relay");
  assert.deepEqual(seen.gone, ["relay", "42", "43"]);
});

test("the program's failure is the drill's, and the peers go", async (t) => {
  const seen = await drill(t, { client: "console.error('FAIL one'); process.exitCode = 3;" });
  assert.equal(seen.code, 3);
  assert.match(seen.log("mesh-e2e"), /FAIL one/);
  assert.deepEqual(seen.gone, ["relay", "42", "43"]);
});

test("a program that is killed fails the drill", async (t) => {
  const seen = await drill(t, { client: "process.kill(process.pid, 'SIGKILL');" });
  assert.equal(seen.code, 1);
  assert.match(seen.errors, /mesh_e2e ended/);
});

test("the plan's output names the scenario, which the workflow's job runs on", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "mesh-e2e-plan-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const planned = (asked) => {
    const out = join(dir, asked);
    const run = spawnSync(process.execPath, [fileURLToPath(new URL("preflight.mjs", import.meta.url)), "--github-output", out], {
      env: { PATH: "", SYSTEMROOT: process.env.SYSTEMROOT, ASKED: asked }, encoding: "utf8",
    });
    assert.equal(run.status, 0, run.stderr);
    return readFileSync(out, "utf8").split("\n").find((line) => line.startsWith("mesh_e2e="));
  };
  assert.equal(planned("mesh_e2e"), 'mesh_e2e=["mesh_e2e"]');
  assert.equal(planned("all"), "mesh_e2e=[]");
});

test("a peer that does not come up fails the drill, and those that did go", async (t) => {
  await Promise.all([
    ["console.error('no socket'); process.exit(4);", /station-carried ended \(exit 4\)/],
    [`console.log("listening"); ${WAIT}`, /station-carried did not say its id: listening/],
    [WAIT, /station-carried said nothing for 5 s/, 5000],
  ].map(async ([station, why, readyMs = 30_000]) => {
    const seen = await drill(t, { station, readyMs, client: "process.exit(0)" });
    assert.equal(seen.code, 1);
    assert.match(seen.errors, why);
    assert.deepEqual(seen.gone, ["relay"]);
  }));
});

test("a peer lost while the program runs fails the drill at once", async (t) => {
  const seen = await drill(t, {
    station: `${STATION} if (name === "42") require("fs").watchFile(process.env.DIR + "/client-up", { interval: 20 }, (now) => { if (now.size > 0) process.exit(9); });`,
    client: `require("fs").writeFileSync(process.env.DIR + "/client-up", "1"); ${HANG}`,
  });
  assert.equal(seen.code, 1);
  assert.match(seen.errors, /station ended \(exit 9\) while mesh_e2e ran/);
});

test("a program that hangs is stopped at the limit, and so is a peer that does not go", async (t) => {
  const seen = await drill(t, { client: HANG, limitMs: 200, goneMs: 50, relay: `${RELAY} ${HANG}` });
  assert.equal(seen.code, 124);
  assert.match(seen.errors, /ran out of time/);
});

test("a program that is not there fails the drill", async (t) => {
  const seen = await drill(t, { program: ["/no/such/program"] });
  assert.equal(seen.code, 1);
  assert.match(seen.errors, /mesh_e2e did not start/);
  assert.deepEqual(seen.gone, ["relay", "42", "43"]);
});
