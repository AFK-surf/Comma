import type { ChatMessage } from "@comma/core/chat";
import { flush } from "@comma/test-utils/fake-clock";
import { render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import type { ReactNode } from "react";
import { expect, it } from "vitest";
import {
  InlineTaskLinkAdapterProvider,
  routeInlineTaskLinkAdapter,
} from "../../thread/inline/MessageInlineElements";
import { ChatTaskCards, ChatTaskCardsContext } from "../chatTaskCards";
import { MessageTaskCards } from "../MessageTaskCards";

function taskMessage(titles: readonly string[], status = "in_progress"): ChatMessage {
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: 1,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId: "reply",
    parts: titles.map((title, index) => ({
      kind: "inline-task",
      task: {
        conversationId: `cnv_${index}`,
        status,
        title,
        unavailable: false,
      },
    })),
    refs: [],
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

it("keeps needs-review and archived Task cards visible in chat history", async () => {
  await renderCards(taskMessage(["Review report"], "ready_for_review"), [
    personMessage("ask-1"),
    personMessage("ask-2"),
  ]);

  const reviewCard = screen.getByTestId("chat-task-card-cnv_0");
  expect(reviewCard).toHaveTextContent("Review report");
  expect(reviewCard.querySelector('[data-slot="task-card-footer"]')).not.toBeNull();
  expect(reviewCard).toHaveAttribute("href", "/tasks/wsp_1/grp_1/cnv_0");
});

it("keeps an archived Task's full card visible and clickable in chat history", async () => {
  await renderCards(taskMessage(["Archived report"], "archived"), [
    personMessage("ask-1"),
    personMessage("ask-2"),
  ]);

  const archivedCard = screen.getByTestId("chat-task-card-cnv_0");
  expect(archivedCard).toHaveTextContent("Archived report");
  expect(archivedCard.querySelector('[data-slot="task-card-footer"]')).not.toBeNull();
  expect(archivedCard).toHaveAttribute("href", "/tasks/wsp_1/grp_1/cnv_0");
});

it("keeps a reply that names several Tasks to its inline chips", async () => {
  await renderCards(taskMessage(["Alpha", "Beta"]));

  expect(screen.queryByTestId("chat-task-cards")).toBeNull();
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
