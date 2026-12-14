import { expect, it, vi } from "vitest";
import type { PointToAskView } from "@comma/native-bridge";
import type {
  ScreenPointerFillResult,
  ScreenPointerHit,
  ScreenPointerSnapshot,
} from "../../../native/macos/ScreenPointer";
import { ManualMainClock } from "../test-clock";
import { OpenCommaShortcut } from "../open-comma-shortcut";
import {
  computeAnchoredBounds,
  createPickerFocusGuard,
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
    cursor: undefined as { x: number; y: number } | undefined,
    anchor: vi.fn(() => ({ x: 828, y: 166 })),
    setInteractive: vi.fn(),
    close: vi.fn(),
    show: vi.fn(),
    paint: vi.fn(),
  };
  const pointer = {
    beginSession: vi.fn(),
    endSession: vi.fn(),
    hitTestAsync: vi.fn<() => Promise<ScreenPointerHit>>(async () => hit),
    snapshotAsync: vi.fn<() => Promise<ScreenPointerSnapshot>>(async () => snap),
    snapshotRegionAsync: vi.fn<() => Promise<ScreenPointerSnapshot>>(async () => ({
      aborted: false,
      protected: false,
      windowOnly: false,
      screenContext: {
        app: { name: "Figma", bundle_id: "com.figma.Desktop" },
        window: { title: "Design" },
        target: { role: "AXRegion", bounds: { x: 120, y: 140, w: 320, h: 180 } },
        siblings: [],
      },
      screenshotPngBase64: "AQID",
      appIcon: "data:image/png;base64,FIGMA",
    })),
    fillBackAsync: vi.fn<() => Promise<ScreenPointerFillResult>>(async () => ({
      ok: true,
      clipboardRestored: true,
    })),
  };
  let state!: PointToAskView;
  let emit!: Parameters<PointToAskDeps["subscribeHome"]>[1];
  let onBlur: (() => void) | undefined;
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
    openWindow: vi.fn((_cancel: () => void, blur?: () => void) => {
      onBlur = blur;
      return win;
    }),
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
    blur: () => onBlur?.(),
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
  expect(t.unregister).toHaveBeenCalledWith("Alt+Super+Space");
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
  expect(t.register).toHaveBeenCalledWith("Alt+Super+Space", expect.any(Function));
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

it("blocks protected or changed targets and uploads safe windowOnly focus crops without fill-back", async () => {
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
  // Safe windowOnly snapshot with focus crop uploads screenshot and stays non-editable.
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowOnly: true });
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snap,
    windowOnly: true,
    editable: true,
  });
  await t.start();
  await t.act(select);
  expect(t.state.editableTarget).toBeUndefined();
  await t.act(submit);
  expect(t.prepareScreenshotRef).toHaveBeenCalledOnce();
  expect(t.sendMessage).toHaveBeenCalledOnce();
  expect(t.sendMessage.mock.calls[0]![0].local_files).toHaveLength(1);
  // Protected windowOnly snapshot aborts and never uploads screenshot.
  t.prepareScreenshotRef.mockClear();
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowOnly: true });
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snap,
    windowOnly: true,
    protected: true,
  });
  await t.start();
  await t.act(select);
  expect(t.state).toBeNull();
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();
  // Safe windowOnly snapshot without screenshot does not call prepareScreenshotRef.
  const { screenshotPngBase64: _omitted, ...snapWithoutScreenshot } = snap;
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowOnly: true });
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snapWithoutScreenshot,
    windowOnly: true,
  });
  await t.start();
  await t.act(select);
  await t.act(submit);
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

