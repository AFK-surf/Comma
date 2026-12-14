// Comma Web host bridge for WebView / sandboxed iframe slots (Turnstile Captcha, Mini Apps,
// offline HTML preview) and lazy pdfjs-dist rendering via Invar's H.pdfProvider.
//
// Integrates with Invar's web/host.js `kind === 3` NativeView lifecycle so WebGL2 hole-punching,
// rounded-corner clipping, `under` pointer routing, and `coverBoxes` (menus/dialogs over iframes)
// work natively without modifying Invar's host.js.

const MINI_APP_START_TIMEOUT_MS = 10_000;
const MINI_APP_PING_EVERY_MS = 1_000;
const MINI_APP_STALL_AFTER_PINGS = 5;
const MINI_APP_MAX_PICKED_FILES = 10;
const MINI_APP_MAX_PICKED_BYTES = 20 * 1_048_576;
const PDF_CANVAS_PIXEL_BUDGET = 16_777_216;
const HTML_PREVIEW_MAX_BYTES = 10 * 1_048_576;
const HTML_PREVIEW_START_TIMEOUT_MS = 5_000;

function isLoopbackHost(hostname) {
  return hostname === "127.0.0.1" || hostname === "localhost" || hostname === "::1" || hostname === "[::1]";
}

function base64ToBytes(b64) {
  if (!b64) return new Uint8Array(0);
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function miniAppFrameAllow(capabilities) {
  if (!Array.isArray(capabilities)) return "";
  return ["usb", "bluetooth"]
    .filter((c) => capabilities.includes(c))
    .map((c) => `${c} *`)
    .join("; ");
}

function viewerTimeZone() {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "";
  } catch {
    return "";
  }
}

function forFrameResult(op, value) {
  if (
    (op === "backend.fetch" || op === "drive.read") &&
    value &&
    typeof value === "object"
  ) {
    const field = op === "backend.fetch" ? "body" : "data";
    const raw = value[field];
    if (raw && typeof raw === "object" && typeof raw.$bytes === "string") {
      const buf = base64ToBytes(raw.$bytes).buffer;
      return [{ ...value, [field]: buf }, [buf]];
    }
  }
  return [value, []];
}

function pickFiles(args) {
  return new Promise((resolve) => {
    const input = document.createElement("input");
    input.type = "file";
    input.multiple = args?.multiple === true;
    if (Array.isArray(args?.accept)) input.accept = args.accept.join(",");
    let settled = false;
    const done = (files) => {
      if (settled) return;
      settled = true;
      resolve(files);
    };
    input.addEventListener("change", () => done([...(input.files ?? [])]), { once: true });
    input.addEventListener("cancel", () => done([]), { once: true });
    input.click();
  });
}

function postHost(H, channel, payload) {
  if (H && typeof H.post === "function") {
    H.post(channel, JSON.stringify(payload));
    H.requestFrame?.();
  }
}

