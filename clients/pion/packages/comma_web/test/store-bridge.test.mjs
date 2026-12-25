// The page's events store-bridge.mjs tells the app of (`comma.lifecycle`).

import test from "node:test";
import assert from "node:assert/strict";

test("the browser back online is told as such at once; a focus only as a session to check", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const win = new EventTarget();
  globalThis.window = win;
  // (no other tab to tell: an open channel would keep this process)
  globalThis.BroadcastChannel = undefined;
  const told = [];
  const { initCommaWebBridge } = await import("../web/store-bridge.mjs");
  await initCommaWebBridge(() => ({
    post: (channel, json) => told.push([channel, JSON.parse(json).kind]),
  }));
  win.dispatchEvent(new Event("focus"));
  assert.deepEqual(told, []);
  win.dispatchEvent(new Event("online"));
  assert.deepEqual(told, [["comma.lifecycle", "online"]]);
  // (250 ms after the last of them, one check for both)
  t.mock.timers.tick(249);
  assert.deepEqual(told, [["comma.lifecycle", "online"]]);
  t.mock.timers.tick(1);
  assert.deepEqual(told, [
    ["comma.lifecycle", "online"],
    ["comma.lifecycle", "reconcile"],
  ]);
});
