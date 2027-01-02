#!/usr/bin/env node
/**
 * Cross-platform (Linux / macOS / Windows) E2E orchestrator for:
 *   REAL `comma_core` + `comma_net` (`clients/pion/packages/comma_net/mesh_e2e`)
 *     <-->
 *   REAL pure-Pion `host_main` (`comma-station-pion`) with ZERO env overrides and ZERO Node/V8.
 *
 * Usage:
 *   node scripts/station-pion-smoke/run-core-pion-e2e.mjs <host_main_bin> <client_driver_bin> <logs_dir> [<timeout_sec>] [--phase2-host <candidate_bin>]
 *
 * --phase2-host checks the same Windows build in two package layouts. It starts
 * host_main directly in both phases and bypasses the outer Rust launcher.
 * Zero external npm dependencies (pure Node.js stdlib).
 * Runs:
 *   Stage A/B: Phase 1 (zero env overrides, relay_register mesh=true, continuous zero-Node monitor,
 *              causal short-TTL Ed25519 JWT expiry & renewal, task + follow-up)
 *   Stage C/D: Controlled restart on same --data (identical endpoint_id) + Phase 2
 *              (persisted history, zero duplicates, follow-up, offline, continuous zero-Node monitor)
 *   Stage E:   Negative control with COMMA_STATION_MESH_EXPERIMENTAL=0
 *              (strictly omits mesh field in relay_register AND binds zero direct mesh UDP sockets while alive)
 */

