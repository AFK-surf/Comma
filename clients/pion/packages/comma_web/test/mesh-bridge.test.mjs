// Standalone Node tests for clients/pion/packages/comma_web/web/mesh-bridge.mjs.
// Uses only node:test + node:assert/strict and DI hooks (loadWasm, WebSocket).

import test from "node:test";
import assert from "node:assert/strict";
import { createMeshBridge } from "../web/mesh-bridge.mjs";

const enc = new TextEncoder();
const dec = new TextDecoder();

async function flush(ticks = 6) {
  for (let i = 0; i < ticks; i++) {
    await Promise.resolve();
  }
}

function encodeFrame(obj) {
  const json = enc.encode(JSON.stringify(obj));
  const out = new Uint8Array(4 + json.length);
  new DataView(out.buffer).setUint32(0, json.length);
  out.set(json, 4);
  return out;
}

function decodeFrame(buf) {
  const len = new DataView(buf.buffer, buf.byteOffset, buf.byteLength).getUint32(0);
  return JSON.parse(dec.decode(buf.subarray(4, 4 + len)));
}

function createHostRecorder() {
  const events = [];
  const host = {
    post(ch, json, bytes) {
      assert.equal(ch, "comma.mesh");
      events.push({ meta: JSON.parse(json), bytes: bytes ? new Uint8Array(bytes) : null });
    },
  };
  return { host, events };
}

class MockStream {
  constructor(handler) {
    this.handler = handler;
    this.writes = [];
    this.finished = false;
    this.resetCodes = [];
    this._readQueue = [];
    this._readWaiters = [];
  }
  pushRead(chunk) {
    if (this._readWaiters.length > 0) {
      this._readWaiters.shift()(chunk);
    } else {
      this._readQueue.push(chunk);
    }
  }
  async write(bytes) {
    this.writes.push(new Uint8Array(bytes));
    if (this.handler?.onWrite) {
      await this.handler.onWrite(this, bytes);
    }
  }
  async finish() {
    this.finished = true;
    if (this.handler?.onFinish) {
      await this.handler.onFinish(this);
    }
  }
  async read() {
    if (this._readQueue.length > 0) return this._readQueue.shift();
    return new Promise((resolve) => this._readWaiters.push(resolve));
  }
  async reset(code) {
    this.resetCodes.push(code);
    this.pushRead(null);
  }
}

class MockConnection {
  constructor({ remoteId, onControlFrame, onRequestStream, openBiImpl }) {
    this._remoteId = remoteId;
    this._onControlFrame = onControlFrame;
    this._onRequestStream = onRequestStream;
    this._openBiImpl = openBiImpl;
    this.closedCalls = [];
    this.openBiCount = 0;
    this._closedResolve = null;
    this._closedPromise = new Promise((r) => {
      this._closedResolve = r;
    });
  }
  remoteId() {
    return this._remoteId;
  }
  async openBi() {
    this.openBiCount += 1;
    if (this.openBiCount === 1) {
      return new MockStream({
        onWrite: async (s, bytes) => {
          const frame = decodeFrame(bytes);
          await this._onControlFrame(s, frame);
        },
      });
    }
    if (this._openBiImpl) {
      return this._openBiImpl(this.openBiCount);
    }
    return this._onRequestStream(this.openBiCount);
  }
  close(code, reason) {
    this.closedCalls.push({ code, reason });
    if (this._closedResolve) {
      this._closedResolve(reason || "closed");
      this._closedResolve = null;
    }
  }
  closed() {
    return this._closedPromise;
  }
}

class MockEndpoint {
  constructor({ nodeId, onConnect }) {
    this._nodeId = nodeId;
    this._onConnect = onConnect;
    this.signCalls = [];
    this.incomingPackets = [];
    this._outgoingQueue = [];
    this._outgoingWaiters = [];
  }
  id() {
    return this._nodeId;
  }
  sign(msg) {
    this.signCalls.push(dec.decode(msg));
    return new Uint8Array([1, 2, 3, 4]);
  }
  relayIncoming(fromHex, data) {
    this.incomingPackets.push({ fromHex, data: new Uint8Array(data) });
  }
  pushOutgoing(batch) {
    if (this._outgoingWaiters.length > 0) {
      this._outgoingWaiters.shift()(batch);
    } else {
      this._outgoingQueue.push(batch);
    }
  }
  async relayOutgoing() {
    if (this._outgoingQueue.length > 0) return this._outgoingQueue.shift();
    return new Promise((resolve) => this._outgoingWaiters.push(resolve));
  }
  async connect(addr, alpn) {
    return this._onConnect(addr, alpn);
  }
}

