// Telegram Mini App host bridge for `/task-panel.html`.
// Waits for `window.Telegram?.WebApp` with a bounded timeout so non-Telegram browsers never hang,
// syncs theme/chrome colors, BackButton, HapticFeedback, and close(), and exposes query/fetch hooks.

export function waitForTelegram(timeoutMs = 2500) {
  if (window.Telegram?.WebApp) {
    try { window.Telegram.WebApp.ready?.(); } catch {}
    return Promise.resolve(window.Telegram.WebApp);
  }
  const params = new URLSearchParams(location.search);
  if (params.get("source") !== "telegram") {
    return Promise.resolve(undefined);
  }
  if (window.commaTelegramReady) {
    return window.commaTelegramReady;
  }
  return new Promise((resolve) => {
    const existing = document.querySelector('script[data-comma-telegram-sdk="true"]');
    const script = existing instanceof HTMLScriptElement ? existing : (() => {
      const s = document.createElement("script");
      s.src = "https://telegram.org/js/telegram-web-app.js?63";
      s.dataset.commaTelegramSdk = "true";
      return s;
    })();
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      const app = window.Telegram?.WebApp;
      try { app?.ready?.(); } catch {}
      resolve(app);
    };
    const timer = setTimeout(finish, timeoutMs);
    script.addEventListener("load", finish, { once: true });
    script.addEventListener("error", finish, { once: true });
    if (!existing) document.head.appendChild(script);
  });
}

export function attachTelegramPanelBridge(host, telegram) {
  if (!host || typeof host.env !== "function") return;
  const origEnv = host.env.bind(host);
  const supports = (ver) => telegram?.isVersionAtLeast?.(ver) === true;

  const post = (msg) => {
    try {
      host.post?.("telegram", JSON.stringify(msg));
      host.requestFrame?.();
    } catch {}
  };

  let backHandler = null;
  if (telegram) {
    try { telegram.ready?.(); } catch {}
    if (typeof telegram.onEvent === "function") {
      telegram.onEvent("themeChanged", () => {
        post({ t: "themeChanged", colorScheme: telegram.colorScheme || "" });
      });
    }
    if (supports("6.1") && telegram.BackButton && typeof telegram.BackButton.onClick === "function") {
      backHandler = () => {
        post({ t: "backClicked" });
      };
      telegram.BackButton.onClick(backHandler);
    }
  }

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
      credentials: "include",
      cache: "no-store",
    };
    const upper = method.toUpperCase();
    if (typeof spec?.body === "string" && upper !== "GET" && upper !== "HEAD") {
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

  host.env = (name) => {
    if (name === "__task_panel_mode") return "1";
    if (name === "__search") return location.search || "";
    if (name === "__tg_present") return telegram ? "1" : "";
    if (name === "__tg_init_data") return typeof telegram?.initData === "string" ? telegram.initData : "";
    if (name === "__tg_color_scheme") return typeof telegram?.colorScheme === "string" ? telegram.colorScheme : "";
    if (name === "__tg_supports_back") return supports("6.1") && telegram?.BackButton ? "1" : "";
    if (name === "__tg_supports_haptic") return supports("6.1") && telegram?.HapticFeedback?.selectionChanged ? "1" : "";
    if (name === "__tg_supports_close") return typeof telegram?.close === "function" ? "1" : "";
    if (name === "__tg_supports_header_color") return supports("6.9") ? "1" : "";
    if (name === "__tg_back_show") {
      try { if (supports("6.1")) telegram?.BackButton?.show?.(); } catch {}
      return "1";
    }
    if (name === "__tg_back_hide") {
      try { if (supports("6.1")) telegram?.BackButton?.hide?.(); } catch {}
      return "1";
    }
    if (name === "__tg_haptic_selection") {
      try { if (supports("6.1")) telegram?.HapticFeedback?.selectionChanged?.(); } catch {}
      return "1";
    }
    if (name === "__tg_close") {
      try { telegram?.close?.(); } catch {}
      return "1";
    }
    if (name.startsWith("__tg_set_colors:")) {
      const hex = name.slice("__tg_set_colors:".length);
      if (hex && telegram) {
        try {
          telegram.setBackgroundColor?.(hex);
          if (supports("6.9")) telegram.setHeaderColor?.(hex);
        } catch {}
      }
      return "1";
    }
    if (name.startsWith("__tp_fetch:")) return doFetch(name.slice("__tp_fetch:".length));
    if (name.startsWith("__tp_nav:")) {
      const href = name.slice("__tp_nav:".length);
      if (href) {
        try { window.location.assign(href); } catch {}
      }
      return "1";
    }
    if (name.startsWith("__tp_open_ext:")) {
      const href = name.slice("__tp_open_ext:".length);
      if (href) {
        try { window.open(href, "_blank", "noopener"); } catch {}
      }
      return "1";
    }
    return origEnv(name);
  };
}