import { execFile, spawn, spawnSync } from "node:child_process";
import crypto from "node:crypto";
import {
  chmodSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  rmSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { readdir as readdirAsync, readFile as readFileAsync, readlink as readlinkAsync } from "node:fs/promises";
import http from "node:http";
import { isIPv6 } from "node:net";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { assertLegacyWindowsStation, assertPurePionPackageLayout, sha256File } from "./verify-installed-pion-smoke.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const BEARER = "bearer-core-pion-e2e";
const CONNECTOR_TOKEN = "tok-core-pion-e2e";
const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");

export const STRIPPED_HOST_ENV_VARS = Object.freeze([
  "COMMA_STATION_MESH_EXPERIMENTAL",
  "STILLFAIL_ENGINE",
  "COMMA_STATION_ENGINE",
  "COMMA_STATION_PION",
  "COMMA_STATION_ENGINE_STRICT",
]);

const STRIPPED_HOST_ENV_UPPER = new Set(STRIPPED_HOST_ENV_VARS.map((k) => k.toUpperCase()));
const SYNC_CMD_TIMEOUT_MS = 15_000;
const PHASE1_CREDENTIAL_EXPIRED_RE = /^E2E_STAGE=phase1_credential_expired_observed\s+req_id=(\d+)\b/;

function runExecFileAsync(cmd, args, opts = {}) {
  return new Promise((resolveExec) => {
    execFile(cmd, args, { encoding: "utf8", timeout: SYNC_CMD_TIMEOUT_MS, ...opts }, (err, stdout, stderr) => {
      if (!err) {
        resolveExec({ status: 0, stdout: String(stdout ?? ""), stderr: String(stderr ?? ""), error: null });
        return;
      }
      const exitStatus = typeof err.code === "number" ? err.code : null;
      resolveExec({
        status: exitStatus,
        stdout: String(stdout ?? ""),
        stderr: String(stderr ?? ""),
        error: exitStatus === null ? err : null,
      });
    });
  });
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function b64url(input) {
  return Buffer.from(input).toString("base64url");
}

function verifyEd25519HexPub(pubHex, message, sigB64) {
  const pubRaw = Buffer.from(pubHex, "hex");
  if (pubRaw.length !== 32) return false;
  const spki = Buffer.concat([ED25519_SPKI_PREFIX, pubRaw]);
  const keyObj = crypto.createPublicKey({ key: spki, format: "der", type: "spki" });
  return crypto.verify(null, Buffer.from(message, "utf8"), keyObj, Buffer.from(sigB64, "base64"));
}

function signMemberJwt(privateKey, kid, claims) {
  const head = b64url(JSON.stringify({ alg: "EdDSA", typ: "comma-member+jwt", kid }));
  const body = b64url(JSON.stringify(claims));
  const sig = crypto.sign(null, Buffer.from(`${head}.${body}`, "utf8"), privateKey).toString("base64url");
  return `${head}.${body}.${sig}`;
}

function isHostOverride(key) {
  const upper = key.toUpperCase();
  return STRIPPED_HOST_ENV_UPPER.has(upper) || upper.startsWith("COMMA_STATION_ENGINE");
}

export function buildHostMainEnv({
  baseEnv = process.env,
  fakeClaudeBin,
  homeDir = "",
  isolatedPathDir = "",
  platform = process.platform,
  extraEnv = null,
}) {
  const env = { ...baseEnv };
  // Case-insensitive scrub across all platforms (critical on Windows where env keys can be mixed-case).
  for (const existingKey of Object.keys(env)) {
    if (isHostOverride(existingKey)) {
      delete env[existingKey];
    }
  }
  if (fakeClaudeBin) {
    env.COMMA_STATION_TEST_CLAUDE_BIN = fakeClaudeBin;
  }
  if (homeDir) {
    env.HOME = homeDir;
    if (platform === "win32") {
      env.USERPROFILE = homeDir;
      env.APPDATA = join(homeDir, "AppData", "Roaming");
      env.LOCALAPPDATA = join(homeDir, "AppData", "Local");
    }
  }
  if (isolatedPathDir) {
    // Isolate PATH from user-installed third-party Node CLIs (e.g. ~/.local/bin/codex)
    // that host_main's background runtime probe would otherwise execute during startup.
    const sysRoot = env.SystemRoot || env.SYSTEMROOT || "C:\\Windows";
    for (const existingKey of Object.keys(env)) {
      if (existingKey.toUpperCase() === "PATH") {
        delete env[existingKey];
      }
    }
    if (platform === "win32") {
      env.Path = `${isolatedPathDir};${sysRoot}\\System32;${sysRoot};${sysRoot}\\System32\\Wbem`;
    } else {
      env.PATH = `${isolatedPathDir}:/usr/bin:/bin:/usr/sbin:/sbin`;
    }
  }
  if (extraEnv) {
    for (const [k, v] of Object.entries(extraEnv)) {
      const upper = k.toUpperCase();
      for (const existingKey of Object.keys(env)) {
        if (existingKey.toUpperCase() === upper) {
          delete env[existingKey];
        }
      }
      if (v !== undefined && v !== null) {
        env[k] = String(v);
      }
    }
  } else {
    for (const existingKey of Object.keys(env)) {
      if (isHostOverride(existingKey)) {
        throw new Error(`assertion failed: ${existingKey} must be unset for default zero-override launch`);
      }
    }
  }
  return env;
}

export function assertRelayRegistration(reg, label) {
  if (!reg || reg.mesh !== true) {
    throw new Error(
      `FAIL: ${label} relay_register mesh flag was ${JSON.stringify(reg?.mesh)}, expected true (default-ON)`,
    );
  }
  if (!reg.sigOk) {
    throw new Error(`FAIL: ${label} relay_register Ed25519 signature verification failed`);
  }
}

export function assertNegativeControlRegistration(reg) {
  if (!reg) {
    throw new Error("FAIL: negative control did not receive relay_register");
  }
  if (!reg.sigOk) {
    throw new Error("FAIL: negative control host_main did not produce a valid signed relay_register");
  }
  if (reg.mesh !== undefined) {
    throw new Error(
      `FAIL: negative control expected relay_register.params.mesh to be omitted (undefined), got ${JSON.stringify(reg.mesh)}`,
    );
  }
}

export function assertPhase1RenewalEventOrder(eventOrder) {
  const expected = ["first_read_ok", "credential_expired", "renewed_read_ok"];
  if (!Array.isArray(eventOrder)) {
    throw new Error("FAIL: missing Phase 1 JWT renewal event order trace");
  }
  const matches =
    eventOrder.length === expected.length &&
    expected.every((ev, idx) => eventOrder[idx] === ev);
  if (!matches) {
    throw new Error(
      `FAIL: Phase 1 JWT renewal event order invalid (expected ${expected.join(" -> ")}, got ${eventOrder.join(" -> ") || "(empty)"})`,
    );
  }
}

export function assertJwtRenewalCausality({
  initialCount,
  renewedCount,
  cred1,
  cred2,
  credentialExpiredObserved,
  eventOrder,
}) {
  if (eventOrder !== undefined) {
    assertPhase1RenewalEventOrder(eventOrder);
  }
  if (initialCount !== 1) {
    throw new Error(`FAIL: expected exactly 1 credential issued before expiry wait, got ${initialCount}`);
  }
  if (renewedCount !== 2) {
    throw new Error(`FAIL: expected exactly 2 credentials issued immediately after expiry renewal, got ${renewedCount}`);
  }
  if (credentialExpiredObserved !== true) {
    throw new Error("FAIL: did not observe MeshFailed(credential_expired) rejection before JWT renewal");
  }
  if (!cred1 || !cred2) {
    throw new Error("FAIL: missing issued credential records for renewal causality check");
  }
  if (cred1.ttl !== 4) {
    throw new Error(`FAIL: expected initial credential TTL=4s, got ${cred1.ttl}`);
  }
  if (cred2.device !== cred1.device) {
    throw new Error(`FAIL: renewed credential device mismatch (${cred1.device} vs ${cred2.device})`);
  }
  if (cred2.iat < cred1.exp) {
    throw new Error(
      `FAIL: renewed credential was issued before initial JWT expired (cred2.iat=${cred2.iat} < cred1.exp=${cred1.exp})`,
    );
  }
}

export function isNodeProcessRow(row) {
  if (!row) return false;
  const candidates = [];
  if (row.name) candidates.push(String(row.name).trim());
  if (row.exe) candidates.push(basename(String(row.exe).trim()));
  if (row.cmdline0) {
    const cleaned = String(row.cmdline0).trim().replace(/^["']|["']$/g, "");
    if (cleaned) candidates.push(basename(cleaned));
  }
  return candidates.some((c) => /(^|[\\/])node(\.exe)?$/i.test(c));
}

export function findDescendantNodeProcesses(rootPid, processRows) {
  if (!Array.isArray(processRows) || processRows.length === 0) {
    throw new Error("FAIL: process table snapshot is empty (fail-closed zero-Node monitor)");
  }
  const byParent = new Map();
  for (const row of processRows) {
    const pid = Number(row.pid);
    const ppid = Number(row.ppid);
    if (!Number.isFinite(pid) || !Number.isFinite(ppid)) continue;
    if (!byParent.has(ppid)) byParent.set(ppid, []);
    byParent.get(ppid).push({
      pid,
      name: String(row.name || ""),
      exe: String(row.exe || ""),
      cmdline0: String(row.cmdline0 || ""),
    });
  }
  const nodeChildren = [];
  const stack = [Number(rootPid)];
  const visited = new Set([Number(rootPid)]);
  while (stack.length > 0) {
    const cur = stack.pop();
    for (const ch of byParent.get(cur) || []) {
      if (visited.has(ch.pid)) continue;
      visited.add(ch.pid);
      if (isNodeProcessRow(ch)) {
        const label = ch.exe ? `${ch.name}(${basename(ch.exe)})` : ch.name || ch.cmdline0;
        nodeChildren.push(`${ch.pid}:${label}`);
      }
      stack.push(ch.pid);
    }
  }
  return nodeChildren;
}

/** Fail-closed process table enumeration across Linux (/proc), macOS (ps), and Windows (CIM). */
export function captureProcessTableSync(platform = process.platform) {
  const rows = [];
  if (platform === "linux") {
    let entries;
    try {
      entries = readdirSync("/proc");
    } catch (err) {
      throw new Error(`FAIL: failed to read /proc for zero-Node check: ${err.message}`);
    }
    for (const entry of entries) {
      if (!/^\d+$/.test(entry)) continue;
      const pid = Number(entry);
      let statusText;
      try {
        statusText = readFileSync(`/proc/${entry}/status`, "utf8");
      } catch (err) {
        if (err && (err.code === "ENOENT" || err.code === "ESRCH")) continue;
        throw new Error(`FAIL: unexpected error reading /proc/${entry}/status: ${err.message}`);
      }
      const ppidMatch = /^PPid:\s*(\d+)/m.exec(statusText);
      const nameMatch = /^Name:\s*(.+)$/m.exec(statusText);
      if (!ppidMatch) continue;
      let exe = "";
      try {
        exe = readlinkSync(`/proc/${entry}/exe`);
      } catch (err) {
        if (err && err.code !== "ENOENT" && err.code !== "ESRCH" && err.code !== "EACCES" && err.code !== "EPERM") {
          throw new Error(`FAIL: unexpected error reading /proc/${entry}/exe: ${err.message}`);
        }
      }
      let cmdline0 = "";
      try {
        const raw = readFileSync(`/proc/${entry}/cmdline`);
        const nul = raw.indexOf(0);
        cmdline0 = (nul >= 0 ? raw.subarray(0, nul) : raw).toString("utf8");
      } catch (err) {
        if (err && err.code !== "ENOENT" && err.code !== "ESRCH") {
          throw new Error(`FAIL: unexpected error reading /proc/${entry}/cmdline: ${err.message}`);
        }
      }
      rows.push({
        pid,
        ppid: Number(ppidMatch[1]),
        name: nameMatch ? nameMatch[1].trim() : "",
        exe,
        cmdline0,
      });
    }
  } else if (platform === "win32") {
    const ps = spawnSync(
      "powershell",
      [
        "-NoProfile",
        "-Command",
        "Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,Name,ExecutablePath,CommandLine | ConvertTo-Json -Compress",
      ],
      { encoding: "utf8", timeout: SYNC_CMD_TIMEOUT_MS },
    );
    if (ps.error || ps.status !== 0 || !ps.stdout || !ps.stdout.trim()) {
      throw new Error(
        `FAIL: Windows process enumeration failed (status=${ps.status}, err=${ps.error?.message || ps.stderr || "empty stdout"})`,
      );
    }
    let parsed;
    try {
      parsed = JSON.parse(ps.stdout.trim());
    } catch (err) {
      throw new Error(`FAIL: Windows process table JSON parse failed: ${err.message}`);
    }
    const arr = Array.isArray(parsed) ? parsed : [parsed];
    for (const row of arr) {
      if (!row) continue;
      const cmdLine = String(row.CommandLine || "").trim();
      const firstToken = cmdLine.startsWith('"')
        ? cmdLine.slice(1, Math.max(1, cmdLine.indexOf('"', 1)))
        : cmdLine.split(/\s+/)[0] || "";
      rows.push({
        pid: Number(row.ProcessId),
        ppid: Number(row.ParentProcessId),
        name: String(row.Name || ""),
        exe: String(row.ExecutablePath || ""),
        cmdline0: firstToken,
      });
    }
  } else {
    const r = spawnSync("ps", ["-eo", "pid=,ppid=,comm=,args="], {
      encoding: "utf8",
      timeout: SYNC_CMD_TIMEOUT_MS,
    });
    if (r.error || r.status !== 0 || !r.stdout || !r.stdout.trim()) {
      throw new Error(
        `FAIL: POSIX ps process enumeration failed (status=${r.status}, err=${r.error?.message || r.stderr || "empty stdout"})`,
      );
    }
    for (const line of r.stdout.split("\n")) {
      const m = /^\s*(\d+)\s+(\d+)\s+(\S+)\s*(.*)$/.exec(line);
      if (!m) continue;
      const argsStr = m[4].trim();
      const firstArg = argsStr.split(/\s+/)[0] || "";
      rows.push({
        pid: Number(m[1]),
        ppid: Number(m[2]),
        name: m[3],
        exe: m[3],
        cmdline0: firstArg,
      });
    }
  }
  if (rows.length === 0) {
    throw new Error(`FAIL: process enumeration returned 0 rows on ${platform}`);
  }
  return rows;
}

/** Continuous fail-closed zero-Node monitor covering the entire lifetime of `hostPid`. */
export function startHostProcessMonitor(hostPid, { pollMs = 200, snapshotFn = captureProcessTableSync } = {}) {
  let stopped = false;
  let snapshotsTaken = 0;
  const nodeHits = new Set();
  const monitorErrors = [];

  const sampleOnce = () => {
    try {
      const rows = snapshotFn();
      snapshotsTaken += 1;
      for (const hit of findDescendantNodeProcesses(hostPid, rows)) {
        nodeHits.add(hit);
      }
    } catch (err) {
      monitorErrors.push(err instanceof Error ? err.message : String(err));
    }
  };

  // Take an immediate synchronous sample before arming the interval.
  sampleOnce();
  const timer = setInterval(() => {
    if (!stopped) sampleOnce();
  }, pollMs);
  if (typeof timer.unref === "function") timer.unref();

  return {
    sampleNow() {
      sampleOnce();
    },
    stop() {
      if (!stopped) {
        stopped = true;
        clearInterval(timer);
        sampleOnce();
      }
      return {
        snapshots_taken: snapshotsTaken,
        node_hits: [...nodeHits],
        monitor_errors: [...monitorErrors],
      };
    },
  };
}

/** Encode an unmasked RFC 6455 server->client WebSocket frame. */
function wsEncodeFrame(opcode, payloadBuf) {
  const len = payloadBuf.length;
  let head;
  if (len < 126) {
    head = Buffer.from([0x80 | opcode, len]);
  } else if (len < 65536) {
    head = Buffer.alloc(4);
    head[0] = 0x80 | opcode;
    head[1] = 126;
    head.writeUInt16BE(len, 2);
  } else {
    head = Buffer.alloc(10);
    head[0] = 0x80 | opcode;
    head[1] = 127;
    head.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([head, payloadBuf]);
}

function wsSendText(socket, obj) {
  if (socket.destroyed) return;
  socket.write(wsEncodeFrame(0x1, Buffer.from(JSON.stringify(obj), "utf8")));
}

/** Minimal RFC 6455 WebSocket server (pure Node http+crypto, zero deps). */
function startMockSalixWs({ pubJwk, log }) {
  let connSeq = 0;
  const registrations = [];
  const sockets = new Set();
  const waiters = [];

  const server = http.createServer((_req, res) => {
    res.writeHead(404);
    res.end("ws only");
  });

  server.on("upgrade", (req, socket, head) => {
    const auth = req.headers["authorization"] || "";
    if (auth !== `Bearer ${CONNECTOR_TOKEN}`) {
      log(`[mock-salix] rejected upgrade with bad auth: ${auth}`);
      socket.write("HTTP/1.1 401 Unauthorized\r\n\r\n");
      socket.destroy();
      return;
    }
    const key = req.headers["sec-websocket-key"];
    const accept = crypto.createHash("sha1").update(String(key) + WS_GUID).digest("base64");
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\n" +
        "Upgrade: websocket\r\n" +
        "Connection: Upgrade\r\n" +
        `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );

    sockets.add(socket);
    connSeq += 1;
    const myGen = connSeq;
    const runId = `run_e2e_${myGen}`;
    const challenge = `chal_e2e_${myGen}_${crypto.randomBytes(6).toString("hex")}`;
    log(`[mock-salix] accepted WS gen=${myGen} url=${req.url}`);

    wsSendText(socket, {
      type: "connected",
      connector_run_id: runId,
      device_id: "dev_e2e_1",
      connector_id: "conn_e2e_1",
      owner_user_id: "u_e2e",
      connection_generation: myGen,
      binary_streams: true,
      credential_renewal: false,
      relay_challenge: challenge,
    });

    let buf = head && head.length > 0 ? Buffer.from(head) : Buffer.alloc(0);

    const handleFrame = (opcode, payload) => {
      if (opcode === 0x8) {
        if (!socket.destroyed) {
          socket.write(wsEncodeFrame(0x8, Buffer.alloc(0)));
          socket.end();
        }
        return;
      }
      if (opcode === 0x9) {
        if (!socket.destroyed) socket.write(wsEncodeFrame(0xa, payload));
        return;
      }
      if (opcode === 0xa || opcode === 0x2) {
        return;
      }
      if (opcode !== 0x1) return;
      let msg;
      try {
        msg = JSON.parse(payload.toString("utf8"));
      } catch {
        return;
      }
      if (msg.type === "heartbeat") {
        wsSendText(socket, { type: "heartbeat" });
        return;
      }
      if (msg.type === "request") {
        if (msg.method === "relay_register") {
          const p = msg.params || {};
          const endpointId = String(p.endpoint_id || "");
          const sig = String(p.signature || "");
          const meshFlag = p.mesh;
          const expectedMsg = `comma-salix-relay-v1:${runId}:${challenge}`;
          const sigOk = /^[0-9a-f]{64}$/.test(endpointId) && verifyEd25519HexPub(endpointId, expectedMsg, sig);
          const reg = { gen: myGen, runId, endpointId, mesh: meshFlag, sigOk };
          registrations.push(reg);
          log(
            `[mock-salix] relay_register gen=${myGen} endpoint_id=${endpointId} mesh=${JSON.stringify(meshFlag)} sig_ok=${sigOk}`,
          );
          wsSendText(socket, {
            id: msg.id,
            type: "response",
            result: {
              mesh_seq: 1,
              mesh: {
                workspace: "ws_1",
                workspace_was: [],
                grant_keys: {
                  keys: [
                    {
                      kid: "k-e2e-1",
                      kty: "OKP",
                      crv: "Ed25519",
                      x: pubJwk.x,
                    },
                  ],
                },
                revocations: [],
                owner: "u_e2e",
                relay_urls: [],
              },
            },
          });
          while (waiters.length > 0) {
            const w = waiters.shift();
            w(reg);
          }
          return;
        }
        wsSendText(socket, { id: msg.id, type: "response", result: { ok: true } });
      }
    };

    const parseLoop = () => {
      while (buf.length >= 2) {
        const b0 = buf[0];
        const b1 = buf[1];
        const opcode = b0 & 0x0f;
        const masked = (b1 & 0x80) !== 0;
        let len = b1 & 0x7f;
        let off = 2;
        if (len === 126) {
          if (buf.length < 4) return;
          len = buf.readUInt16BE(2);
          off = 4;
        } else if (len === 127) {
          if (buf.length < 10) return;
          len = Number(buf.readBigUInt64BE(2));
          off = 10;
        }
        const maskLen = masked ? 4 : 0;
        if (buf.length < off + maskLen + len) return;
        const maskKey = masked ? buf.subarray(off, off + 4) : null;
        const raw = buf.subarray(off + maskLen, off + maskLen + len);
        const payload = Buffer.alloc(len);
        if (maskKey) {
          for (let i = 0; i < len; i++) payload[i] = raw[i] ^ maskKey[i & 3];
        } else {
          raw.copy(payload);
        }
        buf = buf.subarray(off + maskLen + len);
        handleFrame(opcode, payload);
      }
    };

    socket.on("data", (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      parseLoop();
    });
    const hbTimer = setInterval(() => {
      if (socket.destroyed) {
        clearInterval(hbTimer);
        return;
      }
      wsSendText(socket, { type: "heartbeat" });
    }, 15000);
    socket.on("close", () => {
      clearInterval(hbTimer);
      sockets.delete(socket);
    });
    socket.on("error", () => {
      clearInterval(hbTimer);
      sockets.delete(socket);
    });
    parseLoop();
  });

  return new Promise((resolveReady, rejectReady) => {
    server.on("error", rejectReady);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      resolveReady({
        port,
        url: `ws://127.0.0.1:${port}`,
        registrations,
        waitForRegistration(afterCount, timeoutMs) {
          if (registrations.length > afterCount) {
            return Promise.resolve(registrations[afterCount]);
          }
          return new Promise((res, rej) => {
            const t = setTimeout(
              () => rej(new Error(`timed out waiting for relay_register #${afterCount + 1}`)),
              timeoutMs,
            );
            const check = (reg) => {
              if (registrations.length > afterCount) {
                clearTimeout(t);
                res(registrations[afterCount]);
              } else {
                waiters.push(check);
              }
            };
            waiters.push(check);
          });
        },
        close() {
          for (const s of sockets) s.destroy();
          return new Promise((r) => server.close(() => r()));
        },
      });
    });
  });
}

/** Mock Comma HTTP API signing REAL Ed25519 JWTs for `POST /v1/comma/workspaces/ws_1/station-credential`. */
function startMockCommaApi({ privateKey, log }) {
  const issued = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const bodyStr = Buffer.concat(chunks).toString("utf8");
      const target = req.url || "/";
      const method = req.method || "GET";
      const auth = req.headers["authorization"] || "";
      const product = target.startsWith("/v1/comma/") && !target.startsWith("/v1/comma/auth/");

      const jsonRes = (status, obj) => {
        const txt = JSON.stringify(obj);
        res.writeHead(status, {
          "content-type": "application/json",
          "content-length": Buffer.byteLength(txt),
          connection: "close",
        });
        res.end(txt);
      };

      if (product && auth !== `Bearer ${BEARER}`) {
        return jsonRes(401, { error: "unauthorized" });
      }
      if (target === "/v1/comma/auth/email/login") {
        return jsonRes(200, { challenge_id: "ch_e2e", expires_in: 600 });
      }
      if (target === "/v1/comma/auth/email/verify") {
        return jsonRes(200, {
          expires_at: 2000000000,
          session_id: "s_e2e",
          token: BEARER,
          user: { id: "u_e2e", email: "lin@example.com" },
        });
      }
      if (target === "/v1/comma/me/profile") {
        return jsonRes(200, { id: "u_e2e", email: "lin@example.com", name: "Lin" });
      }
      if (target === "/v1/comma/workspaces") {
        return jsonRes(200, { data: [{ group_id: "g_1", id: "ws_1", name: "Lin" }] });
      }
      if (target === "/v1/comma/me/bootstrap") {
        return jsonRes(200, { status: "ready", workspace: { group_id: "g_1", id: "ws_1", name: "Lin" } });
      }
      if (target.startsWith("/v1/comma/groups/g_1/conversations")) {
        return jsonRes(200, { data: [] });
      }
      if (target.startsWith("/v1/comma/groups/g_1/station-tasks")) {
        return jsonRes(200, { tasks: [] });
      }
      if (target === "/v1/comma/stations/me") {
        return jsonRes(200, { user: { id: "u_e2e" }, workspaces: [], relay_urls: [] });
      }
      if (method === "POST" && target === "/v1/comma/workspaces/ws_1/station-credential") {
        let parsed = {};
        try {
          parsed = JSON.parse(bodyStr);
        } catch {
          return jsonRes(400, { error: "bad_json" });
        }
        const device = String(parsed.device || "");
        if (!device) {
          return jsonRes(400, { error: "device" });
        }
        const nowSec = Math.floor(Date.now() / 1000);
        const idx = issued.length;
        // Call 0: real short-lived Ed25519 JWT (exp = now + 4s) while API reports expires_at = now + 3600
        // so comma_core caches it, passes initial handshake, and after ~5.5s real host_main rejects it
        // as genuinely expired, triggering real comma_core renewal (Call 1, exp = now + 3600).
        const jwtTtl = idx === 0 ? 4 : 3600;
        const exp = nowSec + jwtTtl;
        const cred = signMemberJwt(privateKey, "k-e2e-1", {
          iss: "comma",
          ws: "ws_1",
          device,
          sub: "u_e2e",
          email: "lin@example.com",
          name: "Lin",
          role: "owner",
          sid: "s_e2e",
          iat: nowSec,
          exp,
        });
        issued.push({ idx, device, iat: nowSec, exp, ttl: jwtTtl });
        log(
          `[mock-api] POST /station-credential #${idx + 1} device=${device.slice(0, 12)}... jwt_ttl=${jwtTtl}s exp=${exp}`,
        );
        return jsonRes(200, { credential: cred, expires_at: nowSec + 3600 });
      }
      if (target.includes("/events")) {
        res.writeHead(200, {
          "content-type": "text/event-stream",
          "transfer-encoding": "chunked",
        });
        setTimeout(() => res.end(), 200);
        return;
      }
      return jsonRes(404, { error: "not_found" });
    });
  });

  return new Promise((resolveReady, rejectReady) => {
    server.on("error", rejectReady);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      resolveReady({
        port,
        url: `http://127.0.0.1:${port}`,
        issued,
        close() {
          return new Promise((r) => server.close(() => r()));
        },
      });
    });
  });
}

