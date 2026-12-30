import test from "node:test";
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import {
  LONG_POLL_FALLBACK_MS,
  RECONNECT_BACKOFF_MS,
  clearFallbackMemory,
  liveSocketOptions,
  reconnectAfterMs,
} from "../../assets/js/live_socket_config.mjs";

const phoenixUrl = process.env.PHOENIX_MJS_PATH
  ? pathToFileURL(process.env.PHOENIX_MJS_PATH)
  : new URL("../../../../deps/phoenix/priv/static/phoenix.mjs", import.meta.url);

// Phoenix captures `global = typeof self !== "undefined" ? self : window` at
// module load time, so point `globalThis.window` at `globalThis` before import.
globalThis.window = globalThis;
globalThis.location = { protocol: "https:", host: "salix-staging.comma.surf" };
if (typeof globalThis.addEventListener !== "function") {
  globalThis.addEventListener = () => {};
}
if (typeof globalThis.removeEventListener !== "function") {
  globalThis.removeEventListener = () => {};
}

const { Socket, LongPoll } = await import(phoenixUrl.href);

// Minimal Storage implementation for deterministic Phoenix Socket tests.
function createMemoryStorage(initial = {}) {
  const map = new Map(Object.entries(initial));
  return {
    get length() {
      return map.size;
    },
    key(index) {
      return Array.from(map.keys())[index] ?? null;
    },
    getItem(key) {
      return map.has(key) ? map.get(key) : null;
    },
    setItem(key, value) {
      map.set(key, String(value));
    },
    removeItem(key) {
      map.delete(key);
    },
  };
}

// Deterministic virtual clock + fake browser globals (WebSocket, XMLHttpRequest,
// CloseEvent, sessionStorage) driving the real Phoenix 1.7.26 Socket and LongPoll
// classes without real network I/O or wall-clock timers.
function createPhoenixHarness(t, { storage = createMemoryStorage(), wsBehavior, xhrBehavior } = {}) {
  let now = 0;
  let nextTimerId = 1;
  const timers = new Map();

  const schedule = (fn, delay = 0) => {
    const id = nextTimerId++;
    timers.set(id, { id, at: now + Math.max(0, Number(delay) || 0), fn });
    return id;
  };
  const cancel = (id) => {
    timers.delete(id);
  };
  const tick = (ms) => {
    const target = now + ms;
    while (true) {
      let next = null;
      for (const entry of timers.values()) {
        if (entry.at <= target && (!next || entry.at < next.at || (entry.at === next.at && entry.id < next.id))) {
          next = entry;
        }
      }
      if (!next) break;
      timers.delete(next.id);
      now = next.at;
      next.fn();
    }
    now = target;
  };

  const prevGlobals = {
    WebSocket: globalThis.WebSocket,
    XMLHttpRequest: globalThis.XMLHttpRequest,
    CloseEvent: globalThis.CloseEvent,
    sessionStorage: globalThis.sessionStorage,
    setTimeout: globalThis.setTimeout,
    clearTimeout: globalThis.clearTimeout,
    DateNow: Date.now,
  };

  const wsInstances = [];
  const xhrRequests = [];
  let wsSeq = 0;
  let xhrSeq = 0;

  class FakeCloseEvent {
    constructor(type, init = {}) {
      this.type = type;
      // Match the DOM CloseEvent constructor: undefined coerces to 0.
      this.code = init.code == null ? 0 : Number(init.code);
      this.reason = init.reason ?? "";
      this.wasClean = Boolean(init.wasClean);
    }
  }

  class FakeWebSocket {
    constructor(url) {
      this.id = ++wsSeq;
      this.url = url;
      this.readyState = 0; // CONNECTING
      this.bufferedAmount = 0;
      this.binaryType = "arraybuffer";
      this.sent = [];
      this.onopen = null;
      this.onerror = null;
      this.onmessage = null;
      this.onclose = null;
      wsInstances.push(this);
      wsBehavior?.onConnect?.(this, schedule);
    }
    send(data) {
      this.sent.push(data);
      wsBehavior?.onSend?.(this, data, schedule);
    }
    close(code = 1000, reason = "") {
      if (this.readyState === 3) return;
      this.readyState = 3; // CLOSED
      this.onclose?.(new FakeCloseEvent("close", { code, reason, wasClean: code === 1000 }));
    }
    simulateOpen() {
      if (this.readyState !== 0) return;
      this.readyState = 1; // OPEN
      this.onopen?.({});
    }
    simulateMessage(payload) {
      if (this.readyState !== 1) return;
      this.onmessage?.({ data: typeof payload === "string" ? payload : JSON.stringify(payload) });
    }
    simulateError(err = new Error("ws error")) {
      this.onerror?.(err);
    }
    simulateDrop(code = 1006, reason = "network drop") {
      if (this.readyState === 3) return;
      this.readyState = 3;
      this.onclose?.(new FakeCloseEvent("close", { code, reason, wasClean: false }));
    }
  }

  class FakeXMLHttpRequest {
    constructor() {
      this.id = ++xhrSeq;
      this.readyState = 0;
      this.status = 0;
      this.responseText = "";
      this.timeout = 0;
      this.aborted = false;
      this.startedAt = now;
      this.endedAt = null;
      this.method = null;
      this.url = null;
      this.headers = {};
      this.onerror = null;
      this.ontimeout = null;
      this.onreadystatechange = null;
    }
    open(method, url) {
      this.method = method;
      this.url = url;
      this.readyState = 1;
    }
    setRequestHeader(k, v) {
      this.headers[k] = v;
    }
    send(body) {
      this.body = body;
      xhrRequests.push(this);
      xhrBehavior?.onSend?.(this, schedule);
    }
    respondJSON(status, bodyObj) {
      if (this.aborted || this.readyState === 4) return;
      this.status = status;
      this.responseText = JSON.stringify(bodyObj);
      this.readyState = 4;
      this.endedAt = now;
      this.onreadystatechange?.();
    }
    failNetwork() {
      if (this.aborted || this.readyState === 4) return;
      this.status = 0;
      this.responseText = "";
      this.readyState = 4;
      this.endedAt = now;
      this.onerror?.();
      this.onreadystatechange?.();
    }
    abort() {
      if (this.readyState === 4 || this.aborted) return;
      this.aborted = true;
      this.readyState = 4;
      this.endedAt = now;
    }
  }

  globalThis.CloseEvent = FakeCloseEvent;
  globalThis.WebSocket = FakeWebSocket;
  globalThis.XMLHttpRequest = FakeXMLHttpRequest;
  globalThis.sessionStorage = storage;
  globalThis.setTimeout = schedule;
  globalThis.clearTimeout = cancel;
  Date.now = () => now;

  const restore = () => {
    timers.clear();
    globalThis.WebSocket = prevGlobals.WebSocket;
    globalThis.XMLHttpRequest = prevGlobals.XMLHttpRequest;
    globalThis.CloseEvent = prevGlobals.CloseEvent;
    globalThis.sessionStorage = prevGlobals.sessionStorage;
    globalThis.setTimeout = prevGlobals.setTimeout;
    globalThis.clearTimeout = prevGlobals.clearTimeout;
    Date.now = prevGlobals.DateNow;
  };
  t.after(restore);

  return { storage, wsInstances, xhrRequests, tick, schedule, restore };
}

