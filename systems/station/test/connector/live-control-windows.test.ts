import assert from "node:assert/strict";
import { EventEmitter, on, once } from "node:events";
import { chmodSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createConnection, createServer, type Socket } from "node:net";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test, type TestContext } from "node:test";
import { Duration, Effect } from "effect";
import { testClock } from "../../src/connector/clock.ts";
import { makeConnector } from "../../src/connector/connector.ts";
import {
  WINDOWS_LIVE_CONTROL_DRIVER_NAME,
  defaultWindowsLiveControlDriverPath,
  isWindowsNamedPipePath,
  windowsLiveControlPipePathForRuntime,
} from "../../src/connector/computer-use-paths.ts";
import { makeLiveControl } from "../../src/connector/live-control.ts";
import {
  isCuaDriverPath,
  makeWindowsLiveControlDaemons,
  makeWindowsLiveControlTransport,
  normalizeWindowsPipeEndpoint,
  resolveWindowsLiveControlDriver,
  windowsLiveControlReady,
} from "../../src/connector/live-control-windows.ts";
import { tempDir } from "./support/temp.ts";

type Message = Record<string, unknown>;
const ack = { ok: true, type: "ack" };
const click = {
  action_id: "win-a1",
  expected_frame_seq: 1,
  expected_geom_gen: 1,
  anchor_window_id: 7,
  action: { type: "click", x: 120, y: 80 },
};
const keyAct = {
  action_id: "win-a2",
  expected_frame_seq: 2,
  expected_geom_gen: 1,
  anchor_window_id: 7,
  action: { type: "key", key: "enter", repeat: 2 },
};
const unknown = {
  ok: true,
  type: "act_receipt",
  action_id: "win-a1",
  outcome: "unknown",
  reason: "transport_error",
  snapped_ax: null,
  cursor_pt: null,
  post_action_ts_ms: null,
  elapsed_ms: 0,
};
const line = (value: Message) => JSON.stringify(value) + "\n";

async function fakePipeDaemon(t: TestContext) {
  const endpoint =
    process.platform === "win32"
      ? `\\\\.\\pipe\\comma-qcc-test-${process.pid}-${tempDir("wlc-").split(/[\\/]/).at(-1)}`
      : join(tempDir("wlc-"), "pipe.sock");
  const events = new EventEmitter();
  const requests = on(events, "request");
  const seen: Message[] = [];
  const sockets = new Set<Socket>();
  const server = createServer((socket) => {
    sockets.add(socket);
    socket.once("close", () => sockets.delete(socket));
    const reader = createInterface({ input: socket });
    reader.on("error", () => {});
    reader.on("line", (raw) => {
      const message = JSON.parse(raw) as Message;
      seen.push(message);
      events.emit("request", { socket, message });
    });
  });
  server.listen(endpoint);
  await once(server, "listening");
  t.after(() => {
    for (const socket of sockets) socket.destroy();
    server.close();
  });
  async function next(): Promise<{ socket: Socket; message: Message }> {
    const event = await requests.next();
    assert.ok(!event.done);
    return event.value[0];
  }
  return { endpoint, seen, next };
}

async function winFixture(
  t: TestContext,
  opts: { token?: string; hasLiveControl?: boolean; ensureDaemon?: Effect.Effect<void, Error> } = {},
) {
  const host = await fakePipeDaemon(t);
  const clock = testClock();
  const agents: string[] = [];
  let held = false;
  let notify: ((held: boolean) => void) | undefined;
  const pipeName = windowsLiveControlPipePathForRuntime("@comma-staging", tempDir("rt-"), "S-1-5-21-1001-2002-3003-1001");
  const dialed: string[] = [];
  const win = makeWindowsLiveControlTransport({
    pipePath: pipeName,
    daemons: makeWindowsLiveControlDaemons(),
    authToken: () => opts.token ?? "win-test-token",
    connectPipe: (requestedPipe) => {
      dialed.push(requestedPipe);
      return createConnection({ path: host.endpoint });
    },
    ensureDaemon: opts.ensureDaemon ?? Effect.void,
    allowPlatform: true,
    hasLiveControl: opts.hasLiveControl ?? true,
  });
  const live = makeLiveControl({
    transport: win.transport,
    hasLiveControl: opts.hasLiveControl ?? true,
    desktopControl: {
      held: () => held,
      watchHold(listener: (value: boolean) => void) {
        notify = listener;
        return () => {
          notify = undefined;
        };
      },
      touchAgent(id: string) {
        agents.push(id);
      },
      endAgent(id: string) {
        agents.push("end:" + id);
      },
    },
  });
  t.after(async () => {
    live.closeAll();
    await Effect.runPromise(win.shutdown);
  });
  const call = (op: string, fields: Message = {}) =>
    Effect.runPromise(clock.provide(live.call({ session_id: "s1", op, ...fields })));
  async function open(fields?: Message) {
    const opening = call("open", fields);
    const req = await host.next();
    req.socket.write(line(ack));
    assert.deepEqual(await opening, ack);
    return req;
  }
  return {
    ...host,
    win,
    pipeName,
    dialed,
    live,
    agents,
    call,
    open,
    advance: (ms: number) => Effect.runPromise(clock.advance(ms)),
    hold(watch = true) {
      held = true;
      if (watch) notify?.(true);
    },
  };
}

