import type { ChatMessage } from "@comma/core/chat";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import userEvent from "@testing-library/user-event";
import type { ReactNode } from "react";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { expect, it, vi } from "vitest";
import {
  InlineTaskLinkAdapterProvider,
  routeInlineTaskLinkAdapter,
} from "../../thread/inline/MessageInlineElements";
import { ThreadUserAvatarContext } from "../../thread/threadContexts";
import { ChatTaskCards, ChatTaskCardsContext } from "../chatTaskCards";
import { MessageTaskCards } from "../MessageTaskCards";

function taskMessage(
  titles: readonly string[],
  status = "in_progress",
  kind: "inline" | "ref" = "inline"
): ChatMessage {
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: 1,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId: "reply",
    parts:
      kind === "inline"
        ? titles.map((title, index) => ({
            kind: "inline-task",
            task: {
              conversationId: `cnv_${index}`,
              status,
              title,
              unavailable: false,
            },
          }))
        : [],
    refs:
      kind === "ref"
        ? titles.map((title, index) => ({
            conversationId: `cnv_${index}`,
            kind: "agent_task" as const,
            status,
            title,
          }))
        : [],
    role: "assistant",
    source: "server",
    status: "completed",
    text: "",
  };
}

function personMessage(messageId: string): ChatMessage {
  return { ...taskMessage([]), messageId, role: "user" };
}

async function renderCards(message: ChatMessage, later: readonly ChatMessage[] = []) {
  const core = createScriptedCore();
  const cards = new ChatTaskCards();
  cards.update([message, ...later], true);
  renderWithRouter(
    core.wrap(
      <ChatTaskCardsContext.Provider value={cards}>
        <MessageTaskCards groupId="grp_1" message={message} workspaceId="wsp_1" />
      </ChatTaskCardsContext.Provider>
    )
  );
  await flush();
}

it("shows the Task card under a reply that created one Task", async () => {
  await renderCards(taskMessage(["Deploy report"]));

  const card = screen.getByTestId("chat-task-card-cnv_0");
  expect(card).toHaveTextContent("Deploy report");
  expect(card).toHaveAttribute("href", "/tasks/wsp_1/grp_1/cnv_0");
});

it("keeps a finished Task's full card even after the person has written twice since", async () => {
  await renderCards(taskMessage(["Deploy report"], "completed"), [
    personMessage("ask-1"),
    personMessage("ask-2"),
  ]);

  const card = screen.getByTestId("chat-task-card-cnv_0");
  expect(card).toHaveTextContent("Deploy report");
  expect(card.querySelector('[data-slot="task-card-footer"]')).not.toBeNull();
  expect(card).toHaveAttribute("href", "/tasks/wsp_1/grp_1/cnv_0");
});

it("shows two Task cards when a reply outputs two Tasks", async () => {
  await renderCards(taskMessage(["Alpha", "Beta"]));

  const container = screen.getByTestId("chat-task-cards");
  expect(container).toHaveAttribute("data-mode", "cards");
  expect(screen.getByTestId("chat-task-card-cnv_0")).toHaveTextContent("Alpha");
  expect(screen.getByTestId("chat-task-card-cnv_1")).toHaveTextContent("Beta");
});

