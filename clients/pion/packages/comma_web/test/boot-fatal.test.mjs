// Regression tests for invar:fatal boot & runtime error handling in
// clients/pion/packages/comma_web/web/index.html and task-panel.html.
// Executes the actual <script type="module"> from each HTML entry against a
// lightweight DOM harness with zero external dependencies.

import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const webDir = path.resolve(here, "../web");

class FakeElement {
  constructor(tag, id = "") {
    this.tagName = tag.toUpperCase();
    this.id = id;
    this.textContent = "";
    this.style = { cssText: "" };
    this.attrs = new Map();
    this.children = [];
    this.parentNode = null;
  }
  get isConnected() {
    return this.parentNode !== null;
  }
  setAttribute(name, value) {
    this.attrs.set(name, String(value));
  }
  getAttribute(name) {
    return this.attrs.has(name) ? this.attrs.get(name) : null;
  }
  append(...nodes) {
    for (const node of nodes) {
      if (node.parentNode) node.remove();
      node.parentNode = this;
      this.children.push(node);
    }
  }
  remove() {
    if (!this.parentNode) return;
    const idx = this.parentNode.children.indexOf(this);
    if (idx >= 0) this.parentNode.children.splice(idx, 1);
    this.parentNode = null;
  }
  getContext(_kind) {
    return null;
  }
}

function createFakeDom(initialBootText) {
  const body = new FakeElement("body");
  const canvas = new FakeElement("canvas", "c");
  const boot = new FakeElement("div", "boot");
  boot.textContent = initialBootText;
  body.append(canvas, boot);

  const listeners = new Map();
  const win = {
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    removeEventListener(type, fn) {
      const list = listeners.get(type);
      if (!list) return;
      const idx = list.indexOf(fn);
      if (idx >= 0) list.splice(idx, 1);
    },
    dispatchEvent(event) {
      const list = listeners.get(event.type) || [];
      for (const fn of [...list]) fn(event);
      return true;
    },
    __mbhost: {
      env: () => "",
      faceAddAsync: async () => true,
      requestFrame: () => {},
      backendKind: () => "webgl2",
      backendInfo: () => ({ backend: "webgl2", requested: "webgl2", fallbackReason: null }),
    },
  };

  const doc = {
    body,
    documentElement: { className: "" },
    getElementById(id) {
      return body.children.find((el) => el.id === id) || null;
    },
    querySelector() {
      return null;
    },
    createElement(tag) {
      return new FakeElement(tag);
    },
  };

  return { win, doc, body, canvas, boot };
}

function extractModuleScript(htmlPath) {
  const html = fs.readFileSync(htmlPath, "utf8");
  const m = html.match(/<script\s+type="module">([\s\S]*?)<\/script>/);
  assert.ok(m, `expected <script type="module"> in ${path.basename(htmlPath)}`);
  return m[1];
}

function buildStubImportMap() {
  const mod = (code) => `data:text/javascript;base64,${Buffer.from(code, "utf8").toString("base64")}`;
  return {
    "/pion_wasm_rt_web.min.mjs": mod(
      "export function createPionRuntime(opts) { return globalThis.__bootTest.createPionRuntime(opts); }",
    ),
    "/pion_host_bridge.mjs": mod(
      "export function attachHostBridge(rt, hooks) { return globalThis.__bootTest.attachHostBridge(rt, hooks); }",
    ),
    "/store-bridge.mjs": mod(
      "export async function initCommaWebBridge() { return {}; }",
    ),
    "/collab-guest-net.mjs": mod(
      "export function attachCollabGuestBridge() {}",
    ),
    "/web-views.mjs": mod(
      "export function installWebViews() {}",
    ),
    "/wb-ws-bridge.mjs": mod(
      "export function createWbWsBridge() { return { open() { return false; }, send() { return false; }, close() {}, closeAll() {} }; }",
    ),
    "/telegram-panel.mjs": mod(
      "export async function waitForTelegram() { return null; } export function attachTelegramPanelBridge() {}",
    ),
  };
}

let importCounter = 0;

