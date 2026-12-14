// Credential-free browser bridge for `/c/<token>` external guest collaboration pages.
// Every request enforces `credentials: "omit"` and `referrerPolicy: "no-referrer"` (even same-origin),
// and guest session tokens are stored exclusively in `sessionStorage` under `comma:collab-guest:v1:*`.

const STORAGE_PREFIX = "comma:collab-guest:v1:";

export function attachCollabGuestBridge(host) {
  if (!host || typeof host.env !== "function") return;
  const origEnv = host.env.bind(host);
  const sseControllers = new Map();

  const post = (msg) => {
    try {
      host.post?.("collab_guest", JSON.stringify(msg));
      host.requestFrame?.();
    } catch {}
  };

  const doFetch = (rawJson) => {
    let spec;
    try { spec = JSON.parse(rawJson); } catch { return ""; }
    const id = Number(spec?.id) || 0;
    const method = String(spec?.method || "GET");
    const url = String(spec?.url || "");
    if (!id || !url) return "";
    const headers = Object.create(null);
    if (spec?.headers && typeof spec.headers === "object") {
      for (const [k, v] of Object.entries(spec.headers)) {
        if (typeof v === "string") headers[k] = v;
      }
    }
    const init = {
      method,
      headers,
      credentials: "omit",
      referrerPolicy: "no-referrer",
      cache: "no-store",
    };
    if (typeof spec?.body === "string" && method !== "GET" && method !== "HEAD") {
      init.body = spec.body;
    }
    fetch(url, init)
      .then(async (res) => {
        const body = await res.text();
        post({ t: "http", id, status: res.status, body, error: false });
      })
      .catch(() => {
        post({ t: "http", id, status: 0, body: "", error: true });
      });
    return "1";
  };

  const openSse = (rawJson) => {
    let spec;
    try { spec = JSON.parse(rawJson); } catch { return ""; }
    const id = Number(spec?.id) || 0;
    const url = String(spec?.url || "");
    if (!id || !url) return "";
    const prev = sseControllers.get(id);
    if (prev) {
      prev.abort();
      sseControllers.delete(id);
    }
    const ac = new AbortController();
    sseControllers.set(id, ac);
    (async () => {
      try {
        const res = await fetch(url, {
          method: "GET",
          headers: { accept: "text/event-stream" },
          credentials: "omit",
          referrerPolicy: "no-referrer",
          cache: "no-store",
          signal: ac.signal,
        });
        if (!res.ok) {
          sseControllers.delete(id);
          post({ t: "sse_error", id, status: res.status });
          return;
        }
        post({ t: "sse", id, event: "open", data: "" });
        if (!res.body || typeof res.body.getReader !== "function") {
          sseControllers.delete(id);
          post({ t: "sse_error", id, status: 0 });
          return;
        }
        const reader = res.body.getReader();
        const dec = new TextDecoder();
        let buf = "";
        let eventName = "message";
        let dataLines = [];
        const flushEvent = () => {
          if (dataLines.length > 0 || eventName !== "message") {
            const ev = eventName || "message";
            const data = dataLines.join("\n");
            eventName = "message";
            dataLines = [];
            post({ t: "sse", id, event: ev, data });
          }
        };
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          buf += dec.decode(value, { stream: true });
          const lines = buf.split(/\r?\n/);
          buf = lines.pop() ?? "";
          for (const line of lines) {
            if (line === "") {
              flushEvent();
            } else if (line.startsWith(":")) {
              // SSE comment / heartbeat
            } else if (line.startsWith("event:")) {
              eventName = line.slice(6).trim();
            } else if (line.startsWith("data:")) {
              dataLines.push(line.slice(5).replace(/^ /, ""));
            }
          }
        }
        flushEvent();
        if (!ac.signal.aborted) {
          sseControllers.delete(id);
          post({ t: "sse_error", id, status: 0 });
        }
      } catch {
        if (!ac.signal.aborted) {
          sseControllers.delete(id);
          post({ t: "sse_error", id, status: 0 });
        }
      }
    })();
    return "1";
  };

  const closeSse = (idStr) => {
    const id = Number(idStr) || 0;
    const ac = sseControllers.get(id);
    if (ac) {
      sseControllers.delete(id);
      ac.abort();
    }
    return "1";
  };

  const pickAndUpload = (rawJson) => {
    let spec;
    try { spec = JSON.parse(rawJson); } catch { return ""; }
    const id = Number(spec?.id) || 0;
    const url = String(spec?.url || "");
    const token = String(spec?.token || "");
    const maxBytes = Number(spec?.maxBytes) || 26214400;
    if (!id || !url || !token) return "";

    const uploadFile = (file) => {
      if (!file) {
        post({ t: "upload_state", id, state: "cancelled" });
        return;
      }
      if (file.size > maxBytes) {
        post({ t: "upload_state", id, state: "too_large" });
        return;
      }
      post({ t: "upload_state", id, state: "started" });
      const form = new FormData();
      form.append("file", file, file.name);
      fetch(url, {
        method: "POST",
        headers: { authorization: `Bearer ${token}` },
        body: form,
        credentials: "omit",
        referrerPolicy: "no-referrer",
        cache: "no-store",
      })
        .then(async (res) => {
          const body = await res.text();
          post({ t: "http", id, status: res.status, body, error: false });
        })
        .catch(() => {
          post({ t: "http", id, status: 0, body: "", error: true });
        });
    };

    // Reuse a hidden file input (accessible to Playwright `page.setInputFiles('#cg-file-input', ...)`).
    let input = document.getElementById("cg-file-input");
    if (!(input instanceof HTMLInputElement)) {
      input = document.createElement("input");
      input.id = "cg-file-input";
      input.type = "file";
      input.style.cssText = "position:fixed;left:-9999px;top:-9999px;opacity:0;";
      document.body.appendChild(input);
    }
    input.value = "";
    input.onchange = () => {
      const file = input.files?.[0] ?? null;
      input.value = "";
      uploadFile(file);
    };
    input.oncancel = () => {
      post({ t: "upload_state", id, state: "cancelled" });
    };
    input.click();
    return "1";
  };

  const downloadFile = (rawJson) => {
    let spec;
    try { spec = JSON.parse(rawJson); } catch { return ""; }
    const url = String(spec?.url || "");
    const name = String(spec?.name || "download");
    if (!url) return "";
    // Fetch with credentials:"omit" so even same-origin downloads never carry Comma account cookies.
    fetch(url, {
      method: "GET",
      credentials: "omit",
      referrerPolicy: "no-referrer",
      cache: "no-store",
    })
      .then((res) => (res.ok ? res.blob() : null))
      .then((blob) => {
        if (!blob) return;
        const blobUrl = URL.createObjectURL(blob);
        const a = document.createElement("a");
        a.href = blobUrl;
        a.download = name;
        a.rel = "noreferrer";
        document.body.appendChild(a);
        a.click();
        a.remove();
        setTimeout(() => URL.revokeObjectURL(blobUrl), 10000);
      })
      .catch(() => {});
    return "1";
  };

  host.env = (name) => {
    if (name.startsWith("__cg_fetch:")) return doFetch(name.slice("__cg_fetch:".length));
    if (name.startsWith("__cg_sse_open:")) return openSse(name.slice("__cg_sse_open:".length));
    if (name.startsWith("__cg_sse_close:")) return closeSse(name.slice("__cg_sse_close:".length));
    if (name.startsWith("__cg_upload:")) return pickAndUpload(name.slice("__cg_upload:".length));
    if (name.startsWith("__cg_download:")) return downloadFile(name.slice("__cg_download:".length));
    if (name.startsWith("__cg_storage_get:")) {
      const k = name.slice("__cg_storage_get:".length);
      if (!k.startsWith(STORAGE_PREFIX)) return "";
      try { return window.sessionStorage.getItem(k) || ""; } catch { return ""; }
    }
    if (name.startsWith("__cg_storage_set:")) {
      const rest = name.slice("__cg_storage_set:".length);
      const nl = rest.indexOf("\n");
      if (nl <= 0) return "";
      const k = rest.slice(0, nl);
      const v = rest.slice(nl + 1);
      if (!k.startsWith(STORAGE_PREFIX)) return "";
      try { window.sessionStorage.setItem(k, v); } catch {}
      return "1";
    }
    if (name.startsWith("__cg_storage_del:")) {
      const k = name.slice("__cg_storage_del:".length);
      if (!k.startsWith(STORAGE_PREFIX)) return "";
      try { window.sessionStorage.removeItem(k); } catch {}
      return "1";
    }
    if (name.startsWith("__cg_nav:")) {
      const href = name.slice("__cg_nav:".length);
      if (href) {
        try { window.location.assign(href); } catch {}
      }
      return "1";
    }
    if (name.startsWith("__set_title:")) {
      const isGuest = location.pathname.startsWith("/c/") || location.hash.startsWith("#/c/");
      if (!isGuest) return origEnv(name);
      const t = name.slice("__set_title:".length);
      if (t) document.title = t;
      return "1";
    }
    return origEnv(name);
  };
}