function canonicalizeIpv6Groups(ip) {
  let addr = ip;
  const lastColon = addr.lastIndexOf(":");
  if (lastColon >= 0 && addr.slice(lastColon + 1).includes(".")) {
    const v4Part = addr.slice(lastColon + 1);
    const octets = v4Part.split(".").map((n) => Number(n));
    if (octets.length !== 4 || octets.some((o) => !Number.isInteger(o) || o < 0 || o > 255)) {
      return null;
    }
    const hi = ((octets[0] << 8) | octets[1]).toString(16);
    const lo = ((octets[2] << 8) | octets[3]).toString(16);
    addr = `${addr.slice(0, lastColon + 1)}${hi}:${lo}`;
  }
  const halves = addr.split("::");
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(":") : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
  const missing = halves.length === 2 ? 8 - (left.length + right.length) : 0;
  if (missing < 0 || (halves.length === 1 && left.length !== 8)) return null;
  const full = [...left, ...Array(missing).fill("0"), ...right];
  if (full.length !== 8) return null;
  const groups = full.map((g) => parseInt(g, 16));
  if (groups.some((n) => !Number.isInteger(n) || n < 0 || n > 0xffff)) return null;
  return groups;
}

function parseWindowsUdpAddr(token) {
  const m4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3}):(\d+)$/.exec(token);
  if (m4) {
    const octets = [Number(m4[1]), Number(m4[2]), Number(m4[3]), Number(m4[4])];
    const port = Number(m4[5]);
    if (octets.some((o) => o < 0 || o > 255) || !Number.isInteger(port) || port < 0 || port > 65535) {
      return null;
    }
    return { family: 4, ip: octets.join("."), port, isWildcard: false, isLoopback: false };
  }
  const m6 = /^\[([^\]]+)\]:(\d+)$/.exec(token);
  if (m6) {
    const rawIp = m6[1];
    const port = Number(m6[2]);
    if (!Number.isInteger(port) || port < 0 || port > 65535) {
      return null;
    }
    const pct = rawIp.indexOf("%");
    let baseIp = rawIp;
    if (pct >= 0) {
      baseIp = rawIp.slice(0, pct);
      const zone = rawIp.slice(pct + 1);
      if (!/^[0-9A-Za-z._-]+$/.test(zone)) {
        return null;
      }
    }
    if (!isIPv6(baseIp)) {
      return null;
    }
    const groups = canonicalizeIpv6Groups(baseIp);
    if (!groups) {
      return null;
    }
    const isWildcard = groups.every((g) => g === 0);
    const isLoopback = groups.slice(0, 7).every((g) => g === 0) && groups[7] === 1;
    return { family: 6, ip: baseIp, port, isWildcard, isLoopback };
  }
  return null;
}