function createPdfProvider() {
  let pdfjsPromise = null;
  let nextHandle = 0;
  const docs = new Map();

  async function loadPdfJs() {
    if (!pdfjsPromise) {
      pdfjsPromise = import("./pdfjs/pdf.min.mjs").then((mod) => {
        if (mod.GlobalWorkerOptions) {
          mod.GlobalWorkerOptions.workerSrc = new URL("./pdfjs/pdf.worker.min.mjs", import.meta.url).href;
        }
        return mod;
      }).catch((err) => {
        pdfjsPromise = null;
        throw err;
      });
    }
    return pdfjsPromise;
  }

  return {
    async open(bytes, opts) {
      const signal = opts?.signal;
      if (signal?.aborted) throw new DOMException("Aborted", "AbortError");
      const pdfjs = await loadPdfJs();
      if (signal?.aborted) throw new DOMException("Aborted", "AbortError");
      const data = new Uint8Array(bytes.byteLength);
      data.set(bytes);
      const task = pdfjs.getDocument({
        data,
        enableXfa: false,
        isEvalSupported: false,
        maxImageSize: PDF_CANVAS_PIXEL_BUDGET,
      });
      const onAbort = () => { task.destroy().catch(() => {}); };
      if (signal) signal.addEventListener("abort", onAbort, { once: true });
      let doc;
      try {
        doc = await task.promise;
      } finally {
        if (signal) signal.removeEventListener("abort", onAbort);
      }
      if (signal?.aborted) {
        doc.destroy().catch(() => {});
        throw new DOMException("Aborted", "AbortError");
      }
      const pages = doc.numPages | 0;
      const sizes = new Float64Array(pages * 2);
      for (let i = 0; i < pages; i++) {
        if (signal?.aborted) {
          doc.destroy().catch(() => {});
          throw new DOMException("Aborted", "AbortError");
        }
        const page = await doc.getPage(i + 1);
        const vp = page.getViewport({ scale: 1 });
        sizes[i * 2] = vp.width;
        sizes[i * 2 + 1] = vp.height;
        page.cleanup();
      }
      const handle = ++nextHandle;
      docs.set(handle, { doc });
      return { handle, pages, sizes };
    },

    async render(handle, pageIndex, maxPx) {
      const entry = docs.get(handle);
      if (!entry) throw new Error("PDF closed");
      const page = await entry.doc.getPage((pageIndex | 0) + 1);
      try {
        const base = page.getViewport({ scale: 1 });
        const longest = Math.max(base.width, base.height, 1);
        const targetPx = Math.max(maxPx > 0 ? maxPx : 1280, 1280);
        let scale = Math.max(0.1, targetPx / longest);
        const area = base.width * scale * base.height * scale;
        if (area > PDF_CANVAS_PIXEL_BUDGET) {
          scale *= Math.sqrt(PDF_CANVAS_PIXEL_BUDGET / area);
        }
        const vp = page.getViewport({ scale });
        const w = Math.max(1, Math.round(vp.width));
        const h = Math.max(1, Math.round(vp.height));
        const canvas = document.createElement("canvas");
        canvas.width = w;
        canvas.height = h;
        const ctx = canvas.getContext("2d", { willReadFrequently: true });
        if (!ctx) throw new Error("2D context unavailable");
        ctx.fillStyle = "#ffffff";
        ctx.fillRect(0, 0, w, h);
        await page.render({ canvasContext: ctx, viewport: vp }).promise;
        const img = ctx.getImageData(0, 0, w, h);
        const rgba = new Uint8Array(img.data.buffer, img.data.byteOffset, img.data.byteLength);
        canvas.width = 0;
        canvas.height = 0;
        return { w, h, ow: base.width, oh: base.height, rgba };
      } finally {
        page.cleanup();
      }
    },

    close(handle) {
      const entry = docs.get(handle);
      if (!entry) return;
      docs.delete(handle);
      entry.doc.destroy().catch(() => {});
    },
  };
}

function reconfigureIframe(v, attrs, src, styles) {
  const { el, clip } = v;
  // Detach briefly while changing sandbox/allow so Chromium applies the new flags cleanly on navigation.
  if (el.parentElement === clip) clip.removeChild(el);
  el.removeAttribute("sandbox");
  el.removeAttribute("allow");
  for (const [k, val] of Object.entries(attrs)) {
    if (val !== undefined && val !== null && val !== "") el.setAttribute(k, val);
  }
  if (styles) {
    Object.assign(el.style, styles);
  }
  el.src = src;
  clip.appendChild(el);
}

function setupCaptchaView(H, v, msg) {
  cleanupView(v);
  const urlStr = typeof msg.url === "string" ? msg.url : "";
  const challengeId = typeof msg.challengeId === "string" ? msg.challengeId : "";
  if (!urlStr || !challengeId) return;
  let parsed;
  try {
    parsed = new URL(urlStr, location.href);
  } catch {
    return;
  }
  if (parsed.protocol !== "https:" && !(parsed.protocol === "http:" && isLoopbackHost(parsed.hostname))) return;
  const expectedOrigin = parsed.origin;
  let answered = false;

  const onMessage = (event) => {
    if (v.closed || answered) return;
    if (event.origin !== expectedOrigin || event.source !== v.el.contentWindow) return;
    const data = event.data;
    if (!data || typeof data !== "object") return;
    if (
      data.type !== "comma.captcha" ||
      data.challengeId !== challengeId ||
      typeof data.token !== "string" ||
      data.token.length === 0 ||
      data.token.length > 2048
    ) {
      return;
    }
    answered = true;
    postHost(H, "comma.captcha", { challengeId, token: data.token });
  };
  window.addEventListener("message", onMessage);
  v.cleanups.push(() => window.removeEventListener("message", onMessage));

  reconfigureIframe(
    v,
    {
      sandbox: "allow-scripts allow-same-origin",
      referrerpolicy: "no-referrer",
      title: "Security check",
      "data-testid": "captcha-frame",
    },
    parsed.href
  );
}

