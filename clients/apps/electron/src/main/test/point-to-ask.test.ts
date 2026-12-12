import { expect, it, vi } from "vitest";
import type { PointToAskView } from "@comma/native-bridge";
import { ManualMainClock } from "../test-clock";
import { OpenCommaShortcut } from "../open-comma-shortcut";
import {
  computeAnchoredBounds,
  PointToAskController,
  type PointToAskDeps,
} from "../point-to-ask";

const bounds = { x: -300, y: 180, w: 145, h: 42 };
const hover = { action: "hover", x: -230, y: 200 } as const;
const select = { ...hover, action: "select" } as const;
const submit = { action: "submit", text: "Explain this" } as const;
const hit = {
  found: true,
  protected: false,
  windowOnly: false,
  bounds,
  pid: 25,
  windowId: 9,
  appName: "Notes",
  summary: "Revenue",
};
const snap = {
  aborted: false,
  protected: false,
  windowOnly: false,
  screenContext: {
    app: { name: "Notes", bundle_id: "example.notes" },
    target: { bounds },
  },
  screenshotPngBase64: "AQID",
};
const receipt = (id: string) => ({
  workspace_id: "w",
  conversation_id: "home",
  group_id: "g",
  message_id: id,
});
const message = (messageId: string, sourceMessageIds?: string[]) => ({
  messageId,
  sourceMessageIds,
  role: "assistant",
  text: messageId,
});
function setup(enabled = true) {
  const clock = new ManualMainClock(100);
  const win = {
    originX: -1440,
    originY: 0,
    anchor: vi.fn(() => ({ x: 828, y: 166 })),
    setInteractive: vi.fn(),
    close: vi.fn(),
    show: vi.fn(),
    paint: vi.fn(),
  };
  const pointer = {
    beginSession: vi.fn(),
    endSession: vi.fn(),
    hitTestAsync: vi.fn(async () => hit),
    snapshotAsync: vi.fn(async () => snap),
  };
  let state!: PointToAskView;
  let emit!: Parameters<PointToAskDeps["subscribeHome"]>[1];
  const stop = vi.fn();
  const sendMessage = vi.fn<PointToAskDeps["sendMessage"]>(async () => receipt("user"));
  const prepareScreenshotRef = vi.fn(async () => ({
    localFileRef: "crop",
    displayName: "crop.png",
    mediaType: "image/png",
    size: 3,
  }));
  const register = vi.fn(() => true);
  const unregister = vi.fn();
  const deps = {
    shortcut: new OpenCommaShortcut({ register, unregister }, () =>
      controller.startPicking()
    ),
    prewarm: vi.fn(),
    destroyWindow: vi.fn(),
    pointer: vi.fn(() => pointer),
    clock,
    openWindow: vi.fn(() => win),
    openMain: vi.fn(),
    currentScope: vi.fn<() => string | undefined>(() => "w"),
    publish: (value: PointToAskView | null) => {
      state = value!;
    },
    subscribeHome: vi.fn<PointToAskDeps["subscribeHome"]>(async (_, on) => {
      emit = on;
      return stop;
    }),
    sendMessage,
    prepareScreenshotRef,
  };
  const controller = new PointToAskController(deps);
  if (enabled) controller.setEnabled(true);
  const act = (command: import("@comma/native-bridge").PointToAskAction) =>
    controller.act({ selection: state?.selection ?? 0, command });
  const start = async () => {
    controller.startPicking();
    await act(hover);
  };
  const push = (messages: unknown[], ids?: string[]) =>
    emit({
      messages,
      assistantDraft: ids ? { sourceMessageIds: ids, text: "draft" } : undefined,
    } as Parameters<typeof emit>[0]);
  return {
    controller,
    register,
    unregister,
    deps,
    win,
    pointer,
    sendMessage,
    prepareScreenshotRef,
    act,
    start,
    push,
    stop,
    get state() {
      return state;
    },
  };
}

