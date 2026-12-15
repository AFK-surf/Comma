// Isolated local Code-Act JavaScript executor shared by:
//   1. `comma run` (In-App Browser automation over Electron Main's ClientControl HTTP API)
//   2. `env.computer_use(action="script")` (Desktop automation over Station's ComputerUse connector on macOS & Windows)
//
// Executes user scripts inside a disposable Node 24 child process started with:
//   --permission --disallow-code-generation-from-strings --max-old-space-size=64
// and an empty environment (zero Station/daemon/client tokens in child memory), disabled outbound networking,
// a pristine vm context whose globals live strictly inside the VM realm, JSON-line stdin/stdout RPC back to the
// parent connector, and hard SIGKILL on timeout, AbortSignal cancellation, or human takeover (`user_took_control` /
// `stopped by the user`) so scripts cannot escape, freeze, OOM, swallow takeover, or emit orphan clicks.
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";

export const CODE_ACT_DEFAULT_TIMEOUT_MS = 30_000;
export const CODE_ACT_MAX_TIMEOUT_MS = 110_000;
export const CODE_ACT_MAX_CODE_BYTES = 128 * 1024;
export const CODE_ACT_MAX_OUTPUT_BYTES = 256 * 1024;
export const CODE_ACT_MAX_LOG_LINES = 200;
export const CODE_ACT_HEAP_LIMIT_MB = 64;

export type CodeActMode = "browser" | "computer_use";

export type CodeActRunResult = {
  ok: boolean;
  result?: unknown;
  error?: string;
  logs: string[];
  calls: number;
  truncated?: boolean;
};

export type BrowserCodeActInvoke = (
  module: string,
  api: string,
  input: Record<string, unknown>,
  signal: AbortSignal,
) => Promise<unknown>;

export type ComputerUseCodeActInvoke = (
  action: string,
  args: Record<string, unknown>,
  signal: AbortSignal,
) => Promise<Record<string, unknown>>;

export const BROWSER_CODE_ACT_HELP = `comma run — In-App Browser Code-Act JS runtime
Globals: browser, call(module, api, input?), log(...), sleep(ms), help()

browser:
  await browser.tabs()                              -> [{ tabId, title, url, tab }]
  const tab = await browser.open(url)               -> Tab handle (id, url, title)
  const tab = browser.tab(tabId)                    -> wrap existing tabId (0 RPCs)

tab:
  await tab.snapshot(opts?)                         -> { snapshot, url, title, ... } (opts: scope, ref, interactiveOnly, maxChars, diff?)
  await tab.navigate(url)                           -> receipt
  await tab.click("e12" | "text=Save" | {x, y})     -> receipt
  await tab.fill("e3" | "role=textbox[name=Email]", text) -> receipt
  await tab.press(key, targetOrRef?)                -> receipt
  await tab.scroll({ y: 600 } | "e12")              -> receipt
  await tab.select("e7", value)                     -> receipt
  await tab.wait("Done" | { text?, selector?, urlContains?, timeoutMs? }) -> receipt
  await tab.actions([{ op, ... }])                  -> batch up to 10 steps in 1 RPC (throws on failedStep)
  await tab.dialog("accept" | "dismiss", promptText?) -> receipt
  await tab.eval(jsExpression)                      -> run JS inside the page and return value
  await tab.screenshot()                            -> { path, ... }
  await tab.close()                                 -> { closed: { tabId } }

Notes:
  - Use \`return <value>\` to return structured JSON.
  - DOM globals (document/window/localStorage) are trapped here; use \`await tab.eval("...")\` to run JS inside the page.
  - If the user takes control of a tab (\`user_took_control\`), the script is stopped immediately.`;

