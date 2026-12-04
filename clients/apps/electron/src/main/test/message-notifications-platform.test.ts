import { beforeEach, describe, expect, it, vi } from "vitest";

const electronMock = vi.hoisted(() => {
  type Listener = (...args: unknown[]) => void;

  class Notification {
    static isSupported = vi.fn(() => true);
    static getHistory = vi.fn(async (): Promise<Notification[]> => []);
    static remove = vi.fn();
    static enforceWindowsTagLimit = false;
    static instances: Notification[] = [];
    /** Makes the next constructed wrapper's show() throw, as Electron does without a presenter. */
    static failNextShow: Error | undefined;
    /** Told each time a wrapper's show() reaches Electron. */
    static onShow: (() => void) | undefined;

    readonly id: string;
    readonly groupId: string;
    readonly close = vi.fn(() => this.emit("close"));
    readonly listeners = new Map<
      string,
      Array<{ listener: Listener; once: boolean }>
    >();
    readonly options: Record<string, unknown>;
    readonly show = vi.fn(() => {
      const error = Notification.failNextShow;
      if (error) {
        Notification.failNextShow = undefined;
        throw error;
      }
      Notification.onShow?.();
    });

    constructor(
      options: Record<string, unknown>,
      { track = true }: { track?: boolean } = {}
    ) {
      this.options = options;
      this.id = typeof options.id === "string" ? options.id : "";
      this.groupId = typeof options.groupId === "string" ? options.groupId : "";
      if (Notification.enforceWindowsTagLimit) {
        if (this.id.length > 64) {
          throw new Error(
            "Notification id exceeds Windows limit of 64 UTF-16 characters"
          );
        }
        if (this.groupId.length > 64) {
          throw new Error(
            "Notification groupId exceeds Windows limit of 64 UTF-16 characters"
          );
        }
      }
      if (track) Notification.instances.push(this);
    }

    on(event: string, listener: Listener) {
      this.listeners.set(event, [
        ...(this.listeners.get(event) ?? []),
        { listener, once: false },
      ]);
      return this;
    }

    once(event: string, listener: Listener) {
      this.listeners.set(event, [
        ...(this.listeners.get(event) ?? []),
        { listener, once: true },
      ]);
      return this;
    }

    emit(event: string, ...args: unknown[]) {
      const listeners = this.listeners.get(event) ?? [];
      this.listeners.set(
        event,
        listeners.filter(({ once }) => !once)
      );
      for (const { listener } of listeners) listener(...args);
    }
  }

  const appListeners = new Map<string, Set<Listener>>();
  const app = {
    emit(event: string) {
      for (const listener of appListeners.get(event) ?? []) listener();
    },
    off: vi.fn((event: string, listener: Listener) => {
      appListeners.get(event)?.delete(listener);
    }),
    on: vi.fn((event: string, listener: Listener) => {
      appListeners.set(event, new Set([...(appListeners.get(event) ?? []), listener]));
    }),
  };

  return {
    BrowserWindow: { getFocusedWindow: vi.fn(() => null) },
    Notification,
    app,
  };
});

vi.mock("electron", () => electronMock);

import {
  DISMISS_ON_FOCUS_DELAY_MS,
  MAX_RETAINED_MESSAGE_NOTIFICATIONS,
  MESSAGE_NOTIFICATION_SOUND,
  createElectronMessageNotificationsPlatform,
} from "../message-notifications-platform";
import { ManualMainClock } from "../test-clock";

const instances = () => electronMock.Notification.instances;

/** Resolves once `count` wrappers in all have passed the authorization hop and reached Electron. */
function posted(count: number) {
  const reached = Promise.withResolvers<void>();
  const check = () => {
    if (instances().length >= count) reached.resolve();
  };
  electronMock.Notification.onShow = check;
  check();
  return reached.promise;
}

function input(overrides: { title?: string; body?: string } = {}) {
  return {
    body: "body",
    onClick: vi.fn(),
    onReply: vi.fn(),
    playSound: true,
    replyPlaceholder: "Reply",
    title: "title",
    ...overrides,
  };
}

function deferredAuthorization() {
  let grant!: (granted: boolean) => void;
  const authorize = vi.fn(
    () =>
      new Promise<boolean>((resolve) => {
        grant = resolve;
      })
  );
  return { authorize, grant: (granted: boolean) => grant(granted) };
}

