import type { ChatThreadSummary } from "@comma/chat-contract";
import { idleConversationChannelState, type ChatMessage } from "@comma/core/chat";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, cleanup, render, screen, waitFor } from "@comma/test-utils/render";
import { createScriptedCore, resolvedWorkspace } from "@comma/test-utils/scripted-core";
import { testEpoch } from "@comma/test-utils/test-clock";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import userEvent from "@testing-library/user-event";
import { useEffect } from "react";
import { afterEach, describe, expect, it } from "vitest";
import {
  createTestCommaAuthValue,
  testProductLease,
} from "../../../../test/productInboxProjectionHarness";
import { CommaAuthContext } from "../../../auth-context";
import { ChatProvider, useChatRegistry } from "../../../chat/ChatProvider";
import { InboxNoSelection } from "../../InboxRoute";
import { resetInboxSectionForTests, setInboxSection } from "../inboxSection";
import { InboxThreadRoute } from "../InboxThreads";
import { RouterThreadsOn } from "../../../../test/routerThreadsOn";

afterEach(() => {
  cleanup();
  resetInboxSectionForTests();
  activeWorkspace = "wsp_1";
});

const target = {
  conversationId: "cnv_router",
  groupId: "grp_wsp_1",
  workspaceId: "wsp_1",
};

const summary: ChatThreadSummary = {
  hasPendingCard: true,
  lastReplyAt: testEpoch,
  lastReplyMessageId: "msg_question",
  lastReplySeq: 9,
  muted: false,
  participants: [{ actorType: "agent", authorName: "Comma" }],
  readSeq: 9,
  replyCount: 1,
  rootMessageId: "msg_root",
  rootSeq: 1,
  unread: false,
};

const base = {
  attachments: [],
  createdAt: testEpoch,
  delivery: "sent",
  refs: [],
  source: "server",
  threadRootMessageId: "msg_root",
} satisfies Partial<ChatMessage>;

const root: ChatMessage = {
  ...base,
  messageId: "msg_root",
  role: "user",
  text: "Two meetings clash on Friday.",
};

const question: ChatMessage = {
  ...base,
  messageId: "msg_question",
  parts: [
    {
      kind: "question",
      messageId: "msg_question",
      prompt: "How should the two meetings be handled?",
      choices: [
        { id: "c1", label: "Move the sync to Thursday", recommended: true },
        { id: "c2", label: "Attend both" },
      ],
      multiSelect: false,
      allowOther: false,
      state: { status: "open" },
    },
  ],
  role: "assistant",
  text: "",
};

let activeWorkspace = target.workspaceId;

/** Home's Router chat of the workspace the app works in (each workspace's chat session remembers its own). */
function RememberRouterChat() {
  const registry = useChatRegistry();
  useEffect(() => {
    registry.rememberHomeConversationTarget(
      activeWorkspace,
      `grp_${activeWorkspace}`,
      target.conversationId
    );
  }, [registry]);
  return null;
}