test("slow cross-border WebSocket handshake (3.4s) stays on WebSocket without falling back to LongPoll", (t) => {
  const h = createPhoenixHarness(t, {
    wsBehavior: {
      onConnect(ws, schedule) {
        schedule(() => ws.simulateOpen(), 3400);
      },
      onSend(ws, raw, schedule) {
        const [joinRef, ref, topic, event] = JSON.parse(raw);
        if (topic === "phoenix" && event === "heartbeat") {
          schedule(() => {
            ws.simulateMessage([joinRef, ref, "phoenix", "phx_reply", { status: "ok", response: {} }]);
          }, 400);
        }
      },
    },
  });

  const opts = liveSocketOptions({ csrfToken: "tok", hooks: {}, storage: h.storage });
  assert.equal(opts.longPollFallbackMs, LONG_POLL_FALLBACK_MS);

  const socket = new Socket("/dash/live", { ...opts, sessionStorage: h.storage });
  socket.connect();

  h.tick(3400);
  assert.equal(socket.isConnected(), true);
  assert.notEqual(socket.transport, LongPoll);

  h.tick(400);
  assert.equal(socket.primaryPassedHealthCheck, true);

  // Advance well past the 10s fallback window: must remain on WebSocket.
  h.tick(12_000);
  assert.notEqual(socket.transport, LongPoll);
  assert.equal(h.xhrRequests.length, 0);
  assert.equal(h.storage.getItem("phx:fallback:LongPoll"), null);

  socket.disconnect();
});

