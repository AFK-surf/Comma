import assert from "node:assert/strict";
import { EventEmitter, on, once } from "node:events";
import { readFileSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test, type TestContext } from "node:test";
import { Effect } from "effect";
import { testClock } from "../../src/connector/clock.ts";
import { COMPUTER_USE_HELLO_MESSAGE } from "../../src/connector/computer-use.ts";
import { makeConnector, SCOPE_LOCAL_FILE_READ } from "../../src/connector/connector.ts";
import { makeLiveControl } from "../../src/connector/live-control.ts";
import { tempDir } from "./support/temp.ts";

type Message = Record<string, unknown>;
const ack = { ok: true, type: "ack" };
const click = {
  action_id: "a1", expected_frame_seq: 2, expected_geom_gen: 3, anchor_window_id: 4,
  action: { type: "click", x: 12, y: 34 },
};
const unknown = {
  ok: true, type: "act_receipt", action_id: "a1", outcome: "unknown", reason: "transport_error",
  snapped_ax: null, cursor_pt: null, post_action_ts_ms: null, elapsed_ms: 0,
};
const line = (value: Message) => JSON.stringify(value) + "\n";
const unix = { skip: process.platform === "win32" };

async function daemon(t: TestContext) {
  const socketPath = join(tempDir("lc-"), "s");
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
      const message = JSON.parse(raw);
      seen.push(message);
      events.emit("request", { socket, message });
    });
  });
  server.listen(socketPath);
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
  return { socketPath, seen, next };
}

async function fixture(t: TestContext) {
  const host = await daemon(t);
  const clock = testClock();
  const agents: string[] = [];
  let held = false;
  let notify: ((held: boolean) => void) | undefined;
  const deps = {
    macOS: true, socketPath: host.socketPath, authToken: () => "test-token", ensureDaemon: Effect.void,
    desktopControl: {
      held: () => held,
      watchHold(listener: (value: boolean) => void) {
        notify = listener;
        return () => { notify = undefined; };
      },
      touchAgent(id: string) { agents.push(id); },
      endAgent(id: string) { agents.push("end:" + id); },
    },
  };
  const live = makeLiveControl(deps);
  t.after(live.closeAll);
  const call = (op: string, fields: Message = {}) => Effect.runPromise(clock.provide(live.call({ session_id: "s1", op, ...fields })));
  async function open(fields?: Message) {
    const opening = call("open", fields);
    const req = await host.next();
    req.socket.write(line(ack));
    assert.deepEqual(await opening, ack);
    return req;
  }
  return {
    ...host, deps, live, agents, call, open,
    advance: (ms: number) => Effect.runPromise(clock.advance(ms)),
    hold(watch = true) { held = true; if (watch) notify?.(true); },
  };
}

test("Station exchanges the shared v1 envelopes with the daemon", unix, async (t) => {
  const { rpc, daemon: wire } = JSON.parse(readFileSync(new URL("../fixtures/live-control-v1.json", import.meta.url), "utf8"));
  const f = await fixture(t);
  for (const [op, request, reply] of [
    ["open", wire.open, wire.ack],
    ["frame_req", wire.frame_req, wire.frame],
    ["act", wire.act, wire.act_receipt],
    ["heartbeat", wire.heartbeat, wire.heartbeat_ack],
    ["frame_req", { ...wire.frame_req, id: wire.error.id }, wire.error],
  ] as const) {
    const pending = f.call(op, rpc[op]);
    const { socket, message } = await f.next();
    assert.deepEqual(message, request);
    socket.write(line(reply));
    assert.deepEqual(await pending, reply);
  }
  assert.deepEqual(await f.call("close", rpc.close), rpc.ack);
  assert.deepEqual((await f.next()).message, wire.stop);
});

test("a daemon startup defect releases the socket for another open", unix, async (t) => {
  const f = await fixture(t);
  const broken = makeLiveControl({ ...f.deps, ensureDaemon: Effect.die("startup defect") });
  const result = await Effect.runPromiseExit(broken.call({ op: "open", session_id: "s2" }));
  assert.equal(result._tag, "Failure");
  const opening = f.call("open");
  const { socket } = await Promise.race([
    f.next(),
    opening.then((reply) => assert.fail(JSON.stringify(reply))),
  ]);
  socket.write(line(ack));
  assert.deepEqual(await opening, ack);
});