function parseWindowsTasklistCsvRow(line) {
  const m = /^"((?:[^"]|"")*)","(\d+)","((?:[^"]|"")*)","(\d+)","((?:[^"]|"")*)"$/.exec(line);
  if (!m) return null;
  return {
    image: m[1].replace(/""/g, '"'),
    pid: Number(m[2]),
    sessionName: m[3].replace(/""/g, '"'),
    sessionNum: Number(m[4]),
    memUsage: m[5].replace(/""/g, '"'),
  };
}

function parseLinuxProcNetUdpTable(text, { pid, proto, isV6, inodes, v4, v6 }) {
  const lines = String(text ?? "").split(/\r?\n/);
  if (!/\blocal_address\b/.test(lines[0] || "")) {
    throw new Error(`FAIL: unexpected /proc/${pid}/net/${proto} header`);
  }
  const addrRe = isV6 ? /^[0-9A-Fa-f]{32}:[0-9A-Fa-f]{4}$/ : /^[0-9A-Fa-f]{8}:[0-9A-Fa-f]{4}$/;
  for (const line of lines.slice(1)) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const cols = trimmed.split(/\s+/);
    const validRow =
      cols.length === 13 &&
      /^\d+:$/.test(cols[0]) &&
      addrRe.test(cols[1]) &&
      addrRe.test(cols[2]) &&
      /^[0-9A-Fa-f]{2}$/.test(cols[3]) &&
      /^[0-9A-Fa-f]{8}:[0-9A-Fa-f]{8}$/.test(cols[4]) &&
      /^[0-9A-Fa-f]{2}:[0-9A-Fa-f]{8}$/.test(cols[5]) &&
      /^[0-9A-Fa-f]{8}$/.test(cols[6]) &&
      /^\d+$/.test(cols[7]) &&
      /^\d+$/.test(cols[8]) &&
      /^\d+$/.test(cols[9]) &&
      /^\d+$/.test(cols[10]) &&
      /^[0-9A-Fa-f]+$/.test(cols[11]) &&
      /^\d+$/.test(cols[12]);
    if (!validRow) {
      throw new Error(`FAIL: malformed /proc/${pid}/net/${proto} row: ${trimmed}`);
    }
    const inode = cols[9];
    if (!inodes.has(inode)) continue;
    const [ipHexRaw, portHex] = cols[1].split(":");
    const ipHex = ipHexRaw.toUpperCase();
    const port = parseInt(portHex, 16);
    if (port <= 0 || port === 5353) continue;
    if (!isV6) {
      if (ipHex === "00000000" || ipHex === "0100007F") {
        v4.add(`127.0.0.1:${port}`);
      }
    } else if (ipHex === "00000000000000000000000000000000") {
      v4.add(`127.0.0.1:${port}`);
      v6.add(`[::1]:${port}`);
    } else if (ipHex === "00000000000000000000000001000000") {
      v6.add(`[::1]:${port}`);
    }
  }
}

/** Fail-closed async discovery of direct loopback UDP addr(s) owned by `pid` across Linux, macOS, and Windows. */
export async function findBoundUdpAddrs(
  pid,
  {
    platform = process.platform,
    readdir = readdirAsync,
    readlink = readlinkAsync,
    readFile = readFileAsync,
    execCmd = runExecFileAsync,
  } = {},
) {
  const v4 = new Set();
  const v6 = new Set();
  if (platform === "linux") {
    let fdEntries;
    try {
      fdEntries = await readdir(`/proc/${pid}/fd`);
    } catch (err) {
      throw new Error(`FAIL: failed to read /proc/${pid}/fd for UDP check: ${err.message}`);
    }
    const inodes = new Set();
    for (const fd of fdEntries) {
      try {
        const target = await readlink(`/proc/${pid}/fd/${fd}`);
        const m = /^socket:\[(\d+)\]$/.exec(target);
        if (m) inodes.add(m[1]);
      } catch (err) {
        if (err && (err.code === "ENOENT" || err.code === "ESRCH")) continue;
        throw new Error(`FAIL: failed to readlink /proc/${pid}/fd/${fd}: ${err.message}`);
      }
    }
    let udpText;
    try {
      udpText = await readFile(`/proc/${pid}/net/udp`, "utf8");
    } catch (err) {
      throw new Error(`FAIL: failed to read /proc/${pid}/net/udp for UDP check: ${err.message}`);
    }
    parseLinuxProcNetUdpTable(udpText, { pid, proto: "udp", isV6: false, inodes, v4, v6 });

    let udp6Text = null;
    try {
      udp6Text = await readFile(`/proc/${pid}/net/udp6`, "utf8");
    } catch (err) {
      if (!err || err.code !== "ENOENT") {
        throw new Error(`FAIL: failed to read /proc/${pid}/net/udp6 for UDP check: ${err?.message || err}`);
      }
    }
    if (udp6Text !== null) {
      parseLinuxProcNetUdpTable(udp6Text, { pid, proto: "udp6", isV6: true, inodes, v4, v6 });
    }
  } else if (platform === "darwin") {
    const r = await execCmd("lsof", ["-nP", "-a", "-p", String(pid), "-iUDP"], {
      encoding: "utf8",
      timeout: SYNC_CMD_TIMEOUT_MS,
    });
    if (r.error || (r.status !== 0 && r.status !== 1) || (r.status === 1 && r.stderr && r.stderr.trim())) {
      throw new Error(
        `FAIL: macOS lsof UDP inspection failed (status=${r.status}, err=${r.error?.message || r.stderr || "unknown"})`,
      );
    }
    for (const line of (r.stdout || "").split("\n")) {
      const m = /\bUDP\s+(?:\*|127\.0\.0\.1|0\.0\.0\.0):(\d+)\b/.exec(line);
      if (m) {
        const port = Number(m[1]);
        if (port > 0 && port !== 5353) v4.add(`127.0.0.1:${port}`);
      }
    }
  } else if (platform === "win32") {
    const targetPid = Number(pid);
    for (const proto of ["UDP", "UDPv6"]) {
      const r = await execCmd("netstat", ["-ano", "-p", proto], {
        encoding: "utf8",
        timeout: SYNC_CMD_TIMEOUT_MS,
      });
      if (r.error || r.status !== 0 || !r.stdout || !r.stdout.trim()) {
        throw new Error(
          `FAIL: Windows netstat -ano -p ${proto} failed (status=${r.status}, err=${r.error?.message || r.stderr || "empty stdout"})`,
        );
      }
      let sawColumnHeader = false;
      for (const line of r.stdout.split(/\r?\n/)) {
        const trimmed = line.trim();
        if (!trimmed) continue;
        if (!sawColumnHeader && (/^Active Connections$/i.test(trimmed) || /^活动连接$/u.test(trimmed))) {
          continue;
        }
        if (/^(?:Proto|协议)\s+.+\bPID$/iu.test(trimmed)) {
          sawColumnHeader = true;
          continue;
        }
        if (!sawColumnHeader) {
          throw new Error(`FAIL: Windows netstat -ano -p ${proto} returned unparseable output without PID header`);
        }
        const cols = trimmed.split(/\s+/);
        if (cols.length !== 4 || !/^UDP$/i.test(cols[0]) || !/^\d+$/.test(cols[3])) {
          throw new Error(`FAIL: malformed Windows netstat -ano -p ${proto} row: ${trimmed}`);
        }
        const local = parseWindowsUdpAddr(cols[1]);
        if (!local) {
          throw new Error(`FAIL: malformed Windows netstat -ano -p ${proto} local address: ${trimmed}`);
        }
        if (cols[2] !== "*:*" && !parseWindowsUdpAddr(cols[2])) {
          throw new Error(`FAIL: malformed Windows netstat -ano -p ${proto} foreign address: ${trimmed}`);
        }
        if (Number(cols[3]) !== targetPid) continue;
        if (local.port <= 0 || local.port === 5353) continue;
        if (local.family === 4 && (local.ip === "0.0.0.0" || local.ip === "127.0.0.1")) {
          v4.add(`127.0.0.1:${local.port}`);
        } else if (local.family === 6 && (local.isWildcard || local.isLoopback)) {
          v6.add(`[::1]:${local.port}`);
        }
      }
      if (!sawColumnHeader) {
        throw new Error(`FAIL: Windows netstat -ano -p ${proto} returned unparseable output without PID header`);
      }
    }
  } else {
    throw new Error(`FAIL: unsupported platform for UDP socket inspection: ${platform}`);
  }
  return [...v4, ...v6];
}

