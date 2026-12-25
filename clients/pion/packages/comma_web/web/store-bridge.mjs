// Browser runtime bridge for Pion comma_web:
// 1. IndexedDB key-value store ("comma-web-store-v1" / "kv") hydrated before Wasm boot under an explicit
//    non-credential key allowlist, with one-time migration from React Web localStorage["comma.client-settings"].
// 2. BroadcastChannel ("comma-web-sync-v1") cross-tab session & settings sync + focus/online/pageshow reconcile.
// 3. Optional PostHog capture delivery via sendBeacon / keepalive fetch when configured.

const DB_NAME = "comma-web-store-v1";
const DB_VERSION = 1;
const STORE_NAME = "kv";
const CHANNEL_NAME = "comma-web-sync-v1";
const SETTINGS_KEY = "comma.client-settings";
const PREFS_KEY = "comma.client-prefs";
const LEGACY_SETTINGS_DONE_KEY = "comma.legacy-settings-done";
const CREDIT_DISMISSED_KEY = "comma.credit-warnings";
const GUEST_MARKER_PREFIX = "comma.guestImportPending.v1:";

const EXACT_ALLOWLIST = new Set([
  SETTINGS_KEY,
  PREFS_KEY,
  LEGACY_SETTINGS_DONE_KEY,
  CREDIT_DISMISSED_KEY,
]);

export function isPersistableKey(k) {
  if (typeof k !== "string" || !k) return false;
  if (EXACT_ALLOWLIST.has(k)) return true;
  if (k.startsWith(GUEST_MARKER_PREFIX)) return true;
  if (k.startsWith("acct:")) {
    const lower = k.toLowerCase();
    if (
      lower.includes("vault") ||
      lower.includes("bearer") ||
      lower.includes("cookie") ||
      lower.includes("secret") ||
      lower.includes("token") ||
      lower.includes("credential") ||
      lower.includes("endpointkey")
    ) {
      return false;
    }
    return true;
  }
  return false;
}

function openDb() {
  if (typeof indexedDB === "undefined") return Promise.resolve(null);
  return new Promise((resolve) => {
    try {
      const req = indexedDB.open(DB_NAME, DB_VERSION);
      req.onupgradeneeded = () => {
        const db = req.result;
        if (!db.objectStoreNames.contains(STORE_NAME)) {
          db.createObjectStore(STORE_NAME);
        }
      };
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => resolve(null);
      req.onblocked = () => resolve(null);
    } catch {
      resolve(null);
    }
  });
}

function readAllFromDb(db) {
  if (!db) return Promise.resolve(new Map());
  return new Promise((resolve) => {
    try {
      const tx = db.transaction(STORE_NAME, "readonly");
      const store = tx.objectStore(STORE_NAME);
      const keysReq = store.getAllKeys();
      const valsReq = store.getAll();
      let keys = null;
      let vals = null;
      const done = () => {
        if (keys === null || vals === null) return;
        const map = new Map();
        for (let i = 0; i < keys.length; i++) {
          if (typeof keys[i] === "string" && typeof vals[i] === "string" && isPersistableKey(keys[i])) {
            map.set(keys[i], vals[i]);
          }
        }
        resolve(map);
      };
      keysReq.onsuccess = () => { keys = keysReq.result || []; done(); };
      valsReq.onsuccess = () => { vals = valsReq.result || []; done(); };
      tx.onerror = () => resolve(new Map());
      tx.onabort = () => resolve(new Map());
    } catch {
      resolve(new Map());
    }
  });
}

