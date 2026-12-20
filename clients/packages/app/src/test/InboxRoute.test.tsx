import type { CoreClient } from "@comma/core-client";
import { CoreProvider } from "@comma/core-client";
import {
  Outlet,
  RouterProvider,
  type AnyRouter,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import type { ProductInboxListResult } from "@comma/core-client";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, render, screen, waitFor } from "@comma/test-utils/render";
import {
  createScriptedCore,
  delegateScriptedCore,
} from "@comma/test-utils/scripted-core";
import { Toaster, toast } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import { useEffect } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { CommaConversation } from "@comma/core/api-schemas";
import { CommaAuthContext } from "../components/auth-context";
import {
  CommaWebClientSettingsProvider,
  useCommaClientSettings,
} from "../components/commaClientSettings";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import {
  ChatProvider,
  type ChatRegistry,
  useChatRegistry,
} from "../components/chat/ChatProvider";
import { InboxFiltersProvider } from "../components/inbox/filters/InboxFiltersState";
import { InboxRoute } from "../components/inbox/InboxRoute";
import {
  resetInboxSectionForTests,
  setInboxSection,
} from "../components/inbox/threads/inboxSection";
import {
  createProductInboxProjectionHarness,
  createTestCommaAuthValue,
} from "./productInboxProjectionHarness";