function renderThread() {
  installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
  const auth = createTestCommaAuthValue();
  const core = createScriptedCore({
    values: (topic) => {
      switch (topic.topic) {
        case "workspace":
          return resolvedWorkspace(activeWorkspace);
        case "routerThreads":
          return {
            hasMore: false,
            items: [summary],
            loadingMore: false,
            nextCursor: null,
            status: "ready",
            threadsIndexed: true,
            threadsReadAllSeq: 0,
            unreadThreadCount: 0,
          };
        case "routerThreadMessages":
          return {
            draft: "",
            hasOlder: false,
            loadingOlder: false,
            messages: [question],
            pending: [],
            root,
            status: "ready",
            summary,
          };
        case "agentRequests":
          return {
            requests: [
              {
                createdAt: testEpoch,
                expiresAt: testEpoch + 600_000,
                id: "cap_thread",
                oauth: {
                  alias: "github",
                  authorizationUrl: "https://github.com/login/oauth/authorize?state=s",
                  provider: "github",
                  reason: "The report reads Friday's issues from GitHub.",
                  scopes: ["repo"],
                },
                outcome: null,
                sourceMessageId: "msg_root",
                status: "pending",
                type: "oauth_authorization",
              },
              {
                createdAt: testEpoch,
                expiresAt: testEpoch + 600_000,
                id: "cap_chat",
                oauth: {
                  alias: "linear",
                  authorizationUrl: "https://linear.app/oauth/authorize?state=s",
                  provider: "linear",
                  reason: "A turn of the chat, not of this thread.",
                  scopes: ["read"],
                },
                outcome: null,
                sourceMessageId: "msg_elsewhere",
                status: "pending",
                type: "oauth_authorization",
              },
            ],
          };
        case "chatView":
          return {
            session: {
              audience: testProductLease.audience,
              sessionId: testProductLease.sessionId,
            },
            revision: 1,
            draftEpoch: 0,
            lease: { leaseId: "lease", subscriberId: "win_main:grp_wsp_1/cnv_router" },
            state: { ...idleConversationChannelState, status: "ready" },
          };
        default:
          return undefined;
      }
    },
    calls: (name) => (name === "chatView.answerQuestion" ? { revision: 2 } : null),
  });
  const rootRoute = createRootRoute({
    component: () => (
      <RouterThreadsOn>
        <CommaAuthContext.Provider value={auth}>
          <ChatProvider productLease={auth.productLease}>
            <RememberRouterChat />
            <Outlet />
          </ChatProvider>
        </CommaAuthContext.Provider>
      </RouterThreadsOn>
    ),
  });
  const threadRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox/thread/$rootMessageId",
    component: InboxThreadRoute,
  });
  const inboxRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox",
    component: () => <p data-testid="inbox-list" />,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([inboxRoute, threadRoute]),
    history: createMemoryHistory({ initialEntries: ["/inbox/thread/msg_root"] }),
  });
  render(core.wrap(<RouterProvider router={router} />));
  return { core, router };
}

describe("Inbox Threads", () => {
  it("answers a question card inside a thread through the Router chat", async () => {
    const { core } = renderThread();
    await userEvent.click(await screen.findByRole("radio", { name: /Attend both/ }));
    // The card's own Send, not the thread composer's "Send reply".
    await userEvent.click(screen.getByRole("button", { name: /^Send$/ }));
    await waitFor(() =>
      expect(core.sentTo("chatView.answerQuestion")).toEqual([
        expect.objectContaining({
          choiceIds: ["c2"],
          questionMessageId: "msg_question",
        }),
      ])
    );
  });

  it("shows the Agent's requests raised in the thread under the reply that owns them", async () => {
    renderThread();
    const reason = await screen.findByText(
      "The report reads Friday's issues from GitHub."
    );
    const card = reason.closest<HTMLElement>('[data-testid="agent-request-card"]');
    expect(card?.closest("article")?.dataset.messageId).toBe("msg_question");
    expect(screen.getAllByTestId("agent-request-card")).toHaveLength(1);
    expect(screen.queryByText("A turn of the chat, not of this thread.")).toBeNull();
  });

  it("lets the open thread go when the app switches to another workspace", async () => {
    const { core, router } = renderThread();
    await screen.findByRole("radio", { name: /Attend both/ });
    activeWorkspace = "wsp_2";
    await act(async () => {
      core.changed("workspace");
    });
    await waitFor(() => expect(router.state.location.pathname).toBe("/inbox"));
    expect(screen.queryByText("This thread is no longer available.")).toBeNull();
  });

  it("names what the list beside it would open when nothing is", () => {
    setInboxSection("threads");
    const { rerender } = render(<InboxNoSelection />);
    expect(screen.getByTestId("inbox-no-selection").textContent).toBe(
      "No thread selected"
    );
    setInboxSection("tasks");
    rerender(<InboxNoSelection />);
    expect(screen.getByTestId("inbox-no-selection").textContent).toBe(
      "No notification selected"
    );
  });
});