/** OS-level liveness verification for `pid` (catches exited and zombie/dead processes). */
export async function isHostPidAliveOs(
  pid,
  {
    platform = process.platform,
    readFile = readFileAsync,
    execCmd = runExecFileAsync,
    child = null,
  } = {},
) {
  if (child && (child.exitCode !== null || child.signalCode !== null)) {
    return {
      alive: false,
      reason: `child exited (code=${child.exitCode}, signal=${child.signalCode})`,
    };
  }
  if (platform === "linux") {
    let statText;
    try {
      statText = await readFile(`/proc/${pid}/stat`, "utf8");
    } catch (err) {
      if (err && (err.code === "ENOENT" || err.code === "ESRCH")) {
        return { alive: false, reason: `/proc/${pid}/stat missing (${err.code})` };
      }
      throw new Error(`FAIL: failed to read /proc/${pid}/stat for OS liveness check: ${err?.message || err}`);
    }
    const rparen = statText.lastIndexOf(")");
    const rest = rparen >= 0 ? statText.slice(rparen + 1).trim() : "";
    const state = rest.split(/\s+/)[0] || "";
    if (!state) {
      throw new Error(`FAIL: unparseable /proc/${pid}/stat: ${statText.trim()}`);
    }
    if (state === "Z" || state === "X" || state === "x") {
      return { alive: false, reason: `linux process state=${state}` };
    }
    return { alive: true, state };
  }
  if (platform === "win32") {
    const r = await execCmd("tasklist", ["/FI", `PID eq ${pid}`, "/FO", "CSV", "/NH"], {
      encoding: "utf8",
      timeout: SYNC_CMD_TIMEOUT_MS,
    });
    if (r.error || r.status !== 0) {
      throw new Error(
        `FAIL: Windows tasklist liveness check failed for pid=${pid} (status=${r.status}, err=${r.error?.message || r.stderr || "unknown"})`,
      );
    }
    if (child && (child.exitCode !== null || child.signalCode !== null)) {
      return {
        alive: false,
        reason: `child exited during tasklist check (code=${child.exitCode}, signal=${child.signalCode})`,
      };
    }
    const targetPid = Number(pid);
    const matched = (r.stdout || "")
      .split(/\r?\n/)
      .map((line) => parseWindowsTasklistCsvRow(line.trim()))
      .some((row) => row && row.pid === targetPid);
    if (!matched) {
      return { alive: false, reason: `Windows tasklist reports pid=${pid} not running` };
    }
    return { alive: true, state: "running" };
  }
  const r = await execCmd("ps", ["-o", "stat=", "-p", String(pid)], {
    encoding: "utf8",
    timeout: SYNC_CMD_TIMEOUT_MS,
  });
  if (r.error || (r.status !== 0 && r.status !== 1) || (r.status === 1 && r.stderr && r.stderr.trim())) {
    throw new Error(
      `FAIL: POSIX ps liveness check failed for pid=${pid} (status=${r.status}, err=${r.error?.message || r.stderr || "unknown"})`,
    );
  }
  const state = (r.stdout || "").trim();
  if (r.status === 1 || !state) {
    return { alive: false, reason: `ps reports pid=${pid} not running` };
  }
  if (/^[ZX]/i.test(state)) {
    return { alive: false, reason: `posix process state=${state}` };
  }
  return { alive: true, state };
}

/** Async Stage E negative-control UDP absence probes with exit-event listening and OS-level liveness checks. */
export async function probeNegativeControlUdpAbsence({
  hostProc,
  probeDelaysMs = [500, 700],
  findUdpAddrs = findBoundUdpAddrs,
  checkOsAlive = isHostPidAliveOs,
  sleepFn = sleep,
}) {
  let exitedEarly = null;
  const onExit = (code, signal) => {
    exitedEarly = { code, signal };
  };
  if (hostProc?.child && typeof hostProc.child.once === "function") {
    hostProc.child.once("exit", onExit);
  }

  const assertStillAlive = async (phaseLabel) => {
    if (exitedEarly) {
      throw new Error(
        `FAIL: negative control host_main exited ${phaseLabel} (code=${exitedEarly.code}, signal=${exitedEarly.signal})`,
      );
    }
    if (hostProc.child.exitCode !== null || hostProc.child.signalCode !== null) {
      throw new Error(
        `FAIL: negative control host_main exited ${phaseLabel} (code=${hostProc.child.exitCode}, signal=${hostProc.child.signalCode})`,
      );
    }
    const osAlive = await checkOsAlive(hostProc.pid, { child: hostProc.child });
    if (!osAlive || osAlive.alive !== true) {
      throw new Error(
        `FAIL: negative control host_main not alive ${phaseLabel}: ${osAlive?.reason || "unknown"}`,
      );
    }
    if (exitedEarly) {
      throw new Error(
        `FAIL: negative control host_main exited ${phaseLabel} (code=${exitedEarly.code}, signal=${exitedEarly.signal})`,
      );
    }
  };

  try {
    let maxNegUdp = 0;
    for (let idx = 0; idx < probeDelaysMs.length; idx += 1) {
      const roundIdx = idx + 1;
      const delayMs = probeDelaysMs[idx];
      if (delayMs > 0) {
        if (hostProc.exited && typeof hostProc.exited.then === "function") {
          await Promise.race([sleepFn(delayMs), hostProc.exited]);
        } else {
          await sleepFn(delayMs);
        }
      }
      await assertStillAlive(`before UDP absence probe round ${roundIdx}`);
      const negUdpAddrs = await findUdpAddrs(hostProc.pid);
      await assertStillAlive(`during UDP absence probe round ${roundIdx}`);
      maxNegUdp = Math.max(maxNegUdp, negUdpAddrs.length);
      if (negUdpAddrs.length > 0) {
        throw new Error(
          `FAIL: negative control host_main bound direct mesh UDP socket(s) on probe round ${roundIdx}: ${negUdpAddrs.join(", ")}`,
        );
      }
    }
    return {
      probe_rounds: probeDelaysMs.length,
      host_alive_before_and_after: true,
      udp_addrs_count: maxNegUdp,
    };
  } finally {
    if (hostProc?.child && typeof hostProc.child.off === "function") {
      hostProc.child.off("exit", onExit);
    } else if (hostProc?.child && typeof hostProc.child.removeListener === "function") {
      hostProc.child.removeListener("exit", onExit);
    }
  }
}

async function waitForUdpAddr(pid, timeoutMs, findUdpAddrs = findBoundUdpAddrs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const addrs = await findUdpAddrs(pid);
    if (addrs.length > 0) return addrs[0];
    await sleep(150);
  }
  throw new Error(`timed out waiting for host_main (pid=${pid}) to bind a UDP socket`);
}

function resolveRunnablePython3() {
  const candidates = [];
  if (process.platform === "win32") {
    const whereRes = spawnSync("where", ["python"], { encoding: "utf8", timeout: SYNC_CMD_TIMEOUT_MS });
    for (const line of (whereRes.stdout || "").split(/\r?\n/)) {
      const trimmed = line.trim();
      if (trimmed && !/WindowsApps/i.test(trimmed)) candidates.push(trimmed);
    }
    candidates.push("python3", "python");
  } else {
    const whichRes = spawnSync("which", ["python3"], { encoding: "utf8", timeout: SYNC_CMD_TIMEOUT_MS });
    const found = (whichRes.stdout || "").trim();
    if (found) candidates.push(found);
    candidates.push("python3");
  }
  for (const cand of candidates) {
    const probe = spawnSync(
      cand,
      ["-c", "import sys; assert sys.version_info >= (3, 8); print(sys.executable)"],
      { encoding: "utf8", timeout: SYNC_CMD_TIMEOUT_MS },
    );
    const resolvedExe = (probe.stdout || "").trim().split(/\r?\n/)[0]?.trim() || "";
    if (!probe.error && probe.status === 0 && resolvedExe) {
      return resolvedExe;
    }
  }
  throw new Error(`FAIL: could not locate a runnable Python >= 3.8 binary (tried: ${candidates.join(", ")})`);
}

