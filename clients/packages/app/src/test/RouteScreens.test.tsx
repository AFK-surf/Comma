import { advance } from "@comma/test-utils/fake-clock";
import { renderWithLocale } from "./renderWithLocale";
import userEvent from "@testing-library/user-event";
import {
  act,
  render,
  renderHook,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { Toaster } from "@comma/ui/components/toast";
import { createContext, useContext, type ReactNode } from "react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  CommaAuthContext,
  type CommaAuthContextValue,
} from "../components/auth-context";
import { HomeSpacesScope } from "../components/homeSpacesFlag";
import { HomeRoute } from "../components/RouteScreens";
import {
  getWorkspaceCapabilities,
  type WorkspaceCapability,
} from "@comma/core/contract";
import type { ChatMessage } from "@comma/core/chat";
import {
  ChatSidebarProvider,
  peopleSidebarHost,
  useChatSidebar,
  useChatSidebarActions,
  type ChatSidebarMailPreview,
} from "../components/chat-sidebar/ChatSidebarContext";
import { MailPreviewPanel } from "../components/chat-sidebar/MailPreviewPanel";
import { requestScreenOnHome } from "../components/remote-screen/pendingScreen";
import { RouterChatFloatingProvider } from "../components/router-floating/RouterChatFloatingContext";
import { announceOnboardingHandoff } from "../components/onboarding/onboardingHandoff";
import { useHoldOnboardingOpen } from "../components/onboarding/onboardingPresence";
import type { SessionHostController } from "../session/controller";
import { CommaSessionHostProvider } from "../session/react";

const analytics = vi.hoisted(() => ({ begin: vi.fn(), finish: vi.fn() }));
vi.mock("../analytics/client", () => ({
  beginCommaMessageSend: (surface: string) => {
    analytics.begin(surface);
    return analytics.finish;
  },
  commaAnalyticsIdentity: () => "user-a",
  captureCommaExperience: vi.fn(),
}));

const harness = vi.hoisted(() => ({
  activeWorkspace: null as {
    groupId: string;
    id: string;
    kind?: "standard" | "team" | "guest";
    name: string;
    orgName?: string;
  } | null,
  /** The chat API Home's rails read; the Routines read is opt-in per test. */
  chatApi: {} as Record<string, unknown>,
  chatState: { status: "loading" } as
    | { status: "loading" }
    | { status: "hidden" }
    | { status: "unauthorized" }
    | { status: "error"; message: string }
    | {
        groupId: string;
        status: "ready";
        workspaceId: string;
        conversation: {
          id: string;
          kind: "user_chat";
          messages: never[];
          status: string;
          title: string;
          group_id: string;
        };
      }
    | {
        groupId: string;
        status: "provisioning";
        workspaceId: string;
        retryAfterSeconds: number;
      },
  conversationChannel: {
    send: vi.fn(),
    setDraft: vi.fn(),
  },
  conversationState: {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    connection: "live",
    conversation: undefined,
    draft: "",
    draftAttachments: [],
    errorKind: undefined as string | undefined,
    lastBackoffMs: 0,
    messages: [] as ChatMessage[],
    pending: [] as {
      clientRequestId: string;
      createdAt: number;
      error: string | undefined;
      skills: { location: string }[] | undefined;
      status: "sending" | "failed";
      text: string;
    }[],
    serverMessages: [],
    status: "ready" as string,
    syncWarning: undefined,
  },
  homeConversationTarget: undefined as
    | { conversationId: string; groupId: string; workspaceId: string }
    | undefined,
  leaseChannel: {
    getSnapshot: vi.fn(),
    send: vi.fn(),
  },
  release: vi.fn(),
  retireHomeConversationTarget: vi.fn(),
  retryWorkspaceChat: vi.fn(),
  resolveWorkspaceChat: vi.fn(),
  retain: vi.fn(),
  /** The workspace Task list a test gives Home, in place of the core's. */
  workspaceTasks: null as {
    result: { activeWorkspaceId: string | undefined };
    tasks: readonly unknown[];
  } | null,
}));

// Workspace updates must notify HomeRoute even when its props are unchanged.
// Context preserves the mounted route and editor across each test handoff.
const WorkspaceChatStateContext = createContext<typeof harness.chatState>({
  status: "loading",
});

vi.mock("@tanstack/react-router", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@tanstack/react-router")>();
  return {
    ...actual,
    useNavigate: () => vi.fn(),
  };
});

vi.mock("../components/AuthGate", () => ({
  useCommaAuth: () => ({ userEmail: "person@example.com" }),
}));

vi.mock("../components/activeWorkspace", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../components/activeWorkspace")>();
  return {
    ...actual,
    useActiveWorkspace: () => ({
      status: "ready" as const,
      selected: Boolean(harness.activeWorkspace),
      workspace: harness.activeWorkspace,
    }),
    useWorkspaceCapabilityInScope: (capability: WorkspaceCapability) =>
      harness.activeWorkspace
        ? getWorkspaceCapabilities(harness.activeWorkspace).has(capability)
        : undefined,
  };
});

// The rail's data wiring is covered by its own tests; stub it so this suite
// stays focused on the home layout.
vi.mock("../components/tasks/useWorkspaceTasks", async (importOriginal) => {
  const actual =
    await importOriginal<typeof import("../components/tasks/useWorkspaceTasks")>();
  return {
    ...actual,
    useWorkspaceTasks: (options: Parameters<typeof actual.useWorkspaceTasks>[0]) =>
      harness.workspaceTasks
        ? (harness.workspaceTasks as unknown as ReturnType<
            typeof actual.useWorkspaceTasks
          >)
        : actual.useWorkspaceTasks(options),
  };
});

vi.mock("../components/chat/ChatProvider", () => ({
  isStaleChatSessionError: () => false,
  useChatApi: () => harness.chatApi,
  useChatProductLease: () => null,
  useHomeConversationTarget: () => harness.homeConversationTarget,
  useChatRegistry: () => ({
    beginAttempt: () => {
      const leases: { release(): void }[] = [];
      return {
        isCurrent: () => true,
        release: () => {
          for (const lease of leases) {
            lease.release();
          }
        },
        retain: (...args: [string, string, string]) => {
          const lease = harness.retain(...args);
          leases.push(lease);
          return lease;
        },
        run: (operation: (signal: AbortSignal) => unknown) =>
          Promise.resolve(operation(new AbortController().signal)),
        signal: new AbortController().signal,
      };
    },
    getHomeConversationTarget: () => harness.homeConversationTarget,
    rememberHomeConversationTarget: (
      workspaceId: string,
      groupId: string,
      conversationId: string
    ) => {
      harness.homeConversationTarget = { conversationId, groupId, workspaceId };
    },
    retireHomeConversationTarget: (groupId: string, conversationId: string) => {
      harness.retireHomeConversationTarget(groupId, conversationId);
      if (
        harness.homeConversationTarget?.groupId === groupId &&
        harness.homeConversationTarget.conversationId === conversationId
      ) {
        harness.homeConversationTarget = undefined;
      }
    },
  }),
}));

vi.mock("../components/chat/useWorkspaceChat", () => ({
  resolveWorkspaceChat: (...args: unknown[]) => harness.resolveWorkspaceChat(...args),
  useWorkspaceChat: () => ({
    retry: harness.retryWorkspaceChat,
    state: useContext(WorkspaceChatStateContext),
  }),
}));

vi.mock("../components/chat/conversation/useConversation", () => ({
  useConversation: () => ({
    attachFiles: vi.fn(),
    channel: harness.conversationChannel,
    discard: vi.fn(),
    // Tests edit the harness state and rerender; the draft is read at render.
    draftSource: {
      getSnapshot: () => harness.conversationState.draft,
      subscribe: () => () => {},
    },
    refresh: vi.fn(),
    removeAttachment: vi.fn(),
    retry: vi.fn(),
    retryAttachment: vi.fn(),
    send: harness.conversationChannel.send,
    setDraft: harness.conversationChannel.setDraft,
    state: harness.conversationState,
  }),
}));

vi.mock("../components/chat/useWorkspaceSkills", () => ({
  useWorkspaceSkills: () => [],
}));

function HomeRouteUnderTest({
  workspaceId,
  ...draftHandOver
}: {
  onRequestedDraftTaken?: () => void;
  requestedDraft?: string | undefined;
  workspaceId?: string | undefined;
}) {
  return (
    <ChatSidebarProvider>
      <HomeRoute workspaceId={workspaceId} {...draftHandOver} />
    </ChatSidebarProvider>
  );
}

