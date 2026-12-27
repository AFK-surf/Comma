import { expect, it, vi } from "vitest";
import { pointToAskCloseMs, type PointToAskView } from "@comma/native-bridge";
import type {
  ScreenPointerFillResult,
  ScreenPointerHit,
  ScreenPointerSnapshot,
} from "../../../native/macos/ScreenPointer";
import { ManualMainClock } from "../test-clock";
import { OpenCommaShortcut } from "../open-comma-shortcut";
import {
  createPickerExit,
  createPickerFocusGuard,
  placePointToAskPanel,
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
function setup(
  enabled = true,
  extra?: {
    onOpen?: () => void;
    ensurePermissions?: () => boolean;
    dictationTicket?: PointToAskDeps["dictationTicket"];
    routerThreadsEnabled?: PointToAskDeps["routerThreadsEnabled"];
    subscribeThread?: PointToAskDeps["subscribeThread"];
  }
) {
  const clock = new ManualMainClock(100);
  const win = {
    originX: -1440,
    originY: 0,
    cursor: undefined as { x: number; y: number } | undefined,
    moveToPoint: vi.fn((x: number, _y: number) =>
      x >= 0 ? { originX: 0, originY: 0 } : { originX: -1440, originY: 0 }
    ),
    anchor: vi.fn(() => ({ x: 828, y: 166, up: false, top: 33, bottom: 892 })),
    setInteractive: vi.fn(),
    close: vi.fn(),
    show: vi.fn(),
    paint: vi.fn(),
  };
  const pointer = {
    beginSession: vi.fn(),
    endSession: vi.fn(),
    hitTestAsync: vi.fn<() => Promise<ScreenPointerHit | null>>(async () => hit),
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
    ...(extra?.onOpen ? { onOpen: extra.onOpen } : {}),
    ...(extra?.ensurePermissions ? { ensurePermissions: extra.ensurePermissions } : {}),
    ...(extra?.dictationTicket ? { dictationTicket: extra.dictationTicket } : {}),
    ...(extra?.routerThreadsEnabled
      ? { routerThreadsEnabled: extra.routerThreadsEnabled }
      : {}),
    ...(extra?.subscribeThread ? { subscribeThread: extra.subscribeThread } : {}),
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
  await t.act({ action: "paint" });
  expect(t.win.paint).toHaveBeenCalledOnce();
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
});

const area = { x: 0, y: 25, width: 1440, height: 875 };
const at = (t: Partial<typeof bounds>, a = area, origin = { x: 0, y: 0 }) =>
  placePointToAskPanel({ x: 100, y: 110, w: 250, h: 32, ...t }, a, origin);

it("stands the panel once, on the side where a full card has room", () => {
  expect(at({})).toEqual({ x: 100, y: 150, up: false, top: 33, bottom: 892 });
  // A low target: the composer opens above it, where the card can grow.
  expect(at({ y: 700 })).toMatchObject({ y: 692, up: true });
  // Only the composer has room beside a tall target. The card then grows into the limit.
  expect(at({ y: 60, h: 600 })).toMatchObject({ y: 668, up: false, bottom: 892 });
  // A whole window has no side.
  expect(at({ x: 0, y: 25, w: 1440, h: 875 })).toMatchObject({
    x: 8,
    y: 772,
    up: true,
  });
  // The panel stays on the screen, in the coordinates of its window.
  expect(at({ x: 1400 }).x).toBe(1012);
  expect(at({ x: -20, y: -60 })).toMatchObject({ x: 8, y: 33 });
  expect(
    at({ x: -900, y: -500 }, { ...area, x: -1440, y: -600 }, { x: -1440, y: -625 })
  ).toEqual({ x: 540, y: 165, up: false, top: 33, bottom: 892 });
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
it("prefers an exact reply over an earlier mixed reply in the same snapshot and across incremental SSE / thread pushes", async () => {
  const t = setup();
  await t.start();
  await t.act(select);
  await t.act(submit);
  t.push([
    { role: "user", messageId: "user" },
    message("mixed-first", ["user", "external"]),
  ]);
  expect(t.state.status).toBe("mixed_done");
  expect(t.state.messages.map((m) => m.text)).toEqual([submit.text]);
  t.push([
    { role: "user", messageId: "user" },
    message("mixed-first", ["user", "external"]),
    message("exact-second", ["user"]),
  ]);
  expect(t.state.status).toBe("answered");
  expect(t.state.messages.map((m) => m.text)).toEqual([submit.text, "exact-second"]);

  let emitThread!: Parameters<NonNullable<PointToAskDeps["subscribeThread"]>>[2];
  const stopThread = vi.fn();
  const subscribeThread = vi.fn<NonNullable<PointToAskDeps["subscribeThread"]>>(
    async (_workspace, _rootMessageId, update) => {
      emitThread = update;
      return stopThread;
    }
  );
  const threaded = setup(true, { subscribeThread, routerThreadsEnabled: () => true });
  await threaded.start();
  await threaded.act(select);
  await threaded.act(submit);
  threaded.push([
    { role: "user", messageId: "user" },
    message("mixed-home", ["user", "external"]),
  ]);
  expect(threaded.state.status).toBe("mixed_done");
  expect(threaded.state.messages.map((m) => m.text)).toEqual([submit.text]);
  emitThread({
    messages: [message("exact-thread", ["user"])],
  } as Parameters<typeof emitThread>[0]);
  expect(threaded.state.status).toBe("answered");
  expect(threaded.state.messages.map((m) => m.text)).toEqual([
    submit.text,
    "exact-thread",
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

it("keeps the panel's place and passes clicks through around it for the whole session", async () => {
  const t = setup();
  await t.start();
  await t.act(select);
  const place = { x: 828, y: 166, up: false, top: 33, bottom: 892 };
  expect(t.state.anchor).toEqual(place);
  expect(t.win.setInteractive).toHaveBeenLastCalledWith(false);
  for (const ask of [undefined, submit]) {
    if (ask) await t.act(ask);
    expect(t.state.anchor).toEqual(place);
    await t.act({ action: "interactive", value: true });
    expect(t.win.setInteractive).toHaveBeenLastCalledWith(true);
    await t.act({ action: "interactive", value: false });
    expect(t.win.setInteractive).toHaveBeenLastCalledWith(false);
  }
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
  await t.act({ action: "paint" });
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

it("drives open -> hover (without 10ms throttle drop) -> select -> submit end-to-end", async () => {
  const t = setup();
  expect(await t.controller.drive({ op: "state" })).toEqual({
    ok: true,
    state: { active: false, enabled: true, messagesCount: 0 },
  });

  const opened = await t.controller.drive({ op: "open" });
  expect(opened).toMatchObject({
    ok: true,
    state: { active: true, enabled: true, mode: "picking", messagesCount: 0 },
  });

  // Two immediate back-to-back hovers at the same clock tick must both run hitTestAsync (no 10ms drop).
  const hovered1 = await t.controller.drive({ op: "hover", x: -230, y: 200 });
  expect(hovered1).toMatchObject({
    ok: true,
    state: {
      active: true,
      mode: "picking",
      found: true,
      appName: "Notes",
      summary: "Revenue",
      bounds,
      protectedTarget: false,
    },
  });
  const secondBounds = { x: -200, y: 240, w: 120, h: 30 };
  t.pointer.hitTestAsync.mockResolvedValueOnce({
    ...hit,
    bounds: secondBounds,
    summary: "Margin",
  });
  const hovered2 = await t.controller.drive({ op: "hover", x: -180, y: 250 });
  expect(hovered2).toMatchObject({
    ok: true,
    state: {
      active: true,
      mode: "picking",
      found: true,
      summary: "Margin",
      bounds: secondBounds,
    },
  });
  expect(t.pointer.hitTestAsync).toHaveBeenCalledTimes(2);
  expect(t.state).toMatchObject({ bounds: secondBounds, summary: "Margin" });

  // Select captures screenshot + screenContext and transitions to panel.
  t.pointer.hitTestAsync.mockResolvedValueOnce(hit);
  const selected = await t.controller.drive({ op: "select", x: -230, y: 200 });
  expect(selected).toMatchObject({
    ok: true,
    state: {
      active: true,
      mode: "panel",
      status: "ready",
      appName: "Notes",
      bounds,
    },
  });
  expect(t.win.anchor).toHaveBeenCalledWith(bounds);
  expect(t.prepareScreenshotRef).toHaveBeenCalledOnce();

  // Submit sends the question through the real sendMessage path.
  const submitted = await t.controller.drive({ op: "submit", text: "Explain revenue" });
  expect(submitted).toMatchObject({
    ok: true,
    state: {
      active: true,
      mode: "panel",
      status: "sending",
      messagesCount: 1,
    },
  });
  expect(t.sendMessage).toHaveBeenCalledWith(
    expect.objectContaining({
      workspace: "w",
      text: "Explain revenue",
      screen_context: snap.screenContext,
      local_files: [expect.objectContaining({ localFileRef: "crop" })],
    })
  );

  // Cancel closes the overlay and returns inactive state.
  const cancelled = await t.controller.drive({ op: "cancel" });
  expect(cancelled).toEqual({
    ok: true,
    state: { active: false, enabled: true, messagesCount: 0 },
  });
  expect(t.win.close).toHaveBeenCalledOnce();
});

it("handles drive error paths: disabled, no workspace, protected target, submit before select, and region abort", async () => {
  const disabled = setup(false);
  expect(await disabled.controller.drive({ op: "open" })).toMatchObject({
    ok: false,
    error: "point_to_ask_disabled",
  });

  const t = setup();
  // Submit before selecting returns not_in_panel.
  expect(await t.controller.drive({ op: "submit", text: "Hello" })).toMatchObject({
    ok: false,
    error: "not_in_panel",
  });

  // Protected target returns protected_target without closing the overlay.
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, protected: true });
  const prot = await t.controller.drive({ op: "select", x: -230, y: 200 });
  expect(prot).toMatchObject({
    ok: false,
    error: "protected_target",
    state: { active: true, mode: "picking", protectedTarget: true },
  });
  expect(t.win.close).not.toHaveBeenCalled();

  // Region abort returns region_aborted with regionNotice.
  t.pointer.snapshotRegionAsync.mockResolvedValueOnce({
    aborted: true,
    abortReason: "occluded",
    protected: false,
    windowOnly: false,
  });
  const aborted = await t.controller.drive({
    op: "select_region",
    x: 10,
    y: 20,
    w: 100,
    h: 80,
  });
  expect(aborted).toMatchObject({
    ok: false,
    error: "region_aborted",
    state: { active: true, mode: "picking", regionNotice: "occluded" },
  });

  // Region success transitions to panel.
  const regionOk = await t.controller.drive({
    op: "select_region",
    x: 120,
    y: 140,
    w: 320,
    h: 180,
  });
  expect(regionOk).toMatchObject({
    ok: true,
    state: { active: true, mode: "panel", appName: "Figma" },
  });

  // No workspace returns no_workspace on open.
  await t.controller.drive({ op: "cancel" });
  t.deps.currentScope.mockReturnValue(undefined);
  expect(await t.controller.drive({ op: "open" })).toMatchObject({
    ok: false,
    error: "no_workspace",
  });
});

it("handles native ScreenPointer null-on-same-leaf, preserves lastHoverPoint, classifies protected targets without pid/windowId, guards expectedWindowId, cancels submit before dispatch, and updates multi-display origin", async () => {
  const t = setup();

  // P1-1a: hit -> null (same AX leaf) during hover -> select must succeed with exact coordinates.
  t.pointer.hitTestAsync.mockResolvedValueOnce(hit).mockResolvedValueOnce(null);
  expect(await t.controller.drive({ op: "hover", x: -245, y: 195 })).toMatchObject({
    ok: true,
    state: { active: true, mode: "picking", found: true, summary: "Revenue" },
  });
  expect(await t.controller.drive({ op: "select", x: -245, y: 195 })).toMatchObject({
    ok: true,
    state: { active: true, mode: "panel" },
  });
  expect(t.pointer.snapshotAsync).toHaveBeenLastCalledWith(
    -245,
    195,
    hit.pid,
    hit.windowId,
    bounds.x,
    bounds.y,
    bounds.w,
    bounds.h,
    false
  );

  // P1-1b: coordinate-less select preserves exact lastHoverPoint instead of drifting to bounds center.
  await t.controller.drive({ op: "cancel" });
  t.pointer.hitTestAsync.mockResolvedValueOnce(hit);
  await t.controller.drive({ op: "hover", x: -290, y: 185 });
  expect(await t.controller.drive({ op: "select" })).toMatchObject({
    ok: true,
    state: { active: true, mode: "panel" },
  });
  expect(t.pointer.snapshotAsync).toHaveBeenLastCalledWith(
    -290,
    185,
    hit.pid,
    hit.windowId,
    bounds.x,
    bounds.y,
    bounds.w,
    bounds.h,
    false
  );

  // P1-1c: protected target omitting pid/windowId (native ScreenPointer contract) returns protected_target.
  await t.controller.drive({ op: "cancel" });
  t.pointer.hitTestAsync.mockResolvedValueOnce({
    found: true,
    protected: true,
    windowOnly: false,
    bounds,
    appName: "1Password",
  });
  expect(await t.controller.drive({ op: "select", x: -230, y: 200 })).toMatchObject({
    ok: false,
    error: "protected_target",
  });

  // P1-2: expectedWindowId rejects occluded upper window on hover, select, and select_region.
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowId: 99 });
  expect(
    await t.controller.drive({ op: "hover", x: -230, y: 200, expectedWindowId: 9 })
  ).toMatchObject({ ok: false, error: "target_changed" });
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowId: 99 });
  expect(
    await t.controller.drive({ op: "select", x: -230, y: 200, expectedWindowId: 9 })
  ).toMatchObject({ ok: false, error: "target_changed" });
  expect(t.state.mode).toBe("picking");
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowId: 99 });
  expect(
    await t.controller.drive({
      op: "select_region",
      x: 10,
      y: 20,
      w: 100,
      h: 80,
      expectedWindowId: 9,
    })
  ).toMatchObject({ ok: false, error: "target_changed" });
  expect(t.state.mode).toBe("picking");

  // P2-5: cross-display coordinates move overlay window and update originX/originY.
  const secondaryBounds = { x: 200, y: 120, w: 140, h: 36 };
  t.pointer.hitTestAsync.mockResolvedValueOnce({
    ...hit,
    bounds: secondaryBounds,
  });
  await t.controller.drive({ op: "hover", x: 240, y: 135 });
  expect(t.win.moveToPoint).toHaveBeenCalledWith(240, 135);
  expect(t.state.originX).toBe(0);
  expect(t.state.originY).toBe(0);

  // P1-3: cancelling submit while prepared is pending must NOT call sendMessage.
  await t.controller.drive({ op: "cancel" });
  const slowRefStarted = Promise.withResolvers<void>();
  const slowRef = Promise.withResolvers<{
    localFileRef: string;
    displayName: string;
    mediaType: string;
    size: number;
  }>();
  t.prepareScreenshotRef.mockImplementationOnce(() => {
    slowRefStarted.resolve();
    return slowRef.promise;
  });
  t.pointer.hitTestAsync.mockResolvedValueOnce(hit);
  await t.controller.drive({ op: "hover", x: -230, y: 200 });
  const selectPromise = t.controller.drive({ op: "select", x: -230, y: 200 });
  await slowRefStarted.promise;
  const abort = new AbortController();
  const submitPromise = t.controller.drive(
    { op: "submit", text: "Late question" },
    { signal: abort.signal }
  );
  abort.abort();
  slowRef.resolve({
    localFileRef: "crop",
    displayName: "crop.png",
    mediaType: "image/png",
    size: 3,
  });
  await selectPromise;
  expect(await submitPromise).toMatchObject({ ok: false, error: "cancelled" });
  expect(t.sendMessage).not.toHaveBeenCalled();
  expect(t.state.status).toBe("ready");
  expect(t.state.messages).toHaveLength(0);
});

it("enforces native snapshotRegionAsync target_changed and aborts hover/select/select_region before panel or screenshot upload", async () => {
  const t = setup();

  // P1-2: pre-check hits window 20, but native snapshotRegionAsync observes window B (target_changed) -> stays in picking, never enters panel or sends.
  t.pointer.hitTestAsync.mockResolvedValueOnce({ ...hit, windowId: 20 });
  t.pointer.snapshotRegionAsync.mockResolvedValueOnce({
    aborted: true,
    abortReason: "target_changed",
    protected: false,
    windowOnly: false,
    windowId: 21,
  });
  const regionMismatch = await t.controller.drive({
    op: "select_region",
    x: 10,
    y: 20,
    w: 100,
    h: 80,
    expectedWindowId: 20,
  });
  expect(regionMismatch).toMatchObject({ ok: false, error: "target_changed" });
  expect(t.pointer.snapshotRegionAsync).toHaveBeenLastCalledWith(10, 20, 100, 80, 20);
  expect(t.state.mode).toBe("picking");
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();
  expect(t.sendMessage).not.toHaveBeenCalled();

  // P1-3a (select): abort while snapshotAsync is pending -> cancelled, stays in picking, prepareScreenshotRef called 0 times.
  const pendingSnap = Promise.withResolvers<ScreenPointerSnapshot>();
  t.pointer.hitTestAsync.mockResolvedValueOnce(hit);
  t.pointer.snapshotAsync.mockImplementationOnce(() => pendingSnap.promise);
  await t.controller.drive({ op: "hover", x: -230, y: 200 });
  const selectAbort = new AbortController();
  const selectDrive = t.controller.drive(
    { op: "select" },
    { signal: selectAbort.signal }
  );
  selectAbort.abort();
  pendingSnap.resolve(snap);
  expect(await selectDrive).toMatchObject({ ok: false, error: "cancelled" });
  expect(t.state.mode).toBe("picking");
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();

  // P1-3a (select_region): abort while snapshotRegionAsync is pending -> cancelled, stays in picking, prepareScreenshotRef called 0 times.
  const pendingRegion = Promise.withResolvers<ScreenPointerSnapshot>();
  t.pointer.snapshotRegionAsync.mockImplementationOnce(() => pendingRegion.promise);
  const regionAbort = new AbortController();
  const regionDrive = t.controller.drive(
    { op: "select_region", x: 120, y: 140, w: 320, h: 180 },
    { signal: regionAbort.signal }
  );
  regionAbort.abort();
  pendingRegion.resolve({
    aborted: false,
    protected: false,
    windowOnly: false,
    windowId: 9,
    screenContext: {
      app: { name: "Figma", bundle_id: "com.figma.Desktop" },
      window: { title: "Design" },
      target: { role: "AXRegion", bounds: { x: 120, y: 140, w: 320, h: 180 } },
      siblings: [],
    },
    screenshotPngBase64: "AQID",
  });
  expect(await regionDrive).toMatchObject({ ok: false, error: "cancelled" });
  expect(t.state.mode).toBe("picking");
  expect(t.prepareScreenshotRef).not.toHaveBeenCalled();
});

it("atomically closes panel and unsubscribes late subscribeHome when select or select_region aborts during subscribeHome", async () => {
  const t = setup();

  // 1. select: prepareScreenshotRef resolves, subscribeHome hangs -> abort() -> release subscribeHome.
  const sub1Started = Promise.withResolvers<void>();
  const sub1Gate = Promise.withResolvers<() => void>();
  const lateStop1 = vi.fn();
  t.deps.subscribeHome.mockImplementationOnce(async () => {
    sub1Started.resolve();
    return sub1Gate.promise;
  });
  t.pointer.hitTestAsync.mockResolvedValueOnce(hit);
  await t.controller.drive({ op: "hover", x: -230, y: 200 });
  const selectAbort = new AbortController();
  const selectDrive = t.controller.drive(
    { op: "select" },
    { signal: selectAbort.signal }
  );
  await sub1Started.promise;
  selectAbort.abort();
  sub1Gate.resolve(lateStop1);
  expect(await selectDrive).toMatchObject({
    ok: false,
    error: "cancelled",
    state: { active: false },
  });
  expect(lateStop1).toHaveBeenCalledOnce();
  expect(await t.controller.drive({ op: "state" })).toMatchObject({
    ok: true,
    state: { active: false },
  });
  expect(await t.controller.drive({ op: "submit", text: "Should fail" })).toMatchObject(
    {
      ok: false,
      error: "not_in_panel",
    }
  );
  expect(t.sendMessage).not.toHaveBeenCalled();

  // 2. select_region: prepareScreenshotRef resolves, subscribeHome hangs -> abort() -> release subscribeHome.
  const sub2Started = Promise.withResolvers<void>();
  const sub2Gate = Promise.withResolvers<() => void>();
  const lateStop2 = vi.fn();
  t.deps.subscribeHome.mockImplementationOnce(async () => {
    sub2Started.resolve();
    return sub2Gate.promise;
  });
  const regionAbort = new AbortController();
  const regionDrive = t.controller.drive(
    { op: "select_region", x: 120, y: 140, w: 320, h: 180 },
    { signal: regionAbort.signal }
  );
  await sub2Started.promise;
  regionAbort.abort();
  sub2Gate.resolve(lateStop2);
  expect(await regionDrive).toMatchObject({
    ok: false,
    error: "cancelled",
    state: { active: false },
  });
  expect(lateStop2).toHaveBeenCalledOnce();
  expect(await t.controller.drive({ op: "state" })).toMatchObject({
    ok: true,
    state: { active: false },
  });
  expect(await t.controller.drive({ op: "submit", text: "Should fail" })).toMatchObject(
    {
      ok: false,
      error: "not_in_panel",
    }
  );
  expect(t.sendMessage).not.toHaveBeenCalled();
});

it("fences concurrent bridge select A against UI select B with shared selectionGeneration and keeps a single Home subscription", async () => {
  const onOpen = vi.fn();
  const t = setup(true, { onOpen });
  const hitA: ScreenPointerHit = {
    found: true,
    protected: false,
    windowOnly: false,
    pid: 101,
    windowId: 11,
    appName: "AppA",
    bundleId: "com.example.AppA",
    summary: "Button A",
    bounds: { x: 10, y: 10, w: 80, h: 30 },
  };
  const hitB: ScreenPointerHit = {
    found: true,
    protected: false,
    windowOnly: false,
    pid: 202,
    windowId: 22,
    appName: "AppB",
    bundleId: "com.example.AppB",
    summary: "Button B",
    bounds: { x: 200, y: 200, w: 90, h: 40 },
  };
  const snapA: ScreenPointerSnapshot = {
    aborted: false,
    protected: false,
    windowOnly: false,
    screenContext: {
      app: { name: "AppA", bundle_id: "com.example.AppA" },
      window: { title: "Win A" },
      target: { role: "AXButton", bounds: hitA.bounds },
      siblings: [],
    },
    screenshotPngBase64: "AAAA",
  };
  const snapB: ScreenPointerSnapshot = {
    aborted: false,
    protected: false,
    windowOnly: false,
    screenContext: {
      app: { name: "AppB", bundle_id: "com.example.AppB" },
      window: { title: "Win B" },
      target: { role: "AXButton", bounds: hitB.bounds },
      siblings: [],
    },
    screenshotPngBase64: "BBBB",
  };

  const gateA = Promise.withResolvers<ScreenPointerSnapshot>();
  t.pointer.hitTestAsync.mockResolvedValueOnce(hitA).mockResolvedValueOnce(hitB);
  t.pointer.snapshotAsync
    .mockImplementationOnce(() => gateA.promise)
    .mockResolvedValueOnce(snapB);

  const stops: ReturnType<typeof vi.fn>[] = [];
  t.deps.subscribeHome.mockImplementation(async () => {
    const stop = vi.fn();
    stops.push(stop);
    return stop;
  });

  // 1. Bridge hovers A and starts select A (suspended in snapshotAsync).
  await t.controller.drive({ op: "hover", x: 15, y: 15 });
  expect(onOpen).not.toHaveBeenCalled();
  expect(t.controller.isUserOwned()).toBe(false);
  const bridgeSelectA = t.controller.drive(
    { op: "select" },
    { signal: new AbortController().signal }
  );
  await Promise.resolve();

  // 2. While A is awaiting snapshotAsync, UI hovers B (after 10ms hover throttle) and clicks B.
  await t.deps.clock.advanceTo(t.deps.clock.now() + 20);
  await t.controller.act({
    selection: t.state.selection,
    command: { action: "hover", x: 210, y: 210 },
  });
  await t.controller.act({
    selection: t.state.selection,
    command: { action: "select", x: 210, y: 210 },
  });

  // 3. Now A's snapshotAsync resolves late: must be superseded without mutating panel or adding a 2nd subscription.
  gateA.resolve(snapA);
  expect(await bridgeSelectA).toMatchObject({
    ok: false,
    error: "selection_superseded",
  });
  expect(t.state.mode).toBe("panel");
  expect(t.state.appName).toBe("AppB");
  expect(t.deps.subscribeHome).toHaveBeenCalledTimes(1);

  // 4. Submitting sends B's context, not A's, and closing cleans up the single Home subscription.
  await t.controller.act({
    selection: t.state.selection,
    command: { action: "submit", text: "What is this?" },
  });
  expect(t.sendMessage).toHaveBeenCalledWith(
    expect.objectContaining({
      text: "What is this?",
      screen_context: expect.objectContaining({
        app: { name: "AppB", bundle_id: "com.example.AppB" },
      }),
    })
  );
  t.controller.cancel();
  expect(stops).toHaveLength(1);
  expect(stops[0]).toHaveBeenCalledOnce();
});

it("drops a stale bridge select that aborts after UI hovers another target without closing the overlay", async () => {
  const t = setup();
  const hitA: ScreenPointerHit = {
    found: true,
    protected: false,
    windowOnly: false,
    pid: 101,
    windowId: 11,
    appName: "AppA",
    bundleId: "com.example.AppA",
    summary: "Button A",
    bounds: { x: 10, y: 10, w: 80, h: 30 },
  };
  const hitB: ScreenPointerHit = {
    found: true,
    protected: false,
    windowOnly: false,
    pid: 202,
    windowId: 22,
    appName: "AppB",
    bundleId: "com.example.AppB",
    summary: "Button B",
    bounds: { x: 200, y: 200, w: 90, h: 40 },
  };
  const gateA = Promise.withResolvers<ScreenPointerSnapshot>();
  t.pointer.hitTestAsync.mockResolvedValueOnce(hitA).mockResolvedValueOnce(hitB);
  t.pointer.snapshotAsync.mockImplementationOnce(() => gateA.promise);

  await t.controller.drive({ op: "hover", x: 15, y: 15 });
  const selectA = t.controller.drive(
    { op: "select" },
    { signal: new AbortController().signal }
  );
  await Promise.resolve();

  // While A's snapshotAsync is pending, user hovers B.
  await t.deps.clock.advanceTo(t.deps.clock.now() + 20);
  await t.controller.act({
    selection: t.state.selection,
    command: { action: "hover", x: 210, y: 210 },
  });
  expect(t.state.mode).toBe("picking");
  expect(t.state.appName).toBe("AppB");

  // A's snapshotAsync fails/aborts late: must be superseded silently without closing the overlay!
  gateA.resolve({
    aborted: true,
    protected: false,
    windowOnly: false,
    screenContext: { app: { name: "AppA", bundle_id: "com.example.AppA" } },
  });
  expect(await selectA).toMatchObject({ ok: false, error: "selection_superseded" });
  expect(t.state.mode).toBe("picking");
  expect(t.state.appName).toBe("AppB");
});

it("tracks user vs bridge ownership: bridge drive skips onOpen, manual startPicking claims ownership and triggers onOpen, cancel resets ownership", async () => {
  const onOpen = vi.fn();
  const t = setup(true, { onOpen });

  expect(t.controller.isUserOwned()).toBe(false);

  // Bridge open does not fire onOpen (keeps QCC listening) and is bridge-owned.
  const opened = await t.controller.drive({ op: "open" });
  expect(opened).toMatchObject({ ok: true, state: { active: true, mode: "picking" } });
  expect(onOpen).not.toHaveBeenCalled();
  expect(t.controller.isUserOwned()).toBe(false);

  // Manual user startPicking while bridge-owned switches to user-owned and fires onOpen.
  t.controller.startPicking();
  expect(onOpen).toHaveBeenCalledTimes(1);
  expect(t.controller.isUserOwned()).toBe(true);
  expect(t.state.mode).toBe("picking");

  // Cancelling (e.g. workspace switch) clears ownership and closes the overlay.
  t.controller.cancel();
  expect(t.controller.isUserOwned()).toBe(false);
  expect(await t.controller.drive({ op: "state" })).toMatchObject({
    ok: true,
    state: { active: false },
  });

  // Bridge open followed by bridge cancel also cleans up cleanly.
  await t.controller.drive({ op: "open" });
  expect(onOpen).toHaveBeenCalledTimes(1);
  expect(t.controller.isUserOwned()).toBe(false);
  const cancelled = await t.controller.drive({ op: "cancel" });
  expect(cancelled).toMatchObject({ ok: true, state: { active: false } });
  expect(t.controller.isUserOwned()).toBe(false);
});

it("marks bridge-owned views with bridgeOwned and rejects panel dictation while allowing manual dictation", async () => {
  const onOpen = vi.fn();
  const dictationTicket = vi.fn(async () => ({
    ticket: "tok_1",
    url: "wss://example.test/dictation",
  }));
  const t = setup(true, { onOpen, dictationTicket });

  // Bridge opens and selects a target into panel mode: bridgeOwned is true and QCC stays listening (no onOpen).
  const selected = await t.controller.drive({ op: "select", x: -230, y: 200 });
  expect(selected).toMatchObject({ ok: true, state: { active: true, mode: "panel" } });
  expect(t.state.bridgeOwned).toBe(true);
  expect(t.controller.isUserOwned()).toBe(false);
  expect(onOpen).not.toHaveBeenCalled();

  // Main refuses both live dictationTicket and batch transcribeDictation in bridge-owned mode.
  await expect(t.controller.dictationTicket()).rejects.toThrow(
    "Point & Ask dictation unavailable while Quick Control Computer is active"
  );
  await expect(
    t.controller.transcribeDictation({ audio: new Uint8Array([1, 2, 3]) })
  ).rejects.toThrow(
    "Point & Ask dictation unavailable while Quick Control Computer is active"
  );
  expect(dictationTicket).not.toHaveBeenCalled();
  expect(onOpen).not.toHaveBeenCalled();
  expect(t.controller.isUserOwned()).toBe(false);

  // Manual user startPicking clears bridgeOwned, invokes onOpen, and permits dictationTicket.
  t.controller.startPicking();
  expect(t.state.bridgeOwned).toBeUndefined();
  expect(t.controller.isUserOwned()).toBe(true);
  expect(onOpen).toHaveBeenCalledTimes(1);
  await expect(t.controller.dictationTicket()).resolves.toEqual({
    ticket: "tok_1",
    url: "wss://example.test/dictation",
  });
  expect(dictationTicket).toHaveBeenCalledTimes(1);
});

it("aborts user-initiated picking when ensurePermissions returns false, and skips it for bridge", () => {
  const onOpen = vi.fn();
  const ensurePermissions = vi.fn(() => false);
  const t = setup(true, { onOpen, ensurePermissions });

  t.controller.startPicking("user");
  expect(ensurePermissions).toHaveBeenCalledTimes(1);
  expect(onOpen).not.toHaveBeenCalled();
  expect(t.pointer.beginSession).not.toHaveBeenCalled();

  t.controller.startPicking("bridge");
  expect(ensurePermissions).toHaveBeenCalledTimes(1);
  expect(t.pointer.beginSession).toHaveBeenCalledTimes(1);
});

it("streams and resolves folded Router thread replies via subscribeThread, reuses the root on follow-ups, and cleans up on close", async () => {
  let emitThread!: Parameters<NonNullable<PointToAskDeps["subscribeThread"]>>[2];
  const stopThread = vi.fn();
  const subscribeThread = vi.fn<NonNullable<PointToAskDeps["subscribeThread"]>>(
    async (_workspace, _rootMessageId, update) => {
      emitThread = update;
      return stopThread;
    }
  );
  const t = setup(true, { subscribeThread, routerThreadsEnabled: () => true });
  t.sendMessage
    .mockResolvedValueOnce(receipt("q1"))
    .mockResolvedValueOnce(receipt("q2"));

  await t.start();
  await t.act(select);
  // Folded Home (`scope="main"`) only contains the root user question, never the folded thread replies.
  t.push([{ messageId: "q1", role: "user", text: "Explain this" }]);

  await t.act(submit);
  expect(subscribeThread).toHaveBeenCalledTimes(1);
  expect(subscribeThread).toHaveBeenCalledWith(
    "w",
    "q1",
    expect.any(Function),
    expect.any(Function)
  );
  expect(t.state.status).toBe("sending");

  // Streaming draft arrives on routerThreadMessages while Home stays folded.
  emitThread({
    messages: [],
    assistantDraft: {
      conversationId: "home",
      draftId: "draft_1",
      responseKey: "rsp:q1",
      status: "streaming",
      sourceMessageIds: ["q1"],
      text: "Working on it",
    },
  });
  expect(t.state.status).toBe("streaming");
  expect(t.state.draftText).toBe("Working on it");

  // Committed reply arrives on routerThreadMessages.
  emitThread({
    messages: [message("a1", ["q1"])],
  } as Parameters<typeof emitThread>[0]);
  expect(t.state.status).toBe("answered");
  expect(t.state.messages).toContainEqual({
    role: "assistant",
    id: "a1",
    text: "a1",
  });

  // Follow-up in the same Point-to-Ask session reuses the thread root subscription.
  await t.act({ action: "submit", text: "More details" });
  expect(t.sendMessage).toHaveBeenLastCalledWith(
    expect.objectContaining({ reply_to_message_id: "a1" })
  );
  expect(subscribeThread).toHaveBeenCalledTimes(1);

  emitThread({
    messages: [message("a1", ["q1"]), message("a2", ["q2"])],
  } as Parameters<typeof emitThread>[0]);
  expect(t.state.status).toBe("answered");
  expect(t.state.messages).toContainEqual({
    role: "assistant",
    id: "a2",
    text: "a2",
  });

  // Closing Point-to-Ask cleans up the thread subscription.
  t.controller.cancel();
  expect(stopThread).toHaveBeenCalledTimes(1);
});

it("unsubscribes a late-resolving thread subscription if Point to Ask closes first", async () => {
  let resolveSub!: (stop: () => void) => void;
  const stopThread = vi.fn();
  const subscribeThread = vi.fn<NonNullable<PointToAskDeps["subscribeThread"]>>(
    () =>
      new Promise<() => void>((resolve) => {
        resolveSub = resolve;
      })
  );
  const t = setup(true, { subscribeThread, routerThreadsEnabled: () => true });
  t.sendMessage.mockResolvedValueOnce(receipt("q_late"));

  await t.start();
  await t.act(select);
  await t.act(submit);
  expect(subscribeThread).toHaveBeenCalledWith(
    "w",
    "q_late",
    expect.any(Function),
    expect.any(Function)
  );

  t.controller.cancel();
  resolveSub(stopThread);
  await Promise.resolve();
  await Promise.resolve();
  expect(stopThread).toHaveBeenCalledTimes(1);
});

it("skips routerThreadMessages subscription when routerThreadsEnabled is false or omitted, and subscribes when enabled", async () => {
  const subscribeThreadOff = vi.fn<NonNullable<PointToAskDeps["subscribeThread"]>>(
    async () => () => {}
  );
  // Default (omitted routerThreadsEnabled) does not subscribe to routerThreadMessages.
  const tDefault = setup(true, { subscribeThread: subscribeThreadOff });
  tDefault.sendMessage.mockResolvedValueOnce(receipt("q_default"));
  await tDefault.start();
  await tDefault.act(select);
  await tDefault.act(submit);
  expect(subscribeThreadOff).not.toHaveBeenCalled();
  tDefault.push([message("flat answer", ["q_default"])]);
  expect(tDefault.state.status).toBe("answered");

  // Explicit false also skips subscribeThread and resolves from Home.
  let threadsEnabled = false;
  const stopThread = vi.fn<() => void>();
  const subscribeThread = vi.fn<NonNullable<PointToAskDeps["subscribeThread"]>>(
    async () => stopThread
  );
  const t = setup(true, {
    subscribeThread,
    routerThreadsEnabled: () => threadsEnabled,
  });
  t.sendMessage.mockResolvedValueOnce(receipt("q_off"));
  await t.start();
  await t.act(select);
  await t.act(submit);
  expect(subscribeThread).not.toHaveBeenCalled();
  t.push([message("home answer", ["q_off"])]);
  expect(t.state.status).toBe("answered");
  t.controller.cancel();

  // Turning routerThreadsEnabled on subscribes to routerThreadMessages on the next session.
  threadsEnabled = true;
  t.sendMessage.mockResolvedValueOnce(receipt("q_on"));
  await t.start();
  await t.act(select);
  await t.act(submit);
  expect(subscribeThread).toHaveBeenCalledTimes(1);
  expect(subscribeThread).toHaveBeenCalledWith(
    "w",
    "q_on",
    expect.any(Function),
    expect.any(Function)
  );
  t.controller.cancel();
  expect(stopThread).toHaveBeenCalledTimes(1);
});

it("keeps a closed panel in sight without keys or clicks, then hides it", async () => {
  const clock = new ManualMainClock(0);
  let visible = true;
  const win = {
    isDestroyed: () => false,
    isVisible: () => visible,
    setIgnoreMouseEvents: vi.fn(),
    blur: vi.fn(),
    hide: vi.fn(() => void (visible = false)),
  };
  const exit = createPickerExit(win, clock);
  exit.leave();
  expect(win.setIgnoreMouseEvents).toHaveBeenCalledWith(true);
  expect(win.blur).toHaveBeenCalledOnce();
  await clock.advanceTo(pointToAskCloseMs);
  expect(win.hide).not.toHaveBeenCalled();
  await clock.advanceTo(pointToAskCloseMs + 100);
  expect(win.hide).toHaveBeenCalledOnce();

  // Opened again on the way out: the next session finds a hidden window, so it is shown with the
  // keys like any other, and the hide of the last panel does not take it away.
  visible = true;
  exit.leave();
  exit.reopen();
  expect(visible).toBe(false);
  visible = true;
  await clock.advanceTo(5000);
  expect(visible).toBe(true);

  // Nothing is on its way out: a window in sight is left alone.
  exit.reopen();
  expect(visible).toBe(true);
});