test("Windows QCC pipe path derives from COMMA_QCC_USER_SID or domain/user/profile fallback and rejects invalid pipes", () => {
  const rtA = join(tempDir("wpipe-"), "runtime-a");
  const rtB = join(tempDir("wpipe-"), "runtime-b");
  const sid1 = "S-1-5-21-111111111-222222222-333333333-1001";
  const sid2 = "S-1-5-21-111111111-222222222-333333333-1002";

  const p1 = windowsLiveControlPipePathForRuntime("@comma-staging", rtA, sid1);
  const p1Again = windowsLiveControlPipePathForRuntime("@comma-staging", rtA, sid1);
  const p2 = windowsLiveControlPipePathForRuntime("@comma-staging", rtA, sid2);
  const p3 = windowsLiveControlPipePathForRuntime("@comma-staging", rtB, sid1);

  assert.equal(p1, p1Again);
  assert.notEqual(p1, p2, "different COMMA_QCC_USER_SID values must derive distinct pipes");
  assert.notEqual(p1, p3, "different runtimes must derive distinct pipes");
  assert.ok(isWindowsNamedPipePath(p1), `valid local named pipe: ${p1}`);
  assert.ok(!p1.toLowerCase().includes("cua-driver"), "never reuses cua-driver path");

  // Without COMMA_QCC_USER_SID, falls back to hashing USERDOMAIN / USERNAME / USERPROFILE.
  const fbA = windowsLiveControlPipePathForRuntime("@comma-staging", rtA, "", {
    USERDOMAIN: "WORKGROUP",
    USERNAME: "lin",
    USERPROFILE: "C:\\Users\\lin",
  });
  const fbB = windowsLiveControlPipePathForRuntime("@comma-staging", rtA, "", {
    USERDOMAIN: "WORKGROUP",
    USERNAME: "chen",
    USERPROFILE: "C:\\Users\\chen",
  });
  assert.notEqual(fbA, fbB, "fallback user env identities must derive distinct pipes");
  assert.notEqual(fbA, p1, "fallback user env must differ from explicit SID");
  assert.equal(
    normalizeWindowsPipeEndpoint("  \\\\.\\pipe\\Comma-QCC-AbC  "),
    normalizeWindowsPipeEndpoint("\\\\.\\pipe\\comma-qcc-abc"),
  );

  // Local pipes accepted; remote UNC hosts, traversal, and whitespace rejected.
  assert.ok(isWindowsNamedPipePath("\\\\.\\pipe\\comma-qcc-abc123"));
  for (const bad of [
    "",
    "   ",
    "/tmp/comma.sock",
    "\\\\remotehost\\pipe\\comma-qcc-abc123",
    "\\\\.\\pipe\\sub\\dir",
    "\\\\.\\pipe\\has space",
    "\\\\.\\pipe\\bad?name",
  ]) {
    assert.equal(isWindowsNamedPipePath(bad), false, `must reject pipe path: ${JSON.stringify(bad)}`);
  }
});

test("Windows live_control readiness never masquerades cua-driver.exe and never marks syntax-only COMMA_QCC_PIPE ready", async (t) => {
  const dir = tempDir("wdriver-");
  const stationExe = join(dir, "station.exe");
  const nativeWinDir = join(dir, "native", "windows");
  mkdirSync(nativeWinDir, { recursive: true });
  const cuaDriver = join(nativeWinDir, "cua-driver.exe");
  writeFileSync(cuaDriver, "stub-cua-driver");

  assert.equal(isCuaDriverPath(cuaDriver), true);
  assert.equal(isCuaDriverPath("C:\\Program Files\\Comma\\cua-driver.exe"), true);
  assert.equal(isCuaDriverPath("C:\\Program Files\\Comma\\cua-driver-uia.exe"), true);
  assert.equal(isCuaDriverPath(join(nativeWinDir, WINDOWS_LIVE_CONTROL_DRIVER_NAME)), false);

  // Only cua-driver.exe exists -> NOT ready for live_control.
  assert.equal(resolveWindowsLiveControlDriver({ executablePath: stationExe, allowPlatform: true }), null);
  assert.equal(windowsLiveControlReady({ executablePath: stationExe, allowPlatform: true, hasLiveControl: true }), false);

  // Explicit COMMA_QCC_DRIVER pointing to cua-driver.exe -> rejected (fail-closed).
  assert.equal(
    resolveWindowsLiveControlDriver({ executablePath: stationExe, env: { COMMA_QCC_DRIVER: cuaDriver }, allowPlatform: true }),
    null,
  );
  assert.equal(
    windowsLiveControlReady({ executablePath: stationExe, env: { COMMA_QCC_DRIVER: cuaDriver }, allowPlatform: true, hasLiveControl: true }),
    false,
  );

  // Syntax-valid COMMA_QCC_PIPE with no installed driver and no verified active listener MUST remain ready=false.
  const isolatedExe = join(dir, "other", "station.exe");
  assert.equal(
    windowsLiveControlReady({
      executablePath: isolatedExe,
      env: { COMMA_QCC_PIPE: "\\\\.\\pipe\\comma-qcc-unheard-1" },
      allowPlatform: true,
      hasLiveControl: true,
    }),
    false,
    "syntax-only COMMA_QCC_PIPE without installed driver or live probe must stay ready=false",
  );
  assert.equal(
    windowsLiveControlReady({
      executablePath: isolatedExe,
      env: { COMMA_QCC_PIPE: "\\\\.\\pipe\\comma-qcc-unheard-1" },
      probeExternalPipe: () => false,
      allowPlatform: true,
      hasLiveControl: true,
    }),
    false,
  );
  assert.equal(
    windowsLiveControlReady({
      executablePath: isolatedExe,
      env: { COMMA_QCC_PIPE: "\\\\.\\pipe\\comma-qcc-live-1" },
      probeExternalPipe: () => true,
      allowPlatform: true,
      hasLiveControl: true,
    }),
    true,
  );

  // Verify via real makeConnector metadata publication: syntax-only COMMA_QCC_PIPE publishes live_control_tool=false.
  const connectorNoDriver = makeConnector(
    {
      name: "win-no-driver",
      root: tempDir("wmeta-"),
      executablePath: isolatedExe,
      env: { HOME: tempDir("whome-"), COMMA_QCC_PIPE: "\\\\.\\pipe\\comma-qcc-unheard-meta" },
    },
    undefined,
    {
      windowsLiveControlDaemons: makeWindowsLiveControlDaemons(),
      liveControlWindowsForTest: {
        hasLiveControl: true,
        connectPipe: () => createConnection({ path: join(tempDir("wno-sock-"), "missing.sock") }),
      },
    },
  );
  t.after(() => Effect.runPromise(connectorNoDriver.close().pipe(Effect.andThen(connectorNoDriver.shutdownComputerUseDaemon))));
  const metaCaps = connectorNoDriver.metadataMessage().capabilities as Record<string, unknown>;
  assert.equal(metaCaps.live_control_tool, false, "connector must not advertise live_control_tool=true for syntax-only pipe");
  const openUnheard = await Effect.runPromise(connectorNoDriver.liveControl({ op: "open", session_id: "s-unheard" }));
  assert.equal(openUnheard.type, "error");
  assert.equal(openUnheard.code, "transport_error");

  // Bundled comma-qcc-driver.exe present -> ready when hasLiveControl=true, fail-closed when hasLiveControl=false.
  const qccDriver = join(nativeWinDir, WINDOWS_LIVE_CONTROL_DRIVER_NAME);
  writeFileSync(qccDriver, "stub-qcc-driver");
  assert.equal(defaultWindowsLiveControlDriverPath(stationExe, {}, true), qccDriver);
  assert.equal(resolveWindowsLiveControlDriver({ executablePath: stationExe, allowPlatform: true }), qccDriver);
  assert.equal(windowsLiveControlReady({ executablePath: stationExe, allowPlatform: true, hasLiveControl: true }), true);
  assert.equal(windowsLiveControlReady({ executablePath: stationExe, allowPlatform: true, hasLiveControl: false }), false);

  // Remote UNC COMMA_QCC_PIPE fails closed even when bundled comma-qcc-driver.exe exists.
  assert.equal(
    windowsLiveControlReady({
      executablePath: stationExe,
      env: { COMMA_QCC_PIPE: "\\\\evil-host\\pipe\\comma-qcc-dev-1" },
      allowPlatform: true,
      hasLiveControl: true,
    }),
    false,
  );

  // Explicit COMMA_QCC_DRIVER missing -> fails closed even if bundled binary exists.
  const missingDriver = join(dir, "missing-qcc.exe");
  assert.equal(
    resolveWindowsLiveControlDriver({ executablePath: stationExe, env: { COMMA_QCC_DRIVER: missingDriver }, allowPlatform: true }),
    null,
  );
  assert.equal(
    windowsLiveControlReady({ executablePath: stationExe, env: { COMMA_QCC_DRIVER: missingDriver }, allowPlatform: true, hasLiveControl: true }),
    false,
  );
});

