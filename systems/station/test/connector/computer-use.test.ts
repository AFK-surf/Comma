// Ported from systems/connector/salix-connect/computer_use_test.go (same test names).
// Computer Use talks to the app's helper daemon over a private Unix socket with an auth token: the capability follows
// the helper's presence, actions map to daemon requests and responses to results, the helper launches as its prepared
// application, socket paths are per runtime and fit macOS's limit, and screenshots are stored bounded and expiring.
// The daemon is a real Unix socket that answers one request (local IPC); image expiry runs on the connector's clock.
import assert from "node:assert/strict";
import { mkdirSync, rmSync, existsSync, readFileSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { createConnection, createServer, type Server, Socket } from "node:net";
import { join } from "node:path";
import { test } from "node:test";
import { Effect, Exit } from "effect";
import { applyConfigFile, defaultConfig, normalizeConfig } from "../../src/connector/config.ts";
import { type Connector, makeConnector } from "../../src/connector/connector.ts";
import {
  COMPUTER_USE_AUTO_STARTED_ACTIVE_NOTE,
  COMPUTER_USE_HELLO_MESSAGE,
  COMPUTER_USE_IMAGE_MAX_BYTES,
  COMPUTER_USE_IMAGE_MAX_COUNT,
  COMPUTER_USE_IMAGE_TTL_MS,
  COMPUTER_USE_INLINE_IMAGE_MAX_BYTES,
  COMPUTER_USE_SOCKET_DIRECTORY_NAME,
  COMPUTER_USE_SOCKET_PATH_MAX_BYTES,
  COMPUTER_USE_USER_TOOK_CONTROL_CODE,
  computerUseBackgroundHelp,
  computerUseHelp,
  computerUseHelperOpenArgs,
  computerUseSocketIdentity,
  computerUseSocketPathForRuntime,
  defaultComputerUseSocketPath,
  makeComputerUse,
  makeComputerUseDaemons,
} from "../../src/connector/computer-use.ts";
import { sendPointToAsk } from "../../src/connector/computer-use-point-to-ask.ts";
import { type DriverConnection, makeWindowsComputerUse, type WindowsComputerUseDeps } from "../../src/connector/computer-use-windows.ts";
import { ScreenHelpers } from "../../src/screens/helper.ts";
import { tempDir } from "./support/temp.ts";

const darwin = process.platform === "darwin";
const macOnly = { skip: darwin ? false : "macOS only" };
const run = <A, E>(effect: Effect.Effect<A, E>) => Effect.runPromise(effect);

let daemonSeq = 0;

/** A daemon socket that answers the hello and then one request with `response`; the request it got is returned. */
function fakeDaemon(response: string) {
  const path = join("/tmp", `cu-${process.pid}-${++daemonSeq}.sock`);
  let resolveRequest: (request: Record<string, any>) => void = () => {};
  const request = new Promise<Record<string, any>>((resolve) => (resolveRequest = resolve));
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      resolveRequest(parsed);
      conn.end(response.endsWith("\n") ? response : `${response}\n`);
      server.close();
    });
  });
  return new Promise<{ path: string; request: Promise<Record<string, any>> }>((resolve) => server.listen(path, () => resolve({ path, request })));
}

function computerUseConnector(socketPath: string): Connector {
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  return makeConnector({ name: "laptop", root: tempDir(), computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } });
}

const assertToken = (request: Record<string, any>) => assert.ok(typeof request.auth_token === "string" && request.auth_token.trim(), "the request has no auth_token");

test("TestDefaultComputerUseHelperPathFollowsConnectorBinary", macOnly, () => {
  const dir = tempDir();
  const cfg = { ...defaultConfig(), executablePath: join(dir, "salix-connect") };
  normalizeConfig(cfg);
  assert.equal(cfg.computerUseHelperApp, join(dir, "native", "macos", "Comma Computer Use.app"));
});

test("TestComputerUseMetadataReflectsHelperAvailability", () => {
  const missing = makeConnector({ name: "laptop", root: tempDir(), computerUseHelperApp: join(tempDir(), "missing.app") });
  assert.equal(missing.metadata().capabilities!.computer_use_tool, false);
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const present = makeConnector({ name: "laptop", root: tempDir(), computerUseHelperApp: helperApp });
  assert.equal(present.metadata().capabilities!.computer_use_tool, darwin);
});

test("TestComputerUseStartSendsDaemonRequestAndReturnsHelp", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"display":{"display":1}}}');
  const c = computerUseConnector(daemon.path);
  const result = await run(c.computerUse({ action: "start", args: { apps: ["Safari"], display: 2 } }));
  assert.deepEqual([result.ok, result.mode], [true, "background"]);
  assert.match(String(result.help), /get_app_state/);
  const request = await daemon.request;
  assertToken(request);
  assert.equal(request.display, 2);
  assert.deepEqual(request.action.start, { apps: ["Safari"], mode: "background" });
});

test("TestComputerUseStartForwardsTaskTitleForTheNotch", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true}}');
  const c = computerUseConnector(daemon.path);
  await run(c.computerUse({ action: "start", args: { apps: ["Comma Studio"], title: "  Fix the\n login form " } }));
  assert.deepEqual((await daemon.request).action.start, { apps: ["Comma Studio"], mode: "background", title: "Fix the login form" });
});

test("TestComputerUseStartRejectsRemovedForegroundMode", async () => {
  // Rejected before any daemon request, so no socket is needed.
  for (const mode of ["foreground", "sideways"]) {
    const result = await run(makeConnector({}).computerUse({ action: "start", args: { mode } }));
    assert.equal(result.ok, false);
    assert.match(String(result.error), /background mode only/);
  }
});

for (const [action, args, payload] of [
  ["get_app_state", { app: "Notes", window_title: "Settings" }, { app: "Notes", window_title: "Settings" }],
  ["click", { snapshot_id: "s1", element_index: 7 }, { snapshot_id: "s1", element_index: 7 }],
  ["click", { snapshot_id: "s1", x: 10, y: 20 }, { snapshot_id: "s1", x: 10, y: 20 }],
  ["set_value", { snapshot_id: "s1", element_index: 3, value: "on" }, { snapshot_id: "s1", element_index: 3, value: "on" }],
  ["set_value", { snapshot_id: "s1", element_index: 3, value: "" }, { snapshot_id: "s1", element_index: 3, value: "" }],
  ["type_text", { snapshot_id: "s1", text: "  two\nlines " }, { snapshot_id: "s1", text: "  two\nlines " }],
  ["scroll", { snapshot_id: "s1", element_index: 2, direction: "down" }, { snapshot_id: "s1", element_index: 2, direction: "down" }],
] as const) {
  test(`TestComputerUseBackgroundActionsAddressSnapshotElements/${action}`, macOnly, async () => {
    const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"text":"state"}}');
    const c = computerUseConnector(daemon.path);
    assert.equal((await run(c.computerUse({ action, args }))).ok, true);
    assert.deepEqual((await daemon.request).action[action], { ...payload, no_help: true });
  });
}

test("TestComputerUseBackgroundElementActionsNeedSnapshot", async () => {
  const result = await run(makeConnector({}).computerUse({ action: "set_value", args: { element_index: 3, value: "on" } }));
  assert.equal(result.ok, false);
  assert.match(String(result.error), /snapshot_id/);
});

test("TestComputerUseBackgroundStateReturnsTreeWithScreenshot", macOnly, async () => {
  const daemon = await fakeDaemon(
    '{"kind":"final","response":{"ok":true,"text":"Computer Use state (ComputerUseNext Snapshot: s2)\\n<app_state>tree</app_state>","imageData":"AQID","imageContentType":"image/png","imageWidth":10,"imageHeight":20}}',
  );
  const c = computerUseConnector(daemon.path);
  const result = await run(c.computerUse({ action: "click", args: { snapshot_id: "s1", element_index: 7 } }));
  assert.equal(result.ok, true);
  assert.equal(typeof result.image_path, "string");
  assert.match(String(result.text), /<app_state>tree<\/app_state>/);
  await daemon.request;
});

/** Fills the connector's screenshot store to its count limit. */
async function fillImageStore(c: Connector) {
  const dir = await run(c.computerUseImageDirectory);
  for (let i = 0; i < COMPUTER_USE_IMAGE_MAX_COUNT; i++) writeFileSync(join(dir, `capture-${i}.png`), "x", { mode: 0o600 });
}

test("TestComputerUseActionThatRanIsNotFailedByAFullScreenshotStore", macOnly, async () => {
  const daemon = await fakeDaemon(
    '{"kind":"final","response":{"ok":true,"text":"Computer Use state (ComputerUseNext Snapshot: s2)\\n<app_state>tree</app_state>","imageData":"AQID","imageContentType":"image/png","imageWidth":10,"imageHeight":20}}',
  );
  const c = computerUseConnector(daemon.path);
  await fillImageStore(c);
  const result = await run(c.computerUse({ action: "click", args: { snapshot_id: "s1", element_index: 7 } }));
  // The daemon ran the click, so the result says it completed: the agent must not click again.
  assert.ok("click" in (await daemon.request).action);
  assert.equal(result.ok, true);
  assert.equal(result.image_path, undefined);
  assert.match(String(result.text), /<app_state>tree<\/app_state>/);
  assert.match(String(result.text), /computer_use screenshot storage is full/);
});

test("TestComputerUseCaptureFailsWhenScreenshotStoreIsFull", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"imageData":"AQID","imageContentType":"image/png","imageWidth":10,"imageHeight":20}}');
  const c = computerUseConnector(daemon.path);
  await fillImageStore(c);
  // A capture changed nothing on the device: without its screenshot it has no result.
  const result = await run(c.computerUse({ action: "get_screenshot" }));
  await daemon.request;
  assert.equal(result.ok, false);
  assert.match(String(result.error), /storage is full/);
});

test("TestComputerUseScreenshotConvertsImageEnvelope", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"imageData":"AQID","imageContentType":"image/jpeg","imageWidth":10,"imageHeight":20}}');
  const c = computerUseConnector(daemon.path);
  const result = await run(c.computerUse({ action: "get_screenshot" }));
  assert.equal(result.ok, true);
  const name = String(result.image_path);
  const read = await run(c.computerUse({ action: "read_image", args: { path: name } }));
  assert.equal(read.image_base64, "AQID");
  assert.deepEqual([result.image_width, result.image_height, result.image_size_bytes], [10, 20, 3]);
  const request = await daemon.request;
  assertToken(request);
  assert.ok("get_screenshot" in request.action);
});

test("TestComputerUseOpenPermissionFlowSendsControlRequest", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"message":"Authorization window opened.","permissions":{"accessibility":false,"screenRecording":true}}}');
  const c = computerUseConnector(daemon.path);
  const result = await run(c.computerUse({ action: "open-permission-flow" }));
  assert.equal(result.ok, true);
  assert.match(String(result.text), /Authorization window opened\./);
  assert.deepEqual(result.permissions, { accessibility: false, screenRecording: true });
  const request = await daemon.request;
  assertToken(request);
  assert.equal(request.control, "open-permission-flow");
  assert.ok(!("action" in request), "the permission flow request included an action");
});

for (const [action, response, daemonAction] of [
  ["permissions-status", '{"kind":"final","response":{"ok":true,"permissions":{"accessibility":true,"screenRecording":true}}}', "permissions_status"],
  ["list-applications", '{"kind":"final","response":{"ok":true,"text":"[]"}}', "list_applications"],
]) {
  test(`TestComputerUseQueriesSendDaemonAction/${action}`, macOnly, async () => {
    const daemon = await fakeDaemon(response);
    const c = computerUseConnector(daemon.path);
    assert.equal((await run(c.computerUse({ action }))).ok, true);
    const request = await daemon.request;
    assertToken(request);
    assert.ok(daemonAction in request.action, `the daemon action is not ${daemonAction}`);
  });
}

test("TestComputerUseShutdownSendsControlRequest", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true}}');
  const c = computerUseConnector(daemon.path);
  await run(c.shutdownComputerUseDaemon);
  const request = await daemon.request;
  assertToken(request);
  assert.equal(request.control, "shutdown");
});

