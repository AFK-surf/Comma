import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import type { ProductInboxItem } from "@comma/core-client";
import { initializeCommaI18n } from "@comma/i18n";
import { act, cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { useState } from "react";
import { afterEach, beforeAll, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { InboxFiltersProvider } from "../filters/InboxFiltersState";
import { InboxList } from "../InboxList";

beforeAll(() => {
  initializeCommaI18n(["en"]);
});

afterEach(cleanup);

const item = (over: Partial<ProductInboxItem>): ProductInboxItem => ({
  id: "w1:c1",
  kind: "user_chat",
  source: "salix.conversation",
  workspaceId: "w1",
  workspaceName: "Acme",
  groupId: "grp_test",
  conversationId: "c1",
  title: "Kickoff sync",
  status: "open",
  updatedAt: 1_000,
  ...over,
});

const rects = () =>
  [...document.querySelectorAll<HTMLElement>('[data-slot="task-list-item"]')].map(
    (row) => row.getBoundingClientRect()
  );

/** Shows the items, and returns how to replace them the way a live update does. */
function show(items: ProductInboxItem[]) {
  const live: { replace?: (items: ProductInboxItem[]) => void } = {};
  const Rail = () => {
    const [shown, setShown] = useState(items);
    live.replace = setShown;
    return (
      <section
        data-testid="inbox-rail"
        className="comma-content flex h-[320px] w-[320px] flex-col bg-primary"
      >
        <InboxList
          groups={[{ key: "today", label: "Today", items: shown }]}
          renderRequest={() => null}
          onArchiveItem={() => undefined}
          onDeleteItem={() => undefined}
          onMarkReadItem={() => undefined}
          onMarkUnreadItem={() => undefined}
          onOpenItem={() => undefined}
          seenMarks={new Map()}
          selectedConversationId="c2"
          unreadMarks={new Map()}
          label="Inbox"
        />
      </section>
    );
  };
  const rootRoute = createRootRoute({ component: Outlet });
  const listRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: Rail,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([listRoute]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  const core = createScriptedCore({});
  render(
    core.wrap(
      <InboxFiltersProvider>
        <RouterProvider router={router} />
      </InboxFiltersProvider>
    )
  );
  return (next: ProductInboxItem[]) => act(() => live.replace?.(next));
}

it("keeps a 2px gap between rows with avatar or Loop chips, unclipped in narrow content", async () => {
  const items = [
    item({
      id: "w1:c1",
      conversationId: "c1",
      title: "Look at Comma's proactive replies",
      status: "running",
      origin: "task_request",
      requestedBy: { id: "u_px", name: "Pat Xu" },
    }),
    item({
      id: "w1:c2",
      conversationId: "c2",
      title: "https://example.com/project/1",
      status: "done",
      loop: {
        state: "active",
        cadence: { everyMinutes: 60 },
        startedAt: 1_000,
        wakeCount: 1,
      },
    }),
    item({ id: "w1:c3", conversationId: "c3", title: "Kickoff sync", status: "done" }),
  ];
  show(items);
  await expect.element(page.getByText("Kickoff sync")).toBeVisible();
  const rows = [
    ...document.querySelectorAll<HTMLElement>('[data-slot="task-list-item"]'),
  ].map((row) => row.getBoundingClientRect());
  expect(rows).toHaveLength(3);
  for (const row of rows) {
    expect(row.height).toBe(36);
  }
  for (let index = 1; index < rows.length; index++) {
    expect(rows[index]!.top - rows[index - 1]!.bottom).toBe(2);
  }
  const badgeSlots = [
    ...document.querySelectorAll<HTMLElement>('[data-slot="task-list-item-badges"]'),
  ];
  expect(badgeSlots).toHaveLength(2);
  for (const slot of badgeSlots) {
    expect(slot.offsetHeight).toBe(20);
    expect(getComputedStyle(slot).overflowY).toBe("visible");
  }
  expect(
    document.querySelector<HTMLElement>('[data-testid="inbox-item-request"]')
      ?.offsetHeight
  ).toBe(22);
  expect(
    document.querySelector<HTMLElement>('[data-testid="inbox-item-schedule"]')
      ?.offsetHeight
  ).toBe(22);
});

it("gives a Task with the latest Agent text a second line under its title, one line long, and keeps the gap to the next row", async () => {
  show([
    item({
      id: "w1:c1",
      conversationId: "c1",
      title: "Compare the three plans",
      status: "done",
      latestAgentText:
        "Team is the cheapest for a group of five, and Pro only pays off above twenty seats a month.",
    }),
    item({ id: "w1:c2", conversationId: "c2", title: "Kickoff sync", status: "done" }),
  ]);
  await expect.element(page.getByText("Kickoff sync")).toBeVisible();
  const [first, second] = [
    ...document.querySelectorAll<HTMLElement>('[data-slot="task-list-item"]'),
  ].map((row) => row.getBoundingClientRect());
  const subtitle = document.querySelector<HTMLElement>(
    '[data-slot="task-list-item-subtitle"]'
  )!;
  const title = document
    .querySelector<HTMLElement>('[data-slot="task-list-item-title"]')!
    .getBoundingClientRect();
  expect(subtitle.textContent).toContain("Team is the cheapest");
  // One truncated line (18px) and its 2px gap under the 36px row.
  expect(subtitle.getBoundingClientRect().height).toBe(18);
  expect(subtitle.scrollWidth).toBeGreaterThan(subtitle.clientWidth);
  expect(subtitle.getBoundingClientRect().top).toBeGreaterThanOrEqual(title.bottom);
  expect(first!.height).toBe(56);
  expect(second!.height).toBe(36);
  expect(second!.top - first!.bottom).toBe(2);
});

it("makes room for the second line when a shown Task gets its first Agent text, and keeps the title element", async () => {
  const task = item({
    id: "w1:c1",
    conversationId: "c1",
    title: "Compare the three plans",
    status: "running",
  });
  const next = item({
    id: "w1:c2",
    conversationId: "c2",
    title: "Kickoff sync",
    status: "done",
  });
  const replace = show([task, next]);
  await expect.element(page.getByText("Kickoff sync")).toBeVisible();
  const title = document.querySelector<HTMLElement>(
    '[data-slot="task-list-item-title"]'
  );
  expect(rects().map((row) => row.height)).toEqual([36, 36]);

  await replace([{ ...task, latestAgentText: "Team is the cheapest." }, next]);
  await expect.element(page.getByText("Team is the cheapest.")).toBeVisible();
  const [first, second] = rects();
  expect(first!.height).toBe(56);
  expect(second!.height).toBe(36);
  expect(second!.top - first!.bottom).toBe(2);
  expect(document.querySelector('[data-slot="task-list-item-title"]')).toBe(title);
});

it("reveals the More button on hover in the first-line tail slot and opens Archive task", async () => {
  await page.viewport(560, 360);
  show([
    item({
      id: "w1:c1",
      conversationId: "c1",
      kind: "agent_task",
      title: "Investigate agent empty reply",
      latestAgentText: "Worker timed out before returning a visible message.",
      status: "failed",
      updatedAt: 1_000,
      archiveAvailability: { allowed: true, reason: null },
      archiveVersion: 12,
    }),
    item({
      id: "w1:c2",
      conversationId: "c2",
      kind: "agent_task",
      title: "Redesign mobile navigation flow",
      latestAgentText: "Completed preview build and attached screenshots.",
      status: "needs_review",
      updatedAt: 1_000,
      archiveAvailability: { allowed: true, reason: null },
      archiveVersion: 11,
    }),
  ]);
  await expect.element(page.getByText("Investigate agent empty reply")).toBeVisible();

  const firstRow = document.querySelectorAll<HTMLElement>(
    '[data-slot="task-list-item"]'
  )[0]!;
  const moreButton = document.querySelectorAll<HTMLButtonElement>(
    '[data-testid="inbox-item-more"]'
  )[0]!;
  const titleRect = firstRow
    .querySelector<HTMLElement>('[data-slot="task-list-item-title"]')!
    .getBoundingClientRect();

  await userEvent.hover(firstRow);
  const buttonRect = moreButton.getBoundingClientRect();
  // Aligned vertically with the first-line title even on a two-line row.
  const titleMidY = (titleRect.top + titleRect.bottom) / 2;
  const buttonMidY = (buttonRect.top + buttonRect.bottom) / 2;
  expect(Math.abs(buttonMidY - titleMidY)).toBeLessThanOrEqual(1.5);
  expect(buttonRect.left).toBeGreaterThanOrEqual(titleRect.right + 4);

  await userEvent.click(moreButton);
  await expect
    .element(page.getByRole("menuitem", { name: "Archive task" }))
    .toBeVisible();
});
