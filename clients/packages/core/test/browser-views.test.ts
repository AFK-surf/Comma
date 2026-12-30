import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { BrowserViewValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const path = "/v1/comma/workspaces/wsp/browsers/agent/session";
const events = `${path}/events`;
const ref = { workspace: "wsp", agent: "agent", session: "session", viewer: "v1" };
const view: Topic = { topic: "browserView", ...ref };
const binding = (control = "agent", updated = "2026-09-28T00:00:00Z") => ({
  agent_id: "agent",
  session_id: "session",
  status: "ready",
  control,
  busy: false,
  storage_error: null,
  updated_at: updated,
});
const tabs = [
  { tab_id: "t1", title: "First", url: "https://one.test" },
  { tab_id: "t2", title: "Second", url: "https://two.test" },
];
const frame = (data: string) => ({
  data,
  tab_id: "t1",
  metadata: { deviceWidth: 1280, deviceHeight: 720 },
});

function setup() {
  const host = new FakeHost();
  host.api.onStream(events);
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const stops = new Map<string, () => void>();
  const watch = (topic: Topic) => {
    const key = topicKey(topic);
    stops.set(
      key,
      client.subscribe(
        topic,
        (v) => values.set(key, v),
        () => undefined
      )
    );
    return () => values.get(key) as BrowserViewValue | null | undefined;
  };
  const unwatch = (topic: Topic) => stops.get(topicKey(topic))?.();
  /** What the browser was told, by operation. */
  const told = (operation: string) =>
    host.api
      .seen("POST", path)
      .map((r) => r.body as { operation: string; args: Record<string, unknown> })
      .filter((body) => body.operation === operation);
  core.observeSession(signedIn());
  return { host, core, client, time: host.time!, api: host.api, watch, unwatch, told };
}

describe("an agent's browser in its panel", () => {
  it("reads its tabs, streams the first one's newest frame, and stops when the panel closes", async () => {
    const t = setup();
    t.api.on("POST", path, { ...binding(), tabs });
    const value = t.watch(view);
    await t.time.pass(100);
    expect(value()).toMatchObject({ tabs, tab: "t1", status: "connecting" });
    expect(t.told("tabs")).toEqual([{ viewer_id: "v1", operation: "tabs", args: {} }]);
    expect(t.api.seen("GET", events)[0]!.path).toBe(`${events}?tab_id=t1&viewer_id=v1`);

    const stream = t.api.open(events)!;
    stream.event({ browser: binding(), can_control: false, frame: frame("AAA") });
    stream.event({ browser: binding(), can_control: false, frame: frame("BBB") });
    await t.time.pass(100);
    expect(value()).toMatchObject({
      status: "agent",
      controlling: false,
      storageError: null,
      frame: { seq: 2, data: "BBB", width: 1280, height: 720 },
    });

    t.unwatch(view);
    await t.time.pass(100);
    expect(stream.closed).toBe(true);
    await t.time.pass(10_000, 1_000);
    expect(t.api.seen("GET", events)).toHaveLength(1);
  });

  it("opens a stream that ended again 250 ms later, and stops on one that broke", async () => {
    const t = setup();
    t.api.on("POST", path, { ...binding(), tabs });
    const value = t.watch(view);
    await t.time.pass(100);
    t.api.open(events)!.end();
    await t.time.pass(200, 10);
    expect(t.api.seen("GET", events)).toHaveLength(1);
    await t.time.pass(100, 10);
    expect(t.api.seen("GET", events)).toHaveLength(2);

    t.api.open(events)!.fail();
    await t.time.pass(100);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      error: "stream",
    });
    await t.time.pass(10_000, 1_000);
    expect(t.api.seen("GET", events)).toHaveLength(2);

    // The person reconnects: the tabs are read again and the stream opens again.
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(100);
    expect(t.told("tabs")).toHaveLength(2);
    expect(t.api.seen("GET", events)).toHaveLength(3);
    expect(value()).toMatchObject({ status: "connecting", error: null });
  });

  it("takes control, sends input in order while it does, and an older stream event cannot undo the grant", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    // Input before control is not sent.
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "early" },
    });
    expect(
      await t.client.call("browserView.command", { ...ref, operation: "take_control" })
    ).toEqual({ closed: false });
    await t.time.pass(100);
    expect(value()).toMatchObject({ controlling: true, pending: false });

    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("READY"),
    });
    t.api.open(events)!.event({ browser: binding(), can_control: false, frame: null });
    await t.time.pass(100);
    expect(value()).toMatchObject({ controlling: true });

    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "中文" },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "keyDown", key: "Tab", code: "Tab", keyCode: 9, modifiers: 0 },
    });
    await t.time.pass(100);
    expect(t.told("input").map((body) => body.args)).toEqual([
      { tab_id: "t1", input: { type: "text", text: "中文" } },
      {
        tab_id: "t1",
        input: { type: "keyDown", key: "Tab", code: "Tab", keyCode: 9, modifiers: 0 },
      },
    ]);
  });

  it("goes to an address the person types while they control the tab, then names the tab's new address", async () => {
    const t = setup();
    let listed = tabs;
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "navigate") {
        listed = [{ tab_id: "t1", title: "Docs", url: "https://docs.test/" }, tabs[1]!];
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      }
      return json(200, { ...binding(), tabs: listed });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    await expect(
      t.client.call("browserView.input", {
        ...ref,
        input: { type: "navigate", url: "javascript:alert(1)" },
      })
    ).rejects.toThrow();
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "navigate", url: "https://docs.test/" },
    });
    await t.time.pass(100);
    expect(t.told("navigate").map((body) => body.args)).toEqual([
      { tab_id: "t1", url: "https://docs.test/", observe: false },
    ]);
    expect(value()).toMatchObject({
      controlling: true,
      tab: "t1",
      tabs: [{ tab_id: "t1", url: "https://docs.test/" }, tabs[1]],
    });
  });

  it("lets go of control when input fails, and says when input piles up", async () => {
    const t = setup();
    const release = { input: () => undefined as void };
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "input") return json(503, { error: "unavailable" });
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("READY"),
    });
    await t.time.pass(50);
    release.input = t.api.hold("POST", path);
    for (let i = 0; i < 34; i++)
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "text", text: `${i}` },
      });
    await t.time.pass(100);
    expect(value()).toMatchObject({ error: "queueFull", controlling: true });
    release.input();
    await t.time.pass(100);
    expect(value()).toMatchObject({ error: "input", controlling: false });
    expect(t.told("input")).toHaveLength(1);
  });

  it("says a closed browser is closed, and a failed command is the view's error", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "close")
        return json(200, { ...binding(), status: "closed" });
      if (body.operation === "return_control") return json(502, { error: "upstream" });
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    expect(
      await t.client.call("browserView.command", {
        ...ref,
        operation: "return_control",
      })
    ).toEqual({ closed: false });
    await t.time.pass(100);
    expect(value()).toMatchObject({ error: "control", pending: false });
    expect(
      await t.client.call("browserView.command", { ...ref, operation: "close" })
    ).toEqual({ closed: true });
    expect(t.told("close")[0]!.args).toEqual({ tab_id: "t1" });
    await t.time.pass(100);
    expect(value()).toMatchObject({ error: null, pending: false });
  });

  it("stops when its tabs cannot be read, says when the browser is still busy, and reads them again on reconnect", async () => {
    const t = setup();
    let answer = json(409, { error: "browser_outcome_pending" });
    t.api.on("POST", path, () => answer);
    const value = t.watch(view);
    await t.time.pass(100);
    expect(value()).toMatchObject({ status: "disconnected", error: "busy" });
    expect(t.api.seen("GET", events)).toHaveLength(0);

    answer = json(403, { error: "browser_forbidden" });
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(100);
    expect(value()).toMatchObject({ status: "disconnected", error: "tabs" });

    answer = json(200, { ...binding(), tabs });
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(100);
    expect(value()).toMatchObject({ tabs, status: "connecting", error: null });
  });

  it("marks the view closed when tabs or commands get browser_not_ready or browser_not_found", async () => {
    const t = setup();
    let tabsStatus = 409;
    let tabsCode = "browser_not_ready";
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "tabs") return json(tabsStatus, { error: tabsCode });
      if (body.operation === "close") return json(409, { error: "browser_not_ready" });
      if (body.operation === "take_control")
        return json(404, { error: "browser_not_found" });
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      error: null,
      closed: true,
    });
    expect(t.api.seen("GET", events)).toHaveLength(0);

    tabsStatus = 404;
    tabsCode = "browser_not_found";
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(100);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      error: null,
      closed: true,
    });

    expect(
      await t.client.call("browserView.command", { ...ref, operation: "close" })
    ).toEqual({ closed: true });
    expect(
      await t.client.call("browserView.command", { ...ref, operation: "take_control" })
    ).toEqual({ closed: true });
    await t.time.pass(100);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      pending: false,
      error: null,
      closed: true,
    });
  });

  it("streams another tab once it is selected, letting go of control", async () => {
    const t = setup();
    t.api.on("POST", path, { ...binding(), tabs });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.selectTab", { ...ref, tab: "t2" });
    await t.time.pass(100);
    expect(value()).toMatchObject({ tab: "t2", controlling: false });
    expect(t.api.seen("GET", events).map((r) => r.path)).toEqual([
      `${events}?tab_id=t1&viewer_id=v1`,
      `${events}?tab_id=t2&viewer_id=v1`,
    ]);
  });

  it("marks view closed when input returns browser_not_ready while controlling", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "tabs") return json(200, { ...binding(), tabs });
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-12-26T00:00:01Z"));
      if (body.operation === "navigate")
        return json(409, { error: "browser_not_ready" });
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    await t.time.pass(50);
    expect(value()?.controlling).toBe(true);

    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "navigate", url: "https://two.test" },
    });
    await t.time.pass(100);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      error: null,
      closed: true,
    });
  });

  it("honors status=closed even when selectTab bumped target while close was in flight", async () => {
    const t = setup();
    let resolveClose: ((res: ReturnType<typeof json>) => void) | undefined;
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "tabs") return json(200, { ...binding(), tabs });
      if (body.operation === "close") {
        return new Promise((resolve) => {
          resolveClose = resolve;
        });
      }
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);

    const closePromise = t.client.call("browserView.command", {
      ...ref,
      operation: "close",
    });
    await t.time.pass(20);
    await t.client.call("browserView.selectTab", { ...ref, tab: "t2" });
    resolveClose?.(
      json(200, { ...binding("agent", "2026-12-26T00:00:02Z"), status: "closed" })
    );
    expect(await closePromise).toEqual({ closed: true });
    await t.time.pass(50);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      pending: false,
      error: null,
      closed: true,
    });
  });

  it("clears frame on selectTab/reconnect, discards mismatched tab frames, and restores tab preference on reconnect", async () => {
    const t = setup();
    let activeTabId: string | undefined;
    let currentTabs = tabs;
    t.api.on("POST", path, () =>
      json(200, {
        ...binding(),
        tabs: currentTabs,
        ...(activeTabId ? { active_tab_id: activeTabId } : {}),
      })
    );
    const value = t.watch(view);
    await t.time.pass(100);
    const stream1 = t.api.open(events)!;
    stream1.event({ browser: binding(), can_control: false, frame: frame("T1-F1") });
    await t.time.pass(50);
    expect(value()?.frame).toMatchObject({ data: "T1-F1" });

    // Switching tabs clears frame immediately and ignores late frames from the previous tab.
    await t.client.call("browserView.selectTab", { ...ref, tab: "t2" });
    await t.time.pass(10);
    expect(value()?.frame).toBeNull();
    await t.time.pass(50);
    const stream2 = t.api.open(events)!;
    stream2.event({
      browser: binding(),
      can_control: false,
      frame: {
        data: "STALE-T1",
        tab_id: "t1",
        metadata: { deviceWidth: 1280, deviceHeight: 720 },
      },
    });
    await t.time.pass(50);
    expect(value()?.frame).toBeNull();
    stream2.event({
      browser: binding(),
      can_control: false,
      frame: {
        data: "T2-F1",
        tab_id: "t2",
        metadata: { deviceWidth: 1280, deviceHeight: 720 },
      },
    });
    await t.time.pass(50);
    expect(value()?.frame).toMatchObject({ data: "T2-F1" });

    // Reconnect clears frame and preserves the previously selected tab if it still exists.
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(10);
    expect(value()?.frame).toBeNull();
    await t.time.pass(50);
    expect(value()?.tab).toBe("t2");

    // If the previously selected tab is gone, reconnect falls back to active_tab_id before tabs[0].
    currentTabs = [
      { tab_id: "t1", title: "First", url: "https://one.test" },
      { tab_id: "t3", title: "Third", url: "https://three.test" },
    ];
    activeTabId = "t3";
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(50);
    expect(value()?.tab).toBe("t3");
  });

  it("guards status/controlling/storageError atomically under controlVersion and skips unchanged idle events", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:05Z"));
      return json(200, { ...binding(), tabs });
    });
    let notifications = 0;
    let latest: BrowserViewValue | null | undefined;
    t.client.subscribe(
      view,
      (v) => {
        notifications += 1;
        latest = v as BrowserViewValue | null;
      },
      () => undefined
    );
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    await t.time.pass(50);
    const stream = t.api.open(events)!;
    // Apply newer event first so status/storageError/controlling are settled at t=05Z.
    stream.event({
      browser: binding("human", "2026-09-28T00:00:05Z"),
      can_control: true,
      frame: null,
    });
    await t.time.pass(50);
    expect(latest).toMatchObject({
      status: "human",
      controlling: true,
      storageError: null,
    });
    const afterSettled = notifications;

    // Older SSE event cannot downgrade status, controlling, or storageError.
    stream.event({
      browser: {
        ...binding("agent", "2026-09-28T00:00:01Z"),
        storage_error: "old_err",
      },
      can_control: false,
      frame: null,
    });
    // Identical idle SSE event should not emit redundant subscriber notifications.
    stream.event({
      browser: binding("human", "2026-09-28T00:00:05Z"),
      can_control: true,
      frame: null,
    });
    await t.time.pass(50);
    expect(latest).toMatchObject({
      status: "human",
      controlling: true,
      storageError: null,
    });
    expect(notifications).toBe(afterSettled);
  });

  it("coalesces tail mouseMoved/mouseWheel inputs and reserves queue slots for releases", async () => {
    const t = setup();
    let releaseHold: (() => void) | undefined;
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "input") return json(200, binding("human"));
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("READY"),
    });
    await t.time.pass(50);

    releaseHold = t.api.hold("POST", path);
    // First input goes in flight immediately.
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "first" },
    });
    // Consecutive mouseMoved with same modifiers/button coalesce in place.
    await t.client.call("browserView.input", {
      ...ref,
      input: {
        type: "mouseMoved",
        x: 10,
        y: 20,
        button: "left",
        buttons: 1,
        clickCount: 1,
        modifiers: 0,
      },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: {
        type: "mouseMoved",
        x: 50,
        y: 60,
        button: "left",
        buttons: 1,
        clickCount: 1,
        modifiers: 0,
      },
    });
    // Consecutive same-direction mouseWheel merge deltas; opposite direction stays separate.
    await t.client.call("browserView.input", {
      ...ref,
      input: {
        type: "mouseWheel",
        x: 50,
        y: 60,
        button: "none",
        clickCount: 0,
        modifiers: 0,
        deltaX: 0,
        deltaY: 120,
      },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: {
        type: "mouseWheel",
        x: 52,
        y: 62,
        button: "none",
        clickCount: 0,
        modifiers: 0,
        deltaX: 0,
        deltaY: 80,
      },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: {
        type: "mouseWheel",
        x: 52,
        y: 62,
        button: "none",
        clickCount: 0,
        modifiers: 0,
        deltaX: 0,
        deltaY: -40,
      },
    });
    // Fill remaining normal slots (currently 3 queued: 1 move + 2 wheels -> 25 more = 28 normal slots).
    for (let i = 0; i < 25; i++) {
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "text", text: `k${i}` },
      });
    }
    expect(value()?.error).toBeNull();
    // 29th normal input hits queueFull.
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "overflow" },
    });
    await t.time.pass(10);
    expect(value()?.error).toBe("queueFull");

    // Release inputs still fit in the reserved slots (all 5 blur releases including Meta keyUp).
    await t.client.call("browserView.input", {
      ...ref,
      input: {
        type: "mouseReleased",
        x: 52,
        y: 62,
        button: "left",
        buttons: 0,
        clickCount: 1,
        modifiers: 0,
      },
    });
    for (const key of ["Shift", "Control", "Alt", "Meta"]) {
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "keyUp", key, code: key, keyCode: 0, modifiers: 0 },
      });
    }

    releaseHold();
    await t.time.pass(100);
    const sent = t.told("input").map((b) => b.args.input);
    expect(sent[0]).toEqual({ type: "text", text: "first" });
    expect(sent[1]).toMatchObject({ type: "mouseMoved", x: 50, y: 60 });
    expect(sent[2]).toMatchObject({ type: "mouseWheel", deltaX: 0, deltaY: 200 });
    expect(sent[3]).toMatchObject({ type: "mouseWheel", deltaX: 0, deltaY: -40 });
    expect(sent.at(-5)).toMatchObject({ type: "mouseReleased", button: "left" });
    expect(sent.at(-4)).toMatchObject({ type: "keyUp", key: "Shift" });
    expect(sent.at(-3)).toMatchObject({ type: "keyUp", key: "Control" });
    expect(sent.at(-2)).toMatchObject({ type: "keyUp", key: "Alt" });
    expect(sent.at(-1)).toMatchObject({ type: "keyUp", key: "Meta" });
  });

  it("blocks non-navigate inputs when frame is null or tab mismatches", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    await t.time.pass(50);
    expect(value()?.frame).toBeNull();

    // No frame yet -> non-navigate input is rejected with zero POSTs.
    await t.client.call("browserView.input", {
      ...ref,
      tab: "t1",
      input: { type: "text", text: "blocked" },
    });
    await t.time.pass(50);
    expect(t.told("input")).toHaveLength(0);

    // Once frame arrives, mismatched tab is still rejected, while matching tab goes through.
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("T1-OK"),
    });
    await t.time.pass(50);
    await t.client.call("browserView.input", {
      ...ref,
      tab: "t2",
      input: { type: "text", text: "wrong-tab" },
    });
    await t.client.call("browserView.input", {
      ...ref,
      tab: "t1",
      input: { type: "text", text: "right-tab" },
    });
    await t.time.pass(50);
    expect(t.told("input").map((b) => b.args)).toEqual([
      { tab_id: "t1", input: { type: "text", text: "right-tab" } },
    ]);
  });

  it("keeps newer SSE controlVersion when an older command POST resolves later", async () => {
    const t = setup();
    let resolveTake: ((res: ReturnType<typeof json>) => void) | undefined;
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control") {
        return new Promise((resolve) => {
          resolveTake = resolve;
        });
      }
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);

    const takePromise = t.client.call("browserView.command", {
      ...ref,
      operation: "take_control",
    });
    await t.time.pass(20);
    // SSE v3 arrives before take_control v2 resolves.
    t.api.open(events)!.event({
      browser: binding("agent", "2026-09-28T00:00:03Z"),
      can_control: false,
      frame: null,
    });
    await t.time.pass(20);
    resolveTake?.(json(200, binding("human", "2026-09-28T00:00:02Z")));
    await takePromise;
    await t.time.pass(20);
    expect(value()).toMatchObject({
      pending: false,
      status: "agent",
      controlling: false,
    });
  });

  it("handles dialog SSE/accepted:false without dropping control, restores unsent text, and resolves prompt empty string verbatim", async () => {
    const t = setup();
    const dialogObj = {
      id: "1",
      type: "prompt",
      message: "Enter code",
      default_prompt: "123",
    };
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "input")
        return json(200, {
          ...binding("human", "2026-09-28T00:00:01Z"),
          accepted: false,
          dialog_open: true,
          dialog: dialogObj,
        });
      if (body.operation === "dialog")
        return json(200, {
          ...binding("human", "2026-09-28T00:00:02Z"),
          dialog: null,
        });
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("F1"),
    });
    await t.time.pass(50);

    const releaseInput = t.api.hold("POST", path);
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "a" },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "b" },
    });
    releaseInput();
    await t.time.pass(50);
    // Drain stopped on accepted:false without releasing control; both rejected "a" and queued "b" are preserved in restoredText.
    expect(t.told("input")).toHaveLength(1);
    expect(value()).toMatchObject({
      controlling: true,
      dialog: dialogObj,
      restoredText: "ab",
      restoredTab: "t1",
    });
    expect(value()?.restoredTextSeq).toBeGreaterThan(0);

    // Resolving prompt with empty string sends tab_id, string dialog_id, and prompt_text: "" verbatim, and does not blindly replay "a"/"b".
    await t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "1",
      action: "accept",
      promptText: "",
    });
    await t.time.pass(50);
    expect(t.told("dialog").map((b) => b.args)).toEqual([
      { tab_id: "t1", dialog_id: "1", action: "accept", prompt_text: "" },
    ]);
    expect(t.told("input")).toHaveLength(1);
    expect(value()).toMatchObject({
      controlling: true,
      dialog: null,
    });
    expect(value()?.dialogPending).toBeUndefined();
  });

  it("preserves queued text on SSE-first dialog, replays deferred releases after dialog closes, blocks normal input while pending, and clears frame on close", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "input") return json(200, binding("human"));
      if (body.operation === "dialog")
        return json(200, {
          ...binding("human", "2026-09-28T00:00:03Z"),
          dialog: null,
        });
      if (body.operation === "return_control")
        return json(200, binding("agent", "2026-09-28T00:00:04Z"));
      if (body.operation === "close")
        return json(200, {
          ...binding("agent", "2026-09-28T00:00:05Z"),
          status: "closed",
        });
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    const stream = t.api.open(events)!;
    stream.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("F1"),
    });
    await t.time.pass(20);

    // Hold in-flight input A, queue text B, then SSE delivers a dialog before A resolves.
    const releaseHold = t.api.hold("POST", path);
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "A" },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "B" },
    });
    stream.event({
      browser: binding("human", "2026-09-28T00:00:02Z"),
      can_control: true,
      dialog: { id: "2", type: "alert", message: "Heads up", default_prompt: null },
      frame: null,
    });
    await t.time.pass(20);
    expect(value()).toMatchObject({
      restoredText: "B",
      restoredTab: "t1",
    });
    const seq1 = value()!.restoredTextSeq!;
    expect(seq1).toBeGreaterThan(0);

    // Release arriving during dialog is deferred, then replayed once dialog closes.
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "keyUp", key: "Meta", code: "Meta", keyCode: 0, modifiers: 0 },
    });
    // In-flight A succeeds normally: MUST NOT clear restoredText "B"!
    releaseHold();
    await t.time.pass(20);
    expect(t.told("input")).toHaveLength(1);
    expect(value()).toMatchObject({ restoredText: "B", restoredTab: "t1" });

    // Acking restoredText clears it in Core.
    await t.client.call("browserView.ackRestoredText", { ...ref, seq: seq1 });
    await t.time.pass(10);
    expect(value()?.restoredText).toBeUndefined();

    await t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "2",
      action: "accept",
    });
    await t.time.pass(50);
    expect(t.told("input").map((b) => b.args.input)).toContainEqual(
      expect.objectContaining({ type: "keyUp", key: "Meta" })
    );

    // While return_control is pending, new non-release inputs are rejected.
    const holdReturn = t.api.hold("POST", path);
    const returnPromise = t.client.call("browserView.command", {
      ...ref,
      operation: "return_control",
    });
    await t.time.pass(10);
    const inputsBefore = t.told("input").length;
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "during-return" },
    });
    holdReturn();
    await returnPromise;
    await t.time.pass(20);
    expect(t.told("input")).toHaveLength(inputsBefore);

    // Closing the browser clears frame to null.
    await t.client.call("browserView.command", { ...ref, operation: "close" });
    await t.time.pass(20);
    expect(value()?.frame).toBeNull();
    expect(value()?.closed).toBe(true);
  });

  it("isolates late dialog A responses from newer dialog B (both before and during B submission)", async () => {
    const t = setup();
    const resolvers: Array<(res: ReturnType<typeof json>) => void> = [];
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "dialog") {
        return new Promise((resolve) => {
          resolvers.push(resolve);
        });
      }
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    const stream = t.api.open(events)!;
    const dialogA = { id: "dlg-A", type: "alert", message: "A", default_prompt: null };
    const dialogB = {
      id: "dlg-B",
      type: "confirm",
      message: "B",
      default_prompt: null,
    };
    const dialogC = { id: "dlg-C", type: "alert", message: "C", default_prompt: null };
    stream.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      dialog: dialogA,
      frame: frame("F1"),
    });
    await t.time.pass(50);

    // Sequence 1: A in flight -> SSE opens B -> user submits B -> B waits for A's HTTP POST (max 1 in-flight POST),
    // A resolves late -> B & B's pending stay intact, then B's POST sends and succeeds!
    const pA = t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "dlg-A",
      action: "accept",
    });
    await t.time.pass(20);
    expect(resolvers).toHaveLength(1);
    stream.event({
      browser: binding("human", "2026-09-28T00:00:02Z"),
      can_control: true,
      dialog: dialogB,
      frame: null,
    });
    await t.time.pass(20);
    expect(value()).toMatchObject({ dialog: dialogB });
    expect(value()?.dialogPending).toBeUndefined();

    const pB = t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "dlg-B",
      action: "accept",
    });
    await t.time.pass(20);
    // B MUST wait for A's HTTP POST before sending (strictly <= 1 POST in flight).
    expect(resolvers).toHaveLength(1);
    expect(value()?.dialogPending).toBe(true);

    // Late A reply must NOT clear B or B's dialogPending, and immediately unlocks B's POST.
    resolvers[0]!(
      json(200, { ...binding("human", "2026-09-28T00:00:02Z"), dialog: null })
    );
    await pA;
    await t.time.pass(20);
    expect(resolvers).toHaveLength(2);
    expect(value()).toMatchObject({ dialog: dialogB, dialogPending: true });

    // Sequence 2: B resolves cleanly; then open A2 -> send -> SSE opens C (not yet submitted) -> A2 late reply must NOT clear C.
    resolvers[1]!(
      json(200, { ...binding("human", "2026-09-28T00:00:03Z"), dialog: null })
    );
    await pB;
    await t.time.pass(20);
    expect(value()?.dialog).toBeNull();
    expect(value()?.dialogPending).toBeUndefined();

    stream.event({
      browser: binding("human", "2026-09-28T00:00:04Z"),
      can_control: true,
      dialog: dialogA,
      frame: null,
    });
    await t.time.pass(20);
    const pA2 = t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "dlg-A",
      action: "accept",
    });
    await t.time.pass(20);
    stream.event({
      browser: binding("human", "2026-09-28T00:00:05Z"),
      can_control: true,
      dialog: dialogC,
      frame: null,
    });
    await t.time.pass(20);
    resolvers[2]!(
      json(200, { ...binding("human", "2026-09-28T00:00:05Z"), dialog: null })
    );
    await pA2;
    await t.time.pass(20);
    expect(value()).toMatchObject({ dialog: dialogC });
  });

  it("never restores control or human status when take_control resolves after SSE stream disconnects", async () => {
    const t = setup();
    let resolveTake: ((res: ReturnType<typeof json>) => void) | undefined;
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control") {
        return new Promise((resolve) => {
          resolveTake = resolve;
        });
      }
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    const stream = t.api.open(events)!;
    stream.event({ browser: binding(), can_control: false, frame: frame("F1") });
    await t.time.pass(20);

    const takePromise = t.client.call("browserView.command", {
      ...ref,
      operation: "take_control",
    });
    await t.time.pass(20);
    // Stream disconnects while take_control is in flight.
    stream.fail();
    await t.time.pass(20);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      frame: null,
      error: "stream",
    });

    // Late take_control succeeds on server, but view must remain disconnected and non-interactive.
    resolveTake?.(json(200, binding("human", "2026-09-28T00:00:05Z")));
    await takePromise;
    await t.time.pass(20);
    expect(value()).toMatchObject({
      status: "disconnected",
      controlling: false,
      pending: false,
      frame: null,
    });
  });

  it("flushes pending queued release events to the old tab on selectTab", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "input") return json(200, binding("human"));
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("F1"),
    });
    await t.time.pass(20);

    const releaseHold = t.api.hold("POST", path);
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "in-flight" },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: {
        type: "mouseReleased",
        x: 10,
        y: 10,
        button: "left",
        buttons: 0,
        clickCount: 1,
        modifiers: 0,
      },
    });
    await t.client.call("browserView.selectTab", { ...ref, tab: "t2" });
    releaseHold();
    await t.time.pass(50);
    expect(value()?.tab).toBe("t2");
    expect(t.told("input").map((b) => b.args)).toContainEqual({
      tab_id: "t1",
      input: expect.objectContaining({ type: "mouseReleased", button: "left" }),
    });
  });

  it("replays deferredReleases when SSE clears dialog before POST returns, serializes return_control after dialog, and rejects empty/missing dialogId", async () => {
    const t = setup();
    let resolveDialog: ((res: ReturnType<typeof json>) => void) | undefined;
    let inFlightOps = 0;
    let maxConcurrentOps = 0;
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "dialog") {
        inFlightOps += 1;
        maxConcurrentOps = Math.max(maxConcurrentOps, inFlightOps);
        return new Promise((resolve) => {
          resolveDialog = (res) => {
            inFlightOps -= 1;
            resolve(res);
          };
        });
      }
      if (body.operation === "return_control") {
        inFlightOps += 1;
        maxConcurrentOps = Math.max(maxConcurrentOps, inFlightOps);
        inFlightOps -= 1;
        return json(200, binding("agent", "2026-09-28T00:00:05Z"));
      }
      if (body.operation === "input") return json(200, binding("human"));
      return json(200, { ...binding(), tabs });
    });
    t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    const stream = t.api.open(events)!;
    stream.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      dialog: { id: "dlg-9", type: "alert", message: "Alert", default_prompt: null },
      frame: frame("F1"),
    });
    await t.time.pass(20);

    // Empty string dialogId is rejected by schema; missing dialogId is rejected when server provided dialog.id.
    await expect(
      t.client.call("browserView.dialog", {
        ...ref,
        tab: "t1",
        dialogId: "",
        action: "accept",
      })
    ).rejects.toThrow();
    await t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      action: "accept",
    });
    expect(t.told("dialog")).toHaveLength(0);

    // Defer a Shift keyUp while dialog is open.
    expect(
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "keyUp", key: "Shift", code: "Shift", keyCode: 0, modifiers: 0 },
      })
    ).toBe(true);

    // Start dialog POST, then SSE delivers dialog: null BEFORE POST resolves.
    const dlgPromise = t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "dlg-9",
      action: "accept",
    });
    await t.time.pass(20);
    stream.event({
      browser: binding("human", "2026-09-28T00:00:02Z"),
      can_control: true,
      dialog: null,
      frame: null,
    });
    await t.time.pass(20);
    // Start return_control while dialog POST is still in flight -> must wait, no concurrency!
    const retPromise = t.client.call("browserView.command", {
      ...ref,
      operation: "return_control",
    });
    await t.time.pass(20);
    expect(t.told("return_control")).toHaveLength(0);

    resolveDialog?.(
      json(200, { ...binding("human", "2026-09-28T00:00:03Z"), dialog: null })
    );
    await dlgPromise;
    await retPromise;
    await t.time.pass(50);

    // Deferred Shift keyUp replayed exactly once, and dialog + return_control never ran concurrently.
    expect(
      t.told("input").filter((b) => (b.args.input as { key?: string }).key === "Shift")
    ).toHaveLength(1);
    expect(maxConcurrentOps).toBe(1);
    expect(t.told("return_control")).toHaveLength(1);
  });

  it("restores queued text when SSE revokes control, serializes reconnect after in-flight input, and preserves other tab deferredReleases on return_control", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "return_control")
        return json(200, binding("agent", "2026-09-28T00:00:04Z"));
      if (body.operation === "input") return json(200, binding("human"));
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    const stream = t.api.open(events)!;
    stream.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("F1"),
    });
    await t.time.pass(20);

    // Hold in-flight input, queue text "lost-on-revoke", then SSE revokes control (can_control: false).
    const releaseInput = t.api.hold("POST", path);
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "first" },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "lost-on-revoke" },
    });
    stream.event({
      browser: binding("agent", "2026-09-28T00:00:02Z"),
      can_control: false,
      frame: null,
    });
    await t.time.pass(20);
    expect(value()).toMatchObject({
      controlling: false,
      restoredText: "lost-on-revoke",
      restoredTab: "t1",
    });

    // Reconnect while in-flight input is still held must wait and coalesce duplicates.
    const tabsBefore = t.told("tabs").length;
    await t.client.call("browserView.reconnect", ref);
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(20);
    expect(t.told("tabs")).toHaveLength(tabsBefore);

    releaseInput();
    await t.time.pass(50);
    expect(t.told("tabs")).toHaveLength(tabsBefore + 1);
  });

  it("restores queued text on 409 input failure, defers keyUp while return_control is in flight and replays on failure, coalesces reconnect during tabs POST, and preserves t1 deferredReleases across t2 switch/reconnect/return_control", async () => {
    const t = setup();
    let failInput409 = false;
    let failReturn502 = false;
    let failDialog502 = false;
    let inFlight = 0;
    let maxInFlight = 0;
    let pendingGate: {
      op: string;
      release: () => void;
      promise: Promise<void>;
    } | null = null;
    const holdOp = (op: string) => {
      let release!: () => void;
      const promise = new Promise<void>((resolve) => {
        release = resolve;
      });
      pendingGate = { op, release, promise };
      return () => {
        pendingGate = null;
        release();
      };
    };
    t.api.on("POST", path, async (request) => {
      const body = request.body as { operation: string };
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      try {
        if (pendingGate && pendingGate.op === body.operation) {
          await pendingGate.promise;
        }
        if (body.operation === "take_control")
          return json(200, binding("human", "2026-09-28T00:00:01Z"));
        if (body.operation === "return_control")
          return failReturn502
            ? json(502, { error: "upstream" })
            : json(200, binding("agent", "2026-09-28T00:00:02Z"));
        if (body.operation === "dialog")
          return failDialog502
            ? json(502, { error: "upstream" })
            : json(200, { ...binding("human", "2026-09-28T00:00:02Z"), dialog: null });
        if (body.operation === "input")
          return failInput409
            ? json(409, { error: "browser_driver_busy" })
            : json(200, binding("human"));
        return json(200, { ...binding(), tabs });
      } finally {
        inFlight -= 1;
      }
    });
    const value = t.watch(view);
    await t.time.pass(100);

    // 1) Coalesce reconnect while tabs POST is in flight.
    const holdTabs = holdOp("tabs");
    const tabsBefore = t.told("tabs").length;
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(10);
    expect(value()?.pending).toBe(true);
    await t.client.call("browserView.reconnect", ref);
    holdTabs();
    await t.time.pass(50);
    expect(t.told("tabs")).toHaveLength(tabsBefore + 1);
    expect(value()?.pending).toBe(false);

    // 2) 409 non-gone failure restores queued unsent text B (not in-flight A) once.
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      frame: frame("F1"),
    });
    await t.time.pass(20);
    failInput409 = true;
    const hold409 = holdOp("input");
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "A" },
    });
    await t.client.call("browserView.input", {
      ...ref,
      input: { type: "text", text: "B" },
    });
    hold409();
    await t.time.pass(20);
    expect(value()).toMatchObject({
      controlling: false,
      error: "input",
      restoredText: "B",
      restoredTab: "t1",
    });
    failInput409 = false;
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    await t.time.pass(20);
    // Re-taking control does not blindly POST B.
    expect(t.told("input").map((b) => b.args.input)).not.toContainEqual({
      type: "text",
      text: "B",
    });

    // 3) keyUp while return_control is in flight is deferred (no concurrent input), then replayed when return_control fails.
    failReturn502 = true;
    const holdRet = holdOp("return_control");
    const retP = t.client.call("browserView.command", {
      ...ref,
      operation: "return_control",
    });
    await t.time.pass(10);
    const inputCountBefore = t.told("input").length;
    expect(
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "keyUp", key: "Alt", code: "Alt", keyCode: 0, modifiers: 0 },
      })
    ).toBe(true);
    expect(t.told("input")).toHaveLength(inputCountBefore);
    holdRet();
    await retP;
    await t.time.pass(20);
    expect(t.told("input").at(-1)?.args.input).toMatchObject({
      type: "keyUp",
      key: "Alt",
    });
    failReturn502 = false;

    // 4) t1 dialog defers Meta keyUp -> switch to t2 -> reconnect -> return_control on t2 -> switch back to t1 -> take_control -> Meta keyUp replays!
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      dialog: { id: "d-t1", type: "alert", message: "Hi", default_prompt: null },
      frame: null,
    });
    await t.time.pass(20);
    expect(
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "keyUp", key: "Meta", code: "Meta", keyCode: 0, modifiers: 0 },
      })
    ).toBe(true);
    await t.client.call("browserView.selectTab", { ...ref, tab: "t2" });
    await t.time.pass(20);
    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(50);
    expect(value()?.tab).toBe("t2");
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    await t.time.pass(20);
    await t.client.call("browserView.command", { ...ref, operation: "return_control" });
    await t.time.pass(20);
    await t.client.call("browserView.selectTab", { ...ref, tab: "t1" });
    await t.time.pass(20);
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:03Z"),
      can_control: true,
      dialog: null,
      frame: frame("F-T1-BACK"),
    });
    await t.time.pass(30);
    expect(t.told("input").at(-1)?.args).toMatchObject({
      tab_id: "t1",
      input: { type: "keyUp", key: "Meta" },
    });

    // 5) SSE clears dialog while dialog POST is in flight, then dialog POST fails with 502 -> deferred release still replays before new input.
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:04Z"),
      can_control: true,
      dialog: { id: "d-fail", type: "alert", message: "Fail", default_prompt: null },
      frame: null,
    });
    await t.time.pass(20);
    expect(
      await t.client.call("browserView.input", {
        ...ref,
        input: {
          type: "keyUp",
          key: "Control",
          code: "Control",
          keyCode: 0,
          modifiers: 0,
        },
      })
    ).toBe(true);
    failDialog502 = true;
    const holdDlgFail = holdOp("dialog");
    const dlgFailP = t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "d-fail",
      action: "accept",
    });
    await t.time.pass(10);
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:05Z"),
      can_control: true,
      dialog: null,
      frame: null,
    });
    await t.time.pass(10);
    holdDlgFail();
    await dlgFailP;
    await t.time.pass(30);
    expect(t.told("input").at(-1)?.args).toMatchObject({
      tab_id: "t1",
      input: { type: "keyUp", key: "Control" },
    });
    failDialog502 = false;
    expect(maxInFlight).toBe(1);
  });

  it("blocks navigate and serializes selectTab while dialog A is in flight, and preserves deferredReleases across recoverable SSE stream disconnect", async () => {
    const t = setup();
    let inFlight = 0;
    let maxInFlight = 0;
    let releaseDialogA: (() => void) | null = null;
    t.api.on("POST", path, async (request) => {
      const body = request.body as { operation: string; args?: { dialog_id?: string } };
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      try {
        if (body.operation === "dialog" && body.args?.dialog_id === "dlg-A") {
          await new Promise<void>((resolve) => {
            releaseDialogA = resolve;
          });
          return json(200, {
            ...binding("human", "2026-09-28T00:00:02Z"),
            dialog: null,
          });
        }
        if (body.operation === "take_control")
          return json(200, binding("human", "2026-09-28T00:00:01Z"));
        if (body.operation === "input" || body.operation === "navigate")
          return json(200, binding("human"));
        return json(200, { ...binding(), tabs });
      } finally {
        inFlight -= 1;
      }
    });
    const value = t.watch(view);
    await t.time.pass(100);
    await t.client.call("browserView.command", { ...ref, operation: "take_control" });
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:01Z"),
      can_control: true,
      dialog: { id: "dlg-A", type: "alert", message: "A", default_prompt: null },
      frame: frame("F1"),
    });
    await t.time.pass(20);

    // Defer Shift keyUp on t1 while dialog A is open, then start dialog A POST (held).
    expect(
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "keyUp", key: "Shift", code: "Shift", keyCode: 0, modifiers: 0 },
      })
    ).toBe(true);
    const dlgAP = t.client.call("browserView.dialog", {
      ...ref,
      tab: "t1",
      dialogId: "dlg-A",
      action: "accept",
    });
    await t.time.pass(10);

    // SSE replaces dialog A with dialog B while dialog A POST is still in flight.
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:02Z"),
      can_control: true,
      dialog: { id: "dlg-B", type: "alert", message: "B", default_prompt: null },
      frame: null,
    });
    await t.time.pass(10);

    // navigate is rejected while dialog A is in flight (no concurrent POST).
    expect(
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "navigate", url: "https://blocked.example" },
      })
    ).toBe(false);
    expect(t.told("navigate")).toHaveLength(0);

    // selectTab(t2) waits for dialog A POST to finish before committing switch.
    await t.client.call("browserView.selectTab", { ...ref, tab: "t2" });
    await t.time.pass(10);
    expect(value()?.tab).toBe("t1");
    expect(value()?.switchingTab).toBe(true);

    // Resolve dialog A -> selectTab(t2) commits cleanly with maxInFlight === 1.
    releaseDialogA!();
    await dlgAP;
    await t.time.pass(30);
    expect(value()?.tab).toBe("t2");
    expect(maxInFlight).toBe(1);

    // Now simulate recoverable SSE stream failure on t2 -> reconnect -> switch back to t1 -> Shift keyUp replays before new press!
    t.api.open(events)!.fail("network drop");
    await t.time.pass(30);
    expect(value()?.status).toBe("disconnected");

    await t.client.call("browserView.reconnect", ref);
    await t.time.pass(60);
    expect(value()?.tab).toBe("t2");

    await t.client.call("browserView.selectTab", { ...ref, tab: "t1" });
    await t.time.pass(20);
    const inputCountBeforeRecover = t.told("input").length;
    t.api.open(events)!.event({
      browser: binding("human", "2026-09-28T00:00:05Z"),
      can_control: true,
      dialog: null,
      frame: frame("F1-RECOVERED"),
    });
    expect(
      await t.client.call("browserView.input", {
        ...ref,
        input: { type: "keyDown", key: "a", code: "KeyA", keyCode: 65, modifiers: 0 },
      })
    ).toBe(true);
    await t.time.pass(30);
    const recoveredInputs = t.told("input").slice(inputCountBeforeRecover);
    expect(recoveredInputs.map((b) => b.args)).toEqual([
      {
        tab_id: "t1",
        input: { type: "keyUp", key: "Shift", code: "Shift", keyCode: 0, modifiers: 0 },
      },
      {
        tab_id: "t1",
        input: { type: "keyDown", key: "a", code: "KeyA", keyCode: 65, modifiers: 0 },
      },
    ]);
    expect(maxInFlight).toBe(1);
  });

  it("keeps control commands working during the 250ms reconnect pause after a normal SSE EOF", async () => {
    const t = setup();
    t.api.on("POST", path, (request) => {
      const body = request.body as { operation: string };
      if (body.operation === "take_control")
        return json(200, binding("human", "2026-09-28T00:00:01Z"));
      if (body.operation === "return_control")
        return json(200, binding("agent", "2026-09-28T00:00:02Z"));
      return json(200, { ...binding(), tabs });
    });
    const value = t.watch(view);
    await t.time.pass(100);
    t.api.open(events)!.event({
      browser: binding("agent", "2026-09-28T00:00:00Z"),
      can_control: false,
      frame: frame("F1"),
    });
    await t.time.pass(20);

    // Normal SSE EOF enters the 250ms reconnect pause without marking the stream disconnected.
    t.api.open(events)!.end();
    await t.time.pass(100, 10);
    expect(t.api.seen("GET", events)).toHaveLength(1);

    // Both take_control and return_control during the 250ms pause must apply cleanly.
    expect(
      await t.client.call("browserView.command", { ...ref, operation: "take_control" })
    ).toEqual({ closed: false });
    await t.time.pass(20, 10);
    expect(value()).toMatchObject({
      status: "human",
      controlling: true,
      pending: false,
    });

    expect(
      await t.client.call("browserView.command", {
        ...ref,
        operation: "return_control",
      })
    ).toEqual({ closed: false });
    await t.time.pass(20, 10);
    expect(value()).toMatchObject({
      status: "agent",
      controlling: false,
      pending: false,
    });
  });
});
