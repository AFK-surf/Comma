// Main's part of message notifications: showing the banners the core worded while the person is away and Comma's
// switches allow, their sound and badge, and a banner's click and reply. Which messages get a banner and its words
// are the core's (packages/core/test/chat/notices.test.ts).
import type { ChatTarget } from "@comma/chat-contract";
import type {
  ChatAppendedValue,
  TaskRequestIncoming,
  TaskRequestsValue,
} from "@comma/core/contract";
import { describe, expect, it, vi } from "vitest";

import {
  MessageNotificationsService,
  ROUTER_NOTIFICATION_ROUTE,
  TASK_REQUEST_NOTIFICATION_GROUP_ID,
  createTaskRequestNotificationTracker,
  decodeRestoredNotificationClick,
  encodeMessageNotificationGroupId,
  encodeMessageNotificationThreadId,
  encodeTaskRequestNotificationId,
  routerNotificationRoute,
  type MessageNotificationEmission,
  type MessageNotificationShowInput,
  type RestoredMessageNotification,
  type RestoredMessageNotificationAction,
} from "../modules/message-notifications";

const noop = () => undefined;

const target: ChatTarget = {
  conversationId: "conv_1",
  groupId: "grp_1",
  workspaceId: "ws_1",
};

/** The core's notice for message `messageId`, as the core words one in Home chat. */
function notice(
  overrides: Partial<ChatAppendedValue["notices"][number]> = {}
): ChatAppendedValue["notices"][number] {
  return {
    messageId: "msg_1",
    title: "Comma",
    body: "Router replied.",
    replyPlaceholder: "Reply",
    ...overrides,
  };
}

/** What the core says one conversation gained: a notice per message. */
const arrival = (...ids: string[]) => ({
  target,
  notices: (ids.length ? ids : ["msg_1"]).map((messageId) => notice({ messageId })),
});

function createHarness({
  deliver = true,
  isAppFocused = false,
  isSupported = true,
  notificationSound = true,
  notifyRouterMessages = true,
  replyError,
  requestSound = true,
  routerThreadsEnabled,
  systemNotifications = true,
}: {
  /** Per-banner OS outcome; a single value answers every banner. */
  deliver?: boolean | boolean[] | Promise<boolean>;
  isAppFocused?: boolean;
  isSupported?: boolean;
  notificationSound?: boolean;
  notifyRouterMessages?: boolean;
  replyError?: Error;
  requestSound?: boolean;
  routerThreadsEnabled?: (() => boolean) | undefined;
  systemNotifications?: boolean;
} = {}) {
  const shown: MessageNotificationShowInput[] = [];
  const emitted: MessageNotificationEmission[] = [];
  const outcomes = Array.isArray(deliver) ? [...deliver] : undefined;
  const sendReply = vi.fn(async () => {
    if (replyError) throw replyError;
  });
  const selectWorkspace = vi.fn(async () => undefined);
  const onDeliveryRefused = vi.fn();
  const dismissAll = vi.fn();
  const setBadgeCount = vi.fn();
  let focusApp: () => void = noop;
  let onRestoredClick:
    | ((notification: RestoredMessageNotification) => RestoredMessageNotificationAction)
    | undefined;
  const warn = vi.fn();
  const service = new MessageNotificationsService({
    emitEvent: (payload) => emitted.push(payload),
    log: { warn },
    onDeliveryRefused,
    platform: {
      dismissAll,
      isAppFocused: () => isAppFocused,
      isSupported: () => isSupported,
      onAppFocused: (listener) => {
        focusApp = listener;
        return noop;
      },
      restoreDelivered: async (handler) => {
        onRestoredClick = handler;
      },
      setBadgeCount,
      show: async (input) => {
        shown.push(input);
        return outcomes
          ? (outcomes.shift() ?? false)
          : (deliver as boolean | Promise<boolean>);
      },
    },
    preferences: () => ({
      notificationSound,
      notifyRouterMessages,
      requestSound,
      systemNotifications,
    }),
    ...(routerThreadsEnabled ? { routerThreadsEnabled } : {}),
    selectWorkspace,
    sendReply,
  });
  return {
    dismissAll,
    emitted,
    focusApp: () => focusApp(),
    onDeliveryRefused,
    onRestoredClick: () => onRestoredClick!,
    selectWorkspace,
    sendReply,
    service,
    setBadgeCount,
    shown,
    warn,
  };
}

