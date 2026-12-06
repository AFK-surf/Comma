// Computer Use on Windows maps the background-mode actions onto Cua Driver's tools: get_app_state finds the app's
// window and reads it, actions address that snapshot's elements by index and return the window's new state. The
// driver here is a scripted connection that records the calls it gets.
import assert from "node:assert/strict";
import { test } from "node:test";
import { Effect } from "effect";
import { type DriverConnection, makeWindowsComputerUse, windowsKeys } from "../../src/connector/computer-use-windows.ts";

const run = <A>(effect: Effect.Effect<A>) => Effect.runPromise(effect);

const notepadState = (value = "") => ({
  structured: {
    app_name: "notepad.exe",
    window_title: "Untitled - Notepad",
    capture_id: "capture_1",
    screenshot_width: 754,
    screenshot_height: 512,
    tree_markdown: `- Window "Untitled - Notepad"\n  - [0] Edit "Text Editor" [value="${value}" actions=[set_value,scroll]]\n  - [3] Button "Minimize" [actions=[invoke]]`,
    elements: [
      { element_index: 0, element_token: "s00000001:0", screenshot_frame: { x: 0, y: 50, w: 752, h: 437 } },
      { element_index: 3, element_token: "s00000001:3", actions: ["invoke"], screenshot_frame: { x: 613, y: 0, w: 47, h: 30 } },
      { element_index: 8, element_token: "s00000001:8", actions: ["expand"], screenshot_frame: { x: 66, y: 30, w: 52, h: 19 } },
    ],
  },
  image: { data: Buffer.from("png").toString("base64"), mimeType: "image/png" },
  text: "",
  isError: false,
});

function fakeDriver() {
  const calls: Array<[string, Record<string, unknown>]> = [];
  let typed = "";
  const connection: DriverConnection = {
    async callTool(name, args) {
      calls.push([name, args]);
      switch (name) {
        case "list_apps":
          return {
            structured: {
              apps: [
                { name: "explorer.exe", pid: 10, running: true },
                { name: "Notepad", bundle_id: "C:\\Windows\\system32\\notepad.exe", pid: 1140, running: true },
              ],
            },
            text: "",
            isError: false,
          };
        case "list_windows":
          return {
            structured: {
              windows: [
                { pid: 1140, title: "Hidden", window_id: 7, minimized: true, z_index: 0 },
                { pid: 1140, title: "Untitled - Notepad", window_id: 131594, is_on_screen: true, z_index: 1 },
              ],
            },
            text: "",
            isError: false,
          };
        case "get_window_state":
          return notepadState(typed);
        case "type_text":
          // Like Notepad: background typing is dropped, and the driver says the foreground would take it.
          if (args.delivery_mode === "background")
            return { structured: { delivery: { mode: "background" }, escalation: { reason: "delivery_failed", target: "foreground" } }, text: "", isError: false };
          typed += String(args.text);
          return { structured: {}, text: "", isError: false };
        case "click":
          // Like Notepad's menus: ExpandCollapse is listed and refused.
          if (args.action === "expand") return { structured: { error: { message: "ExpandCollapse.Expand failed: 0x80040200" } }, text: "", isError: true };
          return { structured: {}, text: "", isError: false };
        case "set_value":
          return { structured: { error: { message: "element is read-only" } }, text: "", isError: true };
        default:
          return { structured: {}, text: "", isError: false };
      }
    },
    close: async () => {},
  };
  return { calls, connection };
}

function windowsComputerUse(full = false) {
  const driver = fakeDriver();
  const stored: unknown[] = [];
  const cu = makeWindowsComputerUse(
    {
      executable: "cua-driver.exe",
      home: "home",
      cursorThemes: "themes",
      env: {},
      storeImage: (response) =>
        full
          ? Effect.fail(new Error("computer_use screenshot storage is full; retry after screenshots expire"))
          : Effect.sync(() => (stored.push(response), { ok: true, image_path: "capture-1.png", image_width: response.imageWidth })),
    },
    async () => driver.connection,
  );
  return { cu, calls: driver.calls, stored };
}

test("TestWindowsSessionShowsTheBrandCursor", async () => {
  const { cu, calls } = windowsComputerUse();
  assert.equal((await run(cu.call("start", {}))).ok, true);
  assert.deepEqual(calls.find(([name]) => name === "start_session")![1], { cursor_theme: { theme_id: "comma.brand" } });
});