it("keeps shortcuts, windows and direct requests off until enabled and cancels on revocation", async () => {
  const t = setup(false);
  const { clock, prewarm, destroyWindow, openMain, openWindow } = t.deps;
  t.controller.startPicking();
  await clock.advanceTo(2000);
  expect(t.register).not.toHaveBeenCalled();
  expect(prewarm).not.toHaveBeenCalled();
  expect(openMain).not.toHaveBeenCalled();
  expect(openWindow).not.toHaveBeenCalled();
  expect(t.deps.pointer).not.toHaveBeenCalled();
  expect(t.pointer.beginSession).not.toHaveBeenCalled();

  t.controller.setEnabled(true);
  await clock.advanceTo(3499);
  expect(prewarm).not.toHaveBeenCalled();
  t.controller.setEnabled(true);
  await clock.advanceTo(3500);
  expect(prewarm).toHaveBeenCalledOnce();
  expect(t.register).toHaveBeenCalledOnce();
  await t.start();
  await t.act(select);
  t.controller.setEnabled(false);
  expect(t.unregister).toHaveBeenCalledWith("Alt+Shift+Space");
  expect(t.pointer.endSession).toHaveBeenCalledOnce();
  expect(t.stop).toHaveBeenCalledOnce();
  expect(t.win.close).toHaveBeenCalledOnce();
  expect(destroyWindow).toHaveBeenCalledOnce();

  t.controller.setEnabled(true);
  t.controller.setEnabled(false);
  await clock.advanceTo(5000);
  expect(t.unregister).toHaveBeenCalledTimes(2);
  expect(prewarm).toHaveBeenCalledOnce();
  t.controller.startPicking();
  expect(openWindow).toHaveBeenCalledOnce();
  expect(openMain).not.toHaveBeenCalled();
});

it("uses a dedicated shortcut, draws at the display origin and closes with its subscription", async () => {
  const t = setup();
  expect(t.register).toHaveBeenCalledWith("Alt+Shift+Space", expect.any(Function));
  await t.start();
  expect(t.state).toMatchObject({ bounds, originX: -1440, mode: "picking" });
  await t.act({ action: "paint", mode: "picking", height: 900 });
  expect(t.win.paint).toHaveBeenCalledWith(900, undefined);
  await t.act(select);
  expect(t.state.mode).toBe("panel");
  expect(t.prepareScreenshotRef).toHaveBeenCalledOnce();
  await t.act(submit);
  await t.act({ action: "cancel" });
  expect(t.stop).toHaveBeenCalledOnce();
  expect(t.win.close).toHaveBeenCalledOnce();
  t.deps.currentScope.mockReturnValue(undefined);
  await t.start();
  expect(t.deps.openMain).toHaveBeenCalledOnce();
  expect(t.deps.openWindow).toHaveBeenCalledOnce();
  expect(
    computeAnchoredBounds(
      { ...bounds, y: 820 },
      { x: -1440, y: 25, width: 1440, height: 875 },
      400
    )
  ).toEqual({ x: -612, y: 500, width: 612, height: 400 });
});

it("keeps the shadow inside the work area and the visible panel eight points from the target", () => {
  const area = { x: 0, y: 25, width: 800, height: 600 };
  const target = { x: 100, y: 110, w: 250, h: 32 };
  expect(computeAnchoredBounds(target, area, 300)).toEqual({
    x: 4,
    y: 86,
    width: 612,
    height: 300,
  });
  expect(computeAnchoredBounds({ ...target, y: 480 }, area, 400).y).toBe(200);
  expect(computeAnchoredBounds({ ...target, x: 0, y: -5 }, area, 300)).toMatchObject({
    x: 0,
    y: 25,
  });
});