class MockWebSocket {
  static OPEN = 1;
  static CLOSED = 3;
  static instances = [];
  constructor(url) {
    this.url = url;
    this.readyState = MockWebSocket.OPEN;
    this.bufferedAmount = 0;
    this.binaryType = "blob";
    this.sent = [];
    this.closedArgs = null;
    MockWebSocket.instances.push(this);
  }
  send(data) {
    this.sent.push(data instanceof Uint8Array ? new Uint8Array(data) : data);
  }
  close(code, reason) {
    this.readyState = MockWebSocket.CLOSED;
    this.closedArgs = { code, reason };
    if (this.onclose) this.onclose({ code, reason });
  }
  emitMessage(data) {
    if (this.onmessage) this.onmessage({ data });
  }
}

const NODE_ID = "11".repeat(32);
const STATION_ID = "22".repeat(32);

function baseAsk(overrides = {}) {
  return {
    id: 10,
    link: "st@ws",
    station: STATION_ID,
    relays: ["https://relay.example.test"],
    ips: [],
    credential: "cred-1",
    method: "GET",
    path: "/overview",
    headers: [["accept", "application/json"]],
    timeout_ms: 5000,
    ...overrides,
  };
}

test("open: success, failure, and concurrent deduplication", async () => {
  // Failure path
  {
    const { host, events } = createHostRecorder();
    const bridge = createMeshBridge(() => host, {
      loadWasm: async () => {
        throw new Error("404 missing");
      },
    });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "default" });
    assert.deepEqual(events[0].meta, { kind: "opened", id: 1, ok: false, error: "unavailable" });
  }

  // Concurrent deduplication
  {
    const { host, events } = createHostRecorder();
    let bindCalls = 0;
    let releaseBind;
    const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => null });
    const bridge = createMeshBridge(() => host, {
      loadWasm: async () => ({
        bind: async () => {
          bindCalls += 1;
          await new Promise((r) => {
            releaseBind = r;
          });
          return ep;
        },
      }),
    });
    const p1 = bridge.open({ id: 10, key_hex: "aa".repeat(32), relays: [], policy: "default" });
    const p2 = bridge.open({ id: 11, key_hex: "aa".repeat(32), relays: [], policy: "default" });
    await flush();
    releaseBind();
    await Promise.all([p1, p2]);
    assert.equal(bindCalls, 1);
    assert.equal(events.length, 2);
    assert.equal(events[0].meta.ok, true);
    assert.equal(events[1].meta.ok, true);
    assert.equal(events[0].meta.node_id, NODE_ID);
    ep.pushOutgoing([]);
  }
});

