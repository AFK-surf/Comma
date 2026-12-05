import { idleConversationChannelState } from "@comma/core/chat";
import userEvent from "@testing-library/user-event";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { fireEvent, render as renderUi, screen } from "@comma/test-utils/render";
import {
  StrictMode,
  useLayoutEffect,
  useState,
  type ReactElement,
  type ReactNode,
} from "react";
import { testProductLease } from "../../../test/productInboxProjectionHarness";
import { HomeRoute } from "../../RouteScreens";
import { ChatSidebarProvider } from "../../chat-sidebar/ChatSidebarContext";
import {
  CommaCenterStatusOwner,
  CommaCenterStatusProvider,
} from "../../sidebar/CommaCenterStatusContext";
import {
  ChatConsumerBoundary,
  ChatProvider,
  ChatSessionProvider,
  StaleChatSessionError,
  type ChatContextValue,
  useChatRegistry,
} from "../ChatProvider";
import { CoreConversationChannel } from "../channel/CoreConversationChannel";
import {
  useConversationDraftSelections,
  useStageDraftSelection,
} from "../composer/draftSelections";
import { Toaster, toast } from "@comma/ui/components/toast";
import { ConversationView } from "../conversation/ConversationView";
import { useConversation } from "../conversation/useConversation";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const workspaceChat = vi.hoisted(() => ({
  resolve: vi.fn(),
  state: { status: "loading" } as
    | { status: "loading" }
    | {
        status: "ready";
        workspaceId: string;
        conversation: {
          group_id: string;
          id: string;
          kind: "user_chat";
          messages: never[];
          status: string;
          title: string;
        };
      },
}));

vi.mock("../../AuthGate", () => ({
  useCommaAuth: () => ({ userEmail: "person@example.com" }),
}));

vi.mock("../useWorkspaceChat", () => ({
  resolveWorkspaceChat: (...args: unknown[]) => workspaceChat.resolve(...args),
  useWorkspaceChat: () => ({ state: workspaceChat.state }),
}));

vi.mock("../../home/HomeTasksRail", () => ({
  HomeTasksRail: () => <div data-testid="home-tasks-section" />,
  HomeTasksRailLoading: () => <div data-testid="home-tasks-section" />,
}));

vi.mock("../useWorkspaceSkills", () => ({
  useWorkspaceSkills: () => [],
}));

/** The window's views of conversations (`chatView`) it subscribed to and let go. */
let views: { subscribed: number; unsubscribed: number } = {
  subscribed: 0,
  unsubscribed: 0,
};
/** The core the window's chat talks to: it shows nothing, unless a test scripts its chat. */
let core = scriptedChat(undefined, false);

function Core({ children }: { children: ReactNode }) {
  return core.wrap(children);
}

function render(ui: ReactElement) {
  return renderUi(ui, { wrapper: Core });
}

function RevisitedSidebarConversation() {
  const conversation = useConversation("wsp_seed", "grp_seed", "cnv_seed");
  return (
    <ConversationView
      actions={conversation}
      conversationId="cnv_seed"
      draftSource={conversation.draftSource}
      groupId="grp_seed"
      live
      skills={[]}
      state={conversation.state}
      surfaceActive
      variant="rail"
      workspaceId="wsp_seed"
    />
  );
}

