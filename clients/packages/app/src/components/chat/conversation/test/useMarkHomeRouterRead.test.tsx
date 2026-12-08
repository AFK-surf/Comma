import { flush } from "@comma/test-utils/fake-clock";
import { act, renderHook } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, describe, expect, it, vi } from "vitest";
import { useMarkHomeRouterRead } from "../useMarkHomeRouterRead";

describe("useMarkHomeRouterRead", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("marks the initial loaded Home message read when focused, keeps newly arriving unattended messages unread, and acknowledges on interaction or focus", async () => {
    const core = createScriptedCore();
    const hasFocus = vi.spyOn(document, "hasFocus").mockReturnValue(true);

    const view = renderHook(
      ({
        enabled,
        groupId,
        latestAssistantMessageId,
      }: {
        enabled: boolean;
        groupId?: string;
        latestAssistantMessageId?: string;
      }) => useMarkHomeRouterRead({ enabled, groupId, latestAssistantMessageId }),
      {
        initialProps: {
          enabled: true,
          groupId: "grp_1",
          latestAssistantMessageId: "msg_1",
        },
        wrapper: ({ children }) => core.wrap(children),
      }
    );

    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([
      { group: "grp_1", messageId: "msg_1" },
    ]);

    // A new reminder arrives while the window stays open unattended: must stay unread.
    view.rerender({
      enabled: true,
      groupId: "grp_1",
      latestAssistantMessageId: "msg_2",
    });
    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([
      { group: "grp_1", messageId: "msg_1" },
    ]);

    // Interaction while unfocused does not acknowledge.
    hasFocus.mockReturnValue(false);
    act(() => {
      window.dispatchEvent(new Event("pointerdown"));
    });
    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([
      { group: "grp_1", messageId: "msg_1" },
    ]);

    // Focusing the window acknowledges the unread reminder once.
    hasFocus.mockReturnValue(true);
    act(() => {
      window.dispatchEvent(new Event("focus"));
      window.dispatchEvent(new Event("keydown"));
    });
    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([
      { group: "grp_1", messageId: "msg_1" },
      { group: "grp_1", messageId: "msg_2" },
    ]);

    // Leaving Home and returning while focused acknowledges any new reply shown.
    view.rerender({
      enabled: false,
      groupId: "grp_1",
      latestAssistantMessageId: "msg_2",
    });
    view.rerender({
      enabled: true,
      groupId: "grp_1",
      latestAssistantMessageId: "msg_3",
    });
    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([
      { group: "grp_1", messageId: "msg_1" },
      { group: "grp_1", messageId: "msg_2" },
      { group: "grp_1", messageId: "msg_3" },
    ]);
  });

  it("keeps the first message arriving on an empty open Home window unread until the person interacts", async () => {
    const core = createScriptedCore();
    vi.spyOn(document, "hasFocus").mockReturnValue(true);

    const view = renderHook(
      ({
        enabled,
        groupId,
        latestAssistantMessageId,
      }: {
        enabled: boolean;
        groupId?: string | undefined;
        latestAssistantMessageId?: string | undefined;
      }) => useMarkHomeRouterRead({ enabled, groupId, latestAssistantMessageId }),
      {
        initialProps: {
          enabled: true,
          groupId: "grp_empty",
          latestAssistantMessageId: undefined as string | undefined,
        },
        wrapper: ({ children }) => core.wrap(children),
      }
    );

    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([]);

    view.rerender({
      enabled: true,
      groupId: "grp_empty",
      latestAssistantMessageId: "msg_first",
    });
    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([]);

    act(() => {
      window.dispatchEvent(new Event("pointerdown"));
    });
    await flush();
    expect(core.sentTo("notifications.readRouter")).toEqual([
      { group: "grp_empty", messageId: "msg_first" },
    ]);
  });

  it("ignores interactions outside its own surfaceRef so typing in a Task chat does not mark Router read", async () => {
    const core = createScriptedCore();
    vi.spyOn(document, "hasFocus").mockReturnValue(true);

    const routerSurface = document.createElement("div");
    routerSurface.className = "comma-chat-route";
    const taskSurface = document.createElement("div");
    taskSurface.className = "comma-chat-route";
    const taskInput = document.createElement("textarea");
    taskSurface.append(taskInput);
    document.body.append(routerSurface, taskSurface);

    try {
      const surfaceRef = { current: routerSurface };
      const view = renderHook(
        ({ latestAssistantMessageId }: { latestAssistantMessageId?: string }) =>
          useMarkHomeRouterRead({
            enabled: true,
            groupId: "grp_1",
            latestAssistantMessageId,
            surfaceRef,
          }),
        {
          initialProps: { latestAssistantMessageId: "msg_1" },
          wrapper: ({ children }) => core.wrap(children),
        }
      );

      await flush();
      expect(core.sentTo("notifications.readRouter")).toEqual([
        { group: "grp_1", messageId: "msg_1" },
      ]);

      view.rerender({ latestAssistantMessageId: "msg_2" });
      await flush();

      // Typing/clicking inside the background Task chat must NOT mark Router read.
      taskInput.focus();
      act(() => {
        taskInput.dispatchEvent(
          new KeyboardEvent("keydown", { bubbles: true, key: "a" })
        );
        taskInput.dispatchEvent(new Event("pointerdown", { bubbles: true }));
        window.dispatchEvent(new Event("focus"));
      });
      await flush();
      expect(core.sentTo("notifications.readRouter")).toEqual([
        { group: "grp_1", messageId: "msg_1" },
      ]);

      // Interacting inside the Router surface marks it read.
      act(() => {
        routerSurface.dispatchEvent(new Event("pointerdown", { bubbles: true }));
      });
      await flush();
      expect(core.sentTo("notifications.readRouter")).toEqual([
        { group: "grp_1", messageId: "msg_1" },
        { group: "grp_1", messageId: "msg_2" },
      ]);
    } finally {
      routerSurface.remove();
      taskSurface.remove();
    }
  });
});