test("control stream: welcome, refused, credential renewal, and remoteId mismatch", async () => {
  // remoteId mismatch rejected with protocol
  {
    const { host, events } = createHostRecorder();
    const conn = new MockConnection({
      remoteId: "33".repeat(32),
      onControlFrame: async () => {},
      onRequestStream: () => new MockStream({}),
    });
    const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
    const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });
    await bridge.ask(baseAsk({ id: 2 }));
    const done = events.find((e) => e.meta.kind === "done" && e.meta.id === 2);
    assert.equal(done.meta.result, "failed");
    assert.equal(done.meta.code, "protocol");
    assert.equal(conn.closedCalls.length, 1);
    ep.pushOutgoing([]);
  }

  // hello refused
  {
    const { host, events } = createHostRecorder();
    const conn = new MockConnection({
      remoteId: STATION_ID,
      onControlFrame: async (s, f) => {
        if (f.type === "hello") {
          s.pushRead(encodeFrame({ type: "refused", code: "unauthorized", message: "bad cred" }));
        }
      },
      onRequestStream: () => new MockStream({}),
    });
    const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
    const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });
    await bridge.ask(baseAsk({ id: 3 }));
    const done = events.find((e) => e.meta.kind === "done" && e.meta.id === 3);
    assert.equal(done.meta.result, "refused");
    assert.equal(done.meta.code, "unauthorized");
    ep.pushOutgoing([]);
  }

  // hello -> welcome, then credential -> renewed on second request
  {
    const { host, events } = createHostRecorder();
    const ctrlTypes = [];
    const conn = new MockConnection({
      remoteId: STATION_ID,
      onControlFrame: async (s, f) => {
        ctrlTypes.push(f.type);
        if (f.type === "hello") s.pushRead(encodeFrame({ type: "welcome" }));
        if (f.type === "credential") s.pushRead(encodeFrame({ type: "renewed" }));
      },
      onRequestStream: () =>
        new MockStream({
          onFinish: (s) => {
            s.pushRead(encodeFrame({ type: "response", status: 200, headers: [["x-ok", "1"]] }));
            s.pushRead(enc.encode("{\"ok\":true}"));
            s.pushRead(null);
          },
        }),
    });
    const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
    const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });
    await bridge.ask(baseAsk({ id: 4, credential: "cred-1" }));
    await bridge.ask(baseAsk({ id: 5, credential: "cred-2" }));
    assert.deepEqual(ctrlTypes, ["hello", "credential"]);
    const d5 = events.find((e) => e.meta.kind === "done" && e.meta.id === 5);
    assert.equal(d5.meta.result, "answered");
    assert.equal(dec.decode(d5.bytes), "{\"ok\":true}");
    ep.pushOutgoing([]);
  }
});

test("ask: 4 MiB frame_too_large, openBi redial once, write failure resets stream, invalid status/headers -> protocol", async () => {
  // 4 MiB overflow -> frame_too_large
  {
    const { host, events } = createHostRecorder();
    let reqStream;
    const conn = new MockConnection({
      remoteId: STATION_ID,
      onControlFrame: async (s) => s.pushRead(encodeFrame({ type: "welcome" })),
      onRequestStream: () => {
        reqStream = new MockStream({
          onFinish: (s) => {
            s.pushRead(encodeFrame({ type: "response", status: 200, headers: [] }));
            s.pushRead(new Uint8Array(4 * 1024 * 1024 + 1));
            s.pushRead(null);
          },
        });
        return reqStream;
      },
    });
    const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
    const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });
    await bridge.ask(baseAsk({ id: 10 }));
    const done = events.find((e) => e.meta.kind === "done" && e.meta.id === 10);
    assert.equal(done.meta.result, "failed");
    assert.equal(done.meta.code, "frame_too_large");
    assert.ok(reqStream.resetCodes.length > 0);
    ep.pushOutgoing([]);
  }

  // openBi failure on reused link redials once and succeeds
  {
    const { host, events } = createHostRecorder();
    let connectCalls = 0;
    const ep = new MockEndpoint({
      nodeId: NODE_ID,
      onConnect: async () => {
        connectCalls += 1;
        const idx = connectCalls;
        return new MockConnection({
          remoteId: STATION_ID,
          onControlFrame: async (s) => s.pushRead(encodeFrame({ type: "welcome" })),
          openBiImpl: async (count) => {
            if (idx === 1 && count === 3) {
              throw new Error("stale connection");
            }
            return new MockStream({
              onFinish: (s) => {
                s.pushRead(encodeFrame({ type: "response", status: 200, headers: [] }));
                s.pushRead(enc.encode("ok-" + idx));
                s.pushRead(null);
              },
            });
          },
        });
      },
    });
    const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });
    await bridge.ask(baseAsk({ id: 11 }));
    await bridge.ask(baseAsk({ id: 12 }));
    assert.equal(connectCalls, 2);
    const d12 = events.find((e) => e.meta.kind === "done" && e.meta.id === 12);
    assert.equal(d12.meta.result, "answered");
    assert.equal(dec.decode(d12.bytes), "ok-2");
    ep.pushOutgoing([]);
  }

  // write failure after openBi resets stream with protocol code
  {
    const { host, events } = createHostRecorder();
    let brokenStream;
    const conn = new MockConnection({
      remoteId: STATION_ID,
      onControlFrame: async (s) => s.pushRead(encodeFrame({ type: "welcome" })),
      onRequestStream: () => {
        brokenStream = new MockStream({
          onWrite: async () => {
            throw new Error("write boom");
          },
        });
        return brokenStream;
      },
    });
    const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
    const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });
    await bridge.ask(baseAsk({ id: 13 }));
    const d13 = events.find((e) => e.meta.kind === "done" && e.meta.id === 13);
    assert.equal(d13.meta.result, "failed");
    assert.deepEqual(brokenStream.resetCodes, [2]);
    ep.pushOutgoing([]);
  }

  // invalid status and invalid headers -> protocol + reset
  for (const badReply of [
    { type: "response", status: 999, headers: [] },
    { type: "response", status: 200, headers: "not-an-array" },
    { type: "response", status: 200, headers: [["k", 123]] },
  ]) {
    const { host, events } = createHostRecorder();
    let reqStream;
    const conn = new MockConnection({
      remoteId: STATION_ID,
      onControlFrame: async (s) => s.pushRead(encodeFrame({ type: "welcome" })),
      onRequestStream: () => {
        reqStream = new MockStream({
          onFinish: (s) => {
            s.pushRead(encodeFrame(badReply));
            s.pushRead(null);
          },
        });
        return reqStream;
      },
    });
    const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
    const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
    await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });
    await bridge.ask(baseAsk({ id: 14 }));
    const d14 = events.find((e) => e.meta.kind === "done" && e.meta.id === 14);
    assert.equal(d14.meta.result, "failed");
    assert.equal(d14.meta.code, "protocol");
    assert.deepEqual(reqStream.resetCodes, [2]);
    ep.pushOutgoing([]);
  }
});