describe("MessageNotificationsService", () => {
  it("shows each notice as the core worded it, with the sound on the first", async () => {
    const { emitted, service, setBadgeCount, shown } = createHarness();

    await service.show({
      target,
      notices: [
        notice({ messageId: "msg_1", title: "Plan the offsite", body: "First." }),
        notice({
          messageId: "msg_2",
          title: "Plan the offsite",
          replyPlaceholder: "回复",
        }),
      ],
    });

    expect(shown).toMatchObject([
      {
        title: "Plan the offsite",
        body: "First.",
        replyPlaceholder: "Reply",
        playSound: true,
      },
      {
        title: "Plan the offsite",
        body: "Router replied.",
        replyPlaceholder: "回复",
        playSound: false,
      },
    ]);
    expect(setBadgeCount).toHaveBeenLastCalledWith(2);
    expect(emitted).toEqual([]);
  });

  it.each([
    ["the window holds focus", { isAppFocused: true }],
    ["Router notifications are disabled", { notifyRouterMessages: false }],
    ["the platform cannot notify", { isSupported: false }],
    // The master switch beats the Router-specific choice.
    ["system notifications are switched off", { systemNotifications: false }],
  ])("raises nothing while %s", async (_label, options) => {
    const { emitted, onDeliveryRefused, service, setBadgeCount, shown } =
      createHarness(options);

    await service.show(arrival());

    expect(shown).toEqual([]);
    expect(emitted).toEqual([]);
    expect(setBadgeCount).not.toHaveBeenCalled();
    // Comma's own gates are not an OS refusal: nothing to re-read.
    expect(onDeliveryRefused).not.toHaveBeenCalled();
  });

  it("re-reads the OS switch when the banner is refused", async () => {
    const { onDeliveryRefused, service, shown } = createHarness({
      deliver: false,
    });

    await service.show(arrival());

    expect(shown).toHaveLength(1);
    expect(onDeliveryRefused).toHaveBeenCalledOnce();
  });

  it("passes the sound to the next banner when the first is refused", async () => {
    const { onDeliveryRefused, service, shown } = createHarness({
      deliver: [false, true, true],
    });

    await service.show(arrival("msg_1", "msg_2", "msg_3"));

    expect(shown.map((input) => input.playSound)).toEqual([true, true, false]);
    expect(onDeliveryRefused).not.toHaveBeenCalled();
  });

  it("dismisses every delivered banner once the user is back in Comma", async () => {
    const { dismissAll, focusApp, service } = createHarness();
    await service.show(arrival());
    expect(dismissAll).not.toHaveBeenCalled();

    focusApp();

    expect(dismissAll).toHaveBeenCalledOnce();
  });

  it("cancels the rest of an arrival when Comma gains focus during delivery", async () => {
    const delivery = Promise.withResolvers<boolean>();
    const { focusApp, service, setBadgeCount, shown } = createHarness({
      deliver: delivery.promise,
    });

    const pending = service.show(arrival("msg_1", "msg_2"));
    expect(shown).toHaveLength(1);
    focusApp();
    delivery.resolve(true);
    await pending;

    expect(shown).toHaveLength(1);
    // Only the focus's clear: the cancelled delivery is not counted.
    expect(setBadgeCount.mock.calls).toEqual([[0]]);
  });

  it("badges the app icon with Router messages delivered while away", async () => {
    const { focusApp, service, setBadgeCount } = createHarness({
      deliver: [true, false, true],
    });

    await service.show(arrival("msg_1", "msg_2"));
    await service.show(arrival("msg_3"));

    // A refused banner never reached the user, so it is not counted.
    expect(setBadgeCount.mock.calls).toEqual([[1], [2]]);

    focusApp();
    expect(setBadgeCount).toHaveBeenLastCalledWith(0);
  });

  it("leaves the badge alone when nothing reached the user", async () => {
    const { service, setBadgeCount } = createHarness({ deliver: false });

    await service.show(arrival());
    expect(setBadgeCount).not.toHaveBeenCalled();
  });

  it("clears a badge a previous run left on the first return to Comma, once", () => {
    const { focusApp, setBadgeCount } = createHarness();

    focusApp();
    focusApp();

    expect(setBadgeCount.mock.calls).toEqual([[0]]);
  });

  it("leaves the banner silent when Comma's sound preference is off", async () => {
    const { service, shown } = createHarness({ notificationSound: false });

    await service.show(arrival());

    expect(shown[0]).toMatchObject({ playSound: false });
  });

  it("emits a click event carrying the conversation target", async () => {
    const { emitted, service, shown } = createHarness();
    await service.show(arrival());

    shown[0]?.onClick();

    expect(emitted).toContainEqual({ target, type: "clicked" });
  });

  it("routes an inline reply into the conversation", async () => {
    const { sendReply, service, shown } = createHarness();
    await service.show(arrival());

    shown[0]?.onReply?.("On it");

    expect(sendReply).toHaveBeenCalledWith(target, "On it");
  });

  it("logs a reply that fails to send", async () => {
    const { service, shown, warn } = createHarness({
      replyError: new Error("offline"),
    });
    await service.show(arrival());

    const warned = Promise.withResolvers<void>();
    warn.mockImplementation(() => warned.resolve());
    shown[0]?.onReply?.("On it");
    await warned.promise;
    expect(warn).toHaveBeenCalledOnce();
  });

  it("shows system notifications for incoming task requests even when Router message notifications are off", async () => {
    const { emitted, service, setBadgeCount, shown } = createHarness({
      notifyRouterMessages: false,
    });

    await service.showTaskRequests([
      {
        body: "Please check staging logs.",
        requestId: "trq_1",
        title: "New request from Alex",
      },
      {
        body: "Follow up on release.",
        requestId: "trq_2",
        title: "New request from Sam",
      },
    ]);

    expect(shown).toMatchObject([
      {
        body: "Please check staging logs.",
        playSound: true,
        sound: "request.wav",
        title: "New request from Alex",
      },
      {
        body: "Follow up on release.",
        playSound: false,
        sound: "request.wav",
        title: "New request from Sam",
      },
    ]);
    expect(shown[0]?.onReply).toBeUndefined();
    expect(setBadgeCount).toHaveBeenLastCalledWith(2);

    shown[0]?.onClick();
    expect(emitted).toEqual([{ requestId: "trq_1", type: "task-request-clicked" }]);
  });

  it.each([
    ["the window holds focus", { isAppFocused: true }],
    ["the platform cannot notify", { isSupported: false }],
    ["system notifications are switched off", { systemNotifications: false }],
  ])("raises no task request banner while %s", async (_label, options) => {
    const { onDeliveryRefused, service, setBadgeCount, shown } = createHarness(options);

    await service.showTaskRequests([
      { body: "Please review.", requestId: "trq_1", title: "New request from Alex" },
    ]);

    expect(shown).toEqual([]);
    expect(setBadgeCount).not.toHaveBeenCalled();
    expect(onDeliveryRefused).not.toHaveBeenCalled();
  });

  it("mutes task request banners when requestSound is off", async () => {
    const { service, shown } = createHarness({ requestSound: false });

    await service.showTaskRequests([
      { body: "Please review.", requestId: "trq_1", title: "New request from Alex" },
    ]);

    expect(shown[0]).toMatchObject({
      groupId: TASK_REQUEST_NOTIFICATION_GROUP_ID,
      id: encodeTaskRequestNotificationId("trq_1"),
      playSound: false,
      route: "/inbox/request/trq_1",
      sound: "request.wav",
    });
  });

  it("selects the target workspace in Main when a Router banner is clicked", async () => {
    const { emitted, selectWorkspace, service, shown } = createHarness();
    await service.show(arrival());

    expect(shown[0]).toMatchObject({
      groupId: encodeMessageNotificationGroupId(target),
      route: ROUTER_NOTIFICATION_ROUTE,
    });

    shown[0]?.onClick();
    expect(selectWorkspace).toHaveBeenCalledWith("ws_1");
    expect(emitted).toEqual([{ target, type: "clicked" }]);
  });

  it("routes restored previous-launch banners to their workspace, task request, or Home fallback", () => {
    const { emitted, onRestoredClick, selectWorkspace, sendReply } = createHarness();
    const handle = onRestoredClick();

    const chatAction = handle({
      groupId: encodeMessageNotificationGroupId(target),
      id: "random-uuid",
    });
    expect(chatAction.route).toBe(ROUTER_NOTIFICATION_ROUTE);
    expect(chatAction.navigateExisting).toBeUndefined();
    chatAction.onOpened?.();
    expect(selectWorkspace).toHaveBeenCalledWith("ws_1");
    expect(emitted).toEqual([{ target, type: "clicked" }]);
    chatAction.onReply?.("restored reply");
    expect(sendReply).toHaveBeenCalledWith(target, "restored reply");

    const requestAction = handle({
      groupId: TASK_REQUEST_NOTIFICATION_GROUP_ID,
      id: encodeTaskRequestNotificationId("trq/99:1"),
    });
    expect(requestAction.route).toBe("/inbox/request/trq%2F99%3A1");
    requestAction.onOpened?.();
    expect(emitted).toEqual([
      { target, type: "clicked" },
      { requestId: "trq/99:1", type: "task-request-clicked" },
    ]);

    const legacyAction = handle({ groupId: "", id: "legacy-uuid" });
    expect(legacyAction).toEqual({
      navigateExisting: true,
      route: ROUTER_NOTIFICATION_ROUTE,
    });
  });

  it("round-trips encoded notification routing metadata with special characters and ignores malformed ids", () => {
    const specialTarget: ChatTarget = {
      conversationId: "conv:1/a",
      groupId: "grp:2",
      workspaceId: "ws:3",
    };
    expect(
      decodeRestoredNotificationClick({
        groupId: encodeMessageNotificationGroupId(specialTarget),
        id: "other",
      })
    ).toEqual({ target: specialTarget, type: "clicked" });

    expect(
      decodeRestoredNotificationClick({
        groupId: "comma:chat:bad%ZZ:grp:conv",
        id: "comma:task-request:%ZZ",
      })
    ).toBeUndefined();
  });

  it("routes thread notices with encoded thread id, thread route, click metadata, and inline thread reply", async () => {
    const { emitted, selectWorkspace, sendReply, service, shown } = createHarness({
      routerThreadsEnabled: () => true,
    });
    await service.show({
      target,
      notices: [
        notice({
          messageId: "msg_reply_1",
          threadRootMessageId: "msg_root_1",
          body: "Thread reply.",
        }),
        notice({
          messageId: "msg_main_1",
          body: "Main reply.",
        }),
      ],
    });

    expect(shown[0]).toMatchObject({
      body: "Thread reply.",
      groupId: encodeMessageNotificationGroupId(target),
      id: encodeMessageNotificationThreadId("msg_root_1", "msg_reply_1"),
      route: "/?thread=msg_root_1&workspace=ws_1&message=msg_reply_1",
    });
    expect(shown[1]).toMatchObject({
      body: "Main reply.",
      groupId: encodeMessageNotificationGroupId(target),
      route: ROUTER_NOTIFICATION_ROUTE,
    });
    expect("id" in shown[1]!).toBe(false);

    shown[0]?.onClick();
    expect(selectWorkspace).toHaveBeenCalledWith("ws_1");
    expect(emitted).toEqual([
      {
        target: {
          ...target,
          messageId: "msg_reply_1",
          threadRootMessageId: "msg_root_1",
        },
        type: "clicked",
      },
    ]);

    shown[0]?.onReply?.("Reply in thread");
    expect(sendReply).toHaveBeenCalledWith(target, "Reply in thread", "msg_root_1");

    shown[1]?.onReply?.("Reply in main");
    expect(sendReply).toHaveBeenCalledWith(target, "Reply in main");
  });

  it("suppresses thread notification routing, ids, inline reply targets, and restored thread targets while routerThreadsEnabled is false", async () => {
    let threadsEnabled = false;
    const { emitted, onRestoredClick, selectWorkspace, sendReply, service, shown } =
      createHarness({
        routerThreadsEnabled: () => threadsEnabled,
      });

    // Default (omitted routerThreadsEnabled) also suppresses thread routing.
    const defaultHarness = createHarness();
    await defaultHarness.service.show({
      target,
      notices: [
        notice({
          messageId: "msg_default_reply",
          threadRootMessageId: "msg_default_root",
          body: "Default off.",
        }),
      ],
    });
    expect(defaultHarness.shown[0]).toMatchObject({
      body: "Default off.",
      groupId: encodeMessageNotificationGroupId(target),
      route: ROUTER_NOTIFICATION_ROUTE,
    });
    expect("id" in defaultHarness.shown[0]!).toBe(false);
    defaultHarness.shown[0]?.onClick();
    expect(defaultHarness.emitted).toEqual([{ target, type: "clicked" }]);
    defaultHarness.shown[0]?.onReply?.("Default flat reply");
    expect(defaultHarness.sendReply).toHaveBeenCalledWith(target, "Default flat reply");

    // Explicit false suppresses thread id, ?thread= route, click thread target, and inline replyToMessageId.
    await service.show({
      target,
      notices: [
        notice({
          messageId: "msg_reply_off",
          threadRootMessageId: "msg_root_off",
          body: "Thread reply while off.",
        }),
      ],
    });
    expect(shown[0]).toMatchObject({
      body: "Thread reply while off.",
      groupId: encodeMessageNotificationGroupId(target),
      route: ROUTER_NOTIFICATION_ROUTE,
    });
    expect("id" in shown[0]!).toBe(false);
    shown[0]?.onClick();
    expect(selectWorkspace).toHaveBeenCalledWith("ws_1");
    expect(emitted).toEqual([{ target, type: "clicked" }]);
    shown[0]?.onReply?.("Flat reply");
    expect(sendReply).toHaveBeenCalledWith(target, "Flat reply");

    // Restored previous-launch thread notification also falls back to flat Home routing when disabled.
    const handle = onRestoredClick();
    const restoredOff = handle({
      groupId: encodeMessageNotificationGroupId(target),
      id: encodeMessageNotificationThreadId("root_off", "msg_off"),
    });
    expect(restoredOff.route).toBe(ROUTER_NOTIFICATION_ROUTE);
    restoredOff.onOpened?.();
    expect(emitted[1]).toEqual({ target, type: "clicked" });
    restoredOff.onReply?.("Restored flat reply");
    expect(sendReply).toHaveBeenLastCalledWith(target, "Restored flat reply");

    // Enabling routerThreadsEnabled turns thread routing, id, inline reply, and restore back on.
    threadsEnabled = true;
    await service.show({
      target,
      notices: [
        notice({
          messageId: "msg_reply_on",
          threadRootMessageId: "msg_root_on",
          body: "Thread reply while on.",
        }),
      ],
    });
    expect(shown[1]).toMatchObject({
      body: "Thread reply while on.",
      groupId: encodeMessageNotificationGroupId(target),
      id: encodeMessageNotificationThreadId("msg_root_on", "msg_reply_on"),
      route: "/?thread=msg_root_on&workspace=ws_1&message=msg_reply_on",
    });
    shown[1]?.onClick();
    expect(emitted[2]).toEqual({
      target: {
        ...target,
        messageId: "msg_reply_on",
        threadRootMessageId: "msg_root_on",
      },
      type: "clicked",
    });
    shown[1]?.onReply?.("Thread reply");
    expect(sendReply).toHaveBeenLastCalledWith(target, "Thread reply", "msg_root_on");

    const restoredOn = handle({
      groupId: encodeMessageNotificationGroupId(target),
      id: encodeMessageNotificationThreadId("root_on", "msg_on"),
    });
    expect(restoredOn.route).toBe("/?thread=root_on&workspace=ws_1&message=msg_on");
    restoredOn.onOpened?.();
    expect(emitted[3]).toEqual({
      target: {
        ...target,
        messageId: "msg_on",
        threadRootMessageId: "root_on",
      },
      type: "clicked",
    });
    restoredOn.onReply?.("Restored thread reply");
    expect(sendReply).toHaveBeenLastCalledWith(
      target,
      "Restored thread reply",
      "root_on"
    );
  });

  it("restores previous-launch thread notifications with thread route, click target, and thread reply", () => {
    const { emitted, onRestoredClick, selectWorkspace, sendReply } = createHarness({
      routerThreadsEnabled: () => true,
    });
    const handle = onRestoredClick();

    const threadAction = handle({
      groupId: encodeMessageNotificationGroupId(target),
      id: encodeMessageNotificationThreadId("root:1/a", "msg:2/b"),
    });
    expect(threadAction.route).toBe(
      "/?thread=root%3A1%2Fa&workspace=ws_1&message=msg%3A2%2Fb"
    );
    threadAction.onOpened?.();
    expect(selectWorkspace).toHaveBeenCalledWith("ws_1");
    expect(emitted).toEqual([
      {
        target: {
          ...target,
          messageId: "msg:2/b",
          threadRootMessageId: "root:1/a",
        },
        type: "clicked",
      },
    ]);
    threadAction.onReply?.("restored thread reply");
    expect(sendReply).toHaveBeenCalledWith(target, "restored thread reply", "root:1/a");

    // Malformed or legacy thread id falls back cleanly to base conversation target.
    expect(
      decodeRestoredNotificationClick({
        groupId: encodeMessageNotificationGroupId(target),
        id: "comma:chat-thread:only-one-part",
      })
    ).toEqual({ target, type: "clicked" });
    expect(
      decodeRestoredNotificationClick({
        groupId: encodeMessageNotificationGroupId(target),
        id: "comma:chat-thread:%ZZ:msg_1",
      })
    ).toEqual({ target, type: "clicked" });
    expect(
      decodeRestoredNotificationClick({
        groupId: encodeMessageNotificationGroupId(target),
        id: "comma:chat-thread::msg_1",
      })
    ).toEqual({ target, type: "clicked" });
  });

  it("builds router notification routes with optional message deduplication", () => {
    expect(routerNotificationRoute({ workspaceId: "ws_1" })).toBe(
      ROUTER_NOTIFICATION_ROUTE
    );
    expect(
      routerNotificationRoute({
        workspaceId: "ws_1",
        threadRootMessageId: "root_1",
      })
    ).toBe("/?thread=root_1&workspace=ws_1");
    expect(
      routerNotificationRoute({
        workspaceId: "ws_1",
        threadRootMessageId: "root_1",
        messageId: "root_1",
      })
    ).toBe("/?thread=root_1&workspace=ws_1");
    expect(
      routerNotificationRoute({
        workspaceId: "ws_1",
        threadRootMessageId: "root_1",
        messageId: "msg_2",
      })
    ).toBe("/?thread=root_1&workspace=ws_1&message=msg_2");
  });
});