it("renders a compact list view with model mark, user avatar, no timestamp, and hover preview card when a reply outputs more than two Tasks", async () => {
  const sampleSummaries = [
    {
      id: "cnv_0",
      group_id: "grp_1",
      kind: "agent_task" as const,
      status: "active",
      status_bucket: "in_progress" as const,
      status_failed: false,
      title: "Alpha",
      updated_at: Date.UTC(2026, 11, 5, 10, 0),
      labels: [],
      model: { kind: "catalog" as const, name: "Claude Opus 4.6", vendor: "anthropic" },
    },
    {
      id: "cnv_1",
      group_id: "grp_1",
      kind: "agent_task" as const,
      status: "ready_for_review",
      status_bucket: "needs_review" as const,
      status_failed: false,
      title: "Beta",
      updated_at: Date.UTC(2026, 11, 5, 9, 0),
      labels: [],
      model: { kind: "catalog" as const, name: "GPT-5.4", vendor: "openai" },
    },
    {
      id: "cnv_2",
      group_id: "grp_1",
      kind: "agent_task" as const,
      status: "completed",
      status_bucket: "done" as const,
      status_failed: false,
      title: "Gamma",
      updated_at: Date.UTC(2026, 11, 4, 18, 0),
      labels: [],
      model: { kind: "platform" as const },
    },
    {
      id: "cnv_3",
      group_id: "grp_1",
      kind: "agent_task" as const,
      status: "completed",
      status_bucket: "done" as const,
      status_failed: false,
      title: "Delta",
      updated_at: Date.UTC(2026, 11, 4, 12, 0),
      labels: [],
      model: {
        kind: "runtime" as const,
        provider: "claude",
        name: "Claude Sonnet 4.6",
        vendor: "anthropic",
      },
    },
  ];
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "taskSummaries") {
        const requested = String(topic.ids ?? "")
          .split(",")
          .filter(Boolean);
        return {
          pending: false,
          summaries:
            requested.length > 0
              ? sampleSummaries.filter((summary) => requested.includes(summary.id))
              : sampleSummaries,
        };
      }
      return undefined;
    },
  });
  const msg = taskMessage(["Alpha", "Beta", "Gamma", "Delta"], "completed", "ref");
  const cards = new ChatTaskCards();
  cards.update([msg], true);
  renderWithRouter(
    core.wrap(
      <ThreadUserAvatarContext.Provider
        value={{
          currentUserAlias: true,
          displayName: "Lin Chen",
          email: "lin@example.com",
        }}
      >
        <ChatTaskCardsContext.Provider value={cards}>
          <MessageTaskCards groupId="grp_1" message={msg} workspaceId="wsp_1" />
        </ChatTaskCardsContext.Provider>
      </ThreadUserAvatarContext.Provider>
    )
  );
  await flush();

  const container = screen.getByTestId("chat-task-cards");
  expect(container).toHaveAttribute("data-mode", "list");
  const list = screen.getByTestId("chat-task-list");
  expect(within(list).getAllByRole("listitem")).toHaveLength(4);

  const firstRow = screen.getByTestId("chat-task-list-item-cnv_0");
  expect(firstRow).toHaveTextContent("Alpha");
  expect(firstRow).toHaveAttribute("href", "/tasks/wsp_1/grp_1/cnv_0");
  // Model logo only (no model text), user avatar shown, no date/time shown.
  const modelMark = within(firstRow).getByTestId("chat-task-list-model");
  expect(modelMark).toHaveAttribute("aria-label", "Claude Opus 4.6");
  expect(modelMark.textContent).toBe("");
  expect(
    firstRow.querySelector('.comma-worker-model-mark[data-model-vendor="anthropic"]')
  ).not.toBeNull();
  expect(within(firstRow).getByTestId("chat-task-list-avatar")).not.toBeNull();
  expect(firstRow.querySelector('[data-slot="task-compact-list-tail"]')).toBeNull();
  expect(firstRow.textContent).not.toMatch(/Claude Opus|Dec 5/);

  // Hovering a row opens the TaskSummaryCard preview inside a HoverCard.
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  setInteractionModality("pointer");
  await user.hover(firstRow);
  await advance(200);
  const hoverCard = screen.getByRole("tooltip");
  expect(hoverCard.querySelector('[data-slot="task-card"]')).not.toBeNull();
  expect(hoverCard).toHaveTextContent("Alpha");
});

it("shows a dedicated Comma App placeholder while building and skips it when cancelled without a deploy", async () => {
  const core = createScriptedCore({
    values(query) {
      if (query.topic === "taskSummaries") {
        return {
          status: "ready",
          summaries: [
            {
              id: "cnv_0",
              group_id: "grp_1",
              title: "Sketchpad Task",
              status: "active",
              kind: "agent_task",
              mini_app: { app_id: "app_sketch", name: "Sketchpad" },
            },
            {
              id: "cnv_1",
              group_id: "grp_1",
              title: "Cancelled App Task",
              status: "cancelled",
              kind: "agent_task",
              mini_app: { app_id: "app_cancelled", name: "Cancelled App" },
            },
          ],
        };
      }
      return undefined;
    },
  });
  const msg = taskMessage(["Sketchpad Task", "Cancelled App Task"], "active", "ref");
  const cards = new ChatTaskCards();
  cards.update([msg], true);
  renderWithRouter(
    core.wrap(
      <ChatTaskCardsContext.Provider value={cards}>
        <MessageTaskCards groupId="grp_1" message={msg} workspaceId="wsp_1" />
      </ChatTaskCardsContext.Provider>
    )
  );
  await flush();

  expect(screen.getByTestId("chat-task-card-cnv_0")).toBeInTheDocument();
  const placeholder = screen.getByTestId("chat-mini-app-placeholder-cnv_0");
  expect(placeholder).toHaveAttribute("href", "/tasks/wsp_1/grp_1/cnv_0");
  expect(within(placeholder).getByTestId("mini-app-building-card")).toHaveTextContent(
    "Sketchpad"
  );
  // Cancelled build Task without a deployed version never shows a spinning placeholder.
  expect(screen.queryByTestId("chat-mini-app-placeholder-cnv_1")).toBeNull();
});

function renderWithRouter(element: ReactNode) {
  const rootRoute = createRootRoute({ component: Outlet });
  const sourceRoute = createRoute({
    component: () => element,
    getParentRoute: () => rootRoute,
    path: "/",
  });
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: rootRoute.addChildren([sourceRoute]),
  });
  return render(
    <InlineTaskLinkAdapterProvider adapter={routeInlineTaskLinkAdapter}>
      <RouterProvider router={router} />
    </InlineTaskLinkAdapterProvider>
  );
}