it("selects a dragged region with its cropped screenshot and attaches it on submit", async () => {
  const t = setup();
  await t.start();
  await t.act({ action: "selectRegion", x: 120, y: 140, w: 320, h: 180 });
  expect(t.pointer.snapshotRegionAsync).toHaveBeenCalledWith(120, 140, 320, 180);
  expect(t.state).toMatchObject({
    mode: "panel",
    status: "ready",
    appName: "Figma",
    bundleId: "com.figma.Desktop",
    appIcon: "data:image/png;base64,FIGMA",
    summary: "320 × 180",
    bounds: { x: 120, y: 140, w: 320, h: 180 },
    protectedTarget: false,
  });
  expect(t.prepareScreenshotRef).toHaveBeenCalledOnce();
  await t.act(submit);
  expect(t.sendMessage).toHaveBeenCalledOnce();
  expect(t.sendMessage.mock.calls[0]![0]).toMatchObject({
    screen_context: {
      app: { name: "Figma", bundle_id: "com.figma.Desktop" },
      target: { role: "AXRegion", bounds: { x: 120, y: 140, w: 320, h: 180 } },
    },
    local_files: [expect.objectContaining({ localFileRef: "crop" })],
  });
});

it("fails closed when a dragged region hits a protected target or empty screenshot and clears stale state", async () => {
  const t = setup();
  t.pointer.snapshotRegionAsync.mockResolvedValueOnce({
    aborted: true,
    protected: true,
    windowOnly: false,
  });
  await t.start();
  await t.act({ action: "selectRegion", x: 120, y: 140, w: 200, h: 120 });
  expect(t.state).toMatchObject({
    mode: "picking",
    protectedTarget: true,
    bounds: undefined,
    appName: "",
    bundleId: undefined,
    summary: "",
  });
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();
  expect(t.deps.subscribeHome).not.toHaveBeenCalled();
  // Subsequent select must not reuse cleared stale hit.
  await t.act(select);
  expect(t.state.mode).toBe("picking");
  expect(t.pointer.snapshotAsync).not.toHaveBeenCalled();

  // Empty screenshotPngBase64 fails closed even if aborted=false.
  t.pointer.snapshotRegionAsync.mockResolvedValueOnce({
    aborted: false,
    protected: false,
    windowOnly: false,
    screenContext: {
      app: { name: "Figma", bundle_id: "com.figma.Desktop" },
      target: { role: "AXRegion", bounds: { x: 120, y: 140, w: 320, h: 180 } },
      siblings: [],
    },
    screenshotPngBase64: "",
  });
  await t.start();
  await t.act({ action: "selectRegion", x: 120, y: 140, w: 320, h: 180 });
  expect(t.state).toMatchObject({
    mode: "picking",
    protectedTarget: false,
    bounds: undefined,
    appName: "",
  });
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();
  expect(t.sendMessage).not.toHaveBeenCalled();
});

it("surfaces regionNotice with zero-PII warning log and holds it across 3s hover jitter", async () => {
  const t = setup();
  const warn = vi.fn();
  Object.assign(t.deps, { logger: { warn } });
  const cases = [
    [
      {
        aborted: true,
        protected: false,
        windowOnly: false,
        abortReason: "no_screen_recording",
      },
      "no_screen_recording",
      "no_screen_recording",
    ],
    [
      { aborted: true, protected: false, windowOnly: false, abortReason: "occluded" },
      "occluded",
      "occluded",
    ],
    [
      {
        aborted: true,
        protected: true,
        windowOnly: false,
        abortReason: "ax_protected",
      },
      "protected",
      "ax_protected",
    ],
    [
      {
        aborted: true,
        protected: false,
        windowOnly: false,
        abortReason: "subtree_budget",
      },
      "capture_failed",
      "subtree_budget",
    ],
  ] as const;

  for (const [result, expectedNotice, expectedReason] of cases) {
    warn.mockClear();
    t.pointer.hitTestAsync.mockResolvedValueOnce({
      ...hit,
      bundleId: "com.example.App",
    });
    t.pointer.snapshotRegionAsync.mockResolvedValueOnce({ ...result });
    await t.start();
    await t.act({ action: "selectRegion", x: 120, y: 140, w: 200, h: 120 });
    expect(t.state.regionNotice).toBe(expectedNotice);
    expect(warn).toHaveBeenCalledExactlyOnceWith("point-to-ask.selectRegion.aborted", {
      reason: expectedReason,
      bundleId: "com.example.App",
    });
    expect(Object.keys(warn.mock.calls[0]![1]!)).toEqual(["reason", "bundleId"]);
  }

  // Passive hover within 3000ms keeps regionNotice; hover at >= 3000ms clears it.
  const failedAt = t.deps.clock.now();
  await t.deps.clock.advanceTo(failedAt + 2999);
  await t.act(hover);
  expect(t.state.regionNotice).toBe("capture_failed");
  await t.deps.clock.advanceTo(failedAt + 3010);
  await t.act(hover);
  expect(t.state.regionNotice).toBeUndefined();
});