it("blocks protected or changed targets and never registers window crops", async () => {
  const t = setup();
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, protected: true });
  await t.start();
  await t.act(select);
  expect(t.state.protectedTarget).toBe(true);
  expect(t.pointer.snapshotAsync).not.toHaveBeenCalled();
  t.pointer.snapshotAsync.mockResolvedValueOnce({ ...snap, aborted: true });
  await t.start();
  await t.act(select);
  expect(t.state).toBeNull();
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowOnly: true });
  await t.start();
  await t.act(select);
  expect(t.pointer.snapshotAsync).toHaveBeenLastCalledWith(
    select.x,
    select.y,
    hit.pid,
    hit.windowId,
    bounds.x,
    bounds.y,
    bounds.w,
    bounds.h,
    true
  );
  expect(t.state).toBeNull();
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowOnly: true });
  t.pointer.snapshotAsync.mockResolvedValueOnce({ ...snap, windowOnly: true });
  await t.start();
  await t.act(select);
  await t.act(submit);
  expect(t.sendMessage).toHaveBeenCalledOnce();
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();
});

it("rejects an oversized native selection before sending", async () => {
  const t = setup();
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snap,
    screenContext: {
      ...snap.screenContext,
      app: { name: "图".repeat(6000), bundle_id: "example.notes" },
    },
  });
  await t.start();
  await t.act(select);
  await t.act(submit);
  expect(t.state).toBeNull();
  expect(t.sendMessage).not.toHaveBeenCalled();
});

it("retries with the same immutable request, without resampling or reregistering", async () => {
  const t = setup();
  await t.start();
  await t.act(select);
  t.sendMessage.mockRejectedValueOnce(new Error("offline"));
  await t.act(submit);
  expect(t.state.status).toBe("error");
  await t.act({ action: "retry" });
  expect(t.sendMessage.mock.calls[1]![0]).toBe(t.sendMessage.mock.calls[0]![0]);
  expect(t.sendMessage.mock.calls[1]![0].local_files).toHaveLength(1);
  expect(t.pointer.snapshotAsync).toHaveBeenCalledOnce();
  expect(t.prepareScreenshotRef).toHaveBeenCalledOnce();
  expect(t.state.messages).toHaveLength(1);
});

it("uses the accepted question as the history boundary across pre-ACK updates, reconnect and follow-up", async () => {
  const t = setup();
  await t.start();
  await t.act(select);
  const old = message("old");
  t.sendMessage.mockImplementationOnce(async () => {
    expect(t.state.messages[0]?.text).toBe(submit.text);
    t.push([old], ["user"]);
    return receipt("user");
  });
  await t.act(submit);
  expect(t.state.draftText).toBe("draft");
  const history = [old, message("answer", ["user"])];
  t.push(history);
  t.push(history);
  expect(t.state.messages.map((m) => m.text)).toEqual([submit.text, "answer"]);
  t.sendMessage.mockResolvedValueOnce(receipt("next"));
  await t.act(submit);
  expect(t.sendMessage.mock.calls[1]![0].reply_to_message_id).toBe("answer");
  t.push([...history, message("other", ["external"])]);
  expect(t.state.status).toBe("sending");
  t.push(history, ["next", "external"]);
  expect(t.state.status).toBe("mixed_pending");
  expect(t.state.draftText).toBe("");
  t.push([...history, message("secret", ["next", "external"])]);
  expect(t.state.status).toBe("mixed_done");
  expect(t.state.messages.map((m) => m.text)).toEqual([
    submit.text,
    "answer",
    submit.text,
  ]);
});
it("links to Home for a new unattributed reply only and never exposes its text", async () => {
  const t = setup();
  await t.start();
  await t.act(select);
  await t.act(submit);
  const history = [message("old"), { role: "user", messageId: "user" }];
  t.push(history);
  expect(t.state.status).toBe("sending");
  t.push([...history, message("private")]);
  expect(t.state.status).toBe("missing_source");
  expect(t.state.messages).toHaveLength(1);
  await t.act({ action: "openMain" });
  expect(t.deps.openMain).toHaveBeenCalledWith("w");
});
it("drops a previous selection during asynchronous attachment preparation", async () => {
  const t = setup();
  await t.start();
  t.prepareScreenshotRef.mockImplementationOnce(async () => {
    await t.start();
    return {
      localFileRef: "old",
      displayName: "old.png",
      mediaType: "image/png",
      size: 4,
    };
  });
  await t.act(select);
  expect(t.sendMessage).not.toHaveBeenCalled();
  expect(t.state.messages).toEqual([]);
  expect(t.state.mode).toBe("picking");
});