describe("ChatProvider session ownership", () => {
  beforeEach(() => {
    core = scriptedChat(undefined, false);
    installNativeBridgeMock({ platform: "web" });
    workspaceChat.resolve.mockReset();
    workspaceChat.state = { status: "loading" };
  });

  afterEach(() => {
    toast.dismissAll();
    vi.restoreAllMocks();
  });

  it("fails a delayed startup attempt closed after provider teardown", async () => {
    const resolution = deferred<ReadyResolution>();
    workspaceChat.resolve.mockReturnValue(resolution.promise);
    const sessionA = new AbortController();
    const start = vi.spyOn(CoreConversationChannel.prototype, "start");
    const send = vi.spyOn(CoreConversationChannel.prototype, "send");
    const rendered = render(
      <ChatProvider productLease={testProductLease} sessionSignal={sessionA.signal}>
        <ChatSidebarProvider>
          <HomeRoute />
        </ChatSidebarProvider>
      </ChatProvider>
    );

    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    await user.type(screen.getByRole("textbox", { name: "AI prompt" }), "A");
    await user.click(screen.getByRole("button", { name: "Send" }));
    expect(workspaceChat.resolve).toHaveBeenCalledOnce();

    rendered.unmount();
    resolution.resolve(readyResolution());
    await flush();

    expect(start).not.toHaveBeenCalled();
    expect(send).not.toHaveBeenCalled();
    expect(views.subscribed).toBe(0);
    expect(core.sentTo("chatView.send")).toEqual([]);
  });

  it("revokes an attempt before a pending step can continue", async () => {
    const pendingStep = deferred<string>();
    const contexts: ChatContextValue[] = [];
    render(
      <ChatProvider productLease={testProductLease}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const attempt = contexts.at(-1)!.beginAttempt();
    let attemptSignal!: AbortSignal;
    const result = attempt.run((signal) => {
      attemptSignal = signal;
      return pendingStep.promise;
    });

    attempt.release();
    pendingStep.resolve("late");

    await expect(result).rejects.toBeInstanceOf(StaleChatSessionError);
    expect(attemptSignal.aborted).toBe(true);
  });

  it("revokes old registry capabilities without letting an old release touch B", async () => {
    const sessionA = new AbortController();
    const sessionB = new AbortController();
    const contexts: ChatContextValue[] = [];
    const rendered = render(
      <ChatProvider productLease={testProductLease} sessionSignal={sessionA.signal}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const contextA = contexts.at(-1)!;
    const leaseA = contextA.retain("wsp_same", "grp_test", "cnv_same");

    sessionA.abort();
    rendered.rerender(
      <ChatProvider productLease={testProductLease} sessionSignal={sessionB.signal}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const contextB = contexts.at(-1)!;
    const leaseB = contextB.retain("wsp_same", "grp_test", "cnv_same");
    const stopB = vi.spyOn(leaseB.channel, "stop");

    expect(() => contextA.retain("wsp_same", "grp_test", "cnv_same")).toThrow(
      StaleChatSessionError
    );

    leaseA.release();
    await flush();
    expect(stopB).not.toHaveBeenCalled();

    leaseB.release();
    await flush();
    expect(stopB).toHaveBeenCalledOnce();
  });

  it("shows in a conversation's composer what another part of the window staged for it, and starts another login with none", () => {
    const rendered = render(stagingTree(testProductLease));
    expect(screen.getByLabelText("staged")).toHaveTextContent("none");

    fireEvent.click(screen.getByRole("button", { name: "Stage" }));
    expect(screen.getByLabelText("staged")).toHaveTextContent("Explain this control");

    rendered.rerender(
      stagingTree({
        ...testProductLease,
        sessionId: "22222222-2222-4222-8222-222222222222",
      })
    );
    expect(screen.getByLabelText("staged")).toHaveTextContent("none");
  });

  it("keeps Home target retirement identity-safe and scoped to its session", () => {
    const sessionA = new AbortController();
    const contexts: ChatContextValue[] = [];
    const rendered = render(
      <ChatProvider productLease={testProductLease} sessionSignal={sessionA.signal}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const contextA = contexts.at(-1)!;
    const onTargetChange = vi.fn();
    const unsubscribe = contextA.subscribeHomeConversationTarget(onTargetChange);
    contextA.rememberHomeConversationTarget("wsp_a", "grp_test", "cnv_a");
    expect(contextA.getHomeConversationTarget()).toEqual({
      conversationId: "cnv_a",
      groupId: "grp_test",
      workspaceId: "wsp_a",
    });
    expect(onTargetChange).toHaveBeenCalledOnce();

    contextA.rememberHomeConversationTarget("wsp_a", "grp_test", "cnv_a");
    expect(onTargetChange).toHaveBeenCalledOnce();

    contextA.retireHomeConversationTarget("grp_other", "cnv_other");
    expect(contextA.getHomeConversationTarget()).toEqual({
      conversationId: "cnv_a",
      groupId: "grp_test",
      workspaceId: "wsp_a",
    });
    expect(onTargetChange).toHaveBeenCalledOnce();

    contextA.retireHomeConversationTarget("grp_test", "cnv_a");
    expect(contextA.getHomeConversationTarget()).toBeUndefined();
    expect(onTargetChange).toHaveBeenCalledTimes(2);

    contextA.rememberHomeConversationTarget("wsp_b", "grp_test", "cnv_b");
    contextA.retireHomeConversationTarget("grp_test", "cnv_a");
    expect(contextA.getHomeConversationTarget()).toEqual({
      conversationId: "cnv_b",
      groupId: "grp_test",
      workspaceId: "wsp_b",
    });
    expect(onTargetChange).toHaveBeenCalledTimes(3);

    sessionA.abort();
    expect(onTargetChange).toHaveBeenCalledTimes(4);
    unsubscribe();
    // A real re-login always issues a new sessionId; the revoked session's
    // target must not leak into it. (A same-sessionId remount — a credential
    // generation bump — deliberately keeps the target; see the carry test.)
    rendered.rerender(
      <ChatProvider
        productLease={{
          ...testProductLease,
          sessionId: `${testProductLease.sessionId}-relogin`,
        }}
      >
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );

    expect(contextA.getHomeConversationTarget()).toBeUndefined();
    expect(contexts.at(-1)!.getHomeConversationTarget()).toBeUndefined();
  });

  it("opens prepared canonical content synchronously and isolates it from another login", () => {
    const contexts: ChatContextValue[] = [];
    const view = render(
      <ChatProvider productLease={testProductLease}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const registry = contexts.at(-1)!;
    // What the core read ahead (chat.prepare): the conversation and its last messages as the transcript shows them.
    registry.rememberConversationSnapshot({
      conversation: {
        group_id: "grp_test",
        id: "cnv_prepared",
        kind: "agent_task",
        status: "active",
        title: "Prepared Task",
        updated_at: 2,
        messages: [],
      },
      messages: [
        {
          messageId: "msg_prepared",
          role: "assistant",
          text: "Ready before navigation",
          attachments: [],
          refs: [],
          delivery: "sent",
          source: "server",
        },
      ],
    });
    const lease = registry.retain("wsp_test", "grp_test", "cnv_prepared");
    expect(lease.channel.getSnapshot().serverMessages[0]?.text).toBe(
      "Ready before navigation"
    );
    lease.release();
    view.rerender(
      <ChatProvider productLease={{ ...testProductLease, sessionId: "another-login" }}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    expect(
      contexts.at(-1)!.getRetainedSnapshot("grp_test", "cnv_prepared")
    ).toBeUndefined();
  });

  it("retains only the lightweight canonical Home conversation summary", () => {
    const contexts: ChatContextValue[] = [];
    render(
      <ChatProvider productLease={testProductLease}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const registry = contexts.at(-1)!;
    const onTargetChange = vi.fn();
    registry.subscribeHomeConversationTarget(onTargetChange);
    const conversation = {
      created_at: 1_000,
      freshness: { refreshed_at: 1_500, state: "fresh" as const },
      group_id: "grp_test",
      id: "cnv_a",
      kind: "user_chat" as const,
      messages: [],
      status: "active",
      title: "Workspace Chat",
      updated_at: 2_000,
    };

    registry.rememberHomeConversationTarget("wsp_a", "grp_test", "cnv_a", conversation);

    expect(registry.getHomeConversationTarget()).toEqual({
      conversationId: "cnv_a",
      groupId: "grp_test",
      summary: {
        created_at: 1_000,
        freshness: { refreshed_at: 1_500, state: "fresh" },
        group_id: "grp_test",
        id: "cnv_a",
        kind: "user_chat",
        status: "active",
        title: "Workspace Chat",
        updated_at: 2_000,
      },
      workspaceId: "wsp_a",
    });
    expect(registry.getHomeConversationTarget()?.summary).not.toHaveProperty(
      "messages"
    );
    expect(onTargetChange).toHaveBeenCalledOnce();

    registry.rememberHomeConversationTarget("wsp_a", "grp_test", "cnv_a", conversation);
    expect(onTargetChange).toHaveBeenCalledOnce();

    registry.rememberHomeConversationTarget("wsp_a", "grp_test", "cnv_a", {
      ...conversation,
      title: "Renamed Workspace Chat",
    });
    expect(registry.getHomeConversationTarget()?.summary?.title).toBe(
      "Renamed Workspace Chat"
    );
    expect(onTargetChange).toHaveBeenCalledTimes(2);
  });

  it("carries the Home target across a same-session generation remount only", () => {
    const contexts: ChatContextValue[] = [];
    const rendered = render(
      <ChatProvider productLease={testProductLease}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const contextA = contexts.at(-1)!;
    contextA.rememberHomeConversationTarget("wsp_a", "grp_test", "cnv_a");

    // A credential reconcile (renderer 401/409 recovery, token refresh) bumps
    // only the generation: the remounted registry keeps the Home target so the
    // route-independent Comma assistant status owner never drops its lease.
    rendered.rerender(
      <ChatProvider
        productLease={{
          ...testProductLease,
          generation: testProductLease.generation + 1,
        }}
      >
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const contextB = contexts.at(-1)!;
    expect(contextB).not.toBe(contextA);
    expect(contextB.getHomeConversationTarget()).toEqual({
      conversationId: "cnv_a",
      groupId: "grp_test",
      workspaceId: "wsp_a",
    });

    // Retiring under the current session also drops the carry for later
    // remounts.
    contextB.retireHomeConversationTarget("grp_test", "cnv_a");
    rendered.rerender(
      <ChatProvider
        productLease={{
          ...testProductLease,
          generation: testProductLease.generation + 2,
        }}
      >
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    expect(contexts.at(-1)!.getHomeConversationTarget()).toBeUndefined();

    // A different signed-in session (new sessionId) never inherits the target.
    contexts.at(-1)!.rememberHomeConversationTarget("wsp_a", "grp_test", "cnv_a");
    rendered.rerender(
      <ChatProvider
        productLease={{
          ...testProductLease,
          generation: testProductLease.generation + 3,
          sessionId: `${testProductLease.sessionId}-other`,
        }}
      >
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    expect(contexts.at(-1)!.getHomeConversationTarget()).toBeUndefined();
  });

  it("seeds a same-session generation remount with the previous generation's transcript", async () => {
    const transcriptMessage = {
      attachments: [],
      delivery: "sent" as const,
      messageId: "message-history",
      parts: [{ kind: "markdown" as const, text: "Carried history" }],
      refs: [],
      role: "assistant",
      source: "server" as const,
      text: "Carried history",
    };
    core = createScriptedCore({
      values: (topic) =>
        topic.topic === "chatView"
          ? {
              session: {
                sessionId: testProductLease.sessionId,
                audience: testProductLease.audience,
              },
              revision: 1,
              draftEpoch: 0,
              lease: { leaseId: "lease", subscriberId: "web:test:grp_seed/cnv_seed" },
              state: {
                ...idleConversationChannelState,
                connection: "live" as const,
                messages: [transcriptMessage],
                serverMessages: [transcriptMessage],
                status: "ready" as const,
              },
            }
          : undefined,
    });
    const contexts: ChatContextValue[] = [];
    const rendered = render(
      <ChatProvider productLease={testProductLease}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const leaseA = contexts.at(-1)!.retain("wsp_seed", "grp_seed", "cnv_seed");
    await flush();
    expect(leaseA.channel.getSnapshot().messages.map((item) => item.text)).toEqual([
      "Carried history",
    ]);
    const seededRows = leaseA.channel.getSnapshot().serverMessages;

    // Navigating away lets the lease and transport expire, but the next
    // render can still read the canonical transcript without native IPC.
    leaseA.release();
    await advance(10);
    const carriedSnapshot = contexts
      .at(-1)!
      .getRetainedSnapshot("grp_seed", "cnv_seed");
    expect(carriedSnapshot?.serverMessages).toBe(seededRows);
    expect(carriedSnapshot?.syncWarning).toBeUndefined();
    const revisit = contexts.at(-1)!.retain("wsp_seed", "grp_seed", "cnv_seed");
    expect(revisit.channel.getSnapshot().serverMessages).toBe(seededRows);
    expect(revisit.channel.getSnapshot().syncWarning).toBeUndefined();

    // A same-session generation bump remounts the provider; the replacement
    // channel paints the carried transcript synchronously — before any native
    // round-trip — with the previous rows' object identities intact.
    rendered.rerender(
      <ChatProvider
        productLease={{
          ...testProductLease,
          generation: testProductLease.generation + 1,
        }}
      >
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const leaseB = contexts.at(-1)!.retain("wsp_seed", "grp_seed", "cnv_seed");
    expect(leaseB.channel.getSnapshot().serverMessages).toBe(seededRows);
    expect(leaseB.channel.getSnapshot().syncWarning).toBeUndefined();

    // A different signed-in session gets a cold channel, never a seed.
    rendered.rerender(
      <ChatProvider
        productLease={{
          ...testProductLease,
          generation: testProductLease.generation + 2,
          sessionId: `${testProductLease.sessionId}-other`,
        }}
      >
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    const leaseC = contexts.at(-1)!.retain("wsp_seed", "grp_seed", "cnv_seed");
    expect(leaseC.channel.getSnapshot().messages).toEqual([]);
  });

  it("revisits a cached conversation without flashing the stale-sync toast before the core answers", async () => {
    const warning = vi.spyOn(toast, "warning");
    const transcriptMessage = {
      attachments: [],
      delivery: "sent" as const,
      messageId: "message-revisit-history",
      parts: [{ kind: "markdown" as const, text: "Carried sidebar history" }],
      refs: [],
      role: "assistant",
      source: "server" as const,
      text: "Carried sidebar history",
    };
    let replyMode: "ready" | "loading" = "ready";
    core = createScriptedCore({
      values: (topic) =>
        topic.topic === "chatView"
          ? {
              session: {
                sessionId: testProductLease.sessionId,
                audience: testProductLease.audience,
              },
              revision: replyMode === "ready" ? 1 : 2,
              draftEpoch: 0,
              lease: { leaseId: "lease", subscriberId: "web:test:grp_seed/cnv_seed" },
              state:
                replyMode === "ready"
                  ? {
                      ...idleConversationChannelState,
                      connection: "live" as const,
                      conversation: {
                        group_id: "grp_seed",
                        id: "cnv_seed",
                        kind: "agent_task" as const,
                        status: "active",
                        title: "Daily 8am",
                      },
                      messages: [transcriptMessage],
                      serverMessages: [transcriptMessage],
                      status: "ready" as const,
                    }
                  : {
                      ...idleConversationChannelState,
                      connection: "connecting" as const,
                      status: "loading" as const,
                    },
            }
          : undefined,
    });

    const rendered = render(
      <>
        <Toaster />
        <ChatProvider productLease={testProductLease}>
          <RevisitedSidebarConversation />
        </ChatProvider>
      </>
    );
    await flush();
    expect(screen.getByText("Carried sidebar history")).toBeInTheDocument();
    expect(screen.queryByTestId("chat-sync-warning")).toBeNull();

    // Leaving Home unmounts the sidebar conversation and caches its seed.
    rendered.rerender(
      <>
        <Toaster />
        <ChatProvider productLease={testProductLease}>{null}</ChatProvider>
      </>
    );
    await flush();

    // Returning to Home remounts it while the core is still loading its view.
    replyMode = "loading";
    rendered.rerender(
      <>
        <Toaster />
        <ChatProvider productLease={testProductLease}>
          <RevisitedSidebarConversation />
        </ChatProvider>
      </>
    );
    await flush();
    await advance(50);
    expect(warning).not.toHaveBeenCalled();

    expect(screen.getByText("Carried sidebar history")).toBeInTheDocument();
    expect(screen.queryByTestId("chat-sync-warning")).toBeNull();
  });

  it("never flashes the empty state or fallback title while switching to an unseeded conversation", async () => {
    let secondReady = false;
    core = createScriptedCore({
      values: (topic) => {
        if (topic.topic !== "chatView") return undefined;
        if (topic.conversation === "cnv_first") {
          const msg = scriptedAssistantMessage("m_first", "First task message");
          return {
            session: {
              sessionId: testProductLease.sessionId,
              audience: testProductLease.audience,
            },
            revision: 1,
            draftEpoch: 0,
            lease: { leaseId: "lease_1", subscriberId: "web:test:grp_sw/cnv_first" },
            state: {
              ...idleConversationChannelState,
              connection: "live" as const,
              conversation: {
                group_id: "grp_sw",
                id: "cnv_first",
                kind: "agent_task" as const,
                status: "active",
                title: "First Task",
              },
              messages: [msg],
              serverMessages: [msg],
              status: "ready" as const,
            },
          };
        }
        if (topic.conversation === "cnv_second" && secondReady) {
          const msg = scriptedAssistantMessage("m_second", "Second task message");
          return {
            session: {
              sessionId: testProductLease.sessionId,
              audience: testProductLease.audience,
            },
            revision: 2,
            draftEpoch: 0,
            lease: { leaseId: "lease_2", subscriberId: "web:test:grp_sw/cnv_second" },
            state: {
              ...idleConversationChannelState,
              connection: "live" as const,
              conversation: {
                group_id: "grp_sw",
                id: "cnv_second",
                kind: "agent_task" as const,
                status: "active",
                title: "Second Task",
              },
              messages: [msg],
              serverMessages: [msg],
              status: "ready" as const,
            },
          };
        }
        return undefined;
      },
    });

    const observations: {
      conversationId: string;
      status: string;
      sawEmpty: boolean;
      sawDefaultTitle: boolean;
    }[] = [];

    function SwitchingTaskRoute({ conversationId }: { conversationId: string }) {
      const conversation = useConversation("wsp_sw", "grp_sw", conversationId);
      useLayoutEffect(() => {
        observations.push({
          conversationId,
          status: conversation.state.status,
          sawEmpty: document.querySelector('[data-testid="chat-empty"]') !== null,
          sawDefaultTitle:
            document.querySelector(".comma-chat-title")?.textContent === "Chat",
        });
      });
      return (
        <ConversationView
          actions={conversation}
          conversationId={conversationId}
          draftSource={conversation.draftSource}
          groupId="grp_sw"
          live
          skills={[]}
          state={conversation.state}
          surfaceActive
          variant="route"
          workspaceId="wsp_sw"
        />
      );
    }

    const rendered = render(
      <ChatProvider productLease={testProductLease}>
        <SwitchingTaskRoute conversationId="cnv_first" />
      </ChatProvider>
    );
    await flush();
    expect(screen.getByText("First task message")).toBeInTheDocument();

    // Switch to an unseeded task before the core answers its `chatView` topic.
    observations.length = 0;
    rendered.rerender(
      <ChatProvider productLease={testProductLease}>
        <SwitchingTaskRoute conversationId="cnv_second" />
      </ChatProvider>
    );
    await flush();

    expect(observations.length).toBeGreaterThan(0);
    for (const commit of observations) {
      expect(commit).toEqual({
        conversationId: "cnv_second",
        status: "loading",
        sawEmpty: false,
        sawDefaultTitle: false,
      });
    }
    expect(screen.queryByTestId("chat-empty")).toBeNull();
    expect(screen.getByRole("status", { name: "Loading…" })).toBeInTheDocument();

    // Once the core delivers the second task, its transcript renders cleanly.
    secondReady = true;
    core.changed("chatView");
    await flush();
    expect(screen.getByText("Second task message")).toBeInTheDocument();
    expect(screen.queryByTestId("chat-empty")).toBeNull();
  });

  it("reactivates the current generation after StrictMode's simulated cleanup", async () => {
    core = scriptedChat();
    const contexts: ChatContextValue[] = [];
    const session = new AbortController();
    render(
      <StrictMode>
        <ChatProvider productLease={testProductLease} sessionSignal={session.signal}>
          <RegistryProbe onContext={(context) => contexts.push(context)} />
          <ConversationProbe />
        </ChatProvider>
      </StrictMode>
    );

    await flush();
    expect(screen.getByRole("status", { name: "strict-status" })).toHaveTextContent(
      "ready"
    );
    // The window retained its conversation in the core once and kept it: every release StrictMode's simulated
    // cleanup made was answered by a retain. That the core keeps the conversation's one stream through such a
    // release and retain is the core's own: core/test/chat/chat.test.ts, "keeps its conversation's one stream
    // when it lets go and retains it again within the release delay".
    expect(views.subscribed).toBeGreaterThan(0);
    expect(views.subscribed).toBe(views.unsubscribed + 1);
  });

  it("keeps the Home conversation lease while route consumers unmount", async () => {
    core = scriptedChat();
    const rendered = render(homeLeaseTree({ route: true }));

    await flush();
    expect(screen.getByRole("status", { name: "strict-status" })).toHaveTextContent(
      "ready:Chat"
    );

    rendered.rerender(homeLeaseTree({ route: false }));
    await flush();
    expect(screen.queryByRole("status", { name: "strict-status" })).toBeNull();
    await flush();
    rendered.rerender(homeLeaseTree({ route: false }));
    expect(
      screen.getByRole("status", { name: "home-lease-snapshot" })
    ).toHaveTextContent("ready:Chat");

    rendered.rerender(homeLeaseTree({ route: true }));
    await flush();
    expect(screen.getByRole("status", { name: "strict-status" })).toHaveTextContent(
      "ready:Chat"
    );
    expect(
      screen.getByRole("status", { name: "home-lease-snapshot" })
    ).toHaveTextContent("ready:Chat");
  });

  it("hands the conversation a Raycast draft with its source, whether the conversation is ready or still loading", async () => {
    const setDraft = vi.spyOn(CoreConversationChannel.prototype, "setDraft");

    // The conversation is ready: the words a Raycast link handed over go to it with their source.
    core = scriptedChat();
    workspaceChat.state = strictHome;
    const ready = render(raycastDraftHome("Book a table"));
    await flush();
    expect(setDraft.mock.calls).toContainEqual(["Book a table", "raycast"]);
    ready.unmount();
    setDraft.mockClear();

    // The conversation is still loading: the words wait in Home, and keep their source when it is ready.
    core = scriptedChat();
    workspaceChat.state = { status: "loading" };
    const loading = render(raycastDraftHome("And a taxi"));
    await flush();
    expect(setDraft).not.toHaveBeenCalled();
    workspaceChat.state = strictHome;
    loading.rerender(raycastDraftHome("And a taxi"));
    await flush();
    expect(setDraft.mock.calls).toContainEqual(["And a taxi", "raycast"]);
  });

  it("sends a Raycast draft with its source when the person sends before the conversation is ready, and marks nothing written after it", async () => {
    const setDraft = vi.spyOn(CoreConversationChannel.prototype, "setDraft");
    const send = vi.spyOn(CoreConversationChannel.prototype, "send");
    core = scriptedChat();
    workspaceChat.state = { status: "loading" };
    workspaceChat.resolve.mockResolvedValue({ ...strictHome, messages: [] });
    render(raycastDraftHome("Book a table"));
    await flush();
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

    await user.click(screen.getByRole("button", { name: "Send" }));
    await flush();
    expect(setDraft.mock.calls).toEqual([["Book a table", "raycast"]]);
    expect(send.mock.calls.map(([text]) => text)).toEqual(["Book a table"]);
    // The draft got its source before the send that consumes it.
    expect(setDraft.mock.invocationCallOrder[0]).toBeLessThan(
      send.mock.invocationCallOrder[0]!
    );

    // Words typed here afterwards were not written in Raycast.
    await user.type(screen.getByRole("textbox", { name: "AI prompt" }), "Thanks");
    await user.click(screen.getByRole("button", { name: "Send" }));
    await flush();
    expect(send.mock.calls.map(([text]) => text)).toEqual(["Book a table", "Thanks"]);
    expect(setDraft.mock.calls).toEqual([["Book a table", "raycast"]]);
  });

  it("keeps unkeyed Settings state and Home history across a generation bump", async () => {
    core = scriptedChat("Kept through Settings");
    const rendered = render(
      authenticatedSessionTree(testProductLease, { view: "home" })
    );

    await flush();
    expect(screen.getByRole("status", { name: "home-history" })).toHaveTextContent(
      "Kept through Settings"
    );

    rendered.rerender(authenticatedSessionTree(testProductLease, { view: "settings" }));
    await userEvent
      .setup({ advanceTimers: vi.advanceTimersByTime })
      .click(screen.getByRole("button", { name: "Open edit name" }));
    expect(screen.getByRole("status", { name: "settings-category" })).toHaveTextContent(
      "profile"
    );
    expect(screen.getByRole("status", { name: "settings-draft" })).toHaveTextContent(
      "Ada Lovelace"
    );

    rendered.rerender(
      authenticatedSessionTree(
        { ...testProductLease, generation: testProductLease.generation + 1 },
        { view: "settings" }
      )
    );
    expect(screen.getByRole("status", { name: "settings-category" })).toHaveTextContent(
      "profile"
    );
    expect(screen.getByRole("status", { name: "settings-draft" })).toHaveTextContent(
      "Ada Lovelace"
    );
    await flush();
    expect(screen.getByRole("status", { name: "home-history" })).toHaveTextContent(
      "Kept through Settings"
    );

    rendered.rerender(
      authenticatedSessionTree(
        { ...testProductLease, generation: testProductLease.generation + 1 },
        { view: "home" }
      )
    );
    expect(screen.getByRole("status", { name: "home-history" })).toHaveTextContent(
      "Kept through Settings"
    );
    expect(screen.getByRole("status", { name: "strict-status" })).toHaveTextContent(
      "ready:Chat"
    );
  });

  it("fails observer reads closed to an empty snapshot during synchronous revocation", async () => {
    core = scriptedChat();
    const session = new AbortController();
    render(
      <ChatProvider productLease={testProductLease} sessionSignal={session.signal}>
        <ConversationProbe />
      </ChatProvider>
    );

    await flush();
    expect(screen.getByRole("status", { name: "strict-status" })).toHaveTextContent(
      "ready:Chat"
    );

    session.abort();

    await flush();
    expect(screen.getByRole("status", { name: "strict-status" })).toHaveTextContent(
      "idle:"
    );
  });

  it("fails a passive retain closed when revocation wins the commit race", async () => {
    const session = new AbortController();
    render(
      <ChatProvider productLease={testProductLease} sessionSignal={session.signal}>
        <AbortSessionInLayout controller={session} />
        <ConversationProbe />
      </ChatProvider>
    );

    await flush();
    expect(screen.getByRole("status", { name: "strict-status" })).toHaveTextContent(
      "idle:"
    );
    expect(views.subscribed).toBe(0);
  });

  it("keeps the chat session alive across transient workspace loading (core takeover) and isolates on settled switches", async () => {
    core = scriptedChat();
    core.emit("workspace", {
      status: "ready",
      selected: true,
      workspace: { id: "ws_a", groupId: "grp_a", name: "Personal" },
    });
    const contexts: ChatContextValue[] = [];
    render(
      <ChatProvider productLease={testProductLease}>
        <RegistryProbe onContext={(context) => contexts.push(context)} />
      </ChatProvider>
    );
    await flush();
    const initialContext = contexts.at(-1)!;
    const leaseA = initialContext.retain("ws_a", "grp_strict", "cnv_strict");

    // Transient loading during web core takeover or core restart must not tear down the session.
    core.emit("workspace", { status: "loading", selected: false, workspace: null });
    await flush();
    expect(contexts.at(-1)).toBe(initialContext);

    core.emit("workspace", {
      status: "ready",
      selected: true,
      workspace: { id: "ws_a", groupId: "grp_a", name: "Personal" },
    });
    await flush();
    expect(contexts.at(-1)).toBe(initialContext);

    // A settled switch to another workspace isolates the chat session synchronously.
    core.emit("workspace", {
      status: "ready",
      selected: true,
      workspace: { id: "ws_b", groupId: "grp_b", name: "Team B" },
    });
    await flush();
    const contextB = contexts.at(-1)!;
    expect(contextB).not.toBe(initialContext);

    // A settled loss of all workspaces (`ready` + `null`) also isolates the session.
    core.emit("workspace", { status: "ready", selected: true, workspace: null });
    await flush();
    const contextNone = contexts.at(-1)!;
    expect(contextNone).not.toBe(contextB);

    leaseA.release();
  });
});

function RegistryProbe({
  onContext,
}: {
  onContext: (context: ChatContextValue) => void;
}) {
  const context = useChatRegistry();
  useLayoutEffect(() => {
    onContext(context);
  }, [context, onContext]);
  return null;
}

function RememberHomeTarget() {
  const registry = useChatRegistry();
  useLayoutEffect(() => {
    registry.rememberHomeConversationTarget("wsp_strict", "grp_strict", "cnv_strict");
  }, [registry]);
  return null;
}

function HomeLeaseSnapshot() {
  const registry = useChatRegistry();
  const snapshot = registry.getRetainedSnapshot("grp_strict", "cnv_strict");
  return (
    <output aria-label="home-lease-snapshot">
      {snapshot?.status ?? "missing"}:{snapshot?.conversation?.title ?? ""}
    </output>
  );
}

function homeLeaseTree({ route }: { route: boolean }) {
  return (
    <ChatProvider productLease={testProductLease}>
      <RememberHomeTarget />
      <CommaCenterStatusOwner />
      <HomeLeaseSnapshot />
      {route ? <ConversationProbe /> : null}
    </ChatProvider>
  );
}

function authenticatedSessionTree(
  productLease: typeof testProductLease,
  { view }: { view: "home" | "settings" }
) {
  return (
    <ChatSessionProvider productLease={productLease}>
      <CommaCenterStatusProvider>
        <ChatConsumerBoundary>
          <CommaCenterStatusOwner />
          <HomeHistorySnapshot />
        </ChatConsumerBoundary>
        {view === "home" ? (
          <ChatConsumerBoundary>
            <RememberHomeTarget />
            <ConversationProbe />
          </ChatConsumerBoundary>
        ) : (
          <SettingsDraftProbe />
        )}
      </CommaCenterStatusProvider>
    </ChatSessionProvider>
  );
}

/**
 * A session whose window stages a selection in one consumer boundary and shows the conversation in another: the
 * browser sidebar and a screen are their own boundaries, apart from the conversation's.
 */
const stagingTree = (productLease: typeof testProductLease) => (
  <ChatSessionProvider productLease={productLease}>
    <ChatConsumerBoundary>
      <StagesSelection />
    </ChatConsumerBoundary>
    <ChatConsumerBoundary>
      <StagedForConversation />
    </ChatConsumerBoundary>
  </ChatSessionProvider>
);

/** A surface beside a conversation: it stages a selection for the conversation's next message. */
function StagesSelection() {
  const stage = useStageDraftSelection();
  return (
    <button
      onClick={() =>
        stage?.("cnv_staged", {
          note: "Explain this control",
          about: { kind: "screen", device: "mac", screen: "display", at: 0 },
        })
      }
    >
      Stage
    </button>
  );
}

/** The conversation's composer, as far as the session goes: what is staged for its next message. */
function StagedForConversation() {
  const { items } = useConversationDraftSelections("cnv_staged");
  return (
    <output aria-label="staged">
      {items.map((selection) => selection.note).join(" | ") || "none"}
    </output>
  );
}

function HomeHistorySnapshot() {
  const conversation = useConversation("wsp_strict", "grp_strict", "cnv_strict");
  return (
    <output aria-label="home-history">
      {conversation.state.messages.map((message) => message.text).join(" ") || "empty"}
    </output>
  );
}

function SettingsDraftProbe() {
  const [category, setCategory] = useState("general");
  const [draft, setDraft] = useState("");
  const [dialogOpen, setDialogOpen] = useState(false);

  return (
    <div>
      <output aria-label="settings-category">{category}</output>
      {dialogOpen ? <output aria-label="settings-draft">{draft}</output> : null}
      <button
        type="button"
        onClick={() => {
          setCategory("profile");
          setDialogOpen(true);
          setDraft("Ada Lovelace");
        }}
      >
        Open edit name
      </button>
    </div>
  );
}

function ConversationProbe() {
  const conversation = useConversation("wsp_strict", "grp_strict", "cnv_strict");
  return (
    <output aria-label="strict-status">
      {conversation.state.status}:{conversation.state.conversation?.title}
    </output>
  );
}

function AbortSessionInLayout({ controller }: { controller: AbortController }) {
  useLayoutEffect(() => {
    controller.abort();
  }, [controller]);
  return null;
}

/**
 * The window's chat on a scripted core (what it shows, not the core's own behavior): Home's conversation, titled
 * "Chat", with `historyText` as its one message, while a window shows it (`shows: false`: never). Counts the views
 * the window subscribes to and lets go (`views`).
 */
function scriptedChat(historyText?: string, shows = true) {
  const session = {
    sessionId: testProductLease.sessionId,
    audience: testProductLease.audience,
  };
  const counted = { subscribed: 0, unsubscribed: 0 };
  views = counted;
  const messages = historyText
    ? [
        {
          attachments: [],
          delivery: "sent" as const,
          messageId: "msg-settings-history",
          parts: [{ kind: "markdown" as const, text: historyText }],
          refs: [],
          role: "assistant" as const,
          source: "server" as const,
          text: historyText,
        },
      ]
    : [];
  return createScriptedCore({
    values: (topic) =>
      topic.topic === "chatView" && shows
        ? {
            session,
            revision: 1,
            draftEpoch: 0,
            lease: { leaseId: "lease", subscriberId: "web:test:grp_strict/cnv_strict" },
            state: {
              ...idleConversationChannelState,
              connection: "live" as const,
              conversation: {
                group_id: "grp_strict",
                id: "cnv_strict",
                kind: "user_chat" as const,
                status: "active",
                title: "Chat",
              },
              messages,
              serverMessages: messages,
              status: "ready" as const,
            },
          }
        : undefined,
    calls: () => ({ revision: 1, draftEpoch: 0 }),
    onSubscribe: (topic) => {
      if (topic.topic === "chatView") counted.subscribed += 1;
    },
    onUnsubscribe: (topic) => {
      if (topic.topic === "chatView") counted.unsubscribed += 1;
    },
  });
}

/** Home with words a Raycast link handed over. */
const raycastDraftHome = (draft: string) => (
  <ChatProvider productLease={testProductLease}>
    <ChatSidebarProvider>
      <HomeRoute
        // A new callback each time: Home renders again and reads the Workspace's chat as it is now.
        onConnectApps={() => undefined}
        requestedDraft={draft}
        requestedDraftEntry="raycast"
      />
    </ChatSidebarProvider>
  </ChatProvider>
);

/** The conversation `scriptedChat` shows, as the Workspace's Home. */
const strictConversation = {
  group_id: "grp_strict",
  id: "cnv_strict",
  kind: "user_chat" as const,
  messages: [] as never[],
  status: "active",
  title: "Chat",
};

const strictHome = {
  status: "ready" as const,
  workspaceId: "wsp_strict",
  groupId: "grp_strict",
  conversation: strictConversation,
};

type ReadyResolution = ReturnType<typeof readyResolution>;

function readyResolution() {
  return {
    conversation: {
      group_id: "grp_a",
      id: "cnv_a",
      kind: "user_chat" as const,
      messages: [] as never[],
      status: "open",
      title: "Chat",
    },
    groupId: "grp_a",
    status: "ready" as const,
    workspaceId: "wsp_a",
  };
}

function scriptedAssistantMessage(id: string, text: string) {
  return {
    attachments: [],
    delivery: "sent" as const,
    messageId: id,
    parts: [{ kind: "markdown" as const, text }],
    refs: [],
    role: "assistant",
    source: "server" as const,
    text,
  };
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((resolvePromise, rejectPromise) => {
    resolve = resolvePromise;
    reject = rejectPromise;
  });
  return { promise, reject, resolve };
}
