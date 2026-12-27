// Standalone Node tests for clients/pion/packages/comma_web/web/wb-ws-bridge.mjs.

import test from "node:test";
import assert from "node:assert/strict";
import { createWbWsBridge } from "../web/wb-ws-bridge.mjs";

function createHostRecorder() {
  const events = [];
  let frames = 0;
  const host = {
    post(ch, json) {
      assert.equal(ch, "comma.wb_ws");
      events.push(JSON.parse(json));
    },
    requestFrame() {
      frames += 1;
    },
  };
  return { host, events, getFrames: () => frames };
}

class MockWebSocket {
  static OPEN = 1;
  static CLOSED = 3;
  static instances = [];

  constructor(url, protocols) {
    this.url = url;
    this.protocols = protocols;
    this.readyState = 0;
    this.sent = [];
    this.closedWith = null;
    this._listeners = new Map();
    MockWebSocket.instances.push(this);
  }

  addEventListener(type, fn) {
    const arr = this._listeners.get(type) || [];
    arr.push(fn);
    this._listeners.set(type, arr);
  }

  emit(type, ev = {}) {
    for (const fn of this._listeners.get(type) || []) {
      fn(ev);
    }
  }

  send(data) {
    this.sent.push(data);
  }

  close(code, reason) {
    this.readyState = MockWebSocket.CLOSED;
    this.closedWith = { code, reason };
  }
}

test("wb-ws-bridge: open / send / frame / close lifecycle with subprotocol", () => {
  MockWebSocket.instances = [];
  const { host, events, getFrames } = createHostRecorder();
  const bridge = createWbWsBridge(() => host, { WebSocket: MockWebSocket });

  const ok = bridge.open({
    id: 11,
    url: "wss://salix-staging.comma.surf/v1/comma/whiteboard-realtime?ticket=tk1",
    protocol: "whiteboard.realtime",
  });
  assert.equal(ok, true);
  assert.equal(MockWebSocket.instances.length, 1);
  const ws = MockWebSocket.instances[0];
  assert.deepEqual(ws.protocols, ["whiteboard.realtime"]);

  // Send before open returns false.
  assert.equal(bridge.send({ id: 11, text: "early" }), false);

  ws.readyState = MockWebSocket.OPEN;
  ws.emit("open");
  assert.deepEqual(events[0], { kind: "opened", id: 11 });

  assert.equal(bridge.send({ id: 11, text: '{"type":"ping"}' }), true);
  assert.deepEqual(ws.sent, ['{"type":"ping"}']);

  ws.emit("message", { data: '{"type":"pong","server_now_ms":42}' });
  assert.deepEqual(events[1], { kind: "frame", id: 11, text: '{"type":"pong","server_now_ms":42}' });

  ws.emit("close", { code: 4004, reason: "revoked" });
  assert.deepEqual(events[2], { kind: "closed", id: 11, code: 4004, reason: "revoked" });
  assert.ok(getFrames() >= 3);

  // Duplicate close after already closed is ignored.
  ws.emit("close", { code: 1006, reason: "dup" });
  assert.equal(events.length, 3);
});

test("wb-ws-bridge: rejects untrusted ws:// non-loopback and allows loopback ws://", () => {
  MockWebSocket.instances = [];
  const { host, events } = createHostRecorder();
  const bridge = createWbWsBridge(() => host, { WebSocket: MockWebSocket });

  bridge.open({ id: 1, url: "ws://evil.example.com/v1/comma/whiteboard-realtime" });
  assert.equal(MockWebSocket.instances.length, 0);
  assert.deepEqual(events[0], { kind: "closed", id: 1, code: 0, reason: "untrusted_ws_url" });

  bridge.open({ id: 2, url: "ws://127.0.0.1/v1/comma/whiteboard-realtime?ticket=t" });
  assert.equal(MockWebSocket.instances.length, 1);
  bridge.close(2);
  assert.deepEqual(MockWebSocket.instances[0].closedWith, { code: 1000, reason: "client_close" });
});