describe("InboxRoute (product inbox tracer bullet)", () => {
  afterEach(() => {
    toast.dismissAll();
    localStorage.clear();
    vi.unstubAllGlobals();
    resetInboxSectionForTests();
  });

  it("shows a section that lists what a link opens", async () => {
    setInboxSection("threads");
    const router = renderInboxRoute(
      createProductInboxProjectionHarness({ initial: webInboxResult() }).controller,
      undefined,
      "/inbox/request/req_1",
      { routerThreads: true }
    );
    // Threads lists no request: the link shows All.
    const all = await screen.findByTestId("inbox-tab-all");
    expect(all).toHaveAttribute("aria-selected", "true");
    expect(await screen.findByText("Web kickoff")).toBeInTheDocument();

    // All lists threads too: a thread link keeps it.
    await act(() =>
      router.navigate({
        to: "/inbox/thread/$rootMessageId",
        params: { rootMessageId: "msg_root" },
      })
    );
    expect(screen.getByTestId("inbox-tab-all")).toHaveAttribute(
      "aria-selected",
      "true"
    );

    // Tasks lists no thread: a thread link from it shows Threads.
    setInboxSection("tasks");
    await act(() => router.navigate({ to: "/inbox" }));
    await act(() =>
      router.navigate({
        to: "/inbox/thread/$rootMessageId",
        params: { rootMessageId: "msg_root" },
      })
    );
    expect(screen.getByTestId("inbox-tab-threads")).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(screen.queryByText("Web kickoff")).toBeNull();

    // An invitation link from Threads shows All again.
    await act(() =>
      router.navigate({
        to: "/inbox/invitation/$invitationId",
        params: { invitationId: "inv_1" },
      })
    );
    expect(screen.getByTestId("inbox-tab-all")).toHaveAttribute(
      "aria-selected",
      "true"
    );
  });

  it("renders inbox items from the productInbox query leaf", async () => {
    const result: ProductInboxListResult = {
      source: "live-sync",
      lastSyncedAt: 1_000,
      items: [
        {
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
        },
      ],
    };
    const projection = createProductInboxProjectionHarness({
      initial: result,
    });
    installNativeBridgeMock({ platform: "electron" });

    renderInboxRoute(projection.controller);

    expect(await screen.findByText("Kickoff sync")).toBeInTheDocument();
    expect(screen.getByTestId("inbox-source")).toHaveAttribute(
      "data-source",
      "live-sync"
    );
  });

  it("keeps cached notifications interactive through sync recovery", async () => {
    const initial: ProductInboxListResult = {
      ...webInboxResult(),
      source: "cache",
      errorCode: "network_unavailable",
    };
    const projection = createProductInboxProjectionHarness({ initial });
    renderInboxRoute(projection.controller);

    const row = await screen.findByRole("link", { name: "Web kickoff" });
    const href = row.getAttribute("href");
    act(() => row.focus());
    expect(await screen.findByTestId("inbox-banner")).toHaveTextContent(
      "Showing local cache"
    );
    const refreshCount = projection.refresh.mock.calls.length;

    act(() => projection.emit(webInboxResult()));

    expect(screen.getByRole("link", { name: "Web kickoff" })).toBe(row);
    expect(row).toHaveFocus();
    expect(row).toHaveAttribute("href", href);
    await waitFor(() => expect(screen.queryByTestId("inbox-banner")).toBeNull());
    expect(projection.refresh).toHaveBeenCalledTimes(refreshCount);
  });

  it("keeps showing a loaded page when the core reads the first page again", async () => {
    const firstPage: ProductInboxListResult = {
      activeWorkspaceId: "w1",
      hasMore: true,
      items: [productInboxItem("c1", "Initial first page")],
      nextCursor: "cursor-2",
      source: "live-sync",
    };
    const projection = createProductInboxProjectionHarness({
      initial: firstPage,
      refresh: (input) => {
        if (input.cursor) {
          return {
            activeWorkspaceId: "w1",
            hasMore: false,
            items: [productInboxItem("c2", "Loaded second page")],
            source: "live-sync",
          };
        }
        return firstPage;
      },
    });
    installNativeBridgeMock({ platform: "electron" });

    renderInboxRoute(projection.controller);
    await screen.findByText("Initial first page");
    // The list end is in view (the shared jsdom observer reports every node
    // visible), so the next page loads without a request from the reader.
    await screen.findByText("Loaded second page");

    // The core reads the first page again and keeps the loaded tail.
    projection.emit({
      activeWorkspaceId: "w1",
      hasMore: false,
      items: [
        productInboxItem("c1", "Refreshed first page"),
        productInboxItem("c2", "Loaded second page"),
      ],
      source: "live-sync",
    });

    await screen.findByText("Refreshed first page");
    expect(screen.getByText("Loaded second page")).toBeInTheDocument();
    // The refreshed first page does not bring back a page past the last one.
    expect(listLoadTrigger()).toBeNull();
  });

  it("surfaces the typed ProductInbox error semantics", async () => {
    const projection = createProductInboxProjectionHarness({
      initial: {
        errorCode: "network_unavailable",
        items: [],
        source: "error",
      },
    });
    installNativeBridgeMock({ platform: "electron" });

    renderInboxRoute(projection.controller);

    expect(await screen.findByTestId("inbox-banner")).toHaveTextContent(
      "Can't reach Comma right now"
    );
  });

  it("renders web inbox rows through the shared client projection", async () => {
    installNativeBridgeMock({ platform: "web" });
    const projection = createProductInboxProjectionHarness({
      initial: webInboxResult(),
    });

    renderInboxRoute(projection.controller);

    expect(await screen.findByText("Web kickoff")).toBeInTheDocument();
    expect(screen.getByTestId("inbox-source")).toHaveAttribute(
      "data-source",
      "live-sync"
    );
    expect(projection.retain).toHaveBeenCalledOnce();
  });

  it("keeps notifications sourced from the host when the home Chat initializes", async () => {
    const projection = createProductInboxProjectionHarness({
      initial: { ...webInboxResult(), items: [] },
    });
    // The home Chat's Router chat has no threads.
    delegateScriptedCore(
      projection.controller,
      createScriptedCore({
        values: (topic) =>
          topic.topic === "routerThreads"
            ? {
                hasMore: false,
                items: [],
                loadingMore: false,
                nextCursor: null,
                status: "ready",
                threadsIndexed: true,
                threadsReadAllSeq: 0,
                unreadThreadCount: 0,
              }
            : undefined,
      }).client
    );
    const conversation = workspaceChatConversation();
    let registry: ChatRegistry | undefined;

    renderInboxRoute(projection.controller, (value) => {
      registry = value;
    });

    expect(await screen.findByText("No notifications")).toBeInTheDocument();
    const refreshCount = projection.refresh.mock.calls.length;
    act(() => {
      registry?.rememberHomeConversationTarget(
        "ws-web",
        conversation.group_id,
        conversation.id,
        conversation
      );
    });

    // The Router chat's threads load once it is known, then All is empty again.
    expect(await screen.findByText("No notifications")).toBeInTheDocument();
    expect(screen.queryByTestId("inbox-item")).toBeNull();
    expect(projection.refresh).toHaveBeenCalledTimes(refreshCount);
  });

  it("omits workspace switching from the Inbox filter menu when the account has multiple workspaces", async () => {
    const initial = {
      ...webInboxResult(),
      workspaces: [
        { group_id: "grp-web", id: "ws-web", name: "Default workspace" },
        { group_id: "grp-team", id: "ws-team", name: "Acme Team" },
      ],
    } satisfies ProductInboxListResult;
    const projection = createProductInboxProjectionHarness({ initial });
    installNativeBridgeMock({ platform: "web" });

    renderInboxRoute(projection.controller);

    expect(await screen.findByText("Web kickoff")).toBeInTheDocument();
    await userEvent.click(await screen.findByTestId("inbox-filter-trigger"));
    expect(
      await screen.findByRole("menuitem", { name: /Task status/ })
    ).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: /Platform/ })).toBeInTheDocument();
    expect(screen.queryByRole("menuitem", { name: /Workspace/ })).toBeNull();
  }, 20_000);

  it("follows active workspace changes and drops the trigger rule of the old workspace", async () => {
    const loopItem = (workspaceId: string, name: string, events: string) => ({
      ...productInboxItem(`${workspaceId}-loop`, name),
      groupId: `grp-${workspaceId}`,
      id: `${workspaceId}:${workspaceId}-loop`,
      kind: "agent_task" as const,
      loop: {
        cadence: { events },
        startedAt: 1,
        state: "active" as const,
        wakeCount: 0,
      },
      workspaceId,
    });
    const workspaces = [
      { group_id: "grp-ws-web", id: "ws-web", name: "Default workspace" },
      { group_id: "grp-ws-other", id: "ws-other", name: "Acme Team" },
    ];
    const initial = {
      activeWorkspaceId: "ws-web",
      items: [loopItem("ws-web", "Web watch", "PR #1 updated")],
      source: "live-sync",
      workspaces,
    } satisfies ProductInboxListResult;
    const projection = createProductInboxProjectionHarness({
      initial,
      refresh: (input) =>
        input.workspaceId === "ws-other"
          ? {
              activeWorkspaceId: "ws-other",
              items: [loopItem("ws-other", "Other watch", "Deploy finished")],
              source: "live-sync",
              workspaces,
            }
          : initial,
    });
    let activeWorkspace = {
      id: "ws-web",
      groupId: "grp-ws-web",
      name: "Default workspace",
    };
    const workspaceCore = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace"
          ? { status: "ready", workspace: activeWorkspace, selected: true }
          : undefined,
    });
    delegateScriptedCore(projection.controller, workspaceCore.client);
    installNativeBridgeMock({ platform: "web" });

    renderInboxRoute(projection.controller);
    await screen.findByText("Web watch");
    await userEvent.click(screen.getByTestId("inbox-filter-trigger"));
    await userEvent.click(
      await screen.findByRole("menuitem", { name: /Trigger rule/ })
    );
    await userEvent.click(
      await screen.findByRole("menuitemradio", { name: /PR #1 updated/ })
    );
    expect(screen.getByTestId("inbox-filter-trigger")).toHaveAttribute(
      "data-filtered",
      "true"
    );

    activeWorkspace = {
      id: "ws-other",
      groupId: "grp-ws-other",
      name: "Acme Team",
    };
    act(() => workspaceCore.changed("workspace"));

    expect(
      await screen.findByText("Other watch", undefined, { timeout: 5_000 })
    ).toBeInTheDocument();
    expect(projection.refresh).toHaveBeenCalledWith(
      expect.objectContaining({ workspaceId: "ws-other" })
    );
    expect(workspaceCore.sentTo("workspace.select")).toEqual([]);
    expect(screen.getByTestId("inbox-filter-trigger")).toHaveAttribute(
      "data-filtered",
      "false"
    );
  }, 20_000);

  it("keeps to Tasks and requests while Router threads are off: no sections, nothing asked of the threads", async () => {
    // Threads was the section last shown, before threads were turned off.
    setInboxSection("threads");
    const projection = createProductInboxProjectionHarness({
      initial: webInboxResult(),
    });
    const asked: string[] = [];
    const scripted = createScriptedCore({
      onSubscribe: (topic) => asked.push(String(topic.topic)),
      calls: (name) => {
        asked.push(name);
        return null;
      },
    });
    delegateScriptedCore(projection.controller, scripted.client);
    const conversation = workspaceChatConversation();
    let registry: ChatRegistry | undefined;
    const router = renderInboxRoute(projection.controller, (value) => {
      registry = value;
    });
    expect(await screen.findByText("Web kickoff")).toBeInTheDocument();
    expect(registry).toBeDefined();
    act(() => {
      registry?.rememberHomeConversationTarget(
        "ws-web",
        conversation.group_id,
        conversation.id,
        conversation
      );
    });

    expect(await screen.findByText("Web kickoff")).toBeInTheDocument();
    expect(screen.queryByTestId("inbox-tab-all")).toBeNull();
    expect(screen.queryByTestId("inbox-tab-threads")).toBeNull();
    expect(screen.queryByTestId("inbox-thread-row")).toBeNull();
    // A thread's link leads back to the list.
    await act(() =>
      router.navigate({
        to: "/inbox/thread/$rootMessageId",
        params: { rootMessageId: "msg_root" },
      })
    );
    await waitFor(() => expect(router.state.location.pathname).toBe("/inbox"));
    expect(asked.filter((name) => name.startsWith("routerThread"))).toEqual([]);
  });

  it("goes back to Tasks and requests alone when Router threads are turned off while Threads shows", async () => {
    setInboxSection("threads");
    const projection = createProductInboxProjectionHarness({
      initial: webInboxResult(),
    });
    const held = new Map<string, number>();
    const scripted = createScriptedCore({
      values: (topic) =>
        topic.topic === "routerThreads"
          ? {
              hasMore: false,
              items: [],
              loadingMore: false,
              nextCursor: null,
              status: "ready",
              threadsIndexed: true,
              threadsReadAllSeq: 0,
              unreadThreadCount: 0,
            }
          : undefined,
      onSubscribe: (topic) =>
        held.set(String(topic.topic), (held.get(String(topic.topic)) ?? 0) + 1),
      onUnsubscribe: (topic) =>
        held.set(String(topic.topic), (held.get(String(topic.topic)) ?? 0) - 1),
    });
    delegateScriptedCore(projection.controller, scripted.client);
    const conversation = workspaceChatConversation();
    let registry: ChatRegistry | undefined;
    let update: SettingsUpdate | undefined;
    renderInboxRoute(
      projection.controller,
      (value) => {
        registry = value;
      },
      "/",
      {
        captureSettings: (value) => {
          update = value;
        },
        routerThreads: true,
      }
    );
    expect(await screen.findByTestId("inbox-tab-threads")).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(registry).toBeDefined();
    act(() => {
      registry?.rememberHomeConversationTarget(
        "ws-web",
        conversation.group_id,
        conversation.id,
        conversation
      );
    });
    await waitFor(() => expect(held.get("routerThreads") ?? 0).toBeGreaterThan(0));
    expect(screen.queryByText("Web kickoff")).toBeNull();

    await act(() => update!({ routerThreadsEnabled: false }));
    expect(screen.getByText("Web kickoff")).toBeInTheDocument();
    expect(screen.queryByTestId("inbox-tab-threads")).toBeNull();
    // The core client keeps a topic a while after its last reader (30s): the clock moves past it.
    await act(async () => {
      vi.advanceTimersByTime(30_000);
    });
    expect(held.get("routerThreads")).toBe(0);
  });
});