test("TestWindowsGetAppStateReadsTheAppsWindowWithItsScreenshot", async () => {
  const { cu, calls, stored } = windowsComputerUse();
  const state = await run(cu.call("get_app_state", { app: "notepad" }));
  assert.equal(state.ok, true);
  assert.equal(state.image_path, "capture-1.png");
  assert.match(String(state.text), /Computer Use state \(Snapshot: w1\)/);
  assert.match(String(state.text), /\[0\] Edit "Text Editor"/);
  assert.match(String(state.text), /ScreenshotSize: 754x512/);
  assert.equal(stored.length, 1);
  // The open window, not the minimized one.
  assert.deepEqual(calls.find(([name]) => name === "get_window_state")![1], {
    pid: 1140,
    window_id: 131594,
    tree_format: "both",
    include_screenshot: true,
    max_image_dimension: 1568,
  });
});

test("TestWindowsActionThatRanIsNotFailedByAFullScreenshotStore", async () => {
  const { cu, calls } = windowsComputerUse(true);
  assert.equal((await run(cu.call("get_app_state", { app: "notepad" }))).ok, true);
  const clicked = await run(cu.call("click", { snapshot_id: "w1", element_index: 3 }));
  // The click reached the driver, so the result says it completed: the agent must not click again.
  assert.equal(calls.filter(([name]) => name === "click").length, 1);
  assert.equal(clicked.ok, true);
  assert.equal(clicked.image_path, undefined);
  assert.match(String(clicked.text), /Snapshot: w2/);
  assert.match(String(clicked.text), /computer_use screenshot storage is full/);
});

test("TestWindowsActionsAddressSnapshotElementsAndReturnTheNewState", async () => {
  const { cu, calls } = windowsComputerUse();
  const first = await run(cu.call("get_app_state", { app: "Notepad", window_title: "untitled" }));
  assert.equal(first.ok, true);
  const typed = await run(cu.call("type_text", { snapshot_id: "w1", element_index: 0, text: "hello" }));
  assert.match(String(typed.text), /value="hello"/);
  assert.match(String(typed.text), /Snapshot: w2/);
  // Background first; the foreground only once the driver says the background failed, and the result says so.
  assert.deepEqual(
    calls.filter(([name]) => name === "type_text").map(([, args]) => args),
    [
      { pid: 1140, window_id: 131594, text: "hello", element_token: "s00000001:0", delivery_mode: "background" },
      { pid: 1140, window_id: 131594, text: "hello", element_token: "s00000001:0", delivery_mode: "foreground" },
    ],
  );
  assert.match(String(typed.text), /sent in the foreground/);

  const clicked = await run(cu.call("click", { snapshot_id: "w2", element_index: 3 }));
  assert.doesNotMatch(String(clicked.text), /foreground/);
  assert.deepEqual(calls.find(([name]) => name === "click")![1], { pid: 1140, window_id: 131594, element_token: "s00000001:3", delivery_mode: "background" });

  // A menu without Invoke opens through ExpandCollapse, and with a real click in the foreground where it refuses that.
  const opened = await run(cu.call("click", { snapshot_id: "w2", element_index: 8 }));
  assert.equal(opened.ok, true);
  assert.match(String(opened.text), /sent in the foreground/);
  assert.deepEqual(
    calls.filter(([name]) => name === "click").slice(1, 3).map(([, args]) => args),
    [
      { pid: 1140, window_id: 131594, element_token: "s00000001:8", action: "expand", delivery_mode: "background" },
      { pid: 1140, window_id: 131594, element_token: "s00000001:8", delivery_mode: "foreground" },
    ],
  );

  await run(cu.call("click", { snapshot_id: "w2", x: 20, y: 30 }));
  assert.deepEqual(calls.filter(([name]) => name === "click")[3]![1], { pid: 1140, window_id: 131594, x: 20, y: 30, capture_id: "capture_1", delivery_mode: "background" });

  await run(cu.call("press_key", { snapshot_id: "w2", key: "cmd+s" }));
  assert.deepEqual(calls.find(([name]) => name === "hotkey")![1], { pid: 1140, window_id: 131594, keys: ["ctrl", "s"], delivery_mode: "background" });

  await run(cu.call("scroll", { snapshot_id: "w2", element_index: 0, direction: "down" }));
  assert.deepEqual(calls.find(([name]) => name === "scroll")![1], { pid: 1140, window_id: 131594, x: 376, y: 268.5, direction: "down", by: "page", amount: 1, delivery_mode: "background" });
});

test("TestWindowsFailuresComeBackAsResults", async () => {
  const { cu } = windowsComputerUse();
  assert.deepEqual(await run(cu.call("click", { element_index: 0 })), { ok: false, error: "'snapshot_id' is required; call get_app_state first" });
  assert.match(String((await run(cu.call("get_app_state", { app: "Paint" }))).error), /not running/);
  await run(cu.call("get_app_state", { app: "notepad" }));
  assert.deepEqual(await run(cu.call("set_value", { snapshot_id: "w1", element_index: 0, value: "x" })), { ok: false, error: "element is read-only" });
  assert.match(String((await run(cu.call("click", { snapshot_id: "w1", element_index: 9 }))).error), /element 9 is not in that snapshot/);
  assert.match(String((await run(cu.call("start", { mode: "foreground" }))).error), /background mode only/);
});

