import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { ChatThreadSummary } from "@comma/chat-contract";
import type { ProductInboxItem } from "@comma/core-client";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { createScriptedCore, resolvedWorkspace } from "@comma/test-utils/scripted-core";
import { testEpoch } from "@comma/test-utils/test-clock";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, describe, expect, it } from "vitest";
import { commands, userEvent } from "vitest/browser";
import { useRouterThreadActions } from "../../router-threads/useRouterThreads";
import { RouteSplit } from "../../shell/RouteSplit";
import { commaInboxConversationRailWidth } from "../../shellGeometry";
import { groupInboxItems } from "../InboxGroup";
import { InboxList, inboxThreadEntry, type InboxListEntry } from "../InboxList";
import { InboxThreadRow } from "../threads/InboxThreads";

afterEach(cleanup);

const target = { conversationId: "cnv_router", groupId: "grp_1", workspaceId: "wsp_1" };

const task = (id: string, minutesAgo: number, more: Partial<ProductInboxItem> = {}) =>
  ({
    conversationId: id,
    groupId: target.groupId,
    id: `wsp_1:${id}`,
    kind: "agent_task",
    latestAgentText: "Drafted and waiting for review.",
    origin: "comma",
    source: "salix.conversation",
    status: "running",
    title: `Task ${id}`,
    updatedAt: testEpoch - minutesAgo * 60_000,
    workspaceId: target.workspaceId,
    workspaceName: "Personal",
    ...more,
  }) as ProductInboxItem;

const thread = (
  id: string,
  minutesAgo: number,
  more: Partial<ChatThreadSummary> = {}
) =>
  inboxThreadEntry({
    hasPendingCard: false,
    lastReplyAt: testEpoch - minutesAgo * 60_000,
    lastReplyMessageId: `${id}_reply`,
    lastReplyPreview: "Sounds good, scheduling it now.",
    lastReplySeq: 4,
    muted: false,
    participants: [{ actorType: "agent", authorName: "Comma" }],
    readSeq: 4,
    replyCount: 2,
    rootMessageId: id,
    rootPreview: "Can the build machines share one deploy key?",
    rootSeq: 1,
    unread: false,
    ...more,
  });

function Rows({ entries, split }: { entries: InboxListEntry[]; split: boolean }) {
  const actions = useRouterThreadActions(target);
  const list = (
    <InboxList
      groups={groupInboxItems(entries, "en", testEpoch)}
      label="Inbox"
      onDeleteItem={() => undefined}
      onMarkReadItem={() => undefined}
      onMarkUnreadItem={() => undefined}
      onOpenItem={() => undefined}
      renderRequest={() => null}
      renderThread={(row) => (
        <InboxThreadRow
          actions={actions}
          selected={false}
          summary={row.summary}
          target={target}
        />
      )}
      seenMarks={new Map()}
      selectedConversationId={undefined}
      unreadMarks={new Map()}
    />
  );
  if (split)
    return (
      <div style={{ display: "flex", width: 1200, height: 440 }}>
        <RouteSplit page="inbox" label="Inbox" canvasPage={null} sidebar={list}>
          <div />
        </RouteSplit>
      </div>
    );
  return (
    <aside
      style={{ display: "flex", height: 900, width: commaInboxConversationRailWidth }}
    >
      {list}
    </aside>
  );
}

/** Every kind of row, two lines and three, read and unread. */
const mixedRows = (): InboxListEntry[] => [
  // It started a Task: the row reads as any thread's.
  thread("root_task", 1, {
    lastReplyPreview: "Both build machines now share one key.",
    taskTitle: "Share one deploy key",
    unread: true,
  }),
  task("t_plain", 2),
  task("t_collab", 3, {
    latestCollabMessage: {
      userId: "usr_lin",
      userName: "Lin",
      text: "Can we ship Friday?",
    },
  }),
  // Read, and muted.
  thread("root_plain", 4, { muted: true }),
  // Made in a thread, waiting for review and not seen yet: unread, and a plain Task's two lines.
  task("t_from", 5, {
    originThreadPreview: "Turn Friday's meeting notes into a report",
    status: "needs_review",
  }),
  // Made in a thread, its Worker silent yet: a plain Task's two lines.
  task("t_bare", 6, {
    latestAgentText: "",
    originThreadPreview: "Send the invoices on Monday",
  }),
  thread("root_pending", 7, { hasPendingCard: true, unread: true }),
  task("t_last", 8),
];