function setupMiniAppView(H, v, msg) {
  cleanupView(v);
  const appId = typeof msg.appId === "string" ? msg.appId : "";
  const sessionKey = typeof msg.sessionKey === "string" ? msg.sessionKey : "";
  const initObj = msg.init && typeof msg.init === "object" ? { ...msg.init } : {};
  if (!initObj.timeZone) initObj.timeZone = viewerTimeZone();
  const theme = initObj.theme === "dark" ? "dark" : "light";
  const caps = Array.isArray(initObj.capabilities) ? initObj.capabilities : [];
  const allow = miniAppFrameAllow(caps);

  v.mini = {
    appId,
    sessionKey,
    init: initObj,
    files: [],
    filesDone: false,
    filesSent: false,
    port: null,
    stopped: false,
    initialized: false,
    started: false,
    unanswered: 0,
    pingSeq: 0,
    startupTimer: null,
    watchdogTimer: null,
    wakeLock: null,
  };

  const state = v.mini;
  const stopRuntime = (kind, reason) => {
    if (state.stopped) return;
    state.stopped = true;
    if (state.startupTimer !== null) {
      clearTimeout(state.startupTimer);
      state.startupTimer = null;
    }
    if (state.watchdogTimer !== null) {
      clearInterval(state.watchdogTimer);
      state.watchdogTimer = null;
    }
    if (kind) {
      postHost(H, "comma.miniapp", { t: kind, appId, sessionKey, reason: reason || "" });
    }
  };

  const flushFiles = () => {
    if (state.stopped || !state.port || !state.filesDone || state.filesSent) return;
    state.filesSent = true;
    const sent = state.files.map((f) => ({
      path: f.path,
      mime: f.mime,
      data: f.bytes.slice().buffer,
    }));
    state.port.postMessage(
      { type: "files", files: sent },
      sent.map((f) => f.data)
    );
  };
  state.flushFiles = flushFiles;

  const onPortMessage = (event) => {
    const data = event.data;
    if (!data || typeof data !== "object" || state.stopped) return;
    switch (data.type) {
      case "started":
        state.started = true;
        if (state.startupTimer !== null) {
          clearTimeout(state.startupTimer);
          state.startupTimer = null;
        }
        postHost(H, "comma.miniapp", { t: "started", appId, sessionKey });
        return;
      case "error":
        stopRuntime("error", typeof data.reason === "string" ? data.reason.slice(0, 300) : "");
        return;
      case "pong":
        state.unanswered = 0;
        return;
      case "call":
        if (typeof data.id === "number" && typeof data.op === "string") {
          postHost(H, "comma.miniapp", {
            t: "call",
            appId,
            sessionKey,
            id: data.id,
            op: data.op,
            args: data.args ?? {},
          });
        }
        return;
      default:
    }
  };

  const onWindowMessage = (event) => {
    if (
      state.stopped ||
      state.initialized ||
      v.closed ||
      event.source !== v.el.contentWindow ||
      event.data?.type !== "comma-app:ready"
    ) {
      return;
    }
    state.initialized = true;
    const channel = new MessageChannel();
    state.port = channel.port1;
    channel.port1.addEventListener("message", onPortMessage);
    channel.port1.start();
    v.el.contentWindow.postMessage({ type: "comma-app:init", init: state.init }, "*", [
      channel.port2,
    ]);
    flushFiles();
    state.watchdogTimer = window.setInterval(() => {
      if (state.stopped) return;
      if (state.unanswered >= MINI_APP_STALL_AFTER_PINGS) {
        stopRuntime("stalled", "");
        return;
      }
      state.unanswered += 1;
      state.port?.postMessage({ type: "ping", n: ++state.pingSeq });
    }, MINI_APP_PING_EVERY_MS);
  };

  const onLoad = () => {
    if (!state.stopped && !v.closed) {
      v.el.contentWindow?.postMessage({ type: "comma-app:hello" }, "*");
    }
  };

  state.startupTimer = window.setTimeout(() => {
    if (!state.started && !state.stopped) {
      stopRuntime("error", "The app did not start within 10 seconds.");
    }
  }, MINI_APP_START_TIMEOUT_MS);

  window.addEventListener("message", onWindowMessage);
  v.el.addEventListener("load", onLoad);

  v.cleanups.push(() => {
    state.stopped = true;
    if (state.startupTimer !== null) clearTimeout(state.startupTimer);
    if (state.watchdogTimer !== null) clearInterval(state.watchdogTimer);
    window.removeEventListener("message", onWindowMessage);
    v.el.removeEventListener("load", onLoad);
    if (state.port) {
      try { state.port.postMessage({ type: "stop", reason: "closed" }); } catch {}
      state.port.removeEventListener("message", onPortMessage);
      state.port.close();
      state.port = null;
    }
    if (state.wakeLock) {
      state.wakeLock.release().catch(() => {});
      state.wakeLock = null;
    }
    v.mini = null;
  });

  v.clip.style.background = "transparent";
  reconfigureIframe(
    v,
    {
      sandbox: "allow-scripts allow-forms",
      allow,
      referrerpolicy: "no-referrer",
      "data-testid": "mini-app-frame",
      title: typeof initObj.app?.name === "string" ? initObj.app.name : "Mini App",
    },
    new URL("/app-runtime/", location.href).href,
    { background: "transparent", colorScheme: theme }
  );
  v.el.contentWindow?.postMessage({ type: "comma-app:hello" }, "*");
}