it("dismisses an unsubmitted anchored selection on blur, but keeps the panel open after submit", async () => {
  const t = setup();
  await t.start();
  expect(t.state.mode).toBe("picking");
  t.blur();
  expect(t.win.close).toHaveBeenCalledTimes(1);
  expect(t.pointer.endSession).toHaveBeenCalledTimes(1);
  expect(t.state).toBeNull();

  await t.start();
  await t.act(select);
  expect(t.state.mode).toBe("panel");
  expect(t.state.anchor).toBeDefined();
  t.blur();
  expect(t.win.close).toHaveBeenCalledTimes(2);
  expect(t.pointer.endSession).toHaveBeenCalledTimes(2);
  expect(t.state).toBeNull();

  await t.start();
  await t.act({ action: "selectRegion", x: 120, y: 140, w: 320, h: 180 });
  expect(t.state.mode).toBe("panel");
  expect(t.state.anchor).toBeDefined();
  t.blur();
  expect(t.win.close).toHaveBeenCalledTimes(3);
  expect(t.pointer.endSession).toHaveBeenCalledTimes(3);
  expect(t.state).toBeNull();

  await t.start();
  await t.act(select);
  await t.act(submit);
  expect(t.state.anchor).toBeUndefined();
  t.blur();
  expect(t.win.close).toHaveBeenCalledTimes(3);
  expect(t.state).not.toBeNull();
  expect(t.state.mode).toBe("panel");
});

it("runs an initial hover at the window cursor on startPicking so clicking selects immediately", async () => {
  const t = setup();
  t.win.cursor = { x: 200, y: 150 };
  t.controller.startPicking();
  await Promise.resolve();
  await Promise.resolve();
  expect(t.pointer.hitTestAsync).toHaveBeenCalledExactlyOnceWith(200, 150, "");
  await t.act({ action: "select", x: 200, y: 150 });
  expect(t.state.mode).toBe("panel");
  expect(t.pointer.snapshotAsync).toHaveBeenCalledOnce();
});

it("preserves appIcon on renderer ready when initial hover resolves before ready", async () => {
  const t = setup();
  t.pointer.hitTestAsync.mockResolvedValueOnce({
    ...hit,
    bundleId: "com.example.App",
    appIcon: "data:image/png;base64,ICON",
  });
  const published: (PointToAskView | null)[] = [];
  const origPublish = t.deps.publish;
  t.deps.publish = (v) => {
    published.push(v);
    origPublish(v);
  };
  t.win.cursor = { x: 200, y: 150 };
  t.controller.startPicking();
  await Promise.resolve();
  await Promise.resolve();
  await t.act({ action: "ready" });
  expect(published.at(-1)?.appIcon).toBe("data:image/png;base64,ICON");
});

