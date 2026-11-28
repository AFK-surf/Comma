import type { CoreClient } from "@comma/core-client";
import { CoreProvider } from "@comma/core-client";
import { delegateScriptedCore } from "@comma/test-utils/scripted-core";
import { flush } from "@comma/test-utils/fake-clock";
import { labelCatalog, labelsCore } from "./labelsCore";
import userEvent from "@testing-library/user-event";
import { initializeCommaI18n } from "@comma/i18n";
import type { ProductInboxItem, ProductInboxListResult } from "@comma/core-client";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, fireEvent, render, within } from "@comma/test-utils/render";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CommaAuthContext } from "../components/auth-context";
import { ChatProvider } from "../components/chat/ChatProvider";
import { HomeTasksRail } from "../components/home/HomeTasksRail";
import type { TaskViewModel } from "../components/tasks/useWorkspaceTasks";
import {
  createProductInboxProjectionHarness,
  createTestCommaAuthValue,
} from "./productInboxProjectionHarness";

describe("HomeTasksRail", () => {
  afterEach(() => {
    initializeCommaI18n(["en"]);
    localStorage.clear();
  });

  it("wears the Tasks board's label and platform chips and opens the filtered board", async () => {
    const labels = labelsCore({
      catalog: labelCatalog({
        labels: [{ color: "blue", id: "lbl_work", name: "Work" }],
      }),
    });
    const projection = createProductInboxProjectionHarness({
      initial: liveResult([
        { ...taskItem("labeled", 1, "active"), origin: "slack", labels: ["lbl_work"] },
      ]),
    });
    installNativeBridgeMock({ platform: "electron" });
    const { router } = renderHomeTasksRail(projection.controller, labels);
    const card = () => currentCard()!;

    await flush();
    expect(card().querySelector('[data-testid="task-card-label"]')).toHaveTextContent(
      "Work"
    );
    expect(
      card().querySelector('[data-testid="task-card-platform"]')
    ).toHaveTextContent("Slack");

    await userEvent
      .setup({ advanceTimers: vi.advanceTimersByTime })
      .click(card().querySelector('[data-testid="task-card-label"]')!);
    await flush();

    expect(router.state.location.pathname).toBe("/tasks");
    expect(router.state.location.search).toEqual({ label: "lbl_work" });
  });

  it("omits the worker badge on Monoid tasks and keeps it on computers", async () => {
    const projection = createProductInboxProjectionHarness({
      initial: liveResult([
        {
          ...taskItem("monoid-claude", 4, "ready_for_review"),
          title: "Review Cue PR 5669 UI",
          url: "https://app.monoid.zone/chats/monoid-claude",
          host: {
            station: "stn_1",
            thread: "CHAT/monoid-claude",
            machine: null,
            runtime: "claude",
            model: "claude-opus-5-5",
          },
        },
        {
          ...taskItem("monoid-codex", 3, "ready_for_review"),
          title: "Check staging deploy",
          url: "https://app.monoid.zone/chats/monoid-codex",
          host: {
            station: "stn_1",
            thread: "CHAT/monoid-codex",
            machine: null,
            runtime: "codex",
            model: "gpt-5.5",
          },
        },
        {
          ...taskItem("monoid-gemini", 2, "ready_for_review"),
          title: "iOS/Android 语音转文字输入框光效",
          url: "https://app.monoid.zone/chats/monoid-gemini",
          host: {
            station: "stn_1",
            thread: "CHAT/monoid-gemini",
            machine: null,
            runtime: "agy",
            model: "gemini-4-neon",
          },
        },
        {
          ...taskItem("computer-claude", 1, "ready_for_review"),
          title: "Local studio task",
          host: {
            station: "stn_2",
            thread: "CHAT/computer-claude",
            machine: { name: "Studio", online: true },
            runtime: "claude",
            model: "claude-opus-5-5",
          },
        },
      ]),
    });
    installNativeBridgeMock({ platform: "electron" });
    renderHomeTasksRail(projection.controller);

    await flush();
    const cards = [
      ...document.querySelectorAll<HTMLElement>('[data-testid="home-task-card"]'),
    ];
    expect(cards).toHaveLength(4);
    expect(
      cards.map(
        (card) => card.querySelector('[data-testid="task-card-host"]')?.textContent
      )
    ).toEqual([
      "Monoid · claude-opus-5-5",
      "Monoid · gpt-5.5",
      "Monoid · gemini-4-neon",
      "On Studio · claude-opus-5-5",
    ]);
    expect(within(cards[0]!).queryByText("Claude")).toBeNull();
    expect(within(cards[1]!).queryByText("Codex")).toBeNull();
    expect(within(cards[2]!).queryByText("Claude")).toBeNull();
    expect(within(cards[3]!).getByText("Claude")).toBeVisible();
  });

  it.each(["error", "unavailable"] as const)(
    "rebaselines task arrivals after an %s projection",
    async (source) => {
      const firstTask = taskItem("first", 1);
      const projection = createProductInboxProjectionHarness({
        initial: liveResult([firstTask]),
      });
      installNativeBridgeMock({ platform: "electron" });
      renderHomeTasksRail(projection.controller);

      await flush();
      expect(document.querySelectorAll('[data-testid="home-task-card"]')).toHaveLength(
        1
      );

      act(() => {
        projection.emit(failedResult(source));
      });
      // The old check ran before the failed list reached the rail (it passed on the card still shown); once it
      // arrives, the rail shows no card until the list recovers.
      expect(
        document.querySelector('[data-testid="home-task-card"]')
      ).toHaveTextContent("Task first");
      await flush();
      expect(document.querySelectorAll('[data-testid="home-task-card"]')).toHaveLength(
        0
      );

      const secondTask = taskItem("second", 2);
      act(() => {
        projection.emit(liveResult([secondTask, firstTask]));
      });
      await flush();

      expect(document.querySelectorAll('[data-testid="home-task-card"]')).toHaveLength(
        2
      );
      expect(document.querySelector('[data-state="new"]')).toBeNull();

      // Once recovery establishes the new baseline, a later live arrival still
      // gets the intended entrance treatment.
      act(() => {
        projection.emit(liveResult([taskItem("third", 3), secondTask, firstTask]));
      });
      await flush();
      const fresh = document.querySelector('[data-state="new"]');
      expect(fresh).toHaveTextContent("Task third");
    }
  );

  it("keeps a Task on the board as its status moves on, in its new group", async () => {
    const finished = taskItem("finished", 1, "completed");
    const projection = createProductInboxProjectionHarness({
      initial: liveResult([taskItem("created", 2, "active"), finished]),
    });
    installNativeBridgeMock({ platform: "electron" });
    renderHomeTasksRail(projection.controller);

    await flush();
    expect(readGroups()).toEqual([
      ["in_progress", "Task created"],
      ["done", "Task finished"],
    ]);

    // Minutes later the Task asks for review: it moves up, it does not leave.
    act(() => {
      projection.emit(
        liveResult([taskItem("created", 3, "ready_for_review"), finished])
      );
    });
    await flush();
    expect(readGroups()).toEqual([
      ["needs_review", "Task created"],
      ["done", "Task finished"],
    ]);
  });

  it("opens a Task beside Home's chat, and on its own page with ⌘ held", async () => {
    const projection = createProductInboxProjectionHarness({
      initial: liveResult([taskItem("created", 2, "active")]),
    });
    installNativeBridgeMock({ platform: "electron" });
    const onOpenBeside = vi.fn<(task: TaskViewModel) => void>();
    const { router } = renderHomeTasksRail(projection.controller, labelsCore(), {
      onOpenBeside,
    });
    await flush();

    fireEvent.click(currentCard()!);
    expect(onOpenBeside).toHaveBeenCalledWith(
      expect.objectContaining({
        conversationId: "conversation-created",
        groupId: "grp_test",
      })
    );
    expect(router.state.location.pathname).toBe("/");

    fireEvent.click(currentCard()!, { metaKey: true });
    await flush();
    expect(onOpenBeside).toHaveBeenCalledTimes(1);
    expect(router.state.location.pathname).toBe(
      "/tasks/workspace-1/grp_test/conversation-created"
    );
  });
});