test("Dual connectors on same normalized Windows pipe endpoint share production authToken and refcounted daemon lifecycle", async (t) => {
  const dir = tempDir("wdual-");
  const driverPath = join(dir, WINDOWS_LIVE_CONTROL_DRIVER_NAME);
  const pipeUpper = `\\\\.\\pipe\\Comma-QCC-Dual-${process.pid}-${dir.split(/[\\/]/).at(-1)}`;
  const pipeLower = pipeUpper.toLowerCase();

  // Cross-platform dual-connector default assembly test (production default ensureDaemon + authToken, only connectPipe replaced).
  const host = await fakePipeDaemon(t);
  writeFileSync(driverPath, "stub-qcc-driver");
  const seenTokens: string[] = [];

  const serveNextOpenAndClose = async () => {
    const openReq = await host.next();
    assert.equal(openReq.message.control, "live.control");
    seenTokens.push(String(openReq.message.auth_token ?? ""));
    openReq.socket.write(line(ack));
    const stopReq = await host.next();
    assert.equal(stopReq.message.op, "stop");
    stopReq.socket.write(line({ ...ack, id: stopReq.message.id }));
  };

  const daemons = makeWindowsLiveControlDaemons();
  const connA = makeConnector(
    {
      name: "ws-a",
      root: tempDir("wdual-a-"),
      liveControlDriverPath: driverPath,
      liveControlPipePath: pipeUpper,
      env: { HOME: tempDir("whome-a-") },
    },
    undefined,
    {
      windowsLiveControlDaemons: daemons,
      liveControlWindowsForTest: {
        hasLiveControl: true,
        connectPipe: () => createConnection({ path: host.endpoint }),
      },
    },
  );
  let bConnectCalls = 0;
  const connB = makeConnector(
    {
      name: "ws-b",
      root: tempDir("wdual-b-"),
      liveControlDriverPath: driverPath,
      liveControlPipePath: pipeLower,
      env: { HOME: tempDir("whome-b-") },
    },
    undefined,
    {
      windowsLiveControlDaemons: daemons,
      liveControlWindowsForTest: {
        hasLiveControl: true,
        connectPipe: () => {
          bConnectCalls += 1;
          return createConnection({ path: host.endpoint });
        },
      },
    },
  );
  t.after(async () => {
    await Effect.runPromise(connA.close().pipe(Effect.andThen(connA.shutdownComputerUseDaemon)));
    await Effect.runPromise(connB.close().pipe(Effect.andThen(connB.shutdownComputerUseDaemon)));
  });

  assert.equal((connA.metadataMessage().capabilities as Record<string, unknown>).live_control_tool, true);
  assert.equal((connB.metadataMessage().capabilities as Record<string, unknown>).live_control_tool, true);

  // Sequence A1 -> A2 -> B1: all three MUST carry the exact same generated authToken (true / true / true).
  for (const [connector, sid] of [
    [connA, "a1"],
    [connA, "a2"],
    [connB, "b1"],
  ] as const) {
    const serverTurn = serveNextOpenAndClose();
    assert.deepEqual(await Effect.runPromise(connector.liveControl({ op: "open", session_id: sid })), ack);
    assert.deepEqual(await Effect.runPromise(connector.liveControl({ op: "close", session_id: sid })), ack);
    await serverTurn;
  }
  assert.equal(seenTokens.length, 3);
  assert.ok(seenTokens[0].length >= 32, "production default authToken generated");
  assert.equal(seenTokens[1], seenTokens[0], "A2 must reuse A1 authToken");
  assert.equal(seenTokens[2], seenTokens[0], "B1 on same normalized endpoint must share A1 authToken");

  // Single-session endpoint reservation across mixed-case pipe names:
  // 1) While A's handshake is in flight, B open -> lease_lost with 0 extra connects/handshakes.
  const handshakesBefore = host.seen.filter((m) => m.control === "live.control").length;
  const bConnectsBefore = bConnectCalls;
  const openAPending = Effect.runPromise(connA.liveControl({ op: "open", session_id: "a-inflight" }));
  const openAReq = await host.next();
  assert.equal(openAReq.message.control, "live.control");
  assert.equal(openAReq.message.session_id, "a-inflight");
  seenTokens.push(String(openAReq.message.auth_token ?? ""));
  const bDuringInflight = await Effect.runPromise(connB.liveControl({ op: "open", session_id: "b-during-inflight" }));
  assert.equal(bDuringInflight.type, "error");
  assert.equal(bDuringInflight.code, "lease_lost", "mixed-case B must be refused with lease_lost while A handshake is in flight");
  assert.equal(bConnectCalls, bConnectsBefore, "B must not probe or dial while A holds in-flight reservation");
  assert.equal(host.seen.filter((m) => m.control === "live.control").length, handshakesBefore + 1, "server must see only A's single handshake");

  // 2) Once A is open, B open -> lease_lost with 0 extra connects/handshakes.
  openAReq.socket.write(line(ack));
  assert.deepEqual(await openAPending, ack);
  const bDuringOpen = await Effect.runPromise(connB.liveControl({ op: "open", session_id: "b-during-open" }));
  assert.equal(bDuringOpen.type, "error");
  assert.equal(bDuringOpen.code, "lease_lost", "mixed-case B must be refused with lease_lost while A is open");
  assert.equal(bConnectCalls, bConnectsBefore, "B must not probe or dial while A holds open lease");
  assert.equal(host.seen.filter((m) => m.control === "live.control").length, handshakesBefore + 1, "server must see no extra handshake while A is open");

  // 3) After A closes, B open -> succeeds on the same normalized endpoint and keeps the shared authToken.
  const closeAPending = Effect.runPromise(connA.liveControl({ op: "close", session_id: "a-inflight" }));
  const stopAReq = await host.next();
  assert.equal(stopAReq.message.op, "stop");
  stopAReq.socket.write(line({ ...ack, id: stopAReq.message.id }));
  assert.deepEqual(await closeAPending, ack);
  const bAfterClose = serveNextOpenAndClose();
  assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "open", session_id: "b-after-a-close" })), ack);
  assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "close", session_id: "b-after-a-close" })), ack);
  await bAfterClose;
  assert.ok(bConnectCalls > bConnectsBefore, "B dials normally after A releases the lease");
  assert.equal(seenTokens.at(-1), seenTokens[0], "B after A close still shares A1 authToken");

  // Shut down Connector A while Connector B remains alive -> B still shares the exact same authToken.
  await Effect.runPromise(connA.close().pipe(Effect.andThen(connA.shutdownComputerUseDaemon)));
  const bAfterA = serveNextOpenAndClose();
  assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "open", session_id: "b2" })), ack);
  assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "close", session_id: "b2" })), ack);
  await bAfterA;
  assert.equal(seenTokens.at(-1), seenTokens[0], "closing A must preserve shared authToken for active B");
});