test("TestComputerUsePermissionsOpenUIIsUnsupported", async () => {
  const result = await run(makeConnector({}).computerUse({ action: "permissions-open-ui" }));
  assert.equal(result.ok, false);
  assert.match(String(result.error), /unsupported computer_use action/);
});

test("TestComputerUseErrorsAndInterruptedResponses", macOnly, async () => {
  let daemon = await fakeDaemon('{"kind":"final","response":{"ok":false,"error":"daemon exploded"}}');
  let result = await run(computerUseConnector(daemon.path).computerUse({ action: "status" }));
  assert.deepEqual([result.ok, result.error], [false, "daemon exploded"]);
  await daemon.request;
  daemon = await fakeDaemon('{"kind":"final","response":{"ok":false,"interrupted":true,"message":"user took over"}}');
  result = await run(computerUseConnector(daemon.path).computerUse({ action: "status" }));
  assert.deepEqual([result.ok, result.error, result.interrupted], [false, "user took over", true]);
  await daemon.request;
});

test("TestComputerUseHelperOpenArgsCarryRuntimePathsAndToken", () => {
  const args = computerUseHelperOpenArgs("/Applications/Comma Computer Use.app", "/tmp/custom-computer-use.sock", "/tmp/@comma-staging/computer-use", "secret-token");
  for (const want of ["-n", "--env", "COMMA_COMPUTER_USE_SOCKET_PATH=/tmp/custom-computer-use.sock", "COMMA_COMPUTER_USE_RUNTIME_PATH=/tmp/@comma-staging/computer-use", "COMMA_COMPUTER_USE_AUTH_TOKEN=secret-token"]) {
    assert.ok(args.includes(want), `missing ${want}`);
  }
  assert.equal(args.at(-1), "/Applications/Comma Computer Use.app", "the app path is not last");
});

test("TestComputerUseLaunchesPreparedApplication", macOnly, async () => {
  const c = computerUseConnector(join(tempDir(), "daemon.sock"));
  const executable = join(c.config().computerUseHelperApp, "Contents", "MacOS", "CommaComputerUseDaemon");
  mkdirSync(join(executable, ".."), { recursive: true });
  writeFileSync(executable, `#!/bin/sh\n[ "$1" = --prepare-app ] || exit 1\nprintf '%s\\n' "$0.standalone.app"\n`, { mode: 0o755 });
  const command = await run(c.computerUseHelperCommand("test-token"));
  assert.equal(command.args.at(-1), `${executable}.standalone.app`, "launched something other than the installed app");
  writeFileSync(executable, "#!/bin/sh\necho 'installation busy' >&2\nexit 1\n", { mode: 0o755 });
  const failed = await Effect.runPromiseExit(c.computerUseHelperCommand("test-token"));
  assert.ok(Exit.isFailure(failed) && String(failed.cause).includes("installation busy"), "an installation failure did not stop the launch with an actionable error");
});

test("TestComputerUseSocketPathFollowsRuntimeRoot", macOnly, async () => {
  const first = computerUseSocketPathForRuntime("@comma-staging", join(tempDir(), "one", "profile"));
  const second = computerUseSocketPathForRuntime("@comma-staging", join(tempDir(), "two", "profile"));
  assert.notEqual(first, second, "same-basename runtime roots share a socket path");
  mkdirSync(join(first, ".."), { recursive: true, mode: 0o700 });
  const server = createServer();
  await new Promise<void>((resolve) => server.listen(first, () => resolve()));
  server.close();
  assert.ok(!computerUseSocketPathForRuntime("../unsafe namespace", join(tempDir(), "profile")).split("/").at(-1)!.includes(".."), "an unsafe namespace was not contained");
});

test("TestComputerUseSocketPathStaysWithinMacOSLimit", macOnly, () => {
  const env = { TMPDIR: join(tempDir(), "long-temp-root-".repeat(8)) };
  const path = computerUseSocketPathForRuntime("long-release-namespace-".repeat(8), join(tempDir(), "long-runtime-root-".repeat(16), "profile"), env.TMPDIR);
  assert.ok(Buffer.byteLength(path) + 1 <= COMPUTER_USE_SOCKET_PATH_MAX_BYTES, `the socket path is too long: ${path}`);
  assert.ok(path.startsWith("/tmp/comma-cu-"), "a long TMPDIR did not use the compact per-user fallback");
});

test("TestComputerUseSocketPathFallsBackAtExactMacOSBufferSize", macOnly, async () => {
  const namespace = "@comma-staging";
  const runtimeRoot = join(tempDir(), "profile");
  const relative = join(COMPUTER_USE_SOCKET_DIRECTORY_NAME, `${computerUseSocketIdentity(namespace, runtimeRoot)}.sock`);
  const rootLength = COMPUTER_USE_SOCKET_PATH_MAX_BYTES - Buffer.byteLength(relative) - 1;
  const prefix = `/tmp/comma-boundary-${process.pid}-`;
  const tempRoot = prefix + "x".repeat(rootLength - prefix.length);
  mkdirSync(tempRoot, { recursive: true, mode: 0o700 });
  try {
    const candidate = join(tempRoot, relative);
    assert.equal(Buffer.byteLength(candidate), COMPUTER_USE_SOCKET_PATH_MAX_BYTES);
    const path = computerUseSocketPathForRuntime(namespace, runtimeRoot, tempRoot);
    assert.ok(path !== candidate && path.startsWith("/tmp/comma-cu-"), "an exact-buffer-size path did not use the compact fallback");
    assert.ok(Buffer.byteLength(path) + 1 <= COMPUTER_USE_SOCKET_PATH_MAX_BYTES);
    mkdirSync(join(path, ".."), { recursive: true, mode: 0o700 });
    const server = createServer();
    await new Promise<void>((resolve) => server.listen(path, () => resolve()));
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(path, { force: true });
  } finally {
    rmSync(tempRoot, { recursive: true, force: true });
  }
});

test("TestComputerUseRuntimeFollowsElectronConfig", macOnly, async () => {
  const root = join(tempDir(), "@comma-staging");
  const configPath = join(tempDir(), "connector.json");
  writeFileSync(configPath, JSON.stringify({ connector: { root: "." }, electron: { runtime_namespace: "@comma-staging", runtime_root: root } }), { mode: 0o600 });
  const cfg = { ...defaultConfig(), configPath };
  await run(applyConfigFile(cfg, new Set()));
  normalizeConfig(cfg);
  assert.equal(cfg.computerUseSocketPath, computerUseSocketPathForRuntime("@comma-staging", root));
  assert.equal(cfg.computerUseRuntimePath, join(root, "computer-use"));
});

test("TestDefaultComputerUseSocketPathAvoidsGlobalTmpSocket", macOnly, () => {
  const path = defaultComputerUseSocketPath();
  assert.notEqual(path, "/tmp/computeruse.sock", "the default socket path is the global one");
  assert.ok(path.includes(COMPUTER_USE_SOCKET_DIRECTORY_NAME));
});

test("TestComputerUseImageExpiryAndIsolation", async () => {
  const runtimePath = tempDir();
  const c = makeConnector({ computerUseRuntimePath: runtimePath, testClock: true });
  const result = await run(c.storeComputerUseImage({ imageData: Buffer.from("image"), imageContentType: "image/png" }));
  const name = String(result.image_path);
  const path = join(runtimePath, "screenshots", name);
  assert.equal(readFileSync(path, "utf8"), "image");
  // An independently made connector reads a retained image after a restart.
  assert.equal((await run(makeConnector({ computerUseRuntimePath: runtimePath }).readComputerUseImage(name))).ok, true);
  assert.equal((await run(c.readComputerUseImage(`../${name}`))).ok, false, "a path outside the image directory was read");
  const old = new Date(c.nowForTest() - COMPUTER_USE_IMAGE_TTL_MS - 1000);
  utimesSync(path, old, old);
  assert.equal((await run(c.readComputerUseImage(name))).ok, false, "an expired image was read");
  assert.ok(!existsSync(path), "the expired image remains");
});

test("TestComputerUseImageStorageBound", async () => {
  const c = makeConnector({ computerUseRuntimePath: tempDir() });
  assert.ok(Exit.isFailure(await Effect.runPromiseExit(c.storeComputerUseImage({ imageData: Buffer.alloc(COMPUTER_USE_IMAGE_MAX_BYTES + 1), imageContentType: "image/png" }))), "an oversized image was accepted");
  await fillImageStore(c);
  assert.ok(Exit.isFailure(await Effect.runPromiseExit(c.storeComputerUseImage({ imageData: Buffer.from("new"), imageContentType: "image/png" }))), "an image above the count limit was accepted");
  assert.equal((await run(c.readComputerUseImage("capture-0.png"))).ok, true);
});

let nextTestSocket = 0;
const testSocketPath = (label: string) => join("/tmp", `cu-${label}-${process.pid}-${++nextTestSocket}.sock`);

