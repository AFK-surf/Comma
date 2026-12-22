// Browser Station Mesh bridge for Pion comma_web:
// - Why this does not import TypeScript `@comma/mesh`: `comma_web` ships as pure Pion wasm32 + zero-bundler static
//   ES modules (`build-web.sh` runs no Vite/esbuild bundle step). This adapter reuses the prebuilt Rust
//   `comma_mesh_wasm` binary directly and implements the `comma/mesh/1` framing and Salix WebSocket relay protocol
//   with injectable `loadWasm` / `WebSocket` options for standalone Node unit tests.
// - Lazily loads ./mesh/comma_mesh_wasm.js + comma_mesh_wasm_bg.wasm on first Effect::MeshOpen (zero initial-load cost).
// - Keeps the Ed25519 endpoint secret key strictly in memory (never persisted to IndexedDB/localStorage).
// - Implements the Salix WebSocket relay carrier (comma-salix-relay-v1) and the comma/mesh/1 framed QUIC protocol
//   for MeshOpen / MeshAsk / MeshStream / MeshCancel / MeshReset / MeshCarry / MeshUncarry.

const MESH_CHANNEL = "comma.mesh";
const MESH_ALPN_BYTES = new TextEncoder().encode("comma/mesh/1");
const MAX_FRAME_BYTES = 64 * 1024;
// Aligned with comma_mesh/src/exchange.pion (4 MiB buffered ask response limit, error code `frame_too_large`).
const MAX_RESPONSE_BYTES = 4 * 1024 * 1024;
const MAX_UNWRITTEN = 128 * 1024;
const MAX_ROUTES = 4096;
const RELAY_OPEN_TIMEOUT_MS = 30_000;
const RELAY_PING_MS = 60_000;
const RELAY_FRAME_DATA = 1;

const CloseCode = { done: 0, unauthorized: 1, protocol: 2 };
const StreamCode = { cancelled: 1, protocol: 2 };

const enc = new TextEncoder();
const dec = new TextDecoder("utf-8", { fatal: true });

class RefusedError extends Error {
  constructor(code, message) {
    super(message || code);
    this.code = code || "refused";
  }
}

class MeshFailError extends Error {
  constructor(code, message) {
    super(message || code);
    this.code = code || "disconnected";
  }
}

function bytesToHex(bytes) {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

function hexToBytes(hex) {
  if (typeof hex !== "string" || hex.length === 0 || hex.length % 2 !== 0) return null;
  if (!/^[0-9a-fA-F]+$/.test(hex)) return null;
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

function bytesToBase64(bytes) {
  let bin = "";
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin);
}

function encodeFrame(obj) {
  const json = enc.encode(JSON.stringify(obj));
  if (json.length > MAX_FRAME_BYTES) {
    throw new MeshFailError("protocol", "frame_too_large");
  }
  const out = new Uint8Array(4 + json.length);
  new DataView(out.buffer).setUint32(0, json.length);
  out.set(json, 4);
  return out;
}

class FrameReader {
  constructor(stream) {
    this._stream = stream;
    this._buf = new Uint8Array(0);
    this._ended = false;
  }

  async _fill() {
    if (this._ended) return false;
    const chunk = await this._stream.read();
    if (chunk === null || chunk === undefined) {
      this._ended = true;
      return false;
    }
    const u8 = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk);
    if (u8.length === 0) return true;
    const next = new Uint8Array(this._buf.length + u8.length);
    next.set(this._buf);
    next.set(u8, this._buf.length);
    this._buf = next;
    return true;
  }

  async frame() {
    while (this._buf.length < 4) {
      if (!(await this._fill())) {
        if (this._buf.length === 0) return null;
        throw new MeshFailError("protocol", "stream ended inside frame header");
      }
    }
    const len = new DataView(this._buf.buffer, this._buf.byteOffset, this._buf.byteLength).getUint32(0);
    if (len > MAX_FRAME_BYTES) {
      throw new MeshFailError("protocol", "frame_too_large");
    }
    while (this._buf.length < 4 + len) {
      if (!(await this._fill())) {
        throw new MeshFailError("protocol", "stream ended inside frame body");
      }
    }
    const slice = this._buf.subarray(4, 4 + len);
    this._buf = this._buf.slice(4 + len);
    let parsed;
    try {
      parsed = JSON.parse(dec.decode(slice));
    } catch {
      throw new MeshFailError("protocol", "frame is not valid JSON");
    }
    if (!parsed || typeof parsed !== "object" || typeof parsed.type !== "string") {
      throw new MeshFailError("protocol", "frame has no type");
    }
    return parsed;
  }

  async *body() {
    if (this._buf.length > 0) {
      const first = this._buf;
      this._buf = new Uint8Array(0);
      yield first;
    }
    while (!this._ended) {
      const chunk = await this._stream.read();
      if (chunk === null || chunk === undefined) {
        this._ended = true;
      } else {
        const u8 = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk);
        if (u8.length > 0) yield u8;
      }
    }
  }
}