test(
  "Dual connectors spawn one shared Windows QCC daemon, keep it alive when A closes, reclaim when last holder B closes, and relaunch cleanly for C",
  { skip: process.platform === "win32" ? "POSIX shebang fake driver spawn test" : false },
  async (t) => {
    const dir = tempDir("wspawn-");
    const fakeSocket = join(dir, "qcc.sock");
    const logPath = join(dir, "events.ndjson");
    const driverPath = join(dir, WINDOWS_LIVE_CONTROL_DRIVER_NAME);
    const pipeUpper = `\\\\.\\pipe\\Comma-QCC-Spawn-${process.pid}-${dir.split(/[\\/]/).at(-1)}`;
    const pipeLower = pipeUpper.toLowerCase();

    const script = [
      `#!${process.execPath}`,
      `const fs = require("node:fs");`,
      `const net = require("node:net");`,
      `const readline = require("node:readline");`,
      `const args = process.argv.slice(2);`,
      `const arg = (flag) => { const i = args.indexOf(flag); return i >= 0 ? args[i + 1] : ""; };`,
      `const pipe = arg("--pipe");`,
      `const token = arg("--auth-token");`,
      `const sockPath = process.env.FAKE_QCC_SOCKET;`,
      `const logFile = process.env.FAKE_QCC_LOG;`,
      `const record = (obj) => fs.appendFileSync(logFile, JSON.stringify({ pid: process.pid, ...obj }) + "\\n");`,
      `try { fs.unlinkSync(sockPath); } catch {}`,
      `const server = net.createServer((socket) => {`,
      `  const rl = readline.createInterface({ input: socket });`,
      `  let authed = false;`,
      `  rl.on("line", (raw) => {`,
      `    const msg = JSON.parse(raw);`,
      `    if (!authed) {`,
      `      record({ event: "handshake", session_id: msg.session_id, auth_token: msg.auth_token, match: msg.auth_token === token });`,
      `      if (msg.auth_token !== token) {`,
      `        socket.end(JSON.stringify({ ok: false, type: "error", code: "permission_denied", message: "bad token" }) + "\\n");`,
      `        return;`,
      `      }`,
      `      authed = true;`,
      `      socket.write(JSON.stringify({ ok: true, type: "ack" }) + "\\n");`,
      `      return;`,
      `    }`,
      `    if (msg.op === "stop") {`,
      `      socket.end(JSON.stringify({ ok: true, type: "ack", id: msg.id }) + "\\n");`,
      `      return;`,
      `    }`,
      `    socket.write(JSON.stringify({ ok: true, type: "ack", id: msg.id }) + "\\n");`,
      `  });`,
      `});`,
      `server.listen(sockPath, () => record({ event: "start", pipe, token }));`,
      `const stop = () => { record({ event: "stop" }); server.close(() => { try { fs.unlinkSync(sockPath); } catch {} process.exit(0); }); process.exit(0); };`,
      `process.on("SIGTERM", stop);`,
      `process.on("SIGINT", stop);`,
    ].join("\n");
    writeFileSync(driverPath, script);
    chmodSync(driverPath, 0o755);

    const readEvents = (): Array<Record<string, unknown>> => {
      try {
        return readFileSync(logPath, "utf8")
          .split("\n")
          .filter(Boolean)
          .map((l) => JSON.parse(l) as Record<string, unknown>);
      } catch {
        return [];
      }
    };
    const isPidAlive = (pid: number): boolean => {
      try {
        process.kill(pid, 0);
        return true;
      } catch {
        return false;
      }
    };
    const waitForPidGone = async (pid: number) => {
      for (let i = 0; i < 150; i++) {
        if (!isPidAlive(pid)) return;
        await Effect.runPromise(Effect.sleep(Duration.millis(20)));
      }
      assert.fail(`timed out waiting for daemon pid ${pid} to terminate`);
    };

    const makeWinConnector = (name: string, pipePath: string) =>
      makeConnector(
        {
          name,
          root: tempDir(`wsp-${name}-`),
          liveControlDriverPath: driverPath,
          liveControlPipePath: pipePath,
          env: {
            HOME: tempDir(`wsp-home-${name}-`),
            FAKE_QCC_SOCKET: fakeSocket,
            FAKE_QCC_LOG: logPath,
          },
        },
        undefined,
        {
          // Intentionally omit windowsLiveControlDaemons to verify default per-endpoint sharing too.
          liveControlWindowsForTest: {
            hasLiveControl: true,
            connectPipe: () => createConnection({ path: fakeSocket }),
          },
        },
      );

    const connA = makeWinConnector("a", pipeUpper);
    const connB = makeWinConnector("b", pipeLower);
    let connC: ReturnType<typeof makeWinConnector> | null = null;
    t.after(async () => {
      await Effect.runPromise(connA.close().pipe(Effect.andThen(connA.shutdownComputerUseDaemon)));
      await Effect.runPromise(connB.close().pipe(Effect.andThen(connB.shutdownComputerUseDaemon)));
      if (connC) await Effect.runPromise(connC.close().pipe(Effect.andThen(connC.shutdownComputerUseDaemon)));
    });

    // 1. A opens -> spawns daemon once; A closes session.
    assert.deepEqual(await Effect.runPromise(connA.liveControl({ op: "open", session_id: "a1" })), ack);
    assert.deepEqual(await Effect.runPromise(connA.liveControl({ op: "close", session_id: "a1" })), ack);
    const firstPid = Number(readEvents().find((e) => e.event === "start")?.pid ?? 0);
    assert.ok(firstPid > 0 && isPidAlive(firstPid), "spawned daemon pid must be alive");

    // 2. B opens -> reuses the SAME spawned daemon and authToken (no second spawn!).
    assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "open", session_id: "b1" })), ack);

    // 3. Close Connector A -> daemon must NOT be killed while B still holds a ref.
    await Effect.runPromise(connA.close().pipe(Effect.andThen(connA.shutdownComputerUseDaemon)));
    await Effect.runPromise(Effect.sleep(Duration.millis(60)));
    assert.equal(isPidAlive(firstPid), true, "closing A must not kill shared daemon while B is active");

    // 4. B still talks to the same daemon and can reopen a fresh session with the exact same launch config/authToken.
    assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "close", session_id: "b1" })), ack);
    assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "open", session_id: "b2" })), ack);
    assert.deepEqual(await Effect.runPromise(connB.liveControl({ op: "close", session_id: "b2" })), ack);

    const beforeReclaim = readEvents();
    const starts1 = beforeReclaim.filter((e) => e.event === "start");
    const handshakes1 = beforeReclaim.filter((e) => e.event === "handshake");
    assert.equal(starts1.length, 1, "shared endpoint must spawn only one daemon");
    assert.equal(handshakes1.length, 3);
    for (const hs of handshakes1) {
      assert.equal(hs.match, true, "every handshake must match the spawned daemon's auth_token");
      assert.equal(hs.auth_token, starts1[0].token, "A and B must present identical auth_token");
    }

    // 5. Close Connector B (last holder) -> triggers daemon reclaim (OS process terminated).
    await Effect.runPromise(connB.close().pipe(Effect.andThen(connB.shutdownComputerUseDaemon)));
    await waitForPidGone(firstPid);

    // 6. After full reclaim, a new Connector C on the same endpoint launches cleanly with consistent launch config.
    connC = makeWinConnector("c", pipeUpper);
    assert.deepEqual(await Effect.runPromise(connC.liveControl({ op: "open", session_id: "c1" })), ack);
    assert.deepEqual(await Effect.runPromise(connC.liveControl({ op: "close", session_id: "c1" })), ack);
    const secondPid = Number(readEvents().filter((e) => e.event === "start")[1]?.pid ?? 0);
    assert.ok(secondPid > 0 && secondPid !== firstPid, "relaunch after full reclaim starts a fresh daemon");
    await Effect.runPromise(connC.close().pipe(Effect.andThen(connC.shutdownComputerUseDaemon)));
    await waitForPidGone(secondPid);

    const allEvents = readEvents();
    const allStarts = allEvents.filter((e) => e.event === "start");
    const allHandshakes = allEvents.filter((e) => e.event === "handshake");
    assert.equal(allStarts.length, 2, "fresh connector after full reclaim spawns one new daemon");
    assert.equal(allHandshakes.length, 4);
    assert.equal(allHandshakes[3].match, true, "reopened connector C handshake matches its spawned daemon auth_token");
  },
);