const homeUi = (
  workspaceId?: string,
  draftHandOver: {
    onRequestedDraftTaken?: () => void;
    requestedDraft?: string;
  } = {}
) => (
  <WorkspaceChatStateContext.Provider value={harness.chatState}>
    <Toaster />
    <HomeRouteUnderTest workspaceId={workspaceId} {...draftHandOver} />
  </WorkspaceChatStateContext.Provider>
);

describe("HomeRoute startup draft", () => {
  beforeEach(() => {
    window.localStorage.clear();
    harness.activeWorkspace = null;
    analytics.begin.mockClear();
    analytics.finish.mockClear();
    harness.chatState = { status: "loading" };
    harness.chatApi = {};
    harness.homeConversationTarget = undefined;
    harness.conversationChannel.send.mockReset();
    harness.conversationChannel.setDraft.mockReset();
    harness.conversationState.activity = undefined;
    harness.conversationState.assistantDraft = undefined;
    harness.conversationState.draft = "";
    harness.conversationState.errorKind = undefined;
    harness.conversationState.messages = [];
    harness.conversationState.pending = [];
    harness.conversationState.status = "ready";
    harness.leaseChannel.getSnapshot.mockReset();
    harness.leaseChannel.getSnapshot.mockReturnValue(harness.conversationState);
    harness.leaseChannel.send.mockReset();
    harness.release.mockReset();
    harness.retireHomeConversationTarget.mockReset();
    harness.retryWorkspaceChat.mockReset();
    harness.resolveWorkspaceChat.mockReset();
    harness.retain.mockReset();
    harness.retain.mockReturnValue({
      channel: harness.leaseChannel,
      release: harness.release,
    });
  });

  it.each(["loading", "error"] as const)(
    "sends only to the explicit workspace while its Home is %s",
    async (status) => {
      harness.homeConversationTarget = {
        workspaceId: "workspace-a",
        groupId: "group-a",
        conversationId: "chat-a",
      };
      harness.chatState =
        status === "error" ? { status, message: "Unavailable" } : { status };
      harness.conversationState.draft = "Draft in workspace A";
      harness.resolveWorkspaceChat.mockResolvedValue({
        ...readyResolution(),
        workspaceId: "workspace-b",
        groupId: "group-b",
        conversation: { ...readyResolution().conversation, id: "chat-b" },
      });
      render(homeUi("workspace-b"));
      const prompt = screen.getByRole("textbox", { name: "AI prompt" });
      expect(prompt).not.toHaveTextContent("Draft in workspace A");
      await userEvent.type(prompt, "Send to B");
      if (status === "error") {
        expect(screen.getByRole("button", { name: "Send" })).toBeDisabled();
        expect(harness.resolveWorkspaceChat).not.toHaveBeenCalled();
        expect(harness.conversationChannel.send).not.toHaveBeenCalled();
        return;
      }
      await userEvent.click(screen.getByRole("button", { name: "Send" }));
      await waitFor(() =>
        expect(harness.leaseChannel.send).toHaveBeenCalledWith("Send to B")
      );
      expect(harness.resolveWorkspaceChat).toHaveBeenCalledWith(
        expect.objectContaining({
          workspaceId: "workspace-b",
          exactWorkspace: true,
        })
      );
      expect(harness.retain).toHaveBeenCalledWith("workspace-b", "group-b", "chat-b", {
        routerChat: true,
      });
      expect(harness.conversationChannel.send).not.toHaveBeenCalled();
    }
  );

  it.each([
    ["en", "zh-CN"],
    ["zh-CN", "en"],
  ] as const)(
    "updates the same workspace error and retry action from %s to %s",
    async (from, to) => {
      harness.chatState = { status: "hidden" };
      const { switchLocale } = renderWithLocale(homeUi(), from);
      const error = await screen.findByTestId("workspace-resolution");
      const title = {
        en: "No workspace is available for chat.",
        "zh-CN": "没有可用于聊天的工作区。",
      };
      expect(error).toHaveTextContent(title[from]);
      switchLocale(to);
      await advance(0);
      expect(screen.getByTestId("workspace-resolution")).toBe(error);
      expect(error).toHaveTextContent(title[to]);
      await userEvent.click(
        within(error).getByRole("button", { name: to === "en" ? "Retry" : "重试" })
      );
      expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
    }
  );

  it("translates a failed startup send until dismissed", async () => {
    harness.resolveWorkspaceChat.mockRejectedValue(new Error("offline"));
    const { switchLocale } = renderWithLocale(homeUi());
    await userEvent.type(
      screen.getByRole("textbox", { name: "AI prompt" }),
      "retry me"
    );
    await userEvent.click(screen.getByRole("button", { name: "Send" }));
    const error = await screen.findByTestId("home-pending-error");
    expect(error).toHaveTextContent("Chat is temporarily unavailable");
    switchLocale("zh-CN");
    await advance(0);
    expect(error).toHaveTextContent("聊天暂时不可用");
    await userEvent.click(within(error).getByRole("button"));
    switchLocale("en");
    await advance(300);
    await advance(300);
    expect(screen.queryByTestId("home-pending-error")).toBeNull();
  });

  it("does not reopen a dismissed workspace error when the locale changes", async () => {
    harness.chatState = { status: "hidden" };
    const { switchLocale } = renderWithLocale(homeUi());
    const error = await screen.findByTestId("workspace-resolution");
    await userEvent.click(
      within(error).getByRole("button", { name: "Dismiss notification" })
    );
    await advance(300);
    await advance(300);
    expect(screen.queryByTestId("workspace-resolution")).toBeNull();
    switchLocale("zh-CN");
    await act(async () => {
      await vi.advanceTimersByTimeAsync(1000);
    });
    expect(screen.queryByTestId("workspace-resolution")).toBeNull();
  });

  it("keeps recovery visible when workspace resolves before deferred dismissals run", async () => {
    const view = render(homeUi());
    try {
      harness.chatState = { status: "hidden" };
      view.rerender(homeUi());
      await act(async () => {
        await vi.advanceTimersByTimeAsync(1000);
      });
      expect(screen.getByRole("button", { name: "Retry" })).toBeVisible();
      expect(screen.getByTestId("workspace-resolution")).toHaveTextContent(
        "No workspace is available for chat."
      );
    } finally {
      view.unmount();
      await act(async () => {
        await vi.runOnlyPendingTimersAsync();
      });
    }
  });

  it("keeps retry and the draft when startup and send both resolve hidden", async () => {
    let resolveSend!: (value: { status: "hidden" }) => void;
    harness.resolveWorkspaceChat.mockReturnValue(
      new Promise((resolve) => {
        resolveSend = resolve;
      })
    );
    const view = render(homeUi());
    const prompt = screen.getByRole("textbox", { name: "AI prompt" });
    await userEvent.type(prompt, "recover this");
    await userEvent.click(screen.getByRole("button", { name: "Send" }));
    await act(async () => {
      harness.chatState = { status: "hidden" };
      resolveSend({ status: "hidden" });
    });
    view.rerender(homeUi());
    const retry = await screen.findByRole("button", { name: "Retry" });
    await waitFor(() => expect(retry).toBeVisible());
    expect(prompt).toHaveTextContent("recover this");
    await userEvent.click(retry);
    expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
  });

  it("reports Home workspace resolution rejection as failure and restores the draft", async () => {
    harness.resolveWorkspaceChat.mockRejectedValue(
      new Error("private resolution failure")
    );
    render(homeUi());
    await userEvent.type(
      screen.getByRole("textbox", { name: "AI prompt" }),
      "retry resolution"
    );
    await userEvent.click(screen.getByRole("button", { name: "Send" }));
    expect(await screen.findByTestId("home-pending-error")).toBeVisible();
    await waitFor(() =>
      expect(analytics.finish).toHaveBeenCalledExactlyOnceWith(
        "failed",
        "server",
        expect.any(Error)
      )
    );
    expect(analytics.begin).toHaveBeenCalledExactlyOnceWith("home");
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(
      "retry resolution"
    );
  });

  it.each(["accepted", "failed"] as const)(
    "reports Home native admission %s with runtime boundary",
    async (outcome) => {
      const admission = deferred<void>();
      const completion = deferred<void>();
      void completion.promise.catch(() => undefined);
      harness.resolveWorkspaceChat.mockResolvedValue(readyResolution());
      harness.leaseChannel.send.mockReturnValue(
        Object.assign(completion.promise, { accepted: admission.promise })
      );
      render(homeUi());
      await userEvent.type(
        screen.getByRole("textbox", { name: "AI prompt" }),
        "native send"
      );
      await userEvent.click(screen.getByRole("button", { name: "Send" }));
      await waitFor(() => expect(harness.leaseChannel.send).toHaveBeenCalled());
      expect(analytics.finish).not.toHaveBeenCalled();
      if (outcome === "accepted") admission.resolve();
      else admission.reject(new Error("private admission failure"));
      await waitFor(() =>
        expect(analytics.finish).toHaveBeenCalledExactlyOnceWith(
          outcome,
          "runtime",
          ...(outcome === "failed" ? [expect.any(Error)] : [])
        )
      );
      expect(analytics.begin).toHaveBeenCalledExactlyOnceWith("home");
      completion.reject(new Error("later delivery failure"));
      await Promise.resolve();
      expect(analytics.finish).toHaveBeenCalledTimes(1);
    }
  );

  it("consumes the startup draft before a delayed send can remount the composer", async () => {
    const resolution = deferred<ReadyResolution>();
    const send = deferred<void>();
    harness.resolveWorkspaceChat.mockReturnValue(resolution.promise);
    harness.leaseChannel.send.mockReturnValue(send.promise);
    const { rerender } = render(homeUi());

    await userEvent.type(screen.getByRole("textbox", { name: "AI prompt" }), "run it");
    await userEvent.click(screen.getByRole("button", { name: "Send" }));

    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(/^$/);
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );
    harness.chatState = readyState();
    rerender(homeUi());

    expect(harness.conversationChannel.setDraft).not.toHaveBeenCalled();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(/^$/);
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );

    resolution.resolve(readyResolution());
    await waitFor(() =>
      expect(harness.leaseChannel.send).toHaveBeenCalledWith("run it")
    );
    send.resolve();
    await waitFor(() => expect(harness.release).toHaveBeenCalledOnce());
    expect(analytics.begin).toHaveBeenCalledExactlyOnceWith("home");
    expect(analytics.finish).toHaveBeenCalledExactlyOnceWith("accepted", "server");
    rerender(homeUi());

    expect(harness.conversationChannel.setDraft).not.toHaveBeenCalled();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(/^$/);
    expect(screen.getByRole("textbox", { name: "AI prompt" })).not.toHaveAttribute(
      "aria-disabled",
      "true"
    );
  });

  it("restores the consumed startup draft when the channel rejects before acceptance", async () => {
    const send = deferred<void>();
    harness.resolveWorkspaceChat.mockResolvedValue(readyResolution());
    harness.leaseChannel.send.mockReturnValue(send.promise);
    const { rerender } = render(homeUi());

    await userEvent.type(
      screen.getByRole("textbox", { name: "AI prompt" }),
      "retry me"
    );
    await userEvent.click(screen.getByRole("button", { name: "Send" }));
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(/^$/);

    send.reject(new Error("send failed"));
    harness.chatState = readyState();
    rerender(homeUi());
    await waitFor(() =>
      expect(harness.conversationChannel.setDraft).toHaveBeenCalledWith("retry me")
    );
    expect(harness.release).toHaveBeenCalledOnce();
    expect(await screen.findByTestId("home-pending-error")).toHaveTextContent(
      "Chat is temporarily unavailable"
    );
    expect(screen.queryByText("send failed")).toBeNull();
    expect(analytics.finish).toHaveBeenCalledExactlyOnceWith(
      "failed",
      "server",
      expect.any(Error)
    );
  });

  it("keeps Workspace recovery available when startup send and resolution both fail", async () => {
    const resolution = deferred<ReadyResolution>();
    harness.resolveWorkspaceChat.mockReturnValue(resolution.promise);
    const { rerender } = render(homeUi());

    await userEvent.type(
      screen.getByRole("textbox", { name: "AI prompt" }),
      "recover this"
    );
    await userEvent.click(screen.getByRole("button", { name: "Send" }));

    harness.chatState = {
      message: "Workspace resolution failed",
      status: "error",
    };
    rerender(homeUi());
    resolution.reject(new Error("Startup send failed"));

    expect(await screen.findByTestId("workspace-resolution")).toHaveTextContent(
      "Chat is temporarily unavailable"
    );
    expect(screen.queryByText("Startup send failed")).toBeNull();
    expect(screen.queryByText("Workspace resolution failed")).toBeNull();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).not.toHaveAttribute(
      "aria-disabled"
    );
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(
      "recover this"
    );

    const retry = screen.getByRole("button", { name: "Retry" });
    await waitFor(() => expect(retry).toBeVisible());
    expect(screen.queryByTestId("home-pending-error")).toBeNull();
    await userEvent.click(retry);
    expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
  });

  it("keeps the composer empty when an accepted send later becomes a failed row", async () => {
    const completion = deferred<void>();
    void completion.promise.catch(() => undefined);
    harness.resolveWorkspaceChat.mockResolvedValue(readyResolution());
    harness.leaseChannel.send.mockReturnValue(
      Object.assign(completion.promise, { accepted: Promise.resolve() })
    );
    render(homeUi());

    await userEvent.type(
      screen.getByRole("textbox", { name: "AI prompt" }),
      "charge it"
    );
    await userEvent.click(screen.getByRole("button", { name: "Send" }));
    await waitFor(() => expect(harness.release).toHaveBeenCalledOnce());

    harness.conversationState.pending = [
      {
        clientRequestId: "req_failed",
        createdAt: 1,
        error: "Payment required",
        skills: undefined,
        status: "failed",
        text: "charge it",
      },
    ];
    completion.reject(new Error("Payment required"));
    await Promise.resolve();

    expect(harness.conversationChannel.setDraft).not.toHaveBeenCalled();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(/^$/);
    expect(screen.queryByRole("alert")).toBeNull();
  });

  it("gates the startup composer while the Workspace is provisioning", async () => {
    harness.chatState = {
      groupId: "grp_reserved",
      retryAfterSeconds: 2,
      status: "provisioning",
      workspaceId: "wsp_reserved",
    };
    render(homeUi());

    expect(screen.getByRole("textbox", { name: "AI prompt" })).not.toHaveAttribute(
      "aria-disabled"
    );
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
    expect(await screen.findByTestId("workspace-resolution")).toHaveTextContent(
      "Preparing your workspace. You can chat when it is ready."
    );

    await userEvent.click(screen.getByRole("button", { name: "Retry" }));
    expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
    expect(harness.resolveWorkspaceChat).not.toHaveBeenCalled();
    expect(screen.getByTestId("home-sidebar")).toBeVisible();
    expect(
      screen.queryByRole("heading", { name: "What do you want to do" })
    ).toBeNull();
  });

  it("holds workspace feedback back while the onboarding covers Home", async () => {
    harness.chatState = {
      groupId: "grp_reserved",
      retryAfterSeconds: 2,
      status: "provisioning",
      workspaceId: "wsp_reserved",
    };
    const onboarding = renderHook(() => useHoldOnboardingOpen());
    const view = render(homeUi());
    try {
      await act(async () => {
        await vi.advanceTimersByTimeAsync(1000);
      });
      expect(screen.queryByTestId("workspace-resolution")).toBeNull();
      expect(harness.retryWorkspaceChat).not.toHaveBeenCalled();

      // Home's automatic retries may have run out under a long onboarding:
      // once it closes, Home asks again at once rather than stay stuck.
      onboarding.unmount();
      await act(async () => {
        await vi.advanceTimersByTimeAsync(1000);
      });
      expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
      expect(screen.queryByTestId("workspace-resolution")).toBeNull();

      // Still preparing after that: Home says so itself.
      harness.chatState = { status: "loading" };
      view.rerender(homeUi());
      harness.chatState = {
        groupId: "grp_reserved",
        retryAfterSeconds: 2,
        status: "provisioning",
        workspaceId: "wsp_reserved",
      };
      view.rerender(homeUi());
      await act(async () => {
        await vi.advanceTimersByTimeAsync(1000);
      });
      expect(screen.getByTestId("workspace-resolution")).toHaveTextContent(
        "Preparing your workspace. You can chat when it is ready."
      );
      expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
    } finally {
      view.unmount();
      await act(async () => {
        await vi.runOnlyPendingTimersAsync();
      });
    }
  });

  it("reads the Routines only once the onboarding has closed", async () => {
    harness.chatState = readyState();
    // The onboarding's apps step starts the Routines with every app it
    // connected; read under it, they would start before any app is connected.
    const read: unknown[] = [];
    const core = createScriptedCore({
      owns: (name) => name.startsWith("recommendations"),
      onSubscribe: (topic) => {
        if (topic.topic === "recommendations") read.push(topic);
      },
    });
    const onboarding = renderHook(() => useHoldOnboardingOpen());
    render(homeUi(), { wrapper: ({ children }) => core.wrap(children) });
    await act(async () => {
      await Promise.resolve();
    });
    expect(read).toEqual([]);

    // Closed: the rail and the composer's mentions read them as usual.
    onboarding.unmount();
    await waitFor(() => expect(read).not.toEqual([]));
  });

  it("lands the onboarding's Start chatting on the Home composer", async () => {
    harness.chatState = readyState();
    render(homeUi());
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    expect(editor).not.toHaveFocus();

    act(() => announceOnboardingHandoff());

    await waitFor(() => expect(editor).toHaveFocus());
  });

  it("writes a skill's Try in Chat text after the draft, ready to finish", async () => {
    const taken = vi.fn();
    const { rerender } = render(homeUi());
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    await userEvent.type(editor, "first");
    editor.blur();

    rerender(
      homeUi(undefined, {
        onRequestedDraftTaken: taken,
        requestedDraft: "/lark ",
      })
    );

    await waitFor(() => expect(editor).toHaveTextContent(/^first\s+\/lark$/));
    expect(editor).toHaveFocus();
    expect(taken).toHaveBeenCalledTimes(1);
  });

  it("hides the unavailable access control and keeps the add button disabled in the startup composer", () => {
    const view = render(homeUi());

    expect(screen.queryByRole("button", { name: "Full-access" })).toBeNull();
    // Before the chat is bound it takes no files: the add button holds its place, disabled, not a blank gap.
    expect(screen.getByRole("button", { name: "Add attachment" })).toBeDisabled();
    expect(view.container.querySelector('input[type="file"]')).toBeNull();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeVisible();
  });

  it("preserves the editor node, focus, selection, and draft across Workspace handoff", async () => {
    harness.conversationChannel.setDraft.mockImplementation((draft: string) => {
      harness.conversationState.draft = draft;
    });
    const { rerender } = render(homeUi());
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    await userEvent.type(editor, "keep typing");
    setRichEditorCaret(editor, 4);
    expect(editor).toHaveFocus();

    harness.chatState = readyState();
    harness.conversationState.status = "loading";
    rerender(homeUi());

    await waitFor(() =>
      expect(harness.conversationChannel.setDraft).toHaveBeenCalledWith("keep typing")
    );
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toBe(editor);
    expect(editor).toHaveFocus();
    expect(editor).toHaveTextContent("keep typing");
    expect(window.getSelection()?.anchorOffset).toBe(4);
    expect(window.getSelection()?.focusOffset).toBe(4);
  });

  it("keeps the Home composer mounted during the first conversation snapshot", () => {
    harness.chatState = readyState();
    harness.conversationState.status = "loading";

    render(homeUi());

    expect(screen.getByRole("textbox", { name: "AI prompt" })).toBeVisible();
    expect(screen.getByTestId("home-desk-layout")).toContainElement(
      screen.getByRole("textbox", { name: "AI prompt" })
    );
  });

  it("renders the Home Spaces composition while Workspace Chat reloads", () => {
    render(homeUi());

    const homeLayout = screen.getByTestId("home-desk-layout");
    expect(homeLayout).toContainElement(screen.getByTestId("fp-router-hemisphere"));
    expect(homeLayout).toContainElement(screen.getByTestId("chat-empty"));
    expect(screen.getByTestId("home-sidebar")).toBeVisible();
    expect(screen.queryByTestId("home-tasks-rail")).toBeNull();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toBeEnabled();
    expect(
      screen.queryByRole("heading", { name: "What do you want to do" })
    ).toBeNull();
  });

  it("keeps Comma assistant history while Workspace Chat reloads", () => {
    harness.homeConversationTarget = {
      conversationId: "cnv_home",
      groupId: "grp_test",
      workspaceId: "wsp_home",
    };
    harness.conversationState.messages = [
      {
        attachments: [],
        blocksKey: undefined,
        clientRequestId: undefined,
        createdAt: 1_720_000_002,
        createdBy: undefined,
        delivery: "sent",
        error: undefined,
        messageId: "msg-settings-history",
        refs: [],
        role: "assistant",
        source: "server",
        status: "completed",
        text: "Kept through Settings",
      },
    ];

    render(homeUi());

    expect(screen.getByText("Kept through Settings")).toBeVisible();
    expect(screen.queryByTestId("chat-empty")).toBeNull();
    // Voice dictation stays available in active conversations, not only empty startup.
    expect(screen.getByRole("button", { name: "Voice input" })).toBeVisible();
  });

  it("retires the retained conversation when Workspace Chat resolves hidden", async () => {
    harness.homeConversationTarget = {
      conversationId: "cnv_stale",
      groupId: "grp_test",
      workspaceId: "wsp_stale",
    };
    harness.chatState = { status: "hidden" };

    render(homeUi());

    expect(harness.retireHomeConversationTarget).toHaveBeenCalledWith(
      "grp_test",
      "cnv_stale"
    );
    expect(harness.homeConversationTarget).toBeUndefined();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toBeVisible();
    expect(screen.getByTestId("home-sidebar")).toBeVisible();
    expect(await screen.findByTestId("workspace-resolution")).toHaveTextContent(
      "No workspace is available for chat."
    );
    expect(
      screen.queryByRole("heading", { name: "What do you want to do" })
    ).toBeNull();
  });

  it.each([
    {
      feedback: "Your sign-in expired. Sign in again.",
      label: "unauthorized",
      state: { status: "unauthorized" } as const,
    },
    {
      feedback: "Chat is temporarily unavailable",
      label: "resolver error",
      state: {
        message: "Workspace resolution failed",
        status: "error",
      } as const,
    },
  ])("keeps the complete Home composition for $label", async ({ feedback, state }) => {
    harness.chatState = state;

    render(homeUi());

    const homeLayout = screen.getByTestId("home-desk-layout");
    expect(homeLayout).toContainElement(screen.getByTestId("fp-router-hemisphere"));
    expect(homeLayout).toContainElement(screen.getByTestId("chat-empty"));
    expect(screen.getByTestId("home-sidebar")).toBeVisible();
    expect(screen.queryByTestId("home-tasks-rail")).toBeNull();
    expect(await screen.findByTestId("workspace-resolution")).toHaveTextContent(
      feedback
    );
    expect(screen.getByRole("textbox", { name: "AI prompt" })).not.toHaveAttribute(
      "aria-disabled"
    );
    expect(screen.queryByText("Workspace resolution failed")).toBeNull();
    expect(
      screen.queryByRole("heading", { name: "What do you want to do" })
    ).toBeNull();

    if (state.status === "error") {
      await userEvent.click(screen.getByRole("button", { name: "Retry" }));
      expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
    }
  });

  it("keeps a retained Home conversation bound when Workspace revalidation fails", async () => {
    harness.homeConversationTarget = {
      conversationId: "cnv_retained",
      groupId: "grp_test",
      workspaceId: "wsp_retained",
    };
    harness.chatState = {
      message: "Workspace revalidation failed",
      status: "error",
    };
    harness.conversationState.draft = "Keep this draft";

    render(homeUi());

    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(
      "Keep this draft"
    );
    expect(screen.getByRole("textbox", { name: "AI prompt" })).not.toHaveAttribute(
      "aria-disabled",
      "true"
    );
    expect(await screen.findByTestId("workspace-resolution")).toHaveTextContent(
      "Chat is temporarily unavailable"
    );
    expect(screen.queryByText("Workspace revalidation failed")).toBeNull();
    expect(screen.getByTestId("home-sidebar")).toBeVisible();

    await userEvent.click(screen.getByRole("button", { name: "Retry" }));
    expect(harness.retryWorkspaceChat).toHaveBeenCalledOnce();
  });

  it("keeps the two-column Home layout in a Team workspace without personal briefing", () => {
    harness.activeWorkspace = {
      groupId: "grp_team",
      id: "ws_team",
      kind: "team",
      name: "Acme Corp",
      orgName: "Acme Corp",
    };
    harness.chatState = readyState();
    harness.conversationState.status = "ready";
    harness.conversationState.errorKind = undefined;
    harness.conversationState.messages = [];
    harness.conversationState.pending = [];

    render(homeUi("ws_team"));

    const homeLayout = screen.getByTestId("home-desk-layout");
    expect(screen.getByTestId("home-sidebar")).toBeVisible();
    expect(homeLayout).toContainElement(screen.getByTestId("chat-empty"));
    expect(screen.queryByTestId("home-tasks-rail")).toBeNull();
  });
});