function makeFakeClaudeWrapper(dir) {
  const pySrc = resolve(HERE, "fake-claude-echo.py");
  if (!existsSync(pySrc)) {
    throw new Error(`missing fake-claude-echo.py at ${pySrc}`);
  }
  const pyDst = join(dir, "fake-claude-echo.py");
  writeFileSync(pyDst, readFileSync(pySrc));
  const pyBin = resolveRunnablePython3();
  if (process.platform === "win32") {
    const cmdPath = join(dir, "fake-claude-echo.cmd");
    writeFileSync(cmdPath, `@echo off\r\n"${pyBin}" "${pyDst}" %*\r\n`, "utf8");
    return cmdPath;
  } else {
    const shPath = join(dir, "fake-claude-echo.sh");
    writeFileSync(shPath, `#!/bin/sh\nexec "${pyBin}" "${pyDst}" "$@"\n`, "utf8");
    chmodSync(shPath, 0o755);
    return shPath;
  }
}

function writeStationFixtures(dataDir, salixUrl) {
  mkdirSync(join(dataDir, "connector", "instances"), { recursive: true });
  mkdirSync(join(dataDir, "homes", "local-model-claude"), { recursive: true });
  writeFileSync(
    join(dataDir, "config.json"),
    JSON.stringify(
      {
        profiles: [
          {
            id: "local-model-claude",
            name: "Local Claude",
            runtime: "claude",
            credential: "env",
            home: "homes/local-model-claude",
            model: "sonnet",
            models: ["sonnet", "opus"],
            workspaces: ["ws_1"],
          },
        ],
      },
      null,
      2,
    ),
    "utf8",
  );
  writeFileSync(
    join(dataDir, "connector", "instances", "device.json"),
    JSON.stringify(
      {
        connector: {
          server: salixUrl,
          connector_token: CONNECTOR_TOKEN,
          device: true,
          mesh: true,
          name: "e2e-pion-device",
          workspace_id: "ws_1",
        },
        comma: {
          workspace_id: "ws_1",
        },
      },
      null,
      2,
    ),
    "utf8",
  );
}

function isWindowsProcessNotFound(res) {
  const out = `${res?.stdout || ""}\n${res?.stderr || ""}`;
  return /not found|no running instance|找不到/i.test(out);
}

function terminateProcessTree(child, log) {
  if (process.platform === "win32") {
    const res = spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], {
      encoding: "utf8",
      timeout: SYNC_CMD_TIMEOUT_MS,
    });
    if (res.error) {
      throw new Error(`FAIL: taskkill spawn error for pid=${child.pid}: ${res.error.message}`);
    }
    if (res.status !== 0 && !isWindowsProcessNotFound(res)) {
      log(`[cleanup] taskkill non-zero for pid=${child.pid} (status=${res.status}): ${(res.stderr || res.stdout || "").trim()}`);
      throw new Error(`FAIL: taskkill failed for pid=${child.pid} (status=${res.status})`);
    }
    return;
  }
  try {
    process.kill(-child.pid, "SIGTERM");
  } catch {
    try {
      child.kill("SIGTERM");
    } catch {
      // already exited
    }
  }
}

function forceKillProcessTree(child) {
  if (process.platform === "win32") {
    const res = spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], {
      encoding: "utf8",
      timeout: SYNC_CMD_TIMEOUT_MS,
    });
    if (res.error || (res.status !== 0 && !isWindowsProcessNotFound(res))) {
      try {
        child.kill("SIGKILL");
      } catch {
        // ignore
      }
    }
    return;
  }
  try {
    process.kill(-child.pid, "SIGKILL");
  } catch {
    try {
      child.kill("SIGKILL");
    } catch {
      // ignore
    }
  }
}

function spawnHostMain({ hostBin, appDir, dataDir, homeDir, fakeClaudeBin, logPath, log, extraEnv = null }) {
  const env = buildHostMainEnv({
    baseEnv: process.env,
    fakeClaudeBin,
    homeDir,
    isolatedPathDir: dirname(fakeClaudeBin),
    platform: process.platform,
    extraEnv,
  });
  if (homeDir && process.platform === "win32") {
    mkdirSync(env.APPDATA, { recursive: true });
    mkdirSync(env.LOCALAPPDATA, { recursive: true });
  }

  const logFd = openSync(logPath, "a");
  const child = spawn(
    hostBin,
    ["run", "--app", appDir, "--data", dataDir, "--port", "0", "--instance-rescan-ms", "100"],
    {
      env,
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
      detached: process.platform !== "win32",
    },
  );
  const pump = (stream) => {
    stream.on("data", (buf) => {
      try {
        writeSync(logFd, buf);
      } catch {
        // ignore after close
      }
    });
  };
  pump(child.stdout);
  pump(child.stderr);

  let fdClosed = false;
  const closeFdOnce = () => {
    if (!fdClosed) {
      fdClosed = true;
      try {
        closeSync(logFd);
      } catch {
        // ignore
      }
    }
  };

  const exited = new Promise((res) => {
    child.on("exit", (code, signal) => {
      // Destroy stdio streams on exit so an orphaned child holding a pipe FD cannot hang cleanup.
      child.stdout?.destroy();
      child.stderr?.destroy();
      closeFdOnce();
      res({ code, signal });
    });
    child.on("error", (err) => {
      log(`[host_main] spawn error: ${err.message}`);
      closeFdOnce();
      res({ code: -1, signal: null, err });
    });
  });

  const stop = async () => {
    if (child.exitCode !== null || child.signalCode !== null) {
      return await exited;
    }
    terminateProcessTree(child, log);
    const done = await Promise.race([exited, sleep(5000).then(() => null)]);
    if (done) return done;
    forceKillProcessTree(child);
    const killed = await Promise.race([exited, sleep(5000).then(() => null)]);
    if (killed) return killed;
    child.stdout?.destroy();
    child.stderr?.destroy();
    closeFdOnce();
    return { code: -1, signal: "SIGKILL" };
  };

  return { child, pid: child.pid, exited, stop };
}

function runClientPhase({ clientBin, env, logPath, timeoutMs, log, onLine = null, onSpawn = null }) {
  return new Promise((resolveRun) => {
    const logFd = openSync(logPath, "w");
    let stdoutAll = "";
    let lineBuf = "";
    const child = spawn(clientBin, [], {
      env: { ...process.env, ...env },
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
      detached: process.platform !== "win32",
    });
    if (onSpawn) onSpawn(child);
    child.stdout.setEncoding("utf8").on("data", (txt) => {
      stdoutAll += txt;
      try {
        writeSync(logFd, txt);
      } catch {
        // ignore
      }
      process.stdout.write(txt);
      if (onLine) {
        lineBuf += txt;
        let nl;
        while ((nl = lineBuf.indexOf("\n")) >= 0) {
          const line = lineBuf.slice(0, nl).replace(/\r$/, "");
          lineBuf = lineBuf.slice(nl + 1);
          onLine(line);
        }
      }
    });
    child.stderr.setEncoding("utf8").on("data", (txt) => {
      try {
        writeSync(logFd, txt);
      } catch {
        // ignore
      }
      process.stderr.write(txt);
    });
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      log(`[client] timed out after ${timeoutMs} ms, killing pid=${child.pid}`);
      forceKillProcessTree(child);
    }, timeoutMs);

    let finished = false;
    const finish = (code, signal) => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      if (onLine && lineBuf.length > 0) {
        onLine(lineBuf.replace(/\r$/, ""));
        lineBuf = "";
      }
      child.stdout?.destroy();
      child.stderr?.destroy();
      try {
        closeSync(logFd);
      } catch {
        // ignore
      }
      resolveRun({ code: timedOut ? 124 : code ?? 1, signal, stdout: stdoutAll });
    };

    child.on("exit", (code, signal) => finish(code, signal));
    child.on("error", (err) => {
      log(`[client] spawn error: ${err.message}`);
      finish(1, null);
    });
  });
}