function createPlatform({
  authorize = vi.fn(async () => true),
  clock = new ManualMainClock(),
  isAuthorized,
  openMainWindow = vi.fn(async () => undefined),
  os = "macos",
}: {
  authorize?: () => Promise<boolean>;
  clock?: ManualMainClock;
  isAuthorized?: () => Promise<boolean>;
  openMainWindow?: (
    route?: string,
    options?: { navigateExisting?: boolean | undefined }
  ) => Promise<void>;
  os?: "macos" | "windows" | "linux";
} = {}) {
  const activateApp = vi.fn();
  const warn = vi.fn();
  const platform = createElectronMessageNotificationsPlatform({
    activateApp,
    authorize,
    clock,
    ...(isAuthorized ? { isAuthorized } : {}),
    log: { warn },
    openMainWindow,
    os,
    setBadgeCount: vi.fn(),
  });
  return { activateApp, clock, openMainWindow, platform, warn };
}

beforeEach(() => {
  instances().length = 0;
  electronMock.Notification.enforceWindowsTagLimit = false;
  electronMock.Notification.onShow = undefined;
  electronMock.Notification.getHistory.mockReset();
  electronMock.Notification.getHistory.mockResolvedValue([]);
  electronMock.Notification.remove.mockReset();
  electronMock.BrowserWindow.getFocusedWindow.mockReset();
  electronMock.BrowserWindow.getFocusedWindow.mockReturnValue(null);
});