function sanitizeRelayError(raw, url, ticket) {
  let msg = String(raw || "relay_closed");
  if (ticket) msg = msg.split(ticket).join("<redacted>");
  if (url) msg = msg.split(url).join("<redacted>");
  const qIdx = msg.indexOf("?ticket=");
  if (qIdx >= 0) msg = msg.slice(0, qIdx);
  return msg.slice(0, 200) || "relay_closed";
}

function validateReplyHeaders(raw) {
  if (raw === undefined) return [];
  if (!Array.isArray(raw) || raw.length > 128) {
    throw new MeshFailError("protocol", "invalid reply headers");
  }
  const out = [];
  for (const h of raw) {
    if (!Array.isArray(h) || h.length !== 2 || typeof h[0] !== "string" || typeof h[1] !== "string") {
      throw new MeshFailError("protocol", "invalid reply header entry");
    }
    out.push([h[0], h[1]]);
  }
  return out;
}

function normalizeRequestHeaders(raw) {
  if (!Array.isArray(raw) || raw.length > 128) return [];
  const out = [];
  for (const h of raw) {
    if (Array.isArray(h) && h.length === 2 && typeof h[0] === "string" && typeof h[1] === "string") {
      out.push([h[0], h[1]]);
    }
  }
  return out;
}

export function createMeshBridge(getHost, options = {}) {
  const WebSocketCtor = options.WebSocket || globalThis.WebSocket;
  const WS_OPEN = typeof WebSocketCtor?.OPEN === "number" ? WebSocketCtor.OPEN : 1;
  const loadWasmModule =
    typeof options.loadWasm === "function"
      ? options.loadWasm
      : async () => {
          const mod = await import("./mesh/comma_mesh_wasm.js");
          await mod.default();
          return mod;
        };

  let wasmPromise = null;
  let endpoint = null;
  let endpointKeyHex = "";
  let openingPromise = null;
  let pumpRunning = false;

  // linkKey ("station@ws") -> PeerLink state
  const links = new Map();
  // reqId -> { aborted, cancel() }
  const inflight = new Map();
  // carryId -> CarryState
  const carries = new Map();
  // peerHex -> CarryState (learned from incoming Salix relay packets)
  const routes = new Map();

  function post(meta, bytes) {
    const host = getHost?.();
    if (!host || typeof host.post !== "function") return;
    if (bytes && bytes.byteLength > 0) {
      host.post(MESH_CHANNEL, JSON.stringify(meta), bytes);
    } else {
      host.post(MESH_CHANNEL, JSON.stringify(meta));
    }
  }

  function rememberRoute(peerHex, carry) {
    if (routes.has(peerHex)) {
      routes.delete(peerHex);
    } else if (routes.size >= MAX_ROUTES) {
      const oldest = routes.keys().next().value;
      if (oldest !== undefined) routes.delete(oldest);
    }
    routes.set(peerHex, carry);
  }

  function dropCarryRoutes(carry) {
    for (const [peer, c] of routes.entries()) {
      if (c === carry) routes.delete(peer);
    }
  }

  function sendRelayPacket(carry, toBytes, data) {
    const ws = carry.ws;
    if (!carry.registered || carry.closed || ws.readyState !== WS_OPEN) return false;
    if (ws.bufferedAmount > MAX_UNWRITTEN) return false;
    const frame = new Uint8Array(1 + 32 + data.length);
    frame[0] = RELAY_FRAME_DATA;
    frame.set(toBytes, 1);
    frame.set(data, 33);
    try {
      ws.send(frame);
      return true;
    } catch {
      return false;
    }
  }

  async function pumpRelayOutgoing(ep) {
    if (pumpRunning) return;
    pumpRunning = true;
    try {
      while (endpoint === ep) {
        const batch = await ep.relayOutgoing(64);
        if (!batch || batch.length === 0) break;
        for (const pkt of batch) {
          if (!pkt || typeof pkt.to !== "string" || !(pkt.data instanceof Uint8Array)) continue;
          const toBytes = hexToBytes(pkt.to);
          if (!toBytes || toBytes.length !== 32) continue;
          const routed = routes.get(pkt.to);
          if (routed && sendRelayPacket(routed, toBytes, pkt.data)) {
            continue;
          }
          for (const carry of carries.values()) {
            sendRelayPacket(carry, toBytes, pkt.data);
          }
        }
      }
    } catch {
      // Endpoint closed or relay pump ended.
    } finally {
      pumpRunning = false;
    }
  }

  async function ensureWasm() {
    if (!wasmPromise) {
      wasmPromise = loadWasmModule().catch((e) => {
        wasmPromise = null;
        throw e;
      });
    }
    return wasmPromise;
  }

  async function open(spec) {
    const id = Number(spec?.id ?? -1);
    if (id < 0) return;
    if (endpoint) {
      post({ kind: "opened", id, ok: true, node_id: endpoint.id(), key_hex: endpointKeyHex });
      return;
    }
    if (openingPromise) {
      try {
        await openingPromise;
        if (endpoint) {
          post({ kind: "opened", id, ok: true, node_id: endpoint.id(), key_hex: endpointKeyHex });
          return;
        }
      } catch {
        // Fall through to report unavailable.
      }
    }
    const run = (async () => {
      let mod;
      try {
        mod = await ensureWasm();
      } catch {
        throw new MeshFailError("unavailable", "mesh wasm module unavailable");
      }
      let keyBytes = hexToBytes(spec?.key_hex);
      if (!keyBytes || keyBytes.length !== 32) {
        keyBytes = new Uint8Array(32);
        crypto.getRandomValues(keyBytes);
      }
      const keyHex = bytesToHex(keyBytes);
      const relayUrls = Array.isArray(spec?.relays)
        ? spec.relays.filter((r) => typeof r === "string" && r.length > 0)
        : [];
      const routePolicy = typeof spec?.policy === "string" && spec.policy ? spec.policy : undefined;
      const bindOpts = {
        secretKey: keyBytes,
        relayUrls,
        salixRelay: true,
        ...(routePolicy ? { routePolicy } : {}),
      };
      const ep = await mod.bind(bindOpts);
      endpoint = ep;
      endpointKeyHex = keyHex;
      pumpRelayOutgoing(ep);
      return ep;
    })();
    openingPromise = run;
    try {
      const ep = await run;
      post({ kind: "opened", id, ok: true, node_id: ep.id(), key_hex: endpointKeyHex });
    } catch (e) {
      const msg = e instanceof MeshFailError ? e.code : "unavailable";
      post({ kind: "opened", id, ok: false, error: msg });
    } finally {
      if (openingPromise === run) openingPromise = null;
    }
  }

  function closePeerLink(linkKey, linkObj, code = CloseCode.done, reason = "done") {
    if (!linkObj || linkObj.closed) return;
    linkObj.closed = true;
    if (links.get(linkKey) === linkObj) {
      links.delete(linkKey);
    }
    try {
      linkObj.conn?.close(code, reason);
    } catch {}
  }

  async function dialPeerLink(linkKey, req) {
    if (!endpoint) throw new MeshFailError("unavailable", "mesh endpoint not open");
    const addr = {
      id: req.station,
      relays: Array.isArray(req.relays) ? req.relays : [],
      ips: Array.isArray(req.ips) ? req.ips : [],
      salix: true,
    };
    let conn;
    try {
      conn = await endpoint.connect(addr, MESH_ALPN_BYTES);
    } catch (e) {
      throw new MeshFailError("unreachable", String(e?.message || e || "connect failed"));
    }
    if (typeof conn.remoteId === "function" && conn.remoteId() !== req.station) {
      try {
        conn.close(CloseCode.protocol, "remote id mismatch");
      } catch {}
      throw new MeshFailError("protocol", "remote endpoint id mismatch");
    }
    let ctrl;
    try {
      ctrl = await conn.openBi();
      await ctrl.write(encodeFrame({ type: "hello", version: 1, credential: req.credential }));
      const reader = new FrameReader(ctrl);
      const reply = await reader.frame();
      if (!reply) {
        conn.close(CloseCode.protocol, "control stream closed");
        throw new MeshFailError("disconnected", "control stream closed");
      }
      if (reply.type === "refused") {
        conn.close(CloseCode.unauthorized, reply.message || "refused");
        throw new RefusedError(String(reply.code || "refused"), String(reply.message || "refused"));
      }
      if (reply.type !== "welcome") {
        conn.close(CloseCode.protocol, "expected welcome");
        throw new MeshFailError("protocol", "expected welcome frame");
      }
      const linkObj = {
        conn,
        ctrl,
        reader,
        credential: req.credential,
        closed: false,
        ctrlQueue: Promise.resolve(),
      };
      conn.closed().then(
        () => closePeerLink(linkKey, linkObj, CloseCode.done, "closed"),
        () => closePeerLink(linkKey, linkObj, CloseCode.done, "closed")
      );
      return linkObj;
    } catch (e) {
      try {
        conn.close(CloseCode.protocol, "handshake failed");
      } catch {}
      throw e;
    }
  }

  async function ensurePeerLink(req) {
    const linkKey = req.link;
    let entry = links.get(linkKey);
    if (!entry || entry.closed) {
      const pending = { closed: false, ready: null };
      pending.ready = dialPeerLink(linkKey, req).then(
        (linkObj) => {
          if (pending.closed) {
            closePeerLink(linkKey, linkObj, CloseCode.done, "reset");
            throw new MeshFailError("disconnected", "reset");
          }
          links.set(linkKey, linkObj);
          return linkObj;
        },
        (err) => {
          if (links.get(linkKey) === pending) links.delete(linkKey);
          throw err;
        }
      );
      links.set(linkKey, pending);
      return pending.ready;
    }
    const linkObj = entry.ready ? await entry.ready : entry;
    if (linkObj.closed) {
      return ensurePeerLink(req);
    }
    if (req.credential && req.credential !== linkObj.credential) {
      const renew = linkObj.ctrlQueue.then(async () => {
        if (linkObj.closed) throw new MeshFailError("disconnected", "link closed");
        if (req.credential === linkObj.credential) return;
        await linkObj.ctrl.write(encodeFrame({ type: "credential", credential: req.credential }));
        const reply = await linkObj.reader.frame();
        if (!reply) {
          closePeerLink(linkKey, linkObj, CloseCode.protocol, "control closed");
          throw new MeshFailError("disconnected", "control stream closed");
        }
        if (reply.type === "refused") {
          closePeerLink(linkKey, linkObj, CloseCode.unauthorized, reply.message || "refused");
          throw new RefusedError(String(reply.code || "refused"), String(reply.message || "refused"));
        }
        if (reply.type !== "renewed") {
          closePeerLink(linkKey, linkObj, CloseCode.protocol, "expected renewed");
          throw new MeshFailError("protocol", "expected renewed frame");
        }
        linkObj.credential = req.credential;
      });
      linkObj.ctrlQueue = renew.catch(() => {});
      await renew;
    }
    return linkObj;
  }

  async function runRequest(spec, isStream) {
    const id = Number(spec?.id ?? -1);
    if (id < 0) return;
    if (!endpoint) {
      post({ kind: "done", id, result: "failed", code: "unavailable", message: "mesh endpoint not open" });
      return;
    }

    const state = { aborted: false, timedOut: false, stream: null, timer: null };
    let streamFinished = false;
    const cleanup = () => {
      if (state.timer !== null) {
        clearTimeout(state.timer);
        state.timer = null;
      }
      if (inflight.get(id) === state) inflight.delete(id);
    };
    state.cancel = () => {
      if (state.aborted) return;
      state.aborted = true;
      cleanup();
      if (state.stream && !streamFinished) {
        streamFinished = true;
        state.stream.reset(StreamCode.cancelled).catch(() => {});
      }
    };
    inflight.set(id, state);

    const timeoutMs = Number(spec?.timeout_ms ?? 0);
    if (timeoutMs > 0) {
      state.timer = setTimeout(() => {
        if (state.aborted) return;
        state.aborted = true;
        state.timedOut = true;
        cleanup();
        if (state.stream && !streamFinished) {
          streamFinished = true;
          state.stream.reset(StreamCode.cancelled).catch(() => {});
        }
        post({ kind: "done", id, result: "failed", code: "timeout", message: "request timed out" });
      }, timeoutMs);
    }

    try {
      const existingBefore = links.get(spec.link);
      const wasReused = Boolean(existingBefore && !existingBefore.closed && !existingBefore.ready);
      let linkObj = await ensurePeerLink(spec);
      if (state.aborted) return;

      let s;
      try {
        s = await linkObj.conn.openBi();
      } catch (openErr) {
        if (!wasReused || state.aborted) throw openErr;
        // Reused connection may have gone stale; close once and redial.
        closePeerLink(spec.link, linkObj, CloseCode.done, "stale");
        linkObj = await ensurePeerLink(spec);
        if (state.aborted) return;
        s = await linkObj.conn.openBi();
      }
      if (state.aborted) {
        s.reset(StreamCode.cancelled).catch(() => {});
        return;
      }
      state.stream = s;

      const headers = normalizeRequestHeaders(spec.headers);
      await s.write(
        encodeFrame({
          type: "request",
          method: String(spec.method || "GET"),
          path: String(spec.path || "/"),
          headers,
        })
      );
      if (typeof spec.binary === "string") {
        await s.write(Uint8Array.from(atob(spec.binary), (c) => c.charCodeAt(0)));
      } else if (typeof spec.body === "string" && spec.body.length > 0) {
        await s.write(enc.encode(spec.body));
      }
      await s.finish();

      const reader = new FrameReader(s);
      const reply = await reader.frame();
      if (state.aborted) return;

      if (!reply) {
        streamFinished = true;
        s.reset(StreamCode.protocol).catch(() => {});
        cleanup();
        post({ kind: "done", id, result: "failed", code: "disconnected", message: "stream ended without reply" });
        return;
      }
      if (reply.type === "error") {
        streamFinished = true;
        cleanup();
        post({
          kind: "done",
          id,
          result: "failed",
          code: String(reply.code || "error"),
          message: String(reply.message || ""),
        });
        return;
      }
      if (
        reply.type !== "response" ||
        !Number.isInteger(reply.status) ||
        reply.status < 100 ||
        reply.status > 599
      ) {
        throw new MeshFailError("protocol", "invalid reply frame");
      }

      const respHeaders = validateReplyHeaders(reply.headers);
      if (isStream) {
        // Timeout covers only up to response head for streams.
        if (state.timer !== null) {
          clearTimeout(state.timer);
          state.timer = null;
        }
        post({ kind: "head", id, status: reply.status, headers: respHeaders });
        for await (const chunk of reader.body()) {
          if (state.aborted) return;
          post({ kind: "chunk", id }, chunk);
        }
        if (state.aborted) return;
        streamFinished = true;
        cleanup();
        post({ kind: "done", id, result: "answered", status: reply.status, headers: respHeaders });
      } else {
        const maxResponse = spec.method === "GET" && /^\/sessions\/[^/]+\/(files|parts)\?/.test(spec.path)
          ? 10_000_000 : MAX_RESPONSE_BYTES;
        const parts = [];
        let total = 0;
        for await (const chunk of reader.body()) {
          if (state.aborted) return;
          total += chunk.length;
          if (total > maxResponse) {
            streamFinished = true;
            s.reset(StreamCode.cancelled).catch(() => {});
            cleanup();
            post({ kind: "done", id, result: "failed", code: "frame_too_large", message: "response exceeds the byte limit" });
            return;
          }
          parts.push(chunk);
        }
        if (state.aborted) return;
        streamFinished = true;
        const body = new Uint8Array(total);
        let offset = 0;
        for (const p of parts) {
          body.set(p, offset);
          offset += p.length;
        }
        cleanup();
        post({ kind: "done", id, result: "answered", status: reply.status, headers: respHeaders }, body);
      }
    } catch (e) {
      if (state.aborted) return;
      if (state.stream && !streamFinished) {
        streamFinished = true;
        state.stream.reset(StreamCode.protocol).catch(() => {});
      }
      cleanup();
      if (e instanceof RefusedError) {
        post({ kind: "done", id, result: "refused", code: e.code, message: e.message });
      } else if (e instanceof MeshFailError) {
        post({ kind: "done", id, result: "failed", code: e.code, message: e.message });
      } else {
        post({
          kind: "done",
          id,
          result: "failed",
          code: "disconnected",
          message: String(e?.message || e || "mesh request failed"),
        });
      }
    }
  }

  function cancel(id) {
    const state = inflight.get(Number(id));
    if (state) state.cancel();
  }

  function reset() {
    for (const state of Array.from(inflight.values())) {
      state.cancel();
    }
    inflight.clear();
    for (const [linkKey, entry] of Array.from(links.entries())) {
      if (entry.ready) {
        entry.closed = true;
        links.delete(linkKey);
      } else {
        closePeerLink(linkKey, entry, CloseCode.done, "reset");
      }
    }
    links.clear();
    for (const cid of Array.from(carries.keys())) {
      uncarry(cid);
    }
    routes.clear();
  }

  function carry(spec) {
    const id = Number(spec?.id ?? -1);
    const url = String(spec?.url ?? "");
    const ticket = String(spec?.ticket ?? "");
    if (id < 0) return;
    if (!endpoint) {
      post({ kind: "carried", id, ok: false, error: "endpoint_not_open" });
      return;
    }
    if (!url || !ticket) {
      post({ kind: "carried", id, ok: false, error: "invalid_relay_args" });
      return;
    }

    const dotIdx = ticket.indexOf(".");
    const ticketId = dotIdx >= 0 ? ticket.slice(0, dotIdx) : ticket;
    const sep = url.includes("?") ? "&" : "?";
    const fullUrl = `${url}${sep}ticket=${encodeURIComponent(ticket)}`;

    let ws;
    try {
      ws = new WebSocketCtor(fullUrl);
      ws.binaryType = "arraybuffer";
    } catch (e) {
      post({ kind: "carried", id, ok: false, error: sanitizeRelayError(e?.message || "ws_open_failed", url, ticket) });
      return;
    }

    const state = {
      id,
      ws,
      registered: false,
      closed: false,
      uncarried: false,
      openTimer: null,
      pingTimer: null,
    };
    carries.set(id, state);

    const stopTimers = () => {
      if (state.openTimer !== null) {
        clearTimeout(state.openTimer);
        state.openTimer = null;
      }
      if (state.pingTimer !== null) {
        clearInterval(state.pingTimer);
        state.pingTimer = null;
      }
    };

    const finishClosed = (reason) => {
      if (state.closed) return;
      state.closed = true;
      stopTimers();
      if (carries.get(id) === state) carries.delete(id);
      dropCarryRoutes(state);
      if (state.uncarried) return;
      if (state.registered) {
        post({ kind: "carry_ended", id });
      } else {
        post({ kind: "carried", id, ok: false, error: sanitizeRelayError(reason, url, ticket) });
      }
    };

    state.openTimer = setTimeout(() => {
      if (state.registered || state.closed) return;
      try {
        ws.close(1000, "timeout");
      } catch {}
      finishClosed("relay_timeout");
    }, RELAY_OPEN_TIMEOUT_MS);

    ws.onmessage = (ev) => {
      if (state.closed || state.uncarried) return;
      if (ev.data instanceof ArrayBuffer) {
        if (!state.registered || !endpoint) return;
        const buf = new Uint8Array(ev.data);
        if (buf.length <= 33 || buf[0] !== RELAY_FRAME_DATA) return;
        const fromHex = bytesToHex(buf.subarray(1, 33));
        rememberRoute(fromHex, state);
        try {
          endpoint.relayIncoming(fromHex, buf.subarray(33));
        } catch {}
        return;
      }
      if (typeof ev.data !== "string") return;
      if (ev.data === "pong") return;
      if (ev.data === "ping") {
        try {
          ws.send("pong");
        } catch {}
        return;
      }
      // Once registered, ignore all text control frames (including any repeated challenge).
      if (state.registered) return;
      let msg;
      try {
        msg = JSON.parse(ev.data);
      } catch {
        return;
      }
      if (!msg || typeof msg !== "object") return;
      if (msg.type === "challenge" && typeof msg.challenge === "string") {
        if (!endpoint) return;
        try {
          const proof = endpoint.sign(enc.encode(`comma-salix-relay-v1:${ticketId}:${msg.challenge}`));
          ws.send(
            JSON.stringify({
              type: "register",
              endpoint_id: endpoint.id(),
              signature: bytesToBase64(proof instanceof Uint8Array ? proof : new Uint8Array(proof)),
            })
          );
        } catch (e) {
          try {
            ws.close(1000, "sign_failed");
          } catch {}
          finishClosed(e?.message || "sign_failed");
        }
        return;
      }
      if (msg.type === "registered") {
        state.registered = true;
        if (state.openTimer !== null) {
          clearTimeout(state.openTimer);
          state.openTimer = null;
        }
        state.pingTimer = setInterval(() => {
          if (ws.readyState === WS_OPEN) {
            try {
              ws.send("ping");
            } catch {}
          }
        }, RELAY_PING_MS);
        post({ kind: "carried", id, ok: true });
        return;
      }
      if (msg.type === "error") {
        const why = msg.message || msg.code || "relay_error";
        try {
          ws.close(1000, "error");
        } catch {}
        finishClosed(why);
      }
    };

    ws.onerror = () => {
      finishClosed("relay_socket_error");
    };

    ws.onclose = (ev) => {
      finishClosed(ev?.reason || (ev?.code ? `relay_closed_${ev.code}` : "relay_closed"));
    };
  }

  function uncarry(id) {
    const state = carries.get(Number(id));
    if (!state) return;
    state.uncarried = true;
    state.closed = true;
    if (state.openTimer !== null) {
      clearTimeout(state.openTimer);
      state.openTimer = null;
    }
    if (state.pingTimer !== null) {
      clearInterval(state.pingTimer);
      state.pingTimer = null;
    }
    carries.delete(Number(id));
    dropCarryRoutes(state);
    try {
      state.ws.close(1000, "done");
    } catch {}
  }

  return {
    open,
    ask: (spec) => runRequest(spec, false),
    stream: (spec) => runRequest(spec, true),
    cancel,
    reset,
    carry,
    uncarry,
    getEndpointId: () => (endpoint ? endpoint.id() : ""),
  };
}