test("Windows Named Pipe transport E2E: handshake, frame, click/key, cancel_act, and stop lease release", async (t) => {
  const { rpc, daemon: wire } = JSON.parse(readFileSync(new URL("../fixtures/live-control-v1.json", import.meta.url), "utf8"));
  const f = await winFixture(t, { token: "test-token" });

  // 1. Handshake matches shared v1 wire format exactly
  const opening = f.call("open", rpc.open);
  const openReq = await f.next();
  assert.deepEqual(f.dialed, [f.pipeName]);
  assert.deepEqual(openReq.message, wire.open);
  openReq.socket.write(line(wire.ack));
  assert.deepEqual(await opening, wire.ack);

  // 2. frame_req -> frame
  const framePending = f.call("frame_req", rpc.frame_req);
  const frameReq = await f.next();
  assert.deepEqual(frameReq.message, wire.frame_req);
  frameReq.socket.write(line(wire.frame));
  assert.deepEqual(await framePending, wire.frame);

  // 3. click act -> act_receipt
  const clickPending = f.call("act", rpc.act);
  const clickReq = await f.next();
  assert.deepEqual(clickReq.message, wire.act);
  clickReq.socket.write(line(wire.act_receipt));
  assert.deepEqual(await clickPending, wire.act_receipt);

  // 4. key act + concurrent cancel_act keeps session open and resolves cleanly
  const keyPending = f.call("act", keyAct);
  const keyReq = await f.next();
  assert.deepEqual(keyReq.message, { id: keyReq.message.id, op: "act", ...keyAct });

  const cancelPending = f.call("cancel_act", { action_id: keyAct.action_id });
  const cancelReq = await f.next();
  assert.deepEqual(cancelReq.message, { id: cancelReq.message.id, op: "cancel_act", action_id: keyAct.action_id });
  cancelReq.socket.write(line({ ...ack, id: cancelReq.message.id }));
  assert.deepEqual(await cancelPending, { ...ack, id: cancelReq.message.id });

  const keyReceipt = {
    ...unknown,
    id: keyReq.message.id,
    action_id: keyAct.action_id,
    outcome: "posted",
    reason: "cancelled",
    post_action_ts_ms: 210,
    elapsed_ms: 14,
  };
  keyReq.socket.write(line(keyReceipt));
  assert.deepEqual(await keyPending, keyReceipt);

  // 5. close sends stop, waits for ack, and releases lease for a new session
  const closed = once(openReq.socket, "close");
  const closing = f.call("close");
  const stopReq = await f.next();
  assert.equal(stopReq.message.op, "stop");
  stopReq.socket.write(line({ ...ack, id: stopReq.message.id }));
  assert.deepEqual(await closing, ack);
  await closed;
  assert.deepEqual(f.agents, ["s1", "s1", "end:s1"]);

  // New session acquires lease cleanly on the same Windows pipe endpoint
  const reopen = f.call("open", { session_id: "s2" });
  const reopenReq = await f.next();
  assert.equal(reopenReq.message.session_id, "s2");
  reopenReq.socket.write(line(ack));
  assert.deepEqual(await reopen, ack);
});