test("page reload clears phx:fallback:* memory and retries WebSocket while preserving other phx keys", (t) => {
  const storage = createMemoryStorage({
    "phx:fallback:LongPoll": "true",
    "phx:fallback:minifiedLP": "true",
    "phx:live-view:history-position": "4",
    "phx:live-view:debug": "false",
  });

  const h = createPhoenixHarness(t, {
    storage,
    wsBehavior: {
      onConnect(ws, schedule) {
        schedule(() => ws.simulateOpen(), 200);
      },
      onSend(ws, raw, schedule) {
        const [joinRef, ref, topic, event] = JSON.parse(raw);
        if (topic === "phoenix" && event === "heartbeat") {
          schedule(() => {
            ws.simulateMessage([joinRef, ref, "phoenix", "phx_reply", { status: "ok", response: {} }]);
          }, 100);
        }
      },
    },
  });

  const opts = liveSocketOptions({ csrfToken: "tok", hooks: {}, storage: h.storage });
  assert.equal(h.storage.getItem("phx:fallback:LongPoll"), null);
  assert.equal(h.storage.getItem("phx:fallback:minifiedLP"), null);
  assert.equal(h.storage.getItem("phx:live-view:history-position"), "4");
  assert.equal(h.storage.getItem("phx:live-view:debug"), "false");

  const socket = new Socket("/dash/live", { ...opts, sessionStorage: h.storage });
  socket.connect();

  h.tick(350);
  assert.equal(socket.isConnected(), true);
  assert.notEqual(socket.transport, LongPoll);
  assert.equal(h.wsInstances.length, 1);
  assert.equal(h.xhrRequests.length, 0);

  socket.disconnect();
});

test("genuinely blocked WebSocket still falls back to LongPoll and connects", (t) => {
  const h = createPhoenixHarness(t, {
    wsBehavior: {
      onConnect(ws, schedule) {
        schedule(() => ws.simulateError(new Error("blocked")), 50);
      },
    },
    xhrBehavior: {
      onSend(xhr, schedule) {
        if (!new URL(xhr.url).searchParams.get("token")) {
          schedule(() => xhr.respondJSON(200, { status: 410, token: "lp-tok-1" }), 100);
        }
      },
    },
  });

  const opts = liveSocketOptions({ csrfToken: "tok", hooks: {}, storage: h.storage });
  const socket = new Socket("/dash/live", { ...opts, sessionStorage: h.storage });
  socket.connect();

  h.tick(200);
  assert.equal(socket.transport, LongPoll);
  assert.equal(socket.isConnected(), true);
  assert.ok(h.xhrRequests.length >= 1);

  socket.disconnect();
});

test("silently blackholed WebSocket falls back to LongPoll after 10s threshold", (t) => {
  const h = createPhoenixHarness(t, {
    wsBehavior: {
      // Never opens and never errors.
      onConnect() {},
    },
    xhrBehavior: {
      onSend(xhr, schedule) {
        if (!new URL(xhr.url).searchParams.get("token")) {
          schedule(() => xhr.respondJSON(200, { status: 410, token: "lp-tok-timeout" }), 100);
        }
      },
    },
  });

  const opts = liveSocketOptions({ csrfToken: "tok", hooks: {}, storage: h.storage });
  const socket = new Socket("/dash/live", { ...opts, sessionStorage: h.storage });
  socket.connect();

  // At 9.9s, still waiting on WebSocket.
  h.tick(9900);
  assert.notEqual(socket.transport, LongPoll);
  assert.equal(h.xhrRequests.length, 0);

  // Past 10s, falls back to LongPoll and establishes connection.
  h.tick(300);
  assert.equal(socket.transport, LongPoll);
  assert.equal(socket.isConnected(), true);

  socket.disconnect();
});

