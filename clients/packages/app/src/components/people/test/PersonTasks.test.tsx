import type {
  Collaboration,
  ProductInboxItem,
  TaskRequestContact,
  TaskRequestIncoming,
  TaskRequestSent,
} from "@comma/core-client";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { fireEvent, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { Toaster } from "@comma/ui/components/toast";
import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  Outlet,
  RouterProvider,
  useParams,
} from "@tanstack/react-router";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import {
  ChatSidebarProvider,
  peopleSidebarHost,
  useChatSidebar,
} from "../../chat-sidebar/ChatSidebarContext";
import { TaskSequenceNavigator } from "../../tasks/TaskSequenceNavigator";
import { PersonTasks } from "../PersonTasks";

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

const person: TaskRequestContact = {
  id: "u_cat",
  name: "CatsJuice",
  email: "cat@example.com",
  avatar: null,
  sends: null,
  receives: [{ grant: "trg_1", workspace: "Cats", full: false }],
  waiting: null,
  lastAt: 1_790_000_000,
  lastTitle: "Check weather",
};

const sent = (extra: Partial<TaskRequestSent> = {}): TaskRequestSent => ({
  id: "trq_1",
  workspace: {
    id: "w_cat",
    name: "Cats",
    owner: { id: "u_cat", name: "CatsJuice", email: "cat@example.com" },
  },
  title: "Check weather",
  content: "Check weather in Shanghai",
  status: "accepted",
  decline_reason: null,
  task_status: "active",
  reply: null,
  created_at: 1_790_000_000,
  decided_at: 1_790_000_010,
  task_updated_at: 1_790_000_020,
  ...extra,
});

const authValue = {
  apiBaseUrl: "https://comma.test",
  authenticated: true,
  userId: "u_me",
  userEmail: "me@example.com",
  userDisplayName: "Me",
  signOut: vi.fn(),
} as unknown as CommaAuthContextValue;

/** The Tasks the right sidebar holds for People. */
function SidebarChats() {
  const sidebar = useChatSidebar();
  const chats = sidebar.getSessionForHost?.(peopleSidebarHost("w_me"))?.chats ?? [];
  return (
    <span data-testid="sidebar-chats">
      {chats.map((chat) => chat.conversationId).join(",")}
    </span>
  );
}

function TaskDetailPage() {
  const { conversationId } = useParams({ strict: false }) as { conversationId: string };
  return (
    <div data-testid="task-detail-page">
      <span data-testid="opened-task-id">{conversationId}</span>
      <TaskSequenceNavigator conversationId={conversationId} />
    </div>
  );
}

const hostedTask = (
  extra: Partial<ProductInboxItem> & Pick<ProductInboxItem, "conversationId" | "title">
): ProductInboxItem =>
  ({
    id: `g_me:${extra.conversationId}`,
    source: "salix.conversation",
    kind: "agent_task",
    groupId: "g_me",
    workspaceId: "w_me",
    workspaceName: "Mine",
    status: "active",
    updatedAt: 1_790_000_000_000,
    together: ["u_cat"],
    ...extra,
  }) as ProductInboxItem;

const receivedRequest = (
  extra: Partial<TaskRequestIncoming> = {}
): TaskRequestIncoming => ({
  id: "trq_in_1",
  sender: { id: "u_cat", name: "CatsJuice", email: "cat@example.com" },
  title: "Accepted request task",
  content: "Please check this",
  status: "accepted",
  decline_reason: null,
  task: { id: "cnv_req", group_id: "g_me" },
  created_at: 1_790_000_010,
  expires_at: null,
  ...extra,
});

const memberCollab = (
  extra: Partial<Collaboration> & Pick<Collaboration, "id" | "title">
): Collaboration =>
  ({
    status: "active",
    invited_at: 1_790_000_050,
    host: { id: "u_cat", name: "CatsJuice", email: "cat@example.com", avatar_id: null },
    members: [],
    task: { id: `task_${extra.id}`, group_id: "g_cat", workspace_id: "w_cat" },
    ...extra,
  }) as Collaboration;

