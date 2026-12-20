import type { ChatThreadSummary } from "@comma/chat-contract";
import { idleConversationChannelState, type ChatMessage } from "@comma/core/chat";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import {
  createScriptedCore,
  delegateScriptedCore,
  resolvedWorkspace,
} from "@comma/test-utils/scripted-core";
import { CoreProvider } from "@comma/core-client";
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
import { useEffect, type ReactNode } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  createProductInboxProjectionHarness,
  createTestCommaAuthValue,
  testProductLease,
} from "../../../../test/productInboxProjectionHarness";
import { CommaAuthContext } from "../../../auth-context";
import { ChatProvider, useChatRegistry } from "../../../chat/ChatProvider";
import { CommaWebClientSettingsProvider } from "../../../commaClientSettings";
import { resetRouterThreadKeptUnreadForTests } from "../../../router-threads/useRouterThreads";
import { CommaAppShortcutsProvider } from "../../../shortcuts/commaAppShortcuts";
import { CommaCenterStatusProvider } from "../../../sidebar/CommaCenterStatusContext";
import { SidebarChrome } from "../../../sidebar/SidebarChrome";
import { InboxFiltersProvider } from "../../filters/InboxFiltersState";
import { InboxNoSelection, InboxWorkspace } from "../../InboxRoute";
import { resetInboxSectionForTests } from "../inboxSection";
import { InboxThreadRoute } from "../InboxThreads";
import { routerThreadsOnSettings } from "../../../../test/routerThreadsOn";

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  resetInboxSectionForTests();
  resetRouterThreadKeptUnreadForTests();
});

const target = {
  conversationId: "cnv_router",
  groupId: "grp_wsp_1",
  workspaceId: "wsp_1",
};

const thread = (
  rootMessageId: string,
  minutesAgo: number,
  text: string,
  overrides: Partial<ChatThreadSummary> = {}
) => ({
  root: {
    attachments: [],
    createdAt: testEpoch - minutesAgo * 60_000,
    delivery: "sent",
    messageId: rootMessageId,
    refs: [],
    role: "user",
    source: "server",
    text,
  } satisfies ChatMessage,
  summary: {
    hasPendingCard: false,
    lastReplyAt: testEpoch - minutesAgo * 60_000,
    lastReplyMessageId: `${rootMessageId}_reply`,
    lastReplyPreview: `Reply to ${text}`,
    lastReplySeq: 10,
    muted: false,
    participants: [{ actorType: "agent", authorName: "Comma" }],
    readSeq: 0,
    replyCount: 1,
    rootMessageId,
    rootPreview: text,
    rootSeq: 1,
    unread: true,
    ...overrides,
    // Read up to its latest reply exactly when it is not unread, as the core keeps it.
    ...(overrides.unread === false ? { readSeq: 10 } : {}),
  } satisfies ChatThreadSummary,
});

const defaultThreads = () => [
  thread("root_a", 1, "Can the build machines share one key?"),
  thread("root_b", 2, "Move Friday's sync"),
  thread("root_c", 3, "Draft the weekly report"),
];

function RememberRouterChat() {
  const registry = useChatRegistry();
  useEffect(() => {
    registry.rememberHomeConversationTarget(
      target.workspaceId,
      target.groupId,
      target.conversationId
    );
  }, [registry]);
  return null;
}

/** A Task in the Inbox: waiting for review (unread until seen) or under way (read). */
const task = (
  id: string,
  minutesAgo: number,
  title: string,
  {
    origin = "comma",
    status = "needs_review",
    ...more
  }: {
    origin?: string;
    status?: string;
    originThreadPreview?: string;
    latestCollabMessage?: { userId?: string; userName?: string; text: string };
    latestAgentText?: string;
  } = {}
) => ({
  ...more,
  conversationId: id,
  groupId: target.groupId,
  id: `wsp_1:${id}`,
  kind: "agent_task" as const,
  latestAgentText: more.latestAgentText ?? `About ${title}`,
  origin,
  source: "salix.conversation" as const,
  status,
  title,
  updatedAt: testEpoch - minutesAgo * 60_000,
  workspaceId: target.workspaceId,
  workspaceName: "Personal",
});