it("guards panel blur across background webContents resign-key, duplicate events, stale hide blur, and IME focus", () => {
  let visible = true;
  let focused = false;
  const guard = createPickerFocusGuard({
    isVisible: () => visible,
    isFocused: () => focused,
  });

  // 1. Background panel (webContents blur alone) fires when visible && !isFocused,
  // 2. Duplicate blur (BrowserWindow + webContents) fires at most once.
  const first = vi.fn();
  guard.begin(first);
  focused = true;
  guard.markFocused();
  focused = false;
  guard.onBlur();
  guard.onBlur();
  expect(first).toHaveBeenCalledOnce();

  // 3. Stale async blur from previous hide() after end() + begin() never kills new session
  // (whether new session is inactive via showInactive or already refocused).
  const second = vi.fn();
  guard.end();
  guard.begin(second);
  focused = false;
  guard.onBlur();
  expect(second).not.toHaveBeenCalled();

  focused = true;
  guard.onFocus();
  // 4. Blur while window is still focused (e.g. IME candidate popup) does not dismiss.
  guard.onBlur();
  expect(second).not.toHaveBeenCalled();

  // Real blur on second session after focus is lost dismisses once.
  focused = false;
  guard.onBlur();
  expect(second).toHaveBeenCalledOnce();

  // Hidden window ignores late blur.
  const third = vi.fn();
  guard.begin(third);
  guard.markFocused();
  visible = false;
  focused = false;
  guard.onBlur();
  expect(third).not.toHaveBeenCalled();
});

it("splits public activitySummary from assistant draftText and clears activitySummary on answer", async () => {
  const t = setup();
  let emitHome!: Parameters<PointToAskDeps["subscribeHome"]>[1];
  t.deps.subscribeHome.mockImplementationOnce(async (_, on) => {
    emitHome = on;
    return t.stop;
  });
  await t.start();
  await t.act(select);
  await t.act(submit);

  // Public activity populates activitySummary only — never leaks into draftText.
  emitHome({
    messages: [],
    activity: {
      sourceMessageIds: ["user"],
      summaryClass: "public",
      summary: "Reading screen context",
    },
  } as unknown as Parameters<typeof emitHome>[0]);
  expect(t.state.status).toBe("streaming");
  expect(t.state.draftText).toBe("");
  expect(t.state.activitySummary).toBe("Reading screen context");

  // Non-public activity hides summary and keeps draftText empty.
  emitHome({
    messages: [],
    activity: {
      sourceMessageIds: ["user"],
      summaryClass: "internal",
      summary: "secret tool trace",
    },
  } as unknown as Parameters<typeof emitHome>[0]);
  expect(t.state.draftText).toBe("");
  expect(t.state.activitySummary).toBeUndefined();

  // Assistant draft populates draftText while public activity stays separated.
  emitHome({
    messages: [],
    assistantDraft: { sourceMessageIds: ["user"], text: "Answer `7e7f1f8`" },
    activity: {
      sourceMessageIds: ["user"],
      summaryClass: "public",
      summary: "Writing reply",
    },
  } as unknown as Parameters<typeof emitHome>[0]);
  expect(t.state.draftText).toBe("Answer `7e7f1f8`");
  expect(t.state.activitySummary).toBe("Writing reply");

  // Final answer clears both draftText and activitySummary.
  emitHome({
    messages: [message("done", ["user"])],
  } as unknown as Parameters<typeof emitHome>[0]);
  expect(t.state.status).toBe("answered");
  expect(t.state.draftText).toBe("");
  expect(t.state.activitySummary).toBeUndefined();
});

it("gates dictationTicket and transcribeDictation on an active selection and current scope", async () => {
  const t = setup();
  const dictationTicket = vi.fn(async () => ({
    ticket: "t1",
    url: "wss://example.com",
  }));
  const transcribeDictation = vi.fn(async () => "hello world");
  Object.assign(t.deps, { dictationTicket, transcribeDictation });

  // No active selection yet -> rejects without calling upstream.
  await expect(t.controller.dictationTicket()).rejects.toThrow("inactive");
  await expect(
    t.controller.transcribeDictation({ audio: new Uint8Array([1]) })
  ).rejects.toThrow("inactive");
  expect(dictationTicket).not.toHaveBeenCalled();
  expect(transcribeDictation).not.toHaveBeenCalled();

  // Active selection with signed-in scope -> forwards cleanly.
  await t.start();
  await expect(t.controller.dictationTicket()).resolves.toEqual({
    ticket: "t1",
    url: "wss://example.com",
  });
  await expect(
    t.controller.transcribeDictation({ audio: new Uint8Array([1, 2]) })
  ).resolves.toEqual({ transcript: "hello world" });

  // After closing selection -> rejects again.
  t.controller.cancel();
  await expect(t.controller.dictationTicket()).rejects.toThrow("inactive");
});