function renderPersonTasks(
  sentRequests: TaskRequestSent[],
  options: {
    received?: TaskRequestIncoming[];
    tasks?: ProductInboxItem[];
    collaborations?: Collaboration[];
    sidebar?: boolean;
    calls?: (method: string, params: unknown) => unknown;
  } = {}
) {
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "workspace")
        return {
          status: "ready",
          workspace: { id: "w_me", groupId: "g_me", name: "Mine" },
          selected: true,
        };
      if (topic.topic === "tasks")
        return { items: options.tasks ?? [], source: "live-sync", hasMore: false };
      if (topic.topic === "collaborations")
        return { items: options.collaborations ?? [] };
      if (topic.topic === "taskRequests") {
        return {
          workspace: "w_me",
          incoming: [],
          received: options.received ?? [],
          grants: [],
          targets: [],
          sent: sentRequests,
          links: [],
          own: "review",
          people: [person],
          error: false,
        };
      }
      return undefined;
    },
    calls: options.calls ?? (() => null),
  });

  const root = createRootRoute({
    component: () => (
      <CommaAuthContext.Provider value={authValue}>
        {core.wrap(
          <>
            <Outlet />
            <Toaster />
          </>
        )}
      </CommaAuthContext.Provider>
    ),
  });
  const router = createRouter({
    routeTree: root.addChildren([
      createRoute({
        getParentRoute: () => root,
        path: "/",
        component: () =>
          options.sidebar ? (
            <ChatSidebarProvider>
              <PersonTasks person={person} />
              <SidebarChats />
            </ChatSidebarProvider>
          ) : (
            <PersonTasks person={person} />
          ),
      }),
      createRoute({
        getParentRoute: () => root,
        path: "/inbox",
        component: () => <div data-testid="inbox-page" />,
      }),
      createRoute({
        getParentRoute: () => root,
        path: "/inbox/request/$requestId",
        component: () => <div data-testid="request-page" />,
      }),
      createRoute({
        getParentRoute: () => root,
        path: "/tasks/$workspaceId/$groupId/$conversationId",
        component: TaskDetailPage,
      }),
    ]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });

  render(<RouterProvider router={router} />);
  return { core, router };
}