/** The rows, rendered once the route has loaded. */
async function renderRows(entries: InboxListEntry[] = mixedRows(), split = false) {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspace" ? resolvedWorkspace(target.workspaceId) : undefined,
  });
  const rootRoute = createRootRoute({
    component: () => <Rows entries={entries} split={split} />,
  });
  const router = createRouter({
    routeTree: rootRoute,
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(
    core.wrap(
      <CommaI18nProvider>
        <RouterProvider router={router} />
      </CommaI18nProvider>
    )
  );
  // The route has rendered its rows once it has loaded.
  await act(() => router.load());
  expect(
    screen.getByText("Both build machines now share one key.")
  ).toBeInTheDocument();
  return entries;
}

// A row as it hovers: a thread's own row, a Task's link with its actions beside it.
const rowOf = (text: string) => {
  const li = [
    ...document.querySelectorAll<HTMLElement>('[data-testid="inbox-list"] > li'),
  ].find((item) => item.textContent?.includes(text))!;
  return (li.querySelector<HTMLElement>('[data-testid="inbox-thread-row"]') ??
    li.querySelector<HTMLElement>('[data-testid="inbox-item"]')!.parentElement)!;
};
const settled = (element: Element) => {
  // A spinner never ends: everything else settles.
  for (const animation of element.getAnimations({ subtree: true }))
    if (animation.effect?.getComputedTiming().endTime !== Infinity) animation.finish();
  return element;
};
const footerText = (row: HTMLElement) =>
  row
    .querySelector('[data-slot="inbox-item-footer"]')!
    .lastElementChild!.getBoundingClientRect();
const actions = (row: HTMLElement) =>
  row.querySelector('[data-testid$="-more"]')!.getBoundingClientRect();
const timeOf = (row: HTMLElement) =>
  getComputedStyle(settled(row.querySelector('[data-slot="inbox-item-time"] > span')!))
    .opacity;

/** Where each element the selector names starts. */
const lefts = (selector: string) =>
  [...document.querySelectorAll(selector)].map(
    (node) => node.getBoundingClientRect().left
  );

/** How opaque a row's avatar and lines are, once any fade has settled. */
const lines = (row: HTMLElement) => {
  const avatar = row.querySelector('[data-slot="inbox-item-avatar"]')!;
  return [avatar, avatar.nextElementSibling!].map((part) => {
    for (const animation of part.getAnimations()) animation.finish();
    return getComputedStyle(part).opacity;
  });
};

const transparent = "rgba(0, 0, 0, 0)";
const groundOf = (row: Element) => {
  for (const animation of row.getAnimations()) animation.finish();
  return getComputedStyle(row).backgroundColor;
};

describe("Inbox list rows", () => {
  it("places two- and three-line rows one under another, never over each other", async () => {
    const entries = await renderRows();
    const rows = [
      ...document.querySelectorAll<HTMLElement>('[data-testid="inbox-list"] > li'),
    ];
    expect(rows).toHaveLength(entries.length);
    // The one row over three lines (the Task together) sits among the two-line ones: the threads, the plain Tasks and
    // the Tasks made in a thread.
    expect(document.querySelectorAll('[data-slot="inbox-item-eyebrow"]')).toHaveLength(
      1
    );
    expect(document.querySelectorAll('[data-slot="inbox-item-footer"]')).toHaveLength(
      4
    );
    const boxes = rows
      .map((row) => row.getBoundingClientRect())
      .toSorted((a, b) => a.top - b.top);
    for (let i = 1; i < boxes.length; i++)
      expect(boxes[i - 1]!.bottom).toBeLessThanOrEqual(boxes[i]!.top + 0.5);
    for (const row of rows)
      expect(row.scrollWidth).toBeLessThanOrEqual(row.clientWidth);
  });

  it("keeps a footer clear of the row's actions, and the time of a row that keeps it on top", async () => {
    await renderRows();
    for (const text of [
      "Both build machines now share one key.",
      "Sounds good, scheduling it now.",
      "Can we ship Friday?",
    ]) {
      const row = rowOf(text);
      await userEvent.hover(row);
      expect(footerText(row).right).toBeLessThanOrEqual(actions(row).left);
      // The actions sit level with the footer they keep clear of.
      const footer = row
        .querySelector('[data-slot="inbox-item-footer"]')!
        .getBoundingClientRect();
      const button = actions(row);
      expect(
        Math.abs(footer.top + footer.height / 2 - (button.top + button.height / 2))
      ).toBeLessThanOrEqual(1);
    }
    // A row of three lines keeps its time on its first line: hovering leaves it.
    expect(timeOf(rowOf("Can we ship Friday?"))).toBe("1");
    // A two-line row's time sits where its actions show: it makes way, a Task made in a thread's and a thread's (muted
    // too) as well.
    for (const text of [
      "Task t_plain",
      "Task t_bare",
      "Both build machines now share one key.",
      "Sounds good, scheduling it now.",
    ]) {
      const plain = rowOf(text);
      await userEvent.hover(plain);
      expect(timeOf(plain)).toBe("0");
      await userEvent.unhover(plain);
      expect(timeOf(plain)).toBe("1");
    }

    // With its menu open, the footer still keeps clear.
    const threadRow = rowOf("Both build machines now share one key.");
    await userEvent.click(
      threadRow.querySelector<HTMLElement>('[data-testid$="-more"]')!
    );
    await userEvent.unhover(threadRow);
    expect(footerText(threadRow).right).toBeLessThanOrEqual(actions(threadRow).left);
    expect(timeOf(threadRow)).toBe("0");
  });

  it("reads a thread in two lines, as high as a Task's: its latest reply over where it is, the time beside that", async () => {
    await renderRows();
    const threads = [
      ...document.querySelectorAll<HTMLElement>('[data-testid="inbox-thread-row"]'),
    ];
    expect(threads).toHaveLength(3);
    const plain = rowOf("Task t_plain")
      .querySelector('[data-slot="inbox-item"]')!
      .getBoundingClientRect();
    const plainTime = rowOf("Task t_plain")
      .querySelector('[data-slot="inbox-item-time"]')!
      .getBoundingClientRect();
    for (const threadRow of threads) {
      // No reply count, seen or read out.
      expect(threadRow.textContent).not.toMatch(/repl/i);
      expect(threadRow.querySelector("a")!.getAttribute("aria-label")).not.toMatch(
        /repl/i
      );
      expect(threadRow.querySelector('[data-slot="inbox-item-eyebrow"]')).toBeNull();
      const item = threadRow.querySelector('[data-slot="inbox-item"]')!;
      const box = item.getBoundingClientRect();
      expect(Math.abs(box.height - plain.height)).toBeLessThanOrEqual(0.5);
      // The avatar sits centred on the two lines.
      const avatar = item
        .querySelector('[data-slot="inbox-item-avatar"]')!
        .getBoundingClientRect();
      expect(
        Math.abs(avatar.top + avatar.height / 2 - (box.top + box.height / 2))
      ).toBeLessThanOrEqual(0.5);
      // The time ends the second line, at a Task's time's edge, level with where the thread is.
      const time = item
        .querySelector('[data-slot="inbox-item-time"]')!
        .getBoundingClientRect();
      const footer = item
        .querySelector('[data-slot="inbox-item-footer"]')!
        .getBoundingClientRect();
      const title = item
        .querySelector('[data-slot="task-list-item-title"]')!
        .getBoundingClientRect();
      expect(Math.abs(time.right - plainTime.right)).toBeLessThanOrEqual(0.5);
      expect(
        Math.abs(time.top - plainTime.top - (box.top - plain.top))
      ).toBeLessThanOrEqual(0.5);
      expect(time.top).toBeGreaterThanOrEqual(title.bottom);
      expect(
        Math.abs(time.top + time.height / 2 - (footer.top + footer.height / 2))
      ).toBeLessThanOrEqual(1);
    }
  });

  it("lines the avatars up with the day's heading, every line after them on one edge, the unread dot just before the title", async () => {
    await renderRows();
    for (const row of document.querySelectorAll('[data-slot="inbox-item"]'))
      settled(row);
    const heading = document.querySelector('[data-testid="inbox-list"] h2')!;
    const words = document.createRange();
    words.selectNodeContents(heading);
    const day = words.getBoundingClientRect().left;
    const avatars = lefts('[data-slot="inbox-item-avatar"]');
    expect(avatars).toHaveLength(8);
    for (const left of avatars) expect(Math.abs(left - day)).toBeLessThanOrEqual(0.5);

    const rows = [
      ...document.querySelectorAll<HTMLElement>('[data-slot="inbox-item"]'),
    ];
    const unread = rows.filter((row) => row.dataset.unread === "true");
    expect(unread).toHaveLength(3);
    const text = [
      ...document.querySelectorAll(
        [
          '[data-slot="inbox-item-eyebrow"]',
          '[data-slot="inbox-item-subtitle"]',
          '[data-slot="inbox-item-footer"]',
        ].join(", ")
      ),
      ...rows
        .filter((row) => row.dataset.unread !== "true")
        .map((row) => row.querySelector('[data-slot="task-list-item-title"]')!),
    ].map((node) => node.getBoundingClientRect().left);
    expect(text).toHaveLength(14);
    for (const left of text) expect(Math.abs(left - text[0]!)).toBeLessThanOrEqual(0.5);
    // Past the avatar and its gap.
    expect(text[0]! - avatars[0]!).toBeCloseTo(32 + 12, 0);

    for (const row of unread) {
      const avatar = row
        .querySelector('[data-slot="inbox-item-avatar"]')!
        .getBoundingClientRect();
      const dot = row
        .querySelector('[data-slot="task-list-item-dot"] span span')!
        .getBoundingClientRect();
      const title = row
        .querySelector('[data-slot="task-list-item-title"]')!
        .getBoundingClientRect();
      expect(dot.left).toBeGreaterThan(avatar.right);
      expect(Math.abs(dot.left - text[0]!)).toBeLessThanOrEqual(0.5);
      // The title steps aside for it, close behind.
      expect(dot.right).toBeLessThanOrEqual(title.left);
      expect(title.left - dot.right).toBeLessThanOrEqual(8);
      expect(
        Math.abs(dot.top + dot.height / 2 - (title.top + title.height / 2))
      ).toBeLessThanOrEqual(1);
    }
  });

  it("colours where a row comes from like the words that lead to it", async () => {
    await renderRows();
    const footers = [...document.querySelectorAll('[data-slot="inbox-item-footer"]')];
    expect(footers).toHaveLength(4);
    for (const footer of footers) {
      const colour = getComputedStyle(footer).color;
      for (const part of footer.querySelectorAll("*"))
        expect(getComputedStyle(part).color).toBe(colour);
    }
  });

  for (const dark of [false, true])
    it(`sets unread rows on a ground of their own, read ones on the page, every line at full strength${dark ? " (dark)" : ""}`, async () => {
      document.documentElement.classList.toggle("dark", dark);
      try {
        await renderRows();
        const rows = [
          ...document.querySelectorAll<HTMLElement>('[data-slot="inbox-item"]'),
        ];
        const unread = rows.filter((row) => row.dataset.unread === "true");
        expect(unread).toHaveLength(3);
        const ground = groundOf(unread[0]!);
        expect(ground).not.toBe(transparent);
        expect(ground).not.toBe(getComputedStyle(document.body).backgroundColor);
        for (const row of unread) expect(groundOf(row)).toBe(ground);
        const read = rows.filter((row) => row.dataset.unread !== "true");
        expect(read).toHaveLength(5);
        for (const row of read) expect(groundOf(row)).toBe(transparent);
        for (const row of rows) expect(lines(row)).toEqual(["1", "1"]);
        // Each row's ground stands apart from the next one's.
        const boxes = rows
          .map((row) => row.getBoundingClientRect())
          .toSorted((a, b) => a.top - b.top);
        for (let i = 1; i < boxes.length; i++)
          expect(boxes[i]!.top - boxes[i - 1]!.bottom).toBeGreaterThanOrEqual(2 - 0.5);

        // Hovered, an unread row takes the row's own hover ground.
        const hovered = rowOf("Both build machines now share one key.");
        await userEvent.hover(hovered);
        expect(groundOf(hovered.querySelector('[data-slot="inbox-item"]')!)).not.toBe(
          ground
        );
      } finally {
        document.documentElement.classList.remove("dark");
      }
    });

  for (const dark of [false, true])
    it(`draws Comma's mark in the page's ground on its ink${dark ? " (dark: black on white)" : " (black and white)"}`, async () => {
      document.documentElement.classList.toggle("dark", dark);
      try {
        await renderRows();
        // Every row but the Task together's, where who spoke shows instead.
        const marks = [
          ...document.querySelectorAll<HTMLElement>('[data-slot="inbox-item"]'),
        ]
          .filter((row) => !row.textContent?.includes("Can we ship Friday?"))
          .map(
            (row) =>
              row.querySelector<HTMLElement>(
                '[data-slot="inbox-item-avatar"] > span:first-child > *'
              )!
          );
        expect(marks).toHaveLength(7);
        const ink = tokenColour("--color-fg-primary");
        const ground = tokenColour("--color-bg-primary");
        for (const mark of marks) {
          expect(pixel(getComputedStyle(mark).backgroundColor)).toEqual(ink);
          expect(pixel(getComputedStyle(mark).color)).toEqual(ground);
        }
        // Dark mode turns it over: a light disc, a dark mark.
        const [disc, glyph] = [ink, ground].map(lightness);
        if (dark) {
          expect(disc).toBeGreaterThan(0.9);
          expect(glyph).toBeLessThan(0.1);
        } else {
          expect(disc).toBeLessThan(0.15);
          expect(glyph).toBeGreaterThan(0.95);
        }
      } finally {
        document.documentElement.classList.remove("dark");
      }
    });
});

/** A theme token's colour, as the page paints it. */
function tokenColour(token: string) {
  const probe = document.createElement("span");
  probe.style.color = `var(${token})`;
  document.body.append(probe);
  const colour = pixel(getComputedStyle(probe).color);
  probe.remove();
  return colour;
}

/** A CSS colour as one painted pixel: its red, green and blue. */
function pixel(colour: string) {
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 1;
  const context = canvas.getContext("2d")!;
  context.fillStyle = colour;
  context.fillRect(0, 0, 1, 1);
  return Array.from(context.getImageData(0, 0, 1, 1).data.subarray(0, 3));
}

const lightness = ([red, green, blue]: number[]) =>
  (0.2126 * red! + 0.7152 * green! + 0.0722 * blue!) / 255;

it("keeps the Inbox scrollbar at the divider and the rows inside the sidebar inset", async () => {
  await renderRows(
    [...mixedRows(), ...Array.from({ length: 32 }, (_, i) => task(String(i), i + 10))],
    true
  );
  const sidebar = screen.getByTestId("inbox-sidebar");
  const thumb = sidebar.querySelector<HTMLElement>('[data-slot="scroll-area-thumb"]')!;
  const viewport = screen.getByLabelText("Inbox", {
    selector: '[data-slot="scroll-area-viewport"]',
  });
  const edge = sidebar.getBoundingClientRect().right;
  const box = thumb.getBoundingClientRect();
  expect(box.height).toBeGreaterThan(0);
  const row = rowOf("Task t_plain").getBoundingClientRect();
  // The divider overlaps the sidebar. The thumb must drag even at its outer edge.
  const x = box.right - 1;
  const y = box.top + box.height / 2;
  await commands.mouseMove(x, y);
  expect(edge - box.right).toBe(2);
  expect(row.left - sidebar.getBoundingClientRect().left).toBe(4);
  expect(edge - row.right).toBe(12);
  await commands.mouseDown();
  await commands.mouseMove(x, y + 60, 4);
  await commands.mouseUp();
  expect(viewport.scrollTop).toBeGreaterThan(0);
  expect(sidebar.getBoundingClientRect().right).toBe(edge);
});
