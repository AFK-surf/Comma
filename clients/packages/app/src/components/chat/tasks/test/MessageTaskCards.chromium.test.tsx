import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { ChatMessage } from "@comma/core/chat";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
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
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { ConversationThread } from "../../thread/ConversationThread";
import {
  InlineTaskLinkAdapterProvider,
  routeInlineTaskLinkAdapter,
} from "../../thread/inline/MessageInlineElements";
import { ChatTaskCards, ChatTaskCardsContext } from "../chatTaskCards";

afterEach(cleanup);

const locale = initializeCommaI18n(["zh-CN"]);
const FIXED_UPDATED_AT = Date.UTC(2026, 11, 14, 9, 0);

function assistantMessageWithTasks(
  messageId: string,
  text: string,
  titles: readonly string[]
): ChatMessage {
  return {
    attachments: [],
    createdAt: FIXED_UPDATED_AT,
    delivery: "sent",
    messageId,
    actorRole: "router",
    parts: [
      { kind: "markdown", text },
      ...titles.map((title, index) => ({
        kind: "inline-task" as const,
        task: {
          conversationId: `cnv_${messageId}_${index}`,
          status: "in_progress",
          title,
          unavailable: false,
        },
      })),
    ],
    refs: [],
    role: "assistant",
    source: "server",
    status: "completed",
    text,
  };
}

function renderThread(messages: ChatMessage[], containerWidth = 760) {
  const summaries = messages.flatMap((msg) =>
    (msg.parts ?? [])
      .filter((part) => part.kind === "inline-task")
      .flatMap((part) => {
        const id = part.task.conversationId;
        if (!id) return [];
        return [
          {
            id,
            group_id: "grp_1",
            kind: "agent_task" as const,
            status: "active",
            status_bucket: "in_progress" as const,
            status_failed: false,
            title: part.task.title,
            updated_at: FIXED_UPDATED_AT,
            labels: [],
            model: { kind: "platform" as const },
          },
        ];
      })
  );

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
              ? summaries.filter((s) => requested.includes(s.id))
              : summaries,
        };
      }
      return undefined;
    },
  });

  const cards = new ChatTaskCards();
  cards.update(messages, true);

  const content: ReactNode = (
    <CommaI18nProvider locale={locale}>
      {core.wrap(
        <ChatTaskCardsContext.Provider value={cards}>
          <div
            data-testid="thread-host"
            style={{
              width: containerWidth,
              height: 760,
              margin: "0 auto",
              display: "flex",
              background: "var(--color-bg-primary)",
            }}
          >
            <ConversationThread
              defaultAssistantActorRole="router"
              groupId="grp_1"
              messages={messages}
              onDiscard={() => {}}
              onRetry={() => {}}
              workspaceId="wsp_1"
            />
          </div>
        </ChatTaskCardsContext.Provider>
      )}
    </CommaI18nProvider>
  );

  const rootRoute = createRootRoute({ component: Outlet });
  const indexRoute = createRoute({
    component: () => content,
    getParentRoute: () => rootRoute,
    path: "/",
  });
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: rootRoute.addChildren([indexRoute]),
  });

  return render(
    <InlineTaskLinkAdapterProvider adapter={routeInlineTaskLinkAdapter}>
      <RouterProvider router={router} />
    </InlineTaskLinkAdapterProvider>
  );
}

describe("MessageTaskCards layout geometry", () => {
  it("keeps a single task card at full 292px width even under a short assistant bubble", async () => {
    await page.viewport(960, 860);
    renderThread([
      assistantMessageWithTasks("m1", "在从消息拿图，拿到就发你：", ["取回界面截图"]),
    ]);

    const card = page.getByTestId("chat-task-card-cnv_m1_0");
    await expect.element(card).toBeVisible();

    const cardEl = document.querySelector<HTMLElement>(
      '[data-testid="chat-task-card-cnv_m1_0"]'
    )!;
    const width = cardEl.getBoundingClientRect().width;
    // Home tasks preferred width (300px) - 2 * spacing-xs (4px) = 292px.
    expect(width).toBeGreaterThanOrEqual(290);
    expect(width).toBeLessThanOrEqual(294);
  });

  it("keeps pair and compact list task cards wide under a short assistant bubble", async () => {
    await page.viewport(960, 860);
    renderThread([
      assistantMessageWithTasks("m2", "已启动：", ["任务一", "任务二"]),
      assistantMessageWithTasks("m3", "已启动：", ["任务 A", "任务 B", "任务 C"]),
    ]);

    await expect.element(page.getByTestId("chat-task-card-cnv_m2_0")).toBeVisible();
    await expect.element(page.getByTestId("chat-task-list")).toBeVisible();

    const containers = document.querySelectorAll<HTMLElement>(
      '[data-testid="chat-task-cards"]'
    );

    const pairEl = document.querySelector<HTMLElement>(
      '[data-testid="chat-task-cards"][data-count="2"]'
    )!;
    const listEl = document.querySelector<HTMLElement>(
      '[data-testid="chat-task-cards"][data-mode="list"]'
    )!;
    expect(containers.length).toBe(2);
    // Assistant response body caps at 600px inside a 760px thread.
    expect(pairEl.getBoundingClientRect().width).toBeGreaterThanOrEqual(590);
    expect(listEl.getBoundingClientRect().width).toBeGreaterThanOrEqual(590);
  });

  it("clamps task cards without overflowing in a narrow container", async () => {
    await page.viewport(420, 760);
    renderThread([assistantMessageWithTasks("m4", "好的：", ["取回界面截图"])], 280);

    const card = page.getByTestId("chat-task-card-cnv_m4_0");
    await expect.element(card).toBeVisible();

    const hostRect = document
      .querySelector<HTMLElement>('[data-testid="thread-host"]')!
      .getBoundingClientRect();
    const cardRect = document
      .querySelector<HTMLElement>('[data-testid="chat-task-card-cnv_m4_0"]')!
      .getBoundingClientRect();
    expect(cardRect.right).toBeLessThanOrEqual(hostRect.right + 1);
    expect(cardRect.width).toBeLessThan(280);
  });
});