test("LongPoll high-latency (410ms) reconnect after disconnect avoids consecutive abort storm", (t) => {
  function runScenario(socketOpts) {
    let phase = "initial";
    const h = createPhoenixHarness(t, {
      xhrBehavior: {
        onSend(xhr, schedule) {
          const hasToken = Boolean(new URL(xhr.url).searchParams.get("token"));
          if (phase === "initial") {
            if (!hasToken) {
              schedule(() => xhr.respondJSON(200, { status: 410, token: "tok-1" }), 50);
            } else {
              // Active long-poll request fails once due to network drop.
              phase = "reconnecting";
              schedule(() => xhr.failNetwork(), 100);
            }
          } else if (phase === "reconnecting") {
            // Subsequent reconnect handshakes take 410ms RTT.
            if (!hasToken) {
              schedule(() => {
                if (!xhr.aborted) {
                  phase = "connected";
                  xhr.respondJSON(200, { status: 410, token: "tok-2" });
                }
              }, 410);
            }
          }
        },
      },
    });

    const socket = new Socket("/dash/live", {
      transport: LongPoll,
      sessionStorage: h.storage,
      ...socketOpts,
    });
    socket.connect();

    // Advance enough virtual time for initial open -> drop -> reconnect completion.
    h.tick(3500);
    const reconnectXhrs = h.xhrRequests.slice(2);
    const abortedReconnects = reconnectXhrs.filter((r) => r.aborted);
    const abortedDurations = abortedReconnects.map((r) => r.endedAt - r.startedAt);
    const connected = socket.isConnected();
    socket.disconnect();
    h.restore();
    return { reconnectXhrs, abortedReconnects, abortedDurations, connected };
  }

  // Control: Phoenix's default reconnectAfterMs (10/50/100/150/200/250ms) aborts
  // 410ms reconnect attempts at 50/100/150/200/250ms in a row.
  const defaultRun = runScenario({});
  assert.deepEqual(defaultRun.abortedDurations, [50, 100, 150, 200, 250]);

  // Fixed config: first reconnect at 1500ms completes its 410ms handshake cleanly
  // with zero aborted reconnect requests.
  const fixedOpts = liveSocketOptions({ csrfToken: "tok", hooks: {}, storage: createMemoryStorage() });
  const fixedRun = runScenario({ reconnectAfterMs: fixedOpts.reconnectAfterMs });
  assert.equal(fixedRun.connected, true);
  assert.equal(fixedRun.abortedReconnects.length, 0);
  assert.equal(
    fixedRun.reconnectXhrs.filter((r) => !new URL(r.url).searchParams.get("token")).length,
    1,
    "expected reconnect to succeed on the first attempt",
  );
});

test("normal WebSocket disconnect reconnects cleanly and rejoins LiveView channel", (t) => {
  let joins = 0;

  const h = createPhoenixHarness(t, {
    wsBehavior: {
      onConnect(ws, schedule) {
        schedule(() => ws.simulateOpen(), 50);
      },
      onSend(ws, raw, schedule) {
        const [joinRef, ref, topic, event] = JSON.parse(raw);
        if (topic === "phoenix" && event === "heartbeat") {
          schedule(() => {
            ws.simulateMessage([joinRef, ref, "phoenix", "phx_reply", { status: "ok", response: {} }]);
          }, 20);
        } else if (topic === "lv:phx-dash" && event === "phx_join") {
          joins++;
          schedule(() => {
            ws.simulateMessage([joinRef, ref, topic, "phx_reply", { status: "ok", response: { rendered: {} } }]);
          }, 20);
        }
      },
    },
  });

  const opts = liveSocketOptions({ csrfToken: "tok", hooks: {}, storage: h.storage });
  const socket = new Socket("/dash/live", { ...opts, sessionStorage: h.storage });
  socket.connect();

  const channel = socket.channel("lv:phx-dash", {});
  let joinReplies = 0;
  channel.join().receive("ok", () => {
    joinReplies++;
  });

  h.tick(150);
  assert.equal(socket.isConnected(), true);
  assert.equal(joins, 1);
  assert.equal(joinReplies, 1);

  // Drop the active WebSocket abruptly.
  h.wsInstances[0].simulateDrop(1006, "abnormal closure");
  assert.equal(socket.isConnected(), false);
  assert.equal(channel.isErrored(), true);

  // Before the 1500ms first backoff fires, no reconnect WS is opened yet.
  h.tick(1400);
  assert.equal(h.wsInstances.length, 1);

  // At 1500ms + handshake + join reply, WS reconnects and channel rejoins automatically.
  h.tick(300);
  assert.equal(h.wsInstances.length, 2);
  assert.notEqual(socket.transport, LongPoll);
  assert.equal(socket.isConnected(), true);
  assert.equal(channel.isJoined(), true);
  assert.equal(joins, 2);

  socket.disconnect();
});

test("reconnectAfterMs matches configured backoff schedule and caps at 8000ms", () => {
  assert.deepEqual(
    [1, 2, 3, 4, 5, 6, 10].map((tries) => reconnectAfterMs(tries)),
    [...RECONNECT_BACKOFF_MS, 8000, 8000],
  );
  // clearFallbackMemory safely handles missing or throwing storage objects.
  clearFallbackMemory(null);
  clearFallbackMemory({
    get length() {
      throw new Error("SecurityError");
    },
    key() {
      return null;
    },
  });
});