test("stream: head -> chunk -> done, cancel, and timeout", async () => {
  const { host, events } = createHostRecorder();
  const streams = [];
  const conn = new MockConnection({
    remoteId: STATION_ID,
    onControlFrame: async (s) => s.pushRead(encodeFrame({ type: "welcome" })),
    onRequestStream: (count) => {
      if (count === 2) {
        return new MockStream({
          onFinish: (s) => {
            s.pushRead(encodeFrame({ type: "response", status: 200, headers: [["content-type", "text/event-stream"]] }));
            s.pushRead(enc.encode("chunk-1"));
            s.pushRead(enc.encode("chunk-2"));
            s.pushRead(null);
          },
        });
      }
      // Hanging stream for cancel & timeout tests
      const hang = new MockStream({});
      streams.push(hang);
      return hang;
    },
  });
  const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
  const bridge = createMeshBridge(() => host, { loadWasm: async () => ({ bind: async () => ep }) });
  await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });

  // Normal stream
  await bridge.stream(baseAsk({ id: 20 }));
  const ev20 = events.filter((e) => e.meta.id === 20);
  assert.deepEqual(
    ev20.map((e) => e.meta.kind),
    ["head", "chunk", "chunk", "done"]
  );
  assert.equal(dec.decode(ev20[1].bytes), "chunk-1");
  assert.equal(dec.decode(ev20[2].bytes), "chunk-2");

  // Cancel
  const pCancel = bridge.stream(baseAsk({ id: 21, timeout_ms: 5000 }));
  await flush();
  bridge.cancel(21);
  await pCancel;
  assert.equal(events.filter((e) => e.meta.id === 21).length, 0);
  assert.deepEqual(streams[0].resetCodes, [1]);

  // Timeout
  await bridge.ask(baseAsk({ id: 22, timeout_ms: 25 }));
  const d22 = events.find((e) => e.meta.kind === "done" && e.meta.id === 22);
  assert.equal(d22.meta.result, "failed");
  assert.equal(d22.meta.code, "timeout");
  ep.pushOutgoing([]);
});