/** Code-Act help for the platform's Computer Use: Windows clicks with the left button once and scrolls elements only. */
export function computerUseCodeActHelp(os: "macos" | "windows" = "macos"): string {
  const mac = os === "macos";
  return `env.computer_use(action="script") — Computer Use Code-Act JS runtime
Globals: cua, log(...), sleep(ms), help()

cua (auto-tracks cua.lastSnapshotId and cua.lastText across every call):
  await cua.listApps()                              -> { ok, text }
  await cua.getAppState(app, { window_title?, screenshot? }?) -> { ok, snapshotId, text, imagePath? }
${
  mac
    ? `  await cua.click(elementIndex | { x, y }, opts?)   -> { ok, snapshotId, text } (opts: button?, clicks?, modifiers?)
  await cua.hover(elementIndex | { x, y }, opts?)   -> { ok, snapshotId, text }`
    : "  await cua.click(elementIndex | { x, y }, opts?)   -> { ok, snapshotId, text } (a single left click)"
}
  await cua.typeText(text, elementIndex?, opts?)    -> { ok, snapshotId, text }
  await cua.setValue(elementIndex, value, opts?)    -> { ok, snapshotId, text }
  await cua.pressKey(key, opts?)                    -> { ok, snapshotId, text }
  await cua.scroll(${mac ? "elementIndex | { x, y }" : "elementIndex"}, dir, pages?, opts?) -> { ok, snapshotId, text } (pages 1..20)
  await cua.secondaryAction(elementIndex, action, opts?) -> { ok, snapshotId, text }
  await cua.drag(fromX, fromY, toX, toY, opts?)     -> { ok, snapshotId, text }
  await cua.actions(steps, opts?)                   -> batch 1..20 steps settled once (throws on partial stop)
  cua.lastSnapshotId / cua.lastText                 -> latest snapshot id and state/diff text

opts: { snapshotId?, screenshot?: boolean, full?: boolean }
Notes:
  - Session lifecycle (start/end) stays outside script.
  - Use \`return <value>\` to return structured JSON.`;
}

export const COMPUTER_USE_CODE_ACT_HELP = computerUseCodeActHelp("macos");

const DISALLOWED_CUA_SCRIPT_ACTIONS = new Set([
  "start",
  "end",
  "stop",
  "script",
  "open_permission_flow",
  "permissions_status",
  "read_image",
  "help",
  "mode_help",
]);

function clampTimeout(timeoutMs: unknown): number {
  if (typeof timeoutMs !== "number" || !Number.isFinite(timeoutMs)) return CODE_ACT_DEFAULT_TIMEOUT_MS;
  return Math.max(100, Math.min(CODE_ACT_MAX_TIMEOUT_MS, Math.floor(timeoutMs)));
}

function sanitizeJsonValue(value: unknown, maxBytes: number): { value: unknown; truncated: boolean } {
  if (value === undefined) return { value: null, truncated: false };
  const seen = new WeakSet<object>();
  let json: string;
  try {
    json = JSON.stringify(value, (_k, v) => {
      if (typeof v === "bigint") return v.toString();
      if (typeof v === "function" || typeof v === "symbol") return undefined;
      if (v && typeof v === "object") {
        if (seen.has(v)) return "[Circular]";
        seen.add(v);
      }
      return v;
    });
  } catch {
    return { value: String(value).slice(0, maxBytes), truncated: true };
  }
  if (json === undefined) return { value: null, truncated: false };
  if (Buffer.byteLength(json, "utf8") <= maxBytes) {
    return { value: JSON.parse(json), truncated: false };
  }
  return {
    value: `${json.slice(0, Math.max(0, maxBytes - 48))}... [truncated ${Buffer.byteLength(json, "utf8")} bytes]`,
    truncated: true,
  };
}

export function extractComputerUseSnapshotId(text: string): string | null {
  const macMatch = /Computer Use state \([^)]*Snapshot:\s*([A-Za-z0-9._-]+)\)/.exec(text);
  if (macMatch) return macMatch[1];
  const winMatch = /Computer Use state \(Snapshot:\s*([A-Za-z0-9._-]+)\)/.exec(text);
  if (winMatch) return winMatch[1];
  return null;
}

function cleanChildEnv(): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = {};
  if (process.env.SystemRoot) env.SystemRoot = process.env.SystemRoot;
  if (process.env.SYSTEMROOT) env.SYSTEMROOT = process.env.SYSTEMROOT;
  if ((process.versions as Record<string, string | undefined>).electron) {
    env.ELECTRON_RUN_AS_NODE = "1";
  }
  return env;
}

function isHumanTakeoverBrowserError(res: unknown): string | null {
  if (!res || typeof res !== "object" || Array.isArray(res)) return null;
  const obj = res as Record<string, unknown>;
  if (obj.error === "user_took_control") {
    const detail = typeof obj.message === "string" && obj.message ? `: ${obj.message}` : "";
    return `user_took_control${detail}`;
  }
  return null;
}