/** Each group the board shows, with the titles of its cards. */
function readGroups() {
  return [
    ...document.querySelectorAll<HTMLElement>('[data-testid="home-tasks-group"]'),
  ].map((group) => [
    group.dataset.group,
    ...within(group)
      .queryAllByTestId("home-task-card")
      .map((card) => card.getAttribute("aria-label")),
  ]);
}

/** The board's first card; null while it shows an empty state. */
function currentCard() {
  return document.querySelector<HTMLElement>('[data-testid="home-task-card"]');
}

/** The rail over the scripted task list, its labels from `labels` (by default a catalog the core has not read). */
function renderHomeTasksRail(
  controller: CoreClient,
  labels = labelsCore(),
  props: { onOpenBeside?: (task: TaskViewModel) => void } = {}
) {
  delegateScriptedCore(controller, labels.client);
  const auth = createTestCommaAuthValue();
  const rootRoute = createRootRoute({
    component: () => (
      <CommaAuthContext.Provider value={auth}>
        <CoreProvider client={controller}>
          <ChatProvider productLease={auth.productLease}>
            <Outlet />
          </ChatProvider>
        </CoreProvider>
      </CommaAuthContext.Provider>
    ),
  });
  const homeRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: () => <HomeTasksRail {...props} />,
  });
  const tasksRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks",
    component: () => null,
  });
  const taskDetailRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([homeRoute, tasksRoute, taskDetailRoute]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });

  return { ...render(<RouterProvider router={router} />), router };
}

function liveResult(items: ProductInboxItem[]): ProductInboxListResult {
  return {
    activeWorkspaceId: "workspace-1",
    items,
    source: "live-sync",
  };
}

function failedResult(source: "error" | "unavailable"): ProductInboxListResult {
  return {
    activeWorkspaceId: "workspace-1",
    errorCode: source === "error" ? "network_unavailable" : "utility_unavailable",
    items: [],
    source,
  };
}

function taskItem(id: string, updatedAt: number, status = "queued"): ProductInboxItem {
  return {
    conversationId: `conversation-${id}`,
    id,
    kind: "agent_task",
    source: "salix.conversation",
    status,
    title: `Task ${id}`,
    updatedAt,
    workspaceId: "workspace-1",
    workspaceName: "Workspace",
    groupId: "grp_test",
  };
}
