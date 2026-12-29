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
  const closing = f.call("close", rpc.close);
  const stopReq = await f.next();
  assert.deepEqual(stopReq.message, wire.stop);
  stopReq.socket.write(line(wire.stop_ack));
  assert.deepEqual(await closing, rpc.ack);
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
  const closing = f.call("close");
  const stopReq = await f.next();
  assert.equal(stopReq.message.op, "stop");
  stopReq.socket.write(line({ ...ack, id: stopReq.message.id }));
  assert.deepEqual(await closing, ack);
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
    { ax_mode: "" }, { ax_mode: "full" }, { ax_mode: 1 }, { ax_mode: null },
    { op: "frame_req", ax_base_seq: -1 }, { op: "frame_req", ax_base_seq: 1.5 }, { op: "frame_req", ax_base_seq: "1" },
    { op: "act", action_id: "a1", action: click.action, ax_base_seq: -1 }, { op: "act", action_id: "a1", action: click.action, ax_base_seq: null },
    { op: "act", action: click.action }, { op: "act", action_id: "a1", action: { type: " " } },
  ]) {
    const reply = await Effect.runPromise(live.call({ session_id: "s1", op: "open", ...fields }));
    assert.equal(reply.code, "invalid_params");
  }
  const unsupported = makeLiveControl({ ...deps, macOS: false });
  assert.equal((await Effect.runPromise(unsupported.call({ op: "open", session_id: "s1" }))).code, "unsupported_platform");
});

