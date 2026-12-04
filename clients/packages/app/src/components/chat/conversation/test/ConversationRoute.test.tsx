import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { ConversationRoute } from "../ConversationRoute";

const harness = vi.hoisted(() => ({
  acceptTaskReview: vi.fn(),
  apiAcceptTaskReview: vi.fn(),
  params: {
    conversationId: "cnv_task",
    groupId: "grp_1",
    workspaceId: "wsp_1",
  },
  refresh: vi.fn(),
}));

vi.mock("@tanstack/react-router", () => ({
  useNavigate: () => vi.fn(),
  useParams: () => harness.params,
  useRouter: () => ({
    navigate: vi.fn(),
    state: { location: { href: "/tasks/x", pathname: "/tasks/x", state: {} } },
  }),
  useRouterState: () => "visit",
  useSearch: () => ({}),
}));

vi.mock("../../../chat-sidebar/ChatSidebarContext", () => ({
  useChatSidebarActions: () => ({
    openBrowser: vi.fn(),
    openChat: vi.fn(),
  }),
  useRegisterChatSidebarHost: vi.fn(),
}));

vi.mock("../../ChatProvider", () => ({
  useChatApi: () => ({ acceptTaskReview: harness.apiAcceptTaskReview }),
}));

vi.mock("../useConversation", () => ({
  useConversation: () => ({
    acceptTaskReview: harness.acceptTaskReview,
    attachFiles: vi.fn(),
    discard: vi.fn(),
    refresh: harness.refresh,
    removeAttachment: vi.fn(),
    retry: vi.fn(),
    retryAttachment: vi.fn(),
    send: vi.fn(),
    setDraft: vi.fn(),
    state: {},
  }),
}));

vi.mock("../../useWorkspaceSkills", () => ({
  useWorkspaceSkills: () => [],
}));

vi.mock("../ConversationView", () => ({
  ConversationView: ({
    actions,
    windowControlsInset,
  }: {
    actions: { acceptTaskReview?: (version: number) => Promise<unknown> };
    windowControlsInset?: boolean;
  }) => (
    <button
      data-window-controls-inset={String(windowControlsInset)}
      onClick={() => {
        void actions.acceptTaskReview?.(2).catch(() => undefined);
      }}
      type="button"
    >
      Accept
    </button>
  ),
}));

describe("ConversationRoute", () => {
  beforeEach(() => {
    harness.params = {
      conversationId: "cnv_task",
      groupId: "grp_1",
      workspaceId: "wsp_1",
    };
  });

  it("delegates review acceptance to the retained conversation owner", async () => {
    harness.acceptTaskReview.mockRejectedValueOnce(new Error("conflict"));

    render(<ConversationRoute />);
    fireEvent.click(screen.getByRole("button", { name: "Accept" }));

    await waitFor(() => expect(harness.acceptTaskReview).toHaveBeenCalledWith(2));
    expect(harness.apiAcceptTaskReview).not.toHaveBeenCalled();
  });

  it("keeps a hosted collaborative Task open in its isolated group before invitees accept", async () => {
    harness.params = {
      conversationId: "cnv_collab",
      groupId: "grp_collab_iso",
      workspaceId: "wsp_1",
    };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            workspace: {
              id: "wsp_1",
              groupId: "grp_home",
              name: "Home",
            },
          };
        }
        if (topic.topic === "collaborations") {
          return { items: [], error: false };
        }
        if (
          topic.topic === "taskMembers" &&
          topic.workspace === "wsp_1" &&
          topic.task === "cnv_collab"
        ) {
          return {
            members: [
              {
                id: "tcb_1",
                person: { id: "usr_a", name: "User A", email: "a@example.com" },
                status: "invited",
              },
            ],
          };
        }
        return undefined;
      },
    });

    render(core.wrap(<ConversationRoute />));

    await waitFor(() =>
      expect(screen.getByRole("button", { name: "Accept" })).toBeTruthy()
    );
    expect(screen.queryByTestId("task-not-member")).toBeNull();
  });

  it("shows NotInTask when the account is neither an active member nor the host of a Task in another group", async () => {
    harness.params = {
      conversationId: "cnv_other",
      groupId: "grp_other",
      workspaceId: "wsp_1",
    };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            workspace: {
              id: "wsp_1",
              groupId: "grp_home",
              name: "Home",
            },
          };
        }
        if (topic.topic === "collaborations") {
          return { items: [], error: false };
        }
        if (topic.topic === "taskMembers") {
          return { members: [] };
        }
        return undefined;
      },
    });

    render(core.wrap(<ConversationRoute />));

    await waitFor(() => expect(screen.getByTestId("task-not-member")).toBeTruthy());
    expect(screen.queryByRole("button", { name: "Accept" })).toBeNull();
  });

  it("keeps an active member's collaborative task open without reading taskMembers", async () => {
    harness.params = {
      conversationId: "cnv_joined",
      groupId: "grp_host_collab",
      workspaceId: "wsp_1",
    };
    const subscribedTopics: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      onSubscribe: (topic) => {
        subscribedTopics.push(topic);
      },
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            workspace: {
              id: "wsp_1",
              groupId: "grp_1",
              name: "Personal",
              kind: "standard",
            },
          };
        }
        if (topic.topic === "collaborations") {
          return {
            items: [
              {
                id: "col_1",
                status: "active",
                title: "Joined task",
                task: {
                  id: "cnv_joined",
                  group_id: "grp_host_collab",
                  workspace_id: "wsp_host",
                },
                host: { id: "u_host", name: "Host", email: null },
                members: [],
                invited_at: 1,
              },
            ],
            error: false,
          };
        }
        return undefined;
      },
    });

    render(core.wrap(<ConversationRoute />));

    await waitFor(() =>
      expect(screen.getByRole("button", { name: "Accept" })).toBeTruthy()
    );
    expect(screen.queryByTestId("task-not-member")).toBeNull();
    expect(subscribedTopics.some((topic) => topic.topic === "taskMembers")).toBe(false);
  });

  it("keeps a sandbox child task inside a hosted collaborative group open even without its own taskMembers rows", async () => {
    harness.params = {
      conversationId: "cnv_child_sandbox",
      groupId: "grp_collab_iso",
      workspaceId: "wsp_1",
    };
    const subscribedTopics: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      onSubscribe: (topic) => {
        subscribedTopics.push(topic);
      },
      values: (topic) => {
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            workspace: {
              id: "wsp_1",
              groupId: "grp_1",
              name: "Personal",
              kind: "standard",
            },
          };
        }
        if (topic.topic === "collaborations") {
          return { items: [], error: false };
        }
        if (topic.topic === "tasks") {
          return {
            items: [
              {
                conversationId: "cnv_parent_collab",
                groupId: "grp_collab_iso",
                workspaceId: "wsp_1",
                kind: "agent_task",
                together: [{ id: "usr_a", name: "User A", status: "invited" }],
              },
            ],
            workspaces: [{ id: "wsp_1", group_id: "grp_1", name: "Personal" }],
          };
        }
        if (topic.topic === "taskMembers") {
          return { members: [] };
        }
        return undefined;
      },
    });

    render(core.wrap(<ConversationRoute />));

    await waitFor(() =>
      expect(screen.getByRole("button", { name: "Accept" })).toBeTruthy()
    );
    expect(screen.queryByTestId("task-not-member")).toBeNull();
    expect(subscribedTopics.some((topic) => topic.topic === "taskMembers")).toBe(false);
  });
});
