import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import type { ChatMessage, ConversationChannelState } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import { initializeCommaI18n } from "@comma/i18n";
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
import type { ReactElement } from "react";
import { afterEach, beforeAll, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { fixedDraftSource } from "../../../../composer/conversationDraft";
import {
  ConversationView,
  type ConversationViewActions,
} from "../../../../conversation/ConversationView";

beforeAll(() => {
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  cleanup();
  document.body.style.margin = "";
  document.body.replaceChildren();
});

function makeMessage(
  id: string,
  text: string,
  createdAt: number,
  options?: { actorRole?: "router" | "worker"; parsed?: boolean }
): ChatMessage {
  const parts: ChatMessage["parts"] = [{ kind: "markdown", text }];
  return {
    actorRole: options?.actorRole,
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    markdown:
      options?.parsed === false
        ? undefined
        : (messageMarkdown(parts) as ChatMessage["markdown"]),
    messageId: id,
    parts,
    refs: [],
    role: "assistant",
    source: "server",
    status: "completed",
    text,
  };
}

function makeState(messages: ChatMessage[]): ConversationChannelState {
  return {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    connection: "live",
    conversation: {
      id: "cnv_table_layout",
      group_id: "grp_1",
      kind: "agent_task",
      title: "Table layout check",
      status: "completed",
    },
    draft: "",
    draftAttachments: [],
    errorKind: undefined,
    lastBackoffMs: 0,
    messages,
    pending: [],
    participantStatus: undefined,
    serverMessages: messages,
    status: "ready",
    syncWarning: undefined,
  };
}

function makeActions(): ConversationViewActions {
  return {
    attachFiles: vi.fn(),
    discard: vi.fn(),
    refresh: vi.fn(),
    removeAttachment: vi.fn(),
    retry: vi.fn(),
    retryAttachment: vi.fn(),
    send: vi.fn(),
    setDraft: vi.fn(),
  };
}

async function renderConversation(messages: ChatMessage[]) {
  document.body.style.margin = "0";
  await page.viewport(1000, 900);
  const core = createScriptedCore();
  const ui: ReactElement = (
    <div style={{ display: "flex", flexDirection: "column", height: 900, width: 1000 }}>
      <ConversationView
        actions={makeActions()}
        conversationId="cnv_table_layout"
        draftSource={fixedDraftSource("")}
        groupId="grp_1"
        live
        state={makeState(messages)}
        surfaceActive
        variant="route"
        workspaceId="wsp_1"
      />
    </div>
  );
  const rootRoute = createRootRoute({ component: Outlet });
  const indexRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: () => ui,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([indexRoute]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  await router.load();
  return render(core.wrap(<RouterProvider router={router} />));
}

it("sizes chat tables by content up to full width with proportional columns and no bubble shell", async () => {
  const longProse =
    "This introductory sentence is intentionally long enough to wrap past the six hundred pixel agent bubble cap so the test verifies prose bubbles remain bounded while dense tables expand.";
  const tableReply = [
    longProse,
    "",
    "| Item | Status | Details |",
    "| --- | --- | --- |",
    "| `Scheduler.CycleTimerTest` | Fixed | PR #412 merged, switched to a deterministic virtual clock instead of polling |",
    "| `SyncEngine.RetryQueueTest` | Open | PR #418 covers retry-after boundary branches and stale queue recovery |",
    "",
    "Closing prose bubble.",
  ].join("\n");

  const tableLastReply = [
    "Final table reply:",
    "",
    "| Target | Version |",
    "| --- | --- |",
    "| Web | `v2.14.0` |",
  ].join("\n");

  const view = await renderConversation([
    makeMessage("msg_mixed", tableReply, Date.UTC(2026, 10, 28, 9, 0, 0), {
      actorRole: "worker",
    }),
    makeMessage("msg_tail", tableLastReply, Date.UTC(2026, 10, 28, 9, 1, 0), {
      actorRole: "router",
      parsed: false,
    }),
  ]);

  const rows = [
    ...view.container.querySelectorAll<HTMLElement>(".comma-chat-message-assistant"),
  ];
  expect(rows).toHaveLength(2);
  expect(rows[0]!.dataset.table).toBe("true");
  expect(rows[1]!.dataset.table).toBe("true");

  const composer = view.container
    .querySelector<HTMLElement>(".comma-chat-composer")!
    .getBoundingClientRect();
  const body = rows[0]!.querySelector<HTMLElement>(
    ".comma-chat-assistant-response-body"
  )!;
  const bodyRect = body.getBoundingClientRect();
  const proseBubble = rows[0]!.querySelector<HTMLElement>(
    '.markdown-stream-bubble[data-kind="prose"]'
  )!;
  const tableBubble = rows[0]!.querySelector<HTMLElement>(
    '.markdown-stream-bubble[data-kind="table"]'
  )!;
  const tableSurface = tableBubble.querySelector<HTMLElement>(
    ".markdown-stream-table"
  )!;
  const tableHead = tableBubble.querySelector<HTMLElement>("thead")!;
  const headerCells = [...tableHead.querySelectorAll<HTMLElement>("th")];
  const actions = rows[0]!.querySelector<HTMLElement>(".comma-chat-message-actions")!;

  // Dense table expands past 600px up to the full response body width (676px inside the 712px
  // composer column), while prose bubbles in the same reply stay capped at 600px.
  expect(Math.round(proseBubble.getBoundingClientRect().width)).toBeLessThanOrEqual(
    600
  );
  expect(Math.round(tableBubble.getBoundingClientRect().width)).toBe(
    Math.round(bodyRect.width)
  );
  expect(tableBubble.getBoundingClientRect().width).toBeGreaterThan(600);
  expect(actions.getBoundingClientRect().right).toBeLessThanOrEqual(composer.right + 1);

  // Columns size proportionally to content: the short Status column stays compact and
  // single-line instead of claiming an equal one-third share away from the longer Details column.
  const statusWidth = headerCells[1]!.getBoundingClientRect().width;
  const detailsWidth = headerCells[2]!.getBoundingClientRect().width;
  expect(statusWidth).toBeLessThan(120);
  expect(detailsWidth).toBeGreaterThan(statusWidth * 2);
  const firstStatusCell = tableBubble.querySelector<HTMLElement>(
    "tbody tr:first-child td:nth-child(2)"
  )!;
  const statusSpan = firstStatusCell.querySelector<HTMLElement>("span")!;
  expect(statusSpan.getBoundingClientRect().height).toBeLessThanOrEqual(24);

  // Table keeps its own bordered card (12px radius, 0.5px border, header tint)
  // without a chat bubble shell (transparent wrapper, 0px wrapper radius, no 20px bubble radius).
  const bubbleStyle = getComputedStyle(tableBubble);
  const surfaceStyle = getComputedStyle(tableSurface);
  const headStyle = getComputedStyle(tableHead);
  expect(bubbleStyle.backgroundColor).toBe("rgba(0, 0, 0, 0)");
  expect(bubbleStyle.borderRadius).toBe("0px");
  expect(parseFloat(surfaceStyle.borderTopWidth)).toBeGreaterThan(0);
  expect(surfaceStyle.borderRadius).toBe("12px");
  expect(headStyle.backgroundColor).not.toBe("rgba(0, 0, 0, 0)");

  // Compact table stays naturally sized instead of stretching empty space across the full row,
  // and renders no speech-bubble tail even as the last slot of a tailed reply.
  rows[1]!.setAttribute("data-bubble-tail", "left");
  const tailTableBubble = rows[1]!.querySelector<HTMLElement>(
    '.markdown-stream-bubble[data-kind="table"][data-last-slot]'
  )!;
  expect(tailTableBubble).not.toBeNull();
  expect(tailTableBubble.getBoundingClientRect().width).toBeLessThan(400);
  expect(getComputedStyle(tailTableBubble, "::before").content).toBe("none");
});