test("TestComputerUseConcurrentEnsureLaunchesHelperOnce", macOnly, async () => {
  const dir = tempDir();
  const socketPath = testSocketPath("once");
  const launchSignalPath = testSocketPath("launched");
  const helperApp = join(dir, "Comma Computer Use.app");
  const executable = join(helperApp, "Contents", "MacOS", "CommaComputerUseDaemon");
  const binDir = join(dir, "bin");
  const startsFile = join(dir, "starts.txt");
  mkdirSync(join(executable, ".."), { recursive: true });
  mkdirSync(binDir, { recursive: true });
  writeFileSync(executable, `#!/bin/sh\n[ "$1" = --prepare-app ] || exit 1\nprintf '1\\n' >> "${startsFile}"\nprintf '%s\\n' "$0.standalone.app"\n`, { mode: 0o755 });

  const cu = makeComputerUse(
    {
      computerUseHelperApp: helperApp,
      computerUseSocketPath: socketPath,
      computerUseRuntimePath: tempDir(),
      env: { ...process.env, PATH: `${binDir}:${process.env.PATH ?? ""}`, HOME: dir },
    },
    () => {},
  );
  const token = cu.authToken();
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      const ok = parsed.auth_token === token && parsed.control === "hello";
      conn.end(`${JSON.stringify({ kind: "final", response: ok ? { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } : { ok: false, error: "unauthorized" } })}\n`);
    });
  });

  // Publish the daemon socket once `open` runs, while the second `ensureDaemon` caller waits on the mutex.
  let resolveLaunched: () => void = () => {};
  const launched = new Promise<void>((resolve) => (resolveLaunched = resolve));
  const launchNoticeServer = createServer((conn) => {
    conn.end();
    resolveLaunched();
  });
  await new Promise<void>((resolve) => launchNoticeServer.listen(launchSignalPath, () => resolve()));
  writeFileSync(
    join(binDir, "open"),
    `#!/bin/sh\n"${process.execPath}" -e 'const s = require("node:net").connect(${JSON.stringify(launchSignalPath)}, () => s.end())'\n`,
    { mode: 0o755 },
  );
  const publishWhenLaunched = (async () => {
    await launched;
    await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  })();

  try {
    await Promise.all([run(cu.ensureDaemon), run(cu.ensureDaemon), publishWhenLaunched]);
    const starts = readFileSync(startsFile, "utf8").trim().split("\n").filter(Boolean);
    assert.equal(starts.length, 1, `expected 1 helper preparation, got ${starts.length}`);
  } finally {
    await new Promise<void>((resolve) => launchNoticeServer.close(() => resolve()));
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(launchSignalPath, { force: true });
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseWorkspaceConnectorsShareOneDaemonTokenAndLifetime", macOnly, async () => {
  const socketPath = testSocketPath("shared");
  const seenTokens: string[] = [];
  const seenControls: string[] = [];
  let acceptedToken = "";
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      acceptedToken ||= parsed.auth_token;
      if (parsed.auth_token !== acceptedToken) {
        conn.end('{"kind":"final","response":{"ok":false,"error":"Unauthorized computer_use request"}}\n');
        return;
      }
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seenTokens.push(parsed.auth_token);
      if (parsed.control) seenControls.push(parsed.control);
      conn.end('{"kind":"final","response":{"ok":true,"text":"[]"}}\n');
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  try {
    const daemons = makeComputerUseDaemons();
    const helperApp = join(tempDir(), "Comma Computer Use.app");
    mkdirSync(helperApp, { recursive: true });
    const first = makeConnector({ name: "laptop", root: tempDir(), computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } }, undefined, { computerUseDaemons: daemons });
    const second = makeConnector({ name: "laptop", root: tempDir(), computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } }, undefined, { computerUseDaemons: daemons });

    assert.equal((await run(first.computerUse({ action: "list-applications" }))).ok, true);
    assert.equal((await run(second.computerUse({ action: "list-applications" }))).ok, true);
    assert.equal(seenTokens.length, 2);
    assert.equal(seenTokens[0], seenTokens[1], "workspace connectors on the same socket used different auth tokens");

    await run(first.shutdownComputerUseDaemon);
    assert.deepEqual(seenControls, [], "closing one workspace stopped the shared daemon while another still ran");
    assert.ok(existsSync(socketPath), "closing one workspace unlinked the shared socket");
    assert.equal((await run(second.computerUse({ action: "list-applications" }))).ok, true);

    await run(second.shutdownComputerUseDaemon);
    assert.deepEqual(seenControls, ["shutdown"]);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseForwardsSessionIdAndIsolatesWorkspaceConnectors", macOnly, async () => {
  const socketPath = testSocketPath("session-isolation");
  const seen: Array<Record<string, any>> = [];
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      conn.end('{"kind":"final","response":{"ok":true,"text":"ok"}}\n');
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  try {
    const daemons = makeComputerUseDaemons();
    const helperApp = join(tempDir(), "Comma Computer Use.app");
    mkdirSync(helperApp, { recursive: true });
    const first = makeConnector({ name: "laptop", root: tempDir(), computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } }, undefined, { computerUseDaemons: daemons });
    const second = makeConnector({ name: "laptop", root: tempDir(), computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } }, undefined, { computerUseDaemons: daemons });

    assert.equal((await run(first.computerUse({ action: "start", args: { title: "Task A" } }))).ok, true);
    assert.equal((await run(second.computerUse({ action: "start", args: { title: "Task B" } }))).ok, true);
    assert.equal((await run(first.computerUse({ action: "click", session_id: "agent-explicit", args: { snapshot_id: "s1", element_index: 1, session_id: "spoofed-in-args" } }))).ok, true);
    assert.equal((await run(first.computerUse({ action: "click", args: { snapshot_id: "s1", element_index: 1, session_id: "spoofed-in-args" } }))).ok, true);

    assert.equal(typeof seen[0].session_id, "string");
    assert.equal(typeof seen[1].session_id, "string");
    assert.notEqual(seen[0].session_id, seen[1].session_id, "distinct connectors on one daemon must carry distinct session_ids");
    assert.equal(seen[2].session_id, "agent-explicit", "top-level dispatcher session_id must take precedence over args.session_id");
    assert.equal(seen[3].session_id, seen[0].session_id, "untrusted args.session_id must never override connector default session_id");

    // Closing the first connector releases only its own session and does not shut down the shared daemon.
    await run(first.shutdownComputerUseDaemon);
    assert.equal(seen.length, 5);
    assert.ok("end" in seen[4].action);
    assert.equal(seen[4].session_id, seen[0].session_id);
    assert.equal(seen[4].control, undefined);

    // Closing the last connector releases its session and shuts down the daemon.
    await run(second.shutdownComputerUseDaemon);
    assert.equal(seen.length, 7);
    assert.ok("end" in seen[5].action);
    assert.equal(seen[5].session_id, seen[1].session_id);
    assert.equal(seen[6].control, "shutdown");
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseBatchActionsAndOutputFlagsForwardToDaemon", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"text":"Completed 3/3 steps."}}');
  const c = computerUseConnector(daemon.path);
  const result = await run(
    c.computerUse({
      action: "actions",
      args: {
        snapshot_id: "s1",
        screenshot: true,
        full: false,
        steps: [
          { op: "click", element_index: 4 },
          { op: "type_text", text: "hello", element_index: 5 },
          { op: "press_key", key: "return" },
        ],
      },
    }),
  );
  assert.equal(result.ok, true);
  assert.deepEqual((await daemon.request).action.actions, {
    snapshot_id: "s1",
    screenshot: true,
    full: false,
    no_help: true,
    steps: [
      { op: "click", element_index: 4 },
      { op: "type_text", text: "hello", element_index: 5 },
      { op: "press_key", key: "return" },
    ],
  });
});

test("TestComputerUsePressGlobalKeyNeedsNoSnapshot", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"text":"Pressed option+command+space for the whole system."}}');
  const c = computerUseConnector(daemon.path);
  const result = await run(c.computerUse({ action: "press-global-key", args: { key: "option+command+space" } }));
  assert.equal(result.ok, true);
  assert.deepEqual((await daemon.request).action, { press_global_key: { key: "option+command+space" } });
  assert.match(String((await run(c.computerUse({ action: "press_global_key", args: {} }))).error), /'key'/);
});

test("TestComputerUsePointToAskPassthroughAndValidation", macOnly, async () => {
  const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"text":"Point to Ask (hover)\\n  Active: yes"}}');
  const c = computerUseConnector(daemon.path);
  const res = await run(c.computerUse({
    action: "point-to-ask",
    args: { op: "hover", snapshot_id: "snap-1", element_index: 4 },
  }));
  assert.equal(res.ok, true);
  assert.deepEqual((await daemon.request).action, {
    point_to_ask: { op: "hover", snapshot_id: "snap-1", element_index: 4 },
  });

  const regionDaemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"text":"Point to Ask (select_region)\\n  Active: yes"}}');
  const c2 = computerUseConnector(regionDaemon.path);
  const regionRes = await run(c2.computerUse({
    action: "point_to_ask",
    args: { op: "select-region", x: 10, y: 20, w: 300, h: 150 },
  }));
  assert.equal(regionRes.ok, true);
  assert.deepEqual((await regionDaemon.request).action, {
    point_to_ask: { op: "select_region", x: 10, y: 20, w: 300, h: 150 },
  });

  assert.match(String((await run(c.computerUse({ action: "point_to_ask", args: {} }))).error), /'op' is required/);
  assert.match(String((await run(c.computerUse({ action: "point_to_ask", args: { op: "bogus" } }))).error), /must be one of/);
  assert.match(String((await run(c.computerUse({ action: "point_to_ask", args: { op: "hover" } }))).error), /requires 'element_index'/);
  assert.match(String((await run(c.computerUse({ action: "point_to_ask", args: { op: "hover", element_index: 2 } }))).error), /'snapshot_id' is required/);
  assert.match(String((await run(c.computerUse({ action: "point_to_ask", args: { op: "select_region", x: 10, y: 20, w: 0, h: 50 } }))).error), /positive 'w' and 'h'/);
  assert.match(String((await run(c.computerUse({ action: "point_to_ask", args: { op: "submit", text: "   " } }))).error), /'text' is required/);
});

test("TestComputerUseBatchActionsValidateSteps", async () => {
  const c = makeConnector({});
  assert.match(String((await run(c.computerUse({ action: "actions", args: { steps: [{ op: "press_key", key: "tab" }] } }))).error), /snapshot_id/);
  assert.match(String((await run(c.computerUse({ action: "actions", args: { snapshot_id: "s1", steps: [] } }))).error), /non-empty array/);
  const tooMany = Array.from({ length: 21 }, () => ({ op: "press_key", key: "tab" }));
  assert.match(String((await run(c.computerUse({ action: "actions", args: { snapshot_id: "s1", steps: tooMany } }))).error), /at most 20 steps/);
  assert.match(String((await run(c.computerUse({ action: "actions", args: { snapshot_id: "s1", steps: [{ op: "bogus" }] } }))).error), /unsupported op/);
});