function renderInboxRoute(
  productInboxController: CoreClient = createProductInboxProjectionHarness({
    initial: {
      errorCode: "utility_unavailable",
      items: [],
      source: "unavailable",
    },
  }).controller,
  captureChatRegistry?: (registry: ChatRegistry) => void,
  initialEntry = "/",
  {
    captureSettings,
    routerThreads = false,
  }: {
    /** The reader's settings' `update`, to change them while the Inbox shows. */
    captureSettings?: (update: SettingsUpdate) => void;
    /** Router threads on (a Debug setting, off by default). */
    routerThreads?: boolean;
  } = {}
): AnyRouter {
  const auth = createTestCommaAuthValue();
  const initialSettings = {
    ...defaultCommaClientSettings,
    routerThreadsEnabled: routerThreads,
  };
  const rootRoute = createRootRoute({
    component: () => (
      <CommaWebClientSettingsProvider initialSettings={initialSettings}>
        {captureSettings ? <SettingsCapture capture={captureSettings} /> : null}
        <CommaAuthContext.Provider value={auth}>
          <CoreProvider client={productInboxController}>
            <ChatProvider productLease={auth.productLease}>
              {captureChatRegistry ? (
                <ChatRegistryCapture capture={captureChatRegistry} />
              ) : null}
              <Outlet />
            </ChatProvider>
          </CoreProvider>
        </CommaAuthContext.Provider>
      </CommaWebClientSettingsProvider>
    ),
  });
  const inboxRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: InboxRoute,
  });
  const conversationRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  // The Inbox's detail links: the rail reads which one is open.
  const detailRoutes = [
    "/inbox/request/$requestId",
    "/inbox/invitation/$invitationId",
    "/inbox/thread/$rootMessageId",
  ].map((path) =>
    createRoute({ getParentRoute: () => rootRoute, path, component: InboxRoute })
  );
  const router = createRouter({
    routeTree: rootRoute.addChildren([inboxRoute, conversationRoute, ...detailRoutes]),
    history: createMemoryHistory({ initialEntries: [initialEntry] }),
  });

  render(
    <InboxFiltersProvider>
      <RouterProvider router={router} />
      <Toaster />
    </InboxFiltersProvider>
  );
  return router;
}