async function runMiniAppHostEffect(v, msg) {
  const state = v.mini;
  if (!state || state.stopped || !state.port) return;
  const id = msg.id;
  const op = msg.op;
  const args = msg.args && typeof msg.args === "object" ? msg.args : {};
  const replyOk = (value, transfer = []) => {
    if (!state.stopped && state.port) {
      state.port.postMessage({ type: "result", id, ok: true, value }, transfer);
    }
  };
  const replyErr = (code, message) => {
    if (!state.stopped && state.port) {
      state.port.postMessage({ type: "result", id, ok: false, error: { code, message } });
    }
  };
  try {
    switch (op) {
      case "clipboard.write":
        await navigator.clipboard.writeText(String(args.text ?? ""));
        replyOk(null);
        return;
      case "clipboard.read": {
        const text = await navigator.clipboard.readText();
        replyOk({ text });
        return;
      }
      case "links.open": {
        const url = String(args.url ?? "");
        const parsed = new URL(url);
        if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
          replyErr("invalid", "Only http and https links can be opened.");
          return;
        }
        const win = window.open(parsed.href, "_blank", "noopener,noreferrer");
        replyOk({ opened: win !== null });
        return;
      }
      case "files.pick": {
        const files = await pickFiles(args);
        const kept = files
          .slice(0, MINI_APP_MAX_PICKED_FILES)
          .filter((f) => f.size <= MINI_APP_MAX_PICKED_BYTES);
        const picked = await Promise.all(
          kept.map(async (f) => ({
            name: f.name,
            mime: f.type || "application/octet-stream",
            data: await f.arrayBuffer(),
          }))
        );
        replyOk(picked, picked.map((p) => p.data));
        return;
      }
      case "notify": {
        if (typeof Notification === "undefined") {
          replyErr("unsupported", "Notifications are not available here.");
          return;
        }
        let perm = Notification.permission;
        if (perm === "default") perm = await Notification.requestPermission();
        if (perm !== "granted") {
          replyErr("denied", "Notifications are off for Comma.");
          return;
        }
        const n = new Notification(String(args.title ?? ""), {
          body: typeof args.body === "string" ? args.body : "",
        });
        n.addEventListener("click", () => window.focus());
        replyOk(null);
        return;
      }
      case "screen.fullscreen": {
        if (args.on === true) {
          if (typeof v.el.requestFullscreen === "function") {
            await v.el.requestFullscreen();
          } else {
            replyErr("unsupported", "Fullscreen is not available here.");
            return;
          }
        } else if (document.fullscreenElement) {
          await document.exitFullscreen();
        }
        replyOk(null);
        return;
      }
      case "screen.keepAwake": {
        if (args.on === true) {
          if (!navigator.wakeLock?.request) {
            replyErr("unsupported", "Screen wake lock is not available here.");
            return;
          }
          if (!state.wakeLock) {
            state.wakeLock = await navigator.wakeLock.request("screen");
            state.wakeLock.addEventListener("release", () => {
              state.wakeLock = null;
            });
          }
        } else if (state.wakeLock) {
          await state.wakeLock.release();
          state.wakeLock = null;
        }
        replyOk(null);
        return;
      }
      default:
        replyErr("unsupported", `${op} is not available here.`);
    }
  } catch (err) {
    replyErr("failed", err instanceof Error ? err.message : "The call failed.");
  }
}