test("TestComputerUseScriptExecutesMultiStepFlowOverDaemon", macOnly, async () => {
  const socketPath = testSocketPath("script");
  const seen: Array<Record<string, any>> = [];
  let seq = 0;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      seq++;
      conn.end(
        `${JSON.stringify({
          kind: "final",
          response: { ok: true, text: `Computer Use state (ComputerUseNext Snapshot: s${seq})\n<app_state>\n0 window\n1 button Save\n</app_state>` },
        })}\n`,
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  try {
    const c = computerUseConnector(socketPath);
    const result = await run(
      c.computerUse({
        action: "script",
        args: {
          code: `
            const st = await cua.getAppState("Notes");
            if (st.text.includes("Save")) await cua.click(1);
            return { finalSnap: cua.lastSnapshotId };
          `,
        },
      }),
    );
    assert.equal(result.ok, true);
    const parsed = JSON.parse(String(result.text));
    assert.equal(parsed.ok, true);
    assert.deepEqual(parsed.result, { finalSnap: "s2" });
    assert.equal(parsed.last_snapshot_id, "s2");
    assert.equal(seen.length, 2);
    assert.deepEqual(seen[0].action.get_app_state, { app: "Notes", no_help: true });
    assert.deepEqual(seen[1].action.click, { snapshot_id: "s1", element_index: 1, no_help: true });
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseScriptKeepsPhysicalScreenOnAutoStart", macOnly, async () => {
  const socketPath = testSocketPath("script-physical");
  const seen: Array<Record<string, any>> = [];
  let started = false;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      if (parsed.action?.start) started = true;
      const response =
        parsed.action?.get_app_state && !started
          ? { ok: false, error: "no active session" }
          : { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>\n0 window\n</app_state>" };
      conn.end(`${JSON.stringify({ kind: "final", response })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  try {
    const c = computerUseConnector(socketPath);
    const result = await run(
      c.computerUse({
        action: "script",
        args: { code: `await cua.getAppState("Slack"); return 1;`, virtual_desktop: false },
      }),
    );
    assert.equal(result.ok, true);
    assert.equal(result.auto_started, true);
    assert.match(String(result.help), /Physical-screen mode \(virtual_desktop: false\)/);
    assert.doesNotMatch(String(result.help), /NEVER bring an app to the foreground/);
    const start = seen.find((req) => req.action?.start)?.action.start;
    assert.deepEqual(start, { apps: [], mode: "background", virtual_desktop: false });
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseScriptRejectsEmptyCode", async () => {
  const result = await run(makeConnector({}).computerUse({ action: "script", args: { code: "   " } }));
  assert.equal(result.ok, false);
  assert.match(String(result.error), /'code' is required/);
});

test("TestComputerUseDesktopHoldGateBlocksActionsCrossPlatformAndLeaseExpiresFailOpen", async () => {
  const scheduled: Array<{ ms: number; fire: () => void; cancelled: boolean }> = [];
  const helpers = new ScreenHelpers({
    releaseGraceMs: 400,
    after: (ms, f) => {
      const item = { ms, fire: f, cancelled: false };
      scheduled.push(item);
      return () => {
        item.cancelled = true;
      };
    },
  });
  const cu = makeComputerUse(
    {
      computerUseHelperApp: join(tempDir(), "missing.app"),
      computerUseSocketPath: join(tempDir(), "cu.sock"),
      computerUseRuntimePath: tempDir(),
      env: {},
    },
    () => {},
    undefined,
    helpers,
  );

  // Explicit hold blocks non-allowlisted actions immediately even without a running daemon.
  const release = helpers.hold();
  const blocked = await run(cu.call({ action: "get_app_state", args: { app: "Notes" } }));
  assert.equal(blocked.ok, false);
  assert.equal(blocked.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
  assert.match(String(blocked.error), /^user_took_control:/);

  const blockedScript = await run(cu.call({ action: "script", args: { code: "return 1;" } }));
  assert.equal(blockedScript.ok, false);
  assert.equal(blockedScript.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);

  // Non-immediate view teardown keeps hold alive across the 400ms app <-> display swap grace window.
  release(false);
  assert.equal(helpers.held(), true);
  assert.equal(scheduled.length, 1);
  assert.equal(scheduled[0]!.ms, 400);
  // A replacement view taking hold cancels the grace timer without any unheld dip.
  const swapped = helpers.hold();
  assert.equal(scheduled[0]!.cancelled, true);
  assert.equal(helpers.held(), true);
  // Explicit Control -> Watch release (`immediate = true`) clears hold with zero delay.
  swapped(true);
  assert.equal(helpers.held(), false);

  // Lease-backed desktop agent presence expires fail-open on TTL.
  helpers.touchAgent("sess-ttl", 5000);
  assert.equal(helpers.agent, "agent");
  const ttlTimer = scheduled.find((item) => item.ms === 5000 && !item.cancelled)!;
  ttlTimer.fire();
  assert.equal(helpers.agent, null);
  helpers.dispose();
});

test("TestComputerUseDesktopHoldAllowsStartSyncsDaemonAndClearsAgentOnSessionGone", macOnly, async () => {
  const socketPath = testSocketPath("desktop-hold");
  const seen: Array<Record<string, any>> = [];
  let nextError: string | null = null;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      if (parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "ok" } })}\n`);
        return;
      }
      if (nextError) {
        const err = nextError;
        nextError = null;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: err } })}\n`);
        return;
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, text: "ok" } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const helpers = new ScreenHelpers();
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    (eff) => void Effect.runFork(eff),
    undefined,
    helpers,
  );
  try {
    // User already holds Control before `start`: `start` still succeeds so `agent: true` mounts the Return bar,
    // syncs `user-hold: true` to daemon first, and warns the agent (`held_by_person: true`).
    const release = helpers.hold();
    const started = await run(cu.call({ action: "start", args: { apps: ["Notes"] }, session_id: "sess-a" }));
    assert.equal(started.ok, true);
    assert.equal(started.held_by_person, true);
    assert.equal(helpers.agent, "agent");
    assert.ok(seen.some((req) => req.control === "user-hold" && req.held === true));
    assert.ok(seen.some((req) => req.action?.start));

    // Allowlisted read-only/diagnostic calls still pass while held; mutating/state calls fail `user_took_control`.
    assert.equal((await run(cu.call({ action: "status", session_id: "sess-a" }))).ok, true);
    assert.equal((await run(cu.call({ action: "list_apps", session_id: "sess-a" }))).ok, true);
    const blocked = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-a" }));
    assert.equal(blocked.ok, false);
    assert.equal(blocked.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);

    // Releasing hold unlocks actions and syncs `user-hold: false` before the next daemon action.
    release(true);
    const afterRelease = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-a" }));
    assert.equal(afterRelease.ok, true);
    assert.ok(seen.some((req) => req.control === "user-hold" && req.held === false));

    // Local Notch Stop / session-gone error clears desktop `agent` presence immediately.
    nextError = "the user stopped this Computer Use session from the notch; ask the user before starting it again";
    const stopped = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-a" }));
    assert.equal(stopped.ok, false);
    assert.equal(helpers.agent, null);
  } finally {
    await run(cu.shutdown);
    helpers.dispose();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseInFlightActionCompletingDuringTakeoverDiscardsScreenshotAndAbortsScript", macOnly, async () => {
  const socketPath = testSocketPath("inflight-hold");
  const helpers = new ScreenHelpers();
  const holdState: { release: ((immediate?: boolean) => void) | null } = { release: null };
  let triggerHoldOnNextAction = false;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      if (triggerHoldOnNextAction) {
        triggerHoldOnNextAction = false;
        holdState.release = helpers.hold();
      }
      conn.end(
        `${JSON.stringify({
          kind: "final",
          response: { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>secret</app_state>", imageData: "AQID", imageContentType: "image/png", imageWidth: 10, imageHeight: 20 },
        })}\n`,
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  const runtimePath = tempDir();
  mkdirSync(helperApp, { recursive: true });
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: runtimePath, env: { HOME: tempDir() } },
    (eff) => void Effect.runFork(eff),
    undefined,
    helpers,
  );
  try {
    // 1) In-flight get_app_state finishes right after takeover: screenshot MUST NOT be stored or returned.
    triggerHoldOnNextAction = true;
    const inflight = await run(cu.call({ action: "get_app_state", args: { app: "Notes" } }));
    assert.equal(inflight.ok, false);
    assert.equal(inflight.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
    assert.equal(inflight.image_path, undefined);
    const shotDir = join(runtimePath, "screenshots");
    assert.equal(existsSync(shotDir), false, "post-takeover screenshot must not be persisted to disk");

    holdState.release?.(true);
    holdState.release = null;

    // 2) Mid-script takeover immediately aborts the isolated Code-Act child process via AbortSignal.
    triggerHoldOnNextAction = true;
    const scriptResult = await run(
      cu.call({
        action: "script",
        args: {
          code: `
            await cua.getAppState("Notes");
            while (true) {}
          `,
        },
      }),
    );
    assert.equal(scriptResult.ok, false);
    assert.equal(scriptResult.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
  } finally {
    holdState.release?.(true);
    await run(cu.shutdown);
    helpers.dispose();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUsePreservesUserTookControlCodeOnLocalMacNotchPause", macOnly, async () => {
  const socketPath = testSocketPath("local-notch-pause");
  const pauseMessage =
    "user_took_control: the user paused this Computer Use session to take control; pause and wait for the user to return control, then call get_app_state to refresh before continuing";
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: pauseMessage } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  try {
    const c = computerUseConnector(socketPath);
    const direct = await run(c.computerUse({ action: "click", args: { snapshot_id: "s1", element_index: 1 } }));
    assert.equal(direct.ok, false);
    assert.equal(direct.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
    assert.equal(direct.error, pauseMessage);

    const scripted = await run(
      c.computerUse({
        action: "script",
        args: {
          code: `
            try {
              await cua.getAppState("Notes");
              return "swallowed";
            } catch (err) {
              return "caught:" + err.message;
            }
          `,
        },
      }),
    );
    assert.equal(scripted.ok, false);
    assert.equal(scripted.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
    assert.match(String(scripted.error), /^user_took_control:/);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseGetAppStateAutoStartsOnNoActiveSessionAndUsesHotPathAfterward", macOnly, async () => {
  const socketPath = testSocketPath("auto-start");
  const seen: Array<Record<string, any>> = [];
  let sessionActive = false;
  const jpegBase64 = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]).toString("base64");
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      if (parsed.action?.start) {
        sessionActive = true;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "session started" } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state) {
        if (!sessionActive) {
          conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session; run `start` first" } })}\n`);
          return;
        }
        conn.end(
          `${JSON.stringify({
            kind: "final",
            response: {
              ok: true,
              text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>ok</app_state>",
              imageData: jpegBase64,
              imageContentType: "image/jpeg",
              imageWidth: 1536,
              imageHeight: 288,
            },
          })}\n`,
        );
        return;
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const helpers = new ScreenHelpers();
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
    undefined,
    helpers,
  );
  try {
    const cold = await run(
      cu.call({
        action: "get_app_state",
        args: { app: "Notes", title: "Review", virtual_desktop: false },
        session_id: "sess-cold",
      }),
    );
    assert.equal(cold.ok, true);
    assert.equal(cold.auto_started, true);
    assert.match(String(cold.help), /get_app_state/);
    assert.match(String(cold.help), /Physical-screen mode \(virtual_desktop: false\)/);
    assert.doesNotMatch(String(cold.help), /NEVER bring an app to the foreground/);
    assert.match(String(cold.image_path), /^capture-[0-9a-f]+\.jpg$/);
    assert.equal(cold.image_content_type, "image/jpeg");
    assert.equal(helpers.agent, "agent");
    assert.equal(seen.length, 3);
    assert.ok("get_app_state" in seen[0]!.action);
    assert.deepEqual(seen[1]!.action.start, { apps: [], mode: "background", title: "Review", virtual_desktop: false });
    assert.ok("get_app_state" in seen[2]!.action);

    // Hot path: active session sends only one get_app_state and zero start requests.
    const hot = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-cold" }));
    assert.equal(hot.ok, true);
    assert.equal(hot.auto_started, undefined);
    assert.equal(hot.help, undefined);
    assert.equal(seen.length, 4);
    assert.ok("get_app_state" in seen[3]!.action);

    // Invalid virtual_desktop during cold auto-start returns { ok: false, error } instead of throwing.
    sessionActive = false;
    const bad = await run(
      cu.call({
        action: "get_app_state",
        args: { app: "Notes", virtual_desktop: "bad" },
        session_id: "sess-bad-vd",
      }),
    );
    assert.equal(bad.ok, false);
    assert.match(String(bad.error), /virtual_desktop/);
  } finally {
    await run(cu.shutdown);
    helpers.dispose();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseGetAppStateNeverAutoStartsOnStoppedForeignStartingOrHeld", macOnly, async () => {
  const socketPath = testSocketPath("no-auto-start");
  const seen: Array<Record<string, any>> = [];
  let nextError = "";
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: nextError } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const helpers = new ScreenHelpers();
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
    undefined,
    helpers,
  );
  try {
    for (const err of [
      "the user stopped this Computer Use session from the notch; ask the user before starting it again",
      "Computer Use is currently used by another session; cannot perform actions on its session",
      "user_took_control: the user paused this Computer Use session to take control",
      "session is still starting; retry once start completes",
    ]) {
      nextError = err;
      const res = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-x" }));
      assert.equal(res.ok, false);
      assert.equal(res.error, err);
    }
    assert.equal(seen.filter((req) => Boolean(req.action?.start)).length, 0, "must never auto-start on non-empty-session errors");

    const release = helpers.hold();
    const heldRes = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-x" }));
    assert.equal(heldRes.ok, false);
    assert.equal(heldRes.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
    assert.equal(seen.length, 4, "must not contact daemon while desktopControl is held");
    release(true);
  } finally {
    await run(cu.shutdown);
    helpers.dispose();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseGetAppStateAutoStartAbortsIfHeldDuringStart", macOnly, async () => {
  const socketPath = testSocketPath("auto-start-held");
  const seen: Array<Record<string, any>> = [];
  const helpers = new ScreenHelpers();
  const holdState: { release: ((immediate?: boolean) => void) | null } = { release: null };
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      if (parsed.action?.get_app_state) {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session; run `start` first" } })}\n`);
        return;
      }
      if (parsed.action?.start) {
        holdState.release = helpers.hold();
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "session started" } })}\n`);
        return;
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
    undefined,
    helpers,
  );
  try {
    const res = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-held" }));
    assert.equal(res.ok, false);
    assert.equal(res.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
    assert.equal(seen.length, 2, "must not retry get_app_state after takeover during auto-start");
    assert.ok("get_app_state" in seen[0]!.action);
    assert.ok("start" in seen[1]!.action);
  } finally {
    holdState.release?.(true);
    await run(cu.shutdown);
    helpers.dispose();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseWindowsGetAppStateAutoStartsAndPreservesMultiSessionMutex", async () => {
  const calls: Array<[string, Record<string, unknown>]> = [];
  const jpegBase64 = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]).toString("base64");
  const connection: DriverConnection = {
    async callTool(name, args) {
      calls.push([name, args]);
      if (name === "list_apps") {
        return { structured: { apps: [{ name: "Notepad", pid: 1140, running: true }] }, text: "", isError: false };
      }
      if (name === "list_windows") {
        return { structured: { windows: [{ pid: 1140, title: "Untitled - Notepad", window_id: 42, is_on_screen: true, z_index: 1 }] }, text: "", isError: false };
      }
      if (name === "get_window_state") {
        return {
          structured: {
            app_name: "notepad.exe",
            window_title: "Untitled - Notepad",
            capture_id: "cap_1",
            screenshot_width: 800,
            screenshot_height: 600,
            tree_markdown: '- Window "Untitled - Notepad"',
            elements: [],
          },
          image: { data: jpegBase64, mimeType: "image/jpeg" },
          text: "",
          isError: false,
        };
      }
      return { structured: {}, text: "", isError: false };
    },
    close: async () => {},
  };
  const runtimePath = tempDir();
  const helpers = new ScreenHelpers();
  const win = makeWindowsComputerUse(
    {
      executable: "cua-driver.exe",
      home: join(runtimePath, "cua-driver"),
      cursorThemes: join(runtimePath, "themes"),
      env: {},
      storeImage: (response) =>
        Effect.succeed({
          ok: true,
          image_path: response.imageContentType === "image/jpeg" ? "capture-win.jpg" : "capture-win.png",
          image_content_type: response.imageContentType,
        }),
      isHeld: () => helpers.held(),
      watchHold: (listener) => helpers.watchHold(listener),
    },
    async () => connection,
  );
  const cu = makeComputerUse(
    { computerUseHelperApp: "cua-driver.exe", computerUseSocketPath: "", computerUseRuntimePath: runtimePath, env: {} },
    () => {},
    undefined,
    helpers,
    win,
  );
  try {
    // Cold get_app_state auto-starts session A and returns help + JPEG image.
    const cold = await run(cu.call({ action: "get_app_state", args: { app: "notepad" }, session_id: "sess-A" }));
    assert.equal(cold.ok, true);
    assert.equal(cold.auto_started, true);
    assert.match(String(cold.help), /get_app_state/);
    assert.equal(cold.image_path, "capture-win.jpg");
    assert.equal(cold.image_content_type, "image/jpeg");
    assert.equal(calls.filter(([name]) => name === "start_session").length, 1);

    // Hot path for session A does not call start_session again.
    const hot = await run(cu.call({ action: "get_app_state", args: { app: "notepad" }, session_id: "sess-A" }));
    assert.equal(hot.ok, true);
    assert.equal(hot.auto_started, undefined);
    assert.equal(calls.filter(([name]) => name === "start_session").length, 1);

    // Foreign session B is rejected by multi-session mutex and never bypasses ownership.
    const foreign = await run(cu.call({ action: "get_app_state", args: { app: "notepad" }, session_id: "sess-B" }));
    assert.equal(foreign.ok, false);
    assert.match(String(foreign.error), /another session/);
    assert.equal(calls.filter(([name]) => name === "start_session").length, 1);
  } finally {
    await run(cu.shutdown);
    helpers.dispose();
  }
});

test("TestComputerUseMacAutoStartFailedGetAppStateReportsActiveSessionAndDeliversHelpOnNextSuccess", macOnly, async () => {
  const socketPath = testSocketPath("mac-autostart-fail");
  const seen: Array<Record<string, any>> = [];
  let sessionActive = false;
  let failOnce = true;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      seen.push(parsed);
      if (parsed.action?.start) {
        sessionActive = true;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "session started" } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state) {
        if (!sessionActive) {
          conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session; run `start` first" } })}\n`);
          return;
        }
        if (failOnce) {
          failOnce = false;
          conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "windowNotFound app=Notes" } })}\n`);
          return;
        }
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>ok</app_state>" } })}\n`);
        return;
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
  );
  try {
    const failed = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-f" }));
    assert.equal(failed.ok, false);
    assert.equal(failed.auto_started, true);
    assert.match(String(failed.error), /windowNotFound/);
    assert.equal(failed.text, COMPUTER_USE_AUTO_STARTED_ACTIVE_NOTE);
    assert.equal(seen.filter((req) => Boolean(req.action?.start)).length, 1);

    const recovered = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-f" }));
    assert.equal(recovered.ok, true);
    assert.equal(recovered.auto_started, true);
    assert.match(String(recovered.help), /get_app_state/);
    assert.equal(seen.filter((req) => Boolean(req.action?.start)).length, 1);

    const third = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-f" }));
    assert.equal(third.ok, true);
    assert.equal(third.auto_started, undefined);
    assert.equal(third.help, undefined);
  } finally {
    await run(cu.shutdown);
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseWindowsAutoStartFailedGetAppStateDeliversHelpAndIdleExpiryRestarts", async () => {
  const calls: Array<[string, Record<string, unknown>]> = [];
  let now = 1_000_000;
  const connection: DriverConnection = {
    async callTool(name, args) {
      calls.push([name, args]);
      if (name === "list_apps") {
        return { structured: { apps: [{ name: "Notepad", pid: 1140, running: true }] }, text: "", isError: false };
      }
      if (name === "list_windows") {
        return { structured: { windows: [{ pid: 1140, title: "Untitled - Notepad", window_id: 42, is_on_screen: true, z_index: 1 }] }, text: "", isError: false };
      }
      if (name === "get_window_state") {
        return {
          structured: {
            app_name: "notepad.exe",
            window_title: "Untitled - Notepad",
            capture_id: "cap_1",
            screenshot_width: 800,
            screenshot_height: 600,
            tree_markdown: '- Window "Untitled - Notepad"',
            elements: [],
          },
          text: "",
          isError: false,
        };
      }
      return { structured: {}, text: "", isError: false };
    },
    close: async () => {},
  };
  const runtimePath = tempDir();
  const win = makeWindowsComputerUse(
    {
      executable: "cua-driver.exe",
      home: join(runtimePath, "cua-driver"),
      cursorThemes: join(runtimePath, "themes"),
      env: {},
      storeImage: () => Effect.succeed({ ok: true, image_path: "capture-win.jpg", image_content_type: "image/jpeg" }),
      nowMs: () => now,
      idleTimeoutMs: 10_000,
    },
    async () => connection,
  );
  const cu = makeComputerUse(
    { computerUseHelperApp: "cua-driver.exe", computerUseSocketPath: "", computerUseRuntimePath: runtimePath, env: {} },
    () => {},
    undefined,
    undefined,
    win,
  );
  try {
    // Auto-start succeeds, but get_app_state fails (app not running): surface active-session note and keep help owed.
    const failed = await run(cu.call({ action: "get_app_state", args: { app: "Paint" }, session_id: "sess-w" }));
    assert.equal(failed.ok, false);
    assert.equal(failed.auto_started, true);
    assert.match(String(failed.error), /not running/);
    assert.equal(failed.text, COMPUTER_USE_AUTO_STARTED_ACTIVE_NOTE);
    assert.equal(calls.filter(([name]) => name === "start_session").length, 1);

    // Next get_app_state succeeds on the active session and delivers owed help without re-starting.
    const recovered = await run(cu.call({ action: "get_app_state", args: { app: "notepad" }, session_id: "sess-w" }));
    assert.equal(recovered.ok, true);
    assert.equal(recovered.auto_started, true);
    assert.match(String(recovered.help), /get_app_state/);
    assert.equal(calls.filter(([name]) => name === "start_session").length, 1);

    // After idle timeout expires, windows.owns(sessionKey) becomes false and get_app_state auto-starts again.
    now += 10_001;
    const afterIdle = await run(cu.call({ action: "get_app_state", args: { app: "notepad" }, session_id: "sess-w" }));
    assert.equal(afterIdle.ok, true);
    assert.equal(afterIdle.auto_started, true);
    assert.match(String(afterIdle.help), /get_app_state/);
    assert.equal(calls.filter(([name]) => name === "start_session").length, 2);
  } finally {
    await run(cu.shutdown);
  }
});