describe("PersonTasks", () => {
  it("deletes a decided sent request via the row context menu", async () => {
    const { core } = renderPersonTasks([sent({ id: "trq_stuck", task_status: null })]);
    await flush();

    fireEvent.contextMenu(screen.getByTestId("person-task"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Remove from list" }));
    await flush();
    expect(screen.getByText("Remove request from your list?")).toBeTruthy();
    expect(core.sent).not.toContainEqual([
      "taskRequests.hide",
      { request: "trq_stuck", workspace: "w_me" },
    ]);
    await user().click(screen.getByRole("button", { name: "Remove request" }));
    await flush();

    expect(core.sent).toContainEqual([
      "taskRequests.hide",
      { request: "trq_stuck", workspace: "w_me" },
    ]);
  });

  it("withdraws a pending sent request from the row actions button", async () => {
    const { core } = renderPersonTasks([
      sent({ id: "trq_wait", status: "pending", task_status: null, decided_at: null }),
    ]);
    await flush();

    await user().click(screen.getByTestId("person-task-actions"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Withdraw" }));
    await flush();

    expect(core.sent).toContainEqual([
      "taskRequests.withdraw",
      { request: "trq_wait", workspace: "w_me" },
    ]);
  });

  it("passes the person's visible task sequence and lets TaskSequenceNavigator step through them", async () => {
    renderPersonTasks(
      [
        // Sent request opens /inbox/request/$requestId, not a Task conversation: excluded from sequence.
        sent({
          id: "trq_sent",
          title: "Sent request",
          status: "pending",
          task_status: null,
          decided_at: null,
          task_updated_at: null,
        }),
      ],
      {
        received: [
          receivedRequest({
            id: "trq_open",
            title: "Accepted request task",
            status: "accepted",
            task: { id: "cnv_req", group_id: "g_me" },
            created_at: 1_790_000_010,
          }),
          // Pending received request without a task conversation should not enter taskSequence.
          receivedRequest({
            id: "trq_pending",
            title: "Waiting request",
            status: "pending",
            task: null,
            created_at: 1_790_000_080,
          }),
        ],
        tasks: [
          hostedTask({
            conversationId: "cnv_host_new",
            title: "Hosted newer task",
            status: "active",
            updatedAt: 1_790_000_100_000,
          }),
          hostedTask({
            conversationId: "cnv_done",
            title: "Finished hosted task",
            status: "completed",
            updatedAt: 1_790_000_005_000,
          }),
        ],
        collaborations: [
          memberCollab({
            id: "col_active",
            title: "Member collaboration task",
            status: "active",
            invited_at: 1_790_000_050,
            task: { id: "cnv_member", group_id: "g_cat", workspace_id: "w_cat" },
          }),
          // Invited collaboration opens /inbox, not a Task conversation: excluded from sequence.
          memberCollab({
            id: "col_invited",
            title: "Pending invite",
            status: "invited",
            invited_at: 1_790_000_200,
            task: { id: "cnv_invited", group_id: "g_cat", workspace_id: "w_cat" },
          }),
        ],
      }
    );
    await flush();

    // Open the second openable task in display order:
    // in_progress: cnv_host_new (100), cnv_member (50), cnv_req (10); done: cnv_done (5)
    await user().click(screen.getByText("Member collaboration task"));
    await flush();

    expect(screen.getByTestId("opened-task-id")).toHaveTextContent("cnv_member");
    expect(screen.getByTestId("task-sequence-position")).toHaveTextContent("2 / 4");

    // Step forward (next) and backward (previous) across the person's tasks.
    await user().click(screen.getByTestId("task-sequence-next"));
    await flush();
    expect(screen.getByTestId("opened-task-id")).toHaveTextContent("cnv_req");
    expect(screen.getByTestId("task-sequence-position")).toHaveTextContent("3 / 4");

    await user().click(screen.getByTestId("task-sequence-next"));
    await flush();
    expect(screen.getByTestId("opened-task-id")).toHaveTextContent("cnv_done");
    expect(screen.getByTestId("task-sequence-position")).toHaveTextContent("4 / 4");
    expect(screen.getByTestId("task-sequence-next")).toBeDisabled();

    await user().click(screen.getByTestId("task-sequence-previous"));
    await flush();
    expect(screen.getByTestId("opened-task-id")).toHaveTextContent("cnv_req");
    expect(screen.getByTestId("task-sequence-position")).toHaveTextContent("3 / 4");
  });

  it("scopes taskSequence to the active filter and open groups", async () => {
    renderPersonTasks([], {
      received: [
        receivedRequest({
          id: "trq_req",
          title: "Request task",
          status: "accepted",
          task: { id: "cnv_req", group_id: "g_me" },
          created_at: 1_790_000_020,
        }),
      ],
      tasks: [
        hostedTask({
          conversationId: "cnv_t1",
          title: "Together one",
          status: "active",
          updatedAt: 1_790_000_200_000,
        }),
        hostedTask({
          conversationId: "cnv_t2",
          title: "Together two",
          status: "active",
          updatedAt: 1_790_000_100_000,
        }),
        // 6 done tasks exceed FOLDED_DONE (5), so the Done group starts folded.
        ...Array.from({ length: 6 }, (_, i) =>
          hostedTask({
            conversationId: `cnv_done_${i}`,
            title: `Done task ${i}`,
            status: "completed",
            updatedAt: 1_790_000_000_000 + i * 1000,
          })
        ),
      ],
    });
    await flush();

    // Filter to Together only (2 open tasks; 6 done tasks stay folded).
    await user().click(screen.getByRole("button", { name: "Collaborate" }));
    await flush();

    await user().click(screen.getByText("Together one"));
    await flush();

    expect(screen.getByTestId("opened-task-id")).toHaveTextContent("cnv_t1");
    expect(screen.getByTestId("task-sequence-position")).toHaveTextContent("1 / 2");
  });

  it("opens a Task in the right sidebar, staying on the person", async () => {
    const { router } = renderPersonTasks([], {
      sidebar: true,
      tasks: [hostedTask({ conversationId: "cnv_side", title: "Side task" })],
    });
    await flush();

    await user().click(screen.getByText("Side task"));
    await flush();

    expect(screen.getByTestId("sidebar-chats")).toHaveTextContent("cnv_side");
    expect(router.state.location.pathname).toBe("/");
  });

  it("archives a hosted collaborative task via right-click context menu", async () => {
    const { core } = renderPersonTasks([], {
      tasks: [
        hostedTask({
          conversationId: "cnv_host_1",
          title: "Weather check",
          status: "completed",
          archiveVersion: 1_790_000_000_000,
          archiveAvailability: { allowed: true, reason: null },
        }),
      ],
    });
    await flush();

    fireEvent.contextMenu(screen.getByTestId("person-task"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Archive task" }));
    await flush();

    expect(core.sent).toContainEqual([
      "tasks.archive",
      {
        group: "g_me",
        conversation: "cnv_host_1",
        action: "archive",
        version: 1_790_000_000_000,
      },
    ]);
  });

  it("archives an accepted incoming request task without bouncing it back to in progress", async () => {
    const liveTask = hostedTask({
      conversationId: "cnv_req",
      title: "Accepted request task",
      status: "completed",
      archiveVersion: 1_790_000_010_000,
      archiveAvailability: { allowed: true, reason: null },
      together: [],
    });
    const received = [
      receivedRequest({
        id: "trq_in_live",
        title: "Accepted request task",
        status: "accepted",
        task: { id: "cnv_req", group_id: "g_me" },
        task_status: "completed",
      }),
      receivedRequest({
        id: "trq_in_already_archived",
        title: "Already archived request task",
        status: "accepted",
        task: { id: "cnv_archived", group_id: "g_me" },
        task_status: "archived",
      }),
    ];
    const { core } = renderPersonTasks([], {
      received,
      tasks: [liveTask],
    });
    await flush();

    expect(screen.queryByText("Already archived request task")).toBeNull();
    const row = screen
      .getByText("Accepted request task")
      .closest("[data-testid='person-task']");
    expect(row).toBeTruthy();

    fireEvent.contextMenu(row!);
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Archive task" }));
    await flush();

    expect(core.sent).toContainEqual([
      "tasks.archive",
      {
        group: "g_me",
        conversation: "cnv_req",
        action: "archive",
        version: 1_790_000_010_000,
      },
    ]);

    // Server removes the archived Task from the workspace's active Task list before
    // the next taskRequests refresh lands: the row must stay hidden, not bounce to in_progress.
    core.emit("tasks", { items: [], source: "live-sync", hasMore: false });
    await flush();
    expect(screen.queryByText("Accepted request task")).toBeNull();
  });

  it("archives an ended incoming request without a Task via archiveIncoming", async () => {
    const { core } = renderPersonTasks([], {
      received: [
        receivedRequest({
          id: "trq_in_declined",
          title: "Declined incoming request",
          status: "declined",
          task: null,
        }),
      ],
    });
    await flush();

    fireEvent.contextMenu(screen.getByTestId("person-task"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Archive" }));
    await flush();

    expect(core.sent).toContainEqual([
      "taskRequests.archiveIncoming",
      { workspace: "w_me", request: "trq_in_declined" },
    ]);
  });

  it("marks done, cancels even after replied/done, and archives sent requests via right-click", async () => {
    const { core } = renderPersonTasks([
      sent({
        id: "trq_replied",
        title: "Weather report",
        sender_status: "replied",
        task_status: "completed",
        reply: "Sunny",
      }),
      sent({
        id: "trq_archived",
        title: "Archived sent request",
        sender_status: "archived",
        sender_archived_at: 1_790_000_030,
        task_status: "archived",
      }),
    ]);
    await flush();

    expect(screen.queryByText("Archived sent request")).toBeNull();

    fireEvent.contextMenu(screen.getByTestId("person-task"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Cancel request" }));
    await flush();
    await advance(500);
    expect(core.sent).toContainEqual([
      "taskRequests.updateSent",
      { request: "trq_replied", action: "cancel", workspace: "w_me" },
    ]);

    await user().click(screen.getByTestId("person-task-actions"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Mark as done" }));
    await flush();
    await advance(500);
    expect(core.sent).toContainEqual([
      "taskRequests.updateSent",
      { request: "trq_replied", action: "complete", workspace: "w_me" },
    ]);

    await user().click(screen.getByTestId("person-task-actions"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Archive" }));
    await flush();
    expect(core.sent).toContainEqual([
      "taskRequests.updateSent",
      { request: "trq_replied", action: "archive", workspace: "w_me" },
    ]);
  });

  it("leaves a member collaboration after confirmation, hides it, closes its right-sidebar tab, and shows it again on same-id re-invite", async () => {
    const activeCollab = memberCollab({
      id: "col_active",
      title: "Build Linux together",
      status: "active",
      task: { id: "cnv_member_1", group_id: "g_cat", workspace_id: "w_cat" },
    });
    const invitedCollab = memberCollab({
      id: "col_invited",
      title: "Pending invite",
      status: "invited",
      task: { id: "cnv_invited_1", group_id: "g_cat", workspace_id: "w_cat" },
    });
    let resolveLeave!: () => void;
    const { core } = renderPersonTasks([], {
      sidebar: true,
      collaborations: [activeCollab, invitedCollab],
      calls: (method) => {
        if (method === "collaborations.answer") {
          return new Promise<null>((resolve) => {
            resolveLeave = () => {
              core.emit("collaborations", { items: [invitedCollab] });
              resolve(null);
            };
          });
        }
        return null;
      },
    });
    await flush();

    // Pending invite does not get a row action button.
    expect(screen.getAllByTestId("person-task-actions")).toHaveLength(1);

    // Open the active member collaboration in the right sidebar first.
    await user().click(screen.getByText("Build Linux together"));
    await flush();
    expect(screen.getByTestId("sidebar-chats")).toHaveTextContent("cnv_member_1");

    const row = screen
      .getByText("Build Linux together")
      .closest("[data-testid='person-task']");
    expect(row).toBeTruthy();

    fireEvent.contextMenu(row!);
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Leave task" }));
    await flush();
    expect(screen.getByText("Leave “Build Linux together”?")).toBeTruthy();
    expect(core.sent).not.toContainEqual([
      "collaborations.answer",
      { id: "col_active", answer: "leave" },
    ]);

    await user().click(screen.getByRole("button", { name: "Leave task" }));
    await flush();

    // Hidden immediately while the leave call is in flight.
    expect(core.sent).toContainEqual([
      "collaborations.answer",
      { id: "col_active", answer: "leave" },
    ]);
    expect(screen.queryByText("Build Linux together")).toBeNull();

    // Once confirmed, authoritative list omits it and the right-sidebar tab closes.
    resolveLeave();
    await flush();
    expect(screen.queryByText("Build Linux together")).toBeNull();
    expect(screen.getByTestId("sidebar-chats")).toHaveTextContent("");

    // Host re-invites with the same id on the same mounted page: row reappears as invited, then active.
    core.emit("collaborations", {
      items: [{ ...activeCollab, status: "invited" }, invitedCollab],
    });
    await flush();
    expect(screen.getByText("Build Linux together")).toBeTruthy();
    expect(screen.queryAllByTestId("person-task-actions")).toHaveLength(0);

    core.emit("collaborations", {
      items: [activeCollab, invitedCollab],
    });
    await flush();
    expect(screen.getByText("Build Linux together")).toBeTruthy();
    expect(screen.getAllByTestId("person-task-actions")).toHaveLength(1);
  });

  it("restores a member collaboration row when leaving fails", async () => {
    renderPersonTasks([], {
      collaborations: [
        memberCollab({
          id: "col_fail",
          title: "Unleavable task",
          status: "active",
          task: { id: "cnv_fail", group_id: "g_cat", workspace_id: "w_cat" },
        }),
      ],
      calls: (method) => {
        if (method === "collaborations.answer") {
          return Promise.reject(new Error("boom"));
        }
        return null;
      },
    });
    await flush();

    await user().click(screen.getByTestId("person-task-actions"));
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Leave task" }));
    await flush();
    await user().click(screen.getByRole("button", { name: "Leave task" }));
    await flush();

    expect(screen.getByText("Unleavable task")).toBeTruthy();
  });

  it("closes an open hosted collaboration via ... menu after confirmation and buckets closed member collaborations", async () => {
    const hostedOpen = {
      id: "task_host_open",
      conversationId: "cnv_host_open",
      groupId: "g_collab_host",
      workspaceId: "w_me",
      kind: "agent_task" as const,
      title: "Hosted open collab",
      status: "active",
      archiveVersion: 1790000099000,
      updatedAt: 1790000099000,
      together: ["u_cat"],
      togetherCount: 2,
      archiveAvailability: { allowed: false, reason: "not_finished" },
      source: "salix.conversation" as const,
      workspaceName: "Work",
    };
    const closedMember = memberCollab({
      id: "col_closed_member",
      title: "Closed member collab",
      status: "active",
      task: { id: "cnv_closed_member", group_id: "g_cat", workspace_id: "w_cat" },
      task_status: "cancelled",
    });
    const { core } = renderPersonTasks([], {
      sidebar: true,
      tasks: [hostedOpen],
      collaborations: [closedMember],
      calls: (method) => (method === "tasks.setStatus" ? true : null),
    });
    await flush();

    // Closed member collaboration is bucketed under Cancelled while preserving history.
    const groups = screen.getAllByTestId("person-task-group");
    expect(groups.some((g) => g.textContent?.includes("Cancelled"))).toBe(true);
    expect(screen.getByText("Closed member collab")).toBeTruthy();

    const hostRow = screen
      .getByText("Hosted open collab")
      .closest("[data-testid='person-task']");
    expect(hostRow).toBeTruthy();

    fireEvent.contextMenu(hostRow!);
    await flush();
    await user().click(screen.getByRole("menuitem", { name: "Close collaboration" }));
    await flush();

    const dialog = screen.getByRole("dialog");
    expect(dialog).toHaveTextContent("Close this collaboration?");
    await user().click(screen.getByRole("button", { name: "Close collaboration" }));
    await flush();

    expect(core.sent).toContainEqual([
      "tasks.setStatus",
      {
        group: "g_collab_host",
        conversation: "cnv_host_open",
        status: "cancelled",
        version: 1790000099000,
      },
    ]);
  });
});
