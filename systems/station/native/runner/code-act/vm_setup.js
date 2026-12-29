(function setupRealm(mode, helpText, rpcBridge, logBridge, sleepBridge) {
  "use strict";
  const formatArg = (v) => {
    if (typeof v === "string") return v;
    if (v instanceof Error) return v.stack || (v.name + ": " + v.message);
    try { return JSON.stringify(v); } catch { return String(v); }
  };
  const log = (...args) => logBridge(args.map(formatArg).join(" "));
  const consoleObj = Object.freeze({ log, info: log, warn: log, error: log });
  const sleep = (ms) => new Promise((resolve) => { sleepBridge(ms).then(() => resolve()); });
  const help = () => helpText;

  const rpc = async (payload) => {
    const raw = await rpcBridge(JSON.stringify(payload));
    const parsed = JSON.parse(raw);
    if (!parsed.ok) throw new Error(String(parsed.error || "Code-Act RPC failed"));
    return parsed.value;
  };

  // Frequency-preserving line diff (preserves duplicate lines accurately).
  const compactLineDiff = (previous, current) => {
    if (previous === current) return { diff: "(no changes)", changed: false };
    const prevLines = previous ? previous.split("\n") : [];
    const currLines = current ? current.split("\n") : [];
    const prevCounts = new Map();
    for (const l of prevLines) prevCounts.set(l, (prevCounts.get(l) || 0) + 1);
    const lines = [];
    for (const l of currLines) {
      const rem = prevCounts.get(l) || 0;
      if (rem > 0) prevCounts.set(l, rem - 1);
      else lines.push("+ " + l);
    }
    const currCounts = new Map();
    for (const l of currLines) currCounts.set(l, (currCounts.get(l) || 0) + 1);
    for (const l of prevLines) {
      const rem = currCounts.get(l) || 0;
      if (rem > 0) currCounts.set(l, rem - 1);
      else lines.push("- " + l);
    }
    return { diff: lines.length ? lines.join("\n") : "(reordered)", changed: true };
  };

  const pageHint = mode === "browser"
    ? "You are in the Comma Code-Act controller, not inside a web page. Use await tab.eval(\"...\") to run DOM JS inside the page, or await tab.snapshot() / await tab.click(...)."
    : "You are in the Computer Use Code-Act controller (desktop apps, not a browser DOM). Use await cua.getAppState(app), await cua.click(...), await cua.actions(...).";
  for (const name of ["document", "window", "location", "localStorage", "sessionStorage", "navigator", "HTMLElement", "Node", "fetch"]) {
    Object.defineProperty(globalThis, name, {
      configurable: false,
      enumerable: false,
      get() { throw new ReferenceError("'" + name + "' is not defined here. " + pageHint); },
    });
  }

  globalThis.log = log;
  globalThis.console = consoleObj;
  globalThis.sleep = sleep;
  globalThis.help = help;

  if (mode === "browser") {
    const REF_PATTERN = /^@?\[?e(\d{1,9})\]?$/;
    const AT_NUM_PATTERN = /^@(\d{1,9})$/;
    const lastSnapshots = new Map();
    const isPlainObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
    const observeOf = (opts) => (opts && typeof opts.observe === "boolean" ? opts.observe : false);
    const normalizeTargetArg = (input) => {
      if (typeof input === "string") {
        const trimmed = input.trim();
        const atNum = AT_NUM_PATTERN.exec(trimmed);
        if (atNum) return { ref: "e" + atNum[1] };
        const refMatch = REF_PATTERN.exec(trimmed);
        if (refMatch) return { ref: "e" + refMatch[1] };
        return { target: trimmed };
      }
      if (input && typeof input === "object" && !Array.isArray(input)) return Object.assign({}, input);
      throw new Error("Expected an element ref ('e12' / '@12'), target selector ('text=Save' / 'loc=css:#id'), or coordinate object ({ x, y })");
    };
    const assertNoBrowserError = (api, res) => {
      const obj = res && typeof res === "object" && !Array.isArray(res) ? res : { value: res };
      if (typeof obj.error === "string" && obj.error) {
        const detail = typeof obj.message === "string" && obj.message ? ": " + obj.message : "";
        throw new Error("in-app-browser." + api + " failed (" + obj.error + ")" + detail);
      }
      return obj;
    };
    const call = (moduleName, api, input = {}) =>
      rpc({ kind: "browser", module: String(moduleName), api: String(api), input: input || {} });
    const browserCall = async (api, input = {}) => assertNoBrowserError(api, await call("in-app-browser", api, input));

    const wrapTab = (tabId, initialMeta) => {
      if (!tabId || typeof tabId !== "string") throw new Error("tabId must be a non-empty string");
      const tab = {
        id: tabId,
        tabId,
        url: (initialMeta && initialMeta.url) || "",
        title: (initialMeta && initialMeta.title) || "",
      };
      const syncMeta = (res) => {
        if (res && typeof res === "object") {
          if (typeof res.url === "string") tab.url = res.url;
          if (typeof res.title === "string") tab.title = res.title;
        }
        return res;
      };
      tab.snapshot = async (opts = {}) => {
        const rest = Object.assign({}, opts);
        const wantDiff = Boolean(rest.diff);
        delete rest.diff;
        const res = syncMeta(await browserCall("snapshot", Object.assign({ tabId }, rest)));
        const snapText = typeof res.snapshot === "string" ? res.snapshot : typeof res.text === "string" ? res.text : "";
        const prev = lastSnapshots.get(tabId);
        lastSnapshots.set(tabId, snapText);
        if (wantDiff && prev !== undefined) {
          const d = compactLineDiff(prev, snapText);
          return Object.assign({}, res, { diff: d.diff, changed: d.changed });
        }
        return res;
      };
      tab.navigate = async (url, opts) => {
        const res = syncMeta(await browserCall("navigate", { tabId, url: String(url), observe: observeOf(opts) }));
        lastSnapshots.delete(tabId);
        return res;
      };
      tab.goto = (url, opts) => tab.navigate(url, opts);
      tab.click = async (target, opts) =>
        syncMeta(await browserCall("click", Object.assign({ tabId, observe: observeOf(opts) }, normalizeTargetArg(target))));
      tab.fill = async (target, text, opts) =>
        syncMeta(await browserCall("fill", Object.assign({ tabId, observe: observeOf(opts) }, normalizeTargetArg(target), { text: String(text) })));
      tab.press = async (key, targetOrOpts, maybeOpts) => {
        const isOnlyOpts = isPlainObj(targetOrOpts) && typeof targetOrOpts.observe === "boolean" && !("ref" in targetOrOpts) && !("target" in targetOrOpts);
        const target = isOnlyOpts ? undefined : targetOrOpts;
        const opts = isOnlyOpts ? targetOrOpts : maybeOpts;
        return syncMeta(
          await browserCall(
            "press",
            Object.assign({ tabId, key: String(key), observe: observeOf(opts) }, target === undefined ? {} : normalizeTargetArg(target)),
          ),
        );
      };
      tab.scroll = async (opts, maybeOpts) => {
        if (typeof opts === "string") {
          return syncMeta(await browserCall("scroll", Object.assign({ tabId, observe: observeOf(maybeOpts) }, normalizeTargetArg(opts))));
        }
        if (typeof opts === "number") {
          return syncMeta(await browserCall("scroll", { tabId, y: opts, observe: observeOf(maybeOpts) }));
        }
        if (opts && typeof opts === "object" && !Array.isArray(opts)) {
          const merged = Object.assign({ tabId, observe: observeOf(maybeOpts ?? opts) }, opts);
          if (typeof opts.observe === "boolean") merged.observe = opts.observe;
          return syncMeta(await browserCall("scroll", merged));
        }
        throw new Error("scroll expects pixels ({ y: 600 } or 600) or a target ref/selector");
      };
      tab.select = async (target, value, opts) =>
        syncMeta(await browserCall("select", Object.assign({ tabId, observe: observeOf(opts) }, normalizeTargetArg(target), { value: String(value) })));
      tab.selectOption = (target, value, opts) => tab.select(target, value, opts);
      const normalizeWaitOpts = (opts) => {
        if (!isPlainObj(opts)) return {};
        const out = Object.assign({}, opts);
        if (typeof out.timeoutMs !== "number" && typeof out.timeout === "number") {
          out.timeoutMs = out.timeout;
        }
        delete out.timeout;
        return out;
      };
      tab.wait = async (cond, opts) => {
        const normOpts = normalizeWaitOpts(opts);
        if (typeof cond === "string") {
          return syncMeta(
            await browserCall(
              "wait",
              Object.assign(
                { tabId, text: cond, observe: observeOf(normOpts) },
                typeof normOpts.timeoutMs === "number" ? { timeoutMs: normOpts.timeoutMs } : {},
              ),
            ),
          );
        }
        if (cond && typeof cond === "object" && !Array.isArray(cond)) {
          const normCond = normalizeWaitOpts(cond);
          const merged = Object.assign({ tabId, observe: observeOf(opts ?? normCond) }, normCond);
          if (typeof normCond.observe === "boolean") merged.observe = normCond.observe;
          return syncMeta(await browserCall("wait", merged));
        }
        throw new Error("wait expects a text string or condition object ({ text, selector, urlContains, timeoutMs })");
      };
      tab.waitForSelector = (selector, opts) =>
        tab.wait(Object.assign({ selector: String(selector) }, normalizeWaitOpts(opts)));
      tab.waitForURL = async (matcher, opts) => {
        const normOpts = normalizeWaitOpts(opts);
        if (typeof matcher === "string") {
          return tab.wait(Object.assign({ urlContains: matcher }, normOpts));
        }
        const timeoutMs =
          typeof normOpts.timeoutMs === "number" ? Math.max(1, Math.min(10000, Math.floor(normOpts.timeoutMs))) : 5000;
        const deadline = Date.now() + timeoutMs;
        for (;;) {
          const currentUrl = await tab.eval("location.href");
          if (typeof currentUrl === "string") {
            tab.url = currentUrl;
            const matched =
              typeof matcher === "function"
                ? Boolean(matcher(currentUrl))
                : Boolean(matcher && typeof matcher.test === "function" && matcher.test(currentUrl));
            if (matched) return { tabId, url: currentUrl, title: tab.title };
          }
          if (Date.now() >= deadline) throw new Error("in-app-browser.waitForURL failed (wait_timeout)");
          await sleep(100);
        }
      };
      tab.actions = async (steps, opts) => {
        const res = syncMeta(await browserCall("actions", { tabId, steps, observe: observeOf(opts) }));
        if (res.failedStep && typeof res.failedStep === "object") {
          const fs = res.failedStep;
          const stepIdx = typeof fs.index === "number" ? "step " + (fs.index + 1) : "step";
          const op = typeof fs.op === "string" ? " (" + fs.op + ")" : "";
          const err = typeof fs.error === "string" ? fs.error : "failed";
          const msg = typeof fs.message === "string" && fs.message ? ": " + fs.message : "";
          throw new Error("in-app-browser.actions failed at " + stepIdx + op + " (" + err + ")" + msg);
        }
        return res;
      };
      tab.dialog = async (action, promptText) =>
        syncMeta(await browserCall("dialog", Object.assign({ tabId, action }, promptText === undefined ? {} : { promptText })));
      tab.eval = async (expression) => {
        const rawExpr = String(expression);
        const trimmed = rawExpr.trim();
        const evalExpr =
          trimmed.startsWith("{") && trimmed.endsWith("}") && !trimmed.includes(";")
            ? "(" + trimmed + "\n)"
            : rawExpr;
        const cdp = await browserCall("send-cdp-command", {
          tabId,
          method: "Runtime.evaluate",
          params: { expression: evalExpr, returnByValue: true, awaitPromise: true },
        });
        const outer = cdp.result;
        if (outer && outer.exceptionDetails) {
          const desc = (outer.exceptionDetails.exception && outer.exceptionDetails.exception.description) || outer.exceptionDetails.text || "page evaluation threw";
          throw new Error("tab.eval failed: " + desc);
        }
        return outer && outer.result ? outer.result.value : undefined;
      };
      tab.evaluate = async (fnOrExpr, arg) => {
        if (typeof fnOrExpr === "function") {
          const serializedArg = arg === undefined ? "" : JSON.stringify(arg);
          return tab.eval("(" + fnOrExpr.toString() + ")(" + serializedArg + ")");
        }
        return tab.eval(fnOrExpr);
      };
      tab.waitForFunction = async (fnOrExpr, argOrOpts, maybeOpts) => {
        const hasThree = maybeOpts !== undefined;
        const isOptsObj = (v) => {
          if (!isPlainObj(v)) return false;
          const keys = Object.keys(v);
          return (
            keys.length > 0 &&
            keys.every((k) => k === "timeout" || k === "timeoutMs" || k === "polling") &&
            (typeof v.timeout === "number" || typeof v.timeoutMs === "number")
          );
        };
        const treatSecondAsOpts = !hasThree && isOptsObj(argOrOpts);
        const arg = treatSecondAsOpts ? undefined : argOrOpts;
        const opts = normalizeWaitOpts(treatSecondAsOpts ? argOrOpts : maybeOpts);
        const timeoutMs =
          typeof opts.timeoutMs === "number" ? Math.max(1, Math.min(10000, Math.floor(opts.timeoutMs))) : 5000;
        const deadline = Date.now() + timeoutMs;
        for (;;) {
          const value = await tab.evaluate(fnOrExpr, arg);
          if (value) return value;
          if (Date.now() >= deadline) throw new Error("in-app-browser.waitForFunction failed (wait_timeout)");
          await sleep(100);
        }
      };
      tab.fetch = async (url, init) => {
        const urlJson = JSON.stringify(String(url));
        const initJson = JSON.stringify(isPlainObj(init) ? init : {});
        const maxBodyBytes = 1024 * 1024;
        return tab.eval(
          "(async () => { const res = await window.fetch(" +
            urlJson +
            ", Object.assign({ credentials: 'include' }, " +
            initJson +
            ")); const text = await res.text(); const truncated = text.length > " +
            maxBodyBytes +
            "; const body = truncated ? text.slice(0, " +
            maxBodyBytes +
            ") : text; return Object.assign({ ok: res.ok, status: res.status, url: res.url, body }, truncated ? { truncated: true } : {}); })()",
        );
      };
      tab.screenshot = () => browserCall("capture-screenshot", { tabId });
      tab.close = async () => {
        lastSnapshots.delete(tabId);
        return browserCall("close-tab", { tabId });
      };
      return tab;
    };

    const browser = {
      async tabs() {
        const res = await browserCall("list-targets", {});
        const targets = Array.isArray(res.targets) ? res.targets : [];
        return targets.map((t) => Object.assign({}, t, { tab: wrapTab(String(t.tabId || ""), { url: t.url, title: t.title }) }));
      },
      async open(url) {
        const res = await browserCall("open-tab", { url: String(url) });
        const target = res.target && typeof res.target === "object" ? res.target : res;
        const tabId = String(target.tabId || "");
        if (!tabId) throw new Error("open-tab did not return a tabId");
        return wrapTab(tabId, { url: target.url || url, title: target.title });
      },
      tab(tabId) { return wrapTab(tabId); },
    };
    globalThis.call = call;
    globalThis.browser = browser;
  } else {
    let lastSnapshotId = "";
    let lastText = "";
    const isPlainObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
    const exec = async (action, args = {}) => {
      const res = await rpc({ kind: "cua", action: String(action), input: args || {} });
      if (typeof res.snapshotId === "string" && res.snapshotId) lastSnapshotId = res.snapshotId;
      if (typeof res.text === "string" && res.text) lastText = res.text;
      if (String(action).replaceAll("-", "_").toLowerCase() === "actions" && typeof res.text === "string" && res.text.startsWith("Batch stopped at step ")) {
        const firstLine = res.text.split("\n")[0] || "cua.actions stopped mid-batch";
        throw new Error(firstLine);
      }
      return res;
    };
    const withSnapshot = (opts, payload) => {
      const snapshotId =
        opts && typeof opts.snapshotId === "string" && opts.snapshotId.trim()
          ? opts.snapshotId.trim()
          : opts && typeof opts.snapshot_id === "string" && opts.snapshot_id.trim()
            ? opts.snapshot_id.trim()
            : lastSnapshotId;
      if (!snapshotId) throw new Error("No snapshot_id available yet; call await cua.getAppState(app) first or pass { snapshotId }");
      return Object.assign(
        { snapshot_id: snapshotId },
        payload,
        opts && typeof opts.screenshot === "boolean" ? { screenshot: opts.screenshot } : {},
        opts && typeof opts.full === "boolean" ? { full: opts.full } : {},
      );
    };
    const cua = {
      get lastSnapshotId() { return lastSnapshotId; },
      get lastText() { return lastText; },
      listApps: () => exec("list_apps", {}),
      getAppState: (app, opts) => {
        const windowTitle = opts && (opts.window_title || opts.windowTitle);
        return exec("get_app_state", Object.assign(
          { app: String(app) },
          windowTitle ? { window_title: windowTitle } : {},
          opts && typeof opts.screenshot === "boolean" ? { screenshot: opts.screenshot } : {},
          opts && typeof opts.full === "boolean" ? { full: opts.full } : {},
        ));
      },
      click: (target, opts) => {
        const payload = typeof target === "number" ? { element_index: target } : { x: target.x, y: target.y };
        // Given options go as given, so a wrong one fails the call instead of becoming a plain left click.
        for (const key of ["button", "clicks", "modifiers"]) {
          if (opts && opts[key] !== undefined) payload[key] = opts[key];
        }
        return exec("click", withSnapshot(opts, payload));
      },
      hover: (target, opts) =>
        exec("hover", withSnapshot(opts, typeof target === "number" ? { element_index: target } : { x: target.x, y: target.y })),
      typeText: (text, elementIndexOrOpts, maybeOpts) => {
        const hasIndex = typeof elementIndexOrOpts === "number";
        const opts = isPlainObj(elementIndexOrOpts) ? elementIndexOrOpts : maybeOpts;
        const payload = Object.assign({ text: String(text) }, hasIndex ? { element_index: elementIndexOrOpts } : {});
        return exec("type_text", withSnapshot(opts, payload));
      },
      setValue: (elementIndex, value, opts) =>
        exec("set_value", withSnapshot(opts, { element_index: elementIndex, value: String(value) })),
      pressKey: (key, opts) => exec("press_key", withSnapshot(opts, { key: String(key) })),
      scroll: (target, direction, pagesOrOpts = 1, maybeOpts) => {
        const opts = isPlainObj(pagesOrOpts) ? pagesOrOpts : maybeOpts;
        // Given pages go as given (checked by the connector); only an absent count means one page.
        const pages = isPlainObj(pagesOrOpts) || pagesOrOpts === undefined ? 1 : pagesOrOpts;
        const pos = typeof target === "number" ? { element_index: target } : { x: target.x, y: target.y };
        return exec("scroll", withSnapshot(opts, Object.assign(pos, { direction: String(direction), pages })));
      },
      secondaryAction: (elementIndex, action, opts) =>
        exec("perform_secondary_action", withSnapshot(opts, { element_index: elementIndex, action: String(action) })),
      drag: (fromX, fromY, toX, toY, opts) =>
        exec("drag", withSnapshot(opts, { from_x: fromX, from_y: fromY, to_x: toX, to_y: toY })),
      actions: (steps, opts) => exec("actions", withSnapshot(opts, { steps })),
      call: (action, args = {}) => exec(action, args),
    };
    globalThis.cua = cua;
  }
})