test("TestComputerUseScriptPropagatesAutoStartAndHelp", macOnly, async () => {
  const socketPath = testSocketPath("script-autostart");
  let sessionActive = false;
  let seq = 0;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      if (parsed.action?.start) {
        sessionActive = true;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "session started" } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state && !sessionActive) {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session; run `start` first" } })}\n`);
        return;
      }
      seq++;
      conn.end(
        `${JSON.stringify({
          kind: "final",
          response: { ok: true, text: `Computer Use state (ComputerUseNext Snapshot: s${seq})\n<app_state>\n0 window\n1 button Save\n</app_state>` },
        })}\n`,
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
  );
  try {
    const first = await run(
      cu.call({
        action: "script",
        session_id: "sess-script",
        args: {
          code: `
            await cua.getAppState("Notes");
            await cua.click(1);
            return "done";
          `,
        },
      }),
    );
    assert.equal(first.ok, true);
    assert.equal(first.auto_started, true);
    assert.match(String(first.help), /get_app_state/);
    assert.equal(JSON.parse(String(first.text)).result, "done");

    const second = await run(
      cu.call({
        action: "script",
        session_id: "sess-script",
        args: { code: `await cua.getAppState("Notes"); return "hot";` },
      }),
    );
    assert.equal(second.ok, true);
    assert.equal(second.auto_started, undefined);
    assert.equal(second.help, undefined);
  } finally {
    await run(cu.shutdown);
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseScriptFailureAndHoldPreserveAutoStartNoteAndOwedHelp", macOnly, async () => {
  const socketPath = testSocketPath("script-fail-hold");
  let sessionActive = false;
  let holdOnClick = false;
  const getAppStateNoHelpFlags: Array<boolean | undefined> = [];
  const helpers = new ScreenHelpers();
  const holdState: { release: ((immediate?: boolean) => void) | null } = { release: null };
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      if (parsed.action?.start) {
        sessionActive = true;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "session started" } })}\n`);
        return;
      }
      if (parsed.action?.end) {
        sessionActive = false;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state && !sessionActive) {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session; run `start` first" } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state) {
        getAppStateNoHelpFlags.push(parsed.action.get_app_state.no_help);
      }
      if (parsed.action?.click && holdOnClick) {
        holdOnClick = false;
        holdState.release = helpers.hold();
      }
      conn.end(
        `${JSON.stringify({
          kind: "final",
          response: { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>ok</app_state>" },
        })}\n`,
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
    undefined,
    helpers,
  );
  try {
    // 1) Script auto-starts then throws: surfaces auto_started + active note in valid JSON summary, and keeps help owed.
    const failedScript = await run(
      cu.call({
        action: "script",
        session_id: "sess-sf",
        args: { code: `await cua.getAppState("Notes"); throw new Error("boom");` },
      }),
    );
    assert.equal(failedScript.ok, false);
    assert.equal(failedScript.auto_started, true);
    const parsedFail = JSON.parse(String(failedScript.text));
    assert.equal(parsedFail.auto_started, true);
    assert.equal(parsedFail.note, COMPUTER_USE_AUTO_STARTED_ACTIVE_NOTE);
    const afterFail = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-sf" }));
    assert.equal(afterFail.ok, true);
    assert.equal(afterFail.auto_started, true);
    assert.match(String(afterFail.help), /get_app_state/);
    // Auto-start retry inside script AND recovery get_app_state while helpOwed is true MUST omit no_help.
    assert.deepEqual(getAppStateNoHelpFlags, [undefined, undefined]);

    // Subsequent get_app_state after help is delivered passes no_help: true for the wider budget.
    const steady = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-sf" }));
    assert.equal(steady.ok, true);
    assert.equal(steady.help, undefined);
    assert.deepEqual(getAppStateNoHelpFlags, [undefined, undefined, true]);

    // Reset session for mid-script takeover check.
    assert.equal((await run(cu.call({ action: "end", session_id: "sess-sf" }))).ok, true);
    getAppStateNoHelpFlags.length = 0;

    // 2) Script auto-starts then user takes control mid-script: returns user_took_control and preserves helpOwed.
    holdOnClick = true;
    const heldScript = await run(
      cu.call({
        action: "script",
        session_id: "sess-sf",
        args: { code: `await cua.getAppState("Notes"); await cua.click(1); return "done";` },
      }),
    );
    assert.equal(heldScript.ok, false);
    assert.equal(heldScript.error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
    holdState.release?.(true);
    holdState.release = null;

    const afterRelease = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-sf" }));
    assert.equal(afterRelease.ok, true);
    assert.equal(afterRelease.auto_started, true);
    assert.match(String(afterRelease.help), /get_app_state/);
    assert.deepEqual(getAppStateNoHelpFlags, [undefined, undefined]);
  } finally {
    holdState.release?.(true);
    await run(cu.shutdown);
    helpers.dispose();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseConcurrentNoHelpRequestPreservesLateOwedHelp", macOnly, async () => {
  const socketPath = testSocketPath("concurrent-no-help");
  let sessionActive = false;
  let clickInFlightResolve!: () => void;
  const clickInFlight = new Promise<void>((r) => (clickInFlightResolve = r));
  let releaseClick!: () => void;
  const clickGate = new Promise<void>((r) => (releaseClick = r));
  let concurrentGetArrivedResolve!: () => void;
  const concurrentGetArrived = new Promise<void>((r) => (concurrentGetArrivedResolve = r));
  let releaseConcurrentGet!: () => void;
  const concurrentGetGate = new Promise<void>((r) => (releaseConcurrentGet = r));
  const noHelpFlags: Array<boolean | undefined> = [];
  let heldConcurrent = false;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      if (parsed.action?.start) {
        sessionActive = true;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "session started" } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state && !sessionActive) {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session; run `start` first" } })}\n`);
        return;
      }
      if (parsed.action?.click) {
        clickInFlightResolve();
        void clickGate.then(() => {
          conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s2)\n<app_state>ok</app_state>" } })}\n`);
        });
        return;
      }
      if (parsed.action?.get_app_state) {
        noHelpFlags.push(parsed.action.get_app_state.no_help);
        if (parsed.action.get_app_state.no_help === true && !heldConcurrent) {
          heldConcurrent = true;
          concurrentGetArrivedResolve();
          void concurrentGetGate.then(() => {
            conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s3)\n<app_state>wide</app_state>" } })}\n`);
          });
          return;
        }
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>ok</app_state>" } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
  );
  try {
    const scriptPromise = run(
      cu.call({
        action: "script",
        session_id: "sess-race",
        args: { code: `await cua.getAppState("Notes"); await cua.click(1); throw new Error("boom");` },
      }),
    );
    await clickInFlight;
    // Concurrent get_app_state starts while helpOwed is false, so it sends no_help: true (13,000 budget).
    const concurrentPromise = run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-race" }));
    await concurrentGetArrived;
    // Let the script throw and re-add helpOwed while the concurrent no_help request is still in flight.
    releaseClick();
    const failedScript = await scriptPromise;
    assert.equal(failedScript.ok, false);
    assert.equal(failedScript.auto_started, true);
    // Complete the in-flight no_help request: it MUST NOT attach Help or consume helpOwed.
    releaseConcurrentGet();
    const concurrentRes = await concurrentPromise;
    assert.equal(concurrentRes.ok, true);
    assert.equal(concurrentRes.help, undefined);
    // The next request sees helpOwed still set, omits no_help, and receives Help safely.
    const nextRes = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-race" }));
    assert.equal(nextRes.ok, true);
    assert.equal(nextRes.auto_started, true);
    assert.match(String(nextRes.help), /get_app_state/);
    assert.deepEqual(noHelpFlags, [undefined, true, undefined]);
  } finally {
    releaseClick();
    releaseConcurrentGet();
    await run(cu.shutdown);
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseAutoStartOmitsActiveNoteWhenSessionEndedByUser", macOnly, async () => {
  const socketPath = testSocketPath("autostart-stopped");
  let sessionActive = false;
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello" || parsed.control === "user-hold") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      if (parsed.action?.start) {
        sessionActive = true;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "session started" } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state) {
        if (!sessionActive) {
          conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session; run `start` first" } })}\n`);
          return;
        }
        conn.end(
          `${JSON.stringify({
            kind: "final",
            response: { ok: false, error: "the user stopped this Computer Use session from the notch; ask the user before starting it again" },
          })}\n`,
        );
        return;
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const helperApp = join(tempDir(), "Comma Computer Use.app");
  mkdirSync(helperApp, { recursive: true });
  const cu = makeComputerUse(
    { computerUseHelperApp: helperApp, computerUseSocketPath: socketPath, computerUseRuntimePath: tempDir(), env: { HOME: tempDir() } },
    () => {},
  );
  try {
    const res = await run(cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "sess-stop" }));
    assert.equal(res.ok, false);
    assert.equal(res.auto_started, true);
    assert.equal(res.text, undefined, "stopped session must not carry a contradictory remains-active note");
  } finally {
    await run(cu.shutdown);
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseInlineImageBase64BoundedAndFallbackReadable", async () => {
  const runtimePath = tempDir();
  const c = makeConnector({ computerUseRuntimePath: runtimePath });

  // <= 512 KiB JPEG and PNG include inline_image_base64 matching stored bytes and remain readable via read_image.
  for (const [mime, bytes] of [
    ["image/jpeg", Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10])],
    ["image/png", Buffer.alloc(COMPUTER_USE_INLINE_IMAGE_MAX_BYTES, 0x5a)],
  ] as const) {
    const stored = await run(c.storeComputerUseImage({ imageData: bytes, imageContentType: mime, imageWidth: 100, imageHeight: 50 }));
    assert.equal(stored.ok, true);
    assert.equal(stored.inline_image_base64, bytes.toString("base64"));
    const onDisk = readFileSync(join(runtimePath, "screenshots", String(stored.image_path)));
    assert.deepEqual(onDisk, bytes);
    const read = await run(c.readComputerUseImage(String(stored.image_path)));
    assert.equal(read.ok, true);
    assert.equal(read.image_base64, bytes.toString("base64"));
  }

  // > 512 KiB omits inline_image_base64 and relies on read_image fallback.
  const largeBytes = Buffer.alloc(COMPUTER_USE_INLINE_IMAGE_MAX_BYTES + 1, 0x7f);
  const large = await run(c.storeComputerUseImage({ imageData: largeBytes, imageContentType: "image/jpeg", imageWidth: 1536, imageHeight: 1024 }));
  assert.equal(large.ok, true);
  assert.equal(large.inline_image_base64, undefined);
  const readLarge = await run(c.readComputerUseImage(String(large.image_path)));
  assert.equal(readLarge.ok, true);
  assert.equal(readLarge.image_base64, largeBytes.toString("base64"));
});