describe("createElectronMessageNotificationsPlatform", () => {
  it("keeps live notifications through callbacks and bounds retained wrappers", async () => {
    const clicked = Promise.withResolvers<void>();
    const onClick = vi.fn(() => clicked.resolve());
    const onReply = vi.fn();
    const { activateApp, openMainWindow, platform } = createPlatform();

    for (let index = 0; index < MAX_RETAINED_MESSAGE_NOTIFICATIONS; index += 1) {
      void platform.show({
        ...input({ body: `body-${index}`, title: `title-${index}` }),
        onClick,
        onReply,
      });
    }
    await posted(MAX_RETAINED_MESSAGE_NOTIFICATIONS);

    const [first, second] = instances();
    expect(instances()).toHaveLength(MAX_RETAINED_MESSAGE_NOTIFICATIONS);
    expect(first?.show).toHaveBeenCalledOnce();
    first?.emit("reply", {}, "sent from the banner");
    expect(onReply).toHaveBeenCalledWith("sent from the banner");

    // Releasing the first wrapper leaves room for one more notification.
    void platform.show({ ...input({ title: "title-extra-1" }), onClick, onReply });
    await posted(MAX_RETAINED_MESSAGE_NOTIFICATIONS + 1);
    expect(second?.close).not.toHaveBeenCalled();

    // The next notification crosses the live-wrapper bound and evicts the
    // oldest wrapper that has not received a terminal event.
    void platform.show({ ...input({ title: "title-extra-2" }), onClick, onReply });
    await posted(MAX_RETAINED_MESSAGE_NOTIFICATIONS + 2);
    expect(second?.close).toHaveBeenCalledOnce();

    const latest = instances().at(-1);
    latest?.emit("click");
    expect(activateApp).toHaveBeenCalledOnce();
    expect(openMainWindow).toHaveBeenCalledOnce();
    await clicked.promise;
    expect(onClick).toHaveBeenCalledOnce();
  });

  it.each(["close", "failed"])("releases a wrapper on %s", async (event) => {
    const { platform } = createPlatform();

    for (let index = 0; index < MAX_RETAINED_MESSAGE_NOTIFICATIONS; index += 1) {
      void platform.show(input());
    }
    await posted(MAX_RETAINED_MESSAGE_NOTIFICATIONS);
    instances()[0]?.emit(event, {}, "refused");
    void platform.show(input());
    await posted(MAX_RETAINED_MESSAGE_NOTIFICATIONS + 1);

    expect(instances()[1]?.close).not.toHaveBeenCalled();
  });

  it("asks the OS before the first banner and shows only once it grants", async () => {
    const { authorize, grant } = deferredAuthorization();
    const { platform } = createPlatform({ authorize });

    const shown = platform.show(input());
    // The banner waits on the OS's answer.
    expect(authorize).toHaveBeenCalledOnce();
    expect(instances()).toHaveLength(0);

    grant(true);
    await posted(1);
    expect(instances()).toHaveLength(1);
    expect(instances()[0]?.show).toHaveBeenCalledOnce();

    instances()[0]?.emit("show");
    await expect(shown).resolves.toBe(true);
  });

  it("shares one in-flight request across concurrent banners and keeps a grant", async () => {
    const { authorize, grant } = deferredAuthorization();
    const { platform } = createPlatform({ authorize });

    void platform.show(input());
    void platform.show(input());
    expect(authorize).toHaveBeenCalledOnce();

    grant(true);
    await posted(2);
    expect(instances()).toHaveLength(2);

    void platform.show(input());
    await posted(3);
    expect(authorize).toHaveBeenCalledOnce();
    expect(instances()).toHaveLength(3);
  });

  it("posts nothing while the OS refuses and asks again for the next banner", async () => {
    const authorize = vi.fn(async () => false);
    const { platform, warn } = createPlatform({ authorize });

    await expect(platform.show(input())).resolves.toBe(false);
    expect(instances()).toHaveLength(0);
    expect(warn).not.toHaveBeenCalled();

    // The switch flipped in System Settings in the meantime.
    authorize.mockResolvedValueOnce(true);
    void platform.show(input());
    await posted(1);
    expect(authorize).toHaveBeenCalledTimes(2);
    expect(instances()).toHaveLength(1);
  });

  it("reports a banner the OS refused after taking the request", async () => {
    const { platform, warn } = createPlatform();

    const shown = platform.show(input());
    await posted(1);
    instances()[0]?.emit("failed", {}, "UNErrorDomain error 1");

    await expect(shown).resolves.toBe(false);
    expect(warn).toHaveBeenCalledWith(expect.stringContaining("UNErrorDomain error 1"));
  });

  it("removes every delivered banner on dismissAll after the click grace window and releases the wrappers", async () => {
    const { clock, platform } = createPlatform();
    void platform.show(input());
    void platform.show(input());
    await posted(2);
    instances()[0]?.emit("show");

    platform.dismissAll();

    // Closing synchronously on focus drops the banner click that activated the
    // app on macOS; unclicked banners close once the grace window elapses.
    expect(instances()[0]?.close).not.toHaveBeenCalled();
    expect(instances()[1]?.close).not.toHaveBeenCalled();

    await clock.advanceTo(clock.now() + DISMISS_ON_FOCUS_DELAY_MS);
    expect(instances()[0]?.close).toHaveBeenCalledOnce();
    expect(instances()[1]?.close).toHaveBeenCalledOnce();
    // Released wrappers no longer count towards the live bound.
    for (let index = 0; index < MAX_RETAINED_MESSAGE_NOTIFICATIONS; index += 1) {
      void platform.show(input());
    }
    await posted(MAX_RETAINED_MESSAGE_NOTIFICATIONS + 2);
    expect(instances()[2]?.close).not.toHaveBeenCalled();
  });

  it("delivers a banner click that arrives right after focus-triggered dismissAll and still closes other stale banners", async () => {
    const clicked = Promise.withResolvers<void>();
    const onClick = vi.fn(() => clicked.resolve());
    const { activateApp, clock, openMainWindow, platform } = createPlatform();
    void platform.show(input({ title: "older" }));
    void platform.show({ ...input({ title: "clicked" }), onClick });
    await posted(2);
    instances()[0]?.emit("show");
    instances()[1]?.emit("show");

    // macOS focuses the window before delivering didReceiveNotificationResponse.
    platform.dismissAll();
    expect(instances()[1]?.close).not.toHaveBeenCalled();

    instances()[1]?.emit("click");
    expect(activateApp).toHaveBeenCalledOnce();
    expect(openMainWindow).toHaveBeenCalledOnce();
    await clicked.promise;
    expect(onClick).toHaveBeenCalledOnce();

    // A banner raised after focus is unaffected when the earlier dismissal fires.
    void platform.show(input({ title: "newer" }));
    await posted(3);
    instances()[2]?.emit("show");

    await clock.advanceTo(clock.now() + DISMISS_ON_FOCUS_DELAY_MS);
    expect(instances()[0]?.close).toHaveBeenCalledOnce();
    expect(instances()[1]?.close).not.toHaveBeenCalled();
    expect(instances()[2]?.close).not.toHaveBeenCalled();
  });

  it("drops a banner still waiting for authorization when the user comes back", async () => {
    const { authorize, grant } = deferredAuthorization();
    const { platform } = createPlatform({ authorize });

    const shown = platform.show(input());
    expect(authorize).toHaveBeenCalledOnce();
    platform.dismissAll();
    grant(true);

    // Once settled, the stale banner can no longer reach Electron.
    await expect(shown).resolves.toBe(false);
    expect(instances()).toHaveLength(0);

    // A banner raised after the dismissal is not stale.
    void platform.show(input());
    await posted(1);
    expect(instances()).toHaveLength(1);
  });

  it("hands the sound to the OS so its sound switch applies", async () => {
    const { platform } = createPlatform();
    void platform.show(input());
    void platform.show({ ...input(), playSound: false });
    await posted(2);

    expect(instances()[0]?.options).toMatchObject({
      silent: false,
      sound: MESSAGE_NOTIFICATION_SOUND,
    });
    expect(instances()[1]?.options).toMatchObject({ silent: true });
  });

  it("reports window focus through the app and unsubscribes cleanly", () => {
    const { platform } = createPlatform();
    const listener = vi.fn();

    const unsubscribe = platform.onAppFocused(listener);
    electronMock.app.emit("browser-window-focus");
    expect(listener).toHaveBeenCalledOnce();

    unsubscribe();
    electronMock.app.emit("browser-window-focus");
    expect(listener).toHaveBeenCalledOnce();
  });

  it("removes a banner the user answered from", async () => {
    const onReply = vi.fn();
    const { platform } = createPlatform();
    void platform.show({ ...input(), onReply });
    await posted(1);

    instances()[0]?.emit("reply", {}, "on it");

    expect(onReply).toHaveBeenCalledWith("on it");
    expect(instances()[0]?.close).toHaveBeenCalledOnce();
  });

  it("settles a banner closed before it showed as not delivered", async () => {
    const { platform } = createPlatform();

    const shown = platform.show(input());
    await posted(1);
    instances()[0]?.close();

    await expect(shown).resolves.toBe(false);
  });

  it("settles a banner Electron could not show as not delivered", async () => {
    const { platform, warn } = createPlatform();
    electronMock.Notification.failNextShow = new Error("no presenter");

    await expect(platform.show(input())).resolves.toBe(false);
    expect(warn).toHaveBeenCalledWith(expect.stringContaining("no presenter"));
  });

  it("passes the target route to openMainWindow on click and logs if opening fails", async () => {
    const warned = Promise.withResolvers<void>();
    const openMainWindow = vi
      .fn<
        (
          route?: string,
          options?: { navigateExisting?: boolean | undefined }
        ) => Promise<void>
      >()
      .mockResolvedValueOnce(undefined)
      .mockRejectedValueOnce(new Error("Main is closing"));
    const { platform, warn } = createPlatform({ openMainWindow });
    warn.mockImplementation(() => warned.resolve());
    const onFirstClick = vi.fn();
    const onSecondClick = vi.fn();

    void platform.show({
      ...input(),
      groupId: "comma:task-requests",
      id: "comma:task-request:trq_1",
      onClick: onFirstClick,
      route: "/inbox/request/trq_1",
    });
    void platform.show({
      ...input(),
      onClick: onSecondClick,
      route: "/",
    });
    await posted(2);

    expect(instances()[0]?.options).toMatchObject({
      groupId: "comma:task-requests",
      id: "comma:task-request:trq_1",
    });

    instances()[0]?.emit("click");
    expect(openMainWindow).toHaveBeenNthCalledWith(
      1,
      "/inbox/request/trq_1",
      undefined
    );
    await Promise.resolve();
    expect(onFirstClick).toHaveBeenCalledOnce();

    instances()[1]?.emit("click");
    await warned.promise;
    expect(onSecondClick).not.toHaveBeenCalled();
    expect(warn).toHaveBeenCalledWith(expect.stringContaining("Main is closing"));
  });

  it("skips restoring Notification Center history before notification authorization is granted", async () => {
    const isAuthorized = vi.fn(async () => false);
    const { platform } = createPlatform({ isAuthorized });

    await platform.restoreDelivered?.(() => ({ route: "/" }));

    expect(isAuthorized).toHaveBeenCalledOnce();
    expect(electronMock.Notification.getHistory).not.toHaveBeenCalled();
  });

  it("omits macOS-only id and groupId tags on Windows so long chat groupIds never hit Electron's 64-char limit", async () => {
    electronMock.Notification.enforceWindowsTagLimit = true;
    const { platform } = createPlatform({ os: "windows" });
    const longChatGroupId =
      "comma:chat:wsp_012345678901234567890123:grp_012345678901234567890123:cnv1_0123456789012345678";
    expect(longChatGroupId.length).toBeGreaterThan(64);

    const shown = platform.show({
      ...input(),
      groupId: longChatGroupId,
      id: "comma:task-request:012345678901234567890123456789012345678901234567890123456789",
    });
    await posted(1);
    instances()[0]?.emit("show");

    await expect(shown).resolves.toBe(true);
    expect(instances()[0]?.options).not.toHaveProperty("groupId");
    expect(instances()[0]?.options).not.toHaveProperty("id");

    await platform.restoreDelivered?.(() => ({ route: "/" }));
    expect(electronMock.Notification.getHistory).not.toHaveBeenCalled();
  });

  it("restores previous-launch banners for clicks and replies, and clears unclicked ones via Notification.remove after the grace window", async () => {
    const opened = Promise.withResolvers<void>();
    const onOpened = vi.fn(() => opened.resolve());
    const onReply = vi.fn();
    const clickedBanner = new electronMock.Notification(
      {
        groupId: "comma:chat:ws_1:grp_1:conv_1",
        id: "old-clicked",
      },
      { track: false }
    );
    const repliedBanner = new electronMock.Notification(
      {
        groupId: "comma:chat:ws_1:grp_1:conv_1",
        id: "old-replied",
      },
      { track: false }
    );
    const staleBanner = new electronMock.Notification(
      {
        groupId: "comma:chat:ws_1:grp_1:conv_1",
        id: "old-stale",
      },
      { track: false }
    );
    const liveDuplicate = new electronMock.Notification(
      {
        id: "live-1",
      },
      { track: false }
    );
    electronMock.Notification.getHistory.mockResolvedValue([
      clickedBanner,
      repliedBanner,
      staleBanner,
      liveDuplicate,
    ]);
    electronMock.BrowserWindow.getFocusedWindow.mockReturnValue({} as never);

    const { activateApp, clock, openMainWindow, platform } = createPlatform({
      isAuthorized: async () => true,
    });
    void platform.show({ ...input(), id: "live-1" });
    await posted(1);

    const onRestoredClick = vi.fn(() => ({
      navigateExisting: false,
      onOpened,
      onReply,
      route: "/",
    }));
    await platform.restoreDelivered?.(onRestoredClick);
    expect(onRestoredClick).toHaveBeenCalledTimes(3);

    // Clicking a restored banner before the grace window elapses opens and runs onOpened.
    clickedBanner.emit("click");
    expect(activateApp).toHaveBeenCalledOnce();
    expect(openMainWindow).toHaveBeenCalledWith("/", { navigateExisting: false });
    await opened.promise;
    expect(onOpened).toHaveBeenCalledOnce();

    // Replying inline to a restored Router banner delivers the reply and removes it.
    repliedBanner.emit("reply", {}, "from restored banner");
    expect(onReply).toHaveBeenCalledWith("from restored banner");
    expect(repliedBanner.close).toHaveBeenCalledOnce();
    expect(electronMock.Notification.remove).toHaveBeenCalledWith("old-replied");

    // The duplicate matching an already-live notification was not re-bound.
    liveDuplicate.emit("click");
    expect(activateApp).toHaveBeenCalledOnce();

    // Once the grace window elapses, unclicked restored banners are closed AND
    // explicitly removed from Notification Center; clicked ones are not touched.
    await clock.advanceTo(clock.now() + DISMISS_ON_FOCUS_DELAY_MS);
    expect(staleBanner.close).toHaveBeenCalledOnce();
    expect(electronMock.Notification.remove).toHaveBeenCalledWith("old-stale");
    expect(clickedBanner.close).not.toHaveBeenCalled();
    expect(electronMock.Notification.remove).not.toHaveBeenCalledWith("old-clicked");
  });
});