/**
 * The Inbox's Threads over a core that keeps each thread's read and muted state, as the core's list does: a
 * thread the filter no longer matches leaves it.
 */
function renderInbox({
  hasMoreThreads = false,
  rail,
  routerThreads = true,
  tasks = [],
  threads = defaultThreads(),
  threadsLoading = false,
}: {
  /** The core holds more pages of threads. */
  hasMoreThreads?: boolean;
  rail?: ReactNode;
  /** Router threads on (a Debug setting, off by default). */
  routerThreads?: boolean;
  tasks?: ReturnType<typeof task>[];
  threads?: ReturnType<typeof thread>[];
  /** The core has not read the threads yet. */
  threadsLoading?: boolean;
} = {}) {
  installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
  // The reader: their own messages in a Task together are theirs.
  const auth = {
    ...createTestCommaAuthValue(),
    userId: "usr_me",
    userDisplayName: "Ming",
  };
  const state = new Map<string, ChatThreadSummary>(
    threads.map(({ summary }) => [summary.rootMessageId, summary])
  );
  const unreadCount = () =>
    [...state.values()].filter((s) => s.unread && !s.muted).length;
  /** Each topic the UI asked the core to keep, by name. */
  const subscribed: string[] = [];
  const core = createScriptedCore({
    onSubscribe: (topic) => subscribed.push(String(topic.topic)),
    values: (topic) => {
      switch (topic.topic) {
        case "workspace":
          return resolvedWorkspace(target.workspaceId);
        case "routerThreads":
          if (threadsLoading) return undefined;
          return {
            hasMore: hasMoreThreads,
            items: threads
              .map(({ summary }) => state.get(summary.rootMessageId)!)
              .filter((s) => topic.unreadOnly !== "true" || s.unread)
              .filter(
                (s) =>
                  !topic.platform ||
                  (s.rootPlatformSource ?? "comma") === topic.platform
              ),
            loadingMore: false,
            nextCursor: null,
            status: "ready",
            threadsIndexed: true,
            threadsReadAllSeq: 0,
            unreadThreadCount: unreadCount(),
          };
        case "routerThreadMessages": {
          const shown = threads.find(
            ({ root }) => root.messageId === topic.rootMessageId
          );
          return shown
            ? {
                draft: "",
                hasOlder: false,
                loadingOlder: false,
                messages: [],
                pending: [],
                root: shown.root,
                status: "ready",
                summary: state.get(shown.root.messageId),
              }
            : undefined;
        }
        case "agentRequests":
          return { requests: [] };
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
    calls: (name, params) => {
      const p = params as { rootMessageId: string; unread?: true; muted?: boolean };
      const summary = state.get(p.rootMessageId);
      if (name === "routerThreads.markAllRead") {
        for (const [id, value] of state)
          state.set(id, { ...value, readSeq: value.lastReplySeq, unread: false });
        queueMicrotask(() => core.changed("routerThreads"));
        return { threadsReadAllSeq: 10, unreadThreadCount: 0 };
      }
      if (!summary) return null;
      if (name === "routerThreads.markRead")
        state.set(p.rootMessageId, {
          ...summary,
          readSeq: p.unread === true ? 0 : summary.lastReplySeq,
          unread: p.unread === true,
        });
      else if (name === "routerThreads.setMuted")
        state.set(p.rootMessageId, { ...summary, muted: p.muted === true });
      else return null;
      // The list and the open thread's own summary both follow, as the core's do.
      queueMicrotask(() => {
        core.changed("routerThreads");
        core.changed("routerThreadMessages");
      });
      const next = state.get(p.rootMessageId)!;
      return {
        muted: next.muted,
        readSeq: next.unread ? 0 : next.lastReplySeq,
        rootMessageId: p.rootMessageId,
        unread: next.unread,
        unreadThreadCount: unreadCount(),
      };
    },
  });
  const rootRoute = createRootRoute({
    component: () => (
      <CommaWebClientSettingsProvider
        initialSettings={
          routerThreads
            ? routerThreadsOnSettings
            : { ...routerThreadsOnSettings, routerThreadsEnabled: false }
        }
      >
        <CommaAuthContext.Provider value={auth}>
          <CommaAppShortcutsProvider>
            <CommaCenterStatusProvider>
              <ChatProvider productLease={auth.productLease}>
                <InboxFiltersProvider>
                  <RememberRouterChat />
                  {rail}
                  <InboxWorkspace>
                    <Outlet />
                  </InboxWorkspace>
                </InboxFiltersProvider>
              </ChatProvider>
            </CommaCenterStatusProvider>
          </CommaAppShortcutsProvider>
        </CommaAuthContext.Provider>
      </CommaWebClientSettingsProvider>
    ),
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([
      createRoute({
        getParentRoute: () => rootRoute,
        path: "/inbox",
        component: InboxNoSelection,
      }),
      createRoute({
        getParentRoute: () => rootRoute,
        path: "/inbox/$workspaceId/$groupId/$conversationId",
        component: () => null,
      }),
      createRoute({
        getParentRoute: () => rootRoute,
        path: "/inbox/thread/$rootMessageId",
        component: InboxThreadRoute,
      }),
    ]),
    history: createMemoryHistory({ initialEntries: ["/inbox"] }),
  });
  const projection = createProductInboxProjectionHarness({
    initial: {
      activeWorkspaceId: target.workspaceId,
      items: tasks,
      source: "live-sync",
    } as never,
  });
  delegateScriptedCore(projection.controller, core.client);
  render(
    <CoreProvider client={projection.controller}>
      <RouterProvider router={router} />
    </CoreProvider>
  );
  return { core, router, state, subscribed };
}

/** A thread's row in the list (its text shows in the thread beside it too). */
const rowOf = (text: string) =>
  screen
    .getAllByTestId("inbox-thread-row")
    .find((row) => row.textContent?.includes(text))!;

/** Every row the rail lists, in order: a Task's by its title, a thread's by its root. */
const listed = () =>
  [
    ...document.querySelectorAll<HTMLElement>(
      '[data-testid="inbox-item"], [data-testid="inbox-thread-row"]'
    ),
  ].map(
    (row) =>
      row.querySelector('[data-slot="inbox-item-title"]')?.textContent ??
      row.textContent ??
      ""
  );

/** Which of the rows these are, by a word of each. */
const order = (rows: string[]) =>
  rows.map((row) =>
    [
      "Can the build",
      "Rotate deploy",
      "Move Friday",
      "Weekly notes",
      "Draft the weekly",
    ].find((text) => row.includes(text))
  );

/** The Task row titled "Weekly notes". */
const taskRow = () =>
  screen
    .getAllByTestId("inbox-item")
    .find((row) => row.textContent?.includes("Weekly notes"))!;

/** A row's accessible name and the text it shows, by a word in it. */
const rowNamed = (text: string) =>
  screen.getAllByRole("link").find((link) => link.textContent?.includes(text))!;

describe("Inbox Threads list", () => {
  it("keeps the open thread in its place under Unread only, and M and K keep stepping", async () => {
    const { router } = renderInbox();
    await userEvent.click(await screen.findByRole("button", { name: "Unread only" }));
    await userEvent.click(rowOf("Move Friday's sync").querySelector("a")!);
    // Opening it reads it: the core's Unread only list lets it go, the Inbox keeps it while it is open.
    await waitFor(() =>
      expect(
        rowOf("Move Friday's sync").querySelector('[data-unread="true"]')
      ).toBeNull()
    );
    expect(
      screen
        .getAllByTestId("inbox-thread-row")
        .map((row) => row.textContent?.includes("Move"))
    ).toEqual([false, true, false]);
    expect(rowOf("Move Friday's sync").querySelector("a")).toHaveAttribute(
      "aria-current",
      "page"
    );
    expect(screen.getByTestId("router-thread-position")).toHaveTextContent(
      "Thread 2 of 3"
    );
    await userEvent.click(screen.getByTestId("router-thread-next"));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/inbox/thread/root_c")
    );
  });

  it("marks the open thread unread from its row, and it stays unread while it shows", async () => {
    const { core, state } = renderInbox();
    await userEvent.click(
      (await screen.findByText("Move Friday's sync")).closest("a")!
    );
    await waitFor(() => expect(state.get("root_b")!.unread).toBe(false));
    fireEvent.contextMenu(rowOf("Move Friday's sync").querySelector("a")!);
    await userEvent.click(
      await screen.findByRole("menuitem", { name: "Mark as unread" })
    );
    await waitFor(() => expect(state.get("root_b")!.unread).toBe(true));
    // The thread beside the list does not read it again.
    await act(async () => {
      core.changed("routerThreads");
      core.changed("routerThreadMessages");
    });
    expect(state.get("root_b")!.unread).toBe(true);
    expect(
      core
        .sentTo("routerThreads.markRead")
        .filter((p) => (p as { rootMessageId: string }).rootMessageId === "root_b")
    ).toEqual([
      expect.not.objectContaining({ unread: true }),
      expect.objectContaining({ unread: true }),
    ]);
  });

  it("opens a row's menu with a right click, as a Task's row does", async () => {
    const { state } = renderInbox();
    fireEvent.contextMenu(
      (await screen.findByText("Draft the weekly report")).closest("a")!
    );
    const menu = await screen.findByRole("menu");
    expect(
      within(menu)
        .getAllByRole("menuitem")
        .map((item) => item.textContent)
    ).toEqual(["Mark as read", "Mute thread", "View in Home"]);
    await userEvent.click(within(menu).getByRole("menuitem", { name: "Mute thread" }));
    await waitFor(() => expect(state.get("root_c")!.muted).toBe(true));
  });

  it("shows a thread's unread reply on the Inbox's own dot in the icon rail", async () => {
    const { state } = renderInbox({ rail: <SidebarChrome /> });
    const inbox = await screen.findByRole("link", { name: /Inbox/ });
    const dot = () =>
      inbox
        .closest("[data-nav-id]")!
        .querySelector('[data-slot="left-rail-item-badge"]');
    await waitFor(() => expect(dot()).not.toBeNull());
    expect(state.size).toBe(3);
  });

  it("shows no thread anywhere while Router threads are off: no section, no row, no dot, nothing asked of the core", async () => {
    const { subscribed } = renderInbox({
      rail: <SidebarChrome />,
      routerThreads: false,
      // Under way: read, so the dot would be the threads' alone.
      tasks: [task("t_1", 1.5, "Weekly report", { status: "running" })],
    });
    expect(await screen.findByText("Weekly report")).toBeInTheDocument();
    const inbox = await screen.findByRole("link", { name: /Inbox/ });
    // The Router chat is known, and its threads are unread: none of it shows.
    await act(async () => undefined);
    expect(screen.queryByRole("tab", { name: /Threads/ })).toBeNull();
    expect(screen.queryAllByTestId("inbox-thread-row")).toEqual([]);
    expect(
      inbox
        .closest("[data-nav-id]")!
        .querySelector('[data-slot="left-rail-item-badge"]')
    ).toBeNull();
    expect(subscribed.filter((topic) => topic.startsWith("routerThread"))).toEqual([]);
  });

  it("lets the open thread go when another platform's threads are shown", async () => {
    renderInbox();
    await userEvent.click(await screen.findByRole("tab", { name: /Threads/ }));
    await screen.findByText("Can the build machines share one key?");
    await userEvent.click(
      rowOf("Can the build machines share one key?").querySelector("a")!
    );
    await screen.findByTestId("router-thread-position");
    await userEvent.click(screen.getByRole("button", { name: "Thread filters" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Slack" }));
    expect(await screen.findByTestId("inbox-threads-empty")).toBeVisible();
    expect(screen.queryAllByTestId("inbox-thread-row")).toEqual([]);
  });

  it("says what the Threads platform filter hides when it leaves nothing, and clears it", async () => {
    renderInbox();
    await userEvent.click(await screen.findByRole("tab", { name: /Threads/ }));
    await screen.findByText("Can the build machines share one key?");
    // Nothing is filtered yet: no footer.
    expect(screen.queryByTestId("inbox-filter-footer")).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Thread filters" }));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Slack" }));
    expect(await screen.findByTestId("inbox-threads-empty")).toBeVisible();
    const footer = await screen.findByTestId("inbox-filter-footer");
    expect(footer).toHaveTextContent("3 notifications hidden by filters");
    await userEvent.click(
      within(footer).getByRole("button", { name: "Clear Filters" })
    );
    // Every thread again, and the filter off.
    await waitFor(() =>
      expect(screen.getAllByTestId("inbox-thread-row")).toHaveLength(3)
    );
    expect(screen.queryByTestId("inbox-filter-footer")).toBeNull();
    expect(screen.queryByTestId("inbox-threads-empty")).toBeNull();
    expect(screen.getByTestId("inbox-threads-filter-trigger")).toHaveAttribute(
      "data-filtered",
      "false"
    );
  });

  it("shows the thread it keeps under Unread only as it is now", async () => {
    renderInbox();
    await userEvent.click(await screen.findByRole("button", { name: "Unread only" }));
    await userEvent.click(rowOf("Move Friday's sync").querySelector("a")!);
    await waitFor(() =>
      expect(
        rowOf("Move Friday's sync").querySelector('[data-unread="true"]')
      ).toBeNull()
    );
    fireEvent.contextMenu(rowOf("Move Friday's sync").querySelector("a")!);
    await userEvent.click(await screen.findByRole("menuitem", { name: "Mute thread" }));
    await waitFor(() =>
      expect(rowOf("Move Friday's sync").closest("[data-muted]")).not.toBeNull()
    );
    fireEvent.contextMenu(rowOf("Move Friday's sync").querySelector("a")!);
    expect(
      await screen.findByRole("menuitem", { name: "Unmute thread" })
    ).toBeVisible();
  });

  it("keeps a read thread unread when it is marked so from its row while it shows, and reads one marked while closed", async () => {
    // The reader is looking: the window has focus, so the thread beside the list reads what it shows.
    vi.spyOn(document, "hasFocus").mockReturnValue(true);
    const { core, state } = renderInbox({
      threads: [
        thread("root_a", 1, "Can the build machines share one key?", { unread: false }),
        thread("root_b", 2, "Move Friday's sync"),
        thread("root_c", 3, "Draft the weekly report", { unread: false }),
      ],
    });
    const readsOf = (id: string) =>
      core.sentTo("routerThreads.markRead").filter((p) => {
        const call = p as { rootMessageId: string; unread?: true };
        return call.rootMessageId === id && !call.unread;
      });
    await screen.findByText("Draft the weekly report");
    await userEvent.click(rowOf("Draft the weekly report").querySelector("a")!);
    await screen.findByTestId("router-thread-position");
    fireEvent.contextMenu(rowOf("Draft the weekly report").querySelector("a")!);
    await userEvent.click(
      await screen.findByRole("menuitem", { name: "Mark as unread" })
    );
    await waitFor(() => expect(state.get("root_c")!.unread).toBe(true));
    await act(async () => {
      core.changed("routerThreads");
      core.changed("routerThreadMessages");
    });
    expect(state.get("root_c")!.unread).toBe(true);
    expect(readsOf("root_c")).toEqual([]);

    // A thread no pane shows, marked unread, is read when it opens.
    fireEvent.contextMenu(
      rowOf("Can the build machines share one key?").querySelector("a")!
    );
    await userEvent.click(
      await screen.findByRole("menuitem", { name: "Mark as unread" })
    );
    await waitFor(() => expect(state.get("root_a")!.unread).toBe(true));
    await userEvent.click(
      rowOf("Can the build machines share one key?").querySelector("a")!
    );
    await waitFor(() => expect(readsOf("root_a")).toHaveLength(1));
  });

  it("keeps the list newest first when it holds the open thread", async () => {
    renderInbox({
      threads: [
        thread("root_a", 1, "Can the build machines share one key?"),
        thread("root_b", 2, "Move Friday's sync"),
        thread("root_c", 60 * 48, "Draft the weekly report"),
      ],
    });
    await userEvent.click(await screen.findByRole("button", { name: "Unread only" }));
    await userEvent.click(rowOf("Move Friday's sync").querySelector("a")!);
    await waitFor(() =>
      expect(
        rowOf("Move Friday's sync").querySelector('[data-unread="true"]')
      ).toBeNull()
    );
    fireEvent.contextMenu(
      rowOf("Can the build machines share one key?").querySelector("a")!
    );
    await userEvent.click(
      await screen.findByRole("menuitem", { name: "Mark as read" })
    );
    await waitFor(() =>
      expect(screen.queryByText("Can the build machines share one key?")).toBeNull()
    );
    expect(
      screen
        .getAllByTestId("inbox-thread-row")
        .map((row) => (row.textContent?.includes("Move") ? "B" : "C"))
    ).toEqual(["B", "C"]);
  });

  it("lists Tasks and threads together by when they came under All, and each alone under Tasks and Threads", async () => {
    renderInbox({
      tasks: [
        task("t_keys", 1.5, "Rotate deploy keys"),
        task("t_notes", 2.5, "Weekly notes"),
      ],
    });
    await screen.findByText("Rotate deploy keys");
    expect(screen.getByRole("tab", { name: /All/ })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(order(listed())).toEqual([
      "Can the build",
      "Rotate deploy",
      "Move Friday",
      "Weekly notes",
      "Draft the weekly",
    ]);
    // One day's heading over them all.
    expect(screen.getAllByRole("heading", { level: 2 })).toHaveLength(1);

    await userEvent.click(screen.getByRole("tab", { name: /Tasks/ }));
    expect(order(listed())).toEqual(["Rotate deploy", "Weekly notes"]);
    await userEvent.click(screen.getByRole("tab", { name: /Threads/ }));
    expect(order(listed())).toEqual([
      "Can the build",
      "Move Friday",
      "Draft the weekly",
    ]);
  });

  it("shows only what is unread in every section with one toggle", async () => {
    renderInbox({
      tasks: [
        task("t_review", 1.5, "Rotate deploy keys"),
        task("t_running", 2.5, "Weekly notes", { status: "running" }),
      ],
      threads: [
        thread("root_a", 1, "Can the build machines share one key?"),
        thread("root_c", 3, "Draft the weekly report", { unread: false }),
      ],
    });
    await screen.findByText("Weekly notes");
    const toggle = screen.getByRole("button", { name: "Unread only" });
    expect(toggle).toHaveAttribute("aria-pressed", "false");
    await userEvent.click(toggle);
    expect(toggle).toHaveAttribute("aria-pressed", "true");
    await waitFor(() => expect(screen.queryByText("Weekly notes")).toBeNull());
    expect(screen.queryByText("Draft the weekly report")).toBeNull();
    expect(screen.getByText("Rotate deploy keys")).toBeInTheDocument();
    expect(
      screen.getByText("Can the build machines share one key?")
    ).toBeInTheDocument();

    await userEvent.click(screen.getByRole("tab", { name: /Tasks/ }));
    expect(screen.getByRole("button", { name: "Unread only" })).toHaveAttribute(
      "aria-pressed",
      "true"
    );
    expect(screen.queryByText("Weekly notes")).toBeNull();
    await userEvent.click(screen.getByRole("tab", { name: /Threads/ }));
    await waitFor(() =>
      expect(screen.queryByText("Draft the weekly report")).toBeNull()
    );
    expect(
      screen.getByText("Can the build machines share one key?")
    ).toBeInTheDocument();

    await userEvent.click(screen.getByRole("button", { name: "Unread only" }));
    expect(await screen.findByText("Draft the weekly report")).toBeInTheDocument();
  });

  it("filters threads by the Inbox's platform under All, marks both read, and stays in All on opening a thread", async () => {
    const { core, router } = renderInbox({
      tasks: [
        task("t_comma", 1.5, "Rotate deploy keys"),
        task("t_slack", 2.5, "Weekly notes", { origin: "slack" }),
      ],
      threads: [
        thread("root_a", 1, "Can the build machines share one key?"),
        thread("root_b", 2, "Move Friday's sync", { rootPlatformSource: "slack" }),
      ],
    });
    await screen.findByText("Weekly notes");
    expect(
      screen
        .getAllByTestId("inbox-item")
        .find((row) => row.textContent?.includes("Weekly notes"))!
        .querySelector('[data-unread="true"]')
    ).not.toBeNull();
    await userEvent.click(screen.getByTestId("inbox-filter-trigger"));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Platform" }));
    await userEvent.click(
      await screen.findByRole("menuitemcheckbox", { name: /Comma/ })
    );
    await userEvent.keyboard("{Escape}{Escape}");
    await waitFor(() => expect(screen.queryByText("Rotate deploy keys")).toBeNull());
    expect(screen.queryByText("Can the build machines share one key?")).toBeNull();
    expect(screen.getByText("Weekly notes")).toBeInTheDocument();
    expect(screen.getByText("Move Friday's sync")).toBeInTheDocument();

    await userEvent.click(screen.getByRole("button", { name: "Inbox actions" }));
    await userEvent.click(
      await screen.findByRole("menuitem", { name: "Mark all as read" })
    );
    expect(core.sentTo("routerThreads.markAllRead")).toHaveLength(1);
    await waitFor(() =>
      expect(taskRow().querySelector('[data-unread="true"]')).toBeNull()
    );
    await waitFor(() =>
      expect(
        rowOf("Move Friday's sync").querySelector('[data-unread="true"]')
      ).toBeNull()
    );

    await userEvent.click(rowOf("Move Friday's sync").querySelector("a")!);
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/inbox/thread/root_b")
    );
    expect(screen.getByRole("tab", { name: /All/ })).toHaveAttribute(
      "aria-selected",
      "true"
    );
  });

  it("names the platforms of the threads under All in the Platform filter", async () => {
    renderInbox({
      tasks: [task("t_comma", 1.5, "Rotate deploy keys")],
      threads: [
        thread("root_a", 1, "Can the build machines share one key?"),
        thread("root_b", 2, "Move Friday's sync", { rootPlatformSource: "slack" }),
      ],
    });
    await screen.findByText("Move Friday's sync");
    await userEvent.click(screen.getByTestId("inbox-filter-trigger"));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Platform" }));
    expect(
      await screen.findByRole("menuitemcheckbox", { name: /Slack/ })
    ).toHaveTextContent("1 notification");
    expect(screen.getByRole("menuitemcheckbox", { name: /Comma/ })).toHaveTextContent(
      "2 notifications"
    );
  });

  it("leaves the threads alone under a Task-only filter: no more pages, and counted as hidden", async () => {
    // The end of the list is in view as soon as it shows.
    vi.stubGlobal(
      "IntersectionObserver",
      class {
        constructor(private readonly report: IntersectionObserverCallback) {}
        observe(element: Element) {
          this.report(
            [{ isIntersecting: true, target: element } as IntersectionObserverEntry],
            this as unknown as IntersectionObserver
          );
        }
        disconnect() {}
        unobserve() {}
      }
    );
    const { core } = renderInbox({
      hasMoreThreads: true,
      tasks: [task("t_review", 1.5, "Rotate deploy keys")],
    });
    await screen.findByText("Rotate deploy keys");
    const pagesBefore = core.sentTo("routerThreads.loadMore").length;
    await userEvent.click(screen.getByTestId("inbox-filter-trigger"));
    await userEvent.click(await screen.findByRole("menuitem", { name: "Task status" }));
    await userEvent.click(
      await screen.findByRole("menuitemcheckbox", { name: /Done/ })
    );
    await userEvent.keyboard("{Escape}{Escape}");
    await waitFor(() =>
      expect(screen.queryByText("Can the build machines share one key?")).toBeNull()
    );
    expect(core.sentTo("routerThreads.loadMore")).toHaveLength(pagesBefore);
    expect(screen.getByTestId("inbox-filter-footer")).toHaveTextContent(
      "3 notifications hidden by filters"
    );
    vi.unstubAllGlobals();
  });

  it("waits for the threads before it says All is empty", async () => {
    renderInbox({ threadsLoading: true });
    expect(await screen.findByText("Loading…")).toBeInTheDocument();
    expect(screen.queryByText("No notifications")).toBeNull();
  });

  it("reads a Task made in a Router thread as a plain Task: its title over its Worker's latest line", async () => {
    renderInbox({
      tasks: [
        task("t_from", 1.5, "Weekly report", {
          latestAgentText: "Drafted  the report,\nready for review.",
          originThreadPreview: "Turn Friday's   meeting\nnotes into the weekly report",
        }),
        task("t_bare", 2.5, "Invoice run", {
          latestAgentText: " ",
          originThreadPreview: "Send the invoices on Monday",
        }),
      ],
      threads: [],
    });
    await screen.findByText("Weekly report");
    for (const [title, line] of [
      ["Weekly report", "Drafted the report, ready for review."],
      // Its Worker has said nothing yet: where the Task stands.
      ["Invoice run", "Needs Review"],
    ] as const) {
      const row = rowNamed(title);
      expect(row).toHaveAccessibleName(new RegExp(`^${title}`));
      expect(row.querySelector('[data-slot="task-list-item-title"]')).toHaveTextContent(
        title
      );
      expect(row.querySelector('[data-slot="inbox-item-subtitle"]')).toHaveTextContent(
        line
      );
      // Two lines: nothing over the title, and no thread under it.
      expect(row.querySelector('[data-slot="inbox-item-eyebrow"]')).toBeNull();
      expect(row.querySelector('[data-slot="inbox-item-footer"]')).toBeNull();
      expect(row).not.toHaveTextContent("Thread in");
    }
  });

  it("reads every thread in two lines, never with its reply count or the Task it started: its latest reply, in the thread", async () => {
    renderInbox({
      threads: [
        thread("root_a", 1, "Can the build machines share one key?", {
          taskTitle: "Share one deploy key",
        }),
        thread("root_b", 2, "Move Friday's sync", {
          taskTitle: "  Move Friday's\n sync ",
        }),
        thread("root_c", 3, "Draft the weekly report", { lastReplyPreview: "" }),
        thread("root_d", 4, "Book the offsite", { hasPendingCard: true }),
      ],
    });
    await screen.findByText("Reply to Can the build machines share one key?");
    const started = rowNamed("Reply to Can the build machines share one key?");
    expect(started).toHaveAccessibleName(
      /^Reply to Can the build machines share one key\?, Thread in Can the build machines share one key\?/
    );
    expect(started).not.toHaveTextContent("Share one deploy key");
    expect(rowNamed("Reply to Move Friday's sync")).toHaveAccessibleName(
      /^Reply to Move Friday's sync, Thread in Move Friday's sync/
    );
    // No reply to show: the thread's first words are the message, and the footer names where it came from instead.
    expect(rowNamed("Draft the weekly report")).toHaveAccessibleName(
      /^Draft the weekly report, Thread in Comma/
    );
    expect(rowNamed("Book the offsite")).toHaveAccessibleName(
      /^Waiting for you, Thread in Book the offsite/
    );
    for (const name of [
      "Reply to Can the build machines share one key?",
      "Reply to Move Friday's sync",
      "Draft the weekly report",
      "Book the offsite",
    ]) {
      const row = rowNamed(name);
      expect(row).not.toHaveTextContent(/\d+ repl(y|ies)/i);
      expect(row).not.toHaveAccessibleName(/\d+ repl/);
      expect(row.querySelector('[data-slot="inbox-item-eyebrow"]')).toBeNull();
      // The time ends the line that says where the thread is.
      expect(
        row.querySelector('[data-slot="inbox-item-footer"]')!.parentElement
      ).toContainElement(row.querySelector('[data-slot="inbox-item-time"]'));
    }
  });

  it("reads someone's message in a Task together as who, what they said, and in which Task", async () => {
    renderInbox({
      tasks: [
        task("t_lin", 1.5, "Launch plan", {
          latestCollabMessage: {
            userId: "usr_lin",
            userName: " Lin ",
            text: "Can we ship  Friday?",
          },
          originThreadPreview: "Plan the launch",
        }),
        task("t_me", 2.5, "Budget", {
          latestCollabMessage: { userId: " usr_me ", text: "Numbers are in." },
        }),
        task("t_who", 3.5, "", {
          latestCollabMessage: { text: "Two candidates left." },
        }),
      ],
      threads: [],
    });
    await screen.findByText("Can we ship Friday?");
    // Someone's message, not where the Task came from: no thread named.
    expect(rowNamed("Can we ship Friday?")).toHaveAccessibleName(
      /^Lin, Can we ship Friday\?, in Launch plan/
    );
    expect(rowNamed("Can we ship Friday?")).not.toHaveTextContent("Thread in");
    expect(rowNamed("Numbers are in.")).toHaveAccessibleName(
      /^You, Numbers are in\., in Budget/
    );
    // No name, no title: someone, in a Task.
    expect(rowNamed("Two candidates left.")).toHaveAccessibleName(
      /^Someone, Two candidates left\., in Task/
    );
  });
});