function setupHtmlPreviewView(H, v, msg) {
  cleanupView(v);
  const docId = typeof msg.docId === "string" ? msg.docId : "";
  const mountId = typeof msg.mountId === "number" ? msg.mountId : 0;
  v.html = {
    docId,
    mountId,
    chunks: [],
    totalBytes: 0,
    bytesDone: false,
    bytesSent: false,
    port: null,
    stopped: false,
    initialized: false,
    rendered: false,
    startupTimer: null,
  };
  const state = v.html;

  const clearStartup = () => {
    if (state.startupTimer !== null) {
      clearTimeout(state.startupTimer);
      state.startupTimer = null;
    }
  };

  const flushBytes = () => {
    if (state.stopped || !state.port || !state.bytesDone || state.bytesSent) return;
    state.bytesSent = true;
    if (state.totalBytes > HTML_PREVIEW_MAX_BYTES) {
      clearStartup();
      state.stopped = true;
      postHost(H, "comma.html_preview", { t: "error", docId, mountId, reason: "too_large" });
      return;
    }
    const merged = new Uint8Array(state.totalBytes);
    let offset = 0;
    for (const c of state.chunks) {
      merged.set(c, offset);
      offset += c.byteLength;
    }
    state.chunks = [];
    const buf = merged.buffer;
    state.port.postMessage({ type: "render", bytes: buf }, [buf]);
  };
  state.flushBytes = flushBytes;

  const onPortMessage = (event) => {
    if (state.stopped) return;
    const data = event.data;
    if (!data || typeof data !== "object") return;
    if (data.type === "rendered") {
      state.rendered = true;
      clearStartup();
      postHost(H, "comma.html_preview", { t: "rendered", docId, mountId });
    } else if (data.type === "error") {
      clearStartup();
      state.stopped = true;
      postHost(H, "comma.html_preview", {
        t: "error",
        docId,
        mountId,
        reason: typeof data.reason === "string" ? data.reason.slice(0, 300) : "failed",
      });
    }
  };

  const onWindowMessage = (event) => {
    if (
      state.stopped ||
      state.initialized ||
      v.closed ||
      event.source !== v.el.contentWindow ||
      event.data?.type !== "comma-preview:ready"
    ) {
      return;
    }
    state.initialized = true;
    const channel = new MessageChannel();
    state.port = channel.port1;
    channel.port1.addEventListener("message", onPortMessage);
    channel.port1.start();
    v.el.contentWindow.postMessage({ type: "comma-preview:init" }, "*", [channel.port2]);
    flushBytes();
  };

  const onLoad = () => {
    if (!state.stopped && !v.closed) {
      v.el.contentWindow?.postMessage({ type: "comma-preview:hello" }, "*");
    }
  };

  state.startupTimer = window.setTimeout(() => {
    if (!state.rendered && !state.stopped) {
      state.stopped = true;
      postHost(H, "comma.html_preview", { t: "error", docId, mountId, reason: "timeout" });
    }
  }, HTML_PREVIEW_START_TIMEOUT_MS);

  window.addEventListener("message", onWindowMessage);
  v.el.addEventListener("load", onLoad);

  v.cleanups.push(() => {
    state.stopped = true;
    clearStartup();
    window.removeEventListener("message", onWindowMessage);
    v.el.removeEventListener("load", onLoad);
    if (state.port) {
      state.port.removeEventListener("message", onPortMessage);
      state.port.close();
      state.port = null;
    }
    state.chunks = [];
    v.html = null;
  });

  v.clip.style.background = "#ffffff";
  reconfigureIframe(
    v,
    {
      sandbox: "allow-scripts",
      referrerpolicy: "no-referrer",
      "data-testid": "file-preview-html",
      title: typeof msg.title === "string" && msg.title ? msg.title : "HTML preview",
    },
    new URL("/html-preview-runtime/", location.href).href,
    { background: "#ffffff" }
  );
  v.el.contentWindow?.postMessage({ type: "comma-preview:hello" }, "*");
}

function cleanupView(v) {
  while (v.cleanups.length > 0) {
    const fn = v.cleanups.pop();
    try { fn(); } catch {}
  }
}