type ReadyResolution = ReturnType<typeof readyResolution>;

/**
 * Opens Home's decision window from the greeting, once Home has its briefing,
 * and turns the one-card deck to the card with this id.
 */
async function showDeckCard(user: ReturnType<typeof userEvent.setup>, id: string) {
  const subtitle = await screen.findByTestId("fp-greeting-subtitle");
  await waitFor(() => expect(subtitle).not.toHaveTextContent("To decide"));
  if (!screen.queryByTestId("fp-deck-sheet")) await user.click(subtitle);
  for (let turns = 0; !screen.queryByTestId(id) && turns < 20; turns++) {
    const prev = screen.queryByTestId("fp-deck-prev");
    if (!prev || prev.getAttribute("aria-disabled") === "true") break;
    await user.click(prev);
  }
  for (let turns = 0; !screen.queryByTestId(id) && turns < 20; turns++) {
    const next = screen.queryByTestId("fp-deck-next");
    if (!next || next.getAttribute("aria-disabled") === "true") break;
    await user.click(next);
  }
  return screen.getByTestId(id);
}

function readyResolution() {
  return {
    conversation: {
      group_id: "grp_chat",
      id: "cnv_chat",
      kind: "user_chat" as const,
      messages: [] as never[],
      status: "open",
      title: "Chat",
    },
    groupId: "grp_chat",
    status: "ready" as const,
    workspaceId: "wsp_chat",
  };
}