it("registers Point to Ask shortcut only while enabled, logs refusal, and rolls back failed edits", () => {
  const t = setup(false);
  const warn = vi.fn();
  const statuses: Array<string | undefined> = [];
  const custom = {
    key: "p" as const,
    modifiers: { alt: true, control: false, meta: true, shift: false },
  };
  const controller = new PointToAskController({
    ...t.deps,
    logger: { warn },
    onShortcutStatusChanged: (status) => statuses.push(status),
  });

  // Disabled: stores preference without grabbing OS shortcut.
  expect(controller.setShortcut(custom)).toBeUndefined();
  expect(t.register).not.toHaveBeenCalled();

  // Enabled with OS refusal: warns and marks unavailable without throwing.
  t.register.mockReturnValueOnce(false);
  controller.setEnabled(true);
  expect(warn).toHaveBeenCalledOnce();
  expect(controller.shortcutStatus).toBe("unavailable");
  expect(statuses.at(-1)).toBe("unavailable");

  // Rebind succeeds -> registered (without firing onShortcutStatusChanged); refused rebind -> warns, throws.
  const statusEventsBeforeEdit = statuses.length;
  expect(controller.setShortcut(custom)).toBe("registered");
  expect(statuses.length).toBe(statusEventsBeforeEdit);
  t.register.mockReturnValueOnce(false);
  expect(() =>
    controller.setShortcut({
      key: "k",
      modifiers: { alt: true, control: false, meta: true, shift: false },
    })
  ).toThrow();
  expect(warn).toHaveBeenCalledTimes(2);
  expect(controller.shortcutStatus).toBe("registered");

  // Initialization path with allowUnavailable updates shortcut and marks unavailable without throwing.
  t.register.mockReturnValueOnce(false);
  expect(
    controller.setShortcut(
      { key: "k", modifiers: { alt: true, control: false, meta: true, shift: false } },
      { allowUnavailable: true }
    )
  ).toBe("unavailable");
  expect(controller.shortcutStatus).toBe("unavailable");

  // Rollback from unavailable releases newly registered chord and keeps old shortcut & unavailable status.
  expect(controller.setShortcut(custom)).toBe("registered");
  controller.restoreShortcut(
    { key: "k", modifiers: { alt: true, control: false, meta: true, shift: false } },
    "unavailable"
  );
  expect(controller.shortcutStatus).toBe("unavailable");
  expect(t.unregister).toHaveBeenLastCalledWith("Alt+Super+P");

  // Clearing unregisters and marks unset; disabling clears status and preserves shortcut on disabled rollback.
  expect(controller.setShortcut(null)).toBe("unset");
  controller.setEnabled(false);
  expect(controller.shortcutStatus).toBeUndefined();
  controller.setShortcut(custom);
  controller.restoreShortcut(
    { key: "k", modifiers: { alt: true, control: false, meta: true, shift: false } },
    undefined
  );
  expect(controller.shortcutStatus).toBeUndefined();
  controller.setEnabled(true);
  expect(t.register).toHaveBeenLastCalledWith("Alt+Super+K", expect.any(Function));
});