export async function runCorePionE2e(argv = process.argv.slice(2), overrides = {}) {
  const deps = {
    checkHostVersion: (hostBin) => spawnSync(hostBin, ["--version"], { encoding: "utf8", timeout: SYNC_CMD_TIMEOUT_MS }),
    makeFakeClaudeWrapper,
    writeStationFixtures,
    startMockSalixWs,
    startMockCommaApi,
    spawnHostMain,
    startHostProcessMonitor,
    waitForUdpAddr,
    runClientPhase,
    findBoundUdpAddrs,
    isHostPidAliveOs,
    sleepFn: sleep,
    ...overrides,
  };
  const [hostBinArg, clientBinArg, logsDirArg, ...args] = argv;
  const timeoutSecArg = args[0]?.startsWith("--") ? undefined : args.shift();
  const upgrade = args.length !== 0;
  const validPair = args.length === 2 && args[0] === "--phase2-host" && args[1]?.trim() && !args[1].startsWith("--");
  if (!hostBinArg || !clientBinArg || !logsDirArg || (upgrade && !validPair)) {
    throw new Error("usage: node run-core-pion-e2e.mjs <host_main_bin> <client_driver_bin> <logs_dir> [<timeout_sec>] [--phase2-host <candidate_bin>]");
  }
  const hostBin = resolve(hostBinArg);
  const phase2Host = upgrade ? resolve(args[1]) : hostBin;
  const clientBin = resolve(clientBinArg);
  const logsDir = resolve(logsDirArg);
  const totalTimeoutSec = Math.max(120, Number(timeoutSecArg) || 240);
  const totalTimeoutMs = totalTimeoutSec * 1000;
  const phaseTimeoutMs = Math.max(60, Math.floor(totalTimeoutSec / 2)) * 1000;
  const reportPath = join(logsDir, "core-pion-e2e-report.json");

  mkdirSync(logsDir, { recursive: true });
  const runDir = join(logsDir, "runtime");
  rmSync(runDir, { recursive: true, force: true });
  const dataDir = join(runDir, "data");
  const appDir = join(runDir, "app");
  // Both packaged executables are station/comma-station-pion.exe under their own --app.
  const phase1App = upgrade ? dirname(dirname(hostBin)) : appDir;
  const phase2App = upgrade ? dirname(dirname(phase2Host)) : appDir;
  const binDir = join(runDir, "bin");
  const homeDir = join(runDir, "home");
  if (!upgrade) mkdirSync(appDir, { recursive: true });
  mkdirSync(binDir, { recursive: true });
  mkdirSync(homeDir, { recursive: true });

  const report = {
    schema_version: 2,
    ok: false,
    platform: process.platform,
    arch: process.arch,
    host_bin: hostBin,
    upgrade_drill: upgrade ? {
      entrypoint: "direct host_main (same build, shared --data)",
      phase1_host_path: hostBin,
      phase2_host_path: phase2Host,
      legacy_5_present_phase1: false,
      legacy_5_stripped_phase2: false,
      handover_ok: false,
    } : null,
    stripped_env_vars: [...STRIPPED_HOST_ENV_VARS],
    host_version: "",
    positive: {
      ok: false,
      endpoint_id: "",
      endpoint_id_persisted: false,
      conv: "",
      phase1_initial_creds_issued: 0,
      phase1_renewed_creds_issued: 0,
      phase1_creds_issued: 0,
      phase1_credential_expired_observed: false,
      phase1_renewal_causal_ok: false,
      phase2_creds_issued: 0,
      total_creds_issued: 0,
      phase1_registrations: 0,
      phase2_registrations: 0,
      total_registrations: 0,
      monitor_mode: "sampled_200ms",
      sampled_node_hits: 0,
      monitor_snapshots: 0,
      monitor_errors: [],
    },
    negative_control: {
      ok: false,
      env_override: "COMMA_STATION_MESH_EXPERIMENTAL=0",
      observed_mesh: null,
      sig_ok: false,
      probe_rounds: 0,
      host_alive_before_and_after: false,
      udp_addrs_count: -1,
      rejected_reason: "",
    },
    error: null,
  };

  const harnessLog = openSync(join(logsDir, "harness.log"), "w");
  const log = (msg) => {
    const line = `[${new Date().toISOString()}] ${msg}\n`;
    try {
      writeSync(harnessLog, line);
    } catch {
      // ignore
    }
    process.stdout.write(line);
  };

  const ver = deps.checkHostVersion(hostBin);
  report.host_version = (ver.stdout || ver.stderr || "").trim();
  log(`host_main --version (exit=${ver.status}): ${report.host_version}`);
  if (ver.error || ver.status !== 0 || !String(ver.stdout || "").includes("comma-station-pion")) {
    report.error = `unexpected host_main --version output: ${ver.stdout} ${ver.stderr} ${ver.error?.message || ""}`;
    writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`, "utf8");
    throw new Error(report.error);
  }

  const fakeClaudeBin = deps.makeFakeClaudeWrapper(binDir);
  const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
  const pubJwk = publicKey.export({ format: "jwk" });

  const salix = await deps.startMockSalixWs({ pubJwk, log });
  const api = await deps.startMockCommaApi({ privateKey, log });
  log(`mock Salix WS on ${salix.url}; mock Comma API on ${api.url}`);

  deps.writeStationFixtures(dataDir, salix.url);

  let hostProc = null;
  let activeClientChild = null;
  let hostMonitor = null;
  const globalDeadlineTimer = setTimeout(() => {
    report.error = `FAIL: overall wall-clock timeout (${totalTimeoutSec}s) exceeded`;
    log(report.error);
    if (activeClientChild) forceKillProcessTree(activeClientChild);
    if (hostProc) forceKillProcessTree(hostProc.child);
    try {
      writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`, "utf8");
    } catch {
      // ignore
    }
    setTimeout(() => process.exit(124), 500).unref();
  }, totalTimeoutMs);
  if (typeof globalDeadlineTimer.unref === "function") globalDeadlineTimer.unref();

  try {
    const drill = report.upgrade_drill;
    if (drill) {
      assertLegacyWindowsStation(phase1App);
      drill.legacy_5_present_phase1 = true;
      if (sha256File(hostBin) !== sha256File(phase2Host)) throw new Error("Packaged host binaries differ");
    }
    // ================= PHASE 1 =================
    log("=== STAGE A: Starting real pure-Pion host_main (zero env overrides) ===");
    hostProc = deps.spawnHostMain({
      hostBin,
      appDir: phase1App,
      dataDir,
      homeDir,
      fakeClaudeBin,
      logPath: join(logsDir, "host_main_phase1.log"),
      log,
    });
    hostMonitor = deps.startHostProcessMonitor(hostProc.pid, { pollMs: 200 });
    log(`host_main phase 1 started pid=${hostProc.pid} (continuous zero-Node monitor active)`);

    const reg1 = await salix.waitForRegistration(0, 20000);
    assertRelayRegistration(reg1, "phase 1");
    const addr1 = await deps.waitForUdpAddr(hostProc.pid, 30000, deps.findBoundUdpAddrs);
    log(`ok   host_main phase 1 registered endpoint=${reg1.endpointId} mesh=true sig_ok=true udp=${addr1}`);

    log("=== STAGE B: Running real comma_core + comma_net Phase 1 ===");
    let initialIssuedCount = -1;
    let renewedIssuedCount = -1;
    let credentialExpiredObserved = false;
    const phase1EventOrder = [];
    let phase1OrderError = null;
    const p1 = await deps.runClientPhase({
      clientBin,
      env: {
        COMMA_API_URL: api.url,
        COMMA_MESH_STATION_ID: reg1.endpointId,
        COMMA_MESH_STATION_ADDR: addr1,
        COMMA_E2E_PHASE: "1",
        COMMA_E2E_EXPIRE_WAIT_MS: "5500",
      },
      logPath: join(logsDir, "client_phase1.log"),
      timeoutMs: phaseTimeoutMs,
      log,
      onSpawn(ch) {
        activeClientChild = ch;
      },
      onLine(line) {
        if (line === "E2E_STAGE=phase1_initial_profiles_ok") {
          phase1EventOrder.push("first_read_ok");
          initialIssuedCount = api.issued.length;
        } else if (PHASE1_CREDENTIAL_EXPIRED_RE.test(line)) {
          phase1EventOrder.push("credential_expired");
          credentialExpiredObserved = true;
        } else if (line === "E2E_STAGE=phase1_renewed_profiles_ok") {
          phase1EventOrder.push("renewed_read_ok");
          renewedIssuedCount = api.issued.length;
          try {
            assertPhase1RenewalEventOrder(phase1EventOrder);
          } catch (err) {
            if (!phase1OrderError) phase1OrderError = err;
          }
        }
      },
    });
    activeClientChild = null;
    if (phase1OrderError) {
      throw phase1OrderError;
    }
    if (p1.code !== 0) {
      throw new Error(`FAIL: client phase 1 exited with code ${p1.code}`);
    }
    const convMatch = /^E2E_CONV=(.+)$/m.exec(p1.stdout);
    if (!convMatch) {
      throw new Error("FAIL: phase 1 did not emit E2E_CONV=...");
    }
    const conv = convMatch[1].trim();

    assertJwtRenewalCausality({
      initialCount: initialIssuedCount,
      renewedCount: renewedIssuedCount,
      cred1: api.issued[0],
      cred2: api.issued[1],
      credentialExpiredObserved,
      eventOrder: phase1EventOrder,
    });
    const phase1CredsIssued = api.issued.length;
    if (phase1CredsIssued !== 2) {
      throw new Error(`FAIL: expected exactly 2 credentials issued during phase 1, got ${phase1CredsIssued}`);
    }
    report.positive.phase1_initial_creds_issued = initialIssuedCount;
    report.positive.phase1_renewed_creds_issued = renewedIssuedCount;
    report.positive.phase1_creds_issued = phase1CredsIssued;
    report.positive.phase1_credential_expired_observed = credentialExpiredObserved;
    report.positive.phase1_renewal_causal_ok = true;
    log(
      `ok   phase 1 verified causal Ed25519 JWT expiry & renewal (initial=${initialIssuedCount}, renewed=${renewedIssuedCount}, credential_expired_observed=true, cred1.exp=${api.issued[0].exp}, cred2.iat=${api.issued[1].iat}, conv=${conv})`,
    );

    const stopRes1 = await hostProc.stop();
    const mon1 = hostMonitor.stop();
    hostMonitor = null;
    hostProc = null;
    report.positive.monitor_snapshots += mon1.snapshots_taken;
    report.positive.monitor_errors.push(...mon1.monitor_errors);
    report.positive.sampled_node_hits = Math.max(report.positive.sampled_node_hits, mon1.node_hits.length);
    if (mon1.snapshots_taken < 1 || mon1.monitor_errors.length > 0) {
      throw new Error(
        `FAIL: phase 1 200ms sampled monitor failed-closed (snapshots=${mon1.snapshots_taken}, errors=${mon1.monitor_errors.join("; ")})`,
      );
    }
    if (mon1.node_hits.length > 0) {
      throw new Error(`FAIL: phase 1 detected Node child processes under host_main: ${mon1.node_hits.join(", ")}`);
    }
    log(
      `ok   phase 1 200ms sampled monitor: 0 descendant Node hits observed (snapshots=${mon1.snapshots_taken}); host_main stopped (code=${stopRes1.code}, signal=${stopRes1.signal})`,
    );

    // ================= RESTART host_main (SAME --data DIR) =================
    log("=== STAGE C: Controlled restart of real pure-Pion host_main (reusing same --data) ===");
    const regCountBeforeRestart = salix.registrations.length;
    report.positive.phase1_registrations = regCountBeforeRestart;
    await deps.sleepFn(500);

    if (drill) {
      const check = assertPurePionPackageLayout(phase2App, { platform: "win32" });
      if (!check.ok) throw new Error(`Phase 2 contains legacy files: ${check.present_legacy_files.join(", ")}`);
      drill.legacy_5_stripped_phase2 = true;
    }
    hostProc = deps.spawnHostMain({
      hostBin: phase2Host,
      appDir: phase2App,
      dataDir,
      homeDir,
      fakeClaudeBin,
      logPath: join(logsDir, "host_main_phase2.log"),
      log,
    });
    hostMonitor = deps.startHostProcessMonitor(hostProc.pid, { pollMs: 200 });
    log(`host_main phase 2 restarted pid=${hostProc.pid} (continuous zero-Node monitor active)`);

    const reg2 = await salix.waitForRegistration(regCountBeforeRestart, 20000);
    assertRelayRegistration(reg2, "phase 2");
    if (reg2.gen <= reg1.gen) {
      throw new Error(`FAIL: phase 2 registration generation did not advance (${reg1.gen} -> ${reg2.gen})`);
    }
    if (reg2.endpointId !== reg1.endpointId) {
      throw new Error(`FAIL: host_main endpoint_id changed across restart: ${reg1.endpointId} -> ${reg2.endpointId}`);
    }
    const addr2 = await deps.waitForUdpAddr(hostProc.pid, 30000, deps.findBoundUdpAddrs);
    log(
      `ok   host_main phase 2 restarted with identical endpoint=${reg2.endpointId} gen=${reg2.gen} mesh=true udp=${addr2}`,
    );

    // ================= PHASE 2 =================
    log("=== STAGE D: Running real comma_core + comma_net Phase 2 (reopen + follow-up + offline) ===");
    const p2 = await deps.runClientPhase({
      clientBin,
      env: {
        COMMA_API_URL: api.url,
        COMMA_MESH_STATION_ID: reg2.endpointId,
        COMMA_MESH_STATION_ADDR: addr2,
        COMMA_E2E_PHASE: "2",
        COMMA_EXISTING_CONV: conv,
      },
      logPath: join(logsDir, "client_phase2.log"),
      timeoutMs: phaseTimeoutMs,
      log,
      onSpawn(ch) {
        activeClientChild = ch;
      },
    });
    activeClientChild = null;
    if (p2.code !== 0) {
      throw new Error(`FAIL: client phase 2 exited with code ${p2.code}`);
    }

    const stopRes2 = await hostProc.stop();
    const mon2 = hostMonitor.stop();
    hostMonitor = null;
    hostProc = null;
    report.positive.monitor_snapshots += mon2.snapshots_taken;
    report.positive.monitor_errors.push(...mon2.monitor_errors);
    report.positive.sampled_node_hits = Math.max(report.positive.sampled_node_hits, mon2.node_hits.length);
    if (mon2.snapshots_taken < 1 || mon2.monitor_errors.length > 0) {
      throw new Error(
        `FAIL: phase 2 200ms sampled monitor failed-closed (snapshots=${mon2.snapshots_taken}, errors=${mon2.monitor_errors.join("; ")})`,
      );
    }
    if (mon2.node_hits.length > 0) {
      throw new Error(`FAIL: phase 2 detected Node child processes under host_main: ${mon2.node_hits.join(", ")}`);
    }
    log(
      `ok   phase 2 200ms sampled monitor: 0 descendant Node hits observed (snapshots=${mon2.snapshots_taken}); host_main stopped cleanly (code=${stopRes2.code}, signal=${stopRes2.signal})`,
    );

    const phase2CredsIssued = api.issued.length - phase1CredsIssued;
    const phase2Registrations = salix.registrations.length - regCountBeforeRestart;
    if (drill) drill.handover_ok = true;
    report.positive.ok = true;
    report.positive.endpoint_id = reg1.endpointId;
    report.positive.endpoint_id_persisted = reg2.endpointId === reg1.endpointId;
    report.positive.conv = conv;
    report.positive.phase2_creds_issued = phase2CredsIssued;
    report.positive.total_creds_issued = api.issued.length;
    report.positive.phase2_registrations = phase2Registrations;
    report.positive.total_registrations = salix.registrations.length;

    // ================= NEGATIVE CONTROL =================
    log("=== STAGE E: Negative control (COMMA_STATION_MESH_EXPERIMENTAL=0 must omit mesh & bind zero UDP sockets) ===");
    const negDir = join(runDir, "negative-control");
    const negDataDir = join(negDir, "data");
    const negAppDir = join(negDir, "app");
    const negHomeDir = join(negDir, "home");
    if (!upgrade) mkdirSync(negAppDir, { recursive: true });
    mkdirSync(negHomeDir, { recursive: true });
    deps.writeStationFixtures(negDataDir, salix.url);

    const regIndexBeforeNeg = salix.registrations.length;
    hostProc = deps.spawnHostMain({
      hostBin: phase2Host,
      appDir: upgrade ? phase2App : negAppDir,
      dataDir: negDataDir,
      homeDir: negHomeDir,
      fakeClaudeBin,
      logPath: join(logsDir, "host_main_negative_control.log"),
      log,
      extraEnv: { COMMA_STATION_MESH_EXPERIMENTAL: "0" },
    });
    log(`host_main negative control started pid=${hostProc.pid} (COMMA_STATION_MESH_EXPERIMENTAL=0)`);

    const negReg = await salix.waitForRegistration(regIndexBeforeNeg, 20000);
    report.negative_control.observed_mesh = negReg.mesh === undefined ? null : negReg.mesh;
    report.negative_control.sig_ok = negReg.sigOk;

    // 1. Strict protocol check: mesh field must be strictly omitted (undefined) and signature valid.
    assertNegativeControlRegistration(negReg);
    let rejectedReason = "";
    try {
      assertRelayRegistration(negReg, "negative control");
    } catch (err) {
      rejectedReason = err instanceof Error ? err.message : String(err);
    }
    if (!rejectedReason) {
      throw new Error(
        `FAIL: negative control with COMMA_STATION_MESH_EXPERIMENTAL=0 unexpectedly passed positive mesh gate (mesh=${JSON.stringify(negReg.mesh)})`,
      );
    }

    // 2. Live transport check: async probes verifying host_main is alive (event + OS) BEFORE and AFTER each probe and binds 0 UDP sockets.
    const negProbe = await probeNegativeControlUdpAbsence({
      hostProc,
      findUdpAddrs: deps.findBoundUdpAddrs,
      checkOsAlive: deps.isHostPidAliveOs,
      sleepFn: deps.sleepFn,
    });
    report.negative_control.probe_rounds = negProbe.probe_rounds;
    report.negative_control.host_alive_before_and_after = negProbe.host_alive_before_and_after;
    report.negative_control.udp_addrs_count = negProbe.udp_addrs_count;

    report.negative_control.ok = true;
    report.negative_control.rejected_reason = rejectedReason;
    log(
      `ok   negative control verified: mesh omitted, gate rejected (${rejectedReason}), and 0 direct UDP sockets bound across 2 live probes (500ms/1200ms)`,
    );

    const stopResNeg = await hostProc.stop();
    log(`host_main negative control stopped cleanly (code=${stopResNeg.code}, signal=${stopResNeg.signal})`);
    hostProc = null;

    report.ok = true;
    log(
      `SUMMARY: platform=${process.platform} arch=${process.arch} endpoint=${reg1.endpointId} conv=${conv} phase1_creds=${phase1CredsIssued}(expired_observed=true) phase2_creds=${phase2CredsIssued} total_creds=${api.issued.length} monitor=sampled_200ms(snapshots=${report.positive.monitor_snapshots},node_hits=${report.positive.sampled_node_hits}) negative_control=PASS(probes=2,udp=0)`,
    );
    log("comma core <-> real pion host_main e2e: all held");
    return report;
  } catch (err) {
    report.error = err instanceof Error ? err.message : String(err);
    throw err;
  } finally {
    clearTimeout(globalDeadlineTimer);
    if (hostMonitor) {
      hostMonitor.stop();
      hostMonitor = null;
    }
    if (hostProc) {
      await hostProc.stop();
    }
    await salix.close();
    await api.close();
    try {
      writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`, "utf8");
    } catch {
      // ignore
    }
    try {
      closeSync(harnessLog);
    } catch {
      // ignore
    }
  }
}

const isMainModule =
  process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url));

if (isMainModule) {
  runCorePionE2e(process.argv.slice(2)).catch((err) => {
    console.error(`ERROR: ${err.message || err}`);
    process.exit(err?.message?.startsWith("usage:") ? 2 : 1);
  });
}
