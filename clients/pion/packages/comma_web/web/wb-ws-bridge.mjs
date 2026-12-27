// Browser Whiteboard Realtime WebSocket bridge for Pion `comma_web`:
// - Translates `__wb_ws_open` / `__wb_ws_send` / `__wb_ws_close` from `wb_ws_web.pion` into real browser
//   `new WebSocket(url, [protocol])` connections.
// - Posts `opened` / `frame` / `closed` events back on the `comma.wb_ws` channel and wakes Invar's frame loop.
// - Injectable `WebSocket` constructor in `options` enables standalone `node --test` unit testing.

const WB_WS_CHANNEL = "comma.wb_ws";

function isLoopbackHost(hostname) {
  return hostname === "127.0.0.1" || hostname === "localhost" || hostname === "::1" || hostname === "[::1]";
}

function isAllowedWsUrl(rawUrl) {
  if (typeof rawUrl !== "string") return false;
  const trimmed = rawUrl.trim();
  if (!trimmed) return false;
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    return false;
  }
  if (parsed.username || parsed.password) return false;
  if (parsed.protocol === "wss:") return true;
  // nosem: javascript.lang.security.detect-insecure-websocket -- refuses ws: to any host except loopback
  if (parsed.protocol === "ws:" && isLoopbackHost(parsed.hostname)) return true;
  return false;
}

export function createWbWsBridge(getHost, options = {}) {
  const WebSocketCtor = options.WebSocket || globalThis.WebSocket;
  const WS_OPEN = typeof WebSocketCtor?.OPEN === "number" ? WebSocketCtor.OPEN : 1;
  const sockets = new Map();

  const post = (payload) => {
    const host = typeof getHost === "function" ? getHost() : null;
    host?.post?.(WB_WS_CHANNEL, JSON.stringify(payload));
    host?.requestFrame?.();
  };

  function open(spec) {
    const id = Number(spec?.id ?? -1);
    const url = typeof spec?.url === "string" ? spec.url.trim() : "";
    const protocol = typeof spec?.protocol === "string" ? spec.protocol.trim() : "";
    if (!Number.isInteger(id) || id < 0) return false;
    if (typeof WebSocketCtor !== "function") {
      post({ kind: "closed", id, code: 0, reason: "websocket_unavailable" });
      return true;
    }
    if (!isAllowedWsUrl(url)) {
      post({ kind: "closed", id, code: 0, reason: "untrusted_ws_url" });
      return true;
    }
    // Close any previous socket under the same id.
    close(id);

    let ws;
    try {
      ws = protocol ? new WebSocketCtor(url, [protocol]) : new WebSocketCtor(url);
    } catch {
      post({ kind: "closed", id, code: 0, reason: "connect_failed" });
      return true;
    }

    const entry = { ws, closed: false };
    sockets.set(id, entry);

    const emitClosed = (code, reason) => {
      if (entry.closed) return;
      entry.closed = true;
      if (sockets.get(id) === entry) {
        sockets.delete(id);
      }
      post({ kind: "closed", id, code: Number(code) || 0, reason: typeof reason === "string" ? reason : "" });
    };

    const onOpen = () => {
      if (entry.closed || sockets.get(id) !== entry) return;
      post({ kind: "opened", id });
    };
    const onMessage = (ev) => {
      if (entry.closed || sockets.get(id) !== entry) return;
      if (typeof ev?.data === "string") {
        post({ kind: "frame", id, text: ev.data });
      }
    };
    const onError = () => {
      // Wait for close if browser emits close after error; if socket never opened and stays closing/closed, close event fires.
    };
    const onClose = (ev) => {
      emitClosed(ev?.code ?? 1006, ev?.reason ?? "");
    };

    if (typeof ws.addEventListener === "function") {
      ws.addEventListener("open", onOpen);
      ws.addEventListener("message", onMessage);
      ws.addEventListener("error", onError);
      ws.addEventListener("close", onClose);
    } else {
      ws.onopen = onOpen;
      ws.onmessage = onMessage;
      ws.onerror = onError;
      ws.onclose = onClose;
    }
    return true;
  }

  function send(spec) {
    const id = Number(spec?.id ?? -1);
    const text = typeof spec?.text === "string" ? spec.text : "";
    const entry = sockets.get(id);
    if (!entry || entry.closed) return false;
    if (entry.ws.readyState !== WS_OPEN) return false;
    try {
      entry.ws.send(text);
      return true;
    } catch {
      return false;
    }
  }

  function close(id) {
    const numId = Number(id);
    const entry = sockets.get(numId);
    if (!entry) return;
    entry.closed = true;
    sockets.delete(numId);
    try {
      entry.ws.close(1000, "client_close");
    } catch {
      try {
        entry.ws.close();
      } catch {}
    }
  }

  function closeAll() {
    for (const id of Array.from(sockets.keys())) {
      close(id);
    }
  }

  return { open, send, close, closeAll };
}