test("Windows Named Pipe transport turns disconnect and timeout during act into unknown/transport_error without resend", async (t) => {
  for (const mode of ["disconnect", "timeout", "batch_timeout"] as const) {
    const f = await winFixture(t);
    const { socket } = await f.open();
    const closed = once(socket, "close");
    const reqFields =
      mode === "batch_timeout"
        ? {
            ...click,
            action_id: "win-batch-1",
            action: { type: "batch", steps: [{ type: "click", x: 10, y: 20 }, { type: "key", key: "tab", repeat: 2 }] },
          }
        : click;
    const pending = f.call("act", reqFields);
    await f.next();
    if (mode === "disconnect") {
      socket.destroy();
    } else if (mode === "timeout") {
      await f.advance(8000);
    } else {
      await f.advance(15000);
    }
    const receipt = await pending;
    assert.deepEqual(receipt, {
      ...unknown,
      action_id: reqFields.action_id,
      elapsed_ms: mode === "timeout" ? 8000 : mode === "batch_timeout" ? 15000 : 0,
    });
    await closed;
    // Exactly 2 wire messages: initial handshake + 1 act (NEVER auto-resent).
    assert.equal(f.seen.length, 2);
    assert.equal((await f.call("heartbeat")).code, "lease_lost");
  }
});