test("live control validates and forwards ax_mode on open and ax_base_seq on frame_req and act", unix, async (t) => {
  for (const ax_mode of ["off", "snapshot", "delta"] as const) {
    const f = await fixture(t);
    const opening = f.call("open", { ax_mode });
    const { socket, message } = await f.next();
    assert.deepEqual(message.options, { max_width: 1280, crop: "active_window", watchdog_ms: 5000, ax_mode });
    const openAck = {
      ok: true, type: "ack", session_id: "s1", watchdog_ms: 5000, ax_mode,
      device_context: { frontmost_app: "Example", running_apps: ["Example", "Notes"], display_count: 1 },
    };
    socket.write(line(openAck));
    assert.deepEqual(await opening, openAck);

    for (const bad of [-1, 1.5, Number.MAX_SAFE_INTEGER + 1, "2", null, true]) {
      assert.equal((await f.call("frame_req", { ax_base_seq: bad })).code, "invalid_params");
      assert.equal((await f.call("act", { ...click, ax_base_seq: bad })).code, "invalid_params");
    }

    const frame = f.call("frame_req", { ax_base_seq: 0 });
    const { message: fReq } = await f.next();
    assert.deepEqual(fReq, { id: fReq.id, op: "frame_req", ax_base_seq: 0 });
    const axFull = { v: 1, mode: "full", base_seq: null, upsert: [{ id: 1, role: "button", rect_pt: { x: 10, y: 20, width: 80, height: 24 }, enabled: true, focused: false, label: "Save" }], remove: [], truncated: false };
    const fReply = { id: fReq.id, ok: true, type: "frame", frame_seq: 1, jpeg_base64: "YWJj", ax: axFull };
    socket.write(line(fReply));
    assert.deepEqual(await frame, fReply);

    const action = f.call("act", { ...click, return_frame_after_ms: 80, ax_base_seq: 1 });
    const { message: aReq } = await f.next();
    assert.deepEqual(aReq, { id: aReq.id, op: "act", ...click, return_frame_after_ms: 80, ax_base_seq: 1 });
    const axDelta = { v: 1, mode: "delta", base_seq: 1, upsert: [], remove: [1], truncated: false };
    const aReply = { ...unknown, id: aReq.id, outcome: "posted", reason: null, next_frame: { frame_seq: 2, jpeg_base64: "YWJj", ax: axDelta } };
    socket.write(line(aReply));
    assert.deepEqual(await action, aReply);
    f.live.closeAll();
  }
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

test("close fails closed on missing stop ack after 500 ms and releases the socket for a new open", unix, async (t) => {
  const f = await fixture(t);
  const { socket } = await f.open();
  const closed = once(socket, "close");
  const closing = f.call("close");
  const stopReq = await f.next();
  assert.equal(stopReq.message.op, "stop");
  await f.advance(500);
  const reply = await closing;
  assert.equal(reply.type, "error");
  assert.equal(reply.code, "transport_error");
  await closed;
  await f.open();
});

test("close fails closed when unopened and is idempotent only after confirmed close", unix, async (t) => {
  const f = await fixture(t);
  assert.equal((await f.call("close")).code, "transport_error");
  assert.equal(f.seen.length, 0);
  const { socket } = await f.open();
  const closing = f.call("close");
  const stopReq = await f.next();
  stopReq.socket.write(line({ ...ack, id: stopReq.message.id }));
  assert.deepEqual(await closing, ack);
  socket.destroy();
  assert.deepEqual(await f.call("close"), ack);
});

test("close refuses fake ack on pending handshake, prior EOF/takeover, and repeated close after timeout", unix, async (t) => {
  // (a) Handshake still pending -> close fails closed and releases socket/occupied.
  const f1 = await fixture(t);
  const opening = f1.call("open");
  const { socket: s1 } = await f1.next();
  const closed1 = once(s1, "close");
  const preAckClose = await f1.call("close");
  assert.equal(preAckClose.type, "error");
  assert.equal(preAckClose.code, "transport_error");
  await closed1;
  assert.equal((await opening).type, "error");
  await f1.open();

  // (b1) Prior EOF before close -> close(same session_id) returns transport_error.
  const f2 = await fixture(t);
  const { socket: s2 } = await f2.open();
  const closed2 = once(s2, "close");
  s2.destroy();
  await closed2;
  const afterEof = await f2.call("close");
  assert.equal(afterEof.type, "error");
  assert.equal(afterEof.code, "transport_error");

  // (b2) Prior watchHold before close -> close(same session_id) returns transport_error.
  const f3 = await fixture(t);
  const { socket: s3 } = await f3.open();
  const closed3 = once(s3, "close");
  f3.hold();
  await closed3;
  const afterHold = await f3.call("close");
  assert.equal(afterHold.type, "error");
  assert.equal(afterHold.code, "transport_error");

  // (c) Repeat close after 500 ms stop timeout still returns transport_error.
  const f4 = await fixture(t);
  const { socket: s4 } = await f4.open();
  const closed4 = once(s4, "close");
  const c4 = f4.call("close");
  await f4.next();
  await f4.advance(500);
  assert.equal((await c4).code, "transport_error");
  await closed4;
  assert.equal((await f4.call("close")).code, "transport_error");
});

test("in-flight close fences concurrent open, duplicate close, wrong-id replies, and waits full 500 ms", unix, async (t) => {
  const f = await fixture(t);
  const { socket } = await f.open();
  let settled = false;
  const closing = f.call("close").then((r) => { settled = true; return r; });
  const stopReq = await f.next();
  assert.equal(stopReq.message.op, "stop");

  // Wrong-id ack must not unlock close.
  socket.write(line({ ...ack, id: "wrong-id" }));
  await f.advance(499);
  assert.equal(settled, false);

  // Concurrent open (same session_id) is rejected with lease_lost; concurrent close returns transport_error without a second stop.
  assert.equal((await f.call("open")).code, "lease_lost");
  assert.equal((await f.call("close")).code, "transport_error");
  assert.equal(f.seen.filter((m) => m.op === "stop").length, 1);

  // Real stop ack completes close and allows idempotent follow-up close.
  socket.write(line({ ...ack, id: stopReq.message.id }));
  assert.deepEqual(await closing, ack);
  assert.deepEqual(await f.call("close"), ack);
});

test("close stays fail-closed across cache eviction and connector recreation", unix, async (t) => {
  const f = await fixture(t);
  const { socket } = await f.open({ session_id: "A" });
  const closed = once(socket, "close");
  const cA = f.call("close", { session_id: "A" });
  await f.next();
  await f.advance(500);
  assert.equal((await cA).code, "transport_error");
  await closed;

  // 65 subsequent rejected opens for other session IDs never evict A into a fake ack.
  for (let i = 0; i < 65; i++) {
    const id = `other-${i}`;
    const opening = f.call("open", { session_id: id });
    const req = await f.next();
    req.socket.write(line({ ok: false, type: "error", code: "lease_lost", message: "busy" }));
    assert.equal((await opening).code, "lease_lost");
  }
  assert.equal((await f.call("close", { session_id: "A" })).code, "transport_error");

  // A recreated connector instance on the same socket also fails closed on close(A).
  const fresh = makeLiveControl(f.deps);
  t.after(fresh.closeAll);
  const reply = await Effect.runPromise(fresh.call({ op: "close", session_id: "A" }));
  assert.equal(reply.code, "transport_error");
});

test("live control validates batch and key.repeat, uses 15s batch timeout, and forwards completed_steps/total_steps", unix, async (t) => {
  const f = await fixture(t);
  const { socket } = await f.open();

  for (const badAction of [
    { type: "batch", steps: [] },
    { type: "batch", steps: Array.from({ length: 7 }, () => ({ type: "key", key: "tab" })) },
    { type: "batch", steps: [{ type: "batch", steps: [{ type: "key", key: "tab" }] }] },
    { type: "batch", steps: [{ type: "point", x: 1, y: 2 }] },
    { type: "batch", steps: [{ type: "open_app", name: "Notes" }, { type: "type", text: "hi" }] },
    { type: "batch", steps: [{ type: "open_url", url: "https://example.com" }, { type: "key", key: "return" }] },
    { type: "batch", steps: [{ type: " " }] },
    { type: "batch", steps: "not-an-array" },
    { type: "key", key: "down", repeat: 0 },
    { type: "key", key: "down", repeat: 21 },
    { type: "key", key: "down", repeat: 1.5 },
    { type: "key", key: "down", repeat: true },
    { type: "batch", steps: [{ type: "key", key: "down", repeat: 25 }] },
  ]) {
    const reply = await f.call("act", { ...click, action: badAction });
    assert.equal(reply.code, "invalid_params");
  }

  // Valid batch forwards and preserves completed_steps / total_steps on partial receipt.
  const batchAction = {
    type: "batch",
    steps: [
      { type: "click", x: 10, y: 20 },
      { type: "wait", until: "screen_changed", timeout_ms: 500 },
      { type: "key", key: "return", repeat: 2 },
    ],
  };
  const pending = f.call("act", { ...click, action_id: "b1", action: batchAction, return_frame_after_ms: 80 });
  const { message } = await f.next();
  assert.deepEqual(message.action, batchAction);
  const partialReceipt = {
    ...unknown, id: message.id, action_id: "b1", outcome: "posted", reason: "wait_timeout",
    post_action_ts_ms: 55, elapsed_ms: 120, completed_steps: 1, total_steps: 3,
  };
  socket.write(line(partialReceipt));
  assert.deepEqual(await pending, partialReceipt);

  // Batch act uses 15_000 ms timeout (survives 8_000 ms, times out at 15_000 ms).
  let settled = false;
  const slowBatch = f.call("act", { ...click, action_id: "b2", action: batchAction }).then((r) => { settled = true; return r; });
  await f.next();
  await f.advance(14_999);
  assert.equal(settled, false);
  await f.advance(1);
  const timedOut = await slowBatch;
  assert.equal(timedOut.outcome, "unknown");
  assert.equal(timedOut.reason, "transport_error");
  assert.equal(timedOut.elapsed_ms, 15_000);
});

test("cancel_act forwards concurrently with in-flight act without closing session and acks when not ready", unix, async (t) => {
  const f = await fixture(t);
  // Invalid action_id -> invalid_params
  assert.equal((await f.call("cancel_act", { action_id: " " })).code, "invalid_params");
  // Not ready / unopened -> immediate ack without touching daemon
  assert.deepEqual(await f.call("cancel_act", { action_id: "a1" }), ack);
  assert.equal(f.seen.length, 0);

  const { socket } = await f.open();
  const inFlight = f.call("act", click);
  const { message: actReq } = await f.next();
  assert.equal(actReq.op, "act");

  const cancelling = f.call("cancel_act", { action_id: "a1" });
  const { message: cancelReq } = await f.next();
  assert.deepEqual(cancelReq, { id: cancelReq.id, op: "cancel_act", action_id: "a1" });
  socket.write(line({ ...ack, id: cancelReq.id }));
  assert.deepEqual(await cancelling, { ...ack, id: cancelReq.id });

  // Session remains alive and in-flight act still resolves cleanly
  const cancelledReceipt = {
    ...unknown, id: actReq.id, outcome: "posted", reason: "cancelled", post_action_ts_ms: 55, elapsed_ms: 10,
  };
  socket.write(line(cancelledReceipt));
  assert.deepEqual(await inFlight, cancelledReceipt);

  const hb = f.call("heartbeat");
  const { message: hbReq } = await f.next();
  socket.write(line({ ...ack, id: hbReq.id }));
  assert.deepEqual(await hb, { ...ack, id: hbReq.id });
});

test("cancel_act error from legacy daemon or 1500ms timeout never closes session or breaks in-flight act", unix, async (t) => {
  const f = await fixture(t);
  const { socket } = await f.open();

  // 1) Legacy daemon returns unsupported_action -> session stays open, in-flight act completes normally
  const act1 = f.call("act", { ...click, action_id: "legacy-a1" });
  const { message: act1Req } = await f.next();
  const cancel1 = f.call("cancel_act", { action_id: "legacy-a1" });
  const { message: cancel1Req } = await f.next();
  const unsupported = { id: cancel1Req.id, ok: false, type: "error", code: "unsupported_action", message: "Unsupported op: cancel_act" };
  socket.write(line(unsupported));
  assert.deepEqual(await cancel1, unsupported);

  const receipt1 = { ...unknown, id: act1Req.id, action_id: "legacy-a1", outcome: "posted", reason: null, post_action_ts_ms: 60, elapsed_ms: 5 };
  socket.write(line(receipt1));
  assert.deepEqual(await act1, receipt1);

  // 2) cancel_act times out at 1500ms -> pending cleaned up, session stays open, in-flight act completes normally
  const act2 = f.call("act", { ...click, action_id: "timeout-a2" });
  const { message: act2Req } = await f.next();
  let cancelSettled = false;
  const cancel2 = f.call("cancel_act", { action_id: "timeout-a2" }).then((r) => { cancelSettled = true; return r; });
  const { message: cancel2Req } = await f.next();
  await f.advance(1499);
  assert.equal(cancelSettled, false);
  await f.advance(1);
  const cancel2Reply = await cancel2;
  assert.equal(cancel2Reply.type, "error");
  assert.equal(cancel2Reply.code, "transport_error");

  // Late ack for timed-out cancel_act is ignored; in-flight act2 still succeeds
  socket.write(line({ ...ack, id: cancel2Req.id }));
  const receipt2 = { ...unknown, id: act2Req.id, action_id: "timeout-a2", outcome: "posted", reason: null, post_action_ts_ms: 65, elapsed_ms: 1600 };
  socket.write(line(receipt2));
  assert.deepEqual(await act2, receipt2);

  // Heartbeat confirms session is still open
  const hb = f.call("heartbeat");
  const { message: hbReq } = await f.next();
  socket.write(line({ ...ack, id: hbReq.id }));
  assert.deepEqual(await hb, { ...ack, id: hbReq.id });
});