test("TestWindowsKeysNameMacModifiersAsWindowsOnes", () => {
  assert.deepEqual(windowsKeys("cmd+shift+S"), ["ctrl", "shift", "s"]);
  assert.deepEqual(windowsKeys("return"), ["enter"]);
  assert.deepEqual(windowsKeys("option+f4"), ["alt", "f4"]);
});

test("TestWindowsBatchActionsSettleOnceAndSkipScreenshotsOnRichTree", async () => {
  const calls: Array<[string, Record<string, unknown>]> = [];
  let typed = "";
  const richElements = Array.from({ length: 20 }, (_, i) => ({
    element_index: i,
    element_token: `s1:${i}`,
    actions: i === 0 ? ["set_value"] : ["invoke"],
    screenshot_frame: { x: 10, y: i * 20, w: 100, h: 18 },
  }));
  const makeRichState = (withShot: boolean) => ({
    structured: {
      app_name: "notepad.exe",
      window_title: "Rich - Notepad",
      capture_id: "cap_1",
      screenshot_width: 800,
      screenshot_height: 600,
      tree_markdown: [
        `- Window "Rich - Notepad"`,
        ...richElements.map((e) => `  - [${e.element_index}] Control "Item ${e.element_index}"${e.element_index === 0 ? ` [value="${typed}"]` : ""}`),
      ].join("\n"),
      elements: richElements,
    },
    ...(withShot ? { image: { data: Buffer.from("png").toString("base64"), mimeType: "image/png" } } : {}),
    text: "",
    isError: false,
  });
  const connection: DriverConnection = {
    async callTool(name, args) {
      calls.push([name, args]);
      if (name === "list_apps") return { structured: { apps: [{ name: "Notepad", pid: 1140, running: true }] }, text: "", isError: false };
      if (name === "list_windows") return { structured: { windows: [{ pid: 1140, title: "Rich - Notepad", window_id: 42, is_on_screen: true, z_index: 1 }] }, text: "", isError: false };
      if (name === "get_window_state") return makeRichState(args.include_screenshot === true);
      if (name === "type_text") {
        typed += String(args.text);
        return { structured: {}, text: "", isError: false };
      }
      return { structured: {}, text: "", isError: false };
    },
    close: async () => {},
  };
  const cu = makeWindowsComputerUse(
    {
      executable: "cua-driver.exe",
      home: "home",
      cursorThemes: "themes",
      env: {},
      storeImage: () => Effect.succeed({ ok: true, image_path: "capture-rich.png" }),
    },
    async () => connection,
  );

  const initial = await run(cu.call("get_app_state", { app: "notepad" }));
  assert.equal(initial.ok, true);
  assert.equal(initial.image_path, "capture-rich.png");

  const batched = await run(
    cu.call("actions", {
      snapshot_id: "w1",
      steps: [
        { op: "click", element_index: 1 },
        { op: "type_text", element_index: 0, text: "batch-ok" },
        { op: "press_key", key: "return" },
      ],
    }),
  );
  assert.equal(batched.ok, true);
  assert.equal(batched.image_path, undefined, "element batch on a rich tree skips screenshot by default");
  assert.match(String(batched.text), /Completed 3\/3 steps\./);
  assert.match(String(batched.text), /<app_state_diff base="w1">/);
  assert.match(String(batched.text), /batch-ok/);
  // Only 2 get_window_state calls total: 1 for get_app_state + 1 at end of 3-step batch.
  const stateCalls = calls.filter(([name]) => name === "get_window_state");
  assert.equal(stateCalls.length, 2);
  assert.equal(stateCalls[0]![1].include_screenshot, true);
  assert.equal(stateCalls[1]![1].include_screenshot, false);
});