function taskRequest(
  id: string,
  overrides: Partial<TaskRequestIncoming> = {}
): TaskRequestIncoming {
  return {
    content: "Please review the staging deploy.",
    created_at: 1,
    decline_reason: null,
    expires_at: null,
    id,
    sender: {
      avatar_id: null,
      email: "alex@example.com",
      id: "usr_1",
      name: "Alex",
    },
    status: "pending",
    task: null,
    title: "Staging deploy",
    ...overrides,
  };
}

function taskRequestsSnapshot(
  workspace: string | null,
  incoming: TaskRequestIncoming[] | null
): TaskRequestsValue {
  return {
    error: false,
    grants: null,
    incoming,
    links: null,
    own: null,
    people: null,
    received: null,
    sent: null,
    targets: null,
    workspace,
  };
}

describe("createTaskRequestNotificationTracker", () => {
  it("ignores already-waiting requests on first read and reports newly arrived ones", () => {
    const track = createTaskRequestNotificationTracker(() => "en");

    expect(track(taskRequestsSnapshot("ws_1", [taskRequest("trq_1")]))).toEqual([]);
    expect(
      track(
        taskRequestsSnapshot("ws_1", [
          taskRequest("trq_2", { content: "x".repeat(200) }),
          taskRequest("trq_1"),
        ])
      )
    ).toEqual([
      {
        body: `${"x".repeat(160)}…`,
        requestId: "trq_2",
        title: "New request from Alex",
      },
    ]);
  });

  it("resets without notifying when switching workspaces", () => {
    const track = createTaskRequestNotificationTracker(() => "zh-CN");

    expect(track(taskRequestsSnapshot("ws_1", [taskRequest("trq_1")]))).toEqual([]);
    expect(track(taskRequestsSnapshot("ws_2", [taskRequest("trq_9")]))).toEqual([]);
    expect(
      track(
        taskRequestsSnapshot("ws_2", [
          taskRequest("trq_10", { sender: null }),
          taskRequest("trq_9"),
        ])
      )
    ).toEqual([
      {
        body: "Please review the staging deploy.",
        requestId: "trq_10",
        title: "未知用户 发来新请求",
      },
    ]);
  });
});