test("live control keeps one socket and matches split, joined and out-of-order replies by id", unix, async (t) => {
  const f = await fixture(t);
  const { socket, message } = await f.open();
  assert.deepEqual(message, {
    control: "live.control", session_id: "s1", auth_token: "test-token",
    options: { max_width: 1280, crop: "active_window", watchdog_ms: 5000 },
  });
  const zoom_rect = { x: 1, y: 2, width: 20, height: 10 };
  const fields = { max_width: 900, crop: "display", zoom_rect, min_frame_seq: 1, min_capture_ts_ms: 50 };
  const frame = f.call("frame_req", fields);
  const { message: read } = await f.next();
  assert.deepEqual(read, { id: read.id, op: "frame_req", ...fields });
  const heartbeat = f.call("heartbeat");
  const { message: beat } = await f.next();
  assert.deepEqual(beat, { id: beat.id, op: "heartbeat" });
  const image = { id: read.id, type: "frame", ok: true, frame_seq: 2, jpeg_base64: "YWJj", crop_origin_pt: { x: 1, y: 2 } };
  const joined = line({ ...ack, id: beat.id }) + line(image).slice(0, 10);
  socket.write(joined);
  assert.deepEqual(await heartbeat, { ...ack, id: beat.id });
  socket.write(line(image).slice(10));
  assert.deepEqual(await frame, image);
  const action = f.call("act", click);
  const { message: act } = await f.next();
  assert.deepEqual(act, { id: act.id, op: "act", ...click });
  assert.deepEqual(f.agents, ["s1"]);
  const posted = { ...unknown, id: act.id, outcome: "posted", reason: null, cursor_pt: { x: 12, y: 34 }, post_action_ts_ms: 52, elapsed_ms: 2 };
  socket.write(line(posted));
  assert.deepEqual(await action, posted);
  const closed = once(socket, "close");
  assert.deepEqual(await f.call("close"), ack);
  await closed;
  assert.equal(f.seen.at(-1)?.op, "stop");
  assert.deepEqual(f.agents, ["s1", "end:s1"]);
  assert.deepEqual(await f.call("close"), ack);
  assert.equal((await f.call("heartbeat")).code, "lease_lost");
});

test("an action can request a bounded delay and receive its next frame without a second RPC", unix, async (t) => {
  const f = await fixture(t);
  const { socket } = await f.open();
  for (const delay of [-1, 1.5, Number.MAX_SAFE_INTEGER + 1, "5", null]) {
    const reply = await f.call("act", { ...click, return_frame_after_ms: delay });
    assert.equal(reply.code, "invalid_params");
  }
  for (const [delay, expected] of [[0, 0], [75, 75], [301, 300]]) {
    const action_id = `a-${delay}`;
    const pending = f.call("act", { ...click, action_id, return_frame_after_ms: delay });
    const { message } = await f.next();
    assert.deepEqual(message, { id: message.id, op: "act", ...click, action_id, return_frame_after_ms: expected });
    const next_frame = { frame_seq: 3, capture_ts_ms: 60, jpeg_base64: "YWJj", crop_origin_pt: { x: 1, y: 2 } };
    const posted = { ...unknown, id: message.id, action_id, outcome: "posted", reason: null, post_action_ts_ms: 51, elapsed_ms: 9, next_frame };
    socket.write(line(posted));
    assert.deepEqual(await pending, posted);
  }
  assert.deepEqual(f.seen.map((m) => m.op ?? m.control), ["live.control", "act", "act", "act"]);
});

test("live control refuses another owner during startup and isolates workspaces on a shared socket", unix, async (t) => {
  const f = await fixture(t);
  const opening = f.call("open", { max_width: 4000, crop: "display", watchdog_ms: 2500 });
  const { socket, message } = await f.next();
  assert.deepEqual(message.options, { max_width: 1920, crop: "display", watchdog_ms: 2500 });
  assert.equal((await f.call("open", { session_id: "s2" })).code, "lease_lost");
  const other = makeLiveControl(f.deps);
  t.after(other.closeAll);
  assert.equal((await Effect.runPromise(other.call({ op: "open", session_id: "s1" }))).code, "lease_lost");
  socket.write(line(ack));
  assert.deepEqual(await opening, ack);
  assert.equal((await f.call("open", { session_id: "s2" })).code, "lease_lost");
  await f.call("close", { session_id: "s2" });
  const frame = f.call("frame_req", { max_width: 1, zoom_rect: null });
  const { message: req } = await f.next();
  assert.deepEqual(req, { id: req.id, op: "frame_req", max_width: 320, zoom_rect: null });
  const error = { id: req.id, ok: false, type: "error", code: "stale_frame" };
  socket.write(line(error));
  assert.deepEqual(await frame, error);
});

test("daemon can refuse the physical screen lease and the next open can acquire it", unix, async (t) => {
  const f = await fixture(t);
  const opening = f.call("open");
  const { socket } = await f.next();
  const error = { ok: false, type: "error", code: "lease_lost", message: "screen busy" };
  socket.write(line(error));
  assert.deepEqual(await opening, error);
  await f.open();
});