test("TestComputerUseScriptKeepsInlineImageBase64OutOfSummaryText", macOnly, async () => {
  const socketPath = testSocketPath("script-inline-img");
  const server: Server = createServer((conn) => {
    conn.on("error", () => {});
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk;
      const newline = buffer.indexOf("\n");
      if (newline < 0) return;
      const parsed = JSON.parse(buffer.slice(0, newline));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      conn.end(
        `${JSON.stringify({
          kind: "final",
          response: {
            ok: true,
            text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>\n0 window\n</app_state>",
            imageData: "AQID",
            imageContentType: "image/jpeg",
            imageWidth: 10,
            imageHeight: 20,
          },
        })}\n`,
      );
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  try {
    const c = computerUseConnector(socketPath);
    const result = await run(
      c.computerUse({
        action: "script",
        args: { code: `const st = await cua.getAppState("Notes"); return st;` },
      }),
    );
    assert.equal(result.ok, true);
    assert.equal(typeof result.image_path, "string");
    assert.equal(result.inline_image_base64, "AQID");
    assert.ok(!String(result.text).includes("inline_image_base64"), "inline_image_base64 must never leak into script summary text JSON");
    assert.ok(!String(result.text).includes("AQID"), "raw base64 must never leak into script summary text JSON");
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseBackgroundMousePrimitivesClickHoverScrollAndBatch", macOnly, async () => {
  for (const [action, args, expected] of [
    [
      "click",
      { snapshot_id: "s1", element_index: 5, button: "right", clicks: 2, modifiers: ["cmd", "shift"] },
      { snapshot_id: "s1", element_index: 5, button: "right", clicks: 2, modifiers: ["cmd", "shift"] },
    ],
    [
      "click",
      { snapshot_id: "s1", x: 10, y: 20, modifiers: "opt,ctrl" },
      { snapshot_id: "s1", x: 10, y: 20, modifiers: ["opt", "ctrl"] },
    ],
    ["right_click", { snapshot_id: "s1", element_index: 4 }, { snapshot_id: "s1", element_index: 4 }],
    ["double_click", { snapshot_id: "s1", x: 30, y: 40 }, { snapshot_id: "s1", x: 30, y: 40 }],
    ["hover", { snapshot_id: "s1", element_index: 3 }, { snapshot_id: "s1", element_index: 3 }],
    ["hover", { snapshot_id: "s1", x: 120, y: 240 }, { snapshot_id: "s1", x: 120, y: 240 }],
    ["mouse_move", { snapshot_id: "s1", x: 15, y: 25 }, { snapshot_id: "s1", x: 15, y: 25 }],
    ["scroll", { snapshot_id: "s1", x: 300, y: 400, direction: "left", pages: 2 }, { snapshot_id: "s1", x: 300, y: 400, direction: "left", pages: 2 }],
    [
      "actions",
      {
        snapshot_id: "s1",
        steps: [
          { op: "click", element_index: 2, button: "right", modifiers: ["cmd"] },
          { op: "double_click", x: 50, y: 60 },
          { op: "hover", x: 10, y: 20 },
          { op: "scroll", x: 300, y: 400, direction: "right", pages: 3 },
        ],
      },
      {
        snapshot_id: "s1",
        steps: [
          { op: "click", element_index: 2, button: "right", modifiers: ["cmd"] },
          { op: "click", clicks: 2, x: 50, y: 60 },
          { op: "hover", x: 10, y: 20 },
          { op: "scroll", x: 300, y: 400, direction: "right", pages: 3 },
        ],
      },
    ],
  ] as const) {
    const daemon = await fakeDaemon('{"kind":"final","response":{"ok":true,"text":"state"}}');
    const c = computerUseConnector(daemon.path);
    const res = await run(c.computerUse({ action, args }));
    assert.equal(res.ok, true, `${action} failed: ${String(res.error ?? "")}`);
    assert.deepEqual((await daemon.request).action[action], { ...expected, no_help: true });
  }

  // Invalid button, clicks, modifier, or missing snapshot_id on hover fail before hitting daemon.
  for (const [action, args, pat] of [
    ["hover", { element_index: 1 }, /snapshot_id/],
    ["click", { snapshot_id: "s1", element_index: 1, button: "side" }, /button/],
    ["click", { snapshot_id: "s1", element_index: 1, clicks: 4 }, /clicks/],
    ["click", { snapshot_id: "s1", element_index: 1, modifiers: ["bogus"] }, /invalid modifier/],
    ["actions", { snapshot_id: "s1", steps: [{ op: "click", element_index: 1, clicks: 0 }] }, /clicks/],
    ["click", { snapshot_id: "s1", element_index: 1, button: 2 }, /button/],
    ["click", { snapshot_id: "s1", element_index: 1, clicks: 1.5 }, /clicks/],
    ["click", { snapshot_id: "s1", element_index: 1, clicks: "0" }, /clicks/],
    ["scroll", { snapshot_id: "s1", element_index: 1, direction: "downward" }, /direction/],
    ["scroll", { snapshot_id: "s1", element_index: 1, direction: "down", pages: 0 }, /pages/],
    ["scroll", { snapshot_id: "s1", element_index: 1, direction: "down", pages: 21 }, /pages/],
    // One bad step fails the whole batch before any step is sent.
    [
      "actions",
      { snapshot_id: "s1", steps: [{ op: "click", element_index: 1 }, { op: "scroll", element_index: 2, direction: "sideways" }] },
      /direction/,
    ],
  ] as const) {
    const res = await run(makeConnector({}).computerUse({ action, args }));
    assert.equal(res.ok, false);
    assert.match(String(res.error), pat);
  }
});

const pipeName = "\\\\.\\pipe\\comma-pta-" + process.pid.toString(16).padStart(24, "0");
const pairing = { socketPath: pipeName, token: "0123456789abcdef".repeat(4), pid: process.pid };
const overlay = { active: true, enabled: true, mode: "picking", found: true, appName: "Notes", summary: "选中",
  bounds: { x: -40.5, y: 120, w: 30, h: 15 }, protectedTarget: false, messagesCount: 0 };

async function windowsBridge(
  respond: (socket: Socket, request: Record<string, unknown>) => void,
  after?: WindowsComputerUseDeps["after"],
  executable = "",
) {
  const runtime = tempDir("pt-");
  const dir = join(runtime, "computer-use");
  mkdirSync(dir);
  const file = join(dir, "point-to-ask-bridge.json");
  writeFileSync(file, JSON.stringify(pairing));
  const endpoint = process.platform === "win32" ? pipeName : join(runtime, "b.sock");
  const received: Record<string, unknown>[] = [];
  const server = createServer((conn) => {
    conn.on("error", () => {});
    let data = "";
    conn.setEncoding("utf8").on("data", (chunk) => {
      data += chunk;
      const lf = data.indexOf("\n");
      if (lf < 0) return;
      assert.equal(lf, data.length - 1);
      const request = JSON.parse(data);
      received.push(request);
      respond(conn, request);
    });
  });
  await new Promise<void>((resolve, reject) => server.once("error", reject).listen(endpoint, resolve));
  const driver: string[] = [];
  const helpers = new ScreenHelpers();
  const win = makeWindowsComputerUse({
    executable, home: join(runtime, "cua-driver"), cursorThemes: "", env: {}, after,
    storeImage: () => Effect.succeed({ ok: true }),
    isHeld: () => helpers.held(),
    watchHold: (listener) => helpers.watchHold(listener),
    connectPointToAsk: (path) => {
      assert.equal(path, pipeName);
      return createConnection(endpoint);
    },
  }, async () => {
    driver.push("connect");
    return {
      async callTool(name) {
        driver.push(name);
        const structured = name === "list_apps" ? { apps: [{ name: "Notes", pid: 1 }] }
          : name === "list_windows" ? { windows: [{ window_id: 42 }] }
          : name === "get_window_state" ? {
            window_bounds: { x: -400, y: 60, width: 1200, height: 900 }, screenshot_width: 600, screenshot_height: 300,
            elements: [
              { element_index: 1, element_token: "one", frame: { x: -50, y: 200, w: 40, h: 10 }, screenshot_frame: { x: 5, y: 4, w: 10, h: 10 } },
              { element_index: 2, element_token: "two" },
              { element_index: 3, element_token: "three", screenshot_frame: { x: 5, y: 4, w: 10, h: 10 } },
            ],
          } : {};
        return { structured, text: "", isError: false };
      },
      close: async () => {},
    };
  });
  const cu = makeComputerUse(
    { computerUseHelperApp: executable, computerUseSocketPath: "", computerUseRuntimePath: dir, env: {} },
    () => {}, undefined, helpers, win,
  );
  return {
    dir, file, received, driver, cu, helpers,
    call: (args: Record<string, unknown>, session_id = "owner") => run(cu.call({ action: "point-to-ask", args, session_id })),
    async close() {
      await run(cu.shutdown);
      helpers.dispose();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    },
  };
}

test("Windows Point to Ask sends seven authenticated requests without starting Cua Driver", async () => {
  const bridge = await windowsBridge((socket) => {
    const reply = Buffer.from(JSON.stringify({ ok: true, state: overlay }) + "\n");
    const split = reply.indexOf("选") + 1;
    socket.write(reply.subarray(0, split));
    socket.end(reply.subarray(split));
  });
  try {
    const ops = [
      { op: "open" }, { op: "hover", x: -10.5, y: 5 }, { op: "select" },
      { op: "select_region", x: 2, y: 3, w: 20, h: 6 }, { op: "submit", text: "why?\n为什么" },
      { op: "state" }, { op: "cancel" },
    ];
    for (const op of ops) {
      const result = await bridge.call({ ...op, token: "ignored", expectedWindowId: 123, pid: 1, coordinateSpace: "physical" });
      assert.equal(result.ok, true, String(result.error));
      assert.deepEqual(result.state, overlay);
      assert.equal(result.text, `Point to Ask (${op.op})\n  Active: yes\n  Mode: picking\n  Found: yes\n  App: Notes\n  Summary: 选中\n  Bounds: x=-40.5, y=120.0, w=30.0, h=15.0\n  Messages: 0`);
    }
    assert.deepEqual(bridge.received, ops.map((op) => ({ ...op, token: pairing.token })));
    assert.deepEqual(bridge.driver, []);
  } finally {
    await bridge.close();
  }
});

test("Windows Point to Ask availability follows the pairing without Cua Driver", async () => {
  const bridge = await windowsBridge((socket) => socket.end('{"ok":true}\n'));
  try {
    assert.equal(bridge.cu.available(), true);
    rmSync(bridge.file);
    assert.equal(bridge.cu.available(), false);
    writeFileSync(bridge.file, JSON.stringify({ ...pairing, physicalCoords: true }));
    assert.equal(bridge.cu.available(), true);
    assert.equal((await bridge.call({ op: "hover", x: 1300, y: 50 })).ok, true);
    assert.deepEqual(bridge.received, [{ op: "hover", x: 1300, y: 50, token: pairing.token }]);
    rmSync(bridge.dir, { recursive: true });
    assert.equal(bridge.cu.available(), false);
    const target = tempDir("pta-target-");
    writeFileSync(join(target, "point-to-ask-bridge.json"), JSON.stringify(pairing));
    symlinkSync(target, bridge.dir, process.platform === "win32" ? "junction" : "dir");
    assert.equal(bridge.cu.available(), false);
    assert.match(String((await bridge.call({ op: "open" })).error), /regular file/);
    assert.equal(bridge.received.length, 1);
    assert.deepEqual(bridge.driver, []);
  } finally {
    await bridge.close();
  }
});

test("Windows Point to Ask rejects invalid pairing and invalid actions before connecting", async () => {
  const bridge = await windowsBridge((socket) => socket.end('{"ok":true}\n'));
  const check = async (pattern: RegExp) => assert.match(String((await bridge.call({ op: "open" })).error), pattern);
  try {
    rmSync(bridge.file);
    await check(/not found/);
    mkdirSync(bridge.file);
    await check(/regular file/);
    rmSync(bridge.file, { recursive: true });
    if (process.platform !== "win32") {
      const link = bridge.file + ".target";
      writeFileSync(link, JSON.stringify(pairing));
      symlinkSync(link, bridge.file);
      await check(/regular file/);
      rmSync(bridge.file);
    }
    for (const raw of ["{", "null", JSON.stringify({ ...pairing, token: "z".repeat(64) }),
      ...[null, 1, "true"].map((physicalCoords) => JSON.stringify({ ...pairing, physicalCoords })),
      JSON.stringify({ ...pairing, token: "a".repeat(63) }), ...["", "\\\\remote\\pipe\\comma-pta-" + "1".repeat(24),
        pipeName + "\\x", pipeName + "\n", pipeName.slice(0, -1), pipeName.replace("pta", "qcc")].map((socketPath) => JSON.stringify({ ...pairing, socketPath }))]) {
      writeFileSync(bridge.file, raw);
      await check(/malformed/);
    }
    for (const pid of [0, -1, 0.5, "1", 2147483648]) {
      writeFileSync(bridge.file, JSON.stringify({ ...pairing, pid }));
      await check(/invalid pid/);
    }
    writeFileSync(bridge.file, JSON.stringify({ ...pairing, pid: 2147483647 }));
    await check(/not running/);
    writeFileSync(bridge.file, JSON.stringify(pairing));
    for (const [args, pattern] of [
      [{ op: "other" }, /one of/], [{ op: "hover", x: 3 }, /both/],
      [{ op: "select", element_index: 1 }, /snapshot_id/], [{ op: "submit", text: "  " }, /text/],
      [{ op: "select_region", x: 1, y: 1, w: 1, h: -1 }, /positive/],
      [{ op: "select", snapshot_id: "gone", element_index: 1 }, /no longer known/],
      [{ op: "submit", text: "问".repeat(22000) }, /maximum line length/],
    ] as const) assert.match(String((await bridge.call(args)).error), pattern);
    assert.deepEqual(bridge.received, []);
    assert.deepEqual(bridge.driver, []);
  } finally {
    await bridge.close();
  }
});

test("Windows Point to Ask uses the owning snapshot for screen coordinates and window identity", async () => {
  const bridge = await windowsBridge((socket) => socket.end('{"ok":true}\n'), undefined, "cua-driver.exe");
  try {
    const read = await run(bridge.cu.call({ action: "get_app_state", args: { app: "Notes" }, session_id: "owner" }));
    assert.equal(read.ok, true, String(read.error));
    const calls = [...bridge.driver];
    assert.match(String((await bridge.call({ op: "select", snapshot_id: "w1" }, "other")).error), /another session/);
    assert.match(String((await bridge.call({ op: "hover", snapshot_id: "w1", element_index: 2 })).error), /no usable frame/);
    assert.match(String((await bridge.call({ op: "select", snapshot_id: "w1", element_index: 8 })).error), /not in that snapshot/);
    assert.match(String((await bridge.call({ op: "select", snapshot_id: "w1", x: 1e308, y: 1e308 })).error), /finite screen coordinates/);
    // Older desktops assume DIP. Never send them a UIA center or a screenshot point as DIP.
    for (const config of [pairing, { ...pairing, physicalCoords: false }]) {
      writeFileSync(bridge.file, JSON.stringify(config));
      for (const args of [{ element_index: 1 }, { x: 5, y: 6 }]) {
        assert.match(String((await bridge.call({ op: "select", snapshot_id: "w1", ...args })).error), /Update Comma Desktop/);
      }
    }
    assert.deepEqual(bridge.received, []);
    assert.equal((await bridge.call({ op: "select", snapshot_id: "w1" })).ok, true);
    writeFileSync(bridge.file, JSON.stringify({ ...pairing, physicalCoords: true }));
    for (const args of [
      { op: "hover", element_index: 1, x: 2, y: 2 }, { op: "select", element_index: 3 },
      { op: "select", x: 5, y: 6 }, { op: "select" }, { op: "select-region", x: 5, y: 6, w: 9, h: 0.1 },
    ]) assert.equal((await bridge.call({ ...args, snapshot_id: "w1" })).ok, true);
    const current = { token: pairing.token, expectedWindowId: 42, op: "select" };
    const expected = { token: pairing.token, expectedWindowId: 42, coordinateSpace: "physical" };
    assert.deepEqual(bridge.received, [
      current,
      { ...expected, op: "hover", x: -30, y: 205 }, { ...expected, op: "select", x: -380, y: 87 },
      { ...expected, op: "select", x: -390, y: 78 }, current,
      { ...expected, op: "select_region", x: -390, y: 78, w: 18, h: 1 },
    ]);
    assert.deepEqual(bridge.driver, calls);
  } finally {
    await bridge.close();
  }
});

test("Windows Point to Ask handles further socket errors after the request fails", async () => {
  const dir = tempDir("pt-");
  writeFileSync(join(dir, "point-to-ask-bridge.json"), JSON.stringify(pairing));
  const socket = new Socket();
  const result = sendPointToAsk(dir, { op: "state" }, new AbortController().signal, undefined, () => socket);
  socket.emit("error", new Error("connect"));
  assert.equal(socket.destroyed, true);
  socket.emit("error", new Error("close"));
  await assert.rejects(result, /Failed to connect to Point to Ask bridge/);
});

test("Windows Point to Ask bounds each reply in bytes and reports desktop errors", async () => {
  const exact = '{"ok":true}'.padEnd(256 * 1024);
  const replies = [
    exact, exact + " ", "{", '{"ok":"true"}', '{"ok":true,"state":{}}',
    JSON.stringify({ ok: false, error: "target_changed", message: "Window changed.", state: overlay }),
    '{"ok":false,"error":"timeout_in_flight"}',
  ];
  const bridge = await windowsBridge((socket) => socket.end(replies.shift() + "\n"));
  try {
    const state = () => bridge.call({ op: "state" });
    assert.equal((await state()).ok, true);
    assert.match(String((await state()).error), /maximum line length/);
    for (let i = 0; i < 3; i++) assert.match(String((await state()).error), /decode/);
    assert.deepEqual(await state(), { ok: false, error: "target_changed: Window changed.", state: overlay, interrupted: false });
    assert.equal((await bridge.call({ op: "submit", text: "ask" })).error,
      "submit timed out after sending; check Point-to-Ask state before retrying");
  } finally {
    await bridge.close();
  }
});

test("Windows Point to Ask stops once on timeout and on user takeover even after resume", async () => {
  let expire: (() => void) | undefined;
  const bridge = await windowsBridge((_socket, req) => {
    if (req.op === "open") {
      const release = bridge.helpers.hold();
      release();
    } else expire!();
  }, (ms, fire) => {
    assert.equal(ms, 15_000);
    expire = fire;
    return () => { expire = undefined; };
  });
  try {
    assert.equal((await bridge.call({ op: "state" })).error, "Timed out waiting for Point to Ask bridge response.");
    assert.equal((await bridge.call({ op: "submit", text: "ask" })).error, "submit timed out after sending; check Point-to-Ask state before retrying");
    assert.equal((await bridge.call({ op: "open" })).error_code, COMPUTER_USE_USER_TOOK_CONTROL_CODE);
    assert.deepEqual(bridge.received.map((r) => r.op), ["state", "submit", "open"]);
    assert.equal(expire, undefined);
  } finally {
    await bridge.close();
  }
});

test("TestComputerUseWindowsRefusesMousePrimitivesItCannotCarryOut", async () => {
  const calls: string[] = [];
  const connection: DriverConnection = {
    async callTool(name) {
      calls.push(name);
      if (name === "list_apps") return { structured: { apps: [{ name: "Notepad", pid: 1140, running: true }] }, text: "", isError: false };
      if (name === "list_windows") {
        return { structured: { windows: [{ pid: 1140, title: "Untitled - Notepad", window_id: 42, is_on_screen: true, z_index: 1 }] }, text: "", isError: false };
      }
      if (name === "get_window_state") {
        return {
          structured: { app_name: "notepad.exe", window_title: "Untitled - Notepad", capture_id: "cap_1", screenshot_width: 800, screenshot_height: 600, tree_markdown: "", elements: [] },
          text: "",
          isError: false,
        };
      }
      return { structured: {}, text: "", isError: false };
    },
    close: async () => {},
  };
  const runtimePath = tempDir();
  const helpers = new ScreenHelpers();
  const win = makeWindowsComputerUse(
    {
      executable: "cua-driver.exe",
      home: join(runtimePath, "cua-driver"),
      cursorThemes: join(runtimePath, "themes"),
      env: {},
      storeImage: () => Effect.succeed({ ok: true }),
      isHeld: () => helpers.held(),
      watchHold: (listener) => helpers.watchHold(listener),
    },
    async () => connection,
  );
  const cu = makeComputerUse(
    { computerUseHelperApp: "cua-driver.exe", computerUseSocketPath: "", computerUseRuntimePath: runtimePath, env: {} },
    () => {},
    undefined,
    helpers,
    win,
  );
  try {
    const state = await run(cu.call({ action: "get_app_state", args: { app: "notepad" }, session_id: "s" }));
    assert.equal(state.ok, true);
    assert.doesNotMatch(String(state.help), /- hover:|args\.button|args\.x and args\.y, args\.direction/);
    const sent = calls.length;
    for (const [action, args, pattern] of [
      ["hover", { snapshot_id: "x", x: 1, y: 2 }, /hover is not supported on Windows/],
      ["press_global_key", { key: "option+command+space" }, /press_global_key is not supported on Windows/],
      ["actions", { snapshot_id: "w1", steps: [{ op: "click", x: 1, y: 2 }, { op: "point-to-ask" }] }, /steps\[1\]: unsupported op "point_to_ask"/],
      ["right_click", { snapshot_id: "x", element_index: 1 }, /right_click is not supported on Windows/],
      ["double_click", { snapshot_id: "x", x: 1, y: 2 }, /double_click is not supported on Windows/],
      ["click", { snapshot_id: "x", element_index: 1, button: "right" }, /only left clicks/],
      ["click", { snapshot_id: "x", element_index: 1, clicks: 2 }, /double and triple clicks/],
      ["click", { snapshot_id: "x", x: 1, y: 2, modifiers: ["cmd"] }, /modifiers/],
      ["scroll", { snapshot_id: "x", x: 1, y: 2, direction: "down" }, /scroll needs element_index on Windows/],
      ["scroll", { snapshot_id: "x", element_index: 1, direction: "down", pages: 50 }, /pages/],
      [
        "actions",
        { snapshot_id: "x", steps: [{ op: "click", x: 1, y: 2 }, { op: "hover", x: 3, y: 4 }] },
        /steps\[1\]: hover is not supported on Windows/,
      ],
    ] as const) {
      const result = await run(cu.call({ action, args, session_id: "s" }));
      assert.equal(result.ok, false, action);
      assert.match(String(result.error), pattern);
    }
    // Nothing reached the driver: not even the first, valid step of the refused batch.
    assert.deepEqual(calls.slice(sent), []);
  } finally {
    await run(cu.shutdown);
    helpers.dispose();
  }
});

test("TestComputerUseScriptSendsNoActionWithAWrongMouseOption", macOnly, async () => {
  const socketPath = join("/tmp", `cu-${process.pid}-${++daemonSeq}.sock`);
  let connections = 0;
  const server = createServer((conn) => {
    connections++;
    conn.destroy();
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const c = computerUseConnector(socketPath);
  try {
    const result = await run(
      c.computerUse({
        action: "script",
        args: {
          code: `
            const errors = [];
            for (const call of [
              () => cua.click(5, { snapshotId: "s1", clicks: "0" }),
              () => cua.click(5, { snapshotId: "s1", button: 2 }),
              () => cua.click(5, { snapshotId: "s1", modifiers: 42 }),
              () => cua.scroll(5, "down", "21", { snapshotId: "s1" }),
              () => cua.scroll(5, "down", 0, { snapshotId: "s1" }),
            ]) {
              try { await call(); errors.push("sent"); } catch (error) { errors.push(String(error.message ?? error)); }
            }
            return errors;
          `,
        },
      }),
    );
    assert.equal(result.ok, true, String(result.error ?? ""));
    const errors = JSON.parse(String(result.text)).result as string[];
    assert.equal(errors.length, 5);
    for (const [error, pattern] of errors.map((e, i) => [e, [/clicks/, /button/, /modifiers/, /pages/, /pages/][i]] as const)) {
      assert.match(error, pattern);
    }
    // Nothing reached the daemon.
    assert.equal(connections, 0);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUsePhysicalScreenHelpReflectsForegroundRule", () => {
  const physical = computerUseBackgroundHelp("macos", true);
  const background = computerUseBackgroundHelp("macos", false);
  const windowsHelp = computerUseBackgroundHelp("windows", true);
  assert.match(physical, /Physical-screen mode \(virtual_desktop: false\)/);
  assert.match(physical, /bring the target app to the foreground/);
  assert.doesNotMatch(physical, /NEVER bring an app to the foreground/);
  assert.ok(physical.length <= 1650, `expected compact physical help <= 1650 chars, got ${physical.length}`);
  assert.ok(physical.length < background.length / 2);
  for (const required of [
    "get_app_state",
    'action="actions"',
    'action="script"',
    "element_index",
    "stale",
    "user_took_control",
    "no snapshot_id, no snapshot returned",
  ]) {
    assert.ok(physical.includes(required), `compact physical help missing ${required}`);
  }
  assert.match(background, /NEVER bring an app to the foreground/);
  assert.equal(computerUseHelp("background", true), physical);
  assert.equal(computerUseHelp("background", false), background);
  assert.match(windowsHelp, /Never activate or bring an already-running app to the foreground/);
});

test("TestComputerUseStartWithVirtualDesktopFalseReturnsPhysicalScreenHelp", macOnly, async () => {
  const socketPath = testSocketPath("start-physical-help");
  const server = createServer((conn) => {
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk.toString("utf8");
      const nl = buffer.indexOf("\n");
      if (nl < 0) return;
      const parsed = JSON.parse(buffer.slice(0, nl));
      const response =
        parsed.control === "hello"
          ? { ok: true, message: COMPUTER_USE_HELLO_MESSAGE }
          : { ok: true, message: "started" };
      conn.end(`${JSON.stringify({ kind: "final", response })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const c = computerUseConnector(socketPath);
  try {
    const physicalStart = await run(c.computerUse({ action: "start", args: { apps: ["Arc"], virtual_desktop: false } }));
    assert.equal(physicalStart.ok, true);
    assert.match(String(physicalStart.help), /Physical-screen mode \(virtual_desktop: false\)/);
    assert.doesNotMatch(String(physicalStart.help), /NEVER bring an app to the foreground/);

    const defaultStart = await run(c.computerUse({ action: "start", args: { apps: ["Arc"] } }));
    assert.equal(defaultStart.ok, true);
    assert.match(String(defaultStart.help), /NEVER bring an app to the foreground/);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseOwedHelpPreservesStartedPhysicalModeAcrossScriptRetry", macOnly, async () => {
  const socketPath = testSocketPath("owed-help-cross-mode");
  let active = false;
  let stateCalls = 0;
  const server = createServer((conn) => {
    let buffer = "";
    conn.on("data", (chunk) => {
      buffer += chunk.toString("utf8");
      const nl = buffer.indexOf("\n");
      if (nl < 0) return;
      const parsed = JSON.parse(buffer.slice(0, nl));
      if (parsed.control === "hello") {
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } })}\n`);
        return;
      }
      if (parsed.action?.start) {
        active = true;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true, message: "started" } })}\n`);
        return;
      }
      if (parsed.action?.end) {
        active = false;
        stateCalls = 0;
        conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
        return;
      }
      if (parsed.action?.get_app_state) {
        if (!active) {
          conn.end(`${JSON.stringify({ kind: "final", response: { ok: false, error: "no active session" } })}\n`);
          return;
        }
        stateCalls++;
        const response =
          stateCalls === 1
            ? { ok: false, error: "windowNotFound" }
            : { ok: true, text: "Computer Use state (ComputerUseNext Snapshot: s1)\n<app_state>\n0 window\n</app_state>" };
        conn.end(`${JSON.stringify({ kind: "final", response })}\n`);
        return;
      }
      conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const c = computerUseConnector(socketPath);
  try {
    // Forward: physical auto-start fails first read -> retry via script without virtual_desktop still returns physical help.
    const failedPhysical = await run(c.computerUse({ action: "get_app_state", args: { app: "Arc", virtual_desktop: false }, session_id: "s-phys" }));
    assert.equal(failedPhysical.ok, false);
    assert.equal(failedPhysical.auto_started, true);
    const scriptPhysical = await run(c.computerUse({ action: "script", args: { code: `await cua.getAppState("Arc"); return 1;` }, session_id: "s-phys" }));
    assert.equal(scriptPhysical.ok, true);
    assert.equal(scriptPhysical.auto_started, true);
    assert.match(String(scriptPhysical.help), /Physical-screen mode \(virtual_desktop: false\)/);
    assert.doesNotMatch(String(scriptPhysical.help), /NEVER bring an app to the foreground/);
    await run(c.computerUse({ action: "end", session_id: "s-phys" }));

    // Reverse: background auto-start fails first read -> retry via script with virtual_desktop: false still returns background help.
    const failedBg = await run(c.computerUse({ action: "get_app_state", args: { app: "Arc" }, session_id: "s-bg" }));
    assert.equal(failedBg.ok, false);
    assert.equal(failedBg.auto_started, true);
    const scriptBg = await run(c.computerUse({ action: "script", args: { code: `await cua.getAppState("Arc"); return 1;`, virtual_desktop: false }, session_id: "s-bg" }));
    assert.equal(scriptBg.ok, true);
    assert.equal(scriptBg.auto_started, true);
    assert.match(String(scriptBg.help), /NEVER bring an app to the foreground/);
    assert.doesNotMatch(String(scriptBg.help), /Physical-screen mode \(virtual_desktop: false\)/);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});

test("TestComputerUseRejectsCommaSelfTargetAcrossDirectAndScript", macOnly, async () => {
  const socketPath = testSocketPath("self-target");
  let daemonHits = 0;
  const server = createServer((conn) => {
    daemonHits++;
    conn.end(`${JSON.stringify({ kind: "final", response: { ok: true } })}\n`);
  });
  await new Promise<void>((resolve) => server.listen(socketPath, () => resolve()));
  const c = computerUseConnector(socketPath);
  try {
    const direct = await run(
      c.computerUse({ action: "get_app_state", args: { app: "Comma Staging" }, session_id: "s-self" }),
    );
    assert.equal(direct.ok, false);
    assert.match(String(direct.error), /computer_use_self_target/);

    const script = await run(
      c.computerUse({
        action: "script",
        args: { code: `await cua.getAppState("Comma Staging"); return 1;` },
        session_id: "s-self",
      }),
    );
    assert.equal(script.ok, false);
    assert.match(String(script.error), /computer_use_self_target/);
    assert.equal(daemonHits, 0);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(socketPath, { force: true });
  }
});