function readyState() {
  return readyResolution();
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

function setRichEditorCaret(editor: HTMLElement, offset: number) {
  editor.focus();
  const textNode = editor.firstChild;
  if (!textNode) throw new Error("expected Home editor text node");
  const range = document.createRange();
  range.setStart(textNode, offset);
  range.collapse(true);
  const selection = window.getSelection();
  selection?.removeAllRanges();
  selection?.addRange(range);
}

/** A Task waiting for review, as the workspace Task list holds it. */
const reviewTask = (workspaceId: string) => ({
  activityStatus: "ready_for_review",
  conversationId: "cnv_review",
  groupId: "grp_chat",
  id: `${workspaceId}:cnv_review`,
  messages: [],
  origin: undefined,
  statusBucket: "needs_review",
  title: "Approve the pricing page",
  updatedAt: 1_796_000_000_000,
  workspaceId,
});

const signedIn = { principal: { userId: "user-a" } };
const session = {
  apiBaseUrl: "https://comma.test",
  lifecycle: { getSnapshotSync: () => signedIn, subscribe: () => () => {} },
} as unknown as SessionHostController;
const inHome = (core: ReturnType<typeof createScriptedCore>, enabled = true) => ({
  wrapper: ({ children }: { children: ReactNode }) => (
    <CommaAuthContext
      value={
        { userEmail: "person@example.com", userId: "user-a" } as CommaAuthContextValue
      }
    >
      <CommaSessionHostProvider controller={session}>
        <HomeSpacesScope enabled={enabled}>{core.wrap(children)}</HomeSpacesScope>
      </CommaSessionHostProvider>
    </CommaAuthContext>
  ),
});

describe("HomeRoute Spaces while the chat is not there yet", () => {
  const space = {
    id: "sp_first",
    workspace_id: "workspace-a",
    name: "Home",
    icon: "home",
    theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
    sort_order: 0,
    is_default: true,
    revision: 1,
    created_at: 1,
    updated_at: 1,
  };
  const release = {
    id: "hwg_release",
    workspace_id: "workspace-a",
    space_id: space.id,
    kind: "custom_ui",
    size: "large",
    sort_order: 0,
    col: 0,
    title: "Release",
    phase: "pinned",
    placement_owner: "user",
    ui_ref: "ui-release",
    ui_payload: {
      version: 5,
      summary: "Release",
      view: {
        type: "surface",
        title: "Release",
        children: [{ type: "progress", value: 40 }],
      },
    },
    view_rev: 1,
    state_json: {},
    records: [],
    revision: 1,
    created_at: 1,
    updated_at: 1,
  };
  const pinnedCalls: Array<{
    id?: string;
    phase?: string;
    stateJson?: { asked?: { request?: string } };
  }> = [];
  const homeCore = (theme = space.theme, widgets: object[] = []) =>
    createScriptedCore({
      values: (topic) =>
        topic.topic === "homeLayout"
          ? {
              workspace: topic.workspace,
              loaded: true,
              spaces: [{ ...space, theme }],
              widgets,
              dismissedBuiltinTypes: ["meetings", "collabs"],
              dismissedLoopConversationIds: [],
              activeSpaceId: space.id,
              revision: 1,
              failure: null,
            }
          : topic.topic === "dynamicUiState"
            ? { state: null, cards: null }
            : undefined,
      calls: (name, params) => {
        if (name === "homeLayout.createSpace")
          return { ...space, ...(params as object), is_default: false, sort_order: 1 };
        if (name === "homeLayout.pinWidget") {
          pinnedCalls.push(params as (typeof pinnedCalls)[number]);
          return null;
        }
        return null;
      },
    });
  beforeEach(() => {
    pinnedCalls.length = 0;
    window.localStorage.clear();
    harness.activeWorkspace = null;
    harness.chatApi = {};
    harness.chatState = { status: "loading" };
    harness.homeConversationTarget = undefined;
    harness.leaseChannel.send.mockReset();
    harness.leaseChannel.getSnapshot.mockReturnValue(harness.conversationState);
    harness.resolveWorkspaceChat.mockReset();
    harness.retain.mockReset();
    harness.retain.mockReturnValue({
      channel: harness.leaseChannel,
      release: harness.release,
    });
  });
  it("keeps a new Space in the store of the workspace the reader is in", async () => {
    const user = userEvent.setup();
    const core = homeCore();
    // The chat never comes: the workspace is all that is known.
    render(homeUi("workspace-a"), inHome(core));
    await user.click(screen.getByTestId("home-space-add"));
    await user.click(await screen.findByRole("menuitem", { name: /New Space/ }));
    await user.type(await screen.findByTestId("home-space-name"), "Trip");
    await user.click(screen.getByRole("button", { name: "Create Space" }));
    await waitFor(() =>
      expect(core.sentTo("homeLayout.createSpace")).toMatchObject([
        { workspace: "workspace-a", name: "Trip" },
      ])
    );
  });

  it("draws a page in the color of its Space, and in ink where that has none", async () => {
    const fillIn = async (theme: typeof space.theme) => {
      const view = render(homeUi("workspace-a"), inHome(homeCore(theme, [release])));
      const bar = await screen.findByRole("progressbar");
      const { background } = (bar.firstElementChild as HTMLElement).style;
      view.unmount();
      return background;
    };
    const ink = await fillIn(space.theme);
    const colored = await fillIn({
      ...space.theme,
      points: [{ x: 0.2, y: 0.6 }] as never[],
      intensity: 0.8,
    });
    expect(ink).not.toBe("");
    expect(colored).not.toBe("");
    expect(colored).not.toBe(ink);
  });

  it("offers no new Space before the workspace is known, and does once it is", async () => {
    const core = homeCore();
    const view = render(homeUi(), inHome(core));
    expect(screen.getByTestId("home-space-add")).toBeDisabled();
    view.rerender(homeUi("workspace-a"));
    await waitFor(() => expect(screen.getByTestId("home-space-add")).toBeEnabled());
  });

  it("sends a widget's request under its id once the chat resolves, and leaves the draft", async () => {
    const user = userEvent.setup();
    const core = homeCore();
    harness.resolveWorkspaceChat.mockResolvedValue({
      ...readyResolution(),
      workspaceId: "workspace-a",
    });
    render(homeUi("workspace-a"), inHome(core));
    const composer = screen.getByRole("textbox", { name: "AI prompt" });
    await user.type(composer, "half a thought");
    await user.click(screen.getByTestId("home-space-add"));
    await user.click(await screen.findByRole("menuitem", { name: /New widget/i }));
    await screen.findByRole("heading", { name: /New widget/i });
    await waitFor(() => expect(composer).toHaveFocus());
    expect(composer).toHaveTextContent("");
    await user.keyboard("Tides at noon{Enter}");
    await waitFor(() => expect(harness.leaseChannel.send).toHaveBeenCalledOnce());
    const [text, options] = harness.leaseChannel.send.mock.calls[0]! as [
      string,
      { clientRequestId?: string; consumeDraft?: boolean },
    ];
    expect(text).toContain("Tides at noon");
    expect(options).toMatchObject({ consumeDraft: false });
    const held = pinnedCalls.find((call) => call.phase === "working");
    expect(held).toBeDefined();
    expect(options.clientRequestId).toBe(held!.stateJson?.asked?.request);
    expect(composer).toHaveTextContent("half a thought");
  });

  it("replies to a widget from its menu, with the widget over the composer meanwhile", async () => {
    const user = userEvent.setup();
    harness.resolveWorkspaceChat.mockResolvedValue({
      ...readyResolution(),
      workspaceId: "workspace-a",
    });
    render(homeUi("workspace-a"), inHome(homeCore(space.theme, [release])));
    const composer = screen.getByRole("textbox", { name: "AI prompt" });
    const bar = await screen.findByRole("progressbar");
    await user.pointer({ keys: "[MouseRight]", target: bar });
    await user.click(await screen.findByRole("menuitem", { name: "Reply" }));
    const dock = await screen.findByRole("region", { name: /Reply to Release/ });
    await waitFor(() => expect(composer).toHaveFocus());
    expect(within(dock).getByRole("progressbar")).toBeInTheDocument();
    // It stays where it is, too.
    expect(bar).toBeInTheDocument();
    await user.keyboard("Show days, not percent{Enter}");
    await waitFor(() => expect(harness.leaseChannel.send).toHaveBeenCalledOnce());
    const [text, options] = harness.leaseChannel.send.mock.calls[0]!;
    expect(text).toBe("Show days, not percent");
    expect(text).not.toContain("About the widget");
    expect(options).toMatchObject({
      attachedTexts: [
        {
          source: "home_widget",
          text: expect.stringContaining(`target_widget_id: ${release.id}`),
        },
      ],
      clientRequestId: expect.any(String),
      consumeDraft: false,
    });
    const attachedText = options?.attachedTexts?.[0]?.text ?? "";
    expect(attachedText).toContain("widget_action: reply");
    expect(attachedText).toContain("widget_title: Release");
    expect(screen.queryByRole("region", { name: /Reply to Release/ })).toBeNull();
  });
});

describe("HomeRoute default Two-Hemisphere Home", () => {
  beforeEach(() => {
    window.localStorage.clear();
    harness.activeWorkspace = null;
    harness.workspaceTasks = null;
    harness.chatState = readyState();
    harness.chatApi = {};
    harness.homeConversationTarget = undefined;
    harness.homeConversationTarget = undefined;
    harness.conversationState.activity = undefined;
    harness.conversationState.assistantDraft = undefined;
    harness.conversationState.draft = "";
    harness.conversationState.errorKind = undefined;
    harness.conversationState.messages = [];
    harness.conversationState.pending = [];
    harness.conversationState.status = "ready";
  });

  it("puts Greeting in the page's sidebar in Home Spaces, and still opens the decision deck from it", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore({ owns: () => true });
    render(<HomeSpacesScope enabled>{homeUi()}</HomeSpacesScope>, {
      wrapper: ({ children }) => core.wrap(children),
    });
    const sidebar = screen.getByTestId("home-sidebar");
    const chat = screen.getByTestId("fp-router-hemisphere");
    expect(sidebar).toContainElement(screen.getByTestId("fp-greeting-subtitle"));
    expect(sidebar).not.toContainElement(chat);
    expect(
      sidebar.compareDocumentPosition(chat) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
    expect(screen.queryByTestId("fp-deck-sheet")).toBeNull();

    await user.click(screen.getByTestId("fp-greeting-subtitle"));
    expect(sidebar).toContainElement(screen.getByTestId("fp-deck-sheet"));
  });

  it("starts the deck afresh in another workspace and loads a Team workspace's own briefing", async () => {
    const user = userEvent.setup();
    const source = {
      appId: "linear",
      appName: "Linear",
      connectionId: "conn-linear",
      enabled: true,
      kind: "composio",
      label: "Linear",
    };
    const makeBriefing = (workspace: string, cardId: string, label: string) => ({
      workspace,
      envelope: {
        state: "fresh",
        settings: {
          autoEnableNewSources: true,
          schedule: { enabled: true, hour: 8, minute: 0, timezone: "UTC" },
          sourceRevision: 1,
          sourcesCheckedAt: "2026-12-03T00:00:00Z",
          sources: [source],
        },
        snapshot: {
          cards: [
            {
              fallbackText: "Linear",
              id: cardId,
              items: [
                {
                  action: {
                    label: "Use prompt",
                    prompt: label,
                    requiresConfirmation: true,
                    type: "send_to_comma",
                  },
                  id: "row-1",
                  parts: [
                    {
                      kind: "inline-link",
                      link: {
                        href: "https://linear.example.com/issue/GLASS-412",
                        label,
                        objective: label,
                        sourceId: source.connectionId,
                      },
                    },
                  ],
                },
              ],
              sourceIds: [source.connectionId],
              template: "text-list@1",
              title: "Linear",
            },
          ],
          generatedAt: 1_796_256_000_000,
          generation: 1,
          protocolVersion: 1,
          sourceRevision: 1,
          summary: [],
          templateCatalogVersion: 1,
          warnings: [],
        },
      },
      failure: null,
      discovering: false,
      refreshing: false,
    });
    const personalBriefing = makeBriefing(
      "wsp_chat",
      "linear-1",
      "Triage the Q1 launch issues"
    );
    const teamBriefing = makeBriefing(
      "wsp_team",
      "linear-team-1",
      "Review the team sprint blockers"
    );
    const core = createScriptedCore({
      owns: () => true,
      values: (topic) => {
        if (topic.topic !== "recommendations") return undefined;
        return topic.workspace === "wsp_team" ? teamBriefing : personalBriefing;
      },
    });
    const wrapper = ({ children }: { children: ReactNode }) => core.wrap(children);
    harness.activeWorkspace = { groupId: "grp_chat", id: "wsp_chat", name: "Lin" };
    const view = render(homeUi("wsp_chat"), { wrapper });
    await user.click(screen.getByTestId("fp-greeting-subtitle"));

    const card = await screen.findByTestId("fp-card-routine:linear-1:row-1");
    expect(
      within(card).getByTestId("fp-primary-routine:linear-1:row-1")
    ).toHaveTextContent("Ask Comma");
    await user.click(within(card).getByTestId("fp-dismiss-routine:linear-1:row-1"));
    expect(screen.getByTestId("fp-settled-banner")).toBeVisible();

    // Switching to the Team workspace clears the personal workspace's settled
    // state and loads the Team workspace's own briefing.
    harness.activeWorkspace = {
      groupId: "grp_team",
      id: "wsp_team",
      kind: "team",
      name: "Acme Corp",
      orgName: "Acme Corp",
    };
    harness.chatState = {
      ...readyState(),
      groupId: "grp_team",
      workspaceId: "wsp_team",
    };
    view.rerender(homeUi("wsp_team"));
    expect(screen.getByTestId("home-first-principles")).toBeVisible();
    expect(screen.queryByTestId("fp-settled-banner")).toBeNull();
    expect(screen.queryByTestId("fp-card-routine:linear-1:row-1")).toBeNull();
    expect(
      await screen.findByTestId("fp-card-routine:linear-team-1:row-1")
    ).toBeVisible();
    expect(screen.getByTestId("fp-refresh-briefing")).toBeVisible();
    // The dismiss made in the personal workspace went to it, not the Team one.
    expect(core.sentTo("recommendations.dismiss")).toEqual([
      {
        workspace: "wsp_chat",
        sourceId: "conn-linear",
        sourceUrl: "https://linear.example.com/issue/GLASS-412",
      },
    ]);
  });

  it("marks a recommendation card as handled on the server when executed from Home", async () => {
    const user = userEvent.setup();
    const briefing = {
      envelope: {
        state: "fresh" as const,
        settings: {
          autoEnableNewSources: true,
          schedule: { enabled: true, hour: 9, minute: 0, timezone: "UTC" },
          sourceRevision: 1,
          sourcesCheckedAt: null,
          sources: [
            {
              appId: "slack",
              appName: "Slack",
              connectionId: "conn-slack",
              enabled: true,
              kind: "managed_oauth" as const,
              label: "Slack",
            },
          ],
        },
        snapshot: {
          protocolVersion: 1,
          templateCatalogVersion: 1,
          generation: 1,
          sourceRevision: 1,
          generatedAt: Date.now(),
          summary: [],
          warnings: [],
          cards: [
            {
              id: "slack-1",
              template: "text-list@1",
              title: "Slack",
              sourceIds: ["conn-slack"],
              fallbackText: "Confirm empty project scope",
              items: [
                {
                  id: "row-1",
                  parts: [
                    {
                      kind: "inline-link",
                      link: {
                        label: "Confirm empty project scope",
                        objective: "Confirm empty project scope",
                        href: "https://team.slack.com/archives/C1/p1?thread_ts=1796363877.475179",
                        sourceId: "conn-slack",
                      },
                    },
                  ],
                  action: {
                    type: "send_to_comma",
                    label: "Use prompt",
                    prompt: "Confirm empty project scope",
                    requiresConfirmation: true,
                  },
                },
              ],
            },
          ],
        },
      },
      failure: null,
      discovering: false,
      refreshing: false,
    };
    const core = createScriptedCore({
      owns: () => true,
      values: (topic) => (topic.topic === "recommendations" ? briefing : undefined),
    });
    const wrapper = ({ children }: { children: ReactNode }) => core.wrap(children);
    harness.activeWorkspace = { groupId: "grp_chat", id: "wsp_chat", name: "Lin" };
    render(homeUi("wsp_chat"), { wrapper });

    const card = await showDeckCard(user, "fp-card-routine:slack-1:row-1");
    await user.click(within(card).getByTestId("fp-primary-routine:slack-1:row-1"));

    expect(core.sentTo("recommendations.dismiss")).toEqual([
      {
        workspace: "wsp_chat",
        sourceId: "conn-slack",
        sourceUrl: "https://team.slack.com/archives/C1/p1?thread_ts=1796363877.475179",
        reason: "handled",
      },
    ]);
  });

  it("shows an error toast and restores the card when recommendations.dismiss fails", async () => {
    const user = userEvent.setup();
    const briefing = {
      envelope: {
        state: "fresh" as const,
        settings: {
          autoEnableNewSources: true,
          schedule: { enabled: true, hour: 9, minute: 0, timezone: "UTC" },
          sourceRevision: 1,
          sourcesCheckedAt: null,
          sources: [
            {
              appId: "slack",
              appName: "Slack",
              connectionId: "conn-slack",
              enabled: true,
              kind: "managed_oauth" as const,
              label: "Slack",
            },
          ],
        },
        snapshot: {
          protocolVersion: 1,
          templateCatalogVersion: 1,
          generation: 1,
          sourceRevision: 1,
          generatedAt: 1_796_363_877_000,
          summary: [],
          warnings: [],
          cards: [
            {
              id: "slack-1",
              template: "text-list@1",
              title: "Slack",
              sourceIds: ["conn-slack"],
              fallbackText: "Confirm empty project scope",
              items: [
                {
                  id: "row-1",
                  parts: [
                    {
                      kind: "inline-link",
                      link: {
                        label: "Confirm empty project scope",
                        objective: "Confirm empty project scope",
                        href: "https://team.slack.com/archives/C1/p1",
                        sourceId: "conn-slack",
                      },
                    },
                  ],
                  action: {
                    type: "send_to_comma",
                    label: "Use prompt",
                    prompt: "Confirm empty project scope",
                    requiresConfirmation: true,
                  },
                },
              ],
            },
          ],
        },
      },
      failure: null,
      discovering: false,
      refreshing: false,
    };
    const core = createScriptedCore({
      owns: () => true,
      values: (topic) => (topic.topic === "recommendations" ? briefing : undefined),
      calls: (name) =>
        name === "recommendations.dismiss"
          ? Promise.reject(new Error("server rejected"))
          : undefined,
    });
    const wrapper = ({ children }: { children: ReactNode }) => core.wrap(children);
    harness.activeWorkspace = { groupId: "grp_chat", id: "wsp_chat", name: "Lin" };
    render(homeUi("wsp_chat"), { wrapper });

    const card = await showDeckCard(user, "fp-card-routine:slack-1:row-1");
    await user.click(within(card).getByTestId("fp-dismiss-routine:slack-1:row-1"));
    expect(screen.queryByTestId("fp-card-routine:slack-1:row-1")).toBeNull();

    // Flushing via refresh surfaces the server rejection and restores the card.
    await user.click(screen.getByTestId("fp-refresh-briefing"));
    expect(await screen.findByTestId("fp-card-routine:slack-1:row-1")).toBeVisible();
    expect(await screen.findByTestId("routine-problem-toast")).toHaveTextContent(
      "Couldn’t remove this item. Try again."
    );
  });

  it("keeps needs_review Tasks out of the right-hand Home deck", () => {
    const core = createScriptedCore({ owns: () => true });
    const wrapper = ({ children }: { children: ReactNode }) => core.wrap(children);
    harness.activeWorkspace = { groupId: "grp_chat", id: "wsp_chat", name: "Lin" };
    harness.workspaceTasks = {
      result: { activeWorkspaceId: "wsp_chat" },
      tasks: [reviewTask("wsp_chat")],
    };
    render(homeUi("wsp_chat"), { wrapper });
    expect(screen.getByTestId("home-first-principles")).toBeVisible();
    expect(screen.queryByTestId("fp-card-task:wsp_chat:cnv_review")).toBeNull();
  });

  it("forwards exact Gmail sourceId for draft cards and clears it when reopening the same URL with app-level sourceId", async () => {
    const user = userEvent.setup();
    const sharedHref = "https://mail.google.com/mail/u/0/#inbox/msg-shared";
    const workSource = {
      appId: "gmail",
      appName: "Gmail",
      connectionId: "ca-gmail-work",
      enabled: true,
      kind: "composio",
      label: "Work Gmail",
    };
    const personalSource = {
      appId: "gmail",
      appName: "Gmail",
      connectionId: "ca-gmail-personal",
      enabled: true,
      kind: "composio",
      label: "Personal Gmail",
    };
    const briefing = {
      workspace: "wsp_chat",
      envelope: {
        state: "fresh",
        settings: {
          autoEnableNewSources: true,
          schedule: { enabled: true, hour: 8, minute: 0, timezone: "UTC" },
          sourceRevision: 1,
          sourcesCheckedAt: "2026-12-03T00:00:00Z",
          sources: [workSource, personalSource],
        },
        snapshot: {
          cards: [
            {
              fallbackText: "Gmail",
              id: "gmail-1",
              items: [
                {
                  action: {
                    label: "Reply",
                    prompt:
                      "Hi Support,\n\nPlease review our refund appeal for this account.\n\nThanks,\nLin",
                    requiresConfirmation: true,
                    type: "send_to_comma",
                  },
                  id: "row-draft",
                  parts: [
                    {
                      kind: "inline-link",
                      link: {
                        href: sharedHref,
                        label: "Support",
                        objective: "Reply to personal support email",
                        sourceId: personalSource.connectionId,
                      },
                    },
                  ],
                },
                {
                  action: {
                    label: "Reply",
                    prompt: "Follow up on billing email",
                    requiresConfirmation: true,
                    type: "send_to_comma",
                  },
                  id: "row-app-level",
                  parts: [
                    {
                      kind: "inline-link",
                      link: {
                        href: sharedHref,
                        label: "Billing",
                        objective: "Follow up on billing email",
                        sourceId: "gmail",
                      },
                    },
                  ],
                },
              ],
              sourceIds: [workSource.connectionId, personalSource.connectionId],
              template: "text-list@1",
              title: "Gmail",
            },
          ],
          generatedAt: 1_796_256_000_000,
          generation: 1,
          protocolVersion: 1,
          sourceRevision: 1,
          summary: [],
          templateCatalogVersion: 1,
          warnings: [],
        },
      },
      failure: null,
      discovering: false,
      refreshing: false,
    };
    const askedPreviews: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      onSubscribe: (topic) => {
        if (topic.topic === "linkPreview") askedPreviews.push(topic);
      },
      owns: () => true,
      values: (topic) => (topic.topic === "recommendations" ? briefing : undefined),
    });
    let latestMailPreviews: readonly ChatSidebarMailPreview[] | undefined;
    function SidebarObserver() {
      const activeSession = useChatSidebar().activeSession;
      latestMailPreviews = activeSession?.mailPreviews;
      const activePreview = activeSession?.mailPreviews?.find(
        (preview) => preview.id === activeSession.activeMailPreviewId
      );
      return activePreview ? <MailPreviewPanel active preview={activePreview} /> : null;
    }
    const wrapper = ({ children }: { children: ReactNode }) => core.wrap(children);
    harness.activeWorkspace = { groupId: "grp_chat", id: "wsp_chat", name: "Lin" };

    render(
      <WorkspaceChatStateContext.Provider value={harness.chatState}>
        <Toaster />
        <ChatSidebarProvider>
          <HomeRoute workspaceId="wsp_chat" />
          <SidebarObserver />
        </ChatSidebarProvider>
      </WorkspaceChatStateContext.Provider>,
      { wrapper }
    );

    const draftSourceLink = await showDeckCard(
      user,
      "fp-source-routine:gmail-1:row-draft"
    );
    await user.click(draftSourceLink);

    await waitFor(() => {
      expect(latestMailPreviews).toEqual([
        {
          id: sharedHref,
          href: sharedHref,
          sourceId: "ca-gmail-personal",
          workspaceId: "wsp_chat",
        },
      ]);
      expect(askedPreviews.at(-1)).toMatchObject({
        href: sharedHref,
        source: "ca-gmail-personal",
        topic: "linkPreview",
        workspace: "wsp_chat",
      });
    });

    // The source opened beside Home and the window stepped aside: open it again.
    const appLevelLink = await showDeckCard(
      user,
      "fp-source-routine:gmail-1:row-app-level"
    );
    await user.click(appLevelLink);

    await waitFor(() => {
      expect(latestMailPreviews).toEqual([
        {
          id: sharedHref,
          href: sharedHref,
          workspaceId: "wsp_chat",
        },
      ]);
      expect(askedPreviews.at(-1)).toMatchObject({
        href: sharedHref,
        source: "",
        topic: "linkPreview",
        workspace: "wsp_chat",
      });
    });
  });

  it("opens a pending device screen on floating Home even before the floating Router has opened", async () => {
    harness.homeConversationTarget = {
      conversationId: "cnv_home",
      groupId: "grp_home",
      workspaceId: "wsp_chat",
    };
    const core = createScriptedCore({
      values: () => undefined,
    });
    let latestScreens: readonly { device: string; workspaceId: string }[] = [];
    function SidebarScreenObserver() {
      const screenPages = useChatSidebar().activeSession?.screenPages ?? [];
      latestScreens = screenPages.map((entry) => ({
        device: entry.device,
        workspaceId: entry.workspaceId,
      }));
      return null;
    }

    requestScreenOnHome({
      apps: ["Finder"],
      device: "dev_mac_1",
      target: "display",
      workspaceId: "wsp_chat",
    });

    render(
      core.wrap(
        <RouterChatFloatingProvider enabled>
          <ChatSidebarProvider>
            <HomeRoute workspaceId="wsp_chat" />
            <SidebarScreenObserver />
          </ChatSidebarProvider>
        </RouterChatFloatingProvider>
      )
    );

    await waitFor(() => {
      expect(latestScreens).toEqual([{ device: "dev_mac_1", workspaceId: "wsp_chat" }]);
    });
  });

  it("closes an open People sidebar tab when leaving a collaboration from Home", async () => {
    const user = userEvent.setup();
    harness.activeWorkspace = {
      groupId: "grp_team",
      id: "wsp_team",
      kind: "team",
      name: "Team",
    };
    harness.chatState = {
      conversation: {
        group_id: "grp_team",
        id: "cnv_home",
        kind: "user_chat",
        messages: [],
        status: "active",
        title: "Home",
      },
      groupId: "grp_team",
      status: "ready",
      workspaceId: "wsp_team",
    };
    const collaboration = {
      host: { email: "lin@example.com", id: "u_lin", name: "Alex Lin" },
      id: "tcb_home_leave",
      invited_at: 800,
      members: [],
      status: "active" as const,
      task: { group_id: "g_host", id: "cnv_member_1", workspace_id: "w_host" },
      title: "Build Linux together",
    };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            selected: true,
            status: "ready",
            workspace: harness.activeWorkspace,
          };
        }
        if (topic.topic === "collaborations") return { items: [collaboration] };
        return undefined;
      },
      calls: (method) => {
        if (method === "collaborations.answer") {
          core.emit("collaborations", { items: [] });
          return null;
        }
        return null;
      },
    });

    let openPeopleTab!: () => void;
    let readPeopleChats!: () => readonly string[];
    function PeopleSidebarHarness() {
      const actions = useChatSidebarActions();
      const sidebar = useChatSidebar();
      openPeopleTab = () => {
        actions.openChat(peopleSidebarHost("wsp_team"), {
          conversationId: "cnv_member_1",
          groupId: "g_host",
          kind: "agent_task",
          workspaceId: "wsp_team",
        });
      };
      readPeopleChats = () =>
        (sidebar.getSessionForHost?.(peopleSidebarHost("wsp_team"))?.chats ?? []).map(
          (chat) => chat.conversationId
        );
      return null;
    }

    render(
      core.wrap(
        <WorkspaceChatStateContext.Provider value={harness.chatState}>
          <Toaster />
          <ChatSidebarProvider>
            <PeopleSidebarHarness />
            <HomeRoute workspaceId="wsp_team" />
          </ChatSidebarProvider>
        </WorkspaceChatStateContext.Provider>
      )
    );

    act(() => {
      openPeopleTab();
    });
    expect(readPeopleChats()).toEqual(["cnv_member_1"]);

    const actionsButton = await screen.findByTestId("fp-daily-collab-actions");
    await user.click(actionsButton);
    await user.click(screen.getByRole("menuitem", { name: "Leave task" }));
    await user.click(
      within(screen.getByRole("dialog")).getByRole("button", { name: "Leave task" })
    );

    await waitFor(() => {
      expect(core.sent).toContainEqual([
        "collaborations.answer",
        { id: "tcb_home_leave", answer: "leave" },
      ]);
      expect(readPeopleChats()).toEqual([]);
    });
  });

  it("closes a hosted collaboration from Home, calls tasks.setStatus, and closes its right-sidebar tab", async () => {
    const user = userEvent.setup();
    harness.activeWorkspace = {
      groupId: "grp_team",
      id: "wsp_team",
      kind: "team",
      name: "Team",
    };
    harness.chatState = {
      conversation: {
        group_id: "grp_team",
        id: "cnv_home",
        kind: "user_chat",
        messages: [],
        status: "active",
        title: "Home",
      },
      groupId: "grp_team",
      status: "ready",
      workspaceId: "wsp_team",
    };
    harness.workspaceTasks = {
      result: { activeWorkspaceId: "wsp_team" },
      tasks: [
        {
          activityStatus: "running",
          archiveAvailability: { allowed: false, reason: "not_finished" },
          archiveVersion: 99,
          conversationId: "cnv_host_close",
          groupId: "g_collab_host",
          id: "cnv_host_close",
          messages: [],
          statusBucket: "in_progress",
          title: "Hosted collab from Home",
          together: ["u_me", "u_lin"],
          togetherCount: 2,
          updatedAt: 1_790_000_099_000,
          worker: "Comma",
          workspaceId: "wsp_team",
        },
      ],
    };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            selected: true,
            status: "ready",
            workspace: harness.activeWorkspace,
          };
        }
        if (topic.topic === "collaborations") return { items: [] };
        return undefined;
      },
      calls: (method) => {
        if (method === "tasks.setStatus") return true;
        return null;
      },
    });

    let openPeopleTab!: () => void;
    let readPeopleChats!: () => readonly string[];
    function PeopleSidebarHarness() {
      const actions = useChatSidebarActions();
      const sidebar = useChatSidebar();
      openPeopleTab = () => {
        actions.openChat(peopleSidebarHost("wsp_team"), {
          conversationId: "cnv_host_close",
          groupId: "g_collab_host",
          kind: "agent_task",
          workspaceId: "wsp_team",
        });
      };
      readPeopleChats = () =>
        (sidebar.getSessionForHost?.(peopleSidebarHost("wsp_team"))?.chats ?? []).map(
          (chat) => chat.conversationId
        );
      return null;
    }

    render(
      core.wrap(
        <WorkspaceChatStateContext.Provider value={harness.chatState}>
          <Toaster />
          <ChatSidebarProvider>
            <PeopleSidebarHarness />
            <HomeRoute workspaceId="wsp_team" />
          </ChatSidebarProvider>
        </WorkspaceChatStateContext.Provider>
      )
    );

    act(() => {
      openPeopleTab();
    });
    expect(readPeopleChats()).toEqual(["cnv_host_close"]);

    const actionsButton = await screen.findByTestId("fp-daily-collab-actions");
    await user.click(actionsButton);
    await user.click(screen.getByRole("menuitem", { name: "Close collaboration" }));
    await user.click(
      within(screen.getByRole("dialog")).getByRole("button", {
        name: "Close collaboration",
      })
    );

    await waitFor(() => {
      expect(core.sent).toContainEqual([
        "tasks.setStatus",
        {
          group: "g_collab_host",
          conversation: "cnv_host_close",
          status: "cancelled",
          version: 99,
        },
      ]);
      expect(readPeopleChats()).toEqual([]);
    });
  });
});