test("Windows Named Pipe transport fails closed on bad auth_token/rejection and releases lease", async (t) => {
  const f = await winFixture(t, { token: "wrong-token" });
  const opening = f.call("open");
  const req = await f.next();
  assert.equal(req.message.auth_token, "wrong-token");
  const closed = once(req.socket, "close");
  const denied = { ok: false, type: "error", code: "permission_denied", message: "invalid auth_token or peer SID" };
  req.socket.write(line(denied));
  assert.deepEqual(await opening, denied);
  await closed;

  // Lease is released so a subsequent open can proceed.
  await f.open();
});

test("Windows Named Pipe transport fails closed when hasLiveControl=false or daemon is missing", async (t) => {
  // 1. hasLiveControl=false fails with unsupported_platform before ensureDaemon is touched.
  const disabled = await winFixture(t, {
    hasLiveControl: false,
    ensureDaemon: Effect.die("ensureDaemon must not run when hasLiveControl=false"),
  });
  const reply = await disabled.call("open");
  assert.equal(reply.code, "unsupported_platform");
  assert.equal(disabled.dialed.length, 0);

  // 2. Default ensureDaemon with only cua-driver.exe present fails closed without connecting.
  const dir = tempDir("wmissing-");
  const stationExe = join(dir, "station.exe");
  mkdirSync(join(dir, "native", "windows"), { recursive: true });
  writeFileSync(join(dir, "native", "windows", "cua-driver.exe"), "legacy-cua-driver");
  const dialed: string[] = [];
  const win = makeWindowsLiveControlTransport({
    executablePath: stationExe,
    runtimeNamespace: "@comma-staging",
    runtimeRoot: dir,
    userSid: "S-1-5-21-9-8-7-1001",
    daemons: makeWindowsLiveControlDaemons(),
    allowPlatform: true,
    hasLiveControl: true,
    connectPipe: (p) => {
      dialed.push(p);
      throw new Error("should not dial when driver is absent");
    },
  });
  assert.equal(win.available(), false);
  const live = makeLiveControl({ transport: win.transport, hasLiveControl: true });
  t.after(async () => {
    live.closeAll();
    await Effect.runPromise(win.shutdown);
  });
  const openRes = await Effect.runPromise(live.call({ op: "open", session_id: "s1" }));
  assert.equal(openRes.type, "error");
  assert.equal(openRes.code, "transport_error");
  assert.equal(dialed.length, 0);
});

test("Windows Named Pipe transport handles user_takeover and missing stop ack fail-closed", async (t) => {
  // 1. User takeover closes pipe without forwarding and refuses subsequent open.
  const f1 = await winFixture(t);
  const { socket: s1 } = await f1.open();
  const closed1 = once(s1, "close");
  f1.hold(false);
  const actReply = await f1.call("act", click);
  assert.deepEqual(actReply, { ...unknown, outcome: "rejected", reason: "user_takeover" });
  await closed1;
  assert.equal((await f1.call("open")).code, "user_takeover");
  assert.equal(f1.seen.length, 1);

  // 2. Missing stop ack times out at 500ms, returns transport_error, and releases pipe lease.
  const f2 = await winFixture(t);
  const { socket: s2 } = await f2.open();
  const closed2 = once(s2, "close");
  const closing = f2.call("close");
  const stopReq = await f2.next();
  assert.equal(stopReq.message.op, "stop");
  await f2.advance(500);
  const closeReply = await closing;
  assert.equal(closeReply.type, "error");
  assert.equal(closeReply.code, "transport_error");
  await closed2;
  await f2.open({ session_id: "s2" });
});

test("Windows QCC driver discovery checks Station directory fallback, prefers COMMA_QCC_DRIVER, and fails closed on invalid explicit or cua-driver", () => {
  const dir = tempDir("wstation-dir-");
  const stationExe = join(dir, "bin", "station.exe");
  const stationDir = join(dir, "dist");
  mkdirSync(join(dir, "bin"), { recursive: true });
  mkdirSync(stationDir, { recursive: true });

  // Only cua-driver.exe beside Station code -> rejected.
  const stationCua = join(stationDir, "cua-driver.exe");
  writeFileSync(stationCua, "stub-cua");
  assert.equal(resolveWindowsLiveControlDriver({ executablePath: stationExe, stationDir, allowPlatform: true }), null);
  assert.equal(
    windowsLiveControlReady({ executablePath: stationExe, stationDir, allowPlatform: true, hasLiveControl: true }),
    false,
  );

  // comma-qcc-driver.exe beside Station code -> discovered when native/windows/ is absent.
  const stationQcc = join(stationDir, WINDOWS_LIVE_CONTROL_DRIVER_NAME);
  writeFileSync(stationQcc, "stub-qcc");
  assert.equal(
    resolveWindowsLiveControlDriver({ executablePath: stationExe, stationDir, allowPlatform: true }),
    stationQcc,
  );
  assert.equal(
    windowsLiveControlReady({ executablePath: stationExe, stationDir, allowPlatform: true, hasLiveControl: true }),
    true,
  );

  // Explicit COMMA_QCC_DRIVER takes precedence over stationDir and bundled native/windows/.
  const explicitQcc = join(dir, "custom-qcc-driver.exe");
  writeFileSync(explicitQcc, "custom-qcc");
  assert.equal(
    resolveWindowsLiveControlDriver({
      executablePath: stationExe,
      stationDir,
      env: { COMMA_QCC_DRIVER: explicitQcc },
      allowPlatform: true,
    }),
    explicitQcc,
  );

  // Explicit COMMA_QCC_DRIVER pointing to missing file or cua-driver.exe fails closed even when stationDir has comma-qcc-driver.exe.
  assert.equal(
    resolveWindowsLiveControlDriver({
      executablePath: stationExe,
      stationDir,
      env: { COMMA_QCC_DRIVER: join(dir, "nonexistent-qcc.exe") },
      allowPlatform: true,
    }),
    null,
  );
  assert.equal(
    resolveWindowsLiveControlDriver({
      executablePath: stationExe,
      stationDir,
      env: { COMMA_QCC_DRIVER: stationCua },
      allowPlatform: true,
    }),
    null,
  );
  assert.equal(
    windowsLiveControlReady({
      executablePath: stationExe,
      stationDir,
      env: { COMMA_QCC_DRIVER: stationCua },
      allowPlatform: true,
      hasLiveControl: true,
    }),
    false,
  );
});