it("fills back an assistant reply into an editable target with replace/insert modes and auto-closes after settle", async () => {
  const t = setup();
  const pendingFill = Promise.withResolvers<ScreenPointerFillResult>();
  t.pointer.hitTestAsync.mockResolvedValueOnce({
    ...hit,
    bundleId: "com.apple.Notes",
    editable: true,
    hasSelection: true,
  });
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snap,
    editable: true,
    hasSelection: true,
  });
  t.pointer.fillBackAsync.mockImplementationOnce(() => pendingFill.promise);

  await t.start();
  expect(t.state.editableTarget).toBeUndefined();
  await t.act(select);
  expect(t.state.editableTarget).toEqual({ mode: "replace" });
  await t.act(submit);
  t.push([message("Polished reply", ["user"])]);
  expect(t.state.status).toBe("answered");

  // User messages and unknown IDs are ignored.
  const userMsgId = t.state.messages[0]!.id;
  await t.act({ action: "fillBack", messageId: userMsgId });
  await t.act({ action: "fillBack", messageId: "unknown" });
  expect(t.pointer.fillBackAsync).not.toHaveBeenCalled();

  // Triggering fill-back on the final assistant reply transitions filling -> filled -> auto-close.
  const fillPromise = t.act({ action: "fillBack", messageId: "Polished reply" });
  expect(t.state.fillBack).toEqual({
    messageId: "Polished reply",
    status: "filling",
  });
  expect(t.pointer.fillBackAsync).toHaveBeenCalledExactlyOnceWith(
    hit.pid,
    hit.windowId,
    bounds.x,
    bounds.y,
    bounds.w,
    bounds.h,
    "Polished reply"
  );

  // Concurrent duplicate fillBack while filling is ignored.
  await t.act({ action: "fillBack", messageId: "Polished reply" });
  expect(t.pointer.fillBackAsync).toHaveBeenCalledTimes(1);

  pendingFill.resolve({ ok: true, clipboardRestored: true });
  await fillPromise;
  expect(t.state.fillBack).toEqual({
    messageId: "Polished reply",
    status: "filled",
  });
  expect(t.win.close).not.toHaveBeenCalled();

  const filledAt = t.deps.clock.now();
  await t.deps.clock.advanceTo(filledAt + 1199);
  expect(t.win.close).not.toHaveBeenCalled();
  await t.deps.clock.advanceTo(filledAt + 1200);
  expect(t.win.close).toHaveBeenCalledOnce();
  expect(t.state).toBeNull();
});

it("refuses fill-back on non-editable targets, dragged regions, and while streaming", async () => {
  const t = setup();

  // 1. Non-editable element -> editableTarget undefined, fillBack ignored.
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, editable: false });
  t.pointer.snapshotAsync.mockResolvedValueOnce({ ...snap, editable: false });
  await t.start();
  await t.act(select);
  expect(t.state.editableTarget).toBeUndefined();
  await t.act(submit);
  t.push([message("Reply", ["user"])]);
  await t.act({ action: "fillBack", messageId: "Reply" });
  expect(t.pointer.fillBackAsync).not.toHaveBeenCalled();

  // 2. Dragged region -> never editable.
  await t.start();
  await t.act({ action: "selectRegion", x: 120, y: 140, w: 320, h: 180 });
  expect(t.state.editableTarget).toBeUndefined();
  await t.act(submit);
  t.push([message("Region reply", ["user"])]);
  await t.act({ action: "fillBack", messageId: "Region reply" });
  expect(t.pointer.fillBackAsync).not.toHaveBeenCalled();

  // 3. Editable insert target -> blocked while streaming, allowed once answered.
  t.pointer.hitTestAsync.mockResolvedValueOnce({
    ...hit,
    editable: true,
    hasSelection: false,
  });
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snap,
    editable: true,
    hasSelection: false,
  });
  await t.start();
  await t.act(select);
  expect(t.state.editableTarget).toEqual({ mode: "insert" });
  await t.act(submit);
  t.push([message("First", ["user"])]);
  t.sendMessage.mockResolvedValueOnce(receipt("user-2"));
  await t.act(submit);
  t.push([], ["user-2"]);
  expect(t.state.status).toBe("streaming");
  await t.act({ action: "fillBack", messageId: "First" });
  expect(t.pointer.fillBackAsync).not.toHaveBeenCalled();
});