async function runEntry(htmlFile, { initialBootText, onMain }) {
  const { win, doc, body, canvas, boot } = createFakeDom(initialBootText);
  let hooksRef = null;
  let enterCalls = 0;

  const saved = {
    window: globalThis.window,
    document: globalThis.document,
    location: globalThis.location,
    fetch: globalThis.fetch,
    WebAssembly: globalThis.WebAssembly,
    setTimeout: globalThis.setTimeout,
    __bootTest: globalThis.__bootTest,
  };

  const stubMap = buildStubImportMap();
  const rawScript = extractModuleScript(path.join(webDir, htmlFile));
  const rewritten =
    rawScript.replace(/from\s+"(\/[^"]+\.mjs)"/g, (_, spec) => {
      const mapped = stubMap[spec];
      assert.ok(mapped, `unexpected module import ${spec} in ${htmlFile}`);
      return `from "${mapped}"`;
    }) + `\n// run-${++importCounter}\n`;

  try {
    globalThis.window = win;
    globalThis.document = doc;
    globalThis.location = { pathname: "/", search: "", hash: "", origin: "http://localhost" };
    globalThis.fetch = async () => ({
      ok: true,
      status: 200,
      headers: { get: () => "16" },
      clone() {
        return this;
      },
      async arrayBuffer() {
        return new ArrayBuffer(16);
      },
    });
    const fakeInstance = {
      exports: {
        main(argc, argv) {
          onMain({ win, doc, canvas, hooks: hooksRef, argc, argv });
        },
      },
    };
    globalThis.WebAssembly = {
      async instantiateStreaming() {
        return { instance: fakeInstance };
      },
      async instantiate() {
        return { instance: fakeInstance };
      },
    };
    globalThis.setTimeout = () => 0;
    globalThis.__bootTest = {
      createPionRuntime() {
        return {
          imports: {},
          bindExports() {},
          getMemory() {
            return { buffer: new ArrayBuffer(1024 * 1024) };
          },
        };
      },
      attachHostBridge(_rt, hooks) {
        hooksRef = hooks;
        return {
          frameTimes: [],
          enter(fn, ...args) {
            enterCalls++;
            return fn(...args);
          },
        };
      },
    };

    const dataUrl = `data:text/javascript;base64,${Buffer.from(rewritten, "utf8").toString("base64")}`;
    await import(dataUrl);
    for (let i = 0; i < 20; i++) await Promise.resolve();

    const cleanup = () => {
      for (const [k, v] of Object.entries(saved)) {
        if (v === undefined) delete globalThis[k];
        else globalThis[k] = v;
      }
    };
    return { win, doc, body, canvas, boot, hooks: hooksRef, enterCalls, cleanup };
  } catch (err) {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete globalThis[k];
      else globalThis[k] = v;
    }
    throw err;
  }
}

for (const entry of [
  { file: "index.html", initialBootText: "Comma" },
  { file: "task-panel.html", initialBootText: "Opening Task panel…" },
]) {
  test(`${entry.file}: WebGL2 unavailable dispatches invar:fatal and shows boot error via bridge.enter`, async () => {
    const ctx = await runEntry(entry.file, {
      initialBootText: entry.initialBootText,
      onMain({ win, canvas }) {
        // Mirror invar@ed373d97 host.js: setupGL() fails when getContext("webgl2") returns null,
        // dispatches invar:fatal, and returns normally without throwing.
        const gl = canvas.getContext("webgl2");
        assert.equal(gl, null);
        const err = new Error("WebGL2 context unavailable");
        win.dispatchEvent({
          type: "invar:fatal",
          detail: { backend: "none", reason: "webgl2-failed", error: err },
          cancelable: true,
        });
      },
    });
    try {
      const { win, doc, boot, enterCalls } = ctx;
      assert.equal(enterCalls, 1, "entry should start Wasm via bridge.enter");
      assert.ok(win.__bootError && win.__bootError.includes("WebGL2 context unavailable"));
      assert.equal(doc.getElementById("boot"), boot);
      assert.equal(boot.getAttribute("role"), "alert");
      assert.ok(boot.textContent.includes("WebGL2 context unavailable"));
      assert.notEqual(boot.textContent, entry.initialBootText);
    } finally {
      ctx.cleanup();
    }
  });

  test(`${entry.file}: post-first-frame invar:fatal recreates role=alert overlay and keeps first error idempotent`, async () => {
    const ctx = await runEntry(entry.file, {
      initialBootText: entry.initialBootText,
      onMain({ hooks }) {
        hooks.onFirstFrame(12.5);
      },
    });
    try {
      const { win, doc, boot } = ctx;
      assert.equal(win.__invarReady, true);
      assert.equal(boot.isConnected, false, "#boot should be removed after first frame");
      assert.equal(doc.getElementById("boot"), null);
      assert.equal(win.__bootError, undefined);

      // Runtime fatal after first frame (e.g. Wasm trap or GPU loss).
      win.dispatchEvent({
        type: "invar:fatal",
        detail: { backend: "none", reason: "wasm-trap", error: new Error("runtime unreachable") },
        cancelable: true,
      });

      const firstError = win.__bootError;
      assert.ok(firstError && firstError.includes("runtime unreachable"));
      const overlay = doc.getElementById("boot");
      assert.ok(overlay, "overlay should be recreated on document.body");
      assert.equal(overlay.isConnected, true);
      assert.equal(overlay.getAttribute("role"), "alert");
      assert.ok(overlay.textContent.includes("runtime unreachable"));

      // Duplicate invar:fatal must not overwrite the first __bootError or message.
      win.dispatchEvent({
        type: "invar:fatal",
        detail: { backend: "none", reason: "secondary-failure", error: new Error("second error") },
        cancelable: true,
      });

      assert.equal(win.__bootError, firstError);
      assert.ok(overlay.textContent.includes("runtime unreachable"));
      assert.ok(!overlay.textContent.includes("second error"));
    } finally {
      ctx.cleanup();
    }
  });
}