for (const op of ["frame_req", "act"]) {
  test(`user takeover before ${op} closes the socket without forwarding`, unix, async (t) => {
    const f = await fixture(t);
    const { socket } = await f.open();
    const closed = once(socket, "close");
    f.hold(false);
    const reply = await f.call(op, op === "act" ? click : {});
    if (op === "act") assert.deepEqual(reply, { ...unknown, outcome: "rejected", reason: "user_takeover" });
    else assert.equal(reply.code, "user_takeover");
    await closed;
    assert.equal((await f.call("open")).code, "user_takeover");
    assert.equal(f.seen.length, 1);
    assert.deepEqual(f.agents, []);
  });
}

test("the frame deadline closes the lease after five seconds", unix, async (t) => {
  const f = await fixture(t);
  const { socket } = await f.open();
  const closed = once(socket, "close");
  const frame = f.call("frame_req");
  await f.next();
  await f.advance(5000);
  assert.equal((await frame).code, "transport_error");
  await closed;
  assert.equal((await f.call("heartbeat")).code, "lease_lost");
});

for (const failure of ["disconnect", "timeout", "malformed", "wrong action id", "oversize", "closeAll", "takeover"]) {
  test(`in-flight actions become unknown on ${failure} and never repeat`, unix, async (t) => {
    const f = await fixture(t);
    const { socket } = await f.open();
    const closed = once(socket, "close");
    const first = f.call("act", click);
    const { message } = await f.next();
    const second = f.call("act", { ...click, action_id: "a2" });
    await f.next();
    switch (failure) {
      case "disconnect": socket.destroy(); break;
      case "timeout": await f.advance(8000); break;
      case "malformed": socket.write("{bad json\n"); break;
      case "wrong action id": socket.write(line({ ...unknown, id: message.id, action_id: "a2", outcome: "posted" })); break;
      case "oversize": socket.write(" ".repeat(8 * 1024 * 1024 + 1)); break;
      case "closeAll": f.live.closeAll(); break;
      case "takeover": f.hold(); break;
    }
    const expected = { ...unknown, elapsed_ms: failure === "timeout" ? 8000 : 0 };
    assert.deepEqual(await first, expected);
    assert.deepEqual(await second, { ...expected, action_id: "a2" });
    await closed;
    assert.equal(f.seen.length, 3);
    assert.equal((await f.call("heartbeat")).code, failure === "takeover" ? "user_takeover" : "lease_lost");
  });
}

test("live control rejects invalid requests and unsupported hosts before daemon startup", async () => {
  const deps = { socketPath: "", ensureDaemon: Effect.die("unexpected startup"), authToken: () => "", macOS: true };
  const live = makeLiveControl(deps);
  for (const fields of [
    { op: "invalid" }, { session_id: " " }, { max_width: "1200" }, { crop: "window" }, { watchdog_ms: 0 },
    { op: "act", action: click.action }, { op: "act", action_id: "a1", action: { type: " " } },
  ]) {
    const reply = await Effect.runPromise(live.call({ session_id: "s1", op: "open", ...fields }));
    assert.equal(reply.code, "invalid_params");
  }
  const unsupported = makeLiveControl({ ...deps, macOS: false });
  assert.equal((await Effect.runPromise(unsupported.call({ op: "open", session_id: "s1" }))).code, "unsupported_platform");
});

test("the connector shares daemon authentication and drops live control on replacement and scope downgrade", { skip: process.platform !== "darwin" }, async (t) => {
  const host = await daemon(t);
  const c = makeConnector({ root: tempDir(), computerUseSocketPath: host.socketPath, computerUseHelperApp: tempDir(), computerUseRuntimePath: tempDir() });
  t.after(() => Effect.runPromise(c.close()));
  assert.equal(c.metadata().capabilities?.live_control_tool, true);
  let session = c.claimConnection(() => Effect.void);
  for (const end of ["replace", "restrict"]) {
    const opening = Effect.runPromise(c.dispatchSession(session, end, "live_control", { op: "open", session_id: "s1" }));
    const hello = await host.next();
    assert.equal(hello.message.control, "hello");
    hello.socket.end(line({ kind: "final", response: { ok: true, message: COMPUTER_USE_HELLO_MESSAGE } }));
    const { socket, message } = await host.next();
    assert.ok(message.auth_token && message.auth_token === hello.message.auth_token);
    socket.write(line(ack));
    assert.deepEqual(await opening, ack);
    const closed = once(socket, "close");
    if (end === "replace") session = c.claimConnection(() => Effect.void);
    else await Effect.runPromise(c.setCurrentScope(SCOPE_LOCAL_FILE_READ));
    await closed;
  }
  assert.equal(c.metadata().capabilities?.live_control_tool, false);
  session.close();
});