function ChatRegistryCapture({
  capture,
}: {
  capture: (registry: ChatRegistry) => void;
}) {
  const registry = useChatRegistry();
  useEffect(() => {
    capture(registry);
  }, [capture, registry]);
  return null;
}

/** The end of the rail, which loads the next page as it comes into view. */
function listLoadTrigger() {
  return document.querySelector<HTMLElement>('[data-slot="scroll-area-load-more"]');
}

function productInboxItem(conversationId: string, title: string) {
  return {
    conversationId,
    freshness: "fresh" as const,
    id: `w1:${conversationId}`,
    kind: "user_chat" as const,
    source: "salix.conversation" as const,
    status: "open",
    title,
    updatedAt: 1_000,
    workspaceId: "w1",
    workspaceName: "Acme",
    groupId: "grp_test",
  };
}

function webInboxResult(): ProductInboxListResult {
  return {
    activeWorkspaceId: "ws-web",
    items: [
      {
        conversationId: "conv-web-1",
        groupId: "grp-web",
        id: "ws-web:conv-web-1",
        kind: "user_chat",
        source: "salix.conversation",
        status: "open",
        title: "Web kickoff",
        updatedAt: 1_000,
        workspaceId: "ws-web",
        workspaceName: "Web Workspace",
      },
    ],
    source: "live-sync",
    workspaces: [{ group_id: "grp-web", id: "ws-web", name: "Web Workspace" }],
  };
}

function workspaceChatConversation(): CommaConversation {
  return {
    group_id: "grp-web",
    id: "chat-web",
    kind: "user_chat",
    status: "active",
    title: "Workspace Chat",
    updated_at: 2_000,
  };
}

type SettingsUpdate = ReturnType<typeof useCommaClientSettings>["update"];

function SettingsCapture({ capture }: { capture: (update: SettingsUpdate) => void }) {
  const { update } = useCommaClientSettings();
  useEffect(() => capture(update), [capture, update]);
  return null;
}