export function installWebViews(H) {
  if (!H || H.__commaWebViewsInstalled) return;
  H.__commaWebViewsInstalled = true;

  // 1. Pluggable lazy pdfjs-dist provider for Invar's H.pdfOpen / H.pdfPageLoad / H.pdfClose.
  H.pdfProvider = createPdfProvider();

  // 2. Managed NativeView (kind === 3) wrapper for Captcha, MiniApp, and HTML preview iframes.
  const origOpen = H.viewOpen;
  const origTell = H.viewTell;
  const origClose = H.viewClose;
  const managed = new Map();

  H.viewOpen = (kind, arg) => {
    if (kind === 3 && typeof arg === "string" && arg.startsWith("/__comma_web_view/")) {
      const prevSiteFrame = H.siteFrame;
      H.siteFrame = "about:blank";
      const before = new Set(document.querySelectorAll("iframe"));
      let id = 0;
      try {
        id = origOpen(3, arg);
      } finally {
        H.siteFrame = prevSiteFrame;
      }
      if (!id) return 0;
      let el = null;
      for (const frame of document.querySelectorAll("iframe")) {
        if (!before.has(frame)) {
          el = frame;
          break;
        }
      }
      if (!el || !el.parentElement) {
        origClose(id);
        return 0;
      }
      managed.set(id, {
        id,
        arg,
        el,
        clip: el.parentElement,
        closed: false,
        cleanups: [],
        mini: null,
        html: null,
      });
      return id;
    }
    return origOpen(kind, arg);
  };

  H.viewTell = (id, what, text) => {
    const v = managed.get(id);
    if (v && what === 7) {
      let msg;
      try {
        msg = JSON.parse(text);
      } catch {
        return;
      }
      if (!msg || typeof msg !== "object") return;
      switch (msg.t) {
        case "captcha_init":
          setupCaptchaView(H, v, msg);
          return;
        case "miniapp_init":
          setupMiniAppView(H, v, msg);
          return;
        case "miniapp_file":
          if (v.mini && !v.mini.stopped && typeof msg.path === "string") {
            v.mini.files.push({
              path: msg.path,
              mime: typeof msg.mime === "string" ? msg.mime : "application/octet-stream",
              bytes: base64ToBytes(typeof msg.b64 === "string" ? msg.b64 : ""),
            });
          }
          return;
        case "miniapp_files_done":
          if (v.mini && !v.mini.stopped) {
            v.mini.filesDone = true;
            v.mini.flushFiles?.();
          }
          return;
        case "miniapp_result":
          if (v.mini && !v.mini.stopped && v.mini.port) {
            if (msg.ok) {
              const [value, transfer] = forFrameResult(msg.op || "", msg.value);
              v.mini.port.postMessage({ type: "result", id: msg.id, ok: true, value }, transfer);
            } else {
              v.mini.port.postMessage({
                type: "result",
                id: msg.id,
                ok: false,
                error: msg.error || { code: "failed", message: "The call failed." },
              });
            }
          }
          return;
        case "miniapp_theme":
          if (v.mini && !v.mini.stopped) {
            const scheme = msg.theme === "dark" ? "dark" : "light";
            v.el.style.colorScheme = scheme;
            if (v.mini.port) {
              v.mini.port.postMessage({
                type: "theme",
                theme: scheme,
                tokens: msg.tokens && typeof msg.tokens === "object" ? msg.tokens : {},
              });
            }
          }
          return;
        case "miniapp_host_effect":
          void runMiniAppHostEffect(v, msg);
          return;
        case "html_init":
          setupHtmlPreviewView(H, v, msg);
          return;
        case "html_chunk":
          if (v.html && !v.html.stopped && typeof msg.b64 === "string") {
            const bytes = base64ToBytes(msg.b64);
            v.html.totalBytes += bytes.byteLength;
            v.html.chunks.push(bytes);
          }
          return;
        case "html_done":
          if (v.html && !v.html.stopped) {
            v.html.bytesDone = true;
            v.html.flushBytes?.();
          }
          return;
        default:
          return;
      }
    }
    return origTell(id, what, text);
  };

  H.viewClose = (id) => {
    const v = managed.get(id);
    if (v) {
      v.closed = true;
      managed.delete(id);
      cleanupView(v);
    }
    return origClose(id);
  };
}
