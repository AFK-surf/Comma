// Salix dashboard LiveSocket transport configuration.
//
// Cross-border WebSocket handshakes through Cloudflare can exceed Phoenix's
// 2.5s default fallback threshold. Once Phoenix falls back to LongPoll, it
// memorizes `phx:fallback:*` in sessionStorage, and Phoenix 1.7.26's default
// reconnect backoff (10/50/100/150/200/250ms) aborts in-flight LongPoll
// reconnect XHRs whenever RTT exceeds those intervals because Socket.teardown()
// re-arms reconnectTimer through LongPoll.close().

export const LONG_POLL_FALLBACK_MS = 10_000;
export const RECONNECT_BACKOFF_MS = [1500, 2000, 3000, 5000, 8000];
export const FALLBACK_STORAGE_PREFIX = "phx:fallback:";

export function reconnectAfterMs(tries) {
  return RECONNECT_BACKOFF_MS[tries - 1] ?? RECONNECT_BACKOFF_MS[RECONNECT_BACKOFF_MS.length - 1];
}

function readDefaultStorage() {
  try {
    return globalThis.window?.sessionStorage ?? null;
  } catch {
    return null;
  }
}

export function clearFallbackMemory(storage = readDefaultStorage()) {
  if (!storage) return;
  try {
    if (typeof storage.length !== "number" || typeof storage.key !== "function") {
      return;
    }
    const keys = [];
    for (let i = 0; i < storage.length; i++) {
      const key = storage.key(i);
      if (key && key.startsWith(FALLBACK_STORAGE_PREFIX)) {
        keys.push(key);
      }
    }
    for (const key of keys) {
      storage.removeItem(key);
    }
  } catch {
    // Ignore storage access errors in restricted browser contexts.
  }
}

export function liveSocketOptions({ csrfToken, hooks, storage = readDefaultStorage() } = {}) {
  clearFallbackMemory(storage);
  return {
    longPollFallbackMs: LONG_POLL_FALLBACK_MS,
    reconnectAfterMs,
    params: { _csrf_token: csrfToken },
    hooks,
  };
}