test("carry: challenge -> register -> registered, ignores post-reg challenge, ping/pong, binary routing, uncarry, and reset", async () => {
  MockWebSocket.instances = [];
  const { host, events } = createHostRecorder();
  const conn = new MockConnection({
    remoteId: STATION_ID,
    onControlFrame: async (s) => s.pushRead(encodeFrame({ type: "welcome" })),
    onRequestStream: () => new MockStream({}),
  });
  const ep = new MockEndpoint({ nodeId: NODE_ID, onConnect: async () => conn });
  const bridge = createMeshBridge(() => host, {
    loadWasm: async () => ({ bind: async () => ep }),
    WebSocket: MockWebSocket,
  });
  await bridge.open({ id: 1, key_hex: "", relays: [], policy: "" });

  bridge.carry({ id: 30, url: "wss://salix-staging.comma.surf/v1/comma/station-relay", ticket: "tk1.secret" });
  const ws = MockWebSocket.instances[0];
  assert.ok(ws.url.includes("ticket=tk1.secret"));

  // Challenge -> register
  ws.emitMessage(JSON.stringify({ type: "challenge", challenge: "ch-1" }));
  assert.equal(ep.signCalls.length, 1);
  assert.equal(ep.signCalls[0], "comma-salix-relay-v1:tk1:ch-1");
  const reg = JSON.parse(ws.sent[0]);
  assert.equal(reg.type, "register");
  assert.equal(reg.endpoint_id, NODE_ID);

  // Registered
  ws.emitMessage(JSON.stringify({ type: "registered" }));
  const carried = events.find((e) => e.meta.kind === "carried" && e.meta.id === 30);
  assert.equal(carried.meta.ok, true);

  // Post-registration challenge must be ignored (no second sign!)
  ws.emitMessage(JSON.stringify({ type: "challenge", challenge: "ch-2" }));
  assert.equal(ep.signCalls.length, 1);

  // Ping -> pong
  ws.emitMessage("ping");
  assert.equal(ws.sent[ws.sent.length - 1], "pong");

  // Binary incoming frame learns route and delivers to endpoint.relayIncoming
  const peerBytes = new Uint8Array(32).fill(0xab);
  const peerHex = "ab".repeat(32);
  const incoming = new Uint8Array(1 + 32 + 3);
  incoming[0] = 1;
  incoming.set(peerBytes, 1);
  incoming.set([9, 8, 7], 33);
  ws.emitMessage(incoming.buffer);
  assert.equal(ep.incomingPackets.length, 1);
  assert.equal(ep.incomingPackets[0].fromHex, peerHex);
  assert.deepEqual([...ep.incomingPackets[0].data], [9, 8, 7]);

  // Outgoing packet routed back to learned carry ws
  const sentBefore = ws.sent.length;
  ep.pushOutgoing([{ to: peerHex, data: new Uint8Array([4, 5]) }]);
  await flush();
  assert.equal(ws.sent.length, sentBefore + 1);
  const outFrame = ws.sent[ws.sent.length - 1];
  assert.equal(outFrame[0], 1);
  assert.deepEqual([...outFrame.subarray(33)], [4, 5]);

  // Uncarry closes socket silently (no carry_ended)
  const evBeforeUncarry = events.length;
  bridge.uncarry(30);
  assert.equal(ws.readyState, MockWebSocket.CLOSED);
  assert.equal(events.length, evBeforeUncarry);

  // Reset closes inflight, links, and active carries
  bridge.carry({ id: 31, url: "wss://salix-staging.comma.surf/v1/comma/station-relay", ticket: "tk2.secret" });
  const ws2 = MockWebSocket.instances[1];
  ws2.emitMessage(JSON.stringify({ type: "challenge", challenge: "ch-3" }));
  ws2.emitMessage(JSON.stringify({ type: "registered" }));
  const pHang = bridge.ask(baseAsk({ id: 32, timeout_ms: 5000 }));
  await flush();
  bridge.reset();
  await pHang;
  assert.equal(ws2.readyState, MockWebSocket.CLOSED);
  assert.ok(conn.closedCalls.length > 0);
  ep.pushOutgoing([]);
});
