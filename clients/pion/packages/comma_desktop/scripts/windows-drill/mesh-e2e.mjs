#!/usr/bin/env node
// comma_net/mesh_e2e against its Rust peers, on any OS (the Windows drill's mesh_e2e scenario): what that package's
// run.sh does with bash coprocesses, without them.
//
//   node mesh-e2e.mjs <mesh_station> <salix_relay> <mesh_e2e program> <logs dir> [<seconds>]
//
// It starts the relay and two stations (clients/packages/mesh/native/examples), reads the one line each prints once it
// serves, runs the program with what they said, and lets the peers go by closing their standard input. Exits as the
// program did; 1 when a peer did not come up or ended before the program did, 124 when the program ran out of time.
// Each process's output is in <logs dir>.
import { spawn } from "node:child_process";
import { closeSync, mkdirSync, openSync, writeSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

/** `promise`, or what `late` returns once `ms` passed. */
function within(promise, ms, late) {
  let timer;
  const clock = new Promise((resolve) => { timer = setTimeout(() => resolve(late()), ms); });
  return Promise.race([promise, clock]).finally(() => clearTimeout(timer));
}

/** Runs `command` with its output in <logs>/<name>.log, each piece given to `heard` too. `ended` says how it ended. */
function start({ name, command: [program, ...args], env, stdin, logs, heard }) {
  const log = openSync(join(logs, `${name}.log`), "w");
  const child = spawn(program, args, { env: { ...process.env, ...env }, stdio: [stdin, "pipe", "pipe"], windowsHide: true });
  const take = (stream, from) => stream.setEncoding("utf8").on("data", (text) => {
    writeSync(log, text);
    heard(text, from);
  });
  take(child.stdout, "stdout");
  take(child.stderr, "stderr");
  const ended = new Promise((resolve) => {
    let error;
    child.on("error", (e) => { error = e; });
    child.on("close", (code, signal) => {
      closeSync(log);
      resolve({ code: error ? 1 : code ?? 1, how: error ? `did not start: ${error.message}` : `ended (${signal ?? `exit ${code}`})` });
    });
  });
  return { child, ended };
}

/** A Rust peer: `ready` is the JSON of its first line, with every one of `fields` in it. */
function peer({ name, fields, readyMs, ...rest }) {
  let line = "";
  let said;
  const first = new Promise((resolve) => { said = resolve; });
  const { child, ended } = start({
    name, stdin: "pipe", ...rest,
    heard(text, from) {
      if (from !== "stdout" || line.includes("\n")) return;
      line += text;
      if (line.includes("\n")) said({ line: line.split("\n")[0].trim() });
    },
  });
  // (it may be gone when its input is closed)
  child.stdin.on("error", () => {});
  const ready = async () => {
    const got = await within(Promise.race([first, ended]), readyMs, () => ({ how: `said nothing for ${readyMs / 1000} s` }));
    if (got.how) throw new Error(`${name} ${got.how}`);
    let value = {};
    try {
      value = JSON.parse(got.line);
    } catch { /* said below, as a line without the fields */ }
    const lacking = fields.filter((field) => typeof value[field] !== "string" || !value[field]);
    if (lacking.length > 0) throw new Error(`${name} did not say its ${lacking.join(" and ")}: ${got.line}`);
    return value;
  };
  const letGo = async (goneMs) => {
    child.stdin.end();
    if (await within(ended, goneMs, () => null)) return;
    child.kill("SIGKILL");
    await ended;
  };
  return { name, ended, ready, letGo };
}

/** Each program is a command: [program, ...arguments]. */
export async function run({ station, relay, client, logs, limitMs, readyMs = 30_000, goneMs = 5_000, log = console.log, heard = (text) => process.stdout.write(text) }) {
  mkdirSync(logs, { recursive: true });
  const peers = [];
  const up = (name, command, fields, env = {}) => {
    const one = peer({ name, command, fields, env, logs, readyMs });
    peers.push(one);
    return one.ready();
  };
  try {
    const { url } = await up("salix-relay", relay, ["url"]);
    // (only the relay reaches this one; another key, so another id)
    const carried = await up("station-carried", station, ["id"], { MESH_STATION_SALIX: url, MESH_STATION_KEY: "43" });
    const direct = await up("station", station, ["id", "addr"]);
    log(`relay ${url}; station ${direct.id} at ${direct.addr}; carried station ${carried.id}`);

    const { child, ended } = start({
      name: "mesh-e2e", command: client, stdin: "ignore", logs, heard,
      env: {
        COMMA_MESH_STATION_ID: direct.id, COMMA_MESH_STATION_ADDR: direct.addr,
        COMMA_SALIX_URL: url, COMMA_CARRIED_ID: carried.id,
      },
    });
    const lost = Promise.race(peers.map(async (one) => ({ code: 1, why: `${one.name} ${(await one.ended).how} while mesh_e2e ran` })));
    const own = ended.then(({ code, how }) => ({ code, why: code === 0 ? "" : `mesh_e2e ${how}` }));
    const { code, why } = await within(Promise.race([own, lost]), limitMs, () => ({ code: 124, why: `mesh_e2e ran out of time (${limitMs / 1000} s)` }));
    if (why) log(`::error::${why}`);
    child.kill("SIGKILL");
    await ended;
    return code;
  } catch (error) {
    log(`::error::${error.message}`);
    return 1;
  } finally {
    await Promise.all(peers.map((one) => one.letGo(goneMs)));
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [station, relay, client, logs, seconds = "600"] = process.argv.slice(2);
  if (!logs || !(Number(seconds) > 0)) {
    console.error("usage: mesh-e2e.mjs <mesh_station> <salix_relay> <mesh_e2e program> <logs dir> [<seconds>]");
    process.exit(2);
  }
  process.exitCode = await run({ station: [station], relay: [relay], client: [client], logs, limitMs: Number(seconds) * 1000 });
}