test("Windows QCC daemon wire-protocol 1:1 parity: unauthorized, screen_locked, duplicate_action_id, stale_target, UIPI permission_denied, and PR2 unsupported_action", async (t) => {
  const f = await winFixture(t, { token: "qcc-token" });

  // 1. Handshake unauthorized -> error & lease released.
  const unauthOpen = f.call("open");
  const unauthReq = await f.next();
  const unauthClosed = once(unauthReq.socket, "close");
  const unauthReply = { ok: false, type: "error", code: "unauthorized", message: "invalid auth_token" };
  unauthReq.socket.write(line(unauthReply));
  assert.deepEqual(await unauthOpen, unauthReply);
  await unauthClosed;

  // 2. Handshake screen_locked -> error & lease released.
  const lockedOpen = f.call("open");
  const lockedReq = await f.next();
  const lockedClosed = once(lockedReq.socket, "close");
  const lockedReply = { ok: false, type: "error", code: "screen_locked", message: "screen is locked or on secure desktop" };
  lockedReq.socket.write(line(lockedReply));
  assert.deepEqual(await lockedOpen, lockedReply);
  await lockedClosed;

  // 3. Valid open + frame_req matching C++ daemon schema.
  await f.open();
  const framePending = f.call("frame_req", { crop: "display", max_width: 1280 });
  const frameReq = await f.next();
  const daemonFrame = {
    id: frameReq.message.id,
    ok: true,
    type: "frame",
    frame_seq: 1,
    capture_ts_ms: 1700000000000,
    display_id: 1,
    geom_gen: 1,
    crop_origin_pt: { x: -1920, y: 0 },
    crop_size_pt: { width: 1280, height: 720 },
    image_width: 1280,
    image_height: 720,
    active_window: {
      window_id: 7,
      pid: 4242,
      app_name: "Example",
      bundle_id: "example.exe",
      bounds_pt: { x: 0, y: 0, width: 1280, height: 720 },
    },
    secure_input: false,
    jpeg_base64: "/9j/2Q==",
  };
  frameReq.socket.write(line(daemonFrame));
  assert.deepEqual(await framePending, daemonFrame);

  // 4. act_receipt rejection reasons preserve the session & pipe without closing.
  const cases: Array<{ action_id: string; action: Message; reason: string }> = [
    { action_id: "dup-1", action: { type: "click", x: 10, y: 20 }, reason: "duplicate_action_id" },
    { action_id: "stale-1", action: { type: "click", x: 10, y: 20 }, reason: "stale_target" },
    { action_id: "uipi-1", action: { type: "click", x: 10, y: 20 }, reason: "permission_denied" },
    { action_id: "pr2-drag", action: { type: "drag", x: 1, y: 2, x2: 3, y2: 4 }, reason: "unsupported_action" },
    { action_id: "pr2-type", action: { type: "type", text: "hi" }, reason: "unsupported_action" },
  ];
  for (const c of cases) {
    const p = f.call("act", {
      action_id: c.action_id,
      expected_frame_seq: 1,
      expected_geom_gen: 1,
      anchor_window_id: 7,
      action: c.action,
    });
    const req = await f.next();
    const reply = {
      id: req.message.id,
      ok: true,
      type: "act_receipt",
      action_id: c.action_id,
      outcome: "rejected",
      reason: c.reason,
      snapped_ax: null,
      cursor_pt: null,
      post_action_ts_ms: null,
      elapsed_ms: 1,
    };
    req.socket.write(line(reply));
    assert.deepEqual(await p, reply);
  }

  // Session remains healthy after all act_receipt rejections.
  const hbPending = f.call("heartbeat");
  const hbReq = await f.next();
  hbReq.socket.write(line({ ...ack, id: hbReq.message.id }));
  assert.deepEqual(await hbPending, { ...ack, id: hbReq.message.id });

  // 5. Verbatim whitespace-padded action_id and partial-input `unknown/cancelled` receipt pass cleanly.
  const rawId = " task-1 ";
  const rawPending = f.call("act", {
    action_id: rawId,
    expected_frame_seq: 1,
    expected_geom_gen: 1,
    anchor_window_id: 7,
    action: { type: "key", key: "tab", repeat: 3 },
  });
  const rawReq = await f.next();
  assert.equal(rawReq.message.action_id, rawId);
  const partialUnknownReply = {
    id: rawReq.message.id,
    ok: true,
    type: "act_receipt",
    action_id: rawId,
    outcome: "unknown",
    reason: "cancelled",
    snapped_ax: null,
    cursor_pt: null,
    post_action_ts_ms: 1700000000100,
    elapsed_ms: 5,
  };
  rawReq.socket.write(line(partialUnknownReply));
  assert.deepEqual(await rawPending, partialUnknownReply);
});