it("surfaces structured TOCTOU and clipboard errors on fill-back failure without closing the panel", async () => {
  const t = setup();
  const warn = vi.fn();
  Object.assign(t.deps, { logger: { warn } });
  t.pointer.hitTestAsync.mockResolvedValueOnce({
    ...hit,
    bundleId: "com.tinyspeck.slackmacgap",
    editable: true,
    hasSelection: false,
  });
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snap,
    editable: true,
    hasSelection: false,
  });

  await t.start();
  await t.act(select);
  await t.act(submit);
  t.push([message("Draft reply", ["user"])]);

  for (const error of [
    "window_changed",
    "clipboard_sensitive",
    "target_not_editable",
  ] as const) {
    warn.mockClear();
    t.pointer.fillBackAsync.mockResolvedValueOnce({ ok: false, error });
    await t.act({ action: "fillBack", messageId: "Draft reply" });
    expect(t.state.fillBack).toEqual({
      messageId: "Draft reply",
      status: "failed",
      error,
    });
    expect(t.win.close).not.toHaveBeenCalled();
    expect(warn).toHaveBeenCalledExactlyOnceWith("point-to-ask.fillBack.failed", {
      error,
      bundleId: "com.tinyspeck.slackmacgap",
    });
    expect(Object.keys(warn.mock.calls[0]![1]!)).toEqual(["error", "bundleId"]);
  }
});

it("does not auto-close when the user submits a follow-up while fill-back is in flight or settling", async () => {
  const t = setup();
  const pendingFill = Promise.withResolvers<ScreenPointerFillResult>();
  t.pointer.snapshotAsync.mockResolvedValueOnce({
    ...snap,
    editable: true,
    hasSelection: true,
  });
  t.pointer.fillBackAsync.mockImplementationOnce(() => pendingFill.promise);

  await t.start();
  await t.act(select);
  await t.act(submit);
  t.push([message("Draft 1", ["user"])]);
  expect(t.state.status).toBe("answered");

  // 1. User submits a follow-up while fillBackAsync is still pending -> resolving must not close or clobber fillBack.
  const fillPromise = t.act({ action: "fillBack", messageId: "Draft 1" });
  expect(t.state.fillBack).toEqual({ messageId: "Draft 1", status: "filling" });
  t.sendMessage.mockResolvedValueOnce(receipt("user-2"));
  await t.act({ action: "submit", text: "Make it shorter" });
  expect(t.state.status).toBe("sending");
  expect(t.state.fillBack).toBeUndefined();

  pendingFill.resolve({ ok: true, clipboardRestored: true });
  await fillPromise;
  expect(t.state.fillBack).toBeUndefined();
  const afterInFlight = t.deps.clock.now();
  await t.deps.clock.advanceTo(afterInFlight + 2000);
  expect(t.win.close).not.toHaveBeenCalled();

  // 2. Follow-up answers, user triggers fill-back, then submits another question during the 1200ms settle window.
  t.push([message("Draft 1", ["user"]), message("Draft 2", ["user-2"])]);
  expect(t.state.status).toBe("answered");
  await t.act({ action: "fillBack", messageId: "Draft 2" });
  expect(t.state.fillBack).toEqual({ messageId: "Draft 2", status: "filled" });

  const settledAt = t.deps.clock.now();
  await t.deps.clock.advanceTo(settledAt + 500);
  t.sendMessage.mockResolvedValueOnce(receipt("user-3"));
  await t.act({ action: "submit", text: "One more tweak" });
  await t.deps.clock.advanceTo(settledAt + 2000);
  expect(t.win.close).not.toHaveBeenCalled();
  expect(t.state.status).toBe("sending");
});