export function migrateLegacyReactSettings(rawJson) {
  if (typeof rawJson !== "string" || !rawJson.trim()) return null;
  let parsed;
  try {
    parsed = JSON.parse(rawJson);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
  const hasReactShape =
    parsed.appearance !== undefined ||
    parsed.localePreference !== undefined ||
    parsed.usageAnalyticsEnabled !== undefined;
  if (!hasReactShape) return null;

  const themeMode = parsed.appearance?.themeMode;
  const theme = themeMode === "light" || themeMode === "dark" || themeMode === "system" ? themeMode : "system";
  const loc = parsed.localePreference;
  const locale = loc === "en" ? "en" : loc === "zh" || loc === "zh-CN" ? "zh" : "system";
  const settingsJson = JSON.stringify({ theme, hue: 250, locale, devApi: "" });
  const prefsJson =
    typeof parsed.usageAnalyticsEnabled === "boolean"
      ? JSON.stringify([["usageAnalyticsEnabled", parsed.usageAnalyticsEnabled ? "true" : "false"]])
      : null;
  return { settingsJson, prefsJson };
}

function isPionSettingsJson(raw) {
  if (typeof raw !== "string") return false;
  try {
    const o = JSON.parse(raw);
    return !!o && typeof o === "object" && !Array.isArray(o) && typeof o.theme === "string" && typeof o.locale === "string";
  } catch {
    return false;
  }
}

export async function initCommaWebBridge(getHost) {
  const db = await openDb();
  const mem = await readAllFromDb(db);
  const tabId =
    typeof crypto !== "undefined" && typeof crypto.randomUUID === "function"
      ? crypto.randomUUID()
      : "tab-" + Math.random().toString(36).slice(2) + "-" + Date.now().toString(36);

  const post = (channel, jsonStr, bytes) => {
    const h = getHost();
    if (!h || typeof h.post !== "function") return;
    try {
      h.post(channel, jsonStr, bytes || undefined);
      h.requestFrame?.();
    } catch {
      // Ignore host post failure during teardown.
    }
  };

  const idbPut = (k, v) => {
    if (!db || !isPersistableKey(k)) return;
    try {
      const tx = db.transaction(STORE_NAME, "readwrite");
      tx.objectStore(STORE_NAME).put(v, k);
    } catch {}
  };

  const idbDelete = (k) => {
    if (!db) return;
    try {
      const tx = db.transaction(STORE_NAME, "readwrite");
      tx.objectStore(STORE_NAME).delete(k);
    } catch {}
  };

  const idbDeletePrefix = (prefix) => {
    if (!db) return;
    try {
      const tx = db.transaction(STORE_NAME, "readwrite");
      const store = tx.objectStore(STORE_NAME);
      const req = store.getAllKeys();
      req.onsuccess = () => {
        for (const k of req.result || []) {
          if (typeof k === "string" && k.startsWith(prefix)) store.delete(k);
        }
      };
    } catch {}
  };

  // One-time migration from React Web localStorage["comma.client-settings"] if IDB has no Pion settings yet.
  if (!mem.has(SETTINGS_KEY)) {
    try {
      const legacyRaw = localStorage.getItem(SETTINGS_KEY);
      const migrated = migrateLegacyReactSettings(legacyRaw);
      if (migrated) {
        mem.set(SETTINGS_KEY, migrated.settingsJson);
        idbPut(SETTINGS_KEY, migrated.settingsJson);
        if (migrated.prefsJson && !mem.has(PREFS_KEY)) {
          mem.set(PREFS_KEY, migrated.prefsJson);
          idbPut(PREFS_KEY, migrated.prefsJson);
        }
      }
    } catch {}
  }

  let bc = null;
  if (typeof BroadcastChannel !== "undefined") {
    try {
      bc = new BroadcastChannel(CHANNEL_NAME);
      bc.onmessage = (ev) => {
        const msg = ev?.data;
        if (!msg || typeof msg !== "object" || msg.tabId === tabId) return;
        if (msg.kind === "session") {
          post("comma.lifecycle", JSON.stringify({ kind: "reconcile" }));
        } else if (msg.kind === "settings" && typeof msg.value === "string" && isPionSettingsJson(msg.value)) {
          mem.set(SETTINGS_KEY, msg.value);
          idbPut(SETTINGS_KEY, msg.value);
          post("comma.lifecycle", JSON.stringify({ kind: "settings", value: msg.value }));
        }
      };
    } catch {
      bc = null;
    }
  }

  // Reconcile Web Cookie session on focus, online, and bfcache pageshow (250ms debounce).
  let reconcileTimer = null;
  const scheduleReconcile = () => {
    if (reconcileTimer !== null) clearTimeout(reconcileTimer);
    reconcileTimer = setTimeout(() => {
      reconcileTimer = null;
      post("comma.lifecycle", JSON.stringify({ kind: "reconcile" }));
    }, 250);
  };
  window.addEventListener("focus", scheduleReconcile);
  window.addEventListener("online", scheduleReconcile);
  // The network back: a connection the app gave up on is tried again (`AuthGate.tsx` ConnectionRecovery).
  window.addEventListener("online", () => post("comma.lifecycle", JSON.stringify({ kind: "online" })));
  window.addEventListener("pageshow", (ev) => {
    if (ev?.persisted) scheduleReconcile();
  });


  const bridge = {
    tabId,
    getEntriesJson() {
      return JSON.stringify(Array.from(mem.entries()));
    },
    put(k, v, broadcast = true) {
      if (!isPersistableKey(k)) return "";
      mem.set(k, v);
      idbPut(k, v);
      if (broadcast && bc && k === SETTINGS_KEY) {
        try { bc.postMessage({ kind: "settings", tabId, value: v }); } catch {}
      }
      return "1";
    },
    del(k) {
      mem.delete(k);
      idbDelete(k);
      return "1";
    },
    delPrefix(prefix) {
      for (const k of Array.from(mem.keys())) {
        if (k.startsWith(prefix)) mem.delete(k);
      }
      idbDeletePrefix(prefix);
      return "1";
    },
    keep(rawJson) {
      let spec;
      try { spec = JSON.parse(rawJson); } catch { return ""; }
      const id = Number(spec?.id);
      const ops = Array.isArray(spec?.ops) ? spec.ops : [];
      if (!Number.isFinite(id)) return "";

      // Validate allowlist strictly: any disallowed write fails closed with StoreKept(id, false).
      for (const op of ops) {
        if (!op || typeof op !== "object") continue;
        if ((op.op === "put" || op.op === "put_if_exists") && !isPersistableKey(op.k)) {
          queueMicrotask(() => post("comma.store.kept", JSON.stringify({ id, ok: false })));
          return "1";
        }
      }

      // Compute final per-key mutations strictly in `ops` order so e.g. [DeletePrefix("a."), Put("a.1","v")] preserves "a.1".
      const finalPut = new Map();
      const finalDel = new Set();
      let settingsBroadcastValue = null;

      for (const op of ops) {
        if (!op || typeof op !== "object") continue;
        if (op.op === "put" && typeof op.k === "string" && typeof op.v === "string") {
          mem.set(op.k, op.v);
          finalDel.delete(op.k);
          finalPut.set(op.k, op.v);
          if (op.k === SETTINGS_KEY) settingsBroadcastValue = op.v;
        } else if (op.op === "put_if_exists" && typeof op.k === "string" && typeof op.v === "string") {
          if (mem.has(op.k)) {
            mem.set(op.k, op.v);
            finalDel.delete(op.k);
            finalPut.set(op.k, op.v);
            if (op.k === SETTINGS_KEY) settingsBroadcastValue = op.v;
          }
        } else if (op.op === "del" && typeof op.k === "string") {
          mem.delete(op.k);
          finalPut.delete(op.k);
          finalDel.add(op.k);
        } else if (op.op === "del_prefix" && typeof op.p === "string") {
          for (const k of Array.from(mem.keys())) {
            if (k.startsWith(op.p)) {
              mem.delete(k);
              finalPut.delete(k);
              finalDel.add(k);
            }
          }
        }
      }

      if (settingsBroadcastValue !== null && bc) {
        try { bc.postMessage({ kind: "settings", tabId, value: settingsBroadcastValue }); } catch {}
      }

      if (!db) {
        queueMicrotask(() => post("comma.store.kept", JSON.stringify({ id, ok: false })));
        return "1";
      }
      try {
        const tx = db.transaction(STORE_NAME, "readwrite");
        const store = tx.objectStore(STORE_NAME);
        for (const k of finalDel) store.delete(k);
        for (const [k, v] of finalPut) store.put(v, k);
        tx.oncomplete = () => post("comma.store.kept", JSON.stringify({ id, ok: true }));
        tx.onerror = () => post("comma.store.kept", JSON.stringify({ id, ok: false }));
        tx.onabort = () => post("comma.store.kept", JSON.stringify({ id, ok: false }));
      } catch {
        queueMicrotask(() => post("comma.store.kept", JSON.stringify({ id, ok: false })));
      }
      return "1";
    },
    broadcastSession() {
      if (bc) {
        try { bc.postMessage({ kind: "session", tabId }); } catch {}
      }
      return "1";
    },
    sendAnalytics(rawJson) {
      let spec;
      try { spec = JSON.parse(rawJson); } catch { return ""; }
      const hostUrl = typeof spec?.host === "string" ? spec.host.replace(/\/+$/, "") : "";
      const body = typeof spec?.body === "string" ? spec.body : "";
      if (!hostUrl || !body) return "";
      const endpoint = hostUrl + "/capture/";
      try {
        if (typeof navigator !== "undefined" && typeof navigator.sendBeacon === "function") {
          const ok = navigator.sendBeacon(endpoint, new Blob([body], { type: "application/json" }));
          if (ok) return "1";
        }
        fetch(endpoint, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body,
          keepalive: true,
        }).catch(() => {});
      } catch {}
      return "1";
    },
  };
  return bridge;
}
