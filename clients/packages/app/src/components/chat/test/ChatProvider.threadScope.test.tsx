import { defaultCommaClientSettings } from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore, resolvedWorkspace } from "@comma/test-utils/scripted-core";
import { afterEach, describe, expect, it } from "vitest";
import {
  createTestCommaAuthValue,
  testProductLease,
} from "../../../test/productInboxProjectionHarness";
import { CommaAuthContext } from "../../auth-context";
import { StaticCommaClientSettingsProvider } from "../../commaClientSettings";
import { ChatProvider, useChatRegistry } from "../ChatProvider";
import { useConversation } from "../conversation/useConversation";

afterEach(cleanup);

function Views() {
  useConversation("wsp_1", "grp_wsp_1", "cnv_router", { routerChat: true });
  useConversation("wsp_1", "grp_wsp_1", "cnv_task");
  return null;
}

describe("the Router chat's thread scope", () => {
  it("follows the reader's setting on the Router chat only, never on a Task", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const auth = createTestCommaAuthValue();
    /** Each view of a conversation the window opened, with the scope it asked for. */
    const opened: { conversation: unknown; scope: unknown }[] = [];
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace" ? resolvedWorkspace("wsp_1") : undefined,
      onSubscribe: (topic) => {
        if (topic.topic === "chatView")
          opened.push({ conversation: topic.conversation, scope: topic.scope });
      },
    });
    const ui = (showThreadRepliesInMain: boolean) =>
      core.wrap(
        <StaticCommaClientSettingsProvider
          settings={{
            ...defaultCommaClientSettings,
            routerThreadsEnabled: true,
            showThreadRepliesInMain,
          }}
        >
          <CommaAuthContext.Provider value={auth}>
            <ChatProvider productLease={testProductLease}>
              <Views />
            </ChatProvider>
          </CommaAuthContext.Provider>
        </StaticCommaClientSettingsProvider>
      );
    const view = render(ui(false));
    await act(async () => undefined);
    expect(opened).toEqual([
      { conversation: "cnv_router", scope: "main" },
      { conversation: "cnv_task", scope: undefined },
    ]);
    // Showing thread replies in the chat opens the Router chat's view again; the Task's stays as it was.
    view.rerender(ui(true));
    await act(async () => undefined);
    expect(opened.slice(2)).toEqual([{ conversation: "cnv_router", scope: "all" }]);
  });

  it("shows every reply in the Router chat while Router threads are off, by default and once turned off", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const auth = createTestCommaAuthValue();
    const opened: { conversation: unknown; scope: unknown }[] = [];
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace" ? resolvedWorkspace("wsp_1") : undefined,
      onSubscribe: (topic) => {
        if (topic.topic === "chatView")
          opened.push({ conversation: topic.conversation, scope: topic.scope });
      },
    });
    const ui = (settings: Partial<typeof defaultCommaClientSettings>) =>
      core.wrap(
        <StaticCommaClientSettingsProvider
          settings={{ ...defaultCommaClientSettings, ...settings }}
        >
          <CommaAuthContext.Provider value={auth}>
            <ChatProvider productLease={testProductLease}>
              <Views />
            </ChatProvider>
          </CommaAuthContext.Provider>
        </StaticCommaClientSettingsProvider>
      );
    // The reader's own setting asks for folded replies, but threads are off (the default).
    const view = render(ui({ showThreadRepliesInMain: false }));
    await act(async () => undefined);
    expect(opened).toEqual([
      { conversation: "cnv_router", scope: "all" },
      { conversation: "cnv_task", scope: undefined },
    ]);
    // Turned on, the Router chat folds; turned off again, it shows every reply.
    view.rerender(ui({ routerThreadsEnabled: true, showThreadRepliesInMain: false }));
    await act(async () => undefined);
    view.rerender(ui({ routerThreadsEnabled: false, showThreadRepliesInMain: false }));
    await act(async () => undefined);
    expect(opened.slice(2)).toEqual([
      { conversation: "cnv_router", scope: "main" },
      { conversation: "cnv_router", scope: "all" },
    ]);
  });

  it("shows a guest every reply in the Router chat: it has no threads to fold them into", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    const auth = { ...createTestCommaAuthValue(), isGuest: true };
    const opened: { conversation: unknown; scope: unknown }[] = [];
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace" ? resolvedWorkspace("wsp_1") : undefined,
      onSubscribe: (topic) => {
        if (topic.topic === "chatView")
          opened.push({ conversation: topic.conversation, scope: topic.scope });
      },
    });
    let registry: ReturnType<typeof useChatRegistry> | undefined;
    function Home() {
      registry = useChatRegistry();
      // Held before it is known as the Router chat, as Home's own view holds it.
      useConversation("wsp_1", "grp_wsp_1", "cnv_home");
      return null;
    }
    render(
      core.wrap(
        <StaticCommaClientSettingsProvider
          settings={{
            ...defaultCommaClientSettings,
            routerThreadsEnabled: true,
            showThreadRepliesInMain: false,
          }}
        >
          <CommaAuthContext.Provider value={auth}>
            <ChatProvider productLease={testProductLease}>
              <Views />
              <Home />
            </ChatProvider>
          </CommaAuthContext.Provider>
        </StaticCommaClientSettingsProvider>
      )
    );
    await act(async () => undefined);
    // Known as the Router chat once Home resolves it.
    await act(async () =>
      registry!.rememberHomeConversationTarget("wsp_1", "grp_wsp_1", "cnv_home")
    );
    expect(opened.some(({ scope }) => scope === "main")).toBe(false);
    expect(opened).toContainEqual({ conversation: "cnv_router", scope: "all" });
    expect(opened).toContainEqual({ conversation: "cnv_home", scope: "all" });
  });
});
