import { flush } from "@comma/test-utils/fake-clock";
import { render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { Toaster } from "@comma/ui/components/toast";
import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  RouterProvider,
} from "@tanstack/react-router";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import {
  ForwardToCollaborationDialog,
  type ForwardSource,
} from "../ForwardToCollaborationDialog";

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

const source: ForwardSource = {
  workspaceId: "ws_acme",
  groupId: "g_acme",
  conversationId: "cnv_home",
  messageId: "msg_1",
  preview: {
    text: "The launch checklist is ready.",
    files: [
      { index: 1, name: "checklist.pdf", kind: "file" },
      { index: 2, name: "timeline.png", kind: "image" },
    ],
  },
};

const target = (taskId: string, title: string, memberCount: number) => ({
  groupId: `g_${taskId}`,
  taskId,
  workspaceId: "ws_acme",
  title,
  memberCount,
  hosted: false,
  activeAt: 1,
});

function mount(calls: (name: string, params: unknown) => unknown) {
  const onClose = vi.fn();
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: "ws_acme",
            workspaces: [
              {
                id: "ws_acme",
                groupId: "g_acme",
                name: "Acme",
                kind: "team",
                orgName: "Acme",
              },
            ],
          }
        : undefined,
    calls,
  });
  const root = createRootRoute({
    component: () =>
      core.wrap(
        <>
          <ForwardToCollaborationDialog onClose={onClose} source={source} />
          <Toaster />
        </>
      ),
  });
  const router = createRouter({
    routeTree: root.addChildren([
      createRoute({ getParentRoute: () => root, path: "/", component: () => null }),
    ]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(<RouterProvider router={router} />);
  return { core, onClose };
}

describe("Send to collaboration", () => {
  it("sends the message to the Task picked, without its files when unticked, with the note", async () => {
    const { core, onClose } = mount((name) =>
      name === "collaborations.forwardTargets"
        ? {
            targets: [
              target("t_launch", "Launch week", 4),
              target("t_hiring", "Hiring", 3),
            ],
          }
        : null
    );
    await flush();
    expect(core.sentTo("collaborations.forwardTargets")).toEqual([
      { workspace: "ws_acme" },
    ]);
    expect(screen.getByTestId("collab-forward-preview").textContent).toBe(
      "The launch checklist is ready."
    );

    await user().click(screen.getByRole("radio", { name: /Hiring/ }));
    await user().click(
      screen.getByRole("checkbox", { name: /Include 2 attached files/ })
    );
    await user().type(screen.getByRole("textbox"), "For Friday");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    expect(core.sentTo("collaborations.forward")).toEqual([
      {
        group: "g_t_hiring",
        task: "t_hiring",
        sourceGroup: "g_acme",
        sourceConversation: "cnv_home",
        sourceMessage: "msg_1",
        note: "For Friday",
        attachments: [],
        key: expect.stringMatching(/^fwd_.+:t_hiring$/),
      },
    ]);
    expect(onClose).toHaveBeenCalled();
    expect(screen.getByTestId("collab-forward-sent").textContent).toContain(
      "Sent to Hiring"
    );
  });

  it("with no Task together to send to, says how to start one and cannot send", async () => {
    mount((name) =>
      name === "collaborations.forwardTargets" ? { targets: [] } : null
    );
    await flush();
    expect(screen.getByTestId("collab-forward-empty").textContent).toContain(
      "No team collaborations yet"
    );
    expect(screen.getByRole("button", { name: /Send/ })).toHaveProperty(
      "disabled",
      true
    );
  });

  it("a closed Task says so and keeps the dialog open", async () => {
    const { onClose } = mount((name) => {
      if (name === "collaborations.forwardTargets")
        return { targets: [target("t_launch", "Launch week", 4)] };
      if (name === "collaborations.forward")
        throw Object.assign(new Error("closed"), { code: "task_closed", status: 409 });
      return null;
    });
    await flush();
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();
    expect(onClose).not.toHaveBeenCalled();
    expect(
      await screen.findByText("This task has ended. Pick another one.")
    ).toBeTruthy();
  });
});