test("TestWindowsDesktopHoldBlocksActionsForegroundEscalationWaitsAndClearsSnapshots", async () => {
  let held = false;
  const listeners = new Set<(next: boolean) => void>();
  const setHeld = (next: boolean) => {
    held = next;
    for (const listener of [...listeners]) listener(next);
  };
  let holdOnBackgroundType = false;
  const calls: Array<[string, Record<string, unknown>]> = [];
  const stored: unknown[] = [];
  const base = fakeDriver();
  const connection: DriverConnection = {
    async callTool(name, args) {
      calls.push([name, args]);
      const res = await base.connection.callTool(name, args);
      if (name === "type_text" && args.delivery_mode === "background" && holdOnBackgroundType) {
        holdOnBackgroundType = false;
        setHeld(true);
      }
      return res;
    },
    close: async () => {},
  };
  const timers: Array<{ ms: number; fire: () => void; cancelled: boolean }> = [];
  const cu = makeWindowsComputerUse(
    {
      executable: "cua-driver.exe",
      home: "home",
      cursorThemes: "themes",
      env: {},
      storeImage: (response) => Effect.sync(() => (stored.push(response), { ok: true, image_path: "capture-win.png" })),
      isHeld: () => held,
      watchHold: (listener) => {
        listeners.add(listener);
        return () => void listeners.delete(listener);
      },
      after: (ms, f) => {
        const entry = { ms, fire: f, cancelled: false };
        timers.push(entry);
        return () => {
          entry.cancelled = true;
        };
      },
    },
    async () => connection,
  );

  // Initial snapshot succeeds while unheld.
  assert.equal((await run(cu.call("get_app_state", { app: "notepad" }, "s1"))).ok, true);
  assert.equal(stored.length, 1);

  // Hold firing right after background type_text MUST block foreground escalation and clear snapshots.
  holdOnBackgroundType = true;
  const escalated = await run(cu.call("type_text", { snapshot_id: "w1", element_index: 0, text: "hi" }, "s1"));
  assert.equal(escalated.ok, false);
  assert.equal(escalated.error_code, "user_took_control");
  const typeCalls = calls.filter(([name]) => name === "type_text");
  assert.equal(typeCalls.length, 1, "must never escalate to foreground once user took control");
  assert.equal(typeCalls[0]![1].delivery_mode, "background");

  // Releasing hold still rejects stale pre-takeover snapshot `w1` (cleared on takeover).
  setHeld(false);
  const stale = await run(cu.call("click", { snapshot_id: "w1", element_index: 3 }, "s1"));
  assert.equal(stale.ok, false);
  assert.match(String(stale.error), /no longer known/);

  // Re-capture fresh snapshot `w2`, start a batch with `wait`, then trigger hold mid-wait: cancels immediately.
  assert.equal((await run(cu.call("get_app_state", { app: "notepad" }, "s1"))).ok, true);
  const batchPromise = run(
    cu.call(
      "actions",
      { snapshot_id: "w2", steps: [{ op: "wait", milliseconds: 5000 }, { op: "click", element_index: 3 }] },
      "s1",
    ),
  );
  await Promise.resolve();
  assert.equal(timers.length, 1);
  setHeld(true);
  const abortedBatch = await batchPromise;
  assert.equal(abortedBatch.ok, false);
  assert.equal(abortedBatch.error_code, "user_took_control");
  assert.equal(timers[0]!.cancelled, true);
  assert.equal(calls.filter(([name]) => name === "click").length, 0);
  await run(cu.shutdown);
});

test("TestWindowsSingleOwnerSessionIsolationAndIdleExpiry", async () => {
  let now = 1_000_000;
  let closed = 0;
  const base = fakeDriver();
  const connection: DriverConnection = {
    callTool: (name, args) => base.connection.callTool(name, args),
    close: async () => {
      closed++;
    },
  };
  const cu = makeWindowsComputerUse(
    {
      executable: "cua-driver.exe",
      home: "home",
      cursorThemes: "themes",
      env: {},
      storeImage: () => Effect.succeed({ ok: true, image_path: "capture-1.png" }),
      nowMs: () => now,
      idleTimeoutMs: 10_000,
    },
    async () => connection,
  );

  // Session A owns Windows Computer Use.
  assert.equal((await run(cu.call("start", {}, "sess-A"))).ok, true);
  assert.equal((await run(cu.call("get_app_state", { app: "notepad" }, "sess-A"))).ok, true);

  // Session B cannot start, act, or end Session A's driver.
  const foreignStart = await run(cu.call("start", {}, "sess-B"));
  assert.equal(foreignStart.ok, false);
  assert.match(String(foreignStart.error), /another session/);

  const foreignAction = await run(cu.call("get_app_state", { app: "notepad" }, "sess-B"));
  assert.equal(foreignAction.ok, false);
  assert.match(String(foreignAction.error), /another session/);

  const foreignEnd = await run(cu.call("end", {}, "sess-B"));
  assert.equal(foreignEnd.ok, false);
  assert.match(String(foreignEnd.error), /another session/);
  assert.equal(base.calls.filter(([name]) => name === "end_session").length, 0, "foreign end must never end the active owner's session");
  assert.equal(closed, 0, "foreign end must never kill the active owner's driver");

  // After idle timeout elapses, Session B can fail-open acquire ownership and cleanly end its own session.
  now += 10_001;
  assert.equal((await run(cu.call("start", {}, "sess-B"))).ok, true);
  assert.equal((await run(cu.call("end", {}, "sess-B"))).ok, true);
  assert.equal(base.calls.filter(([name]) => name === "end_session").length, 1);
  await run(cu.shutdown);
  assert.equal(closed, 1);
});