function isHumanStopComputerUseError(raw: Record<string, unknown>): string | null {
  if (raw.ok !== false) return null;
  const msg = String(raw.error ?? "");
  if (/stopped this Computer Use session|stopped by the user|session ended by user|user_took_control|took control/i.test(msg)) {
    return msg;
  }
  return null;
}

// Executed inside an isolated Node 24 child process (`--permission --disallow-code-generation-from-strings
// --max-old-space-size=64` with empty env). Neuters outbound network APIs before creating a pristine VM context
// where all user-facing helpers and JSON parsing live inside the VM realm itself.
const CHILD_BOOTSTRAP = String.raw`
"use strict";
const vm = require("node:vm");
const readline = require("node:readline");
const net = require("node:net");
const dgram = require("node:dgram");
const dns = require("node:dns");
const http = require("node:http");
const https = require("node:https");

const writeLine = (obj) => {
  try {
    process.stdout.write(JSON.stringify(obj) + "\n");
  } catch {}
};

const finishChild = (obj) => {
  rl.close();
  let payload;
  try {
    payload = JSON.stringify(obj);
  } catch {
    payload = JSON.stringify({ type: "done", ok: false, error: "Code-Act result is not JSON-serializable" });
  }
  if (obj.type === "done" && obj.ok && Buffer.byteLength(payload, "utf8") > ${CODE_ACT_MAX_OUTPUT_BYTES} + 256) {
    const raw = JSON.stringify(obj.result);
    const maxChars = Math.max(0, ${CODE_ACT_MAX_OUTPUT_BYTES} - 64);
    payload = JSON.stringify({
      type: "done",
      ok: true,
      truncated: true,
      result: raw.slice(0, maxChars) + "... [truncated " + Buffer.byteLength(raw, "utf8") + " bytes]",
    });
  }
  process.stdout.write(payload + "\n", () => process.exit(0));
};

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });

const blockNet = () => {
  throw new Error("Network access is disabled in Code-Act sandbox");
};
net.Socket.prototype.connect = blockNet;
net.connect = blockNet;
net.createConnection = blockNet;
dgram.createSocket = blockNet;
dns.lookup = blockNet;
dns.resolve = blockNet;
if (dns.promises) {
  dns.promises.lookup = blockNet;
  dns.promises.resolve = blockNet;
}
http.request = blockNet;
http.get = blockNet;
https.request = blockNet;
https.get = blockNet;
if (typeof globalThis.fetch === "function") globalThis.fetch = blockNet;

let nextRpcId = 1;
const pendingRpcs = new Map();
let started = false;

const rpcBridge = (reqJson) =>
  new Promise((resolve) => {
    const id = nextRpcId++;
    pendingRpcs.set(id, resolve);
    const req = JSON.parse(reqJson);
    writeLine({ type: "rpc", id, ...req });
  });

const logBridge = (line) => {
  writeLine({ type: "log", line: String(line).slice(0, 2000) });
};

const sleepBridge = (ms) =>
  new Promise((resolve) => {
    const clamped = Math.max(0, Math.min(5000, Number(ms) || 0));
    setTimeout(resolve, clamped);
  });

// Runs INSIDE the VM realm to install all helpers, traps, and bindings using VM-realm objects/errors only.
const VM_SETUP_SOURCE = ${JSON.stringify(String.raw`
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
    const REF_PATTERN = /^e\d+$/;
    const lastSnapshots = new Map();
    const normalizeTargetArg = (input) => {
      if (typeof input === "string") return REF_PATTERN.test(input) ? { ref: input } : { target: input };
      if (input && typeof input === "object" && !Array.isArray(input)) return Object.assign({}, input);
      throw new Error("Expected an element ref ('e12'), target selector ('text=Save'), or coordinate object ({ x, y })");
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
      tab.navigate = async (url) => {
        const res = syncMeta(await browserCall("navigate", { tabId, url }));
        lastSnapshots.delete(tabId);
        return res;
      };
      tab.click = async (target) => syncMeta(await browserCall("click", Object.assign({ tabId }, normalizeTargetArg(target))));
      tab.fill = async (target, text) => syncMeta(await browserCall("fill", Object.assign({ tabId }, normalizeTargetArg(target), { text: String(text) })));
      tab.press = async (key, target) => syncMeta(await browserCall("press", Object.assign({ tabId, key: String(key) }, target === undefined ? {} : normalizeTargetArg(target))));
      tab.scroll = async (opts) => {
        if (typeof opts === "string") return syncMeta(await browserCall("scroll", Object.assign({ tabId }, normalizeTargetArg(opts))));
        if (typeof opts === "number") return syncMeta(await browserCall("scroll", { tabId, y: opts }));
        if (opts && typeof opts === "object" && !Array.isArray(opts)) return syncMeta(await browserCall("scroll", Object.assign({ tabId }, opts)));
        throw new Error("scroll expects pixels ({ y: 600 } or 600) or a target ref/selector");
      };
      tab.select = async (target, value) => syncMeta(await browserCall("select", Object.assign({ tabId }, normalizeTargetArg(target), { value: String(value) })));
      tab.wait = async (cond) => {
        if (typeof cond === "string") return syncMeta(await browserCall("wait", { tabId, text: cond }));
        if (cond && typeof cond === "object" && !Array.isArray(cond)) return syncMeta(await browserCall("wait", Object.assign({ tabId }, cond)));
        throw new Error("wait expects a text string or condition object ({ text, selector, urlContains, timeoutMs })");
      };
      tab.actions = async (steps) => {
        const res = syncMeta(await browserCall("actions", { tabId, steps }));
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
`)};

rl.on("line", (line) => {
  let msg;
  try { msg = JSON.parse(line); } catch { return; }
  if (msg.type === "rpc_res") {
    const resolve = pendingRpcs.get(msg.id);
    if (resolve) {
      pendingRpcs.delete(msg.id);
      resolve(JSON.stringify(msg.ok ? { ok: true, value: msg.value } : { ok: false, error: msg.error }));
    }
    return;
  }
  if (msg.type === "init" && !started) {
    started = true;
    const ctx = vm.createContext(Object.create(null), {
      name: "comma-code-act:" + msg.mode,
      codeGeneration: { strings: false, wasm: false },
    });
    try {
      const setupFn = new vm.Script(VM_SETUP_SOURCE, { filename: "code-act-setup.js" }).runInContext(ctx);
      setupFn(msg.mode, msg.helpText, rpcBridge, logBridge, sleepBridge);
    } catch (err) {
      finishChild({ type: "done", ok: false, error: "Sandbox setup failed: " + String(err) });
      return;
    }
    const wrapped = "(async () => { " + msg.code + "\n})()";
    let script;
    try {
      script = new vm.Script(wrapped, { filename: "code-act.js" });
    } catch (err) {
      finishChild({ type: "done", ok: false, error: "SyntaxError: " + (err && err.message ? err.message : String(err)) });
      return;
    }
    Promise.resolve()
      .then(() => script.runInContext(ctx, { timeout: msg.timeoutMs }))
      .then(
        (result) => {
          finishChild({ type: "done", ok: true, result: result === undefined ? null : result });
        },
        (err) => {
          const message = err && typeof err === "object" && "name" in err && "message" in err
            ? String(err.name) + ": " + String(err.message)
            : String(err);
          finishChild({ type: "done", ok: false, error: message });
        },
      );
  }
});
`;

async function runIsolatedCodeAct(options: {
  mode: CodeActMode;
  helpText?: string;
  code: string;
  timeoutMs?: number;
  signal?: AbortSignal;
  onRpc: (
    msg: { kind: string; module?: string; api?: string; action?: string; input?: Record<string, unknown> },
    signal: AbortSignal,
  ) => Promise<{ ok: true; value: unknown } | { ok: false; error: string; fatal?: boolean }>;
  getCallCount: () => number;
}): Promise<CodeActRunResult> {
  const code = options.code;
  if (!code || !code.trim()) {
    return { ok: false, error: "'code' must be a non-empty JavaScript string", logs: [], calls: 0 };
  }
  if (Buffer.byteLength(code, "utf8") > CODE_ACT_MAX_CODE_BYTES) {
    return { ok: false, error: `'code' exceeds ${CODE_ACT_MAX_CODE_BYTES} byte limit`, logs: [], calls: 0 };
  }
  if (options.signal?.aborted) {
    return { ok: false, error: "Code-Act script was cancelled", logs: [], calls: 0 };
  }

  const timeoutMs = clampTimeout(options.timeoutMs);
  const logs: string[] = [];

  return new Promise<CodeActRunResult>((resolve) => {
    const child = spawn(
      process.execPath,
      [
        "--permission",
        "--disallow-code-generation-from-strings",
        `--max-old-space-size=${CODE_ACT_HEAP_LIMIT_MB}`,
        "-e",
        CHILD_BOOTSTRAP,
      ],
      {
        env: cleanChildEnv(),
        stdio: ["pipe", "pipe", "pipe"],
        windowsHide: true,
      },
    );

    let settled = false;
    let stderr = "";
    const rpcAbort = new AbortController();

    const finish = (outcome: CodeActRunResult) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      rpcAbort.abort();
      options.signal?.removeEventListener("abort", onAbort);
      try {
        child.kill("SIGKILL");
      } catch {}
      resolve(outcome);
    };

    const onAbort = () =>
      finish({
        ok: false,
        error: "Code-Act script was cancelled",
        logs,
        calls: options.getCallCount(),
      });

    const timer = setTimeout(() => {
      finish({
        ok: false,
        error: `Code-Act script timed out after ${timeoutMs}ms`,
        logs,
        calls: options.getCallCount(),
      });
    }, timeoutMs);

    options.signal?.addEventListener("abort", onAbort, { once: true });
    child.stdin.on("error", () => {});
    child.on("error", (err) =>
      finish({
        ok: false,
        error: `Code-Act sandbox failed to start: ${err.message}`,
        logs,
        calls: options.getCallCount(),
      }),
    );
    child.stderr.on("data", (chunk: Buffer) => {
      if (stderr.length < 2048) stderr += chunk.toString("utf8");
    });
    child.on("exit", (exitCode, exitSignal) => {
      if (settled) return;
      const detail = stderr.trim()
        ? `: ${stderr.trim().slice(0, 300)}`
        : exitSignal
          ? ` (signal ${exitSignal})`
          : exitCode !== null
            ? ` (exit ${exitCode})`
            : "";
      finish({
        ok: false,
        error: `Code-Act sandbox terminated unexpectedly (memory limit or crash)${detail}`,
        logs,
        calls: options.getCallCount(),
      });
    });

    const rl = createInterface({ input: child.stdout, crlfDelay: Infinity });
    rl.on("line", (line) => {
      if (settled) return;
      let msg: Record<string, unknown>;
      try {
        msg = JSON.parse(line) as Record<string, unknown>;
      } catch {
        return;
      }
      if (msg.type === "log") {
        if (logs.length < CODE_ACT_MAX_LOG_LINES && typeof msg.line === "string") {
          logs.push(msg.line.slice(0, 2000));
        }
        return;
      }
      if (msg.type === "done") {
        if (msg.ok === true) {
          const { value, truncated } = sanitizeJsonValue(msg.result, CODE_ACT_MAX_OUTPUT_BYTES);
          const wasTruncated = truncated || msg.truncated === true;
          finish({
            ok: true,
            result: value,
            logs,
            calls: options.getCallCount(),
            ...(wasTruncated ? { truncated: true } : {}),
          });
        } else {
          finish({
            ok: false,
            error: typeof msg.error === "string" ? msg.error : "Code-Act script failed",
            logs,
            calls: options.getCallCount(),
          });
        }
        return;
      }
      if (msg.type === "rpc" && typeof msg.id === "number") {
        const rpcId = msg.id;
        const input = msg.input && typeof msg.input === "object" && !Array.isArray(msg.input)
          ? (msg.input as Record<string, unknown>)
          : {};
        if (settled || rpcAbort.signal.aborted) return;
        options
          .onRpc(
            {
              kind: String(msg.kind ?? ""),
              module: typeof msg.module === "string" ? msg.module : undefined,
              api: typeof msg.api === "string" ? msg.api : undefined,
              action: typeof msg.action === "string" ? msg.action : undefined,
              input,
            },
            rpcAbort.signal,
          )
          .then(
            (res) => {
              if (settled || rpcAbort.signal.aborted) return;
              if (!res.ok && res.fatal) {
                finish({
                  ok: false,
                  error: res.error,
                  logs,
                  calls: options.getCallCount(),
                });
                return;
              }
              child.stdin.write(JSON.stringify({ type: "rpc_res", id: rpcId, ...res }) + "\n");
            },
            (err) => {
              if (settled || rpcAbort.signal.aborted) return;
              const message = err instanceof Error ? err.message : String(err);
              child.stdin.write(JSON.stringify({ type: "rpc_res", id: rpcId, ok: false, error: message }) + "\n");
            },
          );
      }
    });

    const helpText = options.mode === "browser" ? BROWSER_CODE_ACT_HELP : (options.helpText ?? COMPUTER_USE_CODE_ACT_HELP);
    child.stdin.write(JSON.stringify({ type: "init", mode: options.mode, code, timeoutMs, helpText }) + "\n");
  });
}

/** Runs an isolated In-App Browser Code-Act script (`comma run`). */
export function runBrowserCodeAct(options: {
  code: string;
  timeoutMs?: number;
  signal?: AbortSignal;
  invoke: BrowserCodeActInvoke;
}): Promise<CodeActRunResult> {
  let calls = 0;
  return runIsolatedCodeAct({
    mode: "browser",
    code: options.code,
    timeoutMs: options.timeoutMs,
    signal: options.signal,
    getCallCount: () => calls,
    onRpc: async (msg, signal) => {
      if (msg.kind !== "browser" || !msg.module || !msg.api) {
        return { ok: false, error: "Invalid browser RPC request" };
      }
      if (signal.aborted) return { ok: false, error: "Code-Act script was cancelled" };
      calls++;
      try {
        const value = await options.invoke(msg.module, msg.api, msg.input ?? {}, signal);
        const takeover = msg.module === "in-app-browser" ? isHumanTakeoverBrowserError(value) : null;
        if (takeover) {
          return { ok: false, error: `in-app-browser.${msg.api} failed (${takeover})`, fatal: true };
        }
        return { ok: true, value };
      } catch (err) {
        return { ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    },
  });
}

export type ComputerUseCodeActState = {
  lastSnapshotId: string;
  lastText: string;
  lastImageResult?: Record<string, unknown>;
};

/** Runs an isolated Computer Use Code-Act script (`env.computer_use(action="script")`). */
export async function runComputerUseCodeAct(options: {
  os?: "macos" | "windows";
  code: string;
  timeoutMs?: number;
  signal?: AbortSignal;
  invoke: ComputerUseCodeActInvoke;
}): Promise<{ outcome: CodeActRunResult; state: ComputerUseCodeActState }> {
  let calls = 0;
  let lastSnapshotId = "";
  let lastText = "";
  let lastImageResult: Record<string, unknown> | undefined;

  const outcome = await runIsolatedCodeAct({
    mode: "computer_use",
    helpText: computerUseCodeActHelp(options.os),
    code: options.code,
    timeoutMs: options.timeoutMs,
    signal: options.signal,
    getCallCount: () => calls,
    onRpc: async (msg, signal) => {
      if (msg.kind !== "cua" || !msg.action) {
        return { ok: false, error: "Invalid Computer Use RPC request" };
      }
      if (signal.aborted) return { ok: false, error: "Code-Act script was cancelled" };
      const normalized = msg.action.trim().replaceAll("-", "_").toLowerCase();
      if (DISALLOWED_CUA_SCRIPT_ACTIONS.has(normalized)) {
        return { ok: false, error: `'${normalized}' cannot be called from inside a Computer Use script` };
      }
      calls++;
      try {
        const raw = await options.invoke(normalized, msg.input ?? {}, signal);
        const humanStop = isHumanStopComputerUseError(raw);
        if (humanStop) {
          return { ok: false, error: humanStop, fatal: true };
        }
        if (raw.ok === false) {
          return { ok: false, error: `cua.${normalized} failed: ${String(raw.error ?? "unknown error")}` };
        }
        const text = typeof raw.text === "string" ? raw.text : "";
        if (text) {
          lastText = text;
          const foundId = extractComputerUseSnapshotId(text);
          if (foundId) lastSnapshotId = foundId;
        }
        // Only attach a screenshot if the final action in the script produced one (never attach a stale earlier screenshot).
        lastImageResult = typeof raw.image_path === "string" && raw.image_path ? raw : undefined;
        const { inline_image_base64: _inline, ...scriptRaw } = raw;
        return {
          ok: true,
          value: {
            ok: true,
            snapshotId: lastSnapshotId || undefined,
            text,
            ...(typeof raw.image_path === "string" ? { imagePath: raw.image_path } : {}),
            raw: scriptRaw,
          },
        };
      } catch (err) {
        return { ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    },
  });

  return {
    outcome,
    state: { lastSnapshotId, lastText, lastImageResult },
  };
}