it("passes through outside the locked composer only until the first send", async () => {
  const t = setup();
  await t.start();
  await t.act(select);
  expect(t.state.anchor).toEqual({ x: 828, y: 166 });
  expect(t.win.setInteractive).toHaveBeenLastCalledWith(false);
  const paint = { action: "paint", mode: "panel", height: 240 } as const;
  await t.act(paint);
  expect(t.win.paint).not.toHaveBeenCalled();
  await t.act({ action: "interactive", value: true });
  expect(t.win.setInteractive).toHaveBeenLastCalledWith(true);
  await t.act({ action: "interactive", value: false });
  expect(t.win.setInteractive).toHaveBeenLastCalledWith(false);
  await t.act(submit);
  expect(t.state.anchor).toBeUndefined();
  await t.act({ action: "interactive", value: false });
  expect(t.win.setInteractive).toHaveBeenLastCalledWith(true);
  await t.act(paint);
  expect(t.win.paint).toHaveBeenCalledWith(240, bounds);
});

it("opens the composer and subscribes on click, but gates early Enter on the snapshot", async () => {
  const t = setup();
  const pending = Promise.withResolvers<typeof snap>();
  t.pointer.snapshotAsync.mockImplementationOnce(() => pending.promise);
  await t.start();
  const opening = t.act(select);
  expect(t.state.anchor).toBeDefined();
  expect(t.deps.subscribeHome).toHaveBeenCalledOnce();
  const sending = t.act(submit);
  expect(t.state.status).toBe("sending");
  expect(t.sendMessage).not.toHaveBeenCalled();
  pending.resolve(snap);
  await Promise.all([opening, sending]);
  expect(t.sendMessage).toHaveBeenCalledOnce();
  expect(t.sendMessage.mock.calls[0]![0].local_files).toHaveLength(1);
});

it("discards a protected snapshot even after an early submit", async () => {
  const t = setup();
  const pending = Promise.withResolvers<typeof snap>();
  t.pointer.snapshotAsync.mockImplementationOnce(() => pending.promise);
  await t.start();
  const opening = t.act(select);
  const sending = t.act(submit);
  pending.resolve({ ...snap, protected: true });
  await Promise.all([opening, sending]);
  expect(t.win.close).toHaveBeenCalledOnce();
  expect(t.sendMessage).not.toHaveBeenCalled();
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();
});

it("ignores stale renderer commands and releases a late Home subscription on reuse", async () => {
  const t = setup();
  await t.start();
  const selection = t.state.selection;
  const pending = Promise.withResolvers<() => void>();
  t.deps.subscribeHome.mockReturnValueOnce(pending.promise);
  const opening = t.act(select);
  const sending = t.act(submit);
  await t.start();
  await t.controller.act({ selection, command: select });
  pending.resolve(t.stop);
  await Promise.all([opening, sending]);
  expect(t.stop).toHaveBeenCalledOnce();
  expect(t.state.mode).toBe("picking");
  expect(t.pointer.snapshotAsync).toHaveBeenCalledOnce();
  expect(t.sendMessage).not.toHaveBeenCalled();
});

it("waits for a blank renderer before it shows the previous window immediately", async () => {
  const t = setup();
  await t.act({ action: "ready" });
  await t.start();
  expect(t.win.show).toHaveBeenCalledOnce();
  t.controller.cancel();
  expect(t.state).toBeNull();
  await t.start();
  expect(t.win.show).toHaveBeenCalledOnce();
  await t.act({ action: "paint", mode: "picking", height: 600 });
  expect(t.win.paint).toHaveBeenCalledOnce();
});
